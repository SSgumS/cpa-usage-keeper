<#
.SYNOPSIS
    Offline lifecycle safety tests for Upgrade, Rollback and the Credit Manager
    DLL swap. Real temp-directory fixtures, a faked CIM process/service table and
    fake service operations for recovery flows. No live service, DLL, network or
    admin rights are touched.

.EXAMPLE
    pwsh -NoProfile -File deploy/coworker/windows/tests/Test-CoworkerLifecycleSafety.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$windowsDir = Split-Path -Parent $PSScriptRoot
. (Join-Path $windowsDir 'CoworkerKeeper.Common.ps1')
. (Join-Path $windowsDir 'Update-CreditManagerDll.ps1') -FunctionsOnly
. (Join-Path $windowsDir 'Upgrade-CoworkerKeeper.ps1') -FunctionsOnly
. (Join-Path $windowsDir 'Rollback-CoworkerKeeper.ps1') -FunctionsOnly

$script:failed = 0
$script:passed = 0
function Check {
    param([string] $Name, [scriptblock] $Body)
    try {
        & $Body
        $script:passed++
    }
    catch {
        $script:failed++
        Write-Host "FAIL  $Name - $($_.Exception.Message)" -ForegroundColor Red
    }
}
function Expect {
    param([bool] $Condition, [string] $Message)
    if (-not $Condition) { throw $Message }
}
function Expect-Throw {
    param([scriptblock] $Action, [string] $Message)
    $threw = $false
    try { & $Action | Out-Null } catch { $threw = $true }
    if (-not $threw) { throw $Message }
}
function New-TempRoot {
    $root = Join-Path ([IO.Path]::GetTempPath()) ('coworker-lifecycle-test-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $root | Out-Null
    return $root
}
function Get-Sha256 {
    param([string] $Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

# Minimal PE-shaped image: MZ header, e_lfanew at 0x80, PE\0\0 signature, then a tag.
function New-TestPeBytes {
    param([Parameter(Mandatory)] [string] $Tag)
    $bytes = New-Object byte[] 0x84
    $bytes[0] = 0x4D
    $bytes[1] = 0x5A
    $bytes[0x3C] = 0x80
    $bytes[0x80] = 0x50
    $bytes[0x81] = 0x45
    return [byte[]]($bytes + [Text.Encoding]::ASCII.GetBytes($Tag))
}
function Write-TestDll {
    param([string] $Path, [string] $Tag)
    [IO.File]::WriteAllBytes($Path, (New-TestPeBytes -Tag $Tag))
}
function Get-TestDllTag {
    param([string] $Path)
    $bytes = [IO.File]::ReadAllBytes($Path)
    return [Text.Encoding]::ASCII.GetString($bytes, 0x84, $bytes.Length - 0x84)
}
function New-DllFixture {
    $root = New-TempRoot
    $dir = Join-Path $root 'plugins'
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    return [pscustomobject]@{
        Root      = $root
        Dir       = $dir
        Target    = Join-Path $dir 'credit-manager.dll'
        Candidate = Join-Path $root 'candidate.dll'
        BackupDir = Join-Path $dir '.backup'
        Record    = Join-Path $dir 'credit-manager.swap-record.txt'
    }
}
# Creates a backup the way the swap does (PE bytes, ledger entry) for restore tests.
function Add-TrustedBackup {
    param($Fx, [string] $Name, [string] $Tag)
    New-Item -ItemType Directory -Force -Path $Fx.BackupDir | Out-Null
    $backup = Join-Path $Fx.BackupDir $Name
    Write-TestDll -Path $backup -Tag $Tag
    Add-CmBackupLedgerEntry -RecordDir $Fx.Dir -BackupName $Name -Sha256 (Get-Sha256 $backup)
    return $backup
}

# Fake CIM table: the updater's Assert-CpaStopped reads Win32_Process and
# Win32_Service through Get-CimInstance. This function shadows the cmdlet.
$script:cimFixture = $null
function Set-CimFixture {
    param([object[]] $Processes = @(), [object[]] $Services = @(), [switch] $Unreadable)
    $script:cimFixture = [pscustomobject]@{
        Processes  = @($Processes)
        Services   = @($Services)
        Unreadable = [bool]$Unreadable
    }
}
function Get-CimInstance {
    param([string] $ClassName, [string] $Filter)
    if ($script:cimFixture.Unreadable) { throw 'WMI repository unavailable' }
    switch ($ClassName) {
        'Win32_Process' { return $script:cimFixture.Processes }
        'Win32_Service' { return $script:cimFixture.Services }
        default { throw "unexpected CIM class $ClassName" }
    }
}
$runningCpa = [pscustomobject]@{ ProcessId = 4242; Name = 'cli-proxy-api.exe' }
Set-CimFixture

# --- Atomic replace (real Common helper) ------------------------------------
Check 'atomic replace swaps bytes and leaves no temp file' {
    $root = New-TempRoot
    try {
        $target = Join-Path $root 'credit-manager.dll'
        $source = Join-Path $root 'new.dll'
        [IO.File]::WriteAllText($target, 'OLD-BYTES')
        [IO.File]::WriteAllText($source, 'NEW-BYTES')
        Invoke-CoworkerAtomicFileReplace -SourcePath $source -TargetPath $target
        Expect ([IO.File]::ReadAllText($target) -ceq 'NEW-BYTES') "target has '$([IO.File]::ReadAllText($target))'"
        $leftovers = @(Get-ChildItem -LiteralPath $root -Force | Where-Object { $_.Name -like '.credit-manager.dll.tmp-*' })
        Expect ($leftovers.Count -eq 0) "temp files left behind: $($leftovers.Name -join ', ')"
    }
    finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}
Check 'atomic replace with a missing source keeps old bytes' {
    $root = New-TempRoot
    try {
        $target = Join-Path $root 'credit-manager.dll'
        [IO.File]::WriteAllText($target, 'OLD-BYTES')
        Expect-Throw { Invoke-CoworkerAtomicFileReplace -SourcePath (Join-Path $root 'missing.dll') -TargetPath $target } 'missing source did not fail'
        Expect ([IO.File]::ReadAllText($target) -ceq 'OLD-BYTES') 'target changed on failed replace'
    }
    finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}
Check 'atomic replace rejects a source hash mismatch before moving' {
    $root = New-TempRoot
    try {
        $target = Join-Path $root 'credit-manager.dll'
        $source = Join-Path $root 'new.dll'
        [IO.File]::WriteAllText($target, 'OLD-BYTES')
        [IO.File]::WriteAllText($source, 'NEW-BYTES')
        Expect-Throw { Invoke-CoworkerAtomicFileReplace -SourcePath $source -TargetPath $target -ExpectedSha256 ('0' * 64) } 'hash mismatch did not throw'
        Expect ([IO.File]::ReadAllText($target) -ceq 'OLD-BYTES') 'target changed after hash mismatch'
    }
    finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}

# --- Active path and records -----------------------------------------------
Check 'sanitized active path rejects empty and control-character paths' {
    foreach ($bad in @('', '   ', "C:\plugins\credit-manager.dll`noperation=evil", "C:\plugins\credit`0-manager.dll")) {
        Expect-Throw { Get-CmSanitizedActivePath -Path $bad } "bad active path accepted: '$($bad -replace "`n", '\n' -replace "`0", '\0')'"
    }
}
Check 'swap record round-trips UTF-8 LF fields without BOM or CR' {
    $root = New-TempRoot
    try {
        $record = Join-Path $root 'credit-manager.swap-record.txt'
        Write-CmSwapRecord -Path $record -Operation 'swap' -ActivePath (Join-Path $root 'plugins/credit-manager.dll') `
            -OriginalSha256 ('a' * 64) -CandidateSha256 ('b' * 64) -BackupPath (Join-Path $root 'plugins/.backup/credit-manager-1.dll') | Out-Null
        $bytes = [IO.File]::ReadAllBytes($record)
        Expect (-not ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)) 'record has BOM'
        Expect ([System.Text.Encoding]::UTF8.GetString($bytes) -notmatch "`r") 'record has CR'
        $parsed = Read-CmSwapRecord -Path $record
        Expect ($parsed.Fields['original_sha256'] -ceq ('a' * 64)) 'original hash missing'
        Expect ($parsed.Fields['candidate_sha256'] -ceq ('b' * 64)) 'candidate hash missing'
    }
    finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}

# --- CPA stop gate (fail closed) -------------------------------------------
Check 'CPA stop gate refuses while cli-proxy-api.exe runs' {
    Set-CimFixture -Processes @($runningCpa)
    try { Expect-Throw { Assert-CpaStopped } 'running CPA passed the stop gate' }
    finally { Set-CimFixture }
}
Check 'CPA stop gate refuses while the CPA service is not stopped' {
    Set-CimFixture -Services @([pscustomobject]@{ Name = 'CLIProxyAPI'; State = 'Running'; PathName = '"C:\Program Files\CLIProxyAPI\cli-proxy-api.exe" -config x' })
    try { Expect-Throw { Assert-CpaStopped } 'running CPA service passed the stop gate' }
    finally { Set-CimFixture }
}
Check 'CPA stop gate fails closed when the process table is unreadable' {
    Set-CimFixture -Unreadable
    try { Expect-Throw { Assert-CpaStopped } 'unreadable process table passed the stop gate' }
    finally { Set-CimFixture }
}

# --- Swap ------------------------------------------------------------------
Check 'swap backs up the original, trusts it in the ledger, replaces the DLL and records success' {
    $fx = New-DllFixture
    try {
        Write-TestDll -Path $fx.Target -Tag 'OLD'
        Write-TestDll -Path $fx.Candidate -Tag 'NEW'
        $backup = Join-Path $fx.BackupDir 'credit-manager-20260101-000000.dll'
        $result = Invoke-CmDllSwap -TargetPath $fx.Target -CandidatePath $fx.Candidate -BackupPath $backup -RecordPath $fx.Record
        Expect ($result.Changed -eq $true) 'swap not reported as changed'
        Expect ((Get-TestDllTag $fx.Target) -ceq 'NEW') 'target does not hold the candidate bytes'
        Expect ((Get-TestDllTag $backup) -ceq 'OLD') 'backup does not hold the original bytes'
        $ledger = Read-CmBackupLedger -Path (Get-CmBackupLedgerPath -RecordDir $fx.Dir)
        Expect ($ledger['credit-manager-20260101-000000.dll'] -ceq (Get-Sha256 $backup)) 'ledger does not trust the backup hash'
        $success = Read-CmSwapRecord -Path $fx.Record
        Expect ($success.Fields['operation'] -ceq 'swap') 'success record not written after verification'
        Expect ($success.Fields['original_sha256'] -ceq (Get-Sha256 $backup)) 'original hash not recorded'
        Expect ($success.Fields['candidate_sha256'] -ceq (Get-Sha256 $fx.Candidate)) 'candidate hash not recorded'
    }
    finally { Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue }
}
Check 'ledger entry is durable before the live DLL is replaced' {
    $fx = New-DllFixture
    $originalReplace = ${function:Invoke-CoworkerAtomicFileReplace}
    try {
        Write-TestDll -Path $fx.Target -Tag 'OLD'
        Write-TestDll -Path $fx.Candidate -Tag 'NEW'
        $backup = Join-Path $fx.BackupDir 'credit-manager-20260101-000000.dll'
        $script:ledgerAtReplace = $null
        $script:ledgerDir = $fx.Dir
        ${function:Invoke-CoworkerAtomicFileReplace} = {
            param([string] $SourcePath, [string] $TargetPath, [string] $ExpectedSha256, [string] $BackupPath)
            $script:ledgerAtReplace = Read-CmBackupLedger -Path (Get-CmBackupLedgerPath -RecordDir $script:ledgerDir)
            & $originalReplace -SourcePath $SourcePath -TargetPath $TargetPath -ExpectedSha256 $ExpectedSha256
        }
        Invoke-CmDllSwap -TargetPath $fx.Target -CandidatePath $fx.Candidate -BackupPath $backup -RecordPath $fx.Record | Out-Null
        Expect ($null -ne $script:ledgerAtReplace -and $script:ledgerAtReplace.ContainsKey('credit-manager-20260101-000000.dll')) 'ledger entry missing at the moment of replacement'
    }
    finally {
        ${function:Invoke-CoworkerAtomicFileReplace} = $originalReplace
        Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue
    }
}
Check 'swap with an identical candidate is a reported no-op that writes nothing' {
    $fx = New-DllFixture
    try {
        Write-TestDll -Path $fx.Target -Tag 'SAME'
        Write-TestDll -Path $fx.Candidate -Tag 'SAME'
        $backup = Join-Path $fx.BackupDir 'credit-manager-20260101-000000.dll'
        $result = Invoke-CmDllSwap -TargetPath $fx.Target -CandidatePath $fx.Candidate -BackupPath $backup -RecordPath $fx.Record
        Expect ($result.Changed -eq $false) 'identical candidate reported as changed'
        Expect (-not (Test-Path -LiteralPath $backup)) 'backup written for a no-op'
        Expect (-not (Test-Path -LiteralPath $fx.Record)) 'success record written for a no-op'
        Expect (-not (Test-Path -LiteralPath (Get-CmAttemptRecordPath -RecordPath $fx.Record))) 'attempt written for a no-op'
        Expect (-not (Test-Path -LiteralPath (Get-CmBackupLedgerPath -RecordDir $fx.Dir))) 'ledger written for a no-op'
    }
    finally { Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue }
}
Check 'refused pre-stop swap keeps the last successful record and writes only the attempt' {
    $fx = New-DllFixture
    try {
        Write-TestDll -Path $fx.Target -Tag 'OLD'
        Write-TestDll -Path $fx.Candidate -Tag 'NEW'
        Write-CmSwapRecord -Path $fx.Record -Operation 'swap' -ActivePath $fx.Target `
            -OriginalSha256 ('a' * 64) -CandidateSha256 ('b' * 64) -BackupPath (Join-Path $fx.BackupDir 'credit-manager-prior.dll') | Out-Null
        $successBefore = [IO.File]::ReadAllText($fx.Record)
        $backup = Join-Path $fx.BackupDir 'credit-manager-20260101-000000.dll'
        Set-CimFixture -Processes @($runningCpa)
        Expect-Throw { Invoke-CmDllSwap -TargetPath $fx.Target -CandidatePath $fx.Candidate -BackupPath $backup -RecordPath $fx.Record } 'swap proceeded while CPA ran'
        Expect ([IO.File]::ReadAllText($fx.Record) -ceq $successBefore) 'last successful swap record was overwritten by a refused attempt'
        $attempt = Read-CmSwapRecord -Path (Get-CmAttemptRecordPath -RecordPath $fx.Record)
        Expect ($attempt.Fields['candidate_sha256'] -ceq (Get-Sha256 $fx.Candidate)) 'attempt does not record the intended candidate'
        Expect ((Get-TestDllTag $fx.Target) -ceq 'OLD') 'target mutated while CPA ran'
        Expect (-not (Test-Path -LiteralPath $backup)) 'backup taken before the stop gate passed'
    }
    finally {
        Set-CimFixture
        Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue
    }
}
Check 'swap fails closed when the process table cannot be read' {
    $fx = New-DllFixture
    try {
        Write-TestDll -Path $fx.Target -Tag 'OLD'
        Write-TestDll -Path $fx.Candidate -Tag 'NEW'
        $backup = Join-Path $fx.BackupDir 'credit-manager-20260101-000000.dll'
        Set-CimFixture -Unreadable
        Expect-Throw { Invoke-CmDllSwap -TargetPath $fx.Target -CandidatePath $fx.Candidate -BackupPath $backup -RecordPath $fx.Record } 'swap proceeded with an unreadable process table'
        Expect ((Get-TestDllTag $fx.Target) -ceq 'OLD') 'target mutated'
        Expect (-not (Test-Path -LiteralPath $backup)) 'backup taken without proof CPA is stopped'
    }
    finally {
        Set-CimFixture
        Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue
    }
}
Check 'swap refuses to overwrite an existing backup name' {
    $fx = New-DllFixture
    try {
        Write-TestDll -Path $fx.Target -Tag 'OLD'
        Write-TestDll -Path $fx.Candidate -Tag 'NEW'
        $backup = Add-TrustedBackup -Fx $fx -Name 'credit-manager-20260101-000000.dll' -Tag 'PRIOR'
        Expect-Throw { Invoke-CmDllSwap -TargetPath $fx.Target -CandidatePath $fx.Candidate -BackupPath $backup -RecordPath $fx.Record } 'swap overwrote an existing backup'
        Expect ((Get-TestDllTag $backup) -ceq 'PRIOR') 'existing backup overwritten'
        Expect ((Get-TestDllTag $fx.Target) -ceq 'OLD') 'target mutated'
    }
    finally { Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue }
}

# --- Restore (trusted hash required for every backup) -----------------------
Check 'restore of a ledger-trusted backup replaces the DLL and records success' {
    $fx = New-DllFixture
    try {
        Write-TestDll -Path $fx.Target -Tag 'NEW'
        $backup = Add-TrustedBackup -Fx $fx -Name 'credit-manager-20260101-000000.dll' -Tag 'OLD'
        $result = Invoke-CmDllRestore -TargetPath $fx.Target -BackupPath $backup -RecordPath $fx.Record
        Expect ($result.Changed -eq $true) 'restore not reported as changed'
        Expect ((Get-TestDllTag $fx.Target) -ceq 'OLD') 'restore did not replace the DLL bytes'
        Expect ((Read-CmSwapRecord -Path $fx.Record).Fields['operation'] -ceq 'restore') 'success record not written after restore'
    }
    finally { Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue }
}
Check 'restore of an older named backup works when the ledger trusts it' {
    $fx = New-DllFixture
    try {
        Write-TestDll -Path $fx.Target -Tag 'NEW'
        $older = Add-TrustedBackup -Fx $fx -Name 'credit-manager-20251201-000000.dll' -Tag 'OLDER'
        $newer = Add-TrustedBackup -Fx $fx -Name 'credit-manager-20260101-000000.dll' -Tag 'NEWER'
        Expect ($null -ne $newer) 'fixture'
        $result = Invoke-CmDllRestore -TargetPath $fx.Target -BackupPath $older -RecordPath $fx.Record
        Expect ($result.Changed -eq $true) 'older trusted restore not applied'
        Expect ((Get-TestDllTag $fx.Target) -ceq 'OLDER') 'older backup bytes not restored'
    }
    finally { Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue }
}
Check 'restore refuses a valid-PE backup that has no trusted ledger hash' {
    $fx = New-DllFixture
    try {
        Write-TestDll -Path $fx.Target -Tag 'NEW'
        New-Item -ItemType Directory -Force -Path $fx.BackupDir | Out-Null
        $untrusted = Join-Path $fx.BackupDir 'credit-manager-20251201-000000.dll'
        Write-TestDll -Path $untrusted -Tag 'OLDER'
        Expect-Throw { Invoke-CmDllRestore -TargetPath $fx.Target -BackupPath $untrusted -RecordPath $fx.Record } 'restored a backup with no trusted hash'
        Expect ((Get-TestDllTag $fx.Target) -ceq 'NEW') 'target mutated by an untrusted restore'
    }
    finally { Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue }
}
Check 'restore refuses a valid-PE backup whose bytes were tampered after it was trusted' {
    $fx = New-DllFixture
    try {
        Write-TestDll -Path $fx.Target -Tag 'NEW'
        $backup = Add-TrustedBackup -Fx $fx -Name 'credit-manager-20260101-000000.dll' -Tag 'OLD'
        Write-TestDll -Path $backup -Tag 'TAMPERED'
        Expect-Throw { Invoke-CmDllRestore -TargetPath $fx.Target -BackupPath $backup -RecordPath $fx.Record } 'restored tampered bytes that still carry a valid PE header'
        Expect ((Get-TestDllTag $fx.Target) -ceq 'NEW') 'target mutated by a tampered restore'
    }
    finally { Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue }
}
Check 'restore refuses a backup outside the .backup folder' {
    $fx = New-DllFixture
    try {
        Write-TestDll -Path $fx.Target -Tag 'NEW'
        $backup = Add-TrustedBackup -Fx $fx -Name 'credit-manager-20260101-000000.dll' -Tag 'OLD'
        $elsewhere = Join-Path $fx.Root 'credit-manager-20260101-000000.dll'
        Copy-Item -LiteralPath $backup -Destination $elsewhere
        Expect-Throw { Invoke-CmDllRestore -TargetPath $fx.Target -BackupPath $elsewhere -RecordPath $fx.Record } 'restored a backup from outside .backup'
    }
    finally { Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue }
}
Check 'restore with a backup identical to the live DLL is a reported no-op that leaves the success record alone' {
    $fx = New-DllFixture
    try {
        Write-TestDll -Path $fx.Target -Tag 'OLD'
        $backup = Add-TrustedBackup -Fx $fx -Name 'credit-manager-20260101-000000.dll' -Tag 'OLD'
        Write-CmSwapRecord -Path $fx.Record -Operation 'swap' -ActivePath $fx.Target `
            -OriginalSha256 (Get-Sha256 $backup) -CandidateSha256 (Get-Sha256 $fx.Target) -BackupPath $backup | Out-Null
        $before = [IO.File]::ReadAllText($fx.Record)
        $result = Invoke-CmDllRestore -TargetPath $fx.Target -BackupPath $backup -RecordPath $fx.Record
        Expect ($result.Changed -eq $false) 'identical restore reported as changed'
        Expect ([IO.File]::ReadAllText($fx.Record) -ceq $before) 'success record rewritten by a no-op'
    }
    finally { Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue }
}
Check 'restore refuses while CPA runs and leaves the DLL and success record untouched' {
    $fx = New-DllFixture
    try {
        Write-TestDll -Path $fx.Target -Tag 'NEW'
        $backup = Add-TrustedBackup -Fx $fx -Name 'credit-manager-20260101-000000.dll' -Tag 'OLD'
        Write-CmSwapRecord -Path $fx.Record -Operation 'swap' -ActivePath $fx.Target `
            -OriginalSha256 (Get-Sha256 $backup) -CandidateSha256 (Get-Sha256 $fx.Target) -BackupPath $backup | Out-Null
        $before = [IO.File]::ReadAllText($fx.Record)
        Set-CimFixture -Processes @($runningCpa)
        Expect-Throw { Invoke-CmDllRestore -TargetPath $fx.Target -BackupPath $backup -RecordPath $fx.Record } 'restore proceeded while CPA ran'
        Expect ((Get-TestDllTag $fx.Target) -ceq 'NEW') 'target mutated while CPA ran'
        Expect ([IO.File]::ReadAllText($fx.Record) -ceq $before) 'success record overwritten by a refused restore'
    }
    finally {
        Set-CimFixture
        Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# --- Backup ledger ----------------------------------------------------------
Check 'ledger refuses to rewrite an existing backup entry' {
    $fx = New-DllFixture
    try {
        $backup = Add-TrustedBackup -Fx $fx -Name 'credit-manager-20260101-000000.dll' -Tag 'OLD'
        Expect-Throw { Add-CmBackupLedgerEntry -RecordDir $fx.Dir -BackupName 'credit-manager-20260101-000000.dll' -Sha256 ('c' * 64) } 'ledger rewrote an existing entry'
        $ledger = Read-CmBackupLedger -Path (Get-CmBackupLedgerPath -RecordDir $fx.Dir)
        Expect ($ledger['credit-manager-20260101-000000.dll'] -ceq (Get-Sha256 $backup)) 'original ledger hash altered'
    }
    finally { Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue }
}
Check 'ledger refuses a malformed or duplicated line rather than trusting it' {
    $fx = New-DllFixture
    try {
        $ledgerPath = Get-CmBackupLedgerPath -RecordDir $fx.Dir
        [IO.File]::WriteAllText($ledgerPath, "backup=a.dll sha256=$('a' * 64)`nnot-a-line`n")
        Expect-Throw { Read-CmBackupLedger -Path $ledgerPath } 'malformed ledger accepted'
        [IO.File]::WriteAllText($ledgerPath, "backup=a.dll sha256=$('a' * 64)`nbackup=a.dll sha256=$('b' * 64)`n")
        Expect-Throw { Read-CmBackupLedger -Path $ledgerPath } 'duplicate ledger name accepted'
    }
    finally { Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue }
}

# --- Operator declaration (-RecordActivePath) -------------------------------
Check 'RecordActivePath declaration records the observed hash and touches no swap state' {
    $fx = New-DllFixture
    try {
        Write-TestDll -Path $fx.Target -Tag 'RUNNING'
        $declaration = Join-Path $fx.Root 'credit-manager-active-path.txt'
        Set-CmDeclaredActivePath -DeclarationPath $declaration -ActivePath $fx.Target | Out-Null
        $declared = Read-CmSwapRecord -Path $declaration
        Expect ($declared.Fields['active_path'] -ceq [IO.Path]::GetFullPath($fx.Target)) 'declared path not recorded'
        Expect ($declared.Fields['observed_sha256'] -ceq (Get-Sha256 $fx.Target)) 'observed hash not recorded'
        Expect (-not (Test-Path -LiteralPath $fx.Record)) 'declaration wrote the swap record'
        Expect (-not (Test-Path -LiteralPath $fx.BackupDir)) 'declaration created a backup'
    }
    finally { Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue }
}
Check 'RecordActivePath refuses a DLL that is not present' {
    $fx = New-DllFixture
    try {
        Expect-Throw { Set-CmDeclaredActivePath -DeclarationPath (Join-Path $fx.Root 'decl.txt') -ActivePath $fx.Target } 'declared a missing DLL'
    }
    finally { Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue }
}
Check 'a declared path is enforced on mutation and the stop gate still applies to a declared swap' {
    $fx = New-DllFixture
    try {
        Write-TestDll -Path $fx.Target -Tag 'OLD'
        Write-TestDll -Path $fx.Candidate -Tag 'NEW'
        $declaration = Join-Path $fx.Root 'credit-manager-active-path.txt'
        Set-CmDeclaredActivePath -DeclarationPath $declaration -ActivePath $fx.Target | Out-Null
        $other = Join-Path $fx.Root 'other-plugins/credit-manager.dll'
        New-Item -ItemType Directory -Force -Path (Split-Path $other) | Out-Null
        Write-TestDll -Path $other -Tag 'OTHER'
        Expect-Throw { Assert-CmDeclaredActivePath -DeclarationPath $declaration -ActivePath $other } 'mutation of an undeclared DLL allowed'
        Assert-CmDeclaredActivePath -DeclarationPath $declaration -ActivePath $fx.Target
        Expect ((Read-CmDeclaredActivePath -DeclarationPath $declaration) -ceq [IO.Path]::GetFullPath($fx.Target)) 'declaration read mismatch'
        Set-CimFixture -Processes @($runningCpa)
        $backup = Join-Path $fx.BackupDir 'credit-manager-20260101-000000.dll'
        Expect-Throw { Invoke-CmDllSwap -TargetPath $fx.Target -CandidatePath $fx.Candidate -BackupPath $backup -RecordPath $fx.Record } 'declared swap proceeded while CPA ran'
        Expect ((Get-TestDllTag $fx.Target) -ceq 'OLD') 'declared target mutated while CPA ran'
    }
    finally {
        Set-CimFixture
        Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue
    }
}
Check 'PE validation rejects a missing MZ header, bad PE offset and missing PE signature' {
    $root = New-TempRoot
    try {
        $noMz = Join-Path $root 'no-mz.dll'
        $bytes = New-TestPeBytes -Tag 'X'; $bytes[0] = 0x00; [IO.File]::WriteAllBytes($noMz, $bytes)
        Expect-Throw { Assert-CmPortableExecutable -Path $noMz } 'missing MZ accepted'
        $badOffset = Join-Path $root 'bad-offset.dll'
        $bytes = New-TestPeBytes -Tag 'X'; $bytes[0x3C] = 0xFF; $bytes[0x3D] = 0xFF; [IO.File]::WriteAllBytes($badOffset, $bytes)
        Expect-Throw { Assert-CmPortableExecutable -Path $badOffset } 'out-of-range PE offset accepted'
        $noSig = Join-Path $root 'no-sig.dll'
        $bytes = New-TestPeBytes -Tag 'X'; $bytes[0x80] = 0x00; [IO.File]::WriteAllBytes($noSig, $bytes)
        Expect-Throw { Assert-CmPortableExecutable -Path $noSig } 'missing PE signature accepted'
        $good = Join-Path $root 'good.dll'
        Write-TestDll -Path $good -Tag 'OK'
        Assert-CmPortableExecutable -Path $good
    }
    finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}

# --- Recovery point retention (DL-018) --------------------------------------
function New-ValidRecoveryPoint {
    param([string] $VersionsRoot, [string] $Name, [switch] $WithScripts, [switch] $WithDb)
    $dir = Join-Path $VersionsRoot $Name
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    [IO.File]::WriteAllText((Join-Path $dir 'cpa-usage-keeper.exe'), "exe-$Name")
    [IO.File]::WriteAllText((Join-Path $dir 'version.txt'), "$Name`n")
    $members = @('cpa-usage-keeper.exe', 'version.txt')
    if ($WithScripts) {
        $sb = Join-Path $dir 'scripts-backup'
        New-Item -ItemType Directory -Force -Path $sb | Out-Null
        foreach ($script in $script:CoworkerManagedScriptNames) {
            [IO.File]::WriteAllText((Join-Path $sb $script), "# $script")
        }
        $members += 'scripts-complete'
    }
    if ($WithDb) {
        [IO.File]::WriteAllText((Join-Path $dir 'app.db.backup'), 'db')
        $members += 'app.db.backup'
    }
    $members += 'complete'
    Write-Utf8NoBom -Path (Join-Path $dir 'manifest.txt') -Text (($members -join "`n") + "`n")
    return $dir
}

Check 'retention keeps newest manifest-valid point and drops older, invalid and .capturing remnants' {
    $root = New-TempRoot
    try {
        $versions = Join-Path $root 'versions'
        $old = New-ValidRecoveryPoint -VersionsRoot $versions -Name '20260101-000000' -WithScripts
        $new = New-ValidRecoveryPoint -VersionsRoot $versions -Name '20260102-000000' -WithScripts -WithDb
        $invalid = Join-Path $versions '20260103-000000'
        New-Item -ItemType Directory -Force -Path $invalid | Out-Null
        [IO.File]::WriteAllText((Join-Path $invalid 'cpa-usage-keeper.exe'), 'x')
        [IO.File]::WriteAllText((Join-Path $invalid 'manifest.txt'), "cpa-usage-keeper.exe`ncomplete`n")
        $capturing = Join-Path $versions '.capturing-abc123'
        New-Item -ItemType Directory -Force -Path $capturing | Out-Null
        $plan = Get-CoworkerRecoveryPointRetention -VersionsRoot $versions
        Expect ($plan.Keep -eq $new) "kept '$($plan.Keep)' instead of newest valid '$new'"
        Expect ($plan.Remove -contains $old) 'older valid point not scheduled for removal'
        Expect ($plan.Remove -contains $invalid) 'invalid point not scheduled for removal'
        Expect ($plan.Remnants -contains $capturing) 'capturing remnant not identified'
        Invoke-CoworkerRecoveryPointRetention -VersionsRoot $versions | Out-Null
        Expect (Test-Path -LiteralPath $new) 'newest valid point was deleted'
        Expect (-not (Test-Path -LiteralPath $old)) 'older point survived retention'
        Expect (-not (Test-Path -LiteralPath $invalid)) 'invalid point survived retention'
        Expect (-not (Test-Path -LiteralPath $capturing)) 'capturing remnant survived retention'
    }
    finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}
Check 'retention keeps the just-captured point even when another valid point sorts later by name' {
    $root = New-TempRoot
    try {
        $versions = Join-Path $root 'versions'
        $laterNamed = New-ValidRecoveryPoint -VersionsRoot $versions -Name '20260105-000000' -WithScripts
        $justCaptured = New-ValidRecoveryPoint -VersionsRoot $versions -Name '20260101-000000' -WithScripts -WithDb
        $plan = Get-CoworkerRecoveryPointRetention -VersionsRoot $versions -KeepPath $justCaptured
        Expect ($plan.Keep -eq $justCaptured) "kept '$($plan.Keep)' instead of the just-captured point"
        Expect ($plan.Remove -contains $laterNamed) 'later-named valid point not scheduled for removal'
        Invoke-CoworkerRecoveryPointRetention -VersionsRoot $versions -KeepPath $justCaptured | Out-Null
        Expect (Test-Path -LiteralPath $justCaptured) 'just-captured point was deleted'
        Expect (-not (Test-Path -LiteralPath $laterNamed)) 'later-named point survived retention'
    }
    finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}
Check 'manifest validation rejects truncated, BOM, missing-member and sidecar-only points' {
    $root = New-TempRoot
    try {
        $good = New-ValidRecoveryPoint -VersionsRoot $root -Name 'good' -WithScripts -WithDb
        Expect (Test-CoworkerRecoveryPointManifest -RecoveryDir $good) 'valid point rejected'
        $truncated = Join-Path $root 'truncated'
        New-Item -ItemType Directory -Force -Path $truncated | Out-Null
        [IO.File]::WriteAllText((Join-Path $truncated 'cpa-usage-keeper.exe'), 'x')
        [IO.File]::WriteAllText((Join-Path $truncated 'version.txt'), "v`n")
        [IO.File]::WriteAllText((Join-Path $truncated 'manifest.txt'), "cpa-usage-keeper.exe`nversion.txt`ncomple")
        Expect (-not (Test-CoworkerRecoveryPointManifest -RecoveryDir $truncated)) 'truncated manifest accepted'
        $bom = Join-Path $root 'bom'
        Copy-Item -LiteralPath $good -Destination $bom -Recurse
        $bomBytes = [IO.File]::ReadAllBytes((Join-Path $bom 'manifest.txt'))
        [IO.File]::WriteAllBytes((Join-Path $bom 'manifest.txt'), [byte[]](@(0xEF, 0xBB, 0xBF) + $bomBytes))
        Expect (-not (Test-CoworkerRecoveryPointManifest -RecoveryDir $bom)) 'BOM manifest accepted'
        $missing = Join-Path $root 'missing'
        Copy-Item -LiteralPath $good -Destination $missing -Recurse
        Remove-Item -LiteralPath (Join-Path $missing 'cpa-usage-keeper.exe') -Force
        Expect (-not (Test-CoworkerRecoveryPointManifest -RecoveryDir $missing)) 'missing member accepted'
    }
    finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}

# --- Journal fields and plan ------------------------------------------------
Check 'upgrade journal fields record prior running state and staged version before disable' {
    $fields = New-CoworkerUpgradeJournalFields -PriorStartMode 'Auto' -PriorDelayedAuto $true -PriorState 'Running' `
        -RecoveryDir '/versions/20260101-000000' -StagedVersion 'v2.2.2'
    Expect ($fields['prior_state'] -ceq 'Running') 'prior running state not recorded'
    Expect ($fields['prior_delayed_auto'] -ceq 'true') 'delayed-auto not recorded as lowercase'
    Expect ($fields['staged_version'] -ceq 'v2.2.2') 'staged version not recorded'
    Expect ($fields['recovery_dir'] -ceq '/versions/20260101-000000') 'recovery dir not recorded'
}
Check 'rollback journal fields record prior running state and restore flag' {
    $fields = New-CoworkerRollbackJournalFields -PriorStartMode 'Manual' -PriorDelayedAuto $false -PriorState 'Stopped' `
        -RecoveryDir '/versions/x' -RestoreDatabase $true
    Expect ($fields['prior_state'] -ceq 'Stopped') 'prior state not recorded'
    Expect ($fields['restore_database'] -ceq 'true') 'restore flag not recorded'
}
Check 'journal plan exposes the prior running state and staged version' {
    $journal = [pscustomobject]@{
        Fields = [ordered]@{
            operation = 'upgrade'; prior_start_mode = 'Auto'; prior_delayed_auto = 'false'
            prior_state = 'Running'; recovery_dir = '/x'; staged_version = 'v2.2.2'; phase = 'service-disabled'
        }
    }
    $plan = Get-CoworkerJournalPlan -Journal $journal
    Expect ($plan.PriorState -ceq 'Running') 'prior state missing from plan'
    Expect ($plan.StagedVersion -ceq 'v2.2.2') 'staged version missing from plan'
}
Check 'journal plan refuses a journal whose operation already reached a terminal status' {
    foreach ($terminal in @('completed', 'unwound', 'recovered', 'rolled-back')) {
        $journal = [pscustomobject]@{
            Fields = [ordered]@{ operation = 'upgrade'; prior_start_mode = 'Auto'; recovery_dir = '/x'; status = $terminal }
        }
        Expect-Throw { Get-CoworkerJournalPlan -Journal $journal } "terminal '$terminal' journal accepted for recovery"
    }
}

# --- Recovery decision and flow (fake service operations, recorded call order)
# A fake Ops table records every SCM-facing call, so tests assert the exact
# sequence of effects: nothing before a decision, nothing after a refusal.
function New-FakeRecoveryOps {
    param(
        [string] $Presence = 'Present',
        [string] $StartMode = 'Disabled',
        [string] $State = 'Stopped',
        [string] $InstalledVersion = 'v2.2.2',
        [switch] $NotReady,
        [switch] $ServiceUnreadable,
        [switch] $SetFails,
        [switch] $SetIgnored
    )
    $log = [System.Collections.Generic.List[string]]::new()
    $svc = [pscustomobject]@{ StartMode = $StartMode; State = $State }
    return @{
        Log = $log
        GetPresence = { $log.Add('presence'); $Presence }.GetNewClosure()
        GetServiceState = {
            $log.Add('state')
            if ($ServiceUnreadable) { throw 'service configuration unreadable' }
            [pscustomobject]@{ StartMode = $svc.StartMode; State = $svc.State }
        }.GetNewClosure()
        SetStartMode = {
            param([string] $ScStartMode)
            $log.Add("set:$ScStartMode")
            if ($SetFails) { throw 'sc.exe config start= failed with exit code 5' }
            if ($SetIgnored) { return }
            $svc.StartMode = switch ($ScStartMode) { 'disabled' { 'Disabled' } 'demand' { 'Manual' } default { 'Auto' } }
        }.GetNewClosure()
        StartService = { $log.Add('start'); $svc.State = 'Running' }.GetNewClosure()
        WaitReady = {
            $log.Add('ready')
            if ($NotReady) { throw 'readyz did not answer within 45s' }
        }.GetNewClosure()
        GetInstalledVersion = { $log.Add('version'); $InstalledVersion }.GetNewClosure()
        RunRetention = { param([string] $KeepPath) $log.Add("retention:$KeepPath") }.GetNewClosure()
    }
}
function New-JournalPlan {
    param([string] $Operation, [string] $Phase, [hashtable] $Extra = @{})
    if ($Operation -eq 'upgrade') {
        $base = New-CoworkerUpgradeJournalFields -PriorStartMode 'Auto' -PriorDelayedAuto $false -PriorState 'Running' `
            -RecoveryDir '/versions/20260101-000000' -StagedVersion 'v2.2.2'
    }
    else {
        $base = New-CoworkerRollbackJournalFields -PriorStartMode 'Auto' -PriorDelayedAuto $false -PriorState 'Running' `
            -RecoveryDir '/versions/20260101-000000' -RestoreDatabase $false
    }
    $fields = [ordered]@{ operation = $Operation }
    foreach ($key in $base.Keys) { $fields[$key] = $base[$key] }
    $fields['status'] = 'in-progress'
    foreach ($key in $Extra.Keys) { $fields[$key] = $Extra[$key] }
    $fields['phase'] = $Phase
    return (Get-CoworkerJournalPlan -Journal ([pscustomobject]@{ Operation = $Operation; Fields = $fields }))
}

Check 'recovery stage keys the lane on the last phase marker' {
    $table = @(
        @{ Op = 'upgrade'; Phase = 'journal-started'; Want = 'unchanged' }
        @{ Op = 'upgrade'; Phase = 'service-disabled'; Want = 'unchanged' }
        @{ Op = 'upgrade'; Phase = 'writer-stopped'; Want = 'unchanged' }
        @{ Op = 'upgrade'; Phase = 'recovery-captured'; Want = 'unchanged' }
        @{ Op = 'upgrade'; Phase = 'binary-swapped'; Want = 'changed' }
        @{ Op = 'upgrade'; Phase = 'gates-passed'; Want = 'changed' }
        @{ Op = 'upgrade'; Phase = 'commit-started'; Want = 'changed' }
        @{ Op = 'upgrade'; Phase = 'scripts-refreshed'; Want = 'finalize' }
        @{ Op = 'upgrade'; Phase = 'binary-replace-started'; Want = 'changed' }
        @{ Op = 'upgrade'; Phase = 'rollback-started'; Want = 'changed' }
        @{ Op = 'upgrade'; Phase = 'rollback-readyz-passed'; Want = 'finalize' }
        @{ Op = 'rollback'; Phase = 'rollback-started'; Want = 'changed' }
        @{ Op = 'rollback'; Phase = 'rollback-writer-stopped'; Want = 'changed' }
        @{ Op = 'rollback'; Phase = 'rollback-binary-restored'; Want = 'changed' }
        @{ Op = 'rollback'; Phase = 'rollback-readyz-passed'; Want = 'finalize' }
        @{ Op = 'rollback'; Phase = 'rollback-not-a-phase'; Want = 'unknown' }
        @{ Op = 'rollback'; Phase = 'writer-stopped'; Want = 'unknown' }
        @{ Op = 'rollback'; Phase = 'binary-restored'; Want = 'unknown' }
        @{ Op = 'rollback'; Phase = 'readyz-passed'; Want = 'unknown' }
        @{ Op = 'upgrade'; Phase = 'not-a-phase'; Want = 'unknown' }
        @{ Op = 'install'; Phase = 'journal-started'; Want = 'unknown' }
    )
    foreach ($row in $table) {
        $got = Get-CoworkerRecoveryStage -Operation $row.Op -Phase $row.Phase
        Expect ($got -ceq $row.Want) "$($row.Op)/$($row.Phase) -> '$got', expected '$($row.Want)'"
    }
}
Check 'crash between service disable and recovery publish restores the unchanged installation without a recovery point' {
    # Journal written before disable; crash after disable, before any binary swap.
    # The recovery directory was planned but never published.
    $plan = New-JournalPlan -Operation 'upgrade' -Phase 'service-disabled'
    Expect ((Get-CoworkerRecoveryStage -Operation $plan.Operation -Phase $plan.Phase) -ceq 'unchanged') 'not classed as unchanged'
    Expect (-not (Test-Path -LiteralPath $plan.RecoveryDir)) 'fixture assumes no published recovery point'
    $ops = New-FakeRecoveryOps -StartMode 'Disabled' -State 'Stopped'
    Invoke-CoworkerUnchangedRecovery -Plan $plan -Ops $ops | Out-Null
    Expect (($ops.Log -join ',') -ceq 'presence,state,set:auto,start,ready') "unexpected effects: $($ops.Log -join ',')"
}
Check 'unchanged recovery restores the prior start mode without starting a service that was stopped' {
    $stoppedPlan = [pscustomobject]@{ Operation = 'upgrade'; PriorState = 'Stopped'; PriorStartMode = 'Manual'; PriorDelayedAuto = $false }
    $ops = New-FakeRecoveryOps -StartMode 'Disabled' -State 'Stopped'
    Invoke-CoworkerUnchangedRecovery -Plan $stoppedPlan -Ops $ops | Out-Null
    Expect (($ops.Log -join ',') -ceq 'presence,state,set:demand') "stopped service was started or mis-set: $($ops.Log -join ',')"
}
Check 'unchanged recovery checks readiness before reporting a running service restored' {
    $plan = New-JournalPlan -Operation 'upgrade' -Phase 'service-disabled'
    $ops = New-FakeRecoveryOps -StartMode 'Disabled' -State 'Stopped' -NotReady
    Expect-Throw { Invoke-CoworkerUnchangedRecovery -Plan $plan -Ops $ops } 'recovery reported success without readiness'
    Expect (($ops.Log -join ',') -ceq 'presence,state,set:auto,start,ready') "unexpected effects: $($ops.Log -join ',')"
}
Check 'unchanged recovery refuses an ambiguous state before touching the service' {
    $plan = New-JournalPlan -Operation 'upgrade' -Phase 'service-disabled'
    $cases = @(
        @{ Name = 'absent service'; Ops = (New-FakeRecoveryOps -Presence 'Absent') }
        @{ Name = 'pending deletion'; Ops = (New-FakeRecoveryOps -Presence 'PendingDeletion') }
        @{ Name = 'unexpected start mode'; Ops = (New-FakeRecoveryOps -StartMode 'Manual' -State 'Stopped') }
        @{ Name = 'transitional state'; Ops = (New-FakeRecoveryOps -StartMode 'Disabled' -State 'Start Pending') }
        @{ Name = 'unreadable service'; Ops = (New-FakeRecoveryOps -ServiceUnreadable) }
    )
    foreach ($case in $cases) {
        Expect-Throw { Invoke-CoworkerUnchangedRecovery -Plan $plan -Ops $case.Ops } "$($case.Name) accepted"
        Expect (-not ($case.Ops.Log -contains 'start' -or @($case.Ops.Log | Where-Object { $_ -like 'set:*' }).Count -gt 0)) "$($case.Name) mutated the service"
    }
    $stoppedNowRunning = [pscustomobject]@{ Operation = 'upgrade'; PriorState = 'Stopped'; PriorStartMode = 'Auto'; PriorDelayedAuto = $false }
    $ops = New-FakeRecoveryOps -StartMode 'Disabled' -State 'Running'
    Expect-Throw { Invoke-CoworkerUnchangedRecovery -Plan $stoppedNowRunning -Ops $ops } 'prior-stopped but running service accepted'
    Expect (@($ops.Log | Where-Object { $_ -like 'set:*' }).Count -eq 0) 'service mode changed on an ambiguous state'
    $noState = [pscustomobject]@{ Operation = 'upgrade'; PriorState = ''; PriorStartMode = 'Auto'; PriorDelayedAuto = $false }
    $ops = New-FakeRecoveryOps
    Expect-Throw { Invoke-CoworkerUnchangedRecovery -Plan $noState -Ops $ops } 'journal without a recorded running state accepted'
    Expect ($ops.Log.Count -eq 0) 'SCM touched for a journal without a recorded running state'
}
Check 'crash after scripts-refreshed finalizes the committed generation without restoring binary or database' {
    $plan = New-JournalPlan -Operation 'upgrade' -Phase 'scripts-refreshed'
    Expect ((Get-CoworkerRecoveryStage -Operation $plan.Operation -Phase $plan.Phase) -ceq 'finalize') 'not classed as finalize'
    $ops = New-FakeRecoveryOps -StartMode 'Auto' -State 'Running' -InstalledVersion 'v2.2.2'
    Invoke-CoworkerFinalization -Plan $plan -Ops $ops | Out-Null
    Expect (($ops.Log -join ',') -ceq "presence,state,version,ready,retention:$($plan.RecoveryDir)") "unexpected effects: $($ops.Log -join ',')"
}
Check 'finalization refuses when the installed binary is not the staged generation' {
    $plan = New-JournalPlan -Operation 'upgrade' -Phase 'scripts-refreshed'
    $ops = New-FakeRecoveryOps -StartMode 'Auto' -State 'Running' -InstalledVersion 'v2.2.1'
    Expect-Throw { Invoke-CoworkerFinalization -Plan $plan -Ops $ops } 'finalized a binary that is not the staged generation'
    Expect (@($ops.Log | Where-Object { $_ -like 'retention:*' }).Count -eq 0) 'retention ran for an unverified generation'
}
Check 'finalization refuses a journal without a staged version' {
    $plan = New-JournalPlan -Operation 'upgrade' -Phase 'scripts-refreshed' -Extra @{ staged_version = '' }
    $ops = New-FakeRecoveryOps -StartMode 'Auto' -State 'Running'
    Expect-Throw { Invoke-CoworkerFinalization -Plan $plan -Ops $ops } 'finalized without a staged version'
}
Check 'finalization starts a stopped service with the recorded start mode before proving readiness' {
    $plan = New-JournalPlan -Operation 'upgrade' -Phase 'scripts-refreshed'
    $ops = New-FakeRecoveryOps -StartMode 'Auto' -State 'Stopped' -InstalledVersion 'v2.2.2'
    Invoke-CoworkerFinalization -Plan $plan -Ops $ops | Out-Null
    Expect (($ops.Log -join ',') -ceq "presence,state,version,start,ready,retention:$($plan.RecoveryDir)") "unexpected effects: $($ops.Log -join ',')"
}
Check 'rollback finalization proves the restored version from its recovery point and runs no retention' {
    $root = New-TempRoot
    try {
        $recovery = Join-Path $root 'versions/20260101-000000'
        New-Item -ItemType Directory -Force -Path $recovery | Out-Null
        [IO.File]::WriteAllText((Join-Path $recovery 'version.txt'), "v2.2.1`n")
        $plan = New-JournalPlan -Operation 'rollback' -Phase 'rollback-readyz-passed' -Extra @{ recovery_dir = $recovery }
        $ops = New-FakeRecoveryOps -StartMode 'Auto' -State 'Running' -InstalledVersion 'v2.2.1'
        Invoke-CoworkerFinalization -Plan $plan -Ops $ops | Out-Null
        Expect (($ops.Log -join ',') -ceq 'presence,state,version,ready') "unexpected effects: $($ops.Log -join ',')"
    }
    finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}
Check 'inherited rollback finalizes the restored version, not the staged upgrade version' {
    $root = New-TempRoot
    try {
        $recovery = Join-Path $root 'versions/20260101-000000'
        New-Item -ItemType Directory -Force -Path $recovery | Out-Null
        [IO.File]::WriteAllText((Join-Path $recovery 'version.txt'), "v2.2.1`n")
        $plan = New-JournalPlan -Operation 'upgrade' -Phase 'rollback-readyz-passed' -Extra @{ recovery_dir = $recovery }
        $restoredOps = New-FakeRecoveryOps -StartMode 'Auto' -State 'Running' -InstalledVersion 'v2.2.1'
        Invoke-CoworkerFinalization -Plan $plan -Ops $restoredOps | Out-Null
        Expect (($restoredOps.Log -join ',') -ceq 'presence,state,version,ready') "unexpected effects: $($restoredOps.Log -join ',')"
        $stagedOps = New-FakeRecoveryOps -StartMode 'Auto' -State 'Running' -InstalledVersion 'v2.2.2'
        Expect-Throw { Invoke-CoworkerFinalization -Plan $plan -Ops $stagedOps } 'finalized an inherited rollback against the staged version'
        Expect (@($stagedOps.Log | Where-Object { $_ -like 'retention:*' }).Count -eq 0) 'retention ran for a restored generation'
    }
    finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}
Check 'generated phase sequences never return to the unchanged lane after a changed marker' {
    $upgradeHead = @('journal-started', 'service-disabled', 'writer-stopped', 'recovery-captured', 'binary-replace-started', 'binary-swapped', 'service-started')
    $rollbackTail = @(
        'rollback-started', 'rollback-service-disabled', 'rollback-writer-stopped', 'rollback-binary-replace-started',
        'rollback-binary-restored', 'rollback-scripts-restore-started', 'rollback-scripts-restored',
        'rollback-database-restore-started', 'rollback-database-restored', 'rollback-readyz-passed'
    )
    $sequences = @(
        @{ Op = 'upgrade'; Markers = @($upgradeHead + @('gates-passed', 'commit-started', 'scripts-refreshed')) }
        @{ Op = 'upgrade'; Markers = @($upgradeHead + $rollbackTail) }
        @{ Op = 'rollback'; Markers = $rollbackTail }
    )
    foreach ($sequence in $sequences) {
        $leftChanged = $false
        for ($index = 0; $index -lt $sequence.Markers.Count; $index++) {
            $phase = $sequence.Markers[$index]
            $lane = Get-CoworkerRecoveryStage -Operation $sequence.Op -Phase $phase
            Expect ($lane -cne 'unknown') "$($sequence.Op)/$phase classed unknown"
            if ($leftChanged) { Expect ($lane -cne 'unchanged') "$($sequence.Op)/$phase fell back to unchanged" }
            if ($lane -ceq 'changed' -or $lane -ceq 'finalize') { $leftChanged = $true }
        }
    }
}
Check 'previous-binary restore writes the recovery bytes only when the recovery hash matches' {
    $root = New-TempRoot
    try {
        $recovery = Join-Path $root 'recovery.exe'
        $target = Join-Path $root 'target.exe'
        [IO.File]::WriteAllBytes($recovery, [byte[]](1..64))
        [IO.File]::WriteAllBytes($target, [byte[]](9..72))
        $recoveryHash = Get-Sha256 -Path $recovery
        Restore-CoworkerPreviousBinary -RecoveryExe $recovery -TargetExe $target -ExpectedSha256 $recoveryHash
        Expect ((Get-Sha256 -Path $target) -ceq $recoveryHash) 'target bytes not restored from the verified recovery copy'
    }
    finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}
Check 'previous-binary restore refuses a mismatched recovery copy and leaves the target unchanged' {
    $root = New-TempRoot
    try {
        $recovery = Join-Path $root 'recovery.exe'
        $target = Join-Path $root 'target.exe'
        [IO.File]::WriteAllBytes($recovery, [byte[]](1..64))
        [IO.File]::WriteAllBytes($target, [byte[]](9..72))
        $targetBefore = Get-Sha256 -Path $target
        Expect-Throw { Restore-CoworkerPreviousBinary -RecoveryExe $recovery -TargetExe $target -ExpectedSha256 ('0' * 64) } 'mismatched recovery copy accepted'
        Expect ((Get-Sha256 -Path $target) -ceq $targetBefore) 'target overwritten despite hash mismatch'
        $missing = Join-Path $root 'absent.exe'
        Expect-Throw { Restore-CoworkerPreviousBinary -RecoveryExe $missing -TargetExe $target -ExpectedSha256 ('0' * 64) } 'missing recovery copy accepted'
        Expect ((Get-Sha256 -Path $target) -ceq $targetBefore) 'target overwritten by a missing recovery copy'
    }
    finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}
Check 'pre-rollback data archive paths are unique per rollback under the given root' {
    $archiveRoot = Join-Path ([IO.Path]::GetTempPath()) 'pre-rollback-data-test'
    $first = New-CoworkerPreRollbackDataPath -Root $archiveRoot -Stamp '20260101-000000'
    $second = New-CoworkerPreRollbackDataPath -Root $archiveRoot -Stamp '20260101-000000'
    Expect ($first -cne $second) 'archive path reused within the same second'
    Expect ($first.StartsWith($archiveRoot, [System.StringComparison]::Ordinal)) 'archive path left its root'
}
Check 'pre-rollback data retention keeps the just-captured archive plus newest others up to the count' {
    $root = New-TempRoot
    try {
        $names = @('20260101-000001-aaaaaa', '20260101-000002-bbbbbb', '20260101-000003-cccccc', '20260101-000004-dddddd', '20260101-000005-eeeeee')
        foreach ($name in $names) { New-Item -ItemType Directory -Force -Path (Join-Path $root $name) | Out-Null }
        $removed = @(Get-CoworkerPreRollbackDataRetention -Root $root -KeepPath (Join-Path $root $names[0]) -Keep 3)
        $expected = @((Join-Path $root $names[1]), (Join-Path $root $names[2]))
        Expect ((@($removed | Sort-Object) -join '|') -ceq (@($expected | Sort-Object) -join '|')) "unexpected removal set: $($removed -join ', ')"
        $single = @(Get-CoworkerPreRollbackDataRetention -Root $root -KeepPath (Join-Path $root $names[1]) -Keep 1)
        Expect ($single.Count -eq 4) "keep 1 removed $($single.Count), expected 4"
        Expect (-not ($single -contains (Join-Path $root $names[1]))) 'KeepPath archive selected for removal'
        Expect-Throw { Get-CoworkerPreRollbackDataRetention -Root $root -KeepPath $null -Keep 0 } 'zero-count retention accepted'
    }
    finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}
Check 'non-owned rollback failures never restart the held generation on inherited or interrupted paths' {
    $cases = @(
        @{ Reason = 'Service stop failed: access denied.'; Held = 'startup type Disabled, writer not proven stopped' }
        @{ Reason = 'Could not prove the keeper writer stopped within 20s.'; Held = 'startup type Disabled, writer state unproven' }
        @{ Reason = 'Rollback activation failed (readyz timeout).'; Held = 'stopped, startup type Disabled' }
    )
    foreach ($combo in @(@{ Name = 'inherited journal'; Inherited = $true; Interrupted = $false }, @{ Name = 'interrupted re-entry'; Inherited = $false; Interrupted = $true })) {
        $owned = -not ($combo.Inherited -or $combo.Interrupted)
        foreach ($case in $cases) {
            $ops = New-FakeRecoveryOps -StartMode 'Disabled' -State 'Stopped'
            $restart = { & $ops.SetStartMode 'auto'; & $ops.StartService; & $ops.WaitReady }
            $thrown = $null
            try { Invoke-CoworkerRollbackRestartGate -Owned $owned -FailureReason $case.Reason -HeldState $case.Held -Restart $restart }
            catch { $thrown = $_.Exception.Message }
            Expect ($null -ne $thrown) "$($combo.Name) / $($case.Reason): failure path returned without an error"
            Expect ($thrown -like "*Service: $($case.Held).*") "$($combo.Name) / $($case.Reason): held state not named: $thrown"
            Expect ($thrown -like '*-RecoverInterrupted*') "$($combo.Name) / $($case.Reason): hold message not actionable: $thrown"
            Expect ($ops.Log.Count -eq 0) "$($combo.Name) / $($case.Reason): SCM touched on held generation: $($ops.Log -join ',')"
        }
    }
}
Check 'standalone rollback failure still runs the restart sequence' {
    $ops = New-FakeRecoveryOps -StartMode 'Disabled' -State 'Stopped'
    $restart = { & $ops.SetStartMode 'auto'; & $ops.StartService; & $ops.WaitReady }
    Invoke-CoworkerRollbackRestartGate -Owned $true -FailureReason 'Rollback activation failed (test).' -HeldState 'stopped' -Restart $restart
    Expect (($ops.Log -join ',') -ceq 'set:auto,start,ready') "standalone restart effects: $($ops.Log -join ',')"
}
Check 'non-owned failure disables the held service before stop and reads the startup type back' {
    $ops = New-FakeRecoveryOps -StartMode 'Auto' -State 'Running'
    Disable-CoworkerHeldGeneration -Owned $false -FailureReason 'Rollback activation failed (test).' -Ops $ops
    Expect (($ops.Log -join ',') -ceq 'set:disabled,state') "unexpected order: $($ops.Log -join ',')"
}
Check 'standalone failure never changes the startup type in the disable step' {
    $ops = New-FakeRecoveryOps -StartMode 'Auto' -State 'Running'
    Disable-CoworkerHeldGeneration -Owned $true -FailureReason 'Rollback activation failed (test).' -Ops $ops
    Expect ($ops.Log.Count -eq 0) "standalone path touched SCM: $($ops.Log -join ',')"
}
Check 'non-owned disable failure retains the journal, reports ambiguity and never stops or restarts' {
    $ops = New-FakeRecoveryOps -StartMode 'Auto' -State 'Running' -SetFails
    $thrown = $null
    try { Disable-CoworkerHeldGeneration -Owned $false -FailureReason 'Rollback activation failed (test).' -Ops $ops }
    catch { $thrown = $_.Exception.Message }
    Expect ($null -ne $thrown) 'failed disable accepted'
    Expect ($thrown -like '*may still allow a start on reboot*' -and $thrown -like '*journal and archives are retained*') "ambiguity not reported: $thrown"
    Expect (($ops.Log -join ',') -ceq 'set:disabled') "unexpected effects after failed disable: $($ops.Log -join ',')"
}
Check 'non-owned disable that does not read back Disabled is refused with the observed startup type' {
    $ops = New-FakeRecoveryOps -StartMode 'Auto' -State 'Running' -SetIgnored
    $thrown = $null
    try { Disable-CoworkerHeldGeneration -Owned $false -FailureReason 'Rollback activation failed (test).' -Ops $ops }
    catch { $thrown = $_.Exception.Message }
    Expect ($thrown -like "*reads 'Auto' after the disable*") "read-back mismatch not reported: $thrown"
    Expect (($ops.Log -join ',') -ceq 'set:disabled,state') "unexpected effects: $($ops.Log -join ',')"
}

Check 'a stale terminal journal is cleared only when the service is present and not disabled' {
    $terminal = [pscustomobject]@{ Fields = [ordered]@{ operation = 'upgrade'; status = 'completed' } }
    $ok = New-FakeRecoveryOps -StartMode 'Auto' -State 'Running'
    Expect ((Invoke-CoworkerTerminalJournalCleanup -Journal $terminal -Ops $ok) -ceq 'cleared') 'healthy stale journal not cleared'
    $disabled = New-FakeRecoveryOps -StartMode 'Disabled' -State 'Stopped'
    Expect-Throw { Invoke-CoworkerTerminalJournalCleanup -Journal $terminal -Ops $disabled } 'stale journal cleared over a disabled service'
    $unknown = [pscustomobject]@{ Fields = [ordered]@{ operation = 'upgrade'; status = 'weird' } }
    Expect-Throw { Invoke-CoworkerTerminalJournalCleanup -Journal $unknown -Ops $ok } 'unknown terminal status accepted'
}

Check 'Install-CoworkerKeeper never calls Update-CreditManagerDll' {
    $source = Get-Content -LiteralPath (Join-Path $windowsDir 'Install-CoworkerKeeper.ps1') -Raw
    Expect ($source -notmatch 'Update-CreditManagerDll') 'installer references the DLL updater'
}
Check 'all windows scripts parse with pwsh 7' {
    $scripts = @(Get-ChildItem -LiteralPath $windowsDir -Filter '*.ps1' -File) + @(Get-ChildItem -LiteralPath $PSScriptRoot -Filter '*.ps1' -File)
    foreach ($scriptFile in $scripts) {
        $tokens = $null
        $errors = $null
        [System.Management.Automation.Language.Parser]::ParseFile($scriptFile.FullName, [ref]$tokens, [ref]$errors) | Out-Null
        Expect ($null -eq $errors -or $errors.Count -eq 0) "$($scriptFile.Name): $(@($errors | ForEach-Object Message) -join '; ')"
    }
}

Remove-Item function:Get-CimInstance -ErrorAction SilentlyContinue
Write-Host "$($script:passed) passed, $($script:failed) failed"
if ($script:failed -gt 0) { exit 1 }
exit 0
