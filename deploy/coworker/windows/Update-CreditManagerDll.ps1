<#
.SYNOPSIS
    Swaps the credit-manager plugin DLL inside CPA with an operator-chosen release.

.DESCRIPTION
    Downloads the credit-manager release zip and checksums.txt for the release
    tag given in -CreditManagerVersion (Keeper pins no plugin version; an
    already installed compatible plugin needs no update), verifies the zip hash
    automatically, extracts the DLL, backs up the
    current one into a .backup folder beside the target, and swaps. No manual
    hash handling.

    The target path is derived, never guessed: the script inspects how CPA is
    actually installed and resolves the active plugins directory. CPA must be
    stopped BEFORE running this script and started AFTER; the script refuses
    to overwrite a DLL that is in use. After CPA restarts, pass the pricing
    probe — that probe is the ground-truth verification, because a wrong
    target would still show the old plugin.

.PARAMETER CreditTargetPath
    Explicit path of the live credit-manager.dll. Use for custom layouts or to
    break an ambiguity the derivation cannot resolve. When omitted, the script
    derives the active path itself.

.PARAMETER CreditManagerVersion
    Release tag to download, such as v1.10.2 or v1.10.2-beta01. Required when a
    DLL is downloaded; not needed with -RestoreBackup. The asset is the Windows
    amd64 zip of that tag from the trusted Credit Manager release repository and
    must have exactly one matching checksums.txt row.

.PARAMETER BackupName
    With -RestoreBackup: which file inside the .backup folder to restore.
    Defaults to the newest backup.

.PARAMETER RestoreBackup
    Restores the DLL from the .backup folder instead of downloading a release.

.EXAMPLE
    .\Update-CreditManagerDll.ps1 -CreditManagerVersion v1.10.2

.EXAMPLE
    .\Update-CreditManagerDll.ps1 -RestoreBackup
#>
[CmdletBinding()]
param(
    [string] $CreditTargetPath,
    [string] $BackupName,
    [string] $CreditManagerVersion,
    [switch] $RestoreBackup,
    [switch] $CreateTarget,
    [string] $ParserPath,
    [switch] $FunctionsOnly
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'CoworkerKeeper.Common.ps1')

# ---------------------------------------------------------------------------
# DL-019 helpers: sanitized active path, flushed protected swap record,
# backup hash verification, and atomic swap/restore with post-swap hash
# verification. The record is durable BEFORE any mutation so it always
# proves which file was active and which backup is valid.
# ---------------------------------------------------------------------------
function Get-CmSanitizedActivePath {
    param([AllowEmptyString()] [Parameter(Mandatory)] [string] $Path)
    if (-not $Path -or $Path.Trim().Length -eq 0) {
        throw 'Active DLL path is empty — refusing to persist or mutate an unnamed target.'
    }
    if ($Path -match "[\r\n\0]") {
        throw 'Active DLL path contains control characters — refusing to persist or mutate it.'
    }
    try {
        $full = [IO.Path]::GetFullPath($Path)
    }
    catch {
        throw "Active DLL path '$Path' is not a valid filesystem path: $($_.Exception.Message)"
    }
    if ($full -match "[\r\n\0]") {
        throw 'Resolved active DLL path contains control characters — refusing.'
    }
    return $full
}

function Get-CmFileSha256 {
    param([Parameter(Mandatory)] [string] $Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "File not found for SHA-256: $Path"
    }
    return ((Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash).ToLowerInvariant()
}

function Assert-CmBackupHash {
    param(
        [Parameter(Mandatory)] [string] $BackupPath,
        [Parameter(Mandatory)] [string] $ExpectedSha256
    )
    if (-not (Test-Path -LiteralPath $BackupPath -PathType Leaf)) {
        throw "Backup file $BackupPath is missing — aborting before swap."
    }
    $actual = Get-CmFileSha256 -Path $BackupPath
    if ($actual -ne $ExpectedSha256.ToLowerInvariant()) {
        throw "Backup hash mismatch for $BackupPath (expected $($ExpectedSha256.ToLowerInvariant()), actual $actual) — aborting before swap."
    }
    return $actual
}

function New-CmProtectedRecordSecurity {
    $sec = [System.Security.AccessControl.FileSecurity]::new()
    $sec.SetAccessRuleProtection($true, $false)
    foreach ($grant in @(
        @{ Identity = [System.Security.Principal.SecurityIdentifier]::new('S-1-5-18'); Rights = 'FullControl' },
        @{ Identity = [System.Security.Principal.SecurityIdentifier]::new('S-1-5-32-544'); Rights = 'FullControl' }
    )) {
        $rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
            $grant.Identity, $grant.Rights, 'None', 'None', 'Allow')
        $sec.AddAccessRule($rule)
    }
    return ,$sec
}

# Protected, durable write shared by every DL-019 file: temp file beside the
# destination, flushed to disk, then renamed over it. The destination is either
# the old content or the new content, never a partial file.
function Write-CmProtectedFile {
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [string] $Text
    )
    $fullPath = Get-CmSanitizedActivePath -Path $Path
    $parent = Split-Path -Path $fullPath -Parent
    if ($parent -and -not (Test-Path -LiteralPath $parent -PathType Container)) {
        New-Item -ItemType Directory -Force -Path $parent | Out-Null
    }
    $bytes = [System.Text.UTF8Encoding]::new($false).GetBytes($Text)
    $temp = "$fullPath.tmp-$([guid]::NewGuid().ToString('N'))"
    try {
        if ($IsWindows) {
            $sec = New-CmProtectedRecordSecurity
            $fs = [System.IO.FileSystemAclExtensions]::Create(
                [System.IO.FileInfo]::new($temp),
                [System.IO.FileMode]::CreateNew,
                [System.IO.FileAccess]::Write,
                [System.IO.FileShare]::None,
                4096,
                [System.IO.FileOptions]::None,
                $sec)
        }
        else {
            $fs = [System.IO.File]::Open($temp, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
        }
        try {
            $fs.Write($bytes, 0, $bytes.Length)
            $fs.Flush($true)
        }
        finally { $fs.Close() }
        [System.IO.File]::Move($temp, $fullPath, $true)
    }
    finally {
        Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue
    }
    if (-not (Test-Path -LiteralPath $fullPath -PathType Leaf)) {
        throw "$fullPath could not be verified after writing."
    }
    return $fullPath
}

# Earlier betas persisted an operator-typed DLL path in the app root. The target is now resolved
# on every run, so the leftover file is only ever deleted, never read.
function Remove-CmLegacyDeclaration {
    param([Parameter(Mandatory)] [string] $AppRoot)
    $path = Join-Path $AppRoot 'credit-manager-active-path.txt'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $false }
    Remove-Item -LiteralPath $path -Force
    return $true
}

# Cleanup after a change that already succeeded must never turn that success into a failure report.
function Remove-CmLegacyDeclarationQuietly {
    try {
        if (Remove-CmLegacyDeclaration -AppRoot $script:CoworkerAppRoot) {
            Write-Host '  removed the old saved DLL path file; the path is now resolved on every run'
        }
    }
    catch { Write-Host "  could not remove the old saved DLL path file: $($_.Exception.Message)" -ForegroundColor DarkYellow }
}

# Backup trust ledger: one `backup=<name> sha256=<hex>` line per backup, written
# durably BEFORE the DLL is replaced and never rewritten. A restore is allowed
# only when the backup's bytes match the hash recorded here.
function Get-CmBackupLedgerPath {
    param([Parameter(Mandatory)] [string] $RecordDir)
    return Join-Path $RecordDir 'credit-manager.backup-ledger.txt'
}

function Read-CmBackupLedger {
    param([Parameter(Mandatory)] [string] $Path)
    $entries = @{}
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $entries }
    $text = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
    if ($text.Contains("`r")) { throw "Backup ledger $Path has CR line endings — refusing to trust it." }
    foreach ($line in ($text -split "`n")) {
        if ($line -eq '') { continue }
        if ($line -cnotmatch '^backup=([^\s=\\/]+) sha256=([0-9a-f]{64})$') {
            throw "Backup ledger $Path has a malformed line — refusing to trust it."
        }
        $name = $Matches[1]
        if ($entries.ContainsKey($name)) { throw "Backup ledger $Path lists '$name' twice — refusing to trust it." }
        $entries[$name] = $Matches[2]
    }
    return $entries
}

function Add-CmBackupLedgerEntry {
    param(
        [Parameter(Mandatory)] [string] $RecordDir,
        [Parameter(Mandatory)] [string] $BackupName,
        [Parameter(Mandatory)] [string] $Sha256
    )
    if ($Sha256 -cnotmatch '^[0-9a-f]{64}$') { throw "Invalid ledger SHA-256 '$Sha256'." }
    $path = Get-CmBackupLedgerPath -RecordDir $RecordDir
    $entries = Read-CmBackupLedger -Path $path
    if ($entries.ContainsKey($BackupName)) {
        throw "Backup ledger already records '$BackupName' — refusing to rewrite an existing backup entry."
    }
    $existing = if (Test-Path -LiteralPath $path -PathType Leaf) { [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8) } else { '' }
    Write-CmProtectedFile -Path $path -Text ($existing + "backup=$BackupName sha256=$Sha256`n") | Out-Null
}

# Fail closed: a backup with no trusted recorded hash is never restored.
function Get-CmTrustedBackupHash {
    param(
        [Parameter(Mandatory)] [string] $BackupPath,
        [Parameter(Mandatory)] [string] $RecordDir
    )
    $backupDir = Join-Path $RecordDir '.backup'
    if (-not [string]::Equals((Split-Path -Path $BackupPath -Parent), $backupDir, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Backup $BackupPath is not inside $backupDir — refusing to restore it."
    }
    $name = Split-Path -Path $BackupPath -Leaf
    $entries = Read-CmBackupLedger -Path (Get-CmBackupLedgerPath -RecordDir $RecordDir)
    if (-not $entries.ContainsKey($name)) {
        throw "No trusted recorded SHA-256 for backup '$name' — refusing to restore it (fail closed). Backups taken before the ledger existed cannot be restored by this script."
    }
    return $entries[$name]
}

# Attempt intent lives in its own file so a failed or pre-stop attempt can never
# overwrite the last successful swap record.
function Get-CmAttemptRecordPath {
    param([Parameter(Mandatory)] [string] $RecordPath)
    return Join-Path (Split-Path -Path (Get-CmSanitizedActivePath -Path $RecordPath) -Parent) 'credit-manager.swap-attempt.txt'
}

function Get-CmSwapRecordText {
    param(
        [Parameter(Mandatory)] [ValidateSet('swap', 'restore')] [string] $Operation,
        [Parameter(Mandatory)] [string] $ActivePath,
        [Parameter(Mandatory)] [string] $OriginalSha256,
        [Parameter(Mandatory)] [string] $CandidateSha256,
        [Parameter(Mandatory)] [string] $BackupPath
    )
    $sanitizedActive = Get-CmSanitizedActivePath -Path $ActivePath
    $sanitizedBackup = if ($BackupPath -eq '(none)') { '(none)' } else { Get-CmSanitizedActivePath -Path $BackupPath }
    if ($OriginalSha256 -ne 'none' -and $OriginalSha256 -notmatch '^[0-9a-f]{64}$') {
        throw "Invalid original SHA-256 '$OriginalSha256'."
    }
    if ($CandidateSha256 -notmatch '^[0-9a-f]{64}$') {
        throw "Invalid candidate SHA-256 '$CandidateSha256'."
    }
    $lines = @(
        "operation=$Operation",
        "active_path=$sanitizedActive",
        "original_sha256=$OriginalSha256",
        "candidate_sha256=$CandidateSha256",
        "backup_path=$sanitizedBackup",
        "recorded_at=$((Get-Date).ToUniversalTime().ToString('o'))"
    )
    return (($lines -join "`n") + "`n")
}

function Write-CmSwapRecord {
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [ValidateSet('swap', 'restore')] [string] $Operation,
        [Parameter(Mandatory)] [string] $ActivePath,
        [Parameter(Mandatory)] [string] $OriginalSha256,
        [Parameter(Mandatory)] [string] $CandidateSha256,
        [Parameter(Mandatory)] [string] $BackupPath
    )
    $recordPath = Get-CmSanitizedActivePath -Path $Path
    $parent = Split-Path -Path $recordPath -Parent
    if ($parent -and -not (Test-Path -LiteralPath $parent -PathType Container)) {
        New-Item -ItemType Directory -Force -Path $parent | Out-Null
    }
    $text = Get-CmSwapRecordText -Operation $Operation -ActivePath $ActivePath -OriginalSha256 $OriginalSha256 `
        -CandidateSha256 $CandidateSha256 -BackupPath $BackupPath
    return (Write-CmProtectedFile -Path $recordPath -Text $text)
}

function Read-CmSwapRecord {
    param([Parameter(Mandatory)] [string] $Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    $fields = [ordered]@{}
    $lines = [System.IO.File]::ReadAllLines($Path, [System.Text.Encoding]::UTF8)
    foreach ($line in $lines) {
        if ($line -eq '') { continue }
        $idx = $line.IndexOf('=')
        if ($idx -lt 1) { throw "Swap record $Path is malformed (line '$line')." }
        $fields[$line.Substring(0, $idx)] = $line.Substring($idx + 1)
    }
    return [pscustomobject]@{ Path = $Path; Fields = $fields }
}

function Assert-CpaStopped {
    # Fail closed: an unreadable process or service table is not proof that CPA
    # is stopped, so a query failure refuses the change instead of passing.
    try {
        $processes = @(Get-CimInstance -ClassName Win32_Process -Filter "Name='cli-proxy-api.exe'")
        $services = @(Get-CimInstance -ClassName Win32_Service)
    }
    catch {
        throw "Could not prove CPA is stopped ($($_.Exception.Message)). Refusing to change the Credit Manager DLL."
    }
    if ($processes.Count -gt 0) {
        $pids = ($processes | ForEach-Object ProcessId) -join ', '
        throw "CPA is still running (cli-proxy-api.exe PID $pids). Stop CPA completely before changing the Credit Manager DLL."
    }
    $runningServices = @($services | Where-Object {
        $_.PathName -and $_.State -ne 'Stopped' -and $_.PathName -match '(?i)(^|[\\/"\s])cli-proxy-api\.exe([" ]|$)'
    })
    if ($runningServices.Count -gt 0) {
        throw "CPA service '$($runningServices[0].Name)' is still $($runningServices[0].State). Stop CPA completely before changing the Credit Manager DLL."
    }
}

# Structural validation for every backup, including older named ones that have
# no swap-record hash: a DOS 'MZ' header and a PE signature at e_lfanew.
function Assert-CmPortableExecutable {
    param([Parameter(Mandatory)] [string] $Path)
    $bytes = [IO.File]::ReadAllBytes($Path)
    if ($bytes.Length -lt 64 -or $bytes[0] -ne 0x4D -or $bytes[1] -ne 0x5A) {
        throw "Backup $Path is not a Windows PE image (missing MZ header) — refusing to use it."
    }
    $peOffset = [BitConverter]::ToInt32($bytes, 0x3C)
    if ($peOffset -lt 64 -or $peOffset -gt ($bytes.Length - 4)) {
        throw "Backup $Path has an invalid PE header offset — refusing to use it."
    }
    if ($bytes[$peOffset] -ne 0x50 -or $bytes[$peOffset + 1] -ne 0x45 -or $bytes[$peOffset + 2] -ne 0 -or $bytes[$peOffset + 3] -ne 0) {
        throw "Backup $Path has no PE signature — refusing to use it."
    }
}

# Exclusive copy of the live DLL into a planned backup name, stamped with the
# time the backup was taken. Called only after the CPA stop gate has passed.
function New-CmDllBackup {
    param(
        [Parameter(Mandatory)] [string] $SourcePath,
        [Parameter(Mandatory)] [string] $BackupPath
    )
    $backupDir = Split-Path -Path $BackupPath -Parent
    New-Item -ItemType Directory -Force -Path $backupDir | Out-Null
    [IO.File]::Copy($SourcePath, $BackupPath, $false)
    [IO.File]::SetCreationTimeUtc($BackupPath, [DateTime]::UtcNow)
}

function Invoke-CmDllSwap {
    param(
        [Parameter(Mandatory)] [string] $TargetPath,
        [Parameter(Mandatory)] [string] $CandidatePath,
        [string] $BackupPath,
        [Parameter(Mandatory)] [string] $RecordPath
    )
    $activePath = Get-CmSanitizedActivePath -Path $TargetPath
    if (-not (Test-Path -LiteralPath $CandidatePath -PathType Leaf)) {
        throw "Candidate DLL not found: $CandidatePath"
    }
    $candidateHash = Get-CmFileSha256 -Path $CandidatePath
    $targetExists = Test-Path -LiteralPath $activePath -PathType Leaf
    if ($targetExists) {
        $originalHash = Get-CmFileSha256 -Path $activePath
        if ($candidateHash -eq $originalHash) {
            return [pscustomobject]@{ Changed = $false; TargetPath = $activePath; OriginalSha256 = $originalHash; CandidateSha256 = $candidateHash; BackupPath = $BackupPath }
        }
        if (-not $BackupPath -or $BackupPath -eq '(none)') {
            throw 'An existing DLL requires a planned backup path before it can be swapped.'
        }
        $backupFull = Get-CmSanitizedActivePath -Path $BackupPath
        if ([string]::Equals($backupFull, $activePath, [System.StringComparison]::OrdinalIgnoreCase)) {
            throw 'Backup path must not be the active DLL path.'
        }
        $recordBackup = $backupFull
    }
    else {
        $originalHash = 'none'
        $recordBackup = '(none)'
    }
    $activeDir = Split-Path -Path $activePath -Parent
    if (-not (Test-Path -LiteralPath $activeDir -PathType Container)) {
        New-Item -ItemType Directory -Path $activeDir -Force | Out-Null
    }
    $recordDir = Split-Path -Path (Get-CmSanitizedActivePath -Path $RecordPath) -Parent
    # Intent goes to the attempt file only. The last successful swap record is
    # not touched until the post-swap hash has verified.
    Write-CmSwapRecord -Path (Get-CmAttemptRecordPath -RecordPath $RecordPath) -Operation 'swap' -ActivePath $activePath `
        -OriginalSha256 $originalHash -CandidateSha256 $candidateHash -BackupPath $recordBackup | Out-Null
    # Fail closed before the backup is taken and before any byte of the live DLL moves.
    Assert-CpaStopped
    Assert-CoworkerFileNotInUse -Path $activePath
    if ($targetExists) {
        New-CmDllBackup -SourcePath $activePath -BackupPath $recordBackup
        Assert-CmPortableExecutable -Path $recordBackup
        Assert-CmBackupHash -BackupPath $recordBackup -ExpectedSha256 $originalHash | Out-Null
        # Trust entry durable before the live DLL is replaced.
        Add-CmBackupLedgerEntry -RecordDir $recordDir -BackupName (Split-Path -Path $recordBackup -Leaf) -Sha256 $originalHash
    }
    Invoke-CoworkerAtomicFileReplace -SourcePath $CandidatePath -TargetPath $activePath -ExpectedSha256 $candidateHash
    $finalHash = Get-CmFileSha256 -Path $activePath
    if ($finalHash -ne $candidateHash) {
        throw "Post-swap hash verification failed for $activePath (expected $candidateHash, actual $finalHash)."
    }
    Write-CmSwapRecord -Path $RecordPath -Operation 'swap' -ActivePath $activePath `
        -OriginalSha256 $originalHash -CandidateSha256 $candidateHash -BackupPath $recordBackup | Out-Null
    Remove-CmAttemptRecord -RecordPath $RecordPath
    return [pscustomobject]@{ Changed = $true; TargetPath = $activePath; OriginalSha256 = $originalHash; CandidateSha256 = $candidateHash; BackupPath = $recordBackup }
}

function Invoke-CmDllRestore {
    param(
        [Parameter(Mandatory)] [string] $TargetPath,
        [Parameter(Mandatory)] [string] $BackupPath,
        [Parameter(Mandatory)] [string] $RecordPath
    )
    $activePath = Get-CmSanitizedActivePath -Path $TargetPath
    $backupFull = Get-CmSanitizedActivePath -Path $BackupPath
    if (-not (Test-Path -LiteralPath $backupFull -PathType Leaf)) {
        throw "Backup DLL not found: $backupFull"
    }
    if ([string]::Equals($backupFull, $activePath, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw 'Backup path must not be the active DLL path.'
    }
    $recordDir = Split-Path -Path (Get-CmSanitizedActivePath -Path $RecordPath) -Parent
    # Every restore, older named backups included, needs a trusted recorded hash
    # and a matching backup. Valid PE structure alone is never sufficient.
    $trustedHash = Get-CmTrustedBackupHash -BackupPath $backupFull -RecordDir $recordDir
    Assert-CmPortableExecutable -Path $backupFull
    $backupHash = Get-CmFileSha256 -Path $backupFull
    if ($backupHash -ne $trustedHash) {
        throw "Backup hash mismatch for $backupFull (trusted $trustedHash, actual $backupHash) — aborting before restore."
    }
    $currentHash = if (Test-Path -LiteralPath $activePath -PathType Leaf) { Get-CmFileSha256 -Path $activePath } else { 'none' }
    if ($currentHash -eq $backupHash) {
        return [pscustomobject]@{ Changed = $false; TargetPath = $activePath; OriginalSha256 = $currentHash; CandidateSha256 = $backupHash; BackupPath = $backupFull }
    }
    Assert-CpaStopped
    Assert-CoworkerFileNotInUse -Path $activePath
    Write-CmSwapRecord -Path (Get-CmAttemptRecordPath -RecordPath $RecordPath) -Operation 'restore' -ActivePath $activePath `
        -OriginalSha256 $currentHash -CandidateSha256 $backupHash -BackupPath $backupFull | Out-Null
    Invoke-CoworkerAtomicFileReplace -SourcePath $backupFull -TargetPath $activePath -ExpectedSha256 $backupHash
    $finalHash = Get-CmFileSha256 -Path $activePath
    if ($finalHash -ne $backupHash) {
        throw "Post-restore hash verification failed for $activePath (expected $backupHash, actual $finalHash)."
    }
    Write-CmSwapRecord -Path $RecordPath -Operation 'restore' -ActivePath $activePath `
        -OriginalSha256 $currentHash -CandidateSha256 $backupHash -BackupPath $backupFull | Out-Null
    Remove-CmAttemptRecord -RecordPath $RecordPath
    return [pscustomobject]@{ Changed = $true; TargetPath = $activePath; OriginalSha256 = $currentHash; CandidateSha256 = $backupHash; BackupPath = $backupFull }
}

# Downloads a release zip into a caller-owned stage folder, verifies it against its checksum row,
# extracts it and returns the path of the credit-manager.dll inside. Shared by the CLI download
# path and the guided controller, which stages the candidate before any CPA downtime.
function Get-CmVerifiedReleaseCandidate {
    param(
        [Parameter(Mandatory)] [pscustomobject] $Release,
        [Parameter(Mandatory)] [string] $StageDir
    )
    $zipPath = Join-Path $StageDir $Release.AssetName

    Write-Step 'Fetching release checksums and verifying zip'
    $checksumsText = Read-CoworkerWebText -Uri "$($Release.DownloadBase)/checksums.txt" -Label 'checksums.txt'
    $expected = Get-ReleaseChecksumRow -ChecksumsText $checksumsText -AssetName $Release.AssetName
    Save-VerifiedDownload -Url "$($Release.DownloadBase)/$($Release.AssetName)" `
        -Path $zipPath -Label 'Credit Manager release zip' `
        -Verify { Test-FileHash -Path $zipPath -ExpectedSha256 $expected -Label 'Credit Manager release zip' } | Out-Null

    Write-Step 'Extracting DLL'
    $extractDir = Join-Path $StageDir 'extract'
    New-Item -ItemType Directory -Force -Path $extractDir | Out-Null
    Expand-Archive -LiteralPath $zipPath -DestinationPath $extractDir -Force
    $candidate = Get-ChildItem -Path $extractDir -Recurse -Filter 'credit-manager.dll' | Select-Object -First 1
    if (-not $candidate) { throw 'credit-manager.dll missing inside the release zip' }
    Assert-CmPortableExecutable -Path $candidate.FullName
    return $candidate.FullName
}

# A completed swap or restore retires its attempt file; an attempt that survives is an interrupted one.
function Remove-CmAttemptRecord {
    param([Parameter(Mandatory)] [string] $RecordPath)
    $attemptPath = Get-CmAttemptRecordPath -RecordPath $RecordPath
    if (Test-Path -LiteralPath $attemptPath -PathType Leaf) { Remove-Item -LiteralPath $attemptPath -Force }
}

# ---------------------------------------------------------------------------
# Derivation. CPA resolves a relative plugins.dir against its process working
# directory, which is not discoverable from outside (Win32_Process has no CWD
# field). So the derivation works from candidates: every plausible CPA install
# root is checked — read its config.yaml plugins.dir, resolve it, look for an
# existing credit-manager.dll. Exactly one hit wins; zero or several is a hard
# error demanding -CreditTargetPath. The post-restart pricing probe is the
# ground truth: a wrong target still loads the old DLL and fails the probe.
# ---------------------------------------------------------------------------
# Resolves the home directory of the account CPA runs as, because CPA expands
# a leading '~' in plugins.dir against os.UserHomeDir() of ITS process user —
# never the operator running this script. Returns $null when the account or
# profile cannot be established; callers must treat that as an underivable
# candidate rather than guess.
# CPA process/service identification. The released executable is
# cli-proxy-api.exe — a bare 'cpa' substring matches cpa-usage-keeper.exe
# instead, which is exactly the wrong process to learn anything from.
# Identification is by executable name only, never by service display name.
function Test-CpaExecutable {
    param([string] $NameOrPath)
    if (-not $NameOrPath) { return $false }
    $leaf = [IO.Path]::GetFileName(($NameOrPath -replace '"', ''))
    # Exact leaf only: the released binary is cli-proxy-api.exe. Loose aliases
    # match unrelated processes — including cpa-usage-keeper.exe — which is
    # exactly the wrong thing to learn a plugin tree from. The extension is
    # required: an extensionless 'cli-proxy-api' is not the released binary.
    return ($leaf -ceq 'cli-proxy-api.exe')
}

# Home for a SPECIFIC account name. Callers resolve the account belonging to
# the candidate they are evaluating — never "the first CPA process found",
# which can hand process A's profile to process B's config.
function Get-AccountHomeByName {
    param([string] $AccountName)
    if (-not $AccountName) { return $null }
    $accountName = $AccountName
    # Well-known virtual accounts have fixed profiles that never need lookup.
    switch -Regex ($accountName) {
        '^(?i)NT AUTHORITY\\LocalSystem$'  { return 'C:\Windows\System32\config\systemprofile' }
        '^(?i)NT AUTHORITY\\NetworkService$' { return 'C:\Windows\ServiceProfiles\NetworkService' }
        '^(?i)NT AUTHORITY\\LocalService$'   { return 'C:\Windows\ServiceProfiles\LocalService' }
    }
    try {
        $sid = (New-Object System.Security.Principal.NTAccount($accountName)).Translate([System.Security.Principal.SecurityIdentifier]).Value
        $profile = Get-ItemProperty -LiteralPath "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\$sid" -ErrorAction Stop
        if ($profile.ProfileImagePath) { return $profile.ProfileImagePath }
    }
    catch { }
    return $null
}

function Get-PluginsDirFromConfig {
    param(
        [Parameter(Mandatory)] [string] $ConfigPath,
        [Parameter(Mandatory)] [string] $CandidateRoot,
        # Account the candidate's CPA process runs as. Required only for
        # home-relative plugins.dir; without it such a candidate is skipped
        # rather than resolved against the wrong profile.
        [string] $AccountName,
        [string] $ParserPath
    )
    if (-not (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) { return $null }
    # Real YAML semantics from yaml.v3 via the deployment parser: block and flow
    # mappings, quoted scalars with their own escaping rules, comments, nested
    # decoys — all handled by the library CPA itself uses.
    $parsed = Invoke-CoworkerDeployParser -Command 'yaml-plugins-dir' -File $ConfigPath -ParserPath $ParserPath
    $dir = [string]$parsed.dir
    if (-not $dir) {
        # No explicit dir: CPA defaults to 'plugins' relative to the working
        # directory, approximated here by the candidate root.
        return (Join-Path $CandidateRoot 'plugins')
    }
    return (Resolve-DerivedPluginsDir -Dir $dir -CandidateRoot $CandidateRoot -AccountName $AccountName)
}

# Resolves one plugins.dir spelling from the deployment parser's raw value.
function Resolve-DerivedPluginsDir {
    param(
        [Parameter(Mandatory)] [string] $Dir,
        [Parameter(Mandatory)] [string] $CandidateRoot,
        [string] $AccountName
    )
    if ($Dir.StartsWith('~')) {
        # CPA (internal/config/plugin_path.go) resolves a leading '~' against
        # os.UserHomeDir() of the CPA process user — NOT the install root and
        # NOT the operator's profile. Underivable means skip the candidate
        # rather than point at the wrong tree.
        $cpaHome = Get-AccountHomeByName -AccountName $AccountName
        if (-not $cpaHome) {
            Write-Host "  plugins.dir is home-relative but the CPA account home cannot be established — skipping this candidate; pass -CreditTargetPath" -ForegroundColor DarkYellow
            return $null
        }
        return (Join-Path $cpaHome $Dir.Substring(1).TrimStart('/', '\'))
    }
    if ([IO.Path]::IsPathRooted($Dir)) { return $Dir }
    return (Join-Path $CandidateRoot $Dir)
}

function Get-CmDerivedCreditTargets {
    param([string] $ParserPath)
    Write-Step 'Deriving active credit-manager DLL path'

    # CPA honors `--config <path>` on its command line and otherwise reads
    # config.yaml from its process working directory — neither is guaranteed to
    # be the exe directory. So track (configPath, root) pairs: an explicit
    # --config flag wins for that service/process, the exe-dir config.yaml is
    # the fallback approximation. A DLL beside the exe in a tree CPA does not
    # load is exactly the failure this is built to avoid.
    $configCandidates = [System.Collections.Generic.List[object]]::new()
    # Account travels with the candidate: a home-relative plugins.dir must
    # resolve against the profile of the process that OWNS this config, not
    # whichever CPA process happened to be enumerated first.
    $addCandidate = {
        param($configPath, $root, $account)
        $configCandidates.Add([pscustomobject]@{ ConfigPath = $configPath; Root = $root; Account = $account })
    }
    # Tokenization and flag parsing happen in the Go helper: native Windows
    # CommandLineToArgvW semantics for the split, then the SAME stdlib flag
    # package CPA uses — bool flags never consume the next token, value flags
    # consume it unconditionally, unknown flags are a hard error. No regex.
    # The config flag decides WHERE the yaml is read. It does NOT change the
    # root for a relative plugins.dir: CPA (internal/config/plugin_path.go)
    # leaves relative paths relative — they resolve against the process working
    # directory at runtime, approximated by the exe directory regardless of
    # where the config file lives.
    $addFromCommander = {
        param($commandLine, $account, $verifiedExePath)
        if (-not $commandLine) { return }
        # Cheap prefilter: a command line that never mentions the CPA binary is
        # not a candidate and must never reach the parser — its unrelated flags
        # would correctly read as "unsupported" there.
        if ($commandLine -notmatch 'cli-proxy-api') { return }
        $parsed = $null
        try {
            $parsed = Invoke-CoworkerDeployParser -Command 'cpa-command' -Request @{ commandLine = $commandLine } -ParserPath $ParserPath
        }
        catch {
            # Two failure classes, told apart by what the helper REPORTS, not by
            # fragile substring matching. The helper exits 1 with category
            # 'cpa-command-unsupported' when the command line uses flags outside
            # the supported CPA set — that only disqualifies THIS candidate
            # (a newer CPA release must not make the whole tool useless). Every
            # other failure — pin missing, hash mismatch, missing binary, hung
            # child, malformed output — is a TOOL failure: nothing about this
            # deployment can be trusted, so it is fatal.
            $msg = $_.Exception.Message
            if ($msg -match 'cpa-command-unsupported') {
                Write-Host "  a CPA command line uses flags outside the supported set ($msg) — skipping this candidate" -ForegroundColor DarkYellow
                return
            }
            throw
        }
        $exe = ([string]$parsed.executable) -replace '"', ''
        if (-not (Test-CpaExecutable $exe)) { return }
        $exeDir = Split-Path -Path $exe -Parent
        if (-not $exeDir -and $verifiedExePath) {
            # Bare-name invocation: argv[0] carries no directory, but CIM's
            # ExecutablePath is the verified on-disk location — a bare name
            # must not discard the one candidate we can actually resolve.
            $exeDir = Split-Path -Path $verifiedExePath -Parent
        }
        if (-not $exeDir) { return }
        if ($parsed.config) {
            $cfg = [string]$parsed.config
            if ([IO.Path]::IsPathRooted($cfg)) {
                & $addCandidate $cfg $exeDir $account
            }
            # A relative --config resolves against the unknowable process working
            # directory — the config file cannot be located reliably, so this
            # source contributes nothing rather than guessing wrong.
        }
        else {
            & $addCandidate (Join-Path $exeDir 'config.yaml') $exeDir $account
        }
    }

    # Source 1: CPA registered as a service — exe dir plus any --config flag.
    foreach ($svc in @(Get-CimInstance -ClassName Win32_Service -ErrorAction SilentlyContinue)) {
        if (-not $svc.PathName) { continue }
        & $addFromCommander $svc.PathName $svc.StartName $null
    }
    # Source 2: running CPA process — exe dir plus any --config flag, with the
    # account that process actually runs as.
    foreach ($proc in @(Get-CimInstance -ClassName Win32_Process -ErrorAction SilentlyContinue | Where-Object { Test-CpaExecutable $_.Name })) {
        if ($proc.ExecutablePath) {
            $procOwner = $null
            $ownerInfo = Invoke-CimMethod -InputObject $proc -MethodName GetOwner -ErrorAction SilentlyContinue
            if ($ownerInfo -and $ownerInfo.User) {
                $procOwner = if ($ownerInfo.Domain) { "$($ownerInfo.Domain)\$($ownerInfo.User)" } else { $ownerInfo.User }
            }
            & $addFromCommander $proc.CommandLine $procOwner $proc.ExecutablePath
        }
    }
    # Source 3: standard install layout.
    & $addCandidate (Join-Path $script:CpaInstallRoot 'config.yaml') $script:CpaInstallRoot $null

    $hits = [System.Collections.Generic.List[string]]::new()
    $seen = @{}
    foreach ($candidate in $configCandidates) {
        # Deduplicate including account: two processes sharing one exe+config
        # but running as DIFFERENT users resolve a home-relative plugins.dir
        # into different trees — collapsing them would silently pick one.
        $key = "$($candidate.ConfigPath)|$($candidate.Root)|$($candidate.Account)"
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        try {
            $pluginsDir = Get-PluginsDirFromConfig -ConfigPath $candidate.ConfigPath -CandidateRoot $candidate.Root -AccountName $candidate.Account -ParserPath $ParserPath
        }
        catch {
            # A malformed/unreadable config disqualifies THIS candidate only —
            # same rule as an unsupported command line. A TOOL failure still
            # propagates: nothing could be trusted if the parser itself broke.
            $cfgMsg = $_.Exception.Message
            if ($cfgMsg -match 'config-parse|config-unreadable') {
                Write-Host "  candidate $($candidate.ConfigPath): config unreadable/invalid ($cfgMsg) — skipping" -ForegroundColor DarkYellow
                continue
            }
            throw
        }
        if (-not $pluginsDir) { continue }
        # CPA looks in <dir>\windows\amd64 first and only then in <dir> itself.
        foreach ($dll in @((Join-Path $pluginsDir 'windows\amd64\credit-manager.dll'), (Join-Path $pluginsDir 'credit-manager.dll'))) {
            if (Test-Path -LiteralPath $dll -PathType Leaf) {
                Write-Host "  candidate hit: $dll (from config $($candidate.ConfigPath))"
                $hits.Add($dll)
                break
            }
        }
    }
    return @($hits | Select-Object -Unique)
}

function Resolve-CreditTargetPath {
    param([string] $ExplicitPath, [string] $ParserPath)
    if ($ExplicitPath) { return $ExplicitPath }
    $unique = @(Get-CmDerivedCreditTargets -ParserPath $ParserPath)
    if ($unique.Count -eq 1) { return $unique[0] }
    if ($unique.Count -eq 0) {
        throw "No credit-manager.dll found in any candidate CPA plugin tree. Pass -CreditTargetPath explicitly — for a first-time plugin install, provide the full target path of the DLL inside the active plugin directory."
    }
    throw "Ambiguous credit-manager.dll location — found $($unique.Count) candidates:`n$($unique -join "`n")`nPass -CreditTargetPath explicitly to pick one."
}

# A warning about a target, as data: Key and Arguments feed the controller's catalog text, Message is the
# English line the CLI prints.
function New-CmFinding {
    param([Parameter(Mandatory)] [string] $Key, [object[]] $Arguments = @(), [Parameter(Mandatory)] [string] $Message)
    return [pscustomobject]@{ Key = $Key; Arguments = [object[]]$Arguments; Message = $Message }
}

# Validates one resolved target the way CPA would load it: exact file name, no versioned sibling that CPA
# prefers over the unversioned file, and a real PE when the file exists. Returns the full path and the findings.
# A missing folder is reported only when WillCreate is set: the swap creates it when -CreateTarget is given.
function Assert-CmTargetPath {
    param(
        [AllowEmptyString()] [Parameter(Mandatory)] [string] $Path,
        [switch] $AllowMissing,
        [switch] $WillCreate
    )
    $full = Get-CmSanitizedActivePath -Path $Path
    if ((Split-Path -Leaf $full) -cne 'credit-manager.dll') { throw "The target file name must be credit-manager.dll, not '$(Split-Path -Leaf $full)'." }
    $dir = [IO.Path]::GetDirectoryName($full)
    $findings = [System.Collections.Generic.List[object]]::new()
    if ($WillCreate -and -not (Test-Path -LiteralPath $dir -PathType Container)) {
        $findings.Add((New-CmFinding -Key 'loc.warn.pluginFolderMissing' -Arguments @($dir) `
                    -Message "Folder $dir does not exist; it will be created. CPA loads the DLL only from its plugins.dir."))
    }
    # CPA scans <plugins.dir>\windows\amd64 and then <plugins.dir>, one winner across both: a versioned
    # file in either folder beats the unversioned one, and the platform folder beats the root.
    $platformSuffixLength = '/windows/amd64'.Length
    $trimmedDir = $dir.TrimEnd('\', '/')
    $inPlatformDir = $trimmedDir.Replace('\', '/').EndsWith('/windows/amd64', [StringComparison]::OrdinalIgnoreCase)
    if ($inPlatformDir) {
        $platformDir = $dir
        $rootDir = $trimmedDir.Substring(0, $trimmedDir.Length - $platformSuffixLength)
    }
    else {
        $rootDir = $dir
        $platformDir = Join-Path (Join-Path $dir 'windows') 'amd64'
    }
    foreach ($scanDir in @($platformDir, $rootDir)) {
        if (-not (Test-Path -LiteralPath $scanDir -PathType Container)) { continue }
        $versioned = @(Get-ChildItem -LiteralPath $scanDir -Filter 'credit-manager-v*.dll' -File -ErrorAction SilentlyContinue)
        if ($versioned.Count -gt 0) {
            $findings.Add((New-CmFinding -Key 'loc.warn.pluginVersionedFile' -Arguments @($versioned[0].Name, $scanDir) `
                        -Message "CPA will keep loading the versioned file $($versioned[0].Name) in $scanDir over credit-manager.dll — this swap will not change what CPA loads."))
        }
    }
    if (-not $inPlatformDir -and (Test-Path -LiteralPath (Join-Path $platformDir 'credit-manager.dll') -PathType Leaf)) {
        $platformDll = Join-Path $platformDir 'credit-manager.dll'
        $findings.Add((New-CmFinding -Key 'loc.warn.pluginShadowed' -Arguments @($platformDll, $full) `
                    -Message "CPA will keep loading $platformDll before $full — this swap will not change what CPA loads."))
    }
    if (Test-Path -LiteralPath $full -PathType Leaf) { Assert-CmPortableExecutable -Path $full }
    elseif (-not $AllowMissing) { throw "Target $full does not exist." }
    return [pscustomobject]@{ Path = $full; Findings = $findings.ToArray() }
}


if ($FunctionsOnly) { return }

Assert-Pwsh7

# Validated before any path derivation or filesystem work. Restore needs no
# release, so the tag is only required (and checked) for the download path.
$creditRelease = $null
if (-not $RestoreBackup) {
    if (-not $CreditManagerVersion) {
        throw 'Downloading a DLL requires an explicit -CreditManagerVersion release tag (for example v1.10.2). Keeper pins no plugin version. Use -RestoreBackup to restore without one.'
    }
    $creditRelease = Resolve-CreditManagerRelease -Version $CreditManagerVersion
}

Assert-Administrator
Enter-CoworkerOperationLock
try {

if (-not $CreditTargetPath) { $CreditTargetPath = Resolve-CreditTargetPath -ParserPath $ParserPath }
# Sanitize BEFORE any path-derived record or file work: a path with control
# characters could otherwise break the swap record's line grammar or point at
# something other than the intended active DLL.
$targetCheck = Assert-CmTargetPath -Path $CreditTargetPath -AllowMissing -WillCreate:($CreateTarget -and -not $RestoreBackup)
foreach ($finding in @($targetCheck.Findings)) { Write-Warning $finding.Message }
$CreditTargetPath = $targetCheck.Path
if (-not (Test-Path -LiteralPath $CreditTargetPath -PathType Leaf) -and -not $RestoreBackup) {
    if ($CreateTarget) {
        Write-Host "  $CreditTargetPath does not exist — the swap creates it (first-time plugin install)" -ForegroundColor DarkYellow
    }
    else {
        throw "Target $CreditTargetPath does not exist. Refusing to write into a tree CPA may not even load — pass the correct active path, or add -CreateTarget for a first-time plugin install."
    }
}
Write-Host "  target: $CreditTargetPath"

$targetDir = Split-Path -LiteralPath $CreditTargetPath
$backupDir = Join-Path $targetDir '.backup'
$swapRecordPath = Join-Path $targetDir 'credit-manager.swap-record.txt'

if ($RestoreBackup) {
    if (-not (Test-Path -LiteralPath $backupDir -PathType Container)) {
        throw "No .backup folder at $backupDir — nothing to restore."
    }
    if ($BackupName) {
        $backupFile = Join-Path $backupDir $BackupName
        if (-not (Test-Path -LiteralPath $backupFile -PathType Leaf)) {
            throw "Backup $BackupName not found in $backupDir. Available: $((Get-ChildItem -LiteralPath $backupDir -Filter 'credit-manager-*.dll' | ForEach-Object Name) -join ', ')"
        }
    }
    else {
        # Newest by CREATION time, not write time and not filename (#9): a copy
        # preserves the source DLL's write time, so LastWriteTimeUtc orders by
        # when the ORIGINAL was built — not when the backup was taken. Ties are
        # ambiguous on purpose: the operator picks with -BackupName.
        $candidates = @(Get-ChildItem -LiteralPath $backupDir -Filter 'credit-manager-*.dll' |
            Sort-Object CreationTimeUtc -Descending)
        if ($candidates.Count -eq 0) { throw "No credit-manager backups in $backupDir." }
        if ($candidates.Count -gt 1 -and $candidates[0].CreationTimeUtc -eq $candidates[1].CreationTimeUtc) {
            throw "Multiple backups share the newest creation time — chronology is unknowable; pass -BackupName explicitly. Candidates: $($candidates[0].Name), $($candidates[1].Name)"
        }
        $backupFile = $candidates[0].FullName
    }
    Write-Step "Restoring Credit Manager DLL from $backupFile"
    # Invoke-CmDllRestore enforces the CPA stop gate before touching the record or bytes.
    $restoreResult = Invoke-CmDllRestore -TargetPath $CreditTargetPath -BackupPath $backupFile -RecordPath $swapRecordPath
    Write-Host "  swap record: $swapRecordPath"
    if ($restoreResult.Changed) {
        Remove-CmLegacyDeclarationQuietly
        Write-Host 'Credit Manager DLL restored. Start CPA and pass the pricing gate before running Coworker — the probe is the proof the right DLL is live.' -ForegroundColor Green
    }
    else {
        Write-Host 'No change: the live Credit Manager DLL is already byte-identical to the selected backup. Nothing was written.' -ForegroundColor Green
    }
    return
}

Write-Step "Downloading credit-manager $($creditRelease.Version) release"
$stageDir = Join-Path $env:TEMP ('cm-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $stageDir | Out-Null
try {
    $candidatePath = Get-CmVerifiedReleaseCandidate -Release $creditRelease -StageDir $stageDir

    # No-op detection before any backup or stop gate: identical bytes mean there
    # is nothing to swap and no backup should be burned on a no-op.
    $candidateHash = Get-CmFileSha256 -Path $candidatePath
    if (Test-Path -LiteralPath $CreditTargetPath -PathType Leaf) {
        $targetHash = Get-CmFileSha256 -Path $CreditTargetPath
        if ($candidateHash -eq $targetHash) {
            Write-Host 'No change: the live Credit Manager DLL is already byte-identical to the requested release. Nothing was backed up, swapped or recorded.' -ForegroundColor Green
            return
        }
        # Planned name only: the backup is created by Invoke-CmDllSwap after the
        # CPA stop gate. The exclusive copy never overwrites an existing backup.
        $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
        $backupFile = Join-Path $backupDir "credit-manager-$stamp.dll"
        if (Test-Path -LiteralPath $backupFile) {
            $backupFile = Join-Path $backupDir ("credit-manager-$stamp-" + [guid]::NewGuid().ToString('N').Substring(0, 6) + '.dll')
        }
    }
    else {
        # First-time install: there is no previous DLL to preserve.
        $backupFile = '(none)'
    }

    Write-Step "Swapping DLL at $CreditTargetPath"
    $swapResult = Invoke-CmDllSwap -TargetPath $CreditTargetPath -CandidatePath $candidatePath -BackupPath $backupFile -RecordPath $swapRecordPath
    if (-not $swapResult.Changed) {
        Write-Host 'No change: the live Credit Manager DLL is already byte-identical to the requested release.' -ForegroundColor Green
        return
    }
}
finally {
    Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
}

Remove-CmLegacyDeclarationQuietly
Write-Host ''
Write-Host 'Credit Manager DLL updated.' -ForegroundColor Green
Write-Host "  target: $CreditTargetPath"
Write-Host "  backup: $backupFile"
Write-Host "  record: $swapRecordPath"
Write-Host 'Next: start CPA and pass the pricing/effective gate. The probe is the ground truth — a wrong target would still serve the old plugin.'
}
finally {
    Exit-CoworkerOperationLock
}
