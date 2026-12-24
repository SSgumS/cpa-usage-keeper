<#
.SYNOPSIS
    Offline behavioral tests for the Credit Manager plugin maintenance flow in
    Manage-CoworkerKeeper.ps1: update, first creation, ledger restore, interrupted-attempt
    resolution and declaration, plus the downtime window that wraps every changing operation.

    Real code runs for the swap and restore primitives, the swap and attempt records, the ledger,
    the atomic replace, the typed-consent prompts, the reviewed fingerprint, trust, the pricing
    validator and release staging. Host boundaries are fake: the CPA stop state, the operation
    journal and lock, service facts and the hold, start and start-mode calls, the verification run,
    the release download and the pricing HTTP call. Releases are synthetic zips with placeholder PE
    bytes. Nothing starts or stops a service, contacts a server or runs an installed script.

.EXAMPLE
    pwsh -NoProfile -NonInteractive -File deploy/coworker/windows/tests/Test-CoworkerPlugin.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$windowsDir = Split-Path -Parent $PSScriptRoot
. (Join-Path $windowsDir 'CoworkerKeeper.Common.ps1')
. (Join-Path $windowsDir 'Update-CreditManagerDll.ps1') -FunctionsOnly
. (Join-Path $windowsDir 'Manage-CoworkerKeeper.ps1')
. (Join-Path $PSScriptRoot 'Use-IsolatedCoworkerState.ps1')
$script:CoworkerActiveLanguage = 'en'

$script:failed = 0
$script:passed = 0
$script:tempRoots = [System.Collections.Generic.List[string]]::new()
$script:WinSWSha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes('synthetic WinSW binary'))).ToLowerInvariant()

function Check {
    param([string] $Name, [scriptblock] $Body)
    try {
        & $Body
        $script:passed++
        Write-Host "PASS  $Name" -ForegroundColor Green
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

function Get-Sha256 {
    param([Parameter(Mandatory)] [string] $Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Get-BytesSha256 {
    param([Parameter(Mandatory)] [byte[]] $Bytes)
    return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Bytes)).ToLowerInvariant()
}

# Synthetic PE: MZ header, e_lfanew at 0x3C pointing at a PE signature, then a seed that makes each
# build hash differently. Passes the updater's structural check; it is never executed.
function New-SyntheticPe {
    param([Parameter(Mandatory)] [string] $Seed)
    $bytes = [byte[]]::new(512)
    $bytes[0] = 0x4D
    $bytes[1] = 0x5A
    [BitConverter]::GetBytes([int32] 128).CopyTo($bytes, 0x3C)
    $bytes[128] = 0x50
    $bytes[129] = 0x45
    [Text.Encoding]::ASCII.GetBytes($Seed).CopyTo($bytes, 256)
    return , $bytes
}

function New-PricingResponse {
    param([switch] $Empty)
    $priced = [pscustomobject]@{
        provider = ''
        model    = 'low'
        allowed  = $true
        status   = 'priced'
        rule_id  = 'rule-low'
        price    = [pscustomobject]@{ input = 1; output = 2; reasoning = 0; cached = 0; cache_read = 0; cache_creation = 0 }
    }
    $items = [object[]]@()
    if (-not $Empty) { $items = [object[]]@($priced) }
    return [pscustomobject]@{ revision = ('sha256:' + ('a' * 64)); items = $items }
}

function Reset-PluginMocks {
    $script:m = @{
        Journal            = $null
        Answers            = [System.Collections.Generic.Queue[string]]::new()
        Prompts            = [System.Collections.Generic.List[string]]::new()
        Events             = [System.Collections.Generic.List[string]]::new()
        LockEnters         = 0
        LockDepth          = 0
        OnLock             = $null
        CpaRunning         = $false
        ServiceState       = 'Running'
        StartMode          = 'Auto'
        DelayedAutoStart   = $false
        Identity           = $null
        HoldOutcome        = 'held'
        VerificationPassed = $true
        PricingResponse    = (New-PricingResponse)
        ChecksumsText      = ''
        ZipSource          = ''
        StagingRoot        = ''
        ReplaceFails       = $false
        OnAnswer           = $null
        StartFails         = $false
        VerifyThrows       = $false
        ReholdOutcome      = $null
        HoldCalls          = 0
        Package            = [pscustomobject]@{ Tag = 'v1.0.0' }
        CpaList            = $null
        DerivedTargets     = @()
    }
}

# Host boundaries. Each replaces one external effect; the operations under test call them normally.
function Get-CoworkerJournal { param([string] $Path) return $script:m.Journal }
function Assert-Administrator { }
function Enter-CoworkerOperationLock {
    param([string] $Name)
    $script:m.LockEnters++
    $script:m.LockDepth++
    $hook = $script:m.OnLock
    if ($null -ne $hook) {
        $script:m.OnLock = $null
        & $hook
    }
}
function Exit-CoworkerOperationLock { $script:m.LockDepth-- }
function Read-CoworkerLine {
    param([Parameter(Mandatory)] [string] $Prompt)
    $script:m.Prompts.Add($Prompt)
    if ($null -ne $script:m.OnAnswer) { & $script:m.OnAnswer $Prompt }
    if ($script:m.Answers.Count -eq 0) { throw "no scripted answer for prompt '$Prompt'" }
    $answer = $script:m.Answers.Dequeue()
    if ($answer -ceq 'c') { throw [System.OperationCanceledException]::new('canceled by script') }
    return $answer
}
function Read-CoworkerSecret {
    param([string] $Prompt)
    $script:m.Events.Add('secret')
    return (ConvertTo-SecureString -String 'synthetic-management-key' -AsPlainText -Force)
}
function Assert-CpaStopped {
    if ($script:m.CpaRunning) { throw 'CPA is still running (synthetic).' }
}
function Get-CoworkerMaintenanceStagingRoot { return $script:m.StagingRoot }
function Get-CoworkerInstalledKeeperIdentity { param($Layout) return $script:m.Identity }
function Get-CoworkerServiceRunState { param([string] $ServiceName) return $script:m.ServiceState }
function Get-CoworkerServiceStartFacts {
    param([string] $ServiceName)
    return [pscustomobject]@{ StartMode = $script:m.StartMode; DelayedAutoStart = $script:m.DelayedAutoStart }
}
function Invoke-CoworkerServiceHold {
    param([hashtable] $Ops = $null)
    $script:m.HoldCalls++
    $script:m.Events.Add('hold')
    $outcome = $script:m.HoldOutcome
    if ($script:m.HoldCalls -gt 1 -and $null -ne $script:m.ReholdOutcome) { $outcome = $script:m.ReholdOutcome }
    if ($outcome -ceq 'held') {
        $script:m.ServiceState = 'Stopped'
        $script:m.StartMode = 'Disabled'
        $script:m.DelayedAutoStart = $false
    }
    if ($outcome -ceq 'hold-failed') { $script:m.ServiceState = 'Running' }
    return $outcome
}
function Set-CoworkerServiceStartMode {
    param([string] $ScStartMode)
    $script:m.Events.Add("startmode:$ScStartMode")
    switch ($ScStartMode) {
        'auto'         { $script:m.StartMode = 'Auto'; $script:m.DelayedAutoStart = $false }
        'delayed-auto' { $script:m.StartMode = 'Auto'; $script:m.DelayedAutoStart = $true }
        'demand'       { $script:m.StartMode = 'Manual'; $script:m.DelayedAutoStart = $false }
        'disabled'     { $script:m.StartMode = 'Disabled'; $script:m.DelayedAutoStart = $false }
    }
}
function Start-Service {
    [CmdletBinding()]
    param([string] $Name)
    $script:m.Events.Add("start:$Name")
    if ($script:m.StartFails) { throw 'simulated start failure (synthetic)' }
    $script:m.ServiceState = 'Running'
}
function Invoke-CoworkerVerificationRun {
    param($Package, $Generation, $Layout, [string] $Model, [int] $ReadinessTimeoutSeconds = 90, $GateGeneration = $null)
    $script:m.Events.Add('verify')
    if ($script:m.VerifyThrows) { throw 'simulated verification crash (synthetic)' }
    return [pscustomobject]@{ Passed = [bool]$script:m.VerificationPassed }
}
function Invoke-CreditManagerPricingRequest {
    param([string] $BaseUrl, [string] $BearerToken, [string] $Model, [int] $TimeoutSec = 30)
    $script:m.Events.Add('pricing')
    return $script:m.PricingResponse
}
function Invoke-CpaPluginListRequest {
    param([string] $BaseUrl, [string] $BearerToken, [string] $PluginId = 'credit-manager', [int] $TimeoutSec = 10)
    $script:m.Events.Add('cpa-list')
    if ($null -eq $script:m.CpaList) { throw 'Could not read the plugin list from CPA (synthetic).' }
    return $script:m.CpaList
}
function Get-CmDerivedCreditTargets { param([string] $ParserPath) return @($script:m.DerivedTargets) }
function Get-CoworkerBundledParserPath { param($Generation) return 'synthetic-parser.exe' }
function Invoke-WebRequest {
    [CmdletBinding()]
    param([string] $Uri, [string] $OutFile, [switch] $UseBasicParsing)
    if ($OutFile) {
        Copy-Item -LiteralPath $script:m.ZipSource -Destination $OutFile
        return
    }
    # Real GitHub assets arrive as bytes (application/octet-stream).
    return [pscustomobject]@{ Content = [Text.Encoding]::UTF8.GetBytes([string]$script:m.ChecksumsText) }
}
$script:realAtomicReplace = (Get-Command -Name Invoke-CoworkerAtomicFileReplace -CommandType Function).ScriptBlock
function Invoke-CoworkerAtomicFileReplace {
    param([string] $SourcePath, [string] $TargetPath, [string] $ExpectedSha256, [string] $BackupPath)
    if ($script:m.ReplaceFails) { throw 'simulated replace failure (synthetic)' }
    & $script:realAtomicReplace -SourcePath $SourcePath -TargetPath $TargetPath -ExpectedSha256 $ExpectedSha256 -BackupPath $BackupPath
}

# Fixture: an app folder with a trusted Coworker identity, a plugin folder with a live DLL that is
# found by the derivation by default, and an empty protected staging root. Each test gets its own temp tree.
function New-PluginFixture {
    param([string] $LiveSeed = 'live-original', [switch] $NoLiveDll)
    $root = Join-Path ([IO.Path]::GetTempPath()) ('coworker-plugin-' + [guid]::NewGuid().ToString('N'))
    $script:tempRoots.Add($root)
    $app = Join-Path $root 'app'
    $targetDir = Join-Path $root 'plugins\windows\amd64'
    $staging = Join-Path $root 'staging'
    New-Item -ItemType Directory -Force -Path $targetDir, $staging | Out-Null
    New-CoworkerProtectedDirectory -Path $app | Out-Null
    $script:CoworkerAppRoot = $app
    Reset-PluginMocks
    $script:m.StagingRoot = $staging

    $live = Join-Path $targetDir 'credit-manager.dll'
    if (-not $NoLiveDll) {
        [IO.File]::WriteAllBytes($live, (New-SyntheticPe -Seed $LiveSeed))
        $script:m.DerivedTargets = @($live)
    }

    $keeperSha = ('e' * 64)
    $winsw = Join-Path $app 'winsw.exe'
    $script:m.Identity = [pscustomobject]@{
        ServiceFound = $true
        PathName     = ('"' + $winsw + '"')
        StartName    = $script:CoworkerServiceIdentity
        WinSwSha256  = $script:WinSWSha256
        KeeperSha256 = $keeperSha
    }
    $layout = [pscustomobject]@{
        AppRoot          = $app
        ConfigRoot       = $root
        IncumbentAppRoot = $root
        IncumbentEnvPath = (Join-Path $root '.env')
        ServiceName      = $script:CoworkerServiceName
        FirewallRuleName = 'synthetic-rule'
        Port             = 8318
    }
    $generation = [pscustomobject]@{ Tag = 'v1.0.0'; KeeperSha256 = $keeperSha; WinSwSha256 = $script:WinSWSha256; BundleDir = $root }
    return [pscustomobject]@{ Root = $root; Target = $targetDir; Live = $live; Staging = $staging; Layout = $layout; Generation = $generation }
}

# Writes a synthetic release zip for the tag and points the fake download at it. Returns the DLL hash.
function Set-SyntheticRelease {
    param([Parameter(Mandatory)] [string] $Root, [Parameter(Mandatory)] [string] $DllSeed, [string] $Tag = 'v1.1.0')
    $source = Join-Path $Root ('release-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $source | Out-Null
    $dll = Join-Path $source 'credit-manager.dll'
    [IO.File]::WriteAllBytes($dll, (New-SyntheticPe -Seed $DllSeed))
    $asset = 'credit-manager_' + $Tag.Substring(1) + '_windows_amd64.zip'
    $zip = Join-Path $Root $asset
    Compress-Archive -LiteralPath $dll -DestinationPath $zip -Force
    $script:m.ZipSource = $zip
    $script:m.ChecksumsText = (Get-Sha256 -Path $zip) + '  ' + $asset + "`n"
    return (Get-Sha256 -Path $dll)
}

function Set-PluginAnswers {
    param([string[]] $Answers)
    $script:m.Answers = [System.Collections.Generic.Queue[string]]::new()
    foreach ($answer in $Answers) { $script:m.Answers.Enqueue($answer) }
}

function Invoke-PluginAction {
    param([Parameter(Mandatory)] [string] $Id, [Parameter(Mandatory)] [pscustomobject] $Fixture)
    return (Invoke-CoworkerCreditAction -Id $Id -Package $script:m.Package -Generation $Fixture.Generation -Layout $Fixture.Layout)
}

function Test-Prompted {
    param([string] $Fragment)
    return [bool]($script:m.Prompts | Where-Object { $_ -clike "*$Fragment*" })
}

function Test-Event {
    param([string] $Name)
    return ($script:m.Events -contains $Name)
}

function Get-EventIndex {
    param([string] $Name)
    return $script:m.Events.IndexOf($Name)
}

# --- Pure helpers ------------------------------------------------------------

Check 'start type maps to the sc.exe value, and unrestorable types are refused' {
    Expect ((Get-CoworkerScStartMode -StartMode 'Auto' -DelayedAutoStart $false) -ceq 'auto') 'Auto did not map to auto'
    Expect ((Get-CoworkerScStartMode -StartMode 'Auto' -DelayedAutoStart $true) -ceq 'delayed-auto') 'delayed Auto did not map'
    Expect ((Get-CoworkerScStartMode -StartMode 'Manual' -DelayedAutoStart $false) -ceq 'demand') 'Manual did not map to demand'
    $refused = $false
    try { Get-CoworkerScStartMode -StartMode 'Boot' -DelayedAutoStart $false | Out-Null } catch { $refused = $true }
    Expect $refused 'a boot-type service start mode was accepted for restore'
}

Check 'plugin menu entry is offered whether or not any Keeper release pair is tested' {
    $appRoot = Join-Path ([IO.Path]::GetTempPath()) ('coworker-menu-' + [guid]::NewGuid().ToString('N'))
    $script:tempRoots.Add($appRoot)
    New-Item -ItemType Directory -Force -Path $appRoot | Out-Null
    $script:CoworkerAppRoot = $appRoot
    $ids = @(Get-CoworkerCreditMenuActions | ForEach-Object Id)
    Expect ($ids -join ',' -ceq 'update,restore,resolve,back') "sub-menu ids: $($ids -join ',')"
    Expect ($script:ManagerTestedReleasePairs.Count -eq 0) 'test precondition: no tested pairs in the real controller'
    [IO.File]::WriteAllText((Join-Path $appRoot 'plugin-hold-intent.json'), '{}')
    $ids = @(Get-CoworkerCreditMenuActions | ForEach-Object Id)
    Expect ($ids[0] -ceq 'recover-hold') "an open hold record does not offer recovery first: $($ids -join ',')"
}

Check 'every plugin catalog key has an English fallback' {
    $keys = @($script:CoworkerTextCatalog.Keys | Where-Object { $_ -like 'plugin.*' -or $_ -ceq 'menu.plugin' })
    Expect ($keys.Count -gt 40) "only $($keys.Count) plugin keys"
    foreach ($key in $keys) {
        Expect ([string]$script:CoworkerTextCatalog[$key]['en'] -ne '') "missing English text for $key"
    }
}

# --- Happy paths -------------------------------------------------------------

Check 'update: verified tag swaps the DLL, keeps the previous copy in the ledger and resumes Coworker after a passing pricing check' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    $originalSha = Get-Sha256 -Path $f.Live
    $newSha = Set-SyntheticRelease -Root $f.Root -DllSeed 'release-v1.1.0'
    Set-PluginAnswers @('v1.1.0', 'low', 'UPDATE', 'STOPPED', 'STARTED')

    $code = Invoke-PluginAction -Id 'update' -Fixture $f
    Expect ($code -eq 0) "exit code $code"
    Expect ((Get-Sha256 -Path $f.Live) -ceq $newSha) 'live DLL was not replaced by the verified tag build'
    $backups = @(Get-ChildItem -LiteralPath (Join-Path $f.Target '.backup') -Filter 'credit-manager-*.dll')
    Expect ($backups.Count -eq 1 -and (Get-Sha256 -Path $backups[0].FullName) -ceq $originalSha) 'previous DLL not kept in .backup'
    Expect ((Read-CmBackupLedger -Path (Get-CmBackupLedgerPath -RecordDir $f.Target)).ContainsKey($backups[0].Name)) 'previous DLL not recorded in the ledger'
    Expect (-not (Test-Path -LiteralPath (Get-CmAttemptRecordPath -RecordPath (Join-Path $f.Target 'credit-manager.swap-record.txt')))) 'attempt file survived a completed swap'
    Expect ((Get-EventIndex 'hold') -lt (Get-EventIndex 'pricing') -and (Get-EventIndex 'pricing') -lt (Get-EventIndex 'start:CPAUsageKeeperCoworker')) "event order: $($script:m.Events -join ', ')"
    Expect ((Get-EventIndex 'start:CPAUsageKeeperCoworker') -lt (Get-EventIndex 'verify') -and (Test-Event 'startmode:auto')) 'Coworker start type or verification missing after the passing check'
    Expect ($script:m.Answers.Count -eq 0) 'scripted answers left unused'
}

Check 'a missing DLL is created at a path typed for this run only, and nothing is saved' {
    $f = New-PluginFixture -NoLiveDll
    $target = Join-Path $f.Target 'credit-manager.dll'
    $newSha = Set-SyntheticRelease -Root $f.Root -DllSeed 'release-v1.1.0'
    $script:m.Identity.ServiceFound = $false
    Set-PluginAnswers @($target, 'v1.1.0', 'low', 'UPDATE', 'STOPPED', 'STARTED')

    $code = Invoke-PluginAction -Id 'update' -Fixture $f
    Expect ($code -eq 0) "exit code $code"
    Expect ((Get-Sha256 -Path $target) -ceq $newSha) 'created DLL does not match the verified tag build'
    $record = Read-CmSwapRecord -Path (Join-Path $f.Target 'credit-manager.swap-record.txt')
    Expect ($record.Fields['backup_path'] -ceq '(none)' -and $record.Fields['original_sha256'] -ceq 'none') 'first creation recorded a backup'
    Expect (-not (Test-Event 'hold')) 'an absent Coworker was held'
    $saved = @(Get-ChildItem -LiteralPath $script:CoworkerAppRoot -Force -Recurse -File | Where-Object { (Get-Content -LiteralPath $_.FullName -Raw) -like "*$target*" })
    Expect ($saved.Count -eq 0) 'the typed path was saved in the app root'
    Expect (@($script:m.Events | Where-Object { $_ -ceq 'secret' }).Count -eq 1) 'the management key was asked more than once'
}

Check 'the DLL path CPA reports wins, is hash-verified and needs no path prompt' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    $script:m.DerivedTargets = @()
    $script:m.CpaList = [pscustomobject]@{ PluginsDir = (Join-Path $f.Root 'plugins'); Path = $f.Live; Sha256 = (Get-Sha256 -Path $f.Live) }
    $newSha = Set-SyntheticRelease -Root $f.Root -DllSeed 'release-v1.1.0'
    Set-PluginAnswers @('v1.1.0', 'low', 'UPDATE', 'STOPPED', 'STARTED')

    $code = Invoke-PluginAction -Id 'update' -Fixture $f
    Expect ($code -eq 0) "exit code $code"
    Expect ((Test-Event 'cpa-list') -and -not (Test-Prompted 'Full path')) 'CPA was not asked, or the operator was still asked for a path'
    Expect ((Get-Sha256 -Path $f.Live) -ceq $newSha) 'the CPA-reported DLL was not updated'
}

Check 'a relative path reported by CPA that does not exist falls back to the derived location' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    $script:m.CpaList = [pscustomobject]@{ PluginsDir = 'plugins'; Path = 'plugins\windows\amd64\missing-credit-manager.dll'; Sha256 = '' }
    $resolved = Resolve-CoworkerCreditTarget -ManagementKey (ConvertTo-SecureString -String 'k' -AsPlainText -Force) -Generation $f.Generation
    Expect ($resolved.ActivePath -ceq (Get-CmSanitizedActivePath -Path $f.Live)) "resolved $($resolved.ActivePath)"
    Expect ($resolved.Source -ceq 'config') "source $($resolved.Source)"
}

Check 'several derived locations are offered by number and only the choice is used' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    $otherDir = Join-Path $f.Root 'other'
    New-Item -ItemType Directory -Force -Path $otherDir | Out-Null
    $other = Join-Path $otherDir 'credit-manager.dll'
    [IO.File]::WriteAllBytes($other, (New-SyntheticPe -Seed 'other-build'))
    $script:m.DerivedTargets = @($f.Live, $other)
    Set-PluginAnswers @('2')
    $resolved = Resolve-CoworkerCreditTarget -ManagementKey $null -Generation $f.Generation
    Expect ($resolved.ActivePath -ceq (Get-CmSanitizedActivePath -Path $other)) "resolved $($resolved.ActivePath)"
    Expect ($resolved.Source -ceq 'operator') "source $($resolved.Source)"
}

Check 'ledger restore copies back a backup whose bytes match its recorded hash' {
    $f = New-PluginFixture -LiveSeed 'live-current'
    $backupDir = Join-Path $f.Target '.backup'
    New-Item -ItemType Directory -Force -Path $backupDir | Out-Null
    $name = 'credit-manager-20260101-000000.dll'
    $backupFile = Join-Path $backupDir $name
    [IO.File]::WriteAllBytes($backupFile, (New-SyntheticPe -Seed 'older-copy'))
    $olderSha = Get-Sha256 -Path $backupFile
    Add-CmBackupLedgerEntry -RecordDir $f.Target -BackupName $name -Sha256 $olderSha
    Set-PluginAnswers @($name, 'low', 'RESTORE', 'STOPPED', 'STARTED')

    $code = Invoke-PluginAction -Id 'restore' -Fixture $f
    Expect ($code -eq 0) "exit code $code"
    Expect ((Get-Sha256 -Path $f.Live) -ceq $olderSha) 'live DLL was not restored from the ledger-verified backup'
}

Check 'resolve: an attempt whose DLL already holds the candidate is finalized into the swap record and cleared' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    $originalSha = Get-Sha256 -Path $f.Live
    [IO.File]::WriteAllBytes($f.Live, (New-SyntheticPe -Seed 'candidate-b'))
    $candidateSha = Get-Sha256 -Path $f.Live
    $recordPath = Join-Path $f.Target 'credit-manager.swap-record.txt'
    Write-CmSwapRecord -Path (Get-CmAttemptRecordPath -RecordPath $recordPath) -Operation 'swap' -ActivePath $f.Live `
        -OriginalSha256 $originalSha -CandidateSha256 $candidateSha -BackupPath (Join-Path (Join-Path $f.Target '.backup') 'credit-manager-x.dll') | Out-Null
    Set-PluginAnswers @('RESOLVE')

    $code = Invoke-PluginAction -Id 'resolve' -Fixture $f
    Expect ($code -eq 0) "exit code $code"
    $record = Read-CmSwapRecord -Path $recordPath
    Expect ($record.Fields['candidate_sha256'] -ceq $candidateSha -and $record.Fields['operation'] -ceq 'swap') 'swap record was not finalized from the attempt'
    Expect (-not (Test-Path -LiteralPath (Get-CmAttemptRecordPath -RecordPath $recordPath))) 'attempt file was not cleared'
}

Check 'resolve: an attempt whose DLL is still the original is discarded and writes no swap record' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    $originalSha = Get-Sha256 -Path $f.Live
    $recordPath = Join-Path $f.Target 'credit-manager.swap-record.txt'
    Write-CmSwapRecord -Path (Get-CmAttemptRecordPath -RecordPath $recordPath) -Operation 'swap' -ActivePath $f.Live `
        -OriginalSha256 $originalSha -CandidateSha256 ('c' * 64) -BackupPath '(none)' | Out-Null
    Set-PluginAnswers @('RESOLVE')

    $code = Invoke-PluginAction -Id 'resolve' -Fixture $f
    Expect ($code -eq 0) "exit code $code"
    Expect (-not (Test-Path -LiteralPath (Get-CmAttemptRecordPath -RecordPath $recordPath))) 'attempt file was not cleared'
    Expect (-not (Test-Path -LiteralPath $recordPath)) 'a swap record was written for a discarded attempt'
    Expect ((Get-Sha256 -Path $f.Live) -ceq $originalSha) 'live DLL changed during resolution'
}

Check 'a legacy declaration file is ignored and removed after a successful change' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    $other = Join-Path $f.Root 'elsewhere.dll'
    [IO.File]::WriteAllBytes($other, (New-SyntheticPe -Seed 'elsewhere'))
    $legacy = Join-Path $script:CoworkerAppRoot 'credit-manager-active-path.txt'
    [IO.File]::WriteAllText($legacy, "active_path=$other`nobserved_sha256=$(Get-Sha256 -Path $other)`n")
    $newSha = Set-SyntheticRelease -Root $f.Root -DllSeed 'release-v1.1.0'
    Set-PluginAnswers @('v1.1.0', 'low', 'UPDATE', 'STOPPED', 'STARTED')

    $code = Invoke-PluginAction -Id 'update' -Fixture $f
    Expect ($code -eq 0) "exit code $code"
    Expect ((Get-Sha256 -Path $f.Live) -ceq $newSha) 'the resolved DLL was not updated'
    Expect (-not (Test-Path -LiteralPath $legacy)) 'the legacy declaration survived a successful change'
}

# --- Refusals and consent before any downtime -------------------------------

Check 'a malformed release tag is refused before CPA is asked to stop' {
    $f = New-PluginFixture
    Set-PluginAnswers @('v1+meta')

    $code = Invoke-PluginAction -Id 'update' -Fixture $f
    Expect ($code -eq 1) "exit code $code"
    Expect (-not (Test-Prompted 'STOPPED')) 'asked to stop CPA for a refused tag'
    Expect ($script:m.LockEnters -eq 0) 'the operation lock was taken for a refused tag'
}

Check 'a wrong typed approval changes nothing and ends as canceled' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    $liveBefore = Get-Sha256 -Path $f.Live
    [void](Set-SyntheticRelease -Root $f.Root -DllSeed 'release-v1.1.0')
    Set-PluginAnswers @('v1.1.0', 'low', 'no', 'no', 'no')

    $code = Invoke-PluginAction -Id 'update' -Fixture $f
    Expect ($code -eq 0) "exit code $code"
    Expect ((Get-Sha256 -Path $f.Live) -ceq $liveBefore) 'live DLL changed without approval'
    Expect (-not (Test-Prompted 'STOPPED')) 'asked to stop CPA without approval'
    Expect ($script:m.LockEnters -eq 0 -and -not (Test-Event 'hold')) 'lock or Coworker hold taken without approval'
}

Check 'a byte-identical release is a no-op before any consent, hold or backup' {
    $f = New-PluginFixture -LiveSeed 'same-bytes'
    [void](Set-SyntheticRelease -Root $f.Root -DllSeed 'same-bytes')
    Set-PluginAnswers @('v1.1.0', 'low')

    $code = Invoke-PluginAction -Id 'update' -Fixture $f
    Expect ($code -eq 0) "exit code $code"
    Expect (-not (Test-Prompted 'UPDATE')) 'asked for approval on a byte-identical no-op'
    Expect ($script:m.LockEnters -eq 0 -and -not (Test-Event 'hold')) 'no-op took the lock or held Coworker'
    Expect (-not (Test-Path -LiteralPath (Join-Path $f.Target '.backup'))) 'a backup folder was created for a no-op'
}

Check 'an interrupted Keeper journal blocks the operation before any prompt' {
    $f = New-PluginFixture
    $script:m.Journal = [pscustomobject]@{ Operation = 'upgrade' }
    Set-PluginAnswers @()

    $code = Invoke-PluginAction -Id 'update' -Fixture $f
    Expect ($code -eq 1) "exit code $code"
    Expect ($script:m.Prompts.Count -eq 0) 'prompted while a journal was pending'
}

Check 'an empty path answer re-asks and a canceled prompt changes nothing' {
    $f = New-PluginFixture -NoLiveDll
    Set-PluginAnswers @('', 'c')

    $code = Invoke-PluginAction -Id 'update' -Fixture $f
    Expect ($code -eq 0) "exit code $code"
    $asked = @($script:m.Prompts | Where-Object { $_ -clike '*Full path*' })
    Expect ($asked.Count -eq 2) "path prompted $($asked.Count) times"
    Expect (-not (Test-Prompted 'release tag')) 'the tag was asked before a target existed'
    Expect (-not (Test-Path -LiteralPath $f.Live)) 'a DLL appeared'
}

Check 'an untrusted Coworker service is refused before approval and is never held' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    $liveBefore = Get-Sha256 -Path $f.Live
    $script:m.Identity.PathName = '"C:\elsewhere\winsw.exe"'
    [void](Set-SyntheticRelease -Root $f.Root -DllSeed 'release-v1.1.0')
    Set-PluginAnswers @('v1.1.0', 'low')

    $code = Invoke-PluginAction -Id 'update' -Fixture $f
    Expect ($code -eq 1) "exit code $code"
    Expect (-not (Test-Prompted 'UPDATE')) 'asked for approval with an untrusted Coworker'
    Expect (-not (Test-Event 'hold')) 'an untrusted Coworker was held'
    Expect ((Get-Sha256 -Path $f.Live) -ceq $liveBefore) 'live DLL changed'
}

Check 'CPA still running at the stop recheck refuses without holding Coworker or changing the DLL' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    $liveBefore = Get-Sha256 -Path $f.Live
    [void](Set-SyntheticRelease -Root $f.Root -DllSeed 'release-v1.1.0')
    $script:m.CpaRunning = $true
    Set-PluginAnswers @('v1.1.0', 'low', 'UPDATE', 'STOPPED')

    $code = Invoke-PluginAction -Id 'update' -Fixture $f
    Expect ($code -eq 1) "exit code $code"
    Expect (-not (Test-Event 'hold')) 'Coworker was held while CPA still ran'
    Expect (-not (Test-Prompted 'STARTED')) 'reached the start step after a refused stop check'
    Expect ((Get-Sha256 -Path $f.Live) -ceq $liveBefore) 'live DLL changed'
}

Check 'drift in the live DLL between review and the lock refuses the change' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    [void](Set-SyntheticRelease -Root $f.Root -DllSeed 'release-v1.1.0')
    $script:m.OnLock = { [IO.File]::WriteAllBytes($f.Live, (New-SyntheticPe -Seed 'drifted-by-operator')) }
    Set-PluginAnswers @('v1.1.0', 'low', 'UPDATE', 'STOPPED')

    $code = Invoke-PluginAction -Id 'update' -Fixture $f
    Expect ($code -eq 1) "exit code $code"
    Expect ((Get-Sha256 -Path $f.Live) -ceq (Get-BytesSha256 -Bytes (New-SyntheticPe -Seed 'drifted-by-operator'))) 'operator change was overwritten'
    Expect (-not (Test-Event 'hold')) 'Coworker was held after drift'
}

Check 'a staged candidate altered before the lock is detected and not installed' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    $liveBefore = Get-Sha256 -Path $f.Live
    [void](Set-SyntheticRelease -Root $f.Root -DllSeed 'release-v1.1.0')
    $script:m.OnLock = {
        $staged = Get-ChildItem -LiteralPath $f.Staging -Recurse -Filter 'credit-manager.dll' | Select-Object -First 1
        [IO.File]::WriteAllBytes($staged.FullName, (New-SyntheticPe -Seed 'tampered-candidate'))
    }
    Set-PluginAnswers @('v1.1.0', 'low', 'UPDATE', 'STOPPED')

    $code = Invoke-PluginAction -Id 'update' -Fixture $f
    Expect ($code -eq 1) "exit code $code"
    Expect ((Get-Sha256 -Path $f.Live) -ceq $liveBefore) 'a tampered candidate was installed'
}

Check 'a ledger backup whose bytes differ from the ledger is refused before consent' {
    $f = New-PluginFixture -LiveSeed 'live-current'
    $backupDir = Join-Path $f.Target '.backup'
    New-Item -ItemType Directory -Force -Path $backupDir | Out-Null
    $name = 'credit-manager-20260101-000000.dll'
    [IO.File]::WriteAllBytes((Join-Path $backupDir $name), (New-SyntheticPe -Seed 'swapped-after-ledger'))
    Add-CmBackupLedgerEntry -RecordDir $f.Target -BackupName $name -Sha256 (Get-BytesSha256 -Bytes (New-SyntheticPe -Seed 'recorded-copy'))
    Set-PluginAnswers @($name)

    $code = Invoke-PluginAction -Id 'restore' -Fixture $f
    Expect ($code -eq 1) "exit code $code"
    Expect (-not (Test-Prompted 'RESTORE')) 'asked for approval of a tampered backup'
    Expect (-not (Test-Event 'hold')) 'Coworker was held for a tampered backup'
}

Check 'a restore name the ledger does not record is refused before any downtime prompt' {
    $f = New-PluginFixture -LiveSeed 'live-current'
    $backupDir = Join-Path $f.Target '.backup'
    New-Item -ItemType Directory -Force -Path $backupDir | Out-Null
    $name = 'credit-manager-20260101-000000.dll'
    [IO.File]::WriteAllBytes((Join-Path $backupDir $name), (New-SyntheticPe -Seed 'older-copy'))
    Add-CmBackupLedgerEntry -RecordDir $f.Target -BackupName $name -Sha256 (Get-Sha256 -Path (Join-Path $backupDir $name))
    $liveBefore = Get-Sha256 -Path $f.Live
    Set-PluginAnswers @('unlisted.dll')

    $code = Invoke-PluginAction -Id 'restore' -Fixture $f
    Expect ($code -eq 1) "exit code $code"
    Expect (-not (Test-Prompted 'STOPPED')) 'asked to stop CPA for an unlisted backup'
    Expect ((Get-Sha256 -Path $f.Live) -ceq $liveBefore) 'live DLL changed for an unlisted backup'
}

Check 'a target CPA would not load is refused before the tag is asked' {
    $wrongName = New-PluginFixture -NoLiveDll
    Set-PluginAnswers @((Join-Path $wrongName.Target 'other.dll'))
    Expect ((Invoke-PluginAction -Id 'update' -Fixture $wrongName) -eq 1) 'a non credit-manager.dll name was accepted'
    Expect (-not (Test-Prompted 'release tag')) 'the tag was asked for a wrong file name'
}
Check 'a versioned sibling CPA prefers warns and the target is still offered for the tag' {
    $versioned = New-PluginFixture -LiveSeed 'live-original'
    [IO.File]::WriteAllBytes((Join-Path $versioned.Target 'credit-manager-v1.0.0.dll'), (New-SyntheticPe -Seed 'versioned'))
    Set-PluginAnswers @()
    $output = @(Invoke-PluginAction -Id 'update' -Fixture $versioned *>&1)
    $text = $output | Out-String
    Expect ([regex]::Matches($text, 'will not change what CPA loads').Count -eq 1) 'the versioned sibling warning was not rendered once'
    Expect (Test-Prompted 'release tag') 'the tag was not asked for a versioned sibling'
}
Check 'a missing plugin folder warns and the target is still offered for the tag' {
    $missingDir = New-PluginFixture -NoLiveDll
    Set-PluginAnswers @((Join-Path $missingDir.Root 'no-such-folder' 'credit-manager.dll'))
    $output = @(Invoke-PluginAction -Id 'update' -Fixture $missingDir *>&1)
    $text = $output | Out-String
    Expect ($text.Contains('will be created')) 'the missing folder warning was not rendered'
    Expect (Test-Prompted 'release tag') 'the tag was not asked for a missing folder'
}

function Invoke-WithHoldSeams {
    param([hashtable] $Seams, [Parameter(Mandatory)] [scriptblock] $Body)
    $saved = @{}
    foreach ($name in $Seams.Keys) {
        $saved[$name] = (Get-Item -LiteralPath "function:$name").ScriptBlock
        Set-Item -LiteralPath "function:$name" -Value $Seams[$name]
    }
    try { & $Body }
    finally {
        foreach ($name in $saved.Keys) { Set-Item -LiteralPath "function:$name" -Value $saved[$name] }
    }
}
# A refusal counts only when it carries the expected reason key, so an unrelated exception cannot pass.
function Expect-HoldRefusal {
    param([Parameter(Mandatory)] [scriptblock] $Action, [Parameter(Mandatory)] [string] $Key, [Parameter(Mandatory)] [string] $Label)
    $reasonKey = ''
    try { & $Action | Out-Null } catch { $reasonKey = [string]$_.Exception.Data['CoworkerReasonKey'] }
    Expect ($reasonKey -ceq $Key) "$Label (reason key '$reasonKey', expected '$Key')"
}
function New-HoldIntentText {
    $fields = @{
        OperationId = ('a' * 32); Operation = 'update'; ServiceName = 'CPAUsageKeeperCoworker'; KeeperTag = 'v1.0.0'
        KeeperSha256 = ('b' * 64); PriorStartMode = 'Auto'; PriorDelayedAutoStart = $false; PriorRunning = $true
        ActivePath = 'C:\CPA\plugins\credit-manager.dll'; OriginalSha256 = ('c' * 64); CandidateSha256 = ('d' * 64)
        Phase = 'holding'; Written = '2026-01-01T00:00:00Z'
    }
    return ConvertTo-CoworkerPluginHoldText -Fields $fields
}
Check 'hold intent: written and read back when the app folder is a link under an unprotected ACL' {
    $root = Join-Path ([IO.Path]::GetTempPath()) ('coworker-hold-link-' + [guid]::NewGuid().ToString('N'))
    $script:tempRoots.Add($root)
    $real = Join-Path $root 'real-app'
    New-Item -ItemType Directory -Path $real -Force | Out-Null
    $link = Join-Path $root 'linked-app'
    New-Item -ItemType SymbolicLink -Path $link -Target $real | Out-Null
    $savedAppRoot = $script:CoworkerAppRoot
    $script:CoworkerAppRoot = $link
    try {
        $seams = @{
            'Test-CoworkerOnWindows'                = { $true }
            'Assert-CoworkerProtectedDirectoryAtPath' = { param([string] $Path) throw "app folder ACL checked: $Path" }
            'New-CoworkerProtectedDirectory'         = { param([string] $Path, [string] $ReparseCheckStopAt = '') throw "directory created or checked: $Path" }
            'Assert-CoworkerNoReparsePointOnPath'   = { param([string] $Path, [string] $StopAt = '') throw "ancestors walked: $Path" }
        }
        Invoke-WithHoldSeams -Seams $seams -Body {
            $text = New-HoldIntentText
            [void](Write-CoworkerPluginHoldIntent -Fields @{
                    OperationId = ('a' * 32); Operation = 'update'; ServiceName = 'CPAUsageKeeperCoworker'; KeeperTag = 'v1.0.0'
                    KeeperSha256 = ('b' * 64); PriorStartMode = 'Auto'; PriorDelayedAutoStart = $false; PriorRunning = $true
                    ActivePath = 'C:\CPA\plugins\credit-manager.dll'; OriginalSha256 = ('c' * 64); CandidateSha256 = ('d' * 64)
                    Phase = 'holding'; Written = '2026-01-01T00:00:00Z' })
            Expect ((Read-CoworkerPluginHoldIntentText) -ceq $text) 'hold intent read back differs from the written text'
        }
    }
    finally { $script:CoworkerAppRoot = $savedAppRoot }
}
Check 'hold intent: a link or a directory at the hold path is refused on read and on write' {
    $root = Join-Path ([IO.Path]::GetTempPath()) ('coworker-hold-refuse-' + [guid]::NewGuid().ToString('N'))
    $script:tempRoots.Add($root)
    $app = Join-Path $root 'app'
    New-Item -ItemType Directory -Path $app -Force | Out-Null
    $savedAppRoot = $script:CoworkerAppRoot
    $script:CoworkerAppRoot = $app
    try {
        $intentPath = Get-CoworkerPluginHoldIntentPath
        $target = Join-Path $root 'elsewhere.json'
        Set-Content -LiteralPath $target -Value '{}' -NoNewline
        New-Item -ItemType SymbolicLink -Path $intentPath -Target $target | Out-Null
        Expect-HoldRefusal -Action { Read-CoworkerPluginHoldIntentText } -Key 'plugin.holdIntentInvalid' -Label 'a linked hold intent was read'
        Expect-HoldRefusal -Action { Write-CoworkerPluginHoldIntent -Fields @{ OperationId = ('a' * 32); Operation = 'update'; ServiceName = 'S'; KeeperTag = 't'; KeeperSha256 = ('b' * 64); PriorStartMode = 'Auto'; PriorDelayedAutoStart = $false; PriorRunning = $true; ActivePath = 'C:\x'; OriginalSha256 = ('c' * 64); CandidateSha256 = ('d' * 64); Phase = 'holding'; Written = 'now' } } -Key 'plugin.holdIntentInvalid' -Label 'a linked hold intent was overwritten'
        Remove-Item -LiteralPath $intentPath -Force
        New-Item -ItemType Directory -Path $intentPath | Out-Null
        Expect-HoldRefusal -Action { Read-CoworkerPluginHoldIntentText } -Key 'plugin.holdIntentInvalid' -Label 'a directory at the hold path was read'
    }
    finally { $script:CoworkerAppRoot = $savedAppRoot }
}
Check 'an interrupted attempt that matches neither the candidate nor the original is kept untouched' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    $recordPath = Join-Path $f.Target 'credit-manager.swap-record.txt'
    $attemptPath = Get-CmAttemptRecordPath -RecordPath $recordPath
    Write-CmSwapRecord -Path $attemptPath -Operation 'swap' -ActivePath $f.Live -OriginalSha256 ('a' * 64) `
        -CandidateSha256 ('b' * 64) -BackupPath '(none)' | Out-Null
    Set-PluginAnswers @()

    $code = Invoke-PluginAction -Id 'resolve' -Fixture $f
    Expect ($code -eq 1) "exit code $code"
    Expect (Test-Path -LiteralPath $attemptPath -PathType Leaf) 'attempt file was removed despite an unknown live state'
    Expect ($script:m.Prompts.Count -eq 0) 'prompted to resolve an unknown state'
}

# --- Downtime window: failures keep Coworker held ----------------------------

Check 'a failed hold refuses the swap and leaves the DLL unchanged' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    $liveBefore = Get-Sha256 -Path $f.Live
    [void](Set-SyntheticRelease -Root $f.Root -DllSeed 'release-v1.1.0')
    $script:m.HoldOutcome = 'hold-failed'
    Set-PluginAnswers @('v1.1.0', 'low', 'UPDATE', 'STOPPED')

    $code = Invoke-PluginAction -Id 'update' -Fixture $f
    Expect ($code -eq 2) "exit code $code"
    Expect ((Get-Sha256 -Path $f.Live) -ceq $liveBefore) 'DLL changed after a failed hold'
    Expect (-not (Test-Event 'pricing') -and -not (Test-Event 'start:CPAUsageKeeperCoworker')) 'continued after a failed hold'
}

Check 'a replace failure after the hold leaves Coworker held and the attempt visible for resolution' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    $liveBefore = Get-Sha256 -Path $f.Live
    [void](Set-SyntheticRelease -Root $f.Root -DllSeed 'release-v1.1.0')
    $script:m.ReplaceFails = $true
    Set-PluginAnswers @('v1.1.0', 'low', 'UPDATE', 'STOPPED')

    $code = Invoke-PluginAction -Id 'update' -Fixture $f
    Expect ($code -eq 2) "exit code $code"
    Expect ((Get-Sha256 -Path $f.Live) -ceq $liveBefore) 'DLL changed despite a failed replace'
    Expect ((Test-Event 'hold') -and -not (Test-Event 'start:CPAUsageKeeperCoworker')) 'Coworker was resumed after a failed swap'
    Expect (Test-Path -LiteralPath (Get-CmAttemptRecordPath -RecordPath (Join-Path $f.Target 'credit-manager.swap-record.txt')) -PathType Leaf) 'interrupted attempt not left for resolution'
}

Check 'failing pricing after the swap leaves Coworker held and does not start it' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    $newSha = Set-SyntheticRelease -Root $f.Root -DllSeed 'release-v1.1.0'
    $script:m.PricingResponse = New-PricingResponse -Empty
    Set-PluginAnswers @('v1.1.0', 'low', 'UPDATE', 'STOPPED', 'STARTED')

    $code = Invoke-PluginAction -Id 'update' -Fixture $f
    Expect ($code -eq 3) "exit code $code"
    Expect ((Get-Sha256 -Path $f.Live) -ceq $newSha) 'the verified DLL was not installed before the pricing check'
    Expect ((Test-Event 'pricing') -and -not (Test-Event 'start:CPAUsageKeeperCoworker') -and -not (Test-Event 'verify')) 'Coworker started after a failed pricing check'
}

Check 'canceling at the start step after the swap leaves Coworker held' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    [void](Set-SyntheticRelease -Root $f.Root -DllSeed 'release-v1.1.0')
    Set-PluginAnswers @('v1.1.0', 'low', 'UPDATE', 'STOPPED', 'c')

    $code = Invoke-PluginAction -Id 'update' -Fixture $f
    Expect ($code -eq 3) "exit code $code"
    Expect (-not (Test-Event 'start:CPAUsageKeeperCoworker')) 'Coworker started without a verified CPA'
}

Check 'a Coworker the operator stopped is neither held nor started' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    [void](Set-SyntheticRelease -Root $f.Root -DllSeed 'release-v1.1.0')
    $script:m.ServiceState = 'Stopped'
    $script:m.StartMode = 'Manual'
    Set-PluginAnswers @('v1.1.0', 'low', 'UPDATE', 'STOPPED', 'STARTED')

    $code = Invoke-PluginAction -Id 'update' -Fixture $f
    Expect ($code -eq 0) "exit code $code"
    Expect (-not (Test-Event 'hold') -and -not (Test-Event 'start:CPAUsageKeeperCoworker')) 'an operator-stopped Coworker was changed'
}

Check 'the plugin menu exits cleanly on back and refuses invalid choices without any operation' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    Set-PluginAnswers @('3')
    $code = Invoke-CoworkerCreditMaintenanceMenu -Package $script:m.Package -Generation $f.Generation -Layout $f.Layout
    Expect ($code -eq 0) "back exit code $code"

    Set-PluginAnswers @('9', '9', '9')
    $code = Invoke-CoworkerCreditMaintenanceMenu -Package $script:m.Package -Generation $f.Generation -Layout $f.Layout
    Expect ($code -eq 0) "invalid-choice exit code $code"
    Expect (-not (Test-Prompted 'UPDATE') -and $script:m.LockEnters -eq 0) 'an invalid menu choice ran an operation'
}

# --- Resume failures: a held Coworker is re-held and verified stopped --------

function Get-HoldCount {
    return @($script:m.Events | Where-Object { $_ -ceq 'hold' }).Count
}

Check 'resume start failure re-holds Coworker, verifies it stopped and returns a failure' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    [void](Set-SyntheticRelease -Root $f.Root -DllSeed 'release-v1.1.0')
    $script:m.StartFails = $true
    Set-PluginAnswers @('v1.1.0', 'low', 'UPDATE', 'STOPPED', 'STARTED')

    $code = Invoke-PluginAction -Id 'update' -Fixture $f
    Expect ($code -eq 2) "exit code $code"
    Expect ((Get-HoldCount) -eq 2) "hold calls: $(Get-HoldCount)"
    Expect ($script:m.ServiceState -ceq 'Stopped') "service left $($script:m.ServiceState) after a failed start"
    Expect (-not (Test-Event 'verify')) 'post-resume verification ran after a failed start'
}

Check 'failed post-resume verification re-holds Coworker and returns verification-pending' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    [void](Set-SyntheticRelease -Root $f.Root -DllSeed 'release-v1.1.0')
    $script:m.VerificationPassed = $false
    Set-PluginAnswers @('v1.1.0', 'low', 'UPDATE', 'STOPPED', 'STARTED')

    $code = Invoke-PluginAction -Id 'update' -Fixture $f
    Expect ($code -eq 3) "exit code $code"
    Expect ((Get-HoldCount) -eq 2) "hold calls: $(Get-HoldCount)"
    Expect ($script:m.ServiceState -ceq 'Stopped') "service left $($script:m.ServiceState) after a failed verification"
}

Check 'a throwing post-resume verification re-holds Coworker and returns a failure' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    [void](Set-SyntheticRelease -Root $f.Root -DllSeed 'release-v1.1.0')
    $script:m.VerifyThrows = $true
    Set-PluginAnswers @('v1.1.0', 'low', 'UPDATE', 'STOPPED', 'STARTED')

    $code = Invoke-PluginAction -Id 'update' -Fixture $f
    Expect ($code -eq 2) "exit code $code"
    Expect ((Get-HoldCount) -eq 2) "hold calls: $(Get-HoldCount)"
    Expect ($script:m.ServiceState -ceq 'Stopped') "service left $($script:m.ServiceState) after a throwing verification"
}

Check 'a failed re-hold is reported as failed and the running service is not claimed held' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    [void](Set-SyntheticRelease -Root $f.Root -DllSeed 'release-v1.1.0')
    $script:m.StartFails = $true
    $script:m.ReholdOutcome = 'hold-failed'
    Set-PluginAnswers @('v1.1.0', 'low', 'UPDATE', 'STOPPED', 'STARTED')

    $code = Invoke-PluginAction -Id 'update' -Fixture $f
    Expect ($code -eq 2) "exit code $code"
    Expect ((Get-HoldCount) -eq 2) "hold calls: $(Get-HoldCount)"
    Expect ($script:m.ServiceState -ceq 'Running') 'the mock did not model the unverified running service'
    Expect (-not (Test-Event 'verify')) 'verification ran after a failed start'
}

Check 'a journal that appears during the operator pause stops resume under the reacquired lock' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    [void](Set-SyntheticRelease -Root $f.Root -DllSeed 'release-v1.1.0')
    $script:m.OnAnswer = {
        param([string] $Prompt)
        if ($Prompt -clike '*STARTED*') { $script:m.Journal = [pscustomobject]@{ Operation = 'upgrade' } }
    }
    Set-PluginAnswers @('v1.1.0', 'low', 'UPDATE', 'STOPPED', 'STARTED')

    $code = Invoke-PluginAction -Id 'update' -Fixture $f
    Expect ($code -eq 2) "exit code $code"
    Expect (-not (Test-Event 'start:CPAUsageKeeperCoworker')) 'Coworker started despite a journal written during the pause'
    Expect ((Get-HoldCount) -eq 1 -and $script:m.ServiceState -ceq 'Stopped') 'a journal refusal touched the held service'
    Expect (Test-Path -LiteralPath (Get-CoworkerPluginHoldIntentPath) -PathType Leaf) 'the hold record was closed despite the refusal'
}

Check 'a Coworker identity that changes during the operator pause is not started' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    [void](Set-SyntheticRelease -Root $f.Root -DllSeed 'release-v1.1.0')
    $script:m.OnAnswer = {
        param([string] $Prompt)
        if ($Prompt -clike '*STARTED*') { $script:m.Identity.PathName = '"C:\elsewhere\winsw.exe"' }
    }
    Set-PluginAnswers @('v1.1.0', 'low', 'UPDATE', 'STOPPED', 'STARTED')

    $code = Invoke-PluginAction -Id 'update' -Fixture $f
    Expect ($code -eq 2) "exit code $code"
    Expect (-not (Test-Event 'start:CPAUsageKeeperCoworker')) 'an identity that changed during the pause was started'
    Expect ((Get-HoldCount) -eq 1 -and $script:m.ServiceState -ceq 'Stopped') 'an untrusted service was touched by the refusal'
    Expect (Test-Path -LiteralPath (Get-CoworkerPluginHoldIntentPath) -PathType Leaf) 'the hold record was closed despite the refusal'
}

# --- Hold record: interruption, recovery, tamper, conflicts ------------------

function Set-IntentRecordText {
    param([string] $Text)
    [IO.File]::WriteAllText((Get-CoworkerPluginHoldIntentPath), $Text)
}

function Set-IntentField {
    param([string] $Name, [string] $Value)
    $record = [IO.File]::ReadAllText((Get-CoworkerPluginHoldIntentPath)) | ConvertFrom-Json
    $record.$Name = $Value
    Set-IntentRecordText -Text (ConvertTo-Json -InputObject $record -Depth 4)
}

function Test-IntentPresent {
    return (Test-Path -LiteralPath (Get-CoworkerPluginHoldIntentPath) -PathType Leaf)
}

# An update that holds a running Coworker and stops at the STARTED step, as an operator cancel or a
# process interruption would. Leaves the hold record open and Coworker held.
function New-InterruptedHold {
    param([Parameter(Mandatory)] $Fixture)
    [void](Set-SyntheticRelease -Root $Fixture.Root -DllSeed 'release-v1.1.0')
    Set-PluginAnswers @('v1.1.0', 'low', 'UPDATE', 'STOPPED', 'c')
    return (Invoke-PluginAction -Id 'update' -Fixture $Fixture)
}

Check 'the hold record is open during the operator pause and closed after a verified resume' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    [void](Set-SyntheticRelease -Root $f.Root -DllSeed 'release-v1.1.0')
    $script:intentDuringPause = $false
    $script:m.OnAnswer = {
        param([string] $Prompt)
        if ($Prompt -clike '*STARTED*') { $script:intentDuringPause = Test-IntentPresent }
    }
    Set-PluginAnswers @('v1.1.0', 'low', 'UPDATE', 'STOPPED', 'STARTED')

    $code = Invoke-PluginAction -Id 'update' -Fixture $f
    Expect ($code -eq 0) "exit code $code"
    Expect $script:intentDuringPause 'no hold record was open during the operator pause'
    Expect (-not (Test-IntentPresent)) 'the hold record survived a verified resume'
}

Check 'an interrupted hold stays recorded and a later recovery resumes Coworker after fresh consent' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    $code = New-InterruptedHold -Fixture $f
    Expect ($code -eq 3) "interrupted update exit code $code"
    Expect (Test-IntentPresent) 'no hold record survived the interruption'
    Expect ($script:m.ServiceState -ceq 'Stopped') 'Coworker was not held before the interruption'

    Set-PluginAnswers @('RESUME', 'low', 'STARTED')
    $code = Invoke-PluginAction -Id 'recover-hold' -Fixture $f
    Expect ($code -eq 0) "recovery exit code $code"
    Expect (Test-Event 'start:CPAUsageKeeperCoworker') 'recovery did not start Coworker after a passing check'
    Expect (-not (Test-IntentPresent)) 'the hold record survived a verified recovery'
}

Check 'a recovery refuses while Coworker runs, prompts nothing and neither starts nor touches it' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    [void](New-InterruptedHold -Fixture $f)
    $script:m.ServiceState = 'Running'
    $script:m.StartMode = 'Auto'
    $promptsBefore = $script:m.Prompts.Count
    Set-PluginAnswers @()

    $code = Invoke-PluginAction -Id 'recover-hold' -Fixture $f
    Expect ($code -eq 1) "exit code $code"
    Expect ($script:m.Prompts.Count -eq $promptsBefore) 'a prompt ran for a refused recovery'
    Expect (-not (Test-Event 'start:CPAUsageKeeperCoworker')) 'a running Coworker was restarted by recovery'
    Expect (Test-IntentPresent) 'the hold record was closed by a refused recovery'
}

Check 'a tampered, stale or wrong-tag hold record is refused and never starts Coworker' {
    foreach ($case in @('garbage', 'path', 'tag', 'schema', 'phase')) {
        $f = New-PluginFixture -LiveSeed 'live-original'
        [void](New-InterruptedHold -Fixture $f)
        switch ($case) {
            'garbage' { Set-IntentRecordText -Text '{ not json' }
            'path'    { Set-IntentField -Name 'ActivePath' -Value (Join-Path $f.Root 'elsewhere.dll') }
            'tag'     { Set-IntentField -Name 'KeeperTag' -Value 'v9.9.9' }
            'schema'  { Set-IntentField -Name 'Schema' -Value '1' }
            'phase'   { Set-IntentField -Name 'Phase' -Value 'finished' }
        }
        Set-PluginAnswers @()
        $code = Invoke-PluginAction -Id 'recover-hold' -Fixture $f
        Expect ($code -eq 1) "${case}: exit code $code"
        Expect (-not (Test-Event 'start:CPAUsageKeeperCoworker')) "${case}: Coworker started from a refused record"
        Expect (Test-IntentPresent) "${case}: the refused record was removed"
    }
}

Check 'an interrupted swap attempt blocks hold recovery before any prompt' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    [void](New-InterruptedHold -Fixture $f)
    $attemptPath = (Get-CoworkerCreditPaths -ActivePath $f.Live).AttemptPath
    [IO.File]::WriteAllText($attemptPath, 'synthetic attempt')
    $promptsBefore = $script:m.Prompts.Count
    Set-PluginAnswers @()

    $code = Invoke-PluginAction -Id 'recover-hold' -Fixture $f
    Expect ($code -eq 1) "exit code $code"
    Expect ($script:m.Prompts.Count -eq $promptsBefore) 'a prompt ran while a swap attempt was open'
    Expect (-not (Test-Event 'start:CPAUsageKeeperCoworker') -and (Test-IntentPresent)) 'recovery started Coworker or closed the record'
}

Check 'a recovery whose resume fails keeps the record and leaves Coworker held' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    [void](New-InterruptedHold -Fixture $f)
    $script:m.StartFails = $true
    Set-PluginAnswers @('RESUME', 'low', 'STARTED')

    $code = Invoke-PluginAction -Id 'recover-hold' -Fixture $f
    Expect ($code -eq 2) "exit code $code"
    Expect (Test-IntentPresent) 'the record was closed after a failed resume'
    Expect ($script:m.ServiceState -ceq 'Stopped' -and $script:m.StartMode -ceq 'Disabled') 'Coworker was not re-held after a failed recovery resume'
}

Check 'a failed re-hold after a failed recovery resume keeps the record for manual recovery' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    [void](New-InterruptedHold -Fixture $f)
    $script:m.StartFails = $true
    $script:m.ReholdOutcome = 'hold-failed'
    Set-PluginAnswers @('RESUME', 'low', 'STARTED')

    $code = Invoke-PluginAction -Id 'recover-hold' -Fixture $f
    Expect ($code -eq 2) "exit code $code"
    Expect (Test-IntentPresent) 'the record was closed although the re-hold was not verified'
}

Check 'a pricing failure during recovery keeps the record and starts nothing' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    [void](New-InterruptedHold -Fixture $f)
    $script:m.PricingResponse = New-PricingResponse -Empty
    Set-PluginAnswers @('RESUME', 'low', 'STARTED')

    $code = Invoke-PluginAction -Id 'recover-hold' -Fixture $f
    Expect ($code -eq 3) "exit code $code"
    Expect (-not (Test-Event 'start:CPAUsageKeeperCoworker')) 'Coworker started after a failed pricing check'
    Expect (Test-IntentPresent) 'the record was closed after a failed pricing check'
}

Check 'an open hold record blocks conflicting operations before any prompt or removal' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    [void](New-InterruptedHold -Fixture $f)
    $promptsBefore = $script:m.Prompts.Count
    Set-PluginAnswers @()

    $code = Invoke-PluginAction -Id 'update' -Fixture $f
    Expect ($code -eq 1) "update exit code $code"
    Expect ($script:m.Prompts.Count -eq $promptsBefore) 'a conflicting update prompted before the refusal'
    foreach ($id in @('remove', 'upgrade', 'rollback', 'install')) {
        $code = Invoke-CoworkerMenuAction -Id $id -Package $script:m.Package -Generation $f.Generation -Layout $f.Layout
        Expect ($code -eq 1) "$id exit code $code"
    }
    Expect (Test-IntentPresent) 'a conflicting operation closed the record'
}

Check 'an originally stopped Coworker writes no hold record and recovery has nothing to start' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    [void](Set-SyntheticRelease -Root $f.Root -DllSeed 'release-v1.1.0')
    $script:m.ServiceState = 'Stopped'
    $script:m.StartMode = 'Manual'
    Set-PluginAnswers @('v1.1.0', 'low', 'UPDATE', 'STOPPED', 'STARTED')
    $code = Invoke-PluginAction -Id 'update' -Fixture $f
    Expect ($code -eq 0) "update exit code $code"
    Expect (-not (Test-IntentPresent)) 'a hold record was written for a stopped Coworker'

    Set-PluginAnswers @()
    $code = Invoke-PluginAction -Id 'recover-hold' -Fixture $f
    Expect ($code -eq 0) "recovery exit code $code"
    Expect (-not (Test-Event 'start:CPAUsageKeeperCoworker') -and $script:m.ServiceState -ceq 'Stopped') 'an originally stopped Coworker was started'
}

Check 'an interrupted hold before the first SCM change is completed on typed HOLD and then resumed' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    [void](Set-SyntheticRelease -Root $f.Root -DllSeed 'release-v1.1.0')
    $script:m.HoldOutcome = 'hold-failed'
    Set-PluginAnswers @('v1.1.0', 'low', 'UPDATE', 'STOPPED')
    $code = Invoke-PluginAction -Id 'update' -Fixture $f
    Expect ($code -eq 2) "failed hold exit code $code"
    $record = [IO.File]::ReadAllText((Get-CoworkerPluginHoldIntentPath)) | ConvertFrom-Json
    Expect ($record.Phase -ceq 'holding') "record phase after a failed hold is $($record.Phase)"

    $script:m.HoldOutcome = 'held'
    Set-PluginAnswers @('HOLD', 'RESUME', 'low', 'STARTED')
    $code = Invoke-PluginAction -Id 'recover-hold' -Fixture $f
    Expect ($code -eq 0) "recovery exit code $code"
    Expect (Test-Event 'start:CPAUsageKeeperCoworker') 'recovery did not resume after completing the hold'
    Expect (-not (Test-IntentPresent)) 'the record survived a verified resume'
}

Check 'a live DLL that drifted after the interruption refuses recovery before any prompt or start' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    [void](New-InterruptedHold -Fixture $f)
    [IO.File]::WriteAllBytes($f.Live, (New-SyntheticPe -Seed 'drifted-by-hand'))
    $promptsBefore = $script:m.Prompts.Count
    Set-PluginAnswers @()

    $code = Invoke-PluginAction -Id 'recover-hold' -Fixture $f
    Expect ($code -eq 1) "exit code $code"
    Expect ($script:m.Prompts.Count -eq $promptsBefore) 'a prompt ran for a drifted DLL'
    Expect (-not (Test-Event 'start:CPAUsageKeeperCoworker') -and (Test-IntentPresent)) 'drift started Coworker or closed the record'
}

Check 'an open attempt file refuses update and restore before the tag is asked' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    $attempt = Get-CmAttemptRecordPath -RecordPath (Join-Path $f.Target 'credit-manager.swap-record.txt')
    [IO.File]::WriteAllText($attempt, 'attempt')
    Set-PluginAnswers @()
    Expect ((Invoke-PluginAction -Id 'update' -Fixture $f) -eq 1) 'update ran over an open attempt'
    Expect ((Invoke-PluginAction -Id 'restore' -Fixture $f) -eq 1) 'restore ran over an open attempt'
    Expect (-not (Test-Prompted 'release tag')) 'the tag was asked'
}

Check 'an untrusted Coworker at recovery is refused before consent and is never started' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    [void](New-InterruptedHold -Fixture $f)
    $script:m.Identity.PathName = '"C:\elsewhere\winsw.exe"'
    $promptsBefore = $script:m.Prompts.Count
    Set-PluginAnswers @()

    $code = Invoke-PluginAction -Id 'recover-hold' -Fixture $f
    Expect ($code -eq 1) "exit code $code"
    Expect ($script:m.Prompts.Count -eq $promptsBefore) 'a prompt ran for an untrusted Coworker'
    Expect (-not (Test-Event 'start:CPAUsageKeeperCoworker')) 'an untrusted Coworker was started'
}

Check 'a held record whose service was started by hand asks for typed HOLD and a cancel leaves it untouched' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    [void](New-InterruptedHold -Fixture $f)
    $script:m.ServiceState = 'Running'
    $script:m.StartMode = 'Disabled'
    $holdsBefore = $script:m.HoldCalls
    Set-PluginAnswers @('c')

    $code = Invoke-PluginAction -Id 'recover-hold' -Fixture $f
    Expect ($code -eq 0) "canceled exit code $code"
    Expect (Test-Prompted 'HOLD') 'a re-established hold was not confirmed by typed HOLD'
    Expect ($script:m.HoldCalls -eq $holdsBefore -and $script:m.ServiceState -ceq 'Running') 'the service was changed before the typed HOLD'
    Expect (-not (Test-Event 'start:CPAUsageKeeperCoworker') -and (Test-IntentPresent)) 'a canceled recovery started Coworker or closed the record'
}

Check 'a resuming record whose Coworker already runs with its prior mode is verified in place, never started twice' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    [void](New-InterruptedHold -Fixture $f)
    $script:m.StartFails = $true
    $script:m.ReholdOutcome = 'hold-failed'
    Set-PluginAnswers @('RESUME', 'low', 'STARTED')
    $code = Invoke-PluginAction -Id 'recover-hold' -Fixture $f
    Expect ($code -eq 2) "failed resume exit code $code"
    $record = [IO.File]::ReadAllText((Get-CoworkerPluginHoldIntentPath)) | ConvertFrom-Json
    Expect ($record.Phase -ceq 'resuming') "record phase after a failed re-hold is $($record.Phase)"

    $script:m.StartFails = $false
    $script:m.ReholdOutcome = $null
    $startsBefore = @($script:m.Events | Where-Object { $_ -like 'start:*' }).Count
    Set-PluginAnswers @('RESUME', 'low', 'STARTED')
    $code = Invoke-PluginAction -Id 'recover-hold' -Fixture $f
    Expect ($code -eq 0) "verified-in-place exit code $code"
    Expect (@($script:m.Events | Where-Object { $_ -like 'start:*' }).Count -eq $startsBefore) 'a running Coworker was started again'
    Expect (-not (Test-IntentPresent)) 'the record survived a verified in-place resume'
}

Check 'a resuming record with a stopped Coworker at its prior mode starts it without changing the mode' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    [void](New-InterruptedHold -Fixture $f)
    $script:m.StartFails = $true
    $script:m.ReholdOutcome = 'hold-failed'
    Set-PluginAnswers @('RESUME', 'low', 'STARTED')
    [void](Invoke-PluginAction -Id 'recover-hold' -Fixture $f)

    $script:m.StartFails = $false
    $script:m.ReholdOutcome = $null
    $script:m.ServiceState = 'Stopped'
    $script:m.StartMode = 'Auto'
    $modeEventsBefore = @($script:m.Events | Where-Object { $_ -like 'startmode:*' }).Count
    Set-PluginAnswers @('RESUME', 'low', 'STARTED')
    $code = Invoke-PluginAction -Id 'recover-hold' -Fixture $f
    Expect ($code -eq 0) "exit code $code"
    Expect (@($script:m.Events | Where-Object { $_ -like 'startmode:*' }).Count -eq $modeEventsBefore) 'the start type was changed on a prior-mode resume'
    Expect (Test-Event 'start:CPAUsageKeeperCoworker') 'the stopped prior-mode Coworker was not started'
}

Check 'a creation interrupted before the passing check is recovered without any declaration step' {
    $f = New-PluginFixture -NoLiveDll
    $target = Join-Path $f.Target 'credit-manager.dll'
    $newSha = Set-SyntheticRelease -Root $f.Root -DllSeed 'release-v1.1.0'
    Set-PluginAnswers @($target, 'v1.1.0', 'low', 'UPDATE', 'STOPPED', 'c')
    $code = Invoke-PluginAction -Id 'update' -Fixture $f
    Expect ($code -eq 3) "interrupted create exit code $code"

    Set-PluginAnswers @('RESUME', 'low', 'STARTED')
    $code = Invoke-PluginAction -Id 'recover-hold' -Fixture $f
    Expect ($code -eq 0) "recovery exit code $code"
    Expect (-not (Test-Prompted 'DECLARE') -and -not (Test-Path -LiteralPath (Join-Path $script:CoworkerAppRoot 'credit-manager-active-path.txt'))) 'recovery asked for or wrote a declaration'
    Expect ((Get-Sha256 -Path $target) -ceq $newSha) 'the created DLL changed during recovery'
    Expect (Test-Event 'start:CPAUsageKeeperCoworker') 'the creation recovery did not resume Coworker'
}

Check 'a schema-2 hold record from an earlier beta is still recoverable and is rewritten as schema 3' {
    $f = New-PluginFixture -NoLiveDll
    $target = Join-Path $f.Target 'credit-manager.dll'
    [void](Set-SyntheticRelease -Root $f.Root -DllSeed 'release-v1.1.0')
    Set-PluginAnswers @($target, 'v1.1.0', 'low', 'UPDATE', 'STOPPED', 'c')
    [void](Invoke-PluginAction -Id 'update' -Fixture $f)

    $intentPath = Get-CoworkerPluginHoldIntentPath
    $record = Get-Content -LiteralPath $intentPath -Raw | ConvertFrom-Json
    $legacy = [ordered]@{}
    foreach ($property in $record.PSObject.Properties) { $legacy[$property.Name] = $property.Value }
    $legacy['Schema'] = 2
    $legacy['Binding'] = 'none'
    $legacy['DeclarationHash'] = 'none'
    $legacyText = ConvertTo-Json -InputObject $legacy -Depth 4
    [IO.File]::WriteAllText($intentPath, $legacyText, [Text.UTF8Encoding]::new($false))
    Expect ((ConvertFrom-CoworkerPluginHoldIntent -Text $legacyText).Operation -ceq 'create') 'a valid schema-2 record was refused'
    $rewritten = Get-Content -LiteralPath $intentPath -Raw
    [void](Set-CoworkerPluginHoldPhase -ExpectedText $legacyText -Phase 'resuming')
    $saved = Get-Content -LiteralPath $intentPath -Raw | ConvertFrom-Json
    Expect ($saved.Schema -eq 3 -and $null -eq $saved.Binding -and $null -eq $saved.DeclarationHash) 'the next phase write did not save schema 3 without the legacy fields'
    [IO.File]::WriteAllText($intentPath, $legacyText, [Text.UTF8Encoding]::new($false))

    Set-PluginAnswers @('RESUME', 'low', 'STARTED')
    $code = Invoke-PluginAction -Id 'recover-hold' -Fixture $f
    Expect ($code -eq 0) "recovery exit code $code"
    Expect (Test-Event 'start:CPAUsageKeeperCoworker') 'the legacy record did not resume Coworker'
    Expect (-not (Test-IntentPresent)) 'the legacy record was not closed'
}

# A resuming record whose Coworker already runs with its prior start type, as a failed resume that could
# not re-hold leaves it. The first recovery attempt fails at the start, and the re-hold is not verified.
function New-ResumingRunningHold {
    $f = New-PluginFixture -LiveSeed 'live-original'
    [void](New-InterruptedHold -Fixture $f)
    $script:m.StartFails = $true
    $script:m.ReholdOutcome = 'hold-failed'
    Set-PluginAnswers @('RESUME', 'low', 'STARTED')
    $code = Invoke-PluginAction -Id 'recover-hold' -Fixture $f
    Expect ($code -eq 2) "setup exit code $code"
    $script:m.StartFails = $false
    $script:m.ReholdOutcome = $null
    $script:m.Events.Clear()
    return $f
}

function Get-RecordPhase {
    return ([IO.File]::ReadAllText((Get-CoworkerPluginHoldIntentPath)) | ConvertFrom-Json).Phase
}

Check 'a resuming record with a partial re-hold (disabled, still running) completes on typed HOLD before resume' {
    $f = New-ResumingRunningHold
    $script:m.StartMode = 'Disabled'
    Set-PluginAnswers @('HOLD', 'RESUME', 'low', 'STARTED')

    $code = Invoke-PluginAction -Id 'recover-hold' -Fixture $f
    Expect ($code -eq 0) "exit code $code"
    Expect (Test-Prompted 'HOLD') 'the partial re-hold was not confirmed by typed HOLD'
    Expect (Test-Event 'start:CPAUsageKeeperCoworker') 'Coworker was not resumed after the hold was completed and verified'
    Expect (-not (Test-IntentPresent)) 'the record survived a verified resume'
}

Check 'declining the typed HOLD leaves a partial re-hold untouched and starts nothing' {
    $f = New-ResumingRunningHold
    $script:m.StartMode = 'Disabled'
    $holdsBefore = $script:m.HoldCalls
    Set-PluginAnswers @('c')

    $code = Invoke-PluginAction -Id 'recover-hold' -Fixture $f
    Expect ($code -eq 0) "canceled exit code $code"
    Expect ($script:m.HoldCalls -eq $holdsBefore -and $script:m.ServiceState -ceq 'Running') 'the service was changed without typed HOLD'
    Expect (-not (Test-Event 'start:CPAUsageKeeperCoworker') -and (Test-IntentPresent) -and (Get-RecordPhase) -ceq 'resuming') 'a declined HOLD started Coworker or changed the record'
}

Check 'a running Coworker whose start check is canceled after RESUME is re-held and reported as held' {
    $f = New-ResumingRunningHold
    $holdsBefore = $script:m.HoldCalls
    Set-PluginAnswers @('RESUME', 'low', 'c')

    $code = Invoke-PluginAction -Id 'recover-hold' -Fixture $f
    Expect ($code -eq 3) "exit code $code"
    Expect ($script:m.HoldCalls -eq ($holdsBefore + 1)) "re-hold calls: $($script:m.HoldCalls - $holdsBefore)"
    Expect ($script:m.ServiceState -ceq 'Stopped' -and $script:m.StartMode -ceq 'Disabled') 'a canceled approved recovery left Coworker running'
    Expect ((Get-RecordPhase) -ceq 'held' -and (Test-IntentPresent)) 'the record did not move to held as evidence'
    Expect (-not (Test-Event 'start:CPAUsageKeeperCoworker')) 'a canceled recovery started Coworker'
}

Check 'a running Coworker whose pricing fails after RESUME is re-held and the record moves to held' {
    $f = New-ResumingRunningHold
    $script:m.PricingResponse = New-PricingResponse -Empty
    Set-PluginAnswers @('RESUME', 'low', 'STARTED')

    $code = Invoke-PluginAction -Id 'recover-hold' -Fixture $f
    Expect ($code -eq 3) "exit code $code"
    Expect ($script:m.ServiceState -ceq 'Stopped' -and $script:m.StartMode -ceq 'Disabled') 'a failed pricing check left Coworker running'
    Expect ((Get-RecordPhase) -ceq 'held') 'the record did not move to held after the re-hold'
}

Check 'a running Coworker whose verification fails after RESUME is re-held and the record moves to held' {
    $f = New-ResumingRunningHold
    $script:m.VerificationPassed = $false
    Set-PluginAnswers @('RESUME', 'low', 'STARTED')

    $code = Invoke-PluginAction -Id 'recover-hold' -Fixture $f
    Expect ($code -eq 3) "exit code $code"
    Expect (Test-Event 'verify') 'verification did not run'
    Expect ($script:m.ServiceState -ceq 'Stopped' -and $script:m.StartMode -ceq 'Disabled') 'a failed verification left Coworker running'
    Expect ((Get-RecordPhase) -ceq 'held') 'the record did not move to held after the re-hold'
}

Check 'a running Coworker whose verification throws after RESUME is re-held and reported as a failure' {
    $f = New-ResumingRunningHold
    $script:m.VerifyThrows = $true
    Set-PluginAnswers @('RESUME', 'low', 'STARTED')

    $code = Invoke-PluginAction -Id 'recover-hold' -Fixture $f
    Expect ($code -eq 2) "exit code $code"
    Expect ($script:m.ServiceState -ceq 'Stopped' -and $script:m.StartMode -ceq 'Disabled') 'a throwing verification left Coworker running'
    Expect ((Get-RecordPhase) -ceq 'held') 'the record did not move to held after the re-hold'
}

Check 'a DLL that drifted during the operator pause is not re-held and the evidence is kept' {
    $f = New-ResumingRunningHold
    $script:m.OnAnswer = {
        param([string] $Prompt)
        if ($Prompt -clike '*STARTED*') { [IO.File]::WriteAllBytes($f.Live, (New-SyntheticPe -Seed 'drifted-in-pause')) }
    }
    $holdsBefore = $script:m.HoldCalls
    Set-PluginAnswers @('RESUME', 'low', 'c')

    $code = Invoke-PluginAction -Id 'recover-hold' -Fixture $f
    Expect ($code -eq 3) "exit code $code"
    Expect ($script:m.HoldCalls -eq $holdsBefore) 'the re-hold mutated the service after drift'
    Expect ($script:m.ServiceState -ceq 'Running' -and (Get-RecordPhase) -ceq 'resuming' -and (Test-IntentPresent)) 'drift changed the service or dropped the evidence'
}

Check 'a Coworker whose identity became foreign during the pause is not re-held and the evidence is kept' {
    $f = New-ResumingRunningHold
    $script:m.OnAnswer = {
        param([string] $Prompt)
        if ($Prompt -clike '*STARTED*') { $script:m.Identity.PathName = '"C:\elsewhere\winsw.exe"' }
    }
    $holdsBefore = $script:m.HoldCalls
    Set-PluginAnswers @('RESUME', 'low', 'c')

    $code = Invoke-PluginAction -Id 'recover-hold' -Fixture $f
    Expect ($code -eq 3) "exit code $code"
    Expect ($script:m.HoldCalls -eq $holdsBefore) 'a foreign service was mutated by the re-hold'
    Expect ($script:m.ServiceState -ceq 'Running' -and (Test-IntentPresent)) 'a foreign identity dropped the evidence'
}

Check 'a cancel at the RESUME approval itself changes nothing for a running Coworker' {
    $f = New-ResumingRunningHold
    $holdsBefore = $script:m.HoldCalls
    Set-PluginAnswers @('c')

    $code = Invoke-PluginAction -Id 'recover-hold' -Fixture $f
    Expect ($code -eq 0) "canceled exit code $code"
    Expect ($script:m.HoldCalls -eq $holdsBefore -and $script:m.ServiceState -ceq 'Running') 'a declined approval changed the service'
    Expect (-not (Test-Event 'start:CPAUsageKeeperCoworker') -and (Get-RecordPhase) -ceq 'resuming') 'a declined approval started Coworker or changed the record'
}

# A held record from an update whose hold failed before the swap: the live DLL is still the original.
function New-OriginalHoldRecord {
    $f = New-PluginFixture -LiveSeed 'live-original'
    [void](Set-SyntheticRelease -Root $f.Root -DllSeed 'release-v1.1.0')
    $script:m.HoldOutcome = 'hold-failed'
    Set-PluginAnswers @('v1.1.0', 'low', 'UPDATE', 'STOPPED')
    $code = Invoke-PluginAction -Id 'update' -Fixture $f
    Expect ($code -eq 2) "setup exit code $code"
    $script:m.HoldOutcome = 'held'
    $script:m.Events.Clear()
    return $f
}

Check 'positive: the reviewed original DLL and the held shape are unchanged through HOLD, RESUME and the resume window' {
    $f = New-OriginalHoldRecord
    Set-PluginAnswers @('HOLD', 'RESUME', 'low', 'STARTED')
    $code = Invoke-PluginAction -Id 'recover-hold' -Fixture $f
    Expect ($code -eq 0) "exit code $code"
    Expect (Test-Event 'start:CPAUsageKeeperCoworker') 'the unchanged reviewed state did not resume Coworker'
    Expect (-not (Test-IntentPresent)) 'the record survived a verified resume'
}

Check 'regression: the original DLL that becomes the candidate during the STARTED prompt is refused by the resume window with no SCM change' {
    $f = New-OriginalHoldRecord
    $script:m.OnAnswer = {
        param([string] $Prompt)
        if ($Prompt -clike '*STARTED*') { [IO.File]::WriteAllBytes($f.Live, (New-SyntheticPe -Seed 'release-v1.1.0')) }
    }
    Set-PluginAnswers @('HOLD', 'RESUME', 'low', 'STARTED')
    $code = Invoke-PluginAction -Id 'recover-hold' -Fixture $f
    Expect ($code -eq 2) "exit code $code"
    Expect (-not (Test-Event 'start:CPAUsageKeeperCoworker') -and -not (Test-Event 'verify')) 'Coworker was started or verified after the DLL changed'
    Expect (-not (Test-Event 'startmode:auto')) 'the start type was changed after the DLL changed'
    Expect ($script:m.ServiceState -ceq 'Stopped' -and $script:m.StartMode -ceq 'Disabled') 'the service was changed after the DLL changed'
    Expect ((Get-RecordPhase) -ceq 'held' -and (Test-IntentPresent)) 'the evidence was lost'
}

Check 'regression: the original DLL that becomes the candidate during the HOLD prompt is refused before any hold' {
    $f = New-OriginalHoldRecord
    $script:m.OnAnswer = {
        param([string] $Prompt)
        if ($Prompt -clike '*HOLD*') { [IO.File]::WriteAllBytes($f.Live, (New-SyntheticPe -Seed 'release-v1.1.0')) }
    }
    $holdsBefore = $script:m.HoldCalls
    Set-PluginAnswers @('HOLD', 'RESUME', 'low', 'STARTED')
    $code = Invoke-PluginAction -Id 'recover-hold' -Fixture $f
    Expect ($code -eq 2) "exit code $code"
    Expect ($script:m.HoldCalls -eq $holdsBefore) 'the hold changed the service after the reviewed DLL changed'
    Expect (-not (Test-Event 'start:CPAUsageKeeperCoworker') -and (Get-RecordPhase) -ceq 'holding') 'the record or service moved after drift'
}

Check 'regression: the candidate that becomes the original during the STARTED prompt is not re-held on cancel' {
    $f = New-ResumingRunningHold
    $script:m.OnAnswer = {
        param([string] $Prompt)
        if ($Prompt -clike '*STARTED*') { [IO.File]::WriteAllBytes($f.Live, (New-SyntheticPe -Seed 'live-original')) }
    }
    $holdsBefore = $script:m.HoldCalls
    Set-PluginAnswers @('RESUME', 'low', 'c')
    $code = Invoke-PluginAction -Id 'recover-hold' -Fixture $f
    Expect ($code -eq 3) "exit code $code"
    Expect ($script:m.HoldCalls -eq $holdsBefore) 'the abort re-held a service after the reviewed DLL changed'
    Expect ($script:m.ServiceState -ceq 'Running' -and (Get-RecordPhase) -ceq 'resuming' -and (Test-IntentPresent)) 'the unproven state was changed or the evidence lost'
}

Check 'regression: a running shape changed by hand during the STARTED prompt is not re-held on cancel' {
    $f = New-ResumingRunningHold
    $script:m.OnAnswer = {
        param([string] $Prompt)
        if ($Prompt -clike '*STARTED*') { $script:m.ServiceState = 'Stopped' }
    }
    $holdsBefore = $script:m.HoldCalls
    Set-PluginAnswers @('RESUME', 'low', 'c')
    $code = Invoke-PluginAction -Id 'recover-hold' -Fixture $f
    Expect ($code -eq 3) "exit code $code"
    Expect ($script:m.HoldCalls -eq $holdsBefore -and $script:m.ServiceState -ceq 'Stopped') 'the re-hold changed a shape it did not review'
    Expect (-not (Test-Event 'start:CPAUsageKeeperCoworker') -and (Test-IntentPresent)) 'the unreviewed shape was started or the evidence lost'
}

foreach ($root in $script:tempRoots) {
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}
Check 'a Persian digit or an overflowing number in the plugin menu is refused and re-asked, never a crash' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    Set-PluginAnswers @('99999999999', [string][char]0x06F1, '3')
    $code = Invoke-CoworkerCreditMaintenanceMenu -Package $script:m.Package -Generation $f.Generation -Layout $f.Layout
    Expect ($code -eq 0) "exit code $code"
    Expect ($script:m.Answers.Count -eq 0 -and $script:m.LockEnters -eq 0) 'the invalid numbers were not re-asked cleanly'
}

Check 'maintenance source prompts re-ask an empty answer and accept a quoted path' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    function Get-CoworkerSourceRelease { param($ZipPath, $ChecksumPath, $Tag, $StagingRoot) $script:m.Events.Add("source:$ZipPath|$ChecksumPath"); return 'ok' }
    try {
        Set-PluginAnswers @('', '"C:\drop\keeper.zip"', '', 'C:\drop\checksums.txt')
        $null = Read-CoworkerSourceRelease -Tag 'v1.0.0' -StagingRoot $f.Staging
        Expect (Test-Event 'source:C:\drop\keeper.zip|C:\drop\checksums.txt') "events: $($script:m.Events -join ', ')"
        Expect ($script:m.Answers.Count -eq 0) 'answers left unused'
    }
    finally { Remove-Item -Path Function:\Get-CoworkerSourceRelease -ErrorAction SilentlyContinue }
}

Write-Host ''
Write-Host "$script:passed passed, $script:failed failed"
if ($script:failed -gt 0) { exit 1 }
