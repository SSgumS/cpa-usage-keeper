<#
.SYNOPSIS
    Offline behavioral tests for the Credit Manager plugin maintenance flow in
    Manage-CoworkerKeeper.ps1: update, first creation, ledger restore, interrupted-attempt
    resolution and declaration, the downtime window that wraps every changing operation (which must
    never touch the Coworker keeper), and the close-out of a hold record left by an older release.

    Real code runs for the swap and restore primitives, the swap and attempt records, the ledger,
    the atomic replace, the typed-consent prompts, the reviewed fingerprint, keeper trust, the pricing
    validator and release staging. Host boundaries are fake: the CPA stop state, the operation
    journal and lock, service facts, start and start-mode calls, the release download and the
    pricing HTTP call. Releases are synthetic zips with placeholder PE
    bytes. Nothing starts or stops a service, contacts a server or runs an installed script.

.EXAMPLE
    pwsh -NoProfile -NonInteractive -File deploy/coworker/windows/tests/Test-CoworkerPlugin.ps1
#>
[CmdletBinding()]
param()

. (Join-Path $PSScriptRoot 'Use-SuiteTempRoot.ps1') -SuiteScriptPath $PSCommandPath -SuiteParameters $PSBoundParameters
if ($null -ne $suiteExitCode) { exit $suiteExitCode }

$ErrorActionPreference = 'Stop'
$windowsDir = Split-Path -Parent $PSScriptRoot
. (Join-Path $windowsDir 'CoworkerKeeper.Common.ps1')
. (Join-Path $windowsDir 'Update-CreditManagerDll.ps1') -FunctionsOnly
. (Join-Path $windowsDir 'Manage-CoworkerKeeper.ps1')
. (Join-Path $PSScriptRoot 'Use-IsolatedCoworkerState.ps1')
$script:CoworkerActiveLanguage = 'en'
# The service adapters are faked below; one close-out test puts the real ones back.
$script:realAdapters = @{}
foreach ($name in @('Get-CoworkerInstalledKeeperIdentity', 'Get-CoworkerServiceRunState', 'Get-CoworkerServiceStartFacts', 'Set-CoworkerServiceStartMode')) {
    $script:realAdapters[$name] = (Get-Item -LiteralPath "function:$name").ScriptBlock
}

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
        PricingResponse    = (New-PricingResponse)
        ChecksumsText      = ''
        ZipSource          = ''
        StagingRoot        = ''
        ReplaceFails       = $false
        OnAnswer           = $null
        StartFails         = $false
        StartIgnored       = $false
        StartModeIgnored   = $false
        CpaList            = $null
        ReleaseList        = $null
        DerivedTargets     = @()
    }
}

# Host boundaries. Each replaces one external effect; the operations under test call them normally.
function Get-CoworkerJournal {
    param([string] $Path)
    if ($script:m.Journal -is [string]) { throw $script:m.Journal }
    return $script:m.Journal
}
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
function Invoke-CoworkerCreditReleaseListRequest {
    if ($null -eq $script:m.ReleaseList) { throw 'release list unreachable (synthetic).' }
    # One object, the way Invoke-RestMethod delivers a JSON array.
    return , $script:m.ReleaseList
}
function Assert-CpaStopped {
    if ($script:m.CpaRunning) { throw 'CPA is still running (synthetic).' }
}
function Get-CoworkerMaintenanceStagingRoot { return $script:m.StagingRoot }
# Every keeper service read and write leaves a 'keeper:' event, so a test can prove there were none.
function Get-CoworkerInstalledKeeperIdentity {
    param($Layout)
    $script:m.Events.Add('keeper:identity')
    return $script:m.Identity
}
function Get-CoworkerServiceRunState {
    param([string] $ServiceName)
    $script:m.Events.Add('keeper:runstate')
    return $script:m.ServiceState
}
function Get-CoworkerServiceStartFacts {
    param([string] $ServiceName)
    $script:m.Events.Add('keeper:startfacts')
    return [pscustomobject]@{ StartMode = $script:m.StartMode; DelayedAutoStart = $script:m.DelayedAutoStart }
}
function Set-CoworkerServiceStartMode {
    param([string] $ScStartMode)
    $script:m.Events.Add("keeper:startmode:$ScStartMode")
    if ($script:m.StartModeIgnored) { return }
    switch ($ScStartMode) {
        'auto'         { $script:m.StartMode = 'Auto'; $script:m.DelayedAutoStart = $false }
        'delayed-auto' { $script:m.StartMode = 'Auto'; $script:m.DelayedAutoStart = $true }
        'demand'       { $script:m.StartMode = 'Manual'; $script:m.DelayedAutoStart = $false }
        default        { throw "unexpected start type '$ScStartMode'" }
    }
}
function Start-Service {
    [CmdletBinding()]
    param([string] $Name)
    $script:m.Events.Add("keeper:start:$Name")
    if ($script:m.StartFails) { throw 'simulated start failure (synthetic)' }
    if (-not $script:m.StartIgnored) { $script:m.ServiceState = 'Running' }
}
# Backstops under the adapters: nothing here may reach the host's service manager.
function Stop-Service {
    [CmdletBinding()]
    param([string] $Name, [switch] $Force)
    $script:m.Events.Add("keeper:stop:$Name")
}
function Get-Service {
    [CmdletBinding()]
    param([string] $Name)
    $script:m.Events.Add('keeper:get-service')
}
function sc.exe {
    $script:m.Events.Add('keeper:sc')
    $global:LASTEXITCODE = 0
}
function Get-CimInstance {
    [CmdletBinding()]
    param([string] $ClassName, [string] $Filter)
    if ($ClassName -ceq 'Win32_Service') {
        $script:m.Events.Add('keeper:cim')
        return
    }
    CimCmdlets\Get-CimInstance @PSBoundParameters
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
    return (Invoke-CoworkerCreditAction -Id $Id -Generation $Fixture.Generation -Layout $Fixture.Layout)
}

function Test-Prompted {
    param([string] $Fragment)
    return [bool]($script:m.Prompts | Where-Object { $_ -clike "*$Fragment*" })
}

function Test-Event {
    param([string] $Name)
    return ($script:m.Events -contains $Name)
}

function Get-KeeperCalls {
    return @($script:m.Events | Where-Object { $_ -like 'keeper:*' })
}

function Expect-NoKeeperCalls {
    param([string] $Label = '')
    $calls = @(Get-KeeperCalls)
    Expect ($calls.Count -eq 0) "${Label}the keeper was touched: $($calls -join ', ')"
}

function Invoke-WithSeams {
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

# The record as earlier releases wrote it: schema 2 (beta01-beta05) also carried the declaration fields.
function Set-HoldRecord {
    param([Parameter(Mandatory)] $Fixture, [int] $Schema = 3, [hashtable] $Fields = @{})
    $record = [ordered]@{
        Schema = $Schema; Owner = 'plugin-hold'; OperationId = ('a' * 32); Operation = 'update'
        ServiceName = $script:CoworkerServiceName; KeeperTag = 'v1.0.0'; KeeperSha256 = $Fixture.Generation.KeeperSha256
        PriorStartMode = 'Auto'; PriorDelayedAutoStart = $false; PriorRunning = $true; ActivePath = $Fixture.Live
        OriginalSha256 = ('c' * 64); CandidateSha256 = ('d' * 64); Phase = 'holding'; Written = '2026-01-01T00:00:00Z'
    }
    if ($Schema -eq 2) { $record['Binding'] = 'none'; $record['DeclarationHash'] = 'none' }
    foreach ($name in $Fields.Keys) { $record[$name] = $Fields[$name] }
    $text = ConvertTo-Json -InputObject $record -Depth 4
    [IO.File]::WriteAllText((Get-CoworkerPluginHoldIntentPath), $text)
    return $text
}

function Test-HoldRecord {
    return (Test-Path -LiteralPath (Get-CoworkerPluginHoldIntentPath))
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
    $script:ManagerTestedReleasePairs = @()
    Expect (@(Get-CoworkerCreditMenuActions).Count -eq 4) 'the plugin sub-menu depends on the release pairs'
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

Check 'update: verified tag swaps the DLL, keeps the previous copy in the ledger and ends after a passing pricing check' {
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
    Expect (Test-Event 'pricing') 'the pricing check did not run'
    Expect-NoKeeperCalls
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
    Expect-NoKeeperCalls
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

# --- Release picker ---------------------------------------------------------

function New-CreditRelease {
    param([string] $Tag, [switch] $Draft, [switch] $NoChecksums)
    $names = @('credit-manager_' + $Tag.Substring(1) + '_windows_amd64.zip')
    if (-not $NoChecksums) { $names += 'checksums.txt' }
    return [pscustomobject]@{ tag_name = $Tag; draft = [bool]$Draft; assets = @($names | ForEach-Object { [pscustomobject]@{ name = $_ } }) }
}
# Nine usable releases, deliberately out of order: version order differs from text order and from list order.
function Get-CreditReleaseSet {
    return @(
        foreach ($tag in 'v1.10.2-beta02', 'v1.9.0', 'v1.10.2-beta10', 'v1.10.1', 'v1.10.2', 'v1.8.0', 'v1.10.2-beta09', 'v1.10.0', 'v1.7.0') { New-CreditRelease -Tag $tag }
        New-CreditRelease -Tag 'v2.0.0' -Draft
        New-CreditRelease -Tag 'v2.0.1' -NoChecksums
        [pscustomobject]@{ tag_name = 'nightly'; draft = $false; assets = @() }
    )
}
function Read-PickedRelease {
    param([string[]] $Answers)
    $null = New-PluginFixture
    $script:m.ReleaseList = Get-CreditReleaseSet
    Set-PluginAnswers $Answers
    return (Read-CoworkerCreditRelease)
}

Check 'the release picker lists the newest seven by version, says how many older ones exist and takes Enter as the newest' {
    $null = New-PluginFixture
    $script:m.ReleaseList = Get-CreditReleaseSet
    Set-PluginAnswers @('')
    $output = @(Read-CoworkerCreditRelease 6>&1)
    $picked = @($output | Where-Object { $_ -isnot [System.Management.Automation.InformationRecord] })[-1]
    $printed = @($output | Where-Object { $_ -is [System.Management.Automation.InformationRecord] } | ForEach-Object { "$_" })
    $listed = @($printed | ForEach-Object { if ($_ -match '\A  \[\d+\] (\S+)\z') { $Matches[1] } })
    Expect (($listed -join ',') -ceq 'v1.10.2,v1.10.2-beta10,v1.10.2-beta09,v1.10.2-beta02,v1.10.1,v1.10.0,v1.9.0') "listed $($listed -join ',')"
    Expect ([bool]($printed -match '2 older .*v1\.8\.0')) "no line about older releases: $($printed -join ' | ')"
    Expect ($picked.Version -ceq 'v1.10.2') "Enter picked $($picked.Version)"
}

Check 'the release picker takes a listed number or a typed older tag and re-asks anything else' {
    Expect ((Read-PickedRelease -Answers @('2')).Version -ceq 'v1.10.2-beta10') 'number 2 did not pick the second newest'
    Expect ((Read-PickedRelease -Answers @('v1.7.0')).Version -ceq 'v1.7.0') 'a typed older tag was not taken'
    Expect ((Read-PickedRelease -Answers @('8', 'v2.0.0', 'v1.8.0')).Version -ceq 'v1.8.0') 'an unlisted number or a draft tag was taken'
    $refused = $false
    try { $null = Read-PickedRelease -Answers @('8', '0', 'v9.9.9') }
    catch [System.OperationCanceledException] { $refused = $true }
    Expect $refused 'three wrong answers did not end the operation'
}

Check 'an unreadable or empty release list falls back to typing the tag' {
    foreach ($list in $null, @()) {
        $null = New-PluginFixture
        $script:m.ReleaseList = $list
        Set-PluginAnswers @('v1.1.0')
        Expect ((Read-CoworkerCreditRelease).Version -ceq 'v1.1.0') 'the typed tag was not taken'
    }
}

Check 'an update installs the release picked from the list' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    $expected = Set-SyntheticRelease -Root $f.Root -DllSeed 'release-v1.1.0'
    $script:m.ReleaseList = @(New-CreditRelease -Tag 'v1.1.0')
    Set-PluginAnswers @('', 'low', 'UPDATE', 'STOPPED', 'STARTED')

    $code = Invoke-PluginAction -Id 'update' -Fixture $f
    Expect ($code -eq 0) "exit code $code"
    Expect ((Get-Sha256 -Path $f.Live) -ceq $expected) 'the picked release was not installed'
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
    Expect ($script:m.LockEnters -eq 0) 'the lock was taken without approval'
}

Check 'a byte-identical release is a no-op before any consent, lock or backup' {
    $f = New-PluginFixture -LiveSeed 'same-bytes'
    [void](Set-SyntheticRelease -Root $f.Root -DllSeed 'same-bytes')
    Set-PluginAnswers @('v1.1.0', 'low')

    $code = Invoke-PluginAction -Id 'update' -Fixture $f
    Expect ($code -eq 0) "exit code $code"
    Expect (-not (Test-Prompted 'UPDATE')) 'asked for approval on a byte-identical no-op'
    Expect ($script:m.LockEnters -eq 0) 'no-op took the lock'
    Expect (-not (Test-Path -LiteralPath (Join-Path $f.Target '.backup'))) 'a backup folder was created for a no-op'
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

Check 'CPA still running at the stop recheck refuses without changing the DLL' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    $liveBefore = Get-Sha256 -Path $f.Live
    [void](Set-SyntheticRelease -Root $f.Root -DllSeed 'release-v1.1.0')
    $script:m.CpaRunning = $true
    Set-PluginAnswers @('v1.1.0', 'low', 'UPDATE', 'STOPPED')

    $code = Invoke-PluginAction -Id 'update' -Fixture $f
    Expect ($code -eq 1) "exit code $code"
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

# A refusal counts only when it carries the expected reason key, so an unrelated exception cannot pass.
function Expect-HoldRefusal {
    param([Parameter(Mandatory)] [scriptblock] $Action, [Parameter(Mandatory)] [string] $Key, [Parameter(Mandatory)] [string] $Label)
    $reasonKey = ''
    try { & $Action | Out-Null } catch { $reasonKey = [string]$_.Exception.Data['CoworkerReasonKey'] }
    Expect ($reasonKey -ceq $Key) "$Label (reason key '$reasonKey', expected '$Key')"
}
Check 'hold record: read when the app folder is a link under an unprotected ACL' {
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
        Invoke-WithSeams -Seams $seams -Body {
            [IO.File]::WriteAllText((Get-CoworkerPluginHoldIntentPath), 'synthetic record')
            Expect ((Read-CoworkerPluginHoldIntentText) -ceq 'synthetic record') 'the record was not read through the link'
        }
    }
    finally { $script:CoworkerAppRoot = $savedAppRoot }
}
Check 'hold record: a link or a directory at its path is refused on read and still counts as a record' {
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
        Expect-HoldRefusal -Action { Read-CoworkerPluginHoldIntentText } -Key 'plugin.holdIntentInvalid' -Label 'a linked hold record was read'
        Expect (Test-CoworkerPluginHoldRecord) 'a linked record is not offered for close-out'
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

# --- The keeper plays no part in plugin maintenance ---------------------------

# Each is a keeper that older releases refused or held. An absent one has no service at all.
$script:keeperShapes = [ordered]@{
    matching = { }
    older    = { $script:m.Identity.KeeperSha256 = ('1' * 64) }
    unknown  = { $script:m.Identity.PathName = '"C:\elsewhere\winsw.exe"'; $script:m.Identity.KeeperSha256 = ''; $script:m.Identity.WinSwSha256 = '' }
    stopped  = { $script:m.ServiceState = 'Stopped'; $script:m.StartMode = 'Manual' }
    absent   = { $script:m.Identity.ServiceFound = $false; $script:m.ServiceState = 'Unknown' }
}
# What older releases also refused on. The record text comes back so a test can prove it is untouched.
$script:keeperBlockers = [ordered]@{
    nothing         = { '' }
    'hold record'   = { param($Fixture) Set-HoldRecord -Fixture $Fixture }
    'open journal'  = { $script:m.Journal = [pscustomobject]@{ Operation = 'upgrade'; Status = 'in-progress' }; '' }
}

# Puts one operation in front of the fixture and returns the expected live DLL hash and the answers.
function Initialize-PluginOperation {
    param([Parameter(Mandatory)] [string] $Operation, [Parameter(Mandatory)] $Fixture)
    if ($Operation -ceq 'restore') {
        $backupDir = Join-Path $Fixture.Target '.backup'
        New-Item -ItemType Directory -Force -Path $backupDir | Out-Null
        $name = 'credit-manager-20260101-000000.dll'
        $backup = Join-Path $backupDir $name
        [IO.File]::WriteAllBytes($backup, (New-SyntheticPe -Seed 'older-copy'))
        Add-CmBackupLedgerEntry -RecordDir $Fixture.Target -BackupName $name -Sha256 (Get-Sha256 -Path $backup)
        return [pscustomobject]@{ Action = 'restore'; Sha256 = (Get-Sha256 -Path $backup); Answers = @($name, 'low', 'RESTORE', 'STOPPED') }
    }
    $sha = Set-SyntheticRelease -Root $Fixture.Root -DllSeed 'release-v1.1.0'
    $answers = @('v1.1.0', 'low', 'UPDATE', 'STOPPED')
    if ($Operation -ceq 'create') { $answers = @((Join-Path $Fixture.Target 'credit-manager.dll')) + $answers }
    return [pscustomobject]@{ Action = 'update'; Sha256 = $sha; Answers = $answers }
}

foreach ($operation in @('update', 'create', 'restore')) {
    Check "${operation}: succeeds and never touches the keeper, whatever its state, with or without an open record or journal" {
        foreach ($shape in $script:keeperShapes.Keys) {
            foreach ($blocker in $script:keeperBlockers.Keys) {
                $label = "$shape keeper, ${blocker}: "
                $f = New-PluginFixture -NoLiveDll:($operation -ceq 'create')
                & $script:keeperShapes[$shape]
                $recordText = & $script:keeperBlockers[$blocker] $f
                $run = Initialize-PluginOperation -Operation $operation -Fixture $f
                Set-PluginAnswers ($run.Answers + 'STARTED')

                $code = Invoke-PluginAction -Id $run.Action -Fixture $f
                Expect ($code -eq 0) "${label}exit code $code"
                $live = Join-Path $f.Target 'credit-manager.dll'
                Expect ((Get-Sha256 -Path $live) -ceq $run.Sha256) "${label}the DLL was not changed"
                Expect ($script:m.Answers.Count -eq 0 -and (Test-Event 'pricing')) "${label}the flow did not end at the pricing check"
                Expect-NoKeeperCalls -Label $label
                if ($recordText) { Expect ([IO.File]::ReadAllText((Get-CoworkerPluginHoldIntentPath)) -ceq $recordText) "${label}the hold record changed" }
                else { Expect (-not (Test-HoldRecord)) "${label}a hold record was written" }
            }
        }
    }

    Check "${operation}: a failed, canceled or unreachable pricing check exits 3, says how to go back and never touches the keeper" {
        foreach ($case in @('failed', 'canceled', 'unreachable')) {
            $f = New-PluginFixture -NoLiveDll:($operation -ceq 'create')
            $run = Initialize-PluginOperation -Operation $operation -Fixture $f
            $last = 'STARTED'
            if ($case -ceq 'failed') { $script:m.PricingResponse = New-PricingResponse -Empty }
            if ($case -ceq 'canceled') { $last = 'c' }
            Set-PluginAnswers ($run.Answers + $last)

            $seams = @{}
            if ($case -ceq 'unreachable') { $seams['Invoke-CreditManagerPricingRequest'] = { throw 'connection refused (synthetic)' } }
            $script:actionCode = $null
            $output = @(Invoke-WithSeams -Seams $seams -Body { $script:actionCode = Invoke-PluginAction -Id $run.Action -Fixture $f } *>&1) | Out-String
            Expect ($script:actionCode -eq 3) "${case}: exit code $script:actionCode"
            $live = Join-Path $f.Target 'credit-manager.dll'
            Expect ((Get-Sha256 -Path $live) -ceq $run.Sha256) "${case}: the DLL change did not stand"
            Expect ($output.Contains('The plugin DLL was changed; Coworker was not touched.')) "${case}: the outcome was not stated"
            switch ($operation) {
                'update' {
                    $backup = @(Get-ChildItem -LiteralPath (Join-Path $f.Target '.backup') -Filter 'credit-manager-*.dll')
                    Expect ($output.Contains("pick $($backup[0].Name).")) "${case}: the backup to restore was not named"
                }
                'create' { Expect ($output.Contains('delete ') -and $output.Contains($live)) "${case}: the new file to delete was not named" }
                'restore' { Expect ($output.Contains('kept no copy of the DLL it replaced')) "${case}: a backup was promised that does not exist" }
            }
            Expect-NoKeeperCalls -Label "${case}: "
        }
    }
}

Check 'resolve: an attempt is resolved with an open hold record and journal, and the keeper is not touched' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    $recordText = Set-HoldRecord -Fixture $f -Fields @{ ActivePath = 'C:\gone\credit-manager.dll' }
    $script:m.Journal = [pscustomobject]@{ Operation = 'upgrade'; Status = 'in-progress' }
    $recordPath = Join-Path $f.Target 'credit-manager.swap-record.txt'
    Write-CmSwapRecord -Path (Get-CmAttemptRecordPath -RecordPath $recordPath) -Operation 'swap' -ActivePath $f.Live `
        -OriginalSha256 (Get-Sha256 -Path $f.Live) -CandidateSha256 ('c' * 64) -BackupPath '(none)' | Out-Null
    Set-PluginAnswers @('RESOLVE')

    $code = Invoke-PluginAction -Id 'resolve' -Fixture $f
    Expect ($code -eq 0) "exit code $code"
    Expect (-not (Test-Path -LiteralPath (Get-CmAttemptRecordPath -RecordPath $recordPath))) 'attempt file was not cleared'
    Expect ([IO.File]::ReadAllText((Get-CoworkerPluginHoldIntentPath)) -ceq $recordText) 'the hold record changed'
    Expect-NoKeeperCalls
}

Check 'a replace failure leaves the attempt visible for resolution and never touches the keeper' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    $liveBefore = Get-Sha256 -Path $f.Live
    [void](Set-SyntheticRelease -Root $f.Root -DllSeed 'release-v1.1.0')
    $script:m.ReplaceFails = $true
    Set-PluginAnswers @('v1.1.0', 'low', 'UPDATE', 'STOPPED')

    $code = Invoke-PluginAction -Id 'update' -Fixture $f
    Expect ($code -eq 2) "exit code $code"
    Expect ((Get-Sha256 -Path $f.Live) -ceq $liveBefore) 'DLL changed despite a failed replace'
    Expect (-not (Test-Prompted 'STARTED')) 'asked to start CPA after a failed swap'
    Expect (Test-Path -LiteralPath (Get-CmAttemptRecordPath -RecordPath (Join-Path $f.Target 'credit-manager.swap-record.txt')) -PathType Leaf) 'interrupted attempt not left for resolution'
    Expect-NoKeeperCalls
}

Check 'the plugin menu exits cleanly on back and refuses invalid choices without any operation' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    Set-PluginAnswers @('3')
    $code = Invoke-CoworkerCreditMaintenanceMenu -Generation $f.Generation -Layout $f.Layout
    Expect ($code -eq 0) "back exit code $code"

    Set-PluginAnswers @('9', '9', '9')
    $code = Invoke-CoworkerCreditMaintenanceMenu -Generation $f.Generation -Layout $f.Layout
    Expect ($code -eq 0) "invalid-choice exit code $code"
    Expect (-not (Test-Prompted 'UPDATE') -and $script:m.LockEnters -eq 0) 'an invalid menu choice ran an operation'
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

# --- Close-out of a hold record left by an older release ----------------------

Check 'an open hold record blocks Keeper operations before any prompt and points to its close-out' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    $recordText = Set-HoldRecord -Fixture $f
    Set-PluginAnswers @()
    foreach ($id in @('install', 'remove', 'upgrade', 'recover', 'adopt')) {
        $script:actionCode = $null
        $output = @(& { $script:actionCode = Invoke-CoworkerMenuAction -Id $id -Package ([pscustomobject]@{}) -Generation $f.Generation -Layout $f.Layout } *>&1) | Out-String
        Expect ($script:actionCode -eq 1) "$id exit code $script:actionCode"
        Expect ($output.Contains('Close out a Coworker hold left by an older release')) "$id did not point to the close-out: $output"
    }
    Expect ($script:m.Prompts.Count -eq 0) 'a blocked operation prompted'
    Expect ([IO.File]::ReadAllText((Get-CoworkerPluginHoldIntentPath)) -ceq $recordText) 'a blocked operation changed the record'
}

# Each case is a state an older release can leave behind, with what the close-out has to do to it.
$script:closeOutCases = [ordered]@{
    'schema 3, running and Disabled'                  = @{ Schema = 3; State = 'Running'; Mode = 'Disabled'; Fields = @{}; Expect = @('keeper:startmode:auto') }
    'schema 2, stopped and Disabled, delayed start'   = @{ Schema = 2; State = 'Stopped'; Mode = 'Disabled'; Fields = @{ PriorDelayedAutoStart = $true }; Expect = @('keeper:startmode:delayed-auto', 'keeper:start:CPAUsageKeeperCoworker') }
    'manual start type, stopped and Disabled'         = @{ Schema = 3; State = 'Stopped'; Mode = 'Disabled'; Fields = @{ PriorStartMode = 'Manual' }; Expect = @('keeper:startmode:demand', 'keeper:start:CPAUsageKeeperCoworker') }
    'start type already set by hand, still stopped'   = @{ Schema = 3; State = 'Stopped'; Mode = 'Manual'; Fields = @{}; Expect = @('keeper:start:CPAUsageKeeperCoworker') }
    'already running again'                           = @{ Schema = 3; State = 'Running'; Mode = 'Auto'; Fields = @{ Phase = 'resuming' }; Expect = @() }
    'DLL changed or gone since'                       = @{ Schema = 3; State = 'Running'; Mode = 'Disabled'; Fields = @{ ActivePath = 'C:\gone\credit-manager.dll' }; Expect = @('keeper:startmode:auto') }
    'record several releases old'                     = @{ Schema = 2; State = 'Stopped'; Mode = 'Disabled'; Fields = @{ KeeperTag = 'v0.0.1' }; Package = ('9' * 64); Expect = @('keeper:startmode:auto', 'keeper:start:CPAUsageKeeperCoworker') }
    'keeper replaced by this package since'           = @{ Schema = 3; State = 'Running'; Mode = 'Disabled'; Fields = @{ KeeperSha256 = ('1' * 64) }; Expect = @('keeper:startmode:auto') }
}

foreach ($caseName in $script:closeOutCases.Keys) {
    Check "close-out: $caseName" {
        $case = $script:closeOutCases[$caseName]
        $f = New-PluginFixture -LiveSeed 'live-original'
        [void](Set-HoldRecord -Fixture $f -Schema $case.Schema -Fields $case.Fields)
        if ($case.ContainsKey('Package')) { $f.Generation.KeeperSha256 = $case.Package }
        $script:m.ServiceState = $case.State
        $script:m.StartMode = $case.Mode
        $script:m.CpaRunning = $true
        Set-PluginAnswers @('RESUME')

        $code = Invoke-PluginAction -Id 'recover-hold' -Fixture $f
        Expect ($code -eq 0) "exit code $code"
        $writes = @(Get-KeeperCalls | Where-Object { $_ -like 'keeper:start*' -and $_ -cne 'keeper:startfacts' })
        Expect (($writes -join ',') -ceq ($case.Expect -join ',')) "service writes: $($writes -join ', ')"
        Expect ($script:m.ServiceState -ceq 'Running' -and $script:m.StartMode -cne 'Disabled') "service left $($script:m.ServiceState), $($script:m.StartMode)"
        Expect (-not (Test-HoldRecord)) 'the record was not deleted'
        Expect (-not (Test-Event 'secret') -and -not (Test-Event 'pricing') -and -not (Test-Event 'cpa-list')) "CPA was consulted: $($script:m.Events -join ', ')"
    }
}

$script:refusedCases = [ordered]@{
    'a foreign service path'       = { $script:m.Identity.PathName = '"C:\elsewhere\winsw.exe"' }
    'a foreign service account'    = { $script:m.Identity.StartName = 'LocalSystem' }
    'another WinSW'                = { $script:m.Identity.WinSwSha256 = ('2' * 64) }
    'an unknown keeper hash'       = { $script:m.Identity.KeeperSha256 = ('3' * 64) }
    'a missing keeper program'     = { $script:m.Identity.KeeperSha256 = '' }
    'no service'                   = { $script:m.Identity.ServiceFound = $false }
    'a record for another service' = { param($Fixture) [void](Set-HoldRecord -Fixture $Fixture -Fields @{ ServiceName = 'SomeOtherService' }) }
    'a damaged record'             = { [IO.File]::WriteAllText((Get-CoworkerPluginHoldIntentPath), '{ not json') }
    'an unknown schema'            = { param($Fixture) [void](Set-HoldRecord -Fixture $Fixture -Schema 4) }
    'a record another tool owns'   = { param($Fixture) [void](Set-HoldRecord -Fixture $Fixture -Fields @{ Owner = 'someone' }) }
    'a Disabled prior start type'  = { param($Fixture) [void](Set-HoldRecord -Fixture $Fixture -Fields @{ PriorStartMode = 'Disabled' }) }
    'a malformed keeper hash'      = { param($Fixture) [void](Set-HoldRecord -Fixture $Fixture -Fields @{ KeeperSha256 = 'abc' }) }
    'no delayed-start flag'        = { param($Fixture) [void](Set-HoldRecord -Fixture $Fixture -Fields @{ PriorDelayedAutoStart = $null }) }
    'an open Keeper journal'       = { $script:m.Journal = [pscustomobject]@{ Operation = 'upgrade'; Status = 'in-progress' } }
    'an unreadable Keeper journal' = { $script:m.Journal = 'Journal is empty or malformed. (synthetic)' }
}

Check 'close-out refuses a foreign service, keeper, record or interrupted operation and prints the manual steps' {
    foreach ($case in $script:refusedCases.Keys) {
        $f = New-PluginFixture -LiveSeed 'live-original'
        [void](Set-HoldRecord -Fixture $f)
        & $script:refusedCases[$case] $f
        $before = [IO.File]::ReadAllText((Get-CoworkerPluginHoldIntentPath))
        $script:m.ServiceState = 'Stopped'
        $script:m.StartMode = 'Disabled'
        Set-PluginAnswers @()

        $script:actionCode = $null
        $output = @(& { $script:actionCode = Invoke-PluginAction -Id 'recover-hold' -Fixture $f } *>&1) | Out-String
        Expect ($script:actionCode -eq 1) "${case}: exit code $script:actionCode"
        Expect ($script:m.Prompts.Count -eq 0) "${case}: prompted"
        Expect ($output.Contains('By hand:') -and $output.Contains((Get-CoworkerPluginHoldIntentPath))) "${case}: no manual steps: $output"
        if ($case -like '*journal') {
            Expect ($output.Contains('do not start the service yourself') -and $output.Contains((Get-CoworkerText -Key 'menu.recover'))) "${case}: the steps do not lead to journal recovery"
        }
        Expect ($script:m.StartMode -ceq 'Disabled' -and $script:m.ServiceState -ceq 'Stopped') "${case}: the service was changed"
        Expect ([IO.File]::ReadAllText((Get-CoworkerPluginHoldIntentPath)) -ceq $before) "${case}: the record changed"
    }
}

Check 'close-out manual steps name the service and the recorded start type' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    [void](Set-HoldRecord -Fixture $f -Fields @{ PriorDelayedAutoStart = $true })
    $script:m.Identity.KeeperSha256 = ('3' * 64)
    $output = @(Invoke-PluginAction -Id 'recover-hold' -Fixture $f *>&1) | Out-String
    Expect ($output.Contains('set CPAUsageKeeperCoworker in services.msc to start type Automatic (Delayed Start)')) "steps: $output"
}

Check 'close-out: a canceled RESUME changes nothing' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    $recordText = Set-HoldRecord -Fixture $f
    $script:m.StartMode = 'Disabled'
    Set-PluginAnswers @('c')

    $code = Invoke-PluginAction -Id 'recover-hold' -Fixture $f
    Expect ($code -eq 0) "exit code $code"
    Expect ($script:m.StartMode -ceq 'Disabled' -and $script:m.LockEnters -eq 0) 'the service or lock was touched without approval'
    Expect ([IO.File]::ReadAllText((Get-CoworkerPluginHoldIntentPath)) -ceq $recordText) 'the record changed'
}

Check 'close-out: a record, journal or service that changes during the approval is refused under the lock' {
    foreach ($case in @('record', 'journal', 'service')) {
        $f = New-PluginFixture -LiveSeed 'live-original'
        [void](Set-HoldRecord -Fixture $f)
        $script:m.StartMode = 'Disabled'
        $script:m.OnLock = {
            switch ($case) {
                'record'  { [void](Set-HoldRecord -Fixture $f -Fields @{ PriorStartMode = 'Manual' }) }
                'journal' { $script:m.Journal = [pscustomobject]@{ Operation = 'upgrade' } }
                'service' { $script:m.Identity.PathName = '"C:\elsewhere\winsw.exe"' }
            }
        }
        Set-PluginAnswers @('RESUME')

        $code = Invoke-PluginAction -Id 'recover-hold' -Fixture $f
        Expect ($code -eq 1) "${case}: exit code $code"
        Expect ($script:m.StartMode -ceq 'Disabled' -and (Test-HoldRecord)) "${case}: the service was changed or the record deleted"
        Expect ($script:m.LockDepth -eq 0) "${case}: the lock was left held"
    }
}

Check 'close-out: a step that fails or does not read back keeps the record and prints the manual steps' {
    foreach ($case in @('StartFails', 'StartIgnored', 'StartModeIgnored')) {
        $f = New-PluginFixture -LiveSeed 'live-original'
        [void](Set-HoldRecord -Fixture $f)
        $script:m.ServiceState = 'Stopped'
        $script:m.StartMode = 'Disabled'
        $script:m[$case] = $true
        Set-PluginAnswers @('RESUME')

        $script:actionCode = $null
        $output = @(& { $script:actionCode = Invoke-PluginAction -Id 'recover-hold' -Fixture $f } *>&1) | Out-String
        Expect ($script:actionCode -eq 2) "${case}: exit code $script:actionCode"
        Expect (Test-HoldRecord) "${case}: the record was deleted"
        Expect ($output.Contains('By hand:')) "${case}: no manual steps"
    }
}

Check 'close-out: offered first in the plugin menu only while a record exists, and nothing to do without one' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    Expect (-not (@(Get-CoworkerCreditMenuActions | ForEach-Object Id) -contains 'recover-hold')) 'offered without a record'
    Set-PluginAnswers @()
    Expect ((Invoke-PluginAction -Id 'recover-hold' -Fixture $f) -eq 0) 'no record did not end cleanly'
    Expect-NoKeeperCalls

    [void](Set-HoldRecord -Fixture $f)
    $script:m.StartMode = 'Disabled'
    Set-PluginAnswers @('0', 'RESUME')
    $code = Invoke-CoworkerCreditMaintenanceMenu -Generation $f.Generation -Layout $f.Layout
    Expect ($code -eq 0 -and -not (Test-HoldRecord)) "the menu did not close the record (exit code $code)"
}

# The service adapters themselves, with only the Windows commands under them replaced.
Check 'close-out: the real service adapters read, restore and verify the service' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    $savedName = $script:CoworkerServiceName
    $script:CoworkerServiceName = 'CpaCoworkerAbsent-' + [guid]::NewGuid().ToString('N')
    try {
        $f.Layout.ServiceName = $script:CoworkerServiceName
        $winsw = Join-Path $f.Layout.AppRoot $script:ManagerInstalledWinSwName
        [IO.File]::WriteAllText($winsw, 'synthetic WinSW binary')
        $keeper = Join-Path $f.Layout.AppRoot $script:ManagerKeeperBinaryName
        [IO.File]::WriteAllText($keeper, 'synthetic keeper')
        $f.Generation.KeeperSha256 = Get-Sha256 -Path $keeper
        [void](Set-HoldRecord -Fixture $f -Fields @{ PriorDelayedAutoStart = $true })

        $script:fake = @{ StartMode = 'Disabled'; Delayed = $false; State = 'Stopped' }
        $seams = @{
            'sc.exe'          = {
                $script:m.Events.Add('keeper:sc ' + ($args -join ' '))
                if ($args -contains 'delayed-auto') { $script:fake.StartMode = 'Auto'; $script:fake.Delayed = $true }
                $global:LASTEXITCODE = 0
            }
            'Get-CimInstance' = {
                param([string] $ClassName, [string] $Filter)
                if ($Filter -cne "Name='$($script:CoworkerServiceName)'") { throw "unexpected query $Filter" }
                [pscustomobject]@{
                    PathName = ('"' + (Join-Path $script:CoworkerAppRoot $script:ManagerInstalledWinSwName) + '"')
                    StartName = $script:CoworkerServiceIdentity; StartMode = $script:fake.StartMode; DelayedAutoStart = $script:fake.Delayed
                }
            }
            'Get-Service'     = { param([string] $Name) [pscustomobject]@{ Status = $script:fake.State } }
            'Start-Service'   = { [CmdletBinding()] param([string] $Name) $script:fake.State = 'Running'; $script:m.Events.Add("keeper:start:$Name") }
        }
        foreach ($name in $script:realAdapters.Keys) { $seams[$name] = $script:realAdapters[$name] }
        Set-PluginAnswers @('RESUME')

        $script:actionCode = $null
        Invoke-WithSeams -Seams $seams -Body { $script:actionCode = Invoke-PluginAction -Id 'recover-hold' -Fixture $f }
        Expect ($script:actionCode -eq 0) "exit code $script:actionCode"
        $calls = (Get-KeeperCalls) -join ';'
        Expect ($calls -ceq "keeper:sc config $($script:CoworkerServiceName) start= delayed-auto;keeper:start:$($script:CoworkerServiceName)") "calls: $calls"
        Expect (-not (Test-HoldRecord)) 'the record was not deleted'
    }
    finally { $script:CoworkerServiceName = $savedName }
}

foreach ($root in $script:tempRoots) {
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}
Check 'a Persian digit or an overflowing number in the plugin menu is refused and re-asked, never a crash' {
    $f = New-PluginFixture -LiveSeed 'live-original'
    Set-PluginAnswers @('99999999999', [string][char]0x06F1, '3')
    $code = Invoke-CoworkerCreditMaintenanceMenu -Generation $f.Generation -Layout $f.Layout
    Expect ($code -eq 0) "exit code $code"
    Expect ($script:m.Answers.Count -eq 0 -and $script:m.LockEnters -eq 0) 'the invalid numbers were not re-asked cleanly'
}

Check 'a required prompt re-asks an empty answer and accepts a quoted path' {
    [void](New-PluginFixture -LiveSeed 'live-original')
    Set-PluginAnswers @('', '"C:\drop\keeper.zip"')
    Expect ((Read-CoworkerRequiredLine -Prompt 'path') -ceq 'C:\drop\keeper.zip') 'quoted path was not accepted'
    Expect ($script:m.Answers.Count -eq 0) 'answers left unused'
}

Write-Host ''
Write-Host "$script:passed passed, $script:failed failed"
if ($script:failed -gt 0) { exit 1 }
