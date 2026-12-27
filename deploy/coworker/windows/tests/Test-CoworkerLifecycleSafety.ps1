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

. (Join-Path $PSScriptRoot 'Use-SuiteTempRoot.ps1') -SuiteScriptPath $PSCommandPath -SuiteParameters $PSBoundParameters
if ($null -ne $suiteExitCode) { exit $suiteExitCode }

$ErrorActionPreference = 'Stop'
$windowsDir = Split-Path -Parent $PSScriptRoot
. (Join-Path $windowsDir 'CoworkerKeeper.Common.ps1')
. (Join-Path $windowsDir 'Update-CreditManagerDll.ps1') -FunctionsOnly
. (Join-Path $windowsDir 'Upgrade-CoworkerKeeper.ps1') -FunctionsOnly
. (Join-Path $windowsDir 'Rollback-CoworkerKeeper.ps1') -FunctionsOnly
. (Join-Path $PSScriptRoot 'Use-IsolatedCoworkerState.ps1')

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
Check 'swap into a missing plugin folder creates the folder and installs the candidate' {
    $fx = New-DllFixture
    try {
        Write-TestDll -Path $fx.Candidate -Tag 'NEW'
        $newDir = Join-Path $fx.Root 'fresh/plugins'
        $target = Join-Path $newDir 'credit-manager.dll'
        $result = Invoke-CmDllSwap -TargetPath $target -CandidatePath $fx.Candidate -BackupPath '' -RecordPath (Join-Path $newDir 'credit-manager.swap-record.txt')
        Expect ($result.Changed -eq $true) 'install into a missing folder not reported as changed'
        Expect ((Get-TestDllTag $target) -ceq 'NEW') 'missing folder did not receive the candidate bytes'
    }
    finally { Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue }
}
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

# --- Per-run target resolution (no saved declaration) ------------------------
Check 'target validation: an empty path is refused with a clear message, not a binding error' {
    $message = ''
    try { Assert-CmTargetPath -Path '' | Out-Null } catch { $message = $_.Exception.Message }
    Expect ($message -like '*empty*') "empty path message: $message"
    Expect ($message -notlike '*Cannot bind*') 'the raw parameter-binding error leaked'
}
function Invoke-CmTargetValidation {
    param([string] $Path, [switch] $AllowMissing, [switch] $WillCreate)
    $check = Assert-CmTargetPath -Path $Path -AllowMissing:$AllowMissing -WillCreate:$WillCreate
    [pscustomobject]@{
        Path     = [string]$check.Path
        Warnings = @($check.Findings | ForEach-Object { $_.Message })
    }
}
Check 'target validation: a missing folder is returned as a finding for the swap to create, and only when it will be created' {
    $fx = New-DllFixture
    try {
        $missingTarget = Join-Path $fx.Root 'no-such-folder/credit-manager.dll'
        $created = Assert-CmTargetPath -Path $missingTarget -AllowMissing -WillCreate
        Expect (@($created.Findings.Key) -contains 'loc.warn.pluginFolderMissing') 'the missing folder was not returned as a finding'
        Expect ($created.Path.EndsWith('credit-manager.dll')) 'the target path was not returned with the findings'
        $notCreated = Assert-CmTargetPath -Path $missingTarget -AllowMissing
        Expect (@($notCreated.Findings).Count -eq 0) 'a folder that the run will not create drew a finding'
    }
    finally { Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue }
}
Check 'target validation: a wrong name, a missing file and a real DLL are decided as before' {
    $fx = New-DllFixture
    try {
        Write-TestDll -Path $fx.Target -Tag 'RUNNING'
        Expect ((Assert-CmTargetPath -Path $fx.Target).Path -ceq [IO.Path]::GetFullPath($fx.Target)) 'a real DLL was refused'
        $dir = Split-Path -Parent $fx.Target
        Expect-Throw { Assert-CmTargetPath -Path (Join-Path $dir 'other.dll') } 'a wrong file name was accepted'
        Remove-Item -LiteralPath $fx.Target -Force
        Expect-Throw { Assert-CmTargetPath -Path $fx.Target } 'a missing file was accepted without AllowMissing'
    }
    finally { Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue }
}
Check 'target validation: a missing folder without AllowMissing warns nothing and is refused' {
    $fx = New-DllFixture
    try {
        $missingTarget = Join-Path $fx.Root 'no-such-folder/credit-manager.dll'
        $warnings = [System.Collections.Generic.List[string]]::new()
        $refused = $false
        try {
            & { Assert-CmTargetPath -Path $missingTarget } 3>&1 |
                ForEach-Object { if ($_ -is [System.Management.Automation.WarningRecord]) { $warnings.Add($_.Message) } }
        }
        catch { $refused = $true }
        Expect $refused 'a missing folder passed without AllowMissing'
        Expect ($warnings.Count -eq 0) "a refused target warned first: $($warnings -join '|')"
    }
    finally { Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue }
}
Check 'target validation: a missing folder draws no creation warning on restore or on a swap without -CreateTarget' {
    $fx = New-DllFixture
    try {
        $missingTarget = Join-Path $fx.Root 'no-such-folder/credit-manager.dll'
        $result = Invoke-CmTargetValidation -Path $missingTarget -AllowMissing
        Expect ($result.Warnings.Count -eq 0) "a folder that the swap will not create was announced as created: $($result.Warnings -join '|')"
    }
    finally { Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue }
}
Check 'target validation: a missing folder only warns and is created by the swap' {
    $fx = New-DllFixture
    try {
        $missingTarget = Join-Path $fx.Root 'no-such-folder/credit-manager.dll'
        $result = Invoke-CmTargetValidation -Path $missingTarget -AllowMissing -WillCreate
        Expect ($result.Path -ceq [IO.Path]::GetFullPath($missingTarget)) 'a missing folder was refused'
        Expect ($result.Warnings.Count -eq 1 -and $result.Warnings[0] -like '*will be created*') "folder warning: $($result.Warnings -join '|')"
        Expect-Throw { Assert-CmTargetPath -Path $missingTarget } 'a missing folder and file passed without AllowMissing'
    }
    finally { Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue }
}
Check 'target validation: a versioned sibling CPA prefers only warns' {
    $fx = New-DllFixture
    try {
        Write-TestDll -Path $fx.Target -Tag 'RUNNING'
        Write-TestDll -Path (Join-Path (Split-Path -Parent $fx.Target) 'credit-manager-v1.0.0.dll') -Tag 'VERSIONED'
        $result = Invoke-CmTargetValidation -Path $fx.Target
        Expect ($result.Path -ceq [IO.Path]::GetFullPath($fx.Target)) 'a versioned sibling refused the target'
        Expect ($result.Warnings.Count -eq 1 -and $result.Warnings[0] -like '*will not change what CPA loads*') "versioned warning: $($result.Warnings -join '|')"
    }
    finally { Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue }
}
Check 'target validation follows CPA across both folders: a root versioned file or a shadowing platform file only warns' {
    $root = New-TempRoot
    try {
        $platform = Join-Path $root 'plugins/windows/amd64'
        New-Item -ItemType Directory -Force -Path $platform | Out-Null
        $platformDll = Join-Path $platform 'credit-manager.dll'
        $rootDll = Join-Path $root 'plugins/credit-manager.dll'
        Write-TestDll -Path $platformDll -Tag 'PLATFORM'
        Expect ((Assert-CmTargetPath -Path $platformDll).Path -ceq [IO.Path]::GetFullPath($platformDll)) 'a clean platform target was refused'
        Write-TestDll -Path (Join-Path $root 'plugins/credit-manager-v2.0.0.dll') -Tag 'ROOTVERSIONED'
        $versionedResult = Invoke-CmTargetValidation -Path $platformDll
        Expect ($versionedResult.Path -ceq [IO.Path]::GetFullPath($platformDll)) 'a versioned root file refused the platform DLL'
        Expect ($versionedResult.Warnings.Count -eq 1) "versioned root warnings: $($versionedResult.Warnings.Count)"
        Remove-Item -LiteralPath (Join-Path $root 'plugins/credit-manager-v2.0.0.dll') -Force
        Write-TestDll -Path $rootDll -Tag 'ROOT'
        $shadowResult = Invoke-CmTargetValidation -Path $rootDll
        Expect ($shadowResult.Path -ceq [IO.Path]::GetFullPath($rootDll)) 'a shadowed root DLL refused the target'
        Expect ($shadowResult.Warnings.Count -eq 1 -and $shadowResult.Warnings[0] -like '*will not change what CPA loads*') "shadow warning: $($shadowResult.Warnings -join '|')"
    }
    finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}
Check 'target validation: a missing file passes only with AllowMissing' {
    $fx = New-DllFixture
    try {
        Expect-Throw { Assert-CmTargetPath -Path $fx.Target } 'a missing file was accepted without AllowMissing'
        Expect ((Assert-CmTargetPath -Path $fx.Target -AllowMissing).Path -ceq [IO.Path]::GetFullPath($fx.Target)) 'AllowMissing refused a creatable target'
    }
    finally { Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue }
}
Check 'a legacy declaration file is deleted and never read' {
    $fx = New-DllFixture
    try {
        $legacy = Join-Path $fx.Root 'credit-manager-active-path.txt'
        Expect (-not (Remove-CmLegacyDeclaration -AppRoot $fx.Root)) 'reported a removal with nothing to remove'
        [IO.File]::WriteAllText($legacy, "active_path=elsewhere`n")
        Expect (Remove-CmLegacyDeclaration -AppRoot $fx.Root) 'did not report the removal'
        Expect (-not (Test-Path -LiteralPath $legacy)) 'the legacy file survived'
    }
    finally { Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue }
}
Check 'the stop gate still applies to a swap while CPA runs' {
    $fx = New-DllFixture
    try {
        Write-TestDll -Path $fx.Target -Tag 'OLD'
        Write-TestDll -Path $fx.Candidate -Tag 'NEW'
        Set-CimFixture -Processes @($runningCpa)
        $backup = Join-Path $fx.BackupDir 'credit-manager-20260101-000000.dll'
        Expect-Throw { Invoke-CmDllSwap -TargetPath $fx.Target -CandidatePath $fx.Candidate -BackupPath $backup -RecordPath $fx.Record } 'swap proceeded while CPA ran'
        Expect ((Get-TestDllTag $fx.Target) -ceq 'OLD') 'target mutated while CPA ran'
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
    $archiveRoot = Join-Path ([IO.Path]::GetTempPath()) ('pre-rollback-data-test-' + [guid]::NewGuid().ToString('N'))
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

# --- Phase 1: journal validation, explicit database consent, held generations, lock ---
function New-TestJournal {
    param([hashtable] $Overrides = @{}, [string[]] $Entries = @())
    $fields = [ordered]@{
        operation        = 'upgrade'
        status           = 'in-progress'
        phase            = 'binary-swapped'
        prior_start_mode = 'Auto'
        prior_delayed_auto = 'false'
        prior_state      = 'Running'
        recovery_dir     = "$($script:CoworkerAppRoot)\versions\20260101-000000"
    }
    foreach ($key in $Overrides.Keys) {
        if ($null -eq $Overrides[$key]) { $fields.Remove($key) } else { $fields[$key] = $Overrides[$key] }
    }
    return [pscustomobject]@{ Operation = 'upgrade'; Fields = $fields; Entries = @($Entries) }
}

Check 'journal plan: restore_database must be a recorded boolean literal' {
    Expect-Throw { Get-CoworkerJournalPlan -Journal (New-TestJournal @{ restore_database = 'yes' }) } 'non-boolean restore_database accepted'
}
Check 'journal plan: an absent restore_database is reported as undecided' {
    $plan = Get-CoworkerJournalPlan -Journal (New-TestJournal @{ restore_database = $null })
    Expect (-not $plan.RestoreDatabaseRecorded) 'absent decision reported as recorded'
}
Check 'journal plan: a recorded restore_database is reported as recorded' {
    $plan = Get-CoworkerJournalPlan -Journal (New-TestJournal @{ restore_database = 'false' })
    Expect ($plan.RestoreDatabaseRecorded -and -not $plan.RestoreDatabase) 'recorded false not honoured'
}
Check 'recovery: a recovery point outside the protected versions folder is refused' {
    Expect-Throw { Assert-CoworkerRecoveryDirContained -RecoveryDir 'C:\Temp\elsewhere' } 'escaped recovery point accepted'
    Expect-Throw { Assert-CoworkerRecoveryDirContained -RecoveryDir "$($script:CoworkerAppRoot)\versions-evil\x" } 'sibling prefix accepted'
    Assert-CoworkerRecoveryDirContained -RecoveryDir "$($script:CoworkerAppRoot)\versions\20260101-000000"
}
Check 'recovery DB decision: a snapshot with no recorded decision blocks and is never consent' {
    $point = Join-Path (New-TempRoot) 'point-undecided'
    New-Item -ItemType Directory -Path $point | Out-Null
    Set-Content -LiteralPath (Join-Path $point 'manifest.txt') -Value "app.db.backup`ncomplete"
    $plan = [pscustomobject]@{ RecoveryDir = $point; RestoreDatabase = $false; RestoreDatabaseRecorded = $false }
    Expect-Throw { Resolve-CoworkerRecoveryDatabaseDecision -Plan $plan } 'snapshot inferred as consent'
}
Check 'recovery DB decision: a recorded false is honoured even with a snapshot present' {
    $point = Join-Path (New-TempRoot) 'point-declined'
    New-Item -ItemType Directory -Path $point | Out-Null
    Set-Content -LiteralPath (Join-Path $point 'manifest.txt') -Value "app.db.backup`ncomplete"
    $plan = [pscustomobject]@{ RecoveryDir = $point; RestoreDatabase = $false; RestoreDatabaseRecorded = $true }
    Expect (-not (Resolve-CoworkerRecoveryDatabaseDecision -Plan $plan)) 'declined database restored'
}
Check 'recovery DB decision: a recorded true restores the database' {
    $point = Join-Path (New-TempRoot) 'point-approved'
    New-Item -ItemType Directory -Path $point | Out-Null
    Set-Content -LiteralPath (Join-Path $point 'manifest.txt') -Value "app.db.backup`ncomplete"
    $plan = [pscustomobject]@{ RecoveryDir = $point; RestoreDatabase = $true; RestoreDatabaseRecorded = $true }
    Expect (Resolve-CoworkerRecoveryDatabaseDecision -Plan $plan) 'approved database not restored'
}
Check 'recovery DB decision: a binary-only point needs no database action without a decision' {
    $point = Join-Path (New-TempRoot) 'point-binary-only'
    New-Item -ItemType Directory -Path $point | Out-Null
    Set-Content -LiteralPath (Join-Path $point 'manifest.txt') -Value "cpa-usage-keeper.exe`ncomplete"
    $plan = [pscustomobject]@{ RecoveryDir = $point; RestoreDatabase = $false; RestoreDatabaseRecorded = $false }
    Expect (-not (Resolve-CoworkerRecoveryDatabaseDecision -Plan $plan)) 'binary-only point restored a database'
}
Check 'upgrade: a held mixed generation recovers through the changed lane' {
    Expect ((Get-CoworkerRecoveryStage -Operation 'upgrade' -Phase 'scripts-refresh-failed') -eq 'changed') 'held generation not in changed lane'
}
Check 'upgrade: a failed script refresh keeps the journal and holds the service stopped' {
    $source = Get-Content -LiteralPath (Join-Path $windowsDir 'Upgrade-CoworkerKeeper.ps1') -Raw
    $start = $source.IndexOf('    if ($refreshFailed) {')
    $end = $source.IndexOf("Add-CoworkerJournalEntry -Entry 'phase=scripts-refreshed'")
    Expect ($start -gt 0 -and $end -gt $start) 'refresh block not found'
    $block = $source.Substring($start, $end - $start)
    Expect ($block -notmatch 'Complete-CoworkerJournal') 'refresh failure closes the journal'
    Expect ($block -match "phase=scripts-refresh-failed") 'hold marker missing'
    Expect ($block -match 'Invoke-CoworkerRecoveryHold') 'refresh failure does not use the verified hold'
}
Check 'upgrade: the database decision is recorded after the recovery point is published' {
    $source = Get-Content -LiteralPath (Join-Path $windowsDir 'Upgrade-CoworkerKeeper.ps1') -Raw
    $captured = $source.IndexOf("Add-CoworkerJournalEntry -Entry 'phase=recovery-captured'")
    $decision = $source.IndexOf('restore_database = $dbBackedUp')
    Expect ($captured -gt 0 -and $decision -gt $captured) 'decision missing or misplaced'
}
Check 'rollback: a verified reversion is recorded as terminal before it reports failure' {
    $source = Get-Content -LiteralPath (Join-Path $windowsDir 'Rollback-CoworkerKeeper.ps1') -Raw
    $recordAt = $source.IndexOf("Complete-CoworkerJournal -Status 'reverted'")
    $failureAt = $source.IndexOf('(verified ready): $activationError')
    Expect ($recordAt -gt 0 -and $recordAt -lt $failureAt) 'terminal record missing or after the failure throw'
}
Check 'terminal cleanup accepts a reverted journal without replay' {
    $ops = @{
        GetPresence     = { 'Present' }
        GetServiceState = { [pscustomobject]@{ StartMode = 'Auto'; State = 'Running' } }
    }
    $journal = [pscustomobject]@{ Fields = [ordered]@{ operation = 'rollback'; status = 'reverted' } }
    Expect ((Invoke-CoworkerTerminalJournalCleanup -Journal $journal -Ops $ops) -eq 'cleared') 'reverted journal not treated as terminal'
}
Check 'operation lock: nested acquisition shares one ownership and releases at the outer exit' {
    $name = 'Global\CPA-lock-test-' + [guid]::NewGuid().ToString('N')
    try {
        Enter-CoworkerOperationLock -Name $name
        Enter-CoworkerOperationLock -Name $name
        Expect ($global:CoworkerOperationLock.Depth -eq 2) 'nested acquisition did not share ownership'
        Exit-CoworkerOperationLock
        Expect ($null -ne $global:CoworkerOperationLock) 'inner exit released the outer lock'
    }
    finally {
        Exit-CoworkerOperationLock
    }
    Expect ($null -eq $global:CoworkerOperationLock) 'lock still held after the outer exit'
}
Check 'operation lock: a lock held by another process fails fast without a second owner' {
    $name = 'Global\CPA-lock-held-' + [guid]::NewGuid().ToString('N')
    $ready = Join-Path (New-TempRoot) 'lock-ready.txt'
    $holderCommand = "`$m = [System.Threading.Mutex]::new(`$false, '$name'); `$null = `$m.WaitOne(); Set-Content -LiteralPath '$ready' -Value 1; Start-Sleep -Seconds 60"
    $holder = Start-Process -FilePath (Get-Process -Id $PID).Path -ArgumentList @('-NoProfile', '-Command', $holderCommand) -PassThru
    try {
        $deadline = (Get-Date).AddSeconds(30)
        while (-not (Test-Path -LiteralPath $ready) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 200 }
        Expect (Test-Path -LiteralPath $ready) 'holder process never acquired the lock'
        Expect-Throw { Enter-CoworkerOperationLock -Name $name } 'second owner entered a held lock'
        Expect ($null -eq $global:CoworkerOperationLock) 'failed acquisition left ownership behind'
    }
    finally {
        Stop-Process -Id $holder.Id -Force -ErrorAction SilentlyContinue
        Exit-CoworkerOperationLock
    }
}
Check 'every mutating script takes the machine-wide lock after its administrator check' {
    foreach ($scriptName in 'Install-CoworkerKeeper.ps1', 'Upgrade-CoworkerKeeper.ps1', 'Rollback-CoworkerKeeper.ps1', 'Uninstall-CoworkerKeeper.ps1', 'Register-CoworkerKeeperService.ps1') {
        $source = Get-Content -LiteralPath (Join-Path $windowsDir $scriptName) -Raw
        $adminAt = $source.IndexOf('Assert-Administrator')
        $lockAt = $source.IndexOf('Enter-CoworkerOperationLock')
        Expect ($adminAt -gt 0 -and $lockAt -gt $adminAt) "$scriptName does not lock after its administrator check"
    }
}

# --- Phase 1 completion: lock balance and ACL, journal appends, hold, budget ---
function Invoke-WithTempAppRoot {
    param([Parameter(Mandatory)] [scriptblock] $Body)
    $savedRoot = $script:CoworkerAppRoot
    $root = New-TempRoot
    $script:CoworkerAppRoot = $root
    try { & $Body $root }
    finally { $script:CoworkerAppRoot = $savedRoot }
}

Check 'lock ACL: only Allow rules for Administrators and SYSTEM are accepted' {
    $admin = [pscustomobject]@{ Sid = 'S-1-5-32-544'; Type = 'Allow' }
    $system = [pscustomobject]@{ Sid = 'S-1-5-18'; Type = 'Allow' }
    Expect (Test-CoworkerOperationLockAclShape -Rules @($admin, $system)).Ok 'admin+system rejected'
    Expect (-not (Test-CoworkerOperationLockAclShape -Rules @($system)).Ok) 'lock without Administrators accepted'
    Expect (-not (Test-CoworkerOperationLockAclShape -Rules @($admin, [pscustomobject]@{ Sid = 'S-1-1-0'; Type = 'Allow' })).Ok) 'Everyone accepted'
    Expect (-not (Test-CoworkerOperationLockAclShape -Rules @($admin, [pscustomobject]@{ Sid = 'S-1-5-18'; Type = 'Deny' })).Ok) 'Deny rule accepted'
}

# A child script with the production shape (Enter, try, finally Exit), run in this
# process. Mode selects a synthetic throw, an early return, or an explicit exit code.
$lockChild = Join-Path (New-TempRoot) 'lock-child.ps1'
$commonPath = Join-Path $windowsDir 'CoworkerKeeper.Common.ps1'
Set-Content -LiteralPath $lockChild -Value @"
param([string] `$Name, [string] `$Mode = 'complete')
. '$commonPath'
Enter-CoworkerOperationLock -Name `$Name
try {
    if (`$Mode -eq 'throw') { throw 'child failed while holding the lock' }
    if (`$Mode -eq 'return') { return 'early' }
    if (`$Mode -eq 'exit') { exit 3 }
    'complete'
}
finally {
    Exit-CoworkerOperationLock
}
"@

Check 'lock balance: a throwing child propagates the error and releases only its own depth' {
    $name = 'Global\CPA-lock-balance-' + [guid]::NewGuid().ToString('N')
    try {
        Enter-CoworkerOperationLock -Name $name
        $failed = $false
        try { & $lockChild -Name $name -Mode 'throw' | Out-Null } catch { $failed = $true }
        Expect $failed 'child error was swallowed'
        Expect ($global:CoworkerOperationLock.Depth -eq 1) "child left depth at $($global:CoworkerOperationLock.Depth)"
    }
    finally {
        Exit-CoworkerOperationLock
    }
    Expect ($null -eq $global:CoworkerOperationLock) 'lock still held after the outer exit'
}
Check 'lock balance: an early return releases the child depth and yields its value' {
    $name = 'Global\CPA-lock-return-' + [guid]::NewGuid().ToString('N')
    try {
        Enter-CoworkerOperationLock -Name $name
        $value = & $lockChild -Name $name -Mode 'return'
        Expect ($value -eq 'early') "early return value lost: '$value'"
        Expect ($global:CoworkerOperationLock.Depth -eq 1) "early return left depth at $($global:CoworkerOperationLock.Depth)"
    }
    finally {
        Exit-CoworkerOperationLock
    }
    Expect ($null -eq $global:CoworkerOperationLock) 'lock still held after the outer exit'
}
Check 'lock balance: an explicit exit code reaches the caller and still releases' {
    $name = 'Global\CPA-lock-exit-' + [guid]::NewGuid().ToString('N')
    try {
        Enter-CoworkerOperationLock -Name $name
        & $lockChild -Name $name -Mode 'exit' | Out-Null
        Expect ($LASTEXITCODE -eq 3) "exit code lost: $LASTEXITCODE"
        Expect ($global:CoworkerOperationLock.Depth -eq 1) "exit left depth at $($global:CoworkerOperationLock.Depth)"
    }
    finally {
        Exit-CoworkerOperationLock
    }
    Expect ($null -eq $global:CoworkerOperationLock) 'lock still held after the outer exit'
}
Check 'lock balance: a completed child leaves the outer ownership intact, then releases' {
    $name = 'Global\CPA-lock-complete-' + [guid]::NewGuid().ToString('N')
    try {
        Enter-CoworkerOperationLock -Name $name
        & $lockChild -Name $name | Out-Null
        Expect ($global:CoworkerOperationLock.Depth -eq 1) 'completed child changed outer depth'
    }
    finally {
        Exit-CoworkerOperationLock
    }
    Expect ($null -eq $global:CoworkerOperationLock) 'lock still held after the outer exit'
}
Check 'lock: a second name in the same process is refused, not stacked' {
    $name = 'Global\CPA-lock-name-' + [guid]::NewGuid().ToString('N')
    try {
        Enter-CoworkerOperationLock -Name $name
        Expect-Throw { Enter-CoworkerOperationLock -Name ($name + '-other') } 'second lock name accepted'
    }
    finally {
        Exit-CoworkerOperationLock
    }
}
Check 'lock: every mutating script acquires, then guards the body with try/finally release (AST)' {
    $mutating = 'Install-CoworkerKeeper.ps1', 'Upgrade-CoworkerKeeper.ps1', 'Rollback-CoworkerKeeper.ps1',
        'Uninstall-CoworkerKeeper.ps1', 'Register-CoworkerKeeperService.ps1', 'Update-CreditManagerDll.ps1'
    $isCommand = { param($n, $name) ($n -is [System.Management.Automation.Language.CommandAst]) -and $n.GetCommandName() -ceq $name }
    foreach ($scriptName in $mutating) {
        $path = Join-Path $windowsDir $scriptName
        $tokens = $null; $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors)
        Expect (-not $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.TrapStatementAst] }, $true)) "$scriptName still uses trap"
        $enters = @($ast.FindAll({ param($n) & $isCommand $n 'Enter-CoworkerOperationLock' }, $true))
        Expect ($enters.Count -gt 0) "$scriptName never acquires the lock"
        $guardedReleases = 0
        foreach ($enter in $enters) {
            $pipeline = $enter.Parent
            $statements = @($pipeline.Parent.Statements)
            $index = [array]::IndexOf($statements, $pipeline)
            $next = if ($index -ge 0 -and $index + 1 -lt $statements.Count) { $statements[$index + 1] } else { $null }
            Expect ($next -is [System.Management.Automation.Language.TryStatementAst]) "$scriptName acquires the lock without an immediately following try"
            $releases = @($next.Finally.FindAll({ param($n) & $isCommand $n 'Exit-CoworkerOperationLock' }, $true))
            Expect ($releases.Count -eq 1) "$scriptName try does not release the lock in its finally"
            $guardedReleases++
        }
        $allReleases = @($ast.FindAll({ param($n) & $isCommand $n 'Exit-CoworkerOperationLock' }, $true))
        Expect ($allReleases.Count -eq $guardedReleases) "$scriptName releases the lock outside its finally (double release risk)"
    }
}

Check 'journal append: a missing journal is an error, not a silent drop' {
    Invoke-WithTempAppRoot {
        Expect-Throw { Add-CoworkerJournalEntry -Entry 'phase=binary-swapped' } 'entry dropped without a journal'
    }
}
Check 'journal append: valid entries land, duplicates and closed journals are refused' {
    Invoke-WithTempAppRoot {
        Start-CoworkerJournal -Operation 'upgrade' -Fields ([ordered]@{ prior_start_mode = 'Auto' })
        Add-CoworkerJournalEntry -Entry 'phase=journal-started'
        Expect-Throw { Add-CoworkerJournalEntry -Entry 'phase=journal-started' } 'duplicate phase accepted'
        Expect-Throw { Add-CoworkerJournalEntry -Entry 'status=completed' } 'hand-written status accepted'
        Expect-Throw { Add-CoworkerJournalEntry -Entry 'bad key=value' } 'malformed key accepted'
        $journal = Get-CoworkerJournal
        Expect (@($journal.Entries) -contains 'phase=journal-started') 'valid entry not written'
        Complete-CoworkerJournal -Status 'completed'
        Expect-Throw { Add-CoworkerJournalEntry -Entry 'phase=late-write' } 'write accepted after the journal was closed'
    }
}
Check 'journal append: a journal already closed by hand refuses further writes' {
    Invoke-WithTempAppRoot {
        Start-CoworkerJournal -Operation 'rollback'
        Add-Content -LiteralPath (Get-CoworkerJournalPath) -Value 'status=unwound'
        Expect-Throw { Add-CoworkerJournalEntry -Entry 'phase=rollback-started' } 'append accepted after terminal status'
    }
}

Check 'recovery hold: a verified hold disables startup before stopping and records the outcome' {
    Invoke-WithTempAppRoot {
        Start-CoworkerJournal -Operation 'upgrade'
        $log = [System.Collections.Generic.List[string]]::new()
        $ops = @{
            SetStartMode    = { param($mode) $log.Add("mode:$mode") }.GetNewClosure()
            StopService     = { $log.Add('stop') }.GetNewClosure()
            GetServiceState = { [pscustomobject]@{ State = 'Stopped'; StartMode = 'Disabled' } }
        }
        Expect ((Invoke-CoworkerRecoveryHold -Ops $ops) -ceq 'held') 'verified hold not reported as held'
        Expect (($log -join ',') -ceq 'mode:disabled,stop') "disable must precede stop: $($log -join ',')"
        Expect ((Get-CoworkerJournal).Entries -contains 'hold=verified-disabled-stopped') 'verified hold not recorded'
    }
}
Check 'recovery hold: a service still reading Running is reported unverified, never held' {
    Invoke-WithTempAppRoot {
        Start-CoworkerJournal -Operation 'rollback'
        $ops = @{
            SetStartMode    = { param($mode) }
            StopService     = { }
            GetServiceState = { [pscustomobject]@{ State = 'Running'; StartMode = 'Auto' } }
        }
        Expect ((Invoke-CoworkerRecoveryHold -Ops $ops) -ceq 'hold-failed') 'running service reported as held'
        Expect ((Get-CoworkerJournal).Entries -contains 'hold=unverified') 'unverified hold not recorded'
    }
}
Check 'recovery hold: a failed disable still attempts the stop and reports unverified' {
    Invoke-WithTempAppRoot {
        Start-CoworkerJournal -Operation 'upgrade'
        $log = [System.Collections.Generic.List[string]]::new()
        $ops = @{
            SetStartMode    = { throw 'sc refused' }
            StopService     = { $log.Add('stop') }.GetNewClosure()
            GetServiceState = { [pscustomobject]@{ State = 'Stopped'; StartMode = 'Auto' } }
        }
        Expect ((Invoke-CoworkerRecoveryHold -Ops $ops) -ceq 'hold-failed') 'failed disable reported as held'
        Expect ($log.Contains('stop')) 'stop skipped after a failed disable'
    }
}
Check 'recovery hold: a closed or absent journal needs no hold and touches nothing' {
    Invoke-WithTempAppRoot {
        $touched = [System.Collections.Generic.List[string]]::new()
        $ops = @{
            SetStartMode    = { param($mode) $touched.Add('mode') }.GetNewClosure()
            StopService     = { $touched.Add('stop') }.GetNewClosure()
            GetServiceState = { $touched.Add('state'); [pscustomobject]@{ State = 'Stopped'; StartMode = 'Disabled' } }.GetNewClosure()
        }
        Expect ((Invoke-CoworkerRecoveryHold -Ops $ops) -ceq 'not-required') 'absent journal held'
        Start-CoworkerJournal -Operation 'upgrade'
        Complete-CoworkerJournal -Status 'completed'
        Expect ((Invoke-CoworkerRecoveryHold -Ops $ops) -ceq 'not-required') 'closed journal held'
        Expect ($touched.Count -eq 0) "service touched: $($touched -join ',')"
    }
}

# The two factories return blocks that run later, so these checks use the real ones and replace only the
# cmdlets below them. The service name matches no real service, in case a stub is ever bypassed.
Check 'recovery hold: the real service ops stop, disable and read back the configured service' {
    Invoke-WithTempAppRoot {
        $savedName = $script:CoworkerServiceName
        $name = 'CpaCoworkerAbsent-' + [guid]::NewGuid().ToString('N')
        $script:CoworkerServiceName = $name
        try {
            $calls = [System.Collections.Generic.List[string]]::new()
            function sc.exe { $calls.Add("sc $($args -join ' ')"); $global:LASTEXITCODE = 0 }
            function Stop-Service { [CmdletBinding()] param([Parameter(Mandatory)] [string] $Name, [switch] $Force) $calls.Add("stop $Name") }
            function Get-CimInstance {
                [CmdletBinding()] param($ClassName, $Filter)
                $calls.Add("read $Filter")
                [pscustomobject]@{ State = 'Stopped'; StartMode = 'Disabled' }
            }
            Start-CoworkerJournal -Operation 'upgrade'
            $verdict = Invoke-CoworkerRecoveryHold
            Expect ($verdict -ceq 'held') "verdict $verdict"
            $expected = "sc config $name start= disabled|stop $name|read Name='$name'"
            Expect (($calls -join '|') -ceq $expected) "calls: $($calls -join '|')"
        }
        finally { $script:CoworkerServiceName = $savedName }
    }
}

# The manager starts the Rollback script with '&', so its functions live in that script's scope and not
# in the global one. A child pwsh started with -Command reproduces that; this suite's own -File run does not.
Check 'recovery ops: every adapter works when the script is started with &' {
    $root = New-TempRoot
    $harness = Join-Path $root 'harness.ps1'
    Set-Content -LiteralPath $harness -Value @'
param([string] $WindowsDir, [string] $Root, [string] $TestsDir)
$ErrorActionPreference = 'Stop'
. (Join-Path $WindowsDir 'CoworkerKeeper.Common.ps1')
. (Join-Path $WindowsDir 'Rollback-CoworkerKeeper.ps1') -FunctionsOnly
. (Join-Path $TestsDir 'Use-IsolatedCoworkerState.ps1')
$script:CoworkerServiceName = 'CpaCoworkerAbsent-' + [guid]::NewGuid().ToString('N')
$script:CoworkerAppRoot = $Root
$calls = [System.Collections.Generic.List[string]]::new()
function sc.exe { $calls.Add("sc $($args[0])"); $global:LASTEXITCODE = 0 }
function Start-Service { [CmdletBinding()] param([Parameter(Mandatory)] [string] $Name) $calls.Add("start $Name") }
function Get-CimInstance {
    [CmdletBinding()] param($ClassName, $Filter)
    $calls.Add("read $Filter")
    [pscustomobject]@{ State = 'Stopped'; StartMode = 'Disabled' }
}
function Wait-HealthyEndpoint { param($Url, $Label, $TimeoutSeconds) $calls.Add("ready $Url") }
function Step { param([string] $Name, [scriptblock] $Body) try { & $Body | Out-Null; "OK $Name" } catch { "BAD ${Name}: $($_.Exception.Message)" } }
$ops = New-CoworkerRecoveryOps -TargetExe (Get-Process -Id $PID).Path
$plan = [pscustomobject]@{ PriorState = 'Running'; PriorStartMode = 'Auto'; PriorDelayedAuto = $false }
Step 'unchanged recovery' { Invoke-CoworkerUnchangedRecovery -Plan $plan -Ops $ops }
Step 'installed version' { if (-not (& $ops.GetInstalledVersion)) { throw 'no version' } }
$versions = Join-Path $Root 'versions'
New-Item -ItemType Directory -Path $versions -Force | Out-Null
Step 'retention' { & $ops.RunRetention (Join-Path $versions 'kept') }
Step 'calls' {
    $name = $script:CoworkerServiceName
    $expected = "^sc query\|read Name='$name'\|sc config\|start $name\|ready http\S+/readyz$"
    if (($calls -join '|') -cnotmatch $expected) { throw ($calls -join '|') }
}
'@
    $command = "& '$harness' -WindowsDir '$windowsDir' -Root '$root' -TestsDir '$PSScriptRoot'"
    $output = @(& (Get-Process -Id $PID).Path -NoProfile -NonInteractive -Command $command 2>&1 | ForEach-Object { "$_" })
    $good = @($output | Where-Object { $_ -cmatch '\AOK ' })
    Expect ($good.Count -eq 4) ($output -join ' / ')
}

# --- Resume attempts, tamper refusal, compensation, availability, paths ---
$rollbackMarkers = @(
    'rollback-started', 'rollback-service-disabled', 'rollback-writer-stopped',
    'rollback-binary-replace-started', 'rollback-binary-restored',
    'rollback-scripts-restore-started', 'rollback-scripts-restored',
    'rollback-database-restore-started', 'rollback-database-restored',
    'rollback-compensation-started', 'rollback-compensation-verified', 'rollback-compensation-ready'
)
Check 'resume attempts: a rollback interrupted at every marker can be retried repeatedly' {
    Invoke-WithTempAppRoot {
        for ($k = 0; $k -lt $rollbackMarkers.Count; $k++) {
            Start-CoworkerJournal -Operation 'rollback' -Fields (New-CoworkerRollbackJournalFields `
                -PriorStartMode 'Auto' -PriorDelayedAuto $false -PriorState 'Running' `
                -RecoveryDir "$($script:CoworkerAppRoot)\versions\20260101-000000" -RestoreDatabase $false)
            foreach ($marker in $rollbackMarkers[0..$k]) { Add-CoworkerJournalEntry -Entry "phase=$marker" }
            for ($attempt = 1; $attempt -le 3; $attempt++) {
                $journal = Get-CoworkerJournal
                Add-CoworkerJournalEntry -Entry ('resume-attempt=' + (Get-CoworkerNextResumeAttempt -Entries $journal.Entries))
                foreach ($marker in $rollbackMarkers[0..$k]) { Add-CoworkerJournalEntry -Entry "phase=$marker" }
            }
            $final = Get-CoworkerJournal
            Expect ($final.Entries -contains 'resume-attempt=3') "attempt 3 missing at marker $k"
            Expect ((Get-CoworkerRecoveryStage -Operation 'rollback' -Phase $rollbackMarkers[$k]) -cne 'unknown') "marker $($rollbackMarkers[$k]) not recognised"
            Complete-CoworkerJournal -Status 'recovered'
        }
    }
}
Check 'resume attempts: tampered histories are refused on read, not interpreted' {
    Invoke-WithTempAppRoot {
        Start-CoworkerJournal -Operation 'upgrade'
        Add-Content -LiteralPath (Get-CoworkerJournalPath) -Value 'resume-attempt=2'
        Expect-Throw { Get-CoworkerJournal } 'skipped resume attempt accepted'
    }
    Invoke-WithTempAppRoot {
        Start-CoworkerJournal -Operation 'upgrade'
        Add-Content -LiteralPath (Get-CoworkerJournalPath) -Value @('phase=journal-started', 'phase=journal-started')
        Expect-Throw { Get-CoworkerJournal } 'duplicate phase in one attempt accepted'
    }
    Invoke-WithTempAppRoot {
        Start-CoworkerJournal -Operation 'upgrade'
        Add-Content -LiteralPath (Get-CoworkerJournalPath) -Value @('status=completed', 'phase=late-write')
        Expect-Throw { Get-CoworkerJournal } 'record after terminal status accepted'
    }
    Invoke-WithTempAppRoot {
        Start-CoworkerJournal -Operation 'upgrade'
        Add-Content -LiteralPath (Get-CoworkerJournalPath) -Value 'phase=Bad Phase'
        Expect-Throw { Get-CoworkerJournal } 'malformed phase accepted'
    }
    Invoke-WithTempAppRoot {
        Start-CoworkerJournal -Operation 'upgrade'
        Add-Content -LiteralPath (Get-CoworkerJournalPath) -Value 'resume-attempt=1'
        Add-CoworkerJournalEntry -Entry 'phase=journal-started'
        Expect ((Get-CoworkerJournal).Entries -contains 'phase=journal-started') 'valid resumed entry lost'
    }
}
# Compensation fixture: real files, a real journal and real archive copies. Only the
# service is faked; every file operation runs for real against the temp roots.
function Invoke-WithCompensationFixture {
    param([Parameter(Mandatory)] [scriptblock] $Body)
    $savedApp = $script:CoworkerAppRoot
    $savedConfig = $script:CoworkerConfigRoot
    $root = New-TempRoot
    $app = Join-Path $root 'app'
    $config = Join-Path $root 'config'
    $archiveDir = Join-Path $app 'pre-rollback-data\20260101-000000-aaaaaa'
    foreach ($dir in @($app, $config, $archiveDir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $script:CoworkerAppRoot = $app
    $script:CoworkerConfigRoot = $config
    try {
        $fx = [pscustomobject]@{
            App        = $app
            Config     = $config
            Exe        = Join-Path $app 'cpa-usage-keeper.exe'
            ExeArchive = Join-Path $app 'cpa-usage-keeper.exe.rollback-archive-20260101-000000-aaaaaa'
            Db         = Join-Path $config 'app.db'
            DbArchive  = Join-Path $archiveDir 'app.db'
            DbWal      = Join-Path $config 'app.db-wal'
        }
        Set-Content -LiteralPath $fx.ExeArchive -Value 'pre-rollback-binary' -NoNewline
        Set-Content -LiteralPath $fx.Exe -Value 'failed-binary' -NoNewline
        Set-Content -LiteralPath $fx.DbArchive -Value 'pre-rollback-db' -NoNewline
        Set-Content -LiteralPath $fx.Db -Value 'newer-db' -NoNewline
        & $Body $fx
    }
    finally {
        $script:CoworkerAppRoot = $savedApp
        $script:CoworkerConfigRoot = $savedConfig
    }
}
# Writes a journal the way the revert does: inventory first, then the phase markers in order.
function Start-CompensationJournal {
    param([Parameter(Mandatory)] $Fx, [Parameter(Mandatory)] [string[]] $Phases)
    Start-CoworkerJournal -Operation 'rollback' -Fields (New-CoworkerRollbackJournalFields `
        -PriorStartMode 'Auto' -PriorDelayedAuto $false -PriorState 'Running' `
        -RecoveryDir (Join-Path $Fx.App 'versions\20260101-000000') -RestoreDatabase $true)
    $targets = @(
        [pscustomobject]@{ Kind = 'bin'; Live = $Fx.Exe; Archive = $Fx.ExeArchive }
        [pscustomobject]@{ Kind = 'db'; Live = $Fx.Db; Archive = $Fx.DbArchive }
    )
    $absent = @([pscustomobject]@{ Kind = 'db'; Live = $Fx.DbWal })
    foreach ($line in (New-CoworkerCompensationInventoryLines -Targets $targets -Absent $absent)) {
        Add-CoworkerJournalEntry -Entry $line
    }
    foreach ($phase in $Phases) { Add-CoworkerJournalEntry -Entry "phase=$phase" }
}
# Production-shaped recovery ops: real hashing, copying and removal; a fake service.
function New-CompensationOps {
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.Generic.List[string]] $Log, [string] $State = 'Stopped', [string] $StartMode = 'Disabled')
    $service = @{ State = $State; StartMode = $StartMode }
    return @{
        GetPresence     = { 'Present' }.GetNewClosure()
        GetServiceState = { [pscustomobject]@{ State = $service.State; StartMode = $service.StartMode } }.GetNewClosure()
        SetStartMode    = { param([string] $ScMode) $Log.Add("mode:$ScMode"); $service.StartMode = 'Auto' }.GetNewClosure()
        StartService    = { $Log.Add('start'); $service.State = 'Running' }.GetNewClosure()
        WaitReady       = { $Log.Add('ready') }.GetNewClosure()
        GetFileSha256   = { param([string] $Path) (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant() }
        CopyFile        = { param([string] $Source, [string] $Destination) $Log.Add("copy:$(Split-Path -Leaf $Destination)"); Copy-Item -LiteralPath $Source -Destination $Destination -Force -ErrorAction Stop }.GetNewClosure()
        RemoveFile      = { param([string] $Path) $Log.Add("remove:$(Split-Path -Leaf $Path)"); Remove-Item -LiteralPath $Path -Force -ErrorAction Stop }.GetNewClosure()
        PathExists      = { param([string] $Path) Test-Path -LiteralPath $Path -PathType Leaf }
        AppendJournal   = { param([string] $Entry) $Log.Add($Entry); Add-CoworkerJournalEntry -Entry $Entry }.GetNewClosure()
    }
}
Check 'compensation: markers route to their lanes and the inventory is parsed from the journal' {
    Expect ((Get-CoworkerRecoveryStage -Operation 'rollback' -Phase 'rollback-compensation-started') -ceq 'compensate') 'started lane wrong'
    Expect ((Get-CoworkerRecoveryStage -Operation 'rollback' -Phase 'rollback-compensation-verified') -ceq 'compensate') 'verified lane wrong'
    Expect ((Get-CoworkerRecoveryStage -Operation 'rollback' -Phase 'rollback-compensation-ready') -ceq 'compensated') 'ready lane wrong'
    Expect ((Get-CoworkerRecoveryStage -Operation 'rollback' -Phase 'rollback-compensation-intent') -ceq 'unknown') 'retired intent marker still routed'
    Invoke-WithCompensationFixture {
        param($fx)
        Start-CompensationJournal -Fx $fx -Phases @('rollback-compensation-started')
        $plan = Get-CoworkerJournalPlan -Journal (Get-CoworkerJournal)
        Expect (@($plan.CompensationTargets).Count -eq 2) 'targets not parsed'
        Expect (@($plan.CompensationAbsent).Count -eq 1) 'absent member not parsed'
        Expect ($plan.CompensationTargets[0].Sha256 -cmatch '^[0-9a-f]{64}$') 'archive hash not parsed'
        Expect (-not $plan.HoldRecorded) 'hold reported without a hold entry'
    }
    Invoke-WithCompensationFixture {
        param($fx)
        $hash = 'a' * 64
        $good = "compensation_target=bin|$($fx.Exe)|$($fx.ExeArchive)|$hash"
        Expect-Throw { Get-CoworkerJournalPlan -Journal (New-TestJournal @{ operation = 'rollback' } -Entries @("compensation_target=weird|$($fx.Exe)|$($fx.ExeArchive)|$hash")) } 'unknown kind accepted'
        Expect-Throw { Get-CoworkerJournalPlan -Journal (New-TestJournal @{ operation = 'rollback' } -Entries @("compensation_target=bin|$($fx.Exe)|$($fx.ExeArchive)|not-a-hash")) } 'malformed hash accepted'
        Expect-Throw { Get-CoworkerJournalPlan -Journal (New-TestJournal @{ operation = 'rollback' } -Entries @("compensation_target=bin|$env:SystemRoot\evil.exe|$($fx.ExeArchive)|$hash")) } 'target outside the roots accepted'
        Expect-Throw { Get-CoworkerJournalPlan -Journal (New-TestJournal @{ operation = 'rollback' } -Entries @("compensation_target=bin|$($fx.Exe)|$env:SystemRoot\evil.exe|$hash")) } 'archive outside the app root accepted'
        Expect-Throw { Get-CoworkerJournalPlan -Journal (New-TestJournal @{ operation = 'rollback' } -Entries @("compensation_absent=db|$($fx.DbWal)|extra")) } 'malformed absence accepted'
        Expect ((Get-CoworkerJournalPlan -Journal (New-TestJournal @{ operation = 'rollback' } -Entries @($good))).CompensationTargets.Count -eq 1) 'valid record rejected'
    }
}
Check 'compensation: a started revert refuses to copy while the writer is not proven stopped' {
    Invoke-WithCompensationFixture {
        param($fx)
        Start-CompensationJournal -Fx $fx -Phases @('rollback-compensation-started')
        $log = [System.Collections.Generic.List[string]]::new()
        $plan = Get-CoworkerJournalPlan -Journal (Get-CoworkerJournal)
        Expect-Throw { Invoke-CoworkerCompensationRecovery -Plan $plan -Ops (New-CompensationOps -Log $log -State 'Running') } 'copy accepted under a running writer'
        Expect ((Get-Content -LiteralPath $fx.Db -Raw) -ceq 'newer-db') 'database touched while the writer ran'
        Expect ($log.Count -eq 0) "effects while the writer ran: $($log -join ',')"
    }
}
Check 'compensation: a tampered archive is refused before any copy' {
    Invoke-WithCompensationFixture {
        param($fx)
        Start-CompensationJournal -Fx $fx -Phases @('rollback-compensation-started')
        Set-Content -LiteralPath $fx.DbArchive -Value 'tampered' -NoNewline
        $log = [System.Collections.Generic.List[string]]::new()
        $plan = Get-CoworkerJournalPlan -Journal (Get-CoworkerJournal)
        Expect-Throw { Invoke-CoworkerCompensationRecovery -Plan $plan -Ops (New-CompensationOps -Log $log) } 'tampered archive restored'
        Expect ((Get-Content -LiteralPath $fx.Db -Raw) -ceq 'newer-db') 'database replaced from a tampered archive'
        Expect ($log.Count -eq 0) "effects on a tampered archive: $($log -join ',')"
    }
}
Check 'compensation: an interrupted started revert resumes and restores every target' {
    Invoke-WithCompensationFixture {
        param($fx)
        Start-CompensationJournal -Fx $fx -Phases @('rollback-compensation-started')
        # Crash after the binary copy and before the database copy.
        Copy-Item -LiteralPath $fx.ExeArchive -Destination $fx.Exe -Force
        $log = [System.Collections.Generic.List[string]]::new()
        $plan = Get-CoworkerJournalPlan -Journal (Get-CoworkerJournal)
        Expect ((Invoke-CoworkerCompensationRecovery -Plan $plan -Ops (New-CompensationOps -Log $log)) -ceq 'compensated') 'resumed started revert not completed'
        Expect ((Get-Content -LiteralPath $fx.Exe -Raw) -ceq 'pre-rollback-binary') 'binary not restored on resume'
        Expect ((Get-Content -LiteralPath $fx.Db -Raw) -ceq 'pre-rollback-db') 'database not restored on resume'
        Expect (-not (Test-Path -LiteralPath $fx.DbWal)) 'absent WAL survived the resume'
        $verifiedAt = $log.IndexOf('phase=rollback-compensation-verified')
        $startAt = $log.IndexOf('start')
        Expect ($verifiedAt -gt 0 -and $startAt -gt $verifiedAt) "service started before the verified marker: $($log -join ',')"
    }
}
Check 'compensation: a verified revert never copies the database again after the service could run' {
    Invoke-WithCompensationFixture {
        param($fx)
        Start-CompensationJournal -Fx $fx -Phases @('rollback-compensation-started', 'rollback-compensation-verified')
        Copy-Item -LiteralPath $fx.ExeArchive -Destination $fx.Exe -Force
        Copy-Item -LiteralPath $fx.DbArchive -Destination $fx.Db -Force
        # The service started after the verified marker and wrote its own database.
        Set-Content -LiteralPath $fx.Db -Value 'service-written' -NoNewline
        $log = [System.Collections.Generic.List[string]]::new()
        $plan = Get-CoworkerJournalPlan -Journal (Get-CoworkerJournal)
        Expect ((Invoke-CoworkerCompensationRecovery -Plan $plan -Ops (New-CompensationOps -Log $log -State 'Running')) -ceq 'compensated') 'verified revert not completed'
        Expect ((Get-Content -LiteralPath $fx.Db -Raw) -ceq 'service-written') 'database overwritten after the service ran'
        Expect (-not ($log -match '^copy:|^remove:')) "copy after reactivation: $($log -join ',')"
        Expect (-not $log.Contains('start')) 'running service started again'
    }
}
Check 'compensation: a verified revert refuses when a restored binary no longer matches' {
    Invoke-WithCompensationFixture {
        param($fx)
        Start-CompensationJournal -Fx $fx -Phases @('rollback-compensation-started', 'rollback-compensation-verified')
        Copy-Item -LiteralPath $fx.ExeArchive -Destination $fx.Exe -Force
        Set-Content -LiteralPath $fx.Exe -Value 'swapped-binary' -NoNewline
        $log = [System.Collections.Generic.List[string]]::new()
        $plan = Get-CoworkerJournalPlan -Journal (Get-CoworkerJournal)
        Expect-Throw { Invoke-CoworkerCompensationRecovery -Plan $plan -Ops (New-CompensationOps -Log $log) } 'mismatched binary accepted'
        Expect (-not $log.Contains('start')) 'service started on a mismatched binary'
    }
}
Check 'compensation: a ready revert only re-verifies and keeps the service running' {
    Invoke-WithCompensationFixture {
        param($fx)
        Start-CompensationJournal -Fx $fx -Phases @('rollback-compensation-started', 'rollback-compensation-verified', 'rollback-compensation-ready')
        Copy-Item -LiteralPath $fx.ExeArchive -Destination $fx.Exe -Force
        $log = [System.Collections.Generic.List[string]]::new()
        $plan = Get-CoworkerJournalPlan -Journal (Get-CoworkerJournal)
        Expect ((Invoke-CoworkerCompensationRecovery -Plan $plan -Ops (New-CompensationOps -Log $log -State 'Running' -StartMode 'Auto')) -ceq 'compensated') 'ready revert not completed'
        Expect (-not ($log -match '^copy:|^remove:|^start$')) "ready revert changed state: $($log -join ',')"
        Expect ((@((Get-CoworkerJournal).Entries | Where-Object { $_ -ceq 'phase=rollback-compensation-ready' })).Count -eq 1) 'ready marker repeated'
    }
}
Check 'compensation: a hold recorded before a started revert restores the prior start mode before the start' {
    Invoke-WithCompensationFixture {
        param($fx)
        Start-CompensationJournal -Fx $fx -Phases @('rollback-compensation-started')
        Add-CoworkerJournalEntry -Entry 'hold=verified-disabled-stopped'
        $log = [System.Collections.Generic.List[string]]::new()
        $plan = Get-CoworkerJournalPlan -Journal (Get-CoworkerJournal)
        Expect $plan.HoldRecorded 'hold not recognised'
        Expect ((Invoke-CoworkerCompensationRecovery -Plan $plan -Ops (New-CompensationOps -Log $log)) -ceq 'compensated') 'held revert not completed'
        $modeAt = @($log | Where-Object { $_ -like 'mode:*' })
        Expect ($modeAt.Count -eq 1) "prior mode not restored once: $($log -join ',')"
        Expect ($log.IndexOf($modeAt[0]) -lt $log.IndexOf('start')) "mode restored after the start: $($log -join ',')"
    }
}
Check 'finalization: a recorded hold restores the prior start mode before readiness' {
    Invoke-WithTempAppRoot {
        $log = [System.Collections.Generic.List[string]]::new()
        $recoveryDir = Join-Path $script:CoworkerAppRoot 'versions\20260101-000000'
        New-Item -ItemType Directory -Force -Path $recoveryDir | Out-Null
        Set-Content -LiteralPath (Join-Path $recoveryDir 'version.txt') -Value 'v9.9.9' -NoNewline
        $service = @{ State = 'Stopped'; StartMode = 'Disabled' }
        $ops = @{
            GetPresence         = { 'Present' }.GetNewClosure()
            GetServiceState     = { [pscustomobject]@{ State = $service.State; StartMode = $service.StartMode } }.GetNewClosure()
            SetStartMode        = { param([string] $ScMode) $log.Add("mode:$ScMode"); $service.StartMode = 'Auto' }.GetNewClosure()
            StartService        = { $log.Add('start'); $service.State = 'Running' }.GetNewClosure()
            WaitReady           = { $log.Add('ready') }.GetNewClosure()
            GetInstalledVersion = { 'v9.9.9' }
        }
        $plan = [pscustomobject]@{
            Operation = 'rollback'; Phase = 'rollback-readyz-passed'; RecoveryDir = $recoveryDir
            PriorStartMode = 'Auto'; PriorDelayedAuto = $false; StagedVersion = ''; HoldRecorded = $true
        }
        Expect ((Invoke-CoworkerFinalization -Plan $plan -Ops $ops) -ceq 'finalized') 'held finalization not completed'
        Expect ($log.Count -eq 3 -and $log[0] -like 'mode:*' -and $log[1] -ceq 'start' -and $log[2] -ceq 'ready') "unexpected effects: $($log -join ',')"
        $log.Clear()
        $service.StartMode = 'Disabled'
        $plan.HoldRecorded = $false
        Expect-Throw { Invoke-CoworkerFinalization -Plan $plan -Ops $ops } 'disabled service finalized without a recorded hold'
        Expect ($log.Count -eq 0) "effects without a recorded hold: $($log -join ',')"
    }
}
Check 'recovery: a journal that recorded a Stopped service completes offline without starting it' {
    $log = [System.Collections.Generic.List[string]]::new()
    $ops = @{
        SetStartMode    = { param([string] $ScMode) $log.Add("mode:$ScMode") }.GetNewClosure()
        StartService    = { $log.Add('start') }.GetNewClosure()
        CompleteJournal = { param([string] $Status) $log.Add("complete:$Status") }.GetNewClosure()
    }
    $plan = [pscustomobject]@{ PriorStartMode = 'Auto'; PriorDelayedAuto = $false; PriorState = 'Stopped' }
    Expect ((Invoke-CoworkerStoppedRecoveryCompletion -Plan $plan -Ops $ops) -ceq 'verification pending') 'verification not left pending'
    Expect ($log.Count -eq 2 -and $log[0] -like 'mode:*' -and $log[1] -ceq 'complete:recovered') "unexpected effects: $($log -join ',')"
    Expect (-not $log.Contains('start')) 'stopped recovery started the service'
}
Check 'payload guard: a file link at a payload destination is refused, including a dangling link' {
    $root = New-TempRoot
    $app = Join-Path $root 'app'
    New-Item -ItemType Directory -Force -Path $app | Out-Null
    $outside = Join-Path $root 'outside.exe'
    Set-Content -LiteralPath $outside -Value 'x' -NoNewline
    $linkedWinsw = Join-Path $app 'winsw.exe'
    New-Item -ItemType SymbolicLink -Path $linkedWinsw -Target $outside | Out-Null
    Expect-Throw { Assert-CoworkerPayloadTargetsSafe -Targets @($linkedWinsw) } 'linked payload accepted'
    $dangling = Join-Path $app 'cpa-usage-keeper.exe'
    New-Item -ItemType SymbolicLink -Path $dangling -Target (Join-Path $root 'missing.exe') | Out-Null
    Expect-Throw { Assert-CoworkerPayloadTargetsSafe -Targets @($dangling) } 'dangling payload link accepted'
}
Check 'payload guard: regular payload files and absent destinations pass' {
    $app = New-TempRoot
    $existing = Join-Path $app 'winsw.xml'
    Set-Content -LiteralPath $existing -Value '<service/>' -NoNewline
    Assert-CoworkerPayloadTargetsSafe -Targets @($existing, (Join-Path $app 'absent.exe'))
}
Check 'payload guard: a payload under a folder link is accepted, its file is checked as is' {
    $root = New-TempRoot
    $real = Join-Path $root 'real-app'
    New-Item -ItemType Directory -Force -Path $real | Out-Null
    Set-Content -LiteralPath (Join-Path $real 'winsw.xml') -Value '<service/>' -NoNewline
    $link = Join-Path $root 'linked-app'
    New-Item -ItemType SymbolicLink -Path $link -Target $real | Out-Null
    Assert-CoworkerPayloadTargetsSafe -Targets @((Join-Path $link 'winsw.xml'))
}
Check 'recovery ops: the file hash probe reads the live executable' {
    $exe = Join-Path (New-TempRoot) 'cpa-usage-keeper.exe'
    Set-Content -LiteralPath $exe -Value 'verified-binary' -NoNewline
    $ops = New-CoworkerRecoveryOps -TargetExe $exe
    Expect ((& $ops.GetFileSha256 $exe) -ceq (Get-Sha256 -Path $exe)) 'probe does not hash the live binary'
}
Check 'availability: an intentionally stopped or disabled service is refused for upgrade and rollback' {
    Expect-Throw { Assert-CoworkerServiceAvailableForOperation -StartMode 'Auto' -State 'Stopped' -Operation 'an upgrade' } 'stopped service accepted'
    Expect-Throw { Assert-CoworkerServiceAvailableForOperation -StartMode 'Disabled' -State 'Running' -Operation 'a rollback' } 'disabled service accepted'
    Assert-CoworkerServiceAvailableForOperation -StartMode 'Auto' -State 'Running' -Operation 'an upgrade'
}
$pathsRoot = New-TempRoot
$realApp = Join-Path $pathsRoot 'app'
$realConfig = Join-Path $pathsRoot 'config'
$incumbentApp = Join-Path $pathsRoot 'incumbent-app'
$incumbentWork = Join-Path $pathsRoot 'incumbent-work'
foreach ($dir in @($realConfig, $incumbentApp, $incumbentWork)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
Check 'deployment paths: a clean layout passes before any mutation' {
    Assert-CoworkerDeploymentPathsSafe -AppRoot $realApp -ConfigRoot $realConfig -IncumbentAppRoot $incumbentApp -IncumbentWorkDir $incumbentWork
}
Check 'deployment paths: a config root reached through a link to a free folder is accepted' {
    $link = Join-Path $pathsRoot 'config-link'
    New-Item -ItemType SymbolicLink -Path $link -Target $realConfig | Out-Null
    Assert-CoworkerDeploymentPathsSafe -AppRoot $realApp -ConfigRoot (Join-Path $link 'deep') -IncumbentAppRoot $incumbentApp -IncumbentWorkDir $incumbentWork
}
Check 'deployment paths: a config root reached through a link into an incumbent root is refused' {
    $link = Join-Path $pathsRoot 'config-into-incumbent'
    New-Item -ItemType SymbolicLink -Path $link -Target $incumbentWork | Out-Null
    Expect-Throw { Assert-CoworkerDeploymentPathsSafe -AppRoot $realApp -ConfigRoot $link -IncumbentAppRoot $incumbentApp -IncumbentWorkDir $incumbentWork } 'config root resolving into the incumbent accepted'
}
Check 'deployment paths: a logs redirect into an incumbent root is refused, one to a free folder is accepted' {
    $configWithLink = Join-Path $pathsRoot 'config-logs'
    New-Item -ItemType Directory -Force -Path $configWithLink | Out-Null
    New-Item -ItemType SymbolicLink -Path (Join-Path $configWithLink 'logs') -Target (Join-Path $pathsRoot 'elsewhere') | Out-Null
    Assert-CoworkerDeploymentPathsSafe -AppRoot $realApp -ConfigRoot $configWithLink -IncumbentAppRoot $incumbentApp -IncumbentWorkDir $incumbentWork
    $incumbentLogs = Join-Path $configWithLink 'backups'
    New-Item -ItemType SymbolicLink -Path $incumbentLogs -Target $incumbentApp | Out-Null
    Expect-Throw { Assert-CoworkerDeploymentPathsSafe -AppRoot $realApp -ConfigRoot $configWithLink -IncumbentAppRoot $incumbentApp -IncumbentWorkDir $incumbentWork } 'backups redirect into the incumbent accepted'
}
Check 'deployment paths: overlap with incumbent roots and between app and config is refused' {
    Expect-Throw { Assert-CoworkerDeploymentPathsSafe -AppRoot (Join-Path $incumbentApp 'sub') -ConfigRoot $realConfig -IncumbentAppRoot $incumbentApp -IncumbentWorkDir $incumbentWork } 'app root inside incumbent accepted'
    Expect-Throw { Assert-CoworkerDeploymentPathsSafe -AppRoot $realApp -ConfigRoot $realApp -IncumbentAppRoot $incumbentApp -IncumbentWorkDir $incumbentWork } 'app and config overlap accepted'
}
Check 'lock: uses the supported MutexAcl and ThreadingAclExtensions APIs' {
    $source = Get-Content -LiteralPath (Join-Path $windowsDir 'CoworkerKeeper.Common.ps1') -Raw
    Expect ($source.Contains('[System.Threading.MutexAcl]::Create(')) 'lock does not create through MutexAcl'
    Expect ($source.Contains('[System.Threading.ThreadingAclExtensions]::GetAccessControl($mutex)')) 'lock ACL not read through ThreadingAclExtensions'
    Expect ([System.Threading.MutexAcl].GetMethods().Where({ $_.Name -eq 'Create' }).Count -gt 0) 'MutexAcl.Create missing on this runtime'
    Expect ([System.Threading.ThreadingAclExtensions].GetMethods().Where({ $_.Name -eq 'GetAccessControl' }).Count -gt 0) 'ThreadingAclExtensions.GetAccessControl missing'
}
Check 'ordering: each guard precedes its first mutation in the source' {
    $install = Get-Content -LiteralPath (Join-Path $windowsDir 'Install-CoworkerKeeper.ps1') -Raw
    Expect ($install.IndexOf('Assert-CoworkerDeploymentPathsSafe') -lt $install.IndexOf("Start-CoworkerJournal -Operation 'install'")) 'install path guard after journal'
    Expect ($install.IndexOf('Assert-CoworkerPayloadTargetsSafe') -lt $install.IndexOf("Start-CoworkerJournal -Operation 'install'")) 'payload guard after journal'
    $upgrade = Get-Content -LiteralPath (Join-Path $windowsDir 'Upgrade-CoworkerKeeper.ps1') -Raw
    Expect ($upgrade.IndexOf('Assert-CoworkerServiceAvailableForOperation') -lt $upgrade.IndexOf("Start-CoworkerJournal -Operation 'upgrade'")) 'upgrade availability guard after journal'
    Expect ($upgrade.Contains('catch {') -and $upgrade.Contains('Invoke-CoworkerRecoveryHold')) 'upgrade has no unexpected-error hold'
    $rollback = Get-Content -LiteralPath (Join-Path $windowsDir 'Rollback-CoworkerKeeper.ps1') -Raw
    Expect ($rollback.IndexOf('Assert-CoworkerServiceAvailableForOperation') -lt $rollback.IndexOf("Start-CoworkerJournal -Operation 'rollback'")) 'rollback availability guard after journal'
    $startedAt = $rollback.IndexOf("Add-CoworkerJournalEntry -Entry 'phase=rollback-compensation-started'")
    $firstCopyAt = $rollback.IndexOf('Copy-Item -LiteralPath (Join-Path $scriptArchiveDir $name) -Destination $dest')
    Expect ($startedAt -gt 0 -and $firstCopyAt -gt $startedAt) 'compensation started marker is not recorded before the first compensating write'
    $verifiedAt = $rollback.IndexOf("Add-CoworkerJournalEntry -Entry 'phase=rollback-compensation-verified'")
    $startAt = $rollback.IndexOf('Wait-HealthyEndpoint -Url (Get-CoworkerHealthUrls -ParserPath $ParserPath).Readyz -Label ''coworker keeper readiness after reverted rollback''')
    Expect ($verifiedAt -gt $firstCopyAt -and $startAt -gt $verifiedAt) 'compensation verified marker is not recorded before the service starts'
    Expect (-not $rollback.Contains('rollback-compensation-intent')) 'retired intent marker still written'
    $stoppedAt = $rollback.IndexOf('Invoke-CoworkerStoppedRecoveryCompletion -Plan $journalPlan')
    Expect ($stoppedAt -gt 0 -and $stoppedAt -lt $rollback.IndexOf("Write-Step 'Starting and verifying the restored version'")) 'stopped recovery does not bypass the start'
    Expect ($rollback.Contains('Invoke-CoworkerRecoveryHold | Out-Null')) 'rollback failure does not hold the service'
}

Check 'inherited rollback: a database choice that contradicts the upgrade journal is refused' {
    $recorded = [pscustomobject]@{ RestoreDatabaseRecorded = $true; RestoreDatabase = $true }
    Expect-Throw { Assert-CoworkerInheritedDatabaseDecision -Plan $recorded -RestoreDatabase $false } 'contradicting choice accepted'
    Assert-CoworkerInheritedDatabaseDecision -Plan $recorded -RestoreDatabase $true
    Assert-CoworkerInheritedDatabaseDecision -Plan ([pscustomobject]@{ RestoreDatabaseRecorded = $false; RestoreDatabase = $false }) -RestoreDatabase $true
}

Check 'rollback: a prior start-mode override is reserved for inherited or recovered runs' {
    Expect-Throw { Assert-CoworkerPriorOverrideScope -PriorStartMode 'Auto' -PriorDelayedAuto $false -InheritedJournal $false -RecoverInterrupted $false } 'standalone start-mode override accepted'
    Expect-Throw { Assert-CoworkerPriorOverrideScope -PriorStartMode '' -PriorDelayedAuto $true -InheritedJournal $false -RecoverInterrupted $false } 'standalone delayed-auto override accepted'
    Assert-CoworkerPriorOverrideScope -PriorStartMode 'Auto' -PriorDelayedAuto $false -InheritedJournal $true -RecoverInterrupted $false
    Assert-CoworkerPriorOverrideScope -PriorStartMode 'Auto' -PriorDelayedAuto $false -InheritedJournal $false -RecoverInterrupted $true
    Assert-CoworkerPriorOverrideScope -PriorStartMode '' -PriorDelayedAuto $false -InheritedJournal $false -RecoverInterrupted $false
}

Check 'upgrade capacity: the budget is the binary plus the staging rule for the live database and WAL' {
    $directory = Join-Path ([IO.Path]::GetTempPath()) ('coworker-capacity-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $directory | Out-Null
    try {
        $exe = Join-Path $directory 'cpa-usage-keeper.exe'
        $database = Join-Path $directory 'app.db'
        [IO.File]::WriteAllBytes($exe, (New-Object byte[] 100))
        [IO.File]::WriteAllBytes($database, (New-Object byte[] 1000))
        [IO.File]::WriteAllBytes("$database-wal", (New-Object byte[] 23))
        $budget = Get-CoworkerCaptureBudgetBytes -ExePath $exe -DatabasePath $database
        Expect ($budget -eq (100 + (Get-CoworkerRequiredStagingBytes -DatabaseBytes 1000 -WalBytes 23))) "budget $budget does not follow the staging rule"
        Expect-Throw { Assert-CoworkerVolumeBudget -Path $directory -RequiredBytes $budget -AvailableBytes ($budget - 1) } 'one byte short of the budget accepted'
        Assert-CoworkerVolumeBudget -Path $directory -RequiredBytes $budget -AvailableBytes $budget
        $withoutDatabase = Get-CoworkerCaptureBudgetBytes -ExePath $exe -DatabasePath (Join-Path $directory 'absent.db')
        Expect ($withoutDatabase -eq 100) "a missing database should need only the binary, got $withoutDatabase"
    }
    finally {
        Remove-Item -LiteralPath $directory -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Check 'upgrade capacity: the pre-downtime check precedes the service disable and the journal, and the post-stop check remains' {
    $upgrade = Get-Content -LiteralPath (Join-Path $windowsDir 'Upgrade-CoworkerKeeper.ps1') -Raw
    $preDowntimeAt = $upgrade.IndexOf("Write-Step 'Checking recovery point capacity before downtime'")
    $disableAt = $upgrade.IndexOf("Write-Step 'Disabling service before capturing recovery point'")
    $journalAt = $upgrade.IndexOf("Start-CoworkerJournal -Operation 'upgrade'")
    Expect ($preDowntimeAt -gt 0 -and $preDowntimeAt -lt $disableAt -and $disableAt -lt $journalAt) 'capacity is not proven before downtime'
    Expect ($upgrade.LastIndexOf('Assert-CoworkerVolumeBudget -Path $versionsRoot') -gt $disableAt) 'post-stop capacity check missing'
}

Check 'volume budget: a copy that exceeds free space is refused before it starts' {
    Expect-Throw { Assert-CoworkerVolumeBudget -Path 'C:\' -RequiredBytes 100 -AvailableBytes 99 } 'short volume accepted'
    Assert-CoworkerVolumeBudget -Path 'C:\' -RequiredBytes 100 -AvailableBytes 100
}

# --- Script sandboxes: the real gate, Upgrade and Rollback scripts in a child pwsh -----------
# A sandbox is a temp folder holding the script under test beside a stub Common that loads the real
# one, isolates its state and then fakes the service, firewall and account probes.
$commonStubHead = @'
. '__WINDOWS__/CoworkerKeeper.Common.ps1'
. '__WINDOWS__/tests/Use-IsolatedCoworkerState.ps1'
$script:CoworkerAppRoot = Join-Path $env:STUB_ROOT 'app'
$script:CoworkerConfigRoot = Join-Path $env:STUB_ROOT 'config'
$script:IncumbentAppRoot = Join-Path $env:STUB_ROOT 'incumbent'
function Assert-Administrator { }
function Assert-CoworkerLocationsResolved { }
function Write-Call { param([string] $Line) Add-Content -LiteralPath (Join-Path $env:STUB_ROOT 'calls.txt') -Value $Line }
function Test-CoworkerServicePresence { 'Present' }
'@
function New-ScriptSandbox {
    param([Parameter(Mandatory)] [string] $Script, [Parameter(Mandatory)] [string] $Stub)
    $root = New-TempRoot
    foreach ($dir in 'bundle', 'app', 'config', 'incumbent') { New-Item -ItemType Directory -Path (Join-Path $root $dir) | Out-Null }
    Copy-Item -LiteralPath (Join-Path $windowsDir $Script) -Destination (Join-Path $root 'bundle')
    $text = ($commonStubHead + "`n" + $Stub).Replace('__WINDOWS__', $windowsDir)
    Set-Content -LiteralPath (Join-Path $root 'bundle/CoworkerKeeper.Common.ps1') -Value $text -Encoding utf8
    return $root
}
function Write-TestVersionExe {
    param([string] $Path, [string] $Version)
    [IO.File]::WriteAllText($Path, "#!/bin/sh`necho $Version`n")
    & chmod +x $Path
}
function Invoke-SandboxScript {
    param([string] $Root, [string] $Name, [string[]] $Arguments = @(), [hashtable] $Environment = @{})
    $all = @{ STUB_ROOT = $Root; TEMP = $Root } + $Environment
    foreach ($key in $all.Keys) { Set-Item -LiteralPath "env:$key" -Value ([string]$all[$key]) }
    try {
        $output = & ([Environment]::ProcessPath) -NoProfile -NonInteractive -File (Join-Path $Root "bundle/$Name") @Arguments 2>&1 | Out-String -Width 4096
        $calls = Join-Path $Root 'calls.txt'
        return [pscustomobject]@{
            Exit   = $LASTEXITCODE
            # A thrown message wraps at the host's width behind a "|" gutter; rejoin it.
            Output = ($output -replace "`e\[[0-9;]*m", '' -replace '\r?\n[ ]*\|[ ]+', ' ')
            Calls  = @(if (Test-Path -LiteralPath $calls) { Get-Content -LiteralPath $calls })
        }
    }
    finally { foreach ($key in $all.Keys) { Remove-Item -LiteralPath "env:$key" -ErrorAction SilentlyContinue } }
}

# The gate and Upgrade sandboxes run a shell script as the keeper binary, so they need Linux.
if (-not $IsWindows) {

# --- Deployment gates ----------------------------------------------------------------------
# The clock only moves when a script sleeps, so the 180 s waits finish at once.
$gateStub = @'
$script:CoworkerPort = [int]$env:STUB_PORT
$script:stubNow = [datetime]::Now
function Get-Date { $script:stubNow }
function Start-Sleep { param([int] $Seconds, [int] $Milliseconds) $script:stubNow = $script:stubNow.AddSeconds($Seconds).AddMilliseconds($Milliseconds) }
$stubWait = ${function:Wait-HealthyEndpoint}
function Wait-HealthyEndpoint { param($Url, $Label, $TimeoutSeconds) Write-Call "wait $Label $TimeoutSeconds"; & $stubWait -Url $Url -Label $Label -TimeoutSeconds $TimeoutSeconds }
function Get-Service { [CmdletBinding()] param($Name) [pscustomobject]@{ Status = 'Running' } }
function Assert-CoworkerRegisteredService { param($ExpectedPathName) }
function Get-CoworkerServiceFailureActions { }
function Test-CoworkerScFailureShape { param($Parsed, $ResetSeconds, $RestartDelaysMs) [pscustomobject]@{ Ok = $true } }
# The port has a listener only once /readyz has answered 200.
function Get-NetTCPConnection { [CmdletBinding()] param($LocalPort, $State) if ((Invoke-RestMethod "http://127.0.0.1:$($env:STUB_PORT)/_ready").ready) { [pscustomobject]@{ OwningProcess = 1 } } }
function Get-CimInstance { [CmdletBinding()] param($ClassName, $Filter) [pscustomobject]@{ ExecutablePath = 'keeper' } }
function Test-CoworkerListenerIsKeeper { param($ExecutablePath, $ExpectedExecutable) $true }
function Get-CoworkerHealthUrls { param($ParserPath) @{ Health = "http://127.0.0.1:$($env:STUB_PORT)/healthz"; Readyz = "http://127.0.0.1:$($env:STUB_PORT)/readyz"; Base = '/base' } }
function Read-DotenvEntries { param($EnvFilePath, $ParserPath) @{} }
function Assert-DotenvNoCaseCollisions { param($Parsed, $Source) }
function Get-CoworkerIncumbentAppPort { param($Entries) 1 }
function Get-KeeperHealthUrl { param($EnvFilePath, $Port, $ParserPath) "http://127.0.0.1:$($env:STUB_PORT)/main" }
function Assert-CoworkerWinSwAutoRefreshDisabled { param($XmlPath) }
function Read-CoworkerEnv {
    param($ParserPath)
    @{ CREDIT_MANAGER_BASE_URL = 'http://stub'; CREDIT_MANAGER_ADMIN_KEY = 'k'; LOGIN_PASSWORD = ' stub-pässword-رمز '; MAIN_SQLITE_PATH = (Join-Path $env:STUB_ROOT 'incumbent/app.db') }
}
function Invoke-CreditManagerPricingRequest { param($BaseUrl, $BearerToken, $Model, $TimeoutSec) if ($env:STUB_OUTAGE -eq '1') { throw 'pricing unreachable' } }
function Test-CreditManagerEffectivePricing { param($Response, $Model) [pscustomobject]@{ Ok = $true; Warnings = @() } }
function Get-CoworkerPhysicalPath { param($Path) $Path }
function New-StubAccount {
    [pscustomobject]@{} | Add-Member -MemberType ScriptMethod -Name Translate -Value { param($Type) [pscustomobject]@{ Value = 'S-1-5-80-1' } } -PassThru
}
function New-Object {
    param([Parameter(Position = 0)] $TypeName, [Parameter(Position = 1)] $ArgumentList)
    if ($TypeName -eq 'System.Security.Principal.NTAccount') { return New-StubAccount }
    Microsoft.PowerShell.Utility\New-Object -TypeName $TypeName -ArgumentList $ArgumentList
}
function Get-Acl {
    param($LiteralPath)
    if ($env:STUB_OUTAGE -eq '1') { throw 'acl unreadable' }
    [pscustomobject]@{ Access = @([pscustomobject]@{ IdentityReference = (New-StubAccount); AccessControlType = 'Allow'; FileSystemRights = [System.Security.AccessControl.FileSystemRights]::Read
                InheritanceFlags = [System.Security.AccessControl.InheritanceFlags]::ObjectInherit; PropagationFlags = [System.Security.AccessControl.PropagationFlags]::NoPropagateInherit }) }
}
function Test-CoworkerFileReadGranted { param($Path, $Sid) $env:STUB_OUTAGE -ne '1' }
function Read-CoworkerAclLedger { if ($env:STUB_OUTAGE -eq '1') { throw 'ledger unreadable' }; [pscustomobject]@{ Entries = @(); Path = 'ledger' } }
function Test-CoworkerPortCovered { $true }
function Get-NetFirewallRule { [CmdletBinding()] param($Name) [pscustomobject]@{ Name = $Name } }
function Test-CoworkerOwnedFirewallRuleCorrect { param($Rule) $env:STUB_RULE_NARROWED -ne '1' }
function Test-CoworkerFirewallRuleIdentity { param($Rule, $Port) $true }
function Read-CoworkerProtectedNetworkScope { if ($env:STUB_NO_SCOPE -ne '1') { [pscustomobject]@{ Canonical = '192.168.1.5' } } }
function Get-CoworkerForeignExposureNotice { }
'@

# One loopback server plays the coworker keeper and the Main keeper.
$gateState = [hashtable]::Synchronized(@{})
$gatePort = 0
$gateListener = $null
for ($attempt = 1; $attempt -le 20; $attempt++) {
    $probe = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
    $probe.Start()
    $gatePort = ([System.Net.IPEndPoint]$probe.LocalEndpoint).Port
    $probe.Stop()
    $gateListener = [System.Net.HttpListener]::new()
    $gateListener.Prefixes.Add("http://127.0.0.1:$gatePort/")
    try { $gateListener.Start(); break }
    catch { if ($attempt -eq 20) { throw } }
}
$gateServer = [powershell]::Create()
[void]$gateServer.AddScript({
        param($Listener, $State)
        while ($Listener.IsListening) {
            try { $context = $Listener.GetContext() } catch { break }
            $request = $context.Request
            $response = $context.Response
            $body = ''
            $code = 200
            # The real router refuses every non-GET without the request-intent header, before any handler.
            if ($request.HttpMethod -cne 'GET' -and $request.Headers['X-CPA-Usage-Keeper-Request'] -cne 'fetch') {
                $State.Refused++
                $response.StatusCode = 403
                $response.Close()
                continue
            }
            switch ($request.Url.AbsolutePath) {
                '/healthz' { }
                '/readyz' { if ($State.NotReady -gt 0) { $State.NotReady--; $code = 503 } else { $State.Ready = $true } }
                '/_ready' { $body = '{"ready":' + ([string][bool]$State.Ready).ToLowerInvariant() + '}' }
                '/main' { if ($State.MainDown) { $code = 500 } }
                '/base/api/v1/auth/login' {
                    $State.Logins++
                    $State.ContentType = $request.ContentType
                    $sent = [IO.StreamReader]::new($request.InputStream, [Text.UTF8Encoding]::new($false, $true)).ReadToEnd() | ConvertFrom-Json
                    # A coworker install answers 204 and sets its own cookie name under the base path.
                    if ($request.HttpMethod -ceq 'POST' -and $sent.password -ceq 'stub-pässword-رمز') {
                        $code = 204
                        $response.Headers.Add('Set-Cookie', 'cpa_usage_keeper_coworker_session=stub-cookie; Path=/base; HttpOnly; SameSite=Lax')
                    }
                    else { $code = 401 }
                }
                '/base/api/v1/status' {
                    $cookie = $request.Cookies['cpa_usage_keeper_coworker_session']
                    if (-not $cookie -or $cookie.Value -cne 'stub-cookie') { $code = 401 }
                    else {
                        $index = [math]::Min([int]$State.Reads, $State.Statuses.Count - 1)
                        $State.Reads++
                        $body = $State.Statuses[$index]
                    }
                }
                default { $code = 404 }
            }
            $response.StatusCode = $code
            if ($body) {
                $response.ContentType = 'application/json'
                $bytes = [Text.Encoding]::UTF8.GetBytes($body)
                $response.OutputStream.Write($bytes, 0, $bytes.Length)
            }
            $response.Close()
        }
    }).AddArgument($gateListener).AddArgument($gateState)
$gateServerHandle = $gateServer.BeginInvoke()

$upgradeStart = [datetime]::UtcNow
function New-MirrorStatus {
    param([int] $Round, [string] $State = 'fresh', [string] $ErrorClass = '', [int] $SuccessMinutes = 1)
    $success = $upgradeStart.AddMinutes($SuccessMinutes).ToString('o')
    return @{ coworker_sync = @{ last_attempt_at = $upgradeStart.AddSeconds($Round).ToString('o'); tables = @(
                @{ name = 'usage_events'; state = 'fresh'; error_class = ''; last_success_at = $success }
                @{ name = 'quota_cycles'; state = $State; error_class = $ErrorClass; last_success_at = $(if ($State -eq 'pending') { $null } else { $success }) }
            )
        }
    } | ConvertTo-Json -Depth 5 -Compress
}
function Invoke-GateRun {
    param([string[]] $Statuses = @((New-MirrorStatus -Round 1)), [switch] $Install, [switch] $Outage, [int] $NotReady = 0, [hashtable] $Environment = @{})
    $gateState.Statuses = $Statuses
    $gateState.Reads = 0
    $gateState.Logins = 0
    $gateState.Refused = 0
    $gateState.Ready = $false
    $gateState.NotReady = $NotReady
    $gateState.MainDown = [bool]$Outage
    $root = New-ScriptSandbox -Script 'Test-CoworkerKeeperDeployment.ps1' -Stub $gateStub
    try {
        Write-TestVersionExe -Path (Join-Path $root 'app/cpa-usage-keeper.exe') -Version 'v-test'
        [IO.File]::WriteAllText((Join-Path $root 'incumbent/app.db'), 'db')
        $arguments = @('-ExpectedVersion', 'v-test')
        if (-not $Install) { $arguments += @('-UpgradeStartedUtc', $upgradeStart.ToString('o')) }
        return Invoke-SandboxScript -Root $root -Name 'Test-CoworkerKeeperDeployment.ps1' -Arguments $arguments `
            -Environment (@{ STUB_PORT = $gatePort; STUB_OUTAGE = $(if ($Outage) { '1' } else { '0' }) } + $Environment)
    }
    finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}

$outsideGates = 'incumbent keeper health', 'pricing/effective', 'inherited read ACE', 'read every existing incumbent', 'ACL ledger'
try {
    Check 'gates: a listener that appears only once the keeper is ready passes' {
        $run = Invoke-GateRun -Install -NotReady 3
        Expect ($run.Exit -eq 0) "exit $($run.Exit): $($run.Output)"
        Expect (@($run.Calls -like 'wait coworker keeper* 30').Count -eq 2) "install waits: $($run.Calls -join '|')"
        Expect ($gateState.Logins -eq 0) 'the install gates logged in'
    }
    Check 'gates: an upgrade waits 180 s for a slow keeper' {
        $run = Invoke-GateRun -NotReady 60
        Expect ($run.Exit -eq 0) "exit $($run.Exit): $($run.Output)"
        Expect ($run.Calls -contains 'wait coworker keeper readiness 180') "upgrade waits: $($run.Calls -join '|')"
    }
    Check 'gates: an outside outage fails the install gates' {
        $run = Invoke-GateRun -Install -Outage
        Expect ($run.Exit -eq 1) "exit $($run.Exit): $($run.Output)"
        foreach ($gate in $outsideGates) { Expect ($run.Output -match "FAIL  [^\r\n]*$gate") "$gate did not fail: $($run.Output)" }
    }
    Check 'gates: an outside outage only warns after an upgrade swap' {
        $run = Invoke-GateRun -Outage
        Expect ($run.Exit -eq 0) "exit $($run.Exit): $($run.Output)"
        Expect ($run.Output -notmatch 'FAIL  ') "a gate failed: $($run.Output)"
        foreach ($gate in $outsideGates) { Expect ($run.Output -match "WARN  [^\r\n]*$gate") "$gate did not warn: $($run.Output)" }
    }
    Check 'mirror gate: tables copied after the start pass and no secret is printed' {
        $run = Invoke-GateRun
        Expect ($run.Exit -eq 0 -and $run.Output -match 'PASS  mirror') "exit $($run.Exit): $($run.Output)"
        Expect ($gateState.Logins -eq 1) "logins $($gateState.Logins)"
        Expect ($run.Output -notmatch 'stub-p|stub-cookie|last_success_at') 'a secret or response body was printed'
        Expect ($gateState.Refused -eq 0 -and $gateState.ContentType -ceq 'application/json; charset=utf-8') "refused $($gateState.Refused), content type '$($gateState.ContentType)'"
    }
    # One status read per 5 s: 30 reads per attempt time is a new sync round every 150 s.
    Check 'mirror gate: slow rounds extend the wait until a seen failure is confirmed' {
        $statuses = @(foreach ($round in 1, 2, 3) { @(New-MirrorStatus -Round $round -State failed -ErrorClass source_schema) * 30 })
        $run = Invoke-GateRun -Statuses $statuses
        Expect ($run.Exit -eq 1 -and $run.Output -match 'FAIL  mirror[^\r\n]*quota_cycles[^\r\n]*source_schema') "exit $($run.Exit): $($run.Output)"
    }
    Check 'mirror gate: a failure cleared after 180 s passes' {
        $run = Invoke-GateRun -Statuses (@(@(New-MirrorStatus -Round 1 -State failed -ErrorClass sync) * 50) + (New-MirrorStatus -Round 2))
        Expect ($run.Exit -eq 0 -and $run.Output -match 'PASS  mirror') "exit $($run.Exit): $($run.Output)"
    }
    Check 'mirror gate: an unconfirmed failure warns at the 600 s cap and names the table' {
        $run = Invoke-GateRun -Statuses @(New-MirrorStatus -Round 1 -State failed -ErrorClass source_schema)
        Expect ($run.Exit -eq 0 -and $run.Output -match 'WARN  mirror[^\r\n]*quota_cycles \(failed: source_schema\)') "exit $($run.Exit): $($run.Output)"
        Expect ($gateState.Reads -ge 115 -and $gateState.Reads -le 125) "status reads $($gateState.Reads)"
    }
    Check 'mirror gate: a pending table is named in the warning' {
        $run = Invoke-GateRun -Statuses @(New-MirrorStatus -Round 1 -State pending)
        Expect ($run.Output -match 'WARN  mirror[^\r\n]*quota_cycles \(pending\)' -and $gateState.Reads -le 40) "reads $($gateState.Reads): $($run.Output)"
    }
    Check 'gates: without a saved scope a hand-narrowed rule of this install passes' {
        $run = Invoke-GateRun -Install -Environment @{ STUB_NO_SCOPE = '1'; STUB_RULE_NARROWED = '1' }
        Expect ($run.Exit -eq 0) "exit $($run.Exit): $($run.Output)"
        $run = Invoke-GateRun -Install -Environment @{ STUB_RULE_NARROWED = '1' }
        Expect ($run.Exit -eq 1 -and $run.Output -match 'FAIL  [^\r\n]*firewall rule') "saved scope: exit $($run.Exit): $($run.Output)"
    }
    Check 'mirror gate: a table failed in two rounds fails and names table and class' {
        $run = Invoke-GateRun -Statuses @(1, 2, 3 | ForEach-Object { New-MirrorStatus -Round $_ -State failed -ErrorClass source_schema })
        Expect ($run.Exit -eq 1 -and $run.Output -match 'FAIL  mirror[^\r\n]*quota_cycles[^\r\n]*source_schema') "exit $($run.Exit): $($run.Output)"
        Expect ($gateState.Logins -eq 1) "logins $($gateState.Logins)"
    }
    Check 'mirror gate: a table that failed once and is then copied passes' {
        # The second read is the next round before it reached this table, so it still shows the first failure.
        $run = Invoke-GateRun -Statuses @((New-MirrorStatus -Round 1 -State failed -ErrorClass sync), (New-MirrorStatus -Round 2 -State failed -ErrorClass sync), (New-MirrorStatus -Round 2))
        Expect ($run.Exit -eq 0 -and $run.Output -match 'PASS  mirror') "exit $($run.Exit): $($run.Output)"
    }
    Check 'mirror gate: an unreachable Main warns and keeps the upgrade' {
        $run = Invoke-GateRun -Statuses @(1, 2, 3, 4 | ForEach-Object { New-MirrorStatus -Round $_ -State failed -ErrorClass source_unavailable })
        Expect ($run.Exit -eq 0 -and $run.Output -match 'WARN  mirror') "exit $($run.Exit): $($run.Output)"
    }
    Check 'mirror gate: tables still pending, or copied only before the start, warn after the wait' {
        foreach ($status in (New-MirrorStatus -Round 1 -State pending), (New-MirrorStatus -Round 1 -SuccessMinutes -5)) {
            $run = Invoke-GateRun -Statuses @($status)
            Expect ($run.Exit -eq 0 -and $run.Output -match 'WARN  mirror') "exit $($run.Exit): $($run.Output)"
            Expect ($gateState.Reads -ge 30) "only $($gateState.Reads) status reads"
        }
    }
    Check 'mirror gate: a status without coworker_sync fails' {
        $run = Invoke-GateRun -Statuses @('{"running":true}')
        Expect ($run.Exit -eq 1 -and $run.Output -match 'FAIL  mirror[^\r\n]*coworker_sync') "exit $($run.Exit): $($run.Output)"
    }
}
finally {
    $gateListener.Close()
    try { [void]$gateServer.EndInvoke($gateServerHandle) } catch { }
    $gateServer.Dispose()
}

# --- Upgrade script --------------------------------------------------------------------------
$upgradeStub = @'
function Enter-CoworkerOperationLock { }
function Exit-CoworkerOperationLock { }
function Assert-NoCoworkerJournal { }
function Assert-KeeperZipVerified { param($ZipPath, $ExpectedSha256) }
function Expand-Archive { param($LiteralPath, $DestinationPath, [switch] $Force) Copy-Item -LiteralPath $LiteralPath -Destination (Join-Path $DestinationPath 'cpa-usage-keeper.exe') }
function Get-CoworkerAvailableFreeBytes { param($Path) if ($env:STUB_FREE) { [long]$env:STUB_FREE } else { 1GB } }
function Invoke-CoworkerOwnedFirewallRuleEnsure { param($Ledger) Write-Call 'firewall-ensure' }
function Undo-CoworkerOwnedFirewallRuleEnsure { param($Ledger) Write-Call 'firewall-undo' }
$script:stubStartMode = 'Auto'
$script:stubState = 'Running'
function sc.exe { $script:stubStartMode = 'Disabled'; Write-Call 'disable'; $global:LASTEXITCODE = 0 }
function Get-CimInstance { [CmdletBinding()] param($ClassName, $Filter) [pscustomobject]@{ StartMode = $script:stubStartMode; State = $script:stubState; DelayedAutoStart = $false } }
function Get-Service { [CmdletBinding()] param($Name) [pscustomobject]@{ Status = $script:stubState } }
function Stop-Service { [CmdletBinding()] param($Name, [switch] $Force) $script:stubState = 'Stopped'; Write-Call 'stop' }
function Start-Service {
    [CmdletBinding()] param($Name)
    Write-Call "start $([datetime]::UtcNow.ToString('o'))"
    if ($env:STUB_START_FAILS -eq '1') { throw 'the service did not start' }
}
function Set-CoworkerServiceStartMode { param($ScStartMode) $script:stubStartMode = 'Auto' }
function Assert-CoworkerServiceAvailableForOperation { param($StartMode, $State, $Operation) }
function Start-CoworkerJournal { param($Operation, $Fields) Write-Call "journal-start $Operation" }
function Add-CoworkerJournalEntry { param($Entry, $Fields) }
function Complete-CoworkerJournal { param($Status) Write-Call "journal-complete $Status" }
function Invoke-CoworkerRecoveryHold { }
function Read-CoworkerProtectedNetworkScope { if ($env:STUB_NO_SCOPE -ne '1') { [pscustomobject]@{ Canonical = '192.168.1.5' } } }
function Get-NetFirewallRule { [CmdletBinding()] param($Name) if ($env:STUB_NO_RULE -ne '1') { [pscustomobject]@{ Name = $Name } } }
function New-CoworkerProtectedDirectory { param($Path, $ReparseCheckStopAt) New-Item -ItemType Directory -Force -Path $Path }
'@
$upgradeGateStub = @'
[CmdletBinding()]
param([string] $ExpectedVersion, [string] $PricingModel, [string] $ParserPath, [datetime] $UpgradeStartedUtc)
$mode = if ($PSBoundParameters.ContainsKey('UpgradeStartedUtc')) { "after $($UpgradeStartedUtc.ToUniversalTime().ToString('o'))" } else { 'preflight' }
Add-Content -LiteralPath (Join-Path $env:STUB_ROOT 'calls.txt') -Value "gate $ExpectedVersion $mode"
$fails = if ($mode -eq 'preflight') { $env:STUB_PREFLIGHT_FAILS } else { $env:STUB_GATES_FAIL }
exit $(if ($fails -eq '1') { 1 } else { 0 })
'@
function Invoke-UpgradeRun {
    param([hashtable] $Environment = @{})
    $root = New-ScriptSandbox -Script 'Upgrade-CoworkerKeeper.ps1' -Stub $upgradeStub
    try {
        foreach ($name in $script:CoworkerManagedScriptNames) {
            Set-Content -LiteralPath (Join-Path $root "app/$name") -Value '# installed'
            if ($name -ne 'CoworkerKeeper.Common.ps1' -and $name -ne 'Upgrade-CoworkerKeeper.ps1') {
                Set-Content -LiteralPath (Join-Path $root "bundle/$name") -Value '# bundle'
            }
        }
        Set-Content -LiteralPath (Join-Path $root 'bundle/Test-CoworkerKeeperDeployment.ps1') -Value $upgradeGateStub
        Set-Content -LiteralPath (Join-Path $root 'bundle/Rollback-CoworkerKeeper.ps1') -Value "Add-Content -LiteralPath (Join-Path `$env:STUB_ROOT 'calls.txt') -Value 'rollback'"
        Write-TestVersionExe -Path (Join-Path $root 'app/cpa-usage-keeper.exe') -Version 'v-old'
        Write-TestVersionExe -Path (Join-Path $root 'package.zip') -Version $script:KeeperVersion
        [IO.File]::WriteAllBytes((Join-Path $root 'config/app.db'), (New-Object byte[] 100000))
        $run = Invoke-SandboxScript -Root $root -Name 'Upgrade-CoworkerKeeper.ps1' -Arguments @('-KeeperZipPath', (Join-Path $root 'package.zip')) -Environment $Environment
        # Measured before the sandbox is removed: what the recovery point alone needs.
        $budget = Get-CoworkerCaptureBudgetBytes -ExePath (Join-Path $root 'app/cpa-usage-keeper.exe') -DatabasePath (Join-Path $root 'config/app.db')
        return $run | Add-Member -NotePropertyName CaptureBudget -NotePropertyValue $budget -PassThru
    }
    finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}

Check 'upgrade: the installed version is gated before downtime and the new one against the start time' {
    $run = Invoke-UpgradeRun
    Expect ($run.Exit -eq 0) "exit $($run.Exit): $($run.Output)"
    $calls = $run.Calls -join '|'
    Expect ($calls.StartsWith('firewall-ensure|gate v-old preflight|journal-start upgrade|disable|')) "preflight order: $calls"
    $after = @($run.Calls -match '^gate \S+ after ')
    Expect ($after.Count -eq 1 -and $after[0].StartsWith("gate $($script:KeeperVersion) after ")) "post-upgrade gate: $calls"
    $started = @($run.Calls -like 'start *')[0].Substring(6)
    Expect (([datetime]($after[0] -split ' after ')[1]).ToUniversalTime() -le ([datetime]$started).ToUniversalTime()) "start time recorded after the start: $calls"
}
Check 'upgrade: without a saved scope the existing firewall rule is left untouched' {
    $run = Invoke-UpgradeRun -Environment @{ STUB_NO_SCOPE = '1' }
    Expect ($run.Exit -eq 0 -and @($run.Calls -like 'firewall-*').Count -eq 0) "exit $($run.Exit): $($run.Calls -join '|')"
    $run = Invoke-UpgradeRun -Environment @{ STUB_NO_SCOPE = '1'; STUB_PREFLIGHT_FAILS = '1' }
    # The undo still runs on a refusal; with nothing recorded it changes nothing.
    Expect (@($run.Calls -like 'firewall-ensure').Count -eq 0) "refusal touched the rule: $($run.Calls -join '|')"
    $run = Invoke-UpgradeRun -Environment @{ STUB_NO_SCOPE = '1'; STUB_NO_RULE = '1' }
    Expect (@($run.Calls -like 'firewall-ensure').Count -eq 1) "a missing rule was not created: $($run.Calls -join '|')"
}
Check 'upgrade: a failed preflight gate refuses with nothing changed' {
    $run = Invoke-UpgradeRun -Environment @{ STUB_PREFLIGHT_FAILS = '1' }
    $calls = $run.Calls -join '|'
    Expect ($run.Exit -ne 0 -and $run.Output -notmatch 'Upgrade rolled back:') "exit $($run.Exit): $($run.Output)"
    Expect ($calls -ceq 'firewall-ensure|gate v-old preflight|firewall-undo') "calls: $calls"
}
Check 'upgrade: room for the recovery point but not for a rollback archive refuses before downtime' {
    $probe = Invoke-UpgradeRun
    $run = Invoke-UpgradeRun -Environment @{ STUB_FREE = $probe.CaptureBudget }
    Expect ($run.Exit -ne 0 -and $run.Output -match 'Free space') "exit $($run.Exit): $($run.Output)"
    Expect ($run.Calls.Count -eq 0) "calls: $($run.Calls -join '|')"
}
Check 'upgrade: both undone paths report with the fixed rolled-back prefix' {
    foreach ($case in @{ STUB_GATES_FAIL = '1' }, @{ STUB_START_FAILS = '1' }) {
        $run = Invoke-UpgradeRun -Environment $case
        Expect ($run.Exit -ne 0 -and $run.Calls -contains 'rollback' -and $run.Calls -contains 'journal-complete rolled-back') "calls: $($run.Calls -join '|') $($run.Output)"
        Expect ($run.Output -match 'Upgrade rolled back: \S') "no prefix: $($run.Output)"
    }
}

}

# --- Rollback space check ---------------------------------------------------------------------
$rollbackStub = @'
function Enter-CoworkerOperationLock { }
function Exit-CoworkerOperationLock { }
function Assert-NoCoworkerJournal {
    param($AllowedOperations)
    if ($AllowedOperations) {
        [pscustomobject]@{ Operation = 'upgrade'; Path = 'journal'; Entries = @()
            Fields = @{ operation = 'upgrade'; status = 'in-progress'; phase = 'binary-swapped'; prior_start_mode = 'Auto'; recovery_dir = (Join-Path $env:STUB_ROOT 'app/versions/1') } }
    }
}
function Get-CoworkerAvailableFreeBytes { param($Path) 0 }
function Get-CimInstance { [CmdletBinding()] param($ClassName, $Filter) [pscustomobject]@{ StartMode = 'Auto'; State = 'Running'; DelayedAutoStart = $false } }
function sc.exe { Write-Call 'disable'; $global:LASTEXITCODE = 0 }
function Get-Service { [CmdletBinding()] param($Name) [pscustomobject]@{ Status = 'Stopped' } }
function Stop-Service { [CmdletBinding()] param($Name, [switch] $Force) Write-Call 'stop' }
function Start-CoworkerJournal { param($Operation, $Fields) Write-Call 'journal-start' }
function Add-CoworkerJournalEntry { param($Entry, $Fields) Write-Call "journal $Entry" }
function Complete-CoworkerJournal { param($Status) Write-Call "journal-complete $Status" }
function Invoke-CoworkerRecoveryHold { Write-Call 'hold' }
'@
function Invoke-RollbackRun {
    param([string[]] $Arguments = @())
    $root = New-ScriptSandbox -Script 'Rollback-CoworkerKeeper.ps1' -Stub $rollbackStub
    try {
        $point = Join-Path $root 'app/versions/1'
        New-Item -ItemType Directory -Force -Path $point | Out-Null
        Set-Content -LiteralPath (Join-Path $root 'app/cpa-usage-keeper.exe') -Value 'live'
        Set-Content -LiteralPath (Join-Path $point 'cpa-usage-keeper.exe') -Value 'previous'
        Set-Content -LiteralPath (Join-Path $point 'version.txt') -Value 'v-old'
        [IO.File]::WriteAllText((Join-Path $point 'manifest.txt'), "cpa-usage-keeper.exe`nversion.txt`ncomplete`n")
        $arguments = @($Arguments | ForEach-Object { $_.Replace('__POINT__', $point) })
        return Invoke-SandboxScript -Root $root -Name 'Rollback-CoworkerKeeper.ps1' -Arguments $arguments
    }
    finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}
Check 'rollback capacity: a short volume refuses a standalone rollback with nothing changed' {
    $run = Invoke-RollbackRun
    Expect ($run.Exit -ne 0 -and $run.Output -match 'Free space') "exit $($run.Exit): $($run.Output)"
    Expect (@($run.Calls | Where-Object { $_ -ne 'hold' }).Count -eq 0) "calls: $($run.Calls -join '|')"
}
Check 'rollback capacity: an inherited or recovery run keeps the journal and the hold' {
    foreach ($arguments in @('-InheritedJournal', '-PriorStartMode', 'Auto', '-RecoveryDir', '__POINT__'), @('-RecoverInterrupted')) {
        $run = Invoke-RollbackRun -Arguments $arguments
        $calls = $run.Calls -join '|'
        Expect ($run.Exit -ne 0 -and $run.Output -match 'Free' -and $run.Output -match 'choose Recover') "exit $($run.Exit): $($run.Output)"
        Expect ($run.Calls -contains 'hold' -and $calls -notmatch 'stop|disable|journal-complete') "calls: $calls"
    }
}

# --- Suite temp root -----------------------------------------------------------
Check 'suite temp root: a failing run removes what it created and keeps its exit code and arguments' {
    $root = New-TempRoot
    try {
        $probe = Join-Path $root 'probe.ps1'
        Set-Content -LiteralPath $probe -Value @"
param([string] `$Record)
. '$(Join-Path $PSScriptRoot 'Use-SuiteTempRoot.ps1')' -SuiteScriptPath `$PSCommandPath -SuiteParameters `$PSBoundParameters
if (`$null -ne `$suiteExitCode) { exit `$suiteExitCode }
`$made = New-Item -ItemType Directory -Path (Join-Path ([IO.Path]::GetTempPath()) 'coworker-probe')
Set-Content -LiteralPath `$Record -Value `$made.FullName
throw 'probe failure'
"@
        $record = Join-Path $root 'record.txt'
        $temp = [IO.Path]::GetTempPath()
        & (Get-Process -Id $PID).Path -NoProfile -File $probe -Record $record *> $null
        Expect ($LASTEXITCODE -ne 0) 'the failure was swallowed'
        $made = [IO.File]::ReadAllText($record).Trim()
        Expect (-not (Test-Path -LiteralPath $made)) "left behind: $made"
        Expect (-not (Test-Path -LiteralPath (Split-Path -Parent $made))) 'the run folder was left behind'
        Expect ([IO.Path]::GetTempPath() -ceq $temp) 'the caller temp folder changed'
    }
    finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}
Check 'suite temp root: every suite uses it' {
    $missing = @(Get-ChildItem -LiteralPath $PSScriptRoot -Filter 'Test-*.ps1' -File | Where-Object {
            [IO.File]::ReadAllText($_.FullName) -notmatch "(?m)^\. \(Join-Path \`$PSScriptRoot 'Use-SuiteTempRoot\.ps1'\)"
        } | ForEach-Object Name)
    Expect ($missing.Count -eq 0) "not using it: $($missing -join ', ')"
}

# --- Rehearsal profile hive unload (functions lifted from the rehearsal script) ---
& {
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'Rehearse-CoworkerUpgrade.ps1'), [ref]$tokens, [ref]$errors)
    $definition = $ast.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq 'Dismount-RehearsalProfileHive' }, $true)
    if ($definition) { . ([scriptblock]::Create($definition.Extent.Text)) }

    $path = 'C:\Windows\ServiceProfiles\rehearsal'
    $sid = 'S-1-5-80-1-2-3-4-5'
    $hive = @{}
    function Get-RehearsalService { $hive.Service }
    function Get-RehearsalProcesses { param([string] $Sandbox) $hive.Processes }
    function Get-CimInstance {
        param([string] $ClassName)
        if ($ClassName -ceq 'Win32_UserProfile') { $hive.Profiles } else { $hive.All }
    }
    function Invoke-CimMethod {
        param([Parameter(ValueFromPipeline)] $InputObject, [string] $MethodName)
        process { [pscustomobject]@{ Sid = $InputObject.Sid } }
    }
    function Invoke-RehearsalHiveUnload { param([string] $Key) $hive.Unloaded += @($Key); return 0 }
    function Invoke-HiveCase {
        param([hashtable] $Change = @{})
        $hive.Service = $null
        $hive.Processes = @()
        $hive.All = @([pscustomobject]@{ Sid = 'S-1-5-18' })
        $hive.Profiles = @(
            [pscustomobject]@{ LocalPath = 'C:\Windows\ServiceProfiles\other'; SID = 'S-1-5-80-9-9-9-9-9' },
            [pscustomobject]@{ LocalPath = $path; SID = $sid })
        $hive.Unloaded = @()
        foreach ($name in $Change.Keys) { $hive[$name] = $Change[$name] }
        Dismount-RehearsalProfileHive -ProfilePath $path -Sandbox 'C:\sandbox'
        return $hive.Unloaded -join ','
    }

    Check 'rehearsal hive unload: unloads Classes then the hive of the rehearsal profile SID' {
        $unloaded = Invoke-HiveCase
        Expect ($unloaded -ceq "\Registry\User\${sid}_Classes,\Registry\User\$sid") "unloaded: $unloaded"
    }
    Check 'rehearsal hive unload: refuses while anything of the account remains or the account is not a service' {
        $cases = @{
            'service present'  = @{ Service = [pscustomobject]@{ Name = 'rehearsal' } }
            'sandbox process'  = @{ Processes = @([pscustomobject]@{ ProcessId = 1 }) }
            'account process'  = @{ All = @([pscustomobject]@{ Sid = $sid }) }
            'no profile'       = @{ Profiles = @() }
            'ordinary account' = @{ Profiles = @([pscustomobject]@{ LocalPath = $path; SID = 'S-1-5-21-1-2-3-1001' }) }
        }
        foreach ($case in $cases.Keys) {
            $unloaded = Invoke-HiveCase -Change $cases[$case]
            Expect (-not $unloaded) "${case}: unloaded $unloaded"
        }
    }
}

Remove-Item function:Get-CimInstance -ErrorAction SilentlyContinue
Write-Host "$($script:passed) passed, $($script:failed) failed"
if ($script:failed -gt 0) { exit 1 }
exit 0
