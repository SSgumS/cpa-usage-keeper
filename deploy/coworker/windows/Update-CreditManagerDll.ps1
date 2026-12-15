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
    [string] $ParserPath
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'CoworkerKeeper.Common.ps1')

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

function Resolve-CreditTargetPath {
    if ($CreditTargetPath) {
        return $CreditTargetPath
    }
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
    & $addCandidate 'C:\Program Files\CLIProxyAPI\config.yaml' 'C:\Program Files\CLIProxyAPI' $null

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
        $dll = Join-Path $pluginsDir 'windows\amd64\credit-manager.dll'
        if (Test-Path -LiteralPath $dll -PathType Leaf) {
            Write-Host "  candidate hit: $dll (from config $($candidate.ConfigPath))"
            $hits.Add($dll)
        }
    }
    $unique = @($hits | Select-Object -Unique)
    if ($unique.Count -eq 1) {
        return $unique[0]
    }
    if ($unique.Count -eq 0) {
        throw "No credit-manager.dll found in any candidate CPA plugin tree. Pass -CreditTargetPath explicitly — for a first-time plugin install, provide the full target path of the DLL inside the active plugin directory."
    }
    throw "Ambiguous credit-manager.dll location — found $($unique.Count) candidates:`n$($unique -join "`n")`nPass -CreditTargetPath explicitly to pick one."
}

if (-not $CreditTargetPath) {
    $CreditTargetPath = Resolve-CreditTargetPath
}
if (-not (Test-Path -LiteralPath $CreditTargetPath -PathType Leaf) -and -not $RestoreBackup) {
    if ($CreateTarget) {
        # LiteralPath alone already returns the parent; -Parent is not valid
        # in the LiteralPath parameter set (throws on pwsh 7).
        $newDir = Split-Path -LiteralPath $CreditTargetPath
        if (-not (Test-Path -LiteralPath $newDir -PathType Container)) {
            throw "Directory $newDir does not exist either. Create the plugin directory (or pass the correct active path) — refusing to invent a tree CPA will not load."
        }
        Write-Host "  $CreditTargetPath does not exist — creating it (first-time plugin install)" -ForegroundColor DarkYellow
    }
    else {
        throw "Target $CreditTargetPath does not exist. Refusing to write into a tree CPA may not even load — pass the correct active path, or add -CreateTarget for a first-time plugin install."
    }
}
Write-Host "  target: $CreditTargetPath"

$targetDir = Split-Path -LiteralPath $CreditTargetPath
$backupDir = Join-Path $targetDir '.backup'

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
    Copy-Item -LiteralPath $backupFile -Destination $CreditTargetPath -Force -ErrorAction Stop
    Write-Host 'Credit Manager DLL restored. Start CPA and pass the pricing gate before running Coworker — the probe is the proof the right DLL is live.' -ForegroundColor Green
    return
}

Write-Step "Downloading credit-manager $($creditRelease.Version) release"
$zipPath = Join-Path $env:TEMP $creditRelease.AssetName

Write-Step 'Fetching release checksums and verifying zip'
$checksumsText = (Invoke-WebRequest -Uri "$($creditRelease.DownloadBase)/checksums.txt" -UseBasicParsing).Content
$expected = Get-ReleaseChecksumRow -ChecksumsText $checksumsText -AssetName $creditRelease.AssetName
Save-VerifiedDownload -Url "$($creditRelease.DownloadBase)/$($creditRelease.AssetName)" `
    -Path $zipPath -Label 'Credit Manager release zip' `
    -Verify { Test-FileHash -Path $zipPath -ExpectedSha256 $expected -Label 'Credit Manager release zip' } | Out-Null

Write-Step 'Extracting DLL'
$stageDir = Join-Path $env:TEMP ('cm-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $stageDir | Out-Null
try {
    Expand-Archive -LiteralPath $zipPath -DestinationPath $stageDir -Force
    $candidate = Get-ChildItem -Path $stageDir -Recurse -Filter 'credit-manager.dll' | Select-Object -First 1
    if (-not $candidate) { throw 'credit-manager.dll missing inside the release zip' }

    # No-op detection: identical bytes means there is nothing to swap, and no
    # backup should be burned on a no-op.
    $candidateHash = (Get-FileHash -LiteralPath $candidate.FullName -Algorithm SHA256).Hash
    if (Test-Path -LiteralPath $CreditTargetPath -PathType Leaf) {
        $targetHash = (Get-FileHash -LiteralPath $CreditTargetPath -Algorithm SHA256).Hash
        if ($candidateHash -eq $targetHash) {
            Write-Host 'Target DLL is already byte-identical to the requested release — nothing to do.' -ForegroundColor Green
            return
        }

        Write-Step "Backing up current DLL into $backupDir"
        New-Item -ItemType Directory -Force -Path $backupDir | Out-Null
        # Exclusive create: Test-Path-then-copy has a race where two invocations
        # pick the same absent name and one silently overwrites the other's
        # backup. [IO.File]::Copy with overwrite=false fails instead, and the
        # collision path then earns a unique suffix.
        $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
        $backupFile = Join-Path $backupDir "credit-manager-$stamp.dll"
        try {
            [IO.File]::Copy($CreditTargetPath, $backupFile, $false)
            # Copy preserves the source's write time but NOT creation time;
            # restore ordering relies on creation time meaning "when this
            # backup was taken", so stamp it explicitly right after creation.
            [IO.File]::SetCreationTimeUtc($backupFile, [DateTime]::UtcNow)
        }
        catch [System.IO.IOException] {
            $backupFile = Join-Path $backupDir ("credit-manager-$stamp-" + [guid]::NewGuid().ToString('N').Substring(0, 6) + '.dll')
            [IO.File]::Copy($CreditTargetPath, $backupFile, $false)
            # Copy preserves the source's write time but NOT creation time;
            # restore ordering relies on creation time meaning "when this
            # backup was taken", so stamp it explicitly right after creation.
            [IO.File]::SetCreationTimeUtc($backupFile, [DateTime]::UtcNow)
        }
    }
    else {
        # First-time install: there is no previous DLL to preserve.
        $backupFile = '(none — first install)'
    }

    Write-Step "Swapping DLL at $CreditTargetPath"
    Copy-Item -LiteralPath $candidate.FullName -Destination $CreditTargetPath -Force -ErrorAction Stop
}
finally {
    Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host 'Credit Manager DLL updated.' -ForegroundColor Green
Write-Host "  target: $CreditTargetPath"
Write-Host "  backup: $backupFile"
Write-Host 'Next: start CPA and pass the pricing/effective gate. The probe is the ground truth — a wrong target would still serve the old plugin.'
