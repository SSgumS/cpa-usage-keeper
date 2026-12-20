<#
.SYNOPSIS
    Offline tests for the guided maintenance operations (remove, upgrade, rollback and
    interrupted recovery) in Manage-CoworkerKeeper.ps1.

    Real code runs for menu gating, the operator prompts, trust (Test-CoworkerInstalledKeeperTrust),
    the launcher's source checks (checksum row, ZIP layout, pins, staging extraction) and the
    package proof. Host boundaries are mocked: service and SCM facts, the journal, the operation
    lock, the nested Upgrade/Rollback/Uninstall calls, the verification gate and readiness, the
    listener probe and the staging root. Synthetic ZIPs carry only text placeholders; nothing runs.
    The release list stays empty in the real controller; synthetic pairs are injected here only.

.EXAMPLE
    pwsh -NoProfile -NonInteractive -File deploy/coworker/windows/tests/Test-CoworkerMaintenance.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$windowsDir = Split-Path -Parent $PSScriptRoot
$launcherPath = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..\..\scripts\Start-CoworkerDeployment.ps1'))
. $launcherPath
. (Join-Path $windowsDir 'Manage-CoworkerKeeper.ps1')
$script:CoworkerActiveLanguage = 'en'

# The plugin hold record sits under the app root on the system drive. Point it at a temp folder so the
# menu gate never reads that drive; this suite never creates a hold record.
$script:holdRecordRoot = Join-Path ([IO.Path]::GetTempPath()) ('coworker-maintenance-hold-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $script:holdRecordRoot | Out-Null
function Get-CoworkerPluginHoldIntentPath { return (Join-Path $script:holdRecordRoot 'plugin-hold-intent.json') }

$script:failed = 0
$script:passed = 0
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
function Expect-Throw {
    param([scriptblock] $Body, [string] $Pattern)
    $threw = $false
    try { & $Body | Out-Null } catch {
        $threw = $true
        if ($Pattern -and $_.Exception.Message -notmatch $Pattern) {
            throw "threw '$($_.Exception.Message)' but expected pattern '$Pattern'"
        }
    }
    if (-not $threw) { throw "expected a throw matching '$Pattern'" }
}
function Get-ActionById {
    param([object[]] $Actions, [string] $Id)
    return @($Actions | Where-Object { $_.Id -ceq $Id })[0]
}

$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ("coworker-maintenance-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tempRoot | Out-Null

# The trust comparison pins WinSW. Synthetic releases ship placeholder WinSW bytes, so the
# controller's pin is set to that placeholder for this run only.
$script:winswContent = 'synthetic WinSW binary'
$script:winswSha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($script:winswContent))).ToLowerInvariant()
$script:WinSWSha256 = $script:winswSha256

$docNames = @('configuration.md', 'configuration.zh.md', 'development.md', 'development.zh.md',
    'oidc.md', 'oidc.zh.md', 'upgrading.md', 'upgrading.zh.md')
$installedScripts = @(
    'CoworkerKeeper.Common.ps1', 'Install-CoworkerKeeper.ps1', 'Register-CoworkerKeeperService.ps1',
    'Rollback-CoworkerKeeper.ps1', 'Test-CoworkerKeeperDeployment.ps1', 'Test-CreditManagerPricingGate.ps1',
    'Uninstall-CoworkerKeeper.ps1', 'Update-CreditManagerDll.ps1', 'Upgrade-CoworkerKeeper.ps1')

function New-SyntheticEntries {
    param([string] $KeeperContent, [string] $CommonContent, [switch] $Legacy)
    $entries = [Collections.Generic.List[object]]::new()
    $entries.Add([pscustomobject]@{ Name = 'cpa-usage-keeper.exe'; Content = $KeeperContent })
    $entries.Add([pscustomobject]@{ Name = '.env.example'; Content = 'SYNTHETIC=1' })
    $entries.Add([pscustomobject]@{ Name = 'README.md'; Content = 'synthetic readme' })
    $entries.Add([pscustomobject]@{ Name = 'README.zh.md'; Content = 'synthetic readme zh' })
    $entries.Add([pscustomobject]@{ Name = 'LICENSE'; Content = 'synthetic license' })
    $entries.Add([pscustomobject]@{ Name = 'data/'; Content = $null })
    $entries.Add([pscustomobject]@{ Name = 'docs/'; Content = $null })
    foreach ($docName in $docNames) { $entries.Add([pscustomobject]@{ Name = "docs/$docName"; Content = "synthetic $docName" }) }
    $entries.Add([pscustomobject]@{ Name = 'coworker-deploy/'; Content = $null })
    foreach ($scriptName in $installedScripts) {
        $content = if ($scriptName -eq 'CoworkerKeeper.Common.ps1') { $CommonContent } else { "synthetic $scriptName" }
        $entries.Add([pscustomobject]@{ Name = "coworker-deploy/$scriptName"; Content = $content })
    }
    $entries.Add([pscustomobject]@{ Name = 'coworker-deploy/README.md'; Content = 'synthetic bundle readme' })
    $entries.Add([pscustomobject]@{ Name = 'coworker-deploy/coworker-deploy-parser.exe'; Content = 'synthetic parser' })
    $entries.Add([pscustomobject]@{ Name = 'coworker-deploy/WinSW-x64.exe'; Content = $script:winswContent })
    $entries.Add([pscustomobject]@{ Name = 'coworker-deploy/WinSW-LICENSE.txt'; Content = 'synthetic winsw license' })
    if (-not $Legacy) { $entries.Add([pscustomobject]@{ Name = 'coworker-deploy/Manage-CoworkerKeeper.ps1'; Content = 'synthetic manager' }) }
    return $entries.ToArray()
}

# Writes one release ZIP with its single trusted checksum row. Returns the release facts the
# launcher checks will recompute, so tests can assert the real evidence matches.
function New-SyntheticRelease {
    param([string] $Tag, [string] $KeeperContent, [switch] $Legacy)
    $top = Get-CoworkerTopDirectoryName -Tag $Tag
    $zipName = "$top.zip"
    $zipDir = Join-Path $tempRoot ("release-" + $Tag + $(if ($Legacy) { '-legacy' } else { '-current' }) + '-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Path $zipDir -Force | Out-Null
    $zipPath = Join-Path $zipDir $zipName
    $commonContent = (@(
            '# synthetic pins'
            "`$script:KeeperVersion = '$Tag'"
            "`$script:WinSWVersion = 'v3.0.0-alpha.11'"
            "`$script:WinSWFileName = 'WinSW-x64.exe'"
            "`$script:WinSWSha256 = '$script:winswSha256'"
        ) -join "`n") + "`n"
    $entries = New-SyntheticEntries -KeeperContent $KeeperContent -CommonContent $commonContent -Legacy:$Legacy
    $archive = [IO.Compression.ZipFile]::Open($zipPath, [IO.Compression.ZipArchiveMode]::Create)
    try {
        $topEntry = $archive.CreateEntry("$top/")
        $topEntry.Open().Dispose()
        foreach ($entry in $entries) {
            $created = $archive.CreateEntry("$top/$($entry.Name)")
            if ($null -ne $entry.Content) {
                $stream = $created.Open()
                try {
                    $bytes = [Text.Encoding]::UTF8.GetBytes([string]$entry.Content)
                    $stream.Write($bytes, 0, $bytes.Length)
                }
                finally { $stream.Dispose() }
            }
        }
    }
    finally { $archive.Dispose() }
    $sha256 = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash.ToLowerInvariant()
    $checksumPath = Join-Path $zipDir 'SHA256SUMS.txt'
    [IO.File]::WriteAllText($checksumPath, "$sha256  $zipName`n")
    return [pscustomobject]@{
        Tag          = $Tag
        Top          = $top
        ZipPath      = $zipPath
        ChecksumPath = $checksumPath
        Sha256       = $sha256
        KeeperSha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($KeeperContent))).ToLowerInvariant()
    }
}

# Extracts a release the way the launcher does, returning the verified package object the
# controller receives. Only the current release carries Manage-CoworkerKeeper.ps1.
function New-VerifiedTestPackage {
    param($Release)
    $stage = Join-Path $tempRoot ("stage-" + $Release.Tag + "-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Path $stage | Out-Null
    $zipInStage = Join-Path $stage (Split-Path -Leaf $Release.ZipPath)
    Copy-Item -LiteralPath $Release.ZipPath -Destination $zipInStage
    $extract = Join-Path $stage 'extracted'
    Expand-CoworkerVerifiedArchive -ZipPath $zipInStage -Destination $extract | Out-Null
    $packageRoot = Join-Path $extract $Release.Top
    $evidence = Get-CoworkerPackageEvidence -PackageRoot $packageRoot -Tag $Release.Tag
    return [pscustomobject]@{
        Tag = $Release.Tag; Sha256 = $Release.Sha256; SourcePath = $Release.ZipPath; ZipPath = $zipInStage
        StagingDirectory = $stage; Root = $packageRoot; BundleDir = (Join-Path $packageRoot 'coworker-deploy')
        Generation = [string]$evidence.Generation; Inventory = $evidence.Inventory; Language = 'en'
    }
}

function New-MaintenanceLayout {
    param([string] $Root)
    return [pscustomobject]@{
        AppRoot          = (Join-Path $Root 'app')
        ConfigRoot       = (Join-Path $Root 'cfg')
        IncumbentAppRoot = (Join-Path $Root 'incumbent')
        IncumbentEnvPath = (Join-Path (Join-Path $Root 'incumbent') '.env')
        ServiceName      = 'CPAUsageKeeperCoworker'
        FirewallRuleName = 'CPAUsageKeeperCoworker-TCP8319'
        Port             = 8319
    }
}

function New-UninstallOutcomeFixture {
    param([hashtable] $Overrides = @{})
    $values = [ordered]@{
        Schema = 1; Outcome = 'Removed'; ServiceState = 'Absent'; FirewallState = 'Removed'
        AclUnresolved = @(); ManagedFilesRemaining = @(); VersionsState = 'Removed'
        CredentialsPath = (Join-Path $tempRoot 'app/.env'); CredentialsRetained = $false
        ConfigRootState = 'Retained'; AppRootState = 'Absent'; AppRootRemaining = @()
        PluginFilesRemaining = @(); PurgeRequested = $false
    }
    foreach ($key in $Overrides.Keys) { $values[$key] = $Overrides[$key] }
    return [pscustomobject]$values
}

function New-MainHealthFixture {
    param([bool] $Ok = $true, [string] $Detail = 'HTTP 200')
    return [pscustomobject]@{ Ok = $Ok; Detail = $Detail }
}

function New-MaintenanceStatus {
    param([hashtable] $Overrides = @{})
    $values = @{
        ServiceState = 'Present'; ServiceRunning = $false; AppInstalled = $true; JournalState = 'None'
        JournalOperation = ''; ReceiptState = 'None'; ScopeState = 'Persisted'; ScopeCanonical = '192.168.10.20'
        IncumbentEnvPresent = $true; RetainedNames = @('app.env'); TrustState = 'Trusted'; TrustReasonKey = 'trust.ok'
        AdoptionCandidate = $null
    }
    foreach ($key in $Overrides.Keys) { $values[$key] = $Overrides[$key] }
    $status = [pscustomobject]$values
    $status | Add-Member -NotePropertyName State -NotePropertyValue (Get-CoworkerManagerState -Status $status) -Force
    return $status
}

# Host boundaries. $script:mock.Identity, when set, drives the real trust decision; otherwise a
# fixed status fixture is returned (used by the removal checks).
$script:mock = $null
function Reset-MaintenanceMocks {
    $script:mock = @{
        Status = $null; AfterStatus = $null; OnLock = $null; InstallAction = $null
        Identity = $null; Running = $true; Journal = $null; StartFacts = [pscustomobject]@{ StartMode = 'Auto'; DelayedAutoStart = $false }
        StagingRoot = (Join-Path $tempRoot ("staging-" + [guid]::NewGuid().ToString('N').Substring(0, 8)))
        VerifyResults = [System.Collections.Generic.Queue[bool]]::new()
        InstalledPackages = [System.Collections.Generic.Queue[object]]::new()
        Events = [System.Collections.Generic.List[string]]::new()
        ProbeResults = [System.Collections.Generic.Queue[object]]::new()
        Secret = [Security.SecureString]::new(); HoldState = 'Stopped'; HoldStartMode = 'Disabled'; AppRoot = ''
        Answers = [System.Collections.Generic.Queue[string]]::new()
        Prompts = [System.Collections.Generic.List[string]]::new()
        InstallCalls = [System.Collections.Generic.List[object]]::new()
        VerifyCalls = [System.Collections.Generic.List[object]]::new()
        LockEnters = 0; LockDepth = 0; PortListening = $false
        UninstallOutcome = (New-UninstallOutcomeFixture); MainHealth = (New-MainHealthFixture)
    }
    New-Item -ItemType Directory -Path $script:mock.StagingRoot -Force | Out-Null
}
function Get-CoworkerManagerStatus {
    param($Layout, $Generation)
    if ($null -eq $script:mock.Identity) { return $script:mock.Status }
    $identity = $script:mock.Identity
    $trust = Test-CoworkerInstalledKeeperTrust -Identity $identity -Generation $Generation -Layout $Layout
    $journal = $script:mock.Journal
    $status = [pscustomobject]@{
        ServiceState = if ($identity.ServiceFound) { 'Present' } else { 'Absent' }
        ServiceRunning = [bool]$script:mock.Running
        AppInstalled = (-not [string]::IsNullOrEmpty($identity.KeeperSha256))
        JournalState = if ($null -eq $journal) { 'None' } else { 'Present' }
        JournalOperation = if ($null -eq $journal) { '' } else { [string]$journal.Operation }
        ReceiptState = 'None'; ScopeState = 'Persisted'; ScopeCanonical = '192.168.10.20'
        IncumbentEnvPresent = $true; RetainedNames = @('app.env')
        TrustState = if ($trust.Trusted) { 'Trusted' } else { 'Untrusted' }
        TrustReasonKey = $trust.ReasonKey; AdoptionCandidate = $null
    }
    $status | Add-Member -NotePropertyName State -NotePropertyValue (Get-CoworkerManagerState -Status $status) -Force
    return $status
}
function Get-CoworkerJournal { param([string] $Path) return $script:mock.Journal }
function Get-CoworkerMaintenanceStagingRoot { return $script:mock.StagingRoot }
function Get-CoworkerServiceStartFacts { param([string] $ServiceName) return $script:mock.StartFacts }
function Test-CoworkerServicePresence {
    if ($null -ne $script:mock.Identity) { return $(if ($script:mock.Identity.ServiceFound) { 'Present' } else { 'Absent' }) }
    return 'Absent'
}
function Enter-CoworkerOperationLock {
    $script:mock.LockEnters++
    $script:mock.Events.Add('lock')
    $script:mock.LockDepth++
    if ($null -ne $script:mock.OnLock) { & $script:mock.OnLock }
}
function Exit-CoworkerOperationLock { $script:mock.LockDepth-- }
function Assert-CoworkerInteractiveConsole { return $true }
function Read-CoworkerLine {
    param([string] $Prompt)
    $script:mock.Prompts.Add($Prompt)
    $script:mock.Events.Add("prompt:$Prompt")
    if ($script:mock.Answers.Count -eq 0) { throw "no scripted answer for prompt '$Prompt'" }
    return $script:mock.Answers.Dequeue()
}
function Invoke-CoworkerInstallScript {
    param([string] $ScriptPath, [hashtable] $Arguments, [AllowEmptyCollection()] [string[]] $Secrets = @())
    $script:mock.InstallCalls.Add([pscustomobject]@{ ScriptPath = $ScriptPath; Arguments = $Arguments })
    $script:mock.Events.Add("install:$(Split-Path -Leaf $ScriptPath)")
    & $script:mock.InstallAction $Arguments
    return , @()
}
function Invoke-CoworkerUninstallScript {
    param([string] $ScriptPath, [hashtable] $Arguments)
    $script:mock.InstallCalls.Add([pscustomobject]@{ ScriptPath = $ScriptPath; Arguments = $Arguments })
    & $script:mock.InstallAction $Arguments
    return [pscustomobject]@{ Outcome = $script:mock.UninstallOutcome; Lines = @() }
}
function Get-CoworkerMainHealthCheck { param($Layout, $Generation) return $script:mock.MainHealth }
function Invoke-CoworkerVerificationRun {
    param($Package, $Generation, $Layout, [string] $Model, [int] $ReadinessTimeoutSeconds = 90, $GateGeneration = $null)
    $gateBundle = if ($null -ne $GateGeneration) { $GateGeneration.BundleDir } else { $Generation.BundleDir }
    $script:mock.VerifyCalls.Add([pscustomobject]@{ Tag = [string]$Generation.Tag; GateBundle = [string]$gateBundle })
    $passed = if ($script:mock.VerifyResults.Count -gt 0) { $script:mock.VerifyResults.Dequeue() } else { $true }
    return [pscustomobject]@{ Passed = $passed; Trusted = $true }
}
function Test-CoworkerPortListener { param([int] $Port) return [bool]$script:mock.PortListening }
function Assert-Pwsh7 { return $true }
function Read-CoworkerSecret {
    param([string] $Prompt)
    $script:mock.Events.Add('secret')
    return $script:mock.Secret
}
function Invoke-CoworkerPricingProbe {
    param([string] $BaseUrl, [string] $Model, [securestring] $ManagementKey)
    $script:mock.Events.Add('probe')
    if ($script:mock.ProbeResults.Count -gt 0) { return $script:mock.ProbeResults.Dequeue() }
    return [pscustomobject]@{ Ok = $true; Failure = ''; Warnings = @(); Revision = 'rev-1' }
}
function New-CoworkerHoldOps {
    return @{
        SetStartMode    = { param($mode) $script:mock.Events.Add("hold:start=$mode") }
        StopService     = { $script:mock.Events.Add('hold:stop') }
        GetServiceState = { [pscustomobject]@{ State = $script:mock.HoldState; StartMode = $script:mock.HoldStartMode } }
    }
}
function Get-EventIndex {
    param([string] $Pattern, [switch] $Exact)
    for ($position = 0; $position -lt $script:mock.Events.Count; $position++) {
        $event = $script:mock.Events[$position]
        if ($Exact -and $event -ceq $Pattern) { return $position }
        if (-not $Exact -and $event -match $Pattern) { return $position }
    }
    return -1
}

function Set-InstalledKeeper {
    param([string] $KeeperSha256, [string] $AppRoot)
    $script:mock.Identity = [pscustomobject]@{
        ServiceFound = $true
        PathName     = '"' + (Join-Path $AppRoot 'winsw.exe') + '"'
        StartName    = $script:CoworkerServiceIdentity
        WinSwSha256  = $script:winswSha256
        KeeperSha256 = $KeeperSha256
    }
}

# Writes the release's required files into the app folder under their installed names, so the
# inventory proof and the trust identity describe the same bytes.
function Set-InstalledRelease {
    param([string] $AppRoot, [pscustomobject] $Package)
    New-Item -ItemType Directory -Path $AppRoot -Force | Out-Null
    $leafByRelativePath = @{
        'cpa-usage-keeper.exe'                       = 'cpa-usage-keeper.exe'
        'coworker-deploy/coworker-deploy-parser.exe' = 'coworker-deploy-parser.exe'
        'coworker-deploy/WinSW-x64.exe'              = 'winsw.exe'
    }
    foreach ($item in $Package.Inventory) {
        $relative = [string]$item.RelativePath
        $leaf = $leafByRelativePath[$relative]
        if ($null -eq $leaf -and $relative.StartsWith('coworker-deploy/') -and ($installedScripts -contains $relative.Substring('coworker-deploy/'.Length))) {
            $leaf = $relative.Substring('coworker-deploy/'.Length)
        }
        if ($null -eq $leaf) { continue }
        Copy-Item -LiteralPath (Join-Path $Package.Root $relative) -Destination (Join-Path $AppRoot $leaf) -Force
    }
    $keeper = @($Package.Inventory | Where-Object { $_.RelativePath -ceq 'cpa-usage-keeper.exe' })[0]
    Set-InstalledKeeper -KeeperSha256 ([string]$keeper.Sha256) -AppRoot $AppRoot
}

# A recovery point holds the keeper, the parser and a scripts-backup copy of the nine scripts,
# exactly as the release built them; the database snapshot is optional.
function New-RecoveryPoint {
    param([string] $AppRoot, [string] $Name, [string] $Version, [pscustomobject] $Package, [switch] $WithSnapshot)
    $directory = Join-Path (Join-Path $AppRoot 'versions') $Name
    $scriptsBackup = Join-Path $directory 'scripts-backup'
    New-Item -ItemType Directory -Path $scriptsBackup -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $directory 'version.txt'), "$Version`n")
    Copy-Item -LiteralPath (Join-Path $Package.Root 'cpa-usage-keeper.exe') -Destination (Join-Path $directory 'cpa-usage-keeper.exe')
    Copy-Item -LiteralPath (Join-Path $Package.Root 'coworker-deploy/coworker-deploy-parser.exe') -Destination (Join-Path $directory 'coworker-deploy-parser.exe')
    foreach ($scriptName in $installedScripts) {
        Copy-Item -LiteralPath (Join-Path $Package.Root "coworker-deploy/$scriptName") -Destination (Join-Path $scriptsBackup $scriptName)
    }
    if ($WithSnapshot) { [IO.File]::WriteAllText((Join-Path $directory 'app.db.backup'), 'synthetic snapshot') }
    return $directory
}

$layout = New-MaintenanceLayout -Root $tempRoot
$bundleDirRemoval = Join-Path $tempRoot 'removal-bundle'
New-Item -ItemType Directory -Path $bundleDirRemoval -Force | Out-Null
[IO.File]::WriteAllText((Join-Path $bundleDirRemoval 'Uninstall-CoworkerKeeper.ps1'), '# package stub')
$removalGeneration = [pscustomobject]@{ BundleDir = $bundleDirRemoval; KeeperSha256 = ('a' * 64); WinSwSha256 = ('b' * 64); Tag = 'v9.9.9' }
$absentStatus = { New-MaintenanceStatus @{ ServiceState = 'Absent'; AppInstalled = $false; RetainedNames = @(); TrustState = 'NotApplicable'; TrustReasonKey = 'trust.noService'; ScopeState = 'Missing'; ScopeCanonical = '' } }

function Invoke-RemovalFixture {
    param(
        [string[]] $Answers, [pscustomobject] $Status, [pscustomobject] $AfterStatus, [scriptblock] $InstallAction,
        [pscustomobject] $Outcome = (New-UninstallOutcomeFixture), [pscustomobject] $MainHealth = (New-MainHealthFixture)
    )
    Reset-MaintenanceMocks
    $script:mock.Status = $Status
    $script:mock.AfterStatus = $AfterStatus
    foreach ($answer in $Answers) { $script:mock.Answers.Enqueue($answer) }
    $script:mock.InstallAction = $InstallAction
    $script:mock.UninstallOutcome = $Outcome
    $script:mock.MainHealth = $MainHealth
    return (Invoke-CoworkerRemovalOperation -Generation $removalGeneration -Layout $layout)
}

# Runs a removal and returns the exit code plus everything it printed.
function Invoke-RemovalWithOutput {
    param([hashtable] $Parameters)
    # The keep path is only proven when the data folder exists before the removal runs.
    New-Item -ItemType Directory -Path $layout.ConfigRoot -Force | Out-Null
    try {
        $output = & { Invoke-RemovalFixture @Parameters } *>&1
    }
    finally {
        Remove-Item -LiteralPath $layout.ConfigRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
    $codes = @($output | Where-Object { $_ -is [int] })
    return [pscustomobject]@{ Code = $(if ($codes.Count -eq 1) { $codes[0] } else { -1 }); Text = (($output | ForEach-Object { [string]$_ }) -join "`n") }
}

# Drives the real session: the menu index is found from the same status the session shows.
function Invoke-MenuOperation {
    param([string] $ActionId, [pscustomobject] $Package, [string[]] $Answers)
    $generation = Get-CoworkerTrustedGeneration -Package $Package
    $status = Get-CoworkerManagerStatus -Layout $layout -Generation $generation
    $actions = @(Get-CoworkerMenuActions -Status $status -CurrentTag $Package.Tag)
    $index = -1
    for ($position = 0; $position -lt $actions.Count; $position++) {
        if ($actions[$position].Id -ceq $ActionId) { $index = $position; break }
    }
    if ($index -lt 0) { throw "menu has no action '$ActionId'" }
    $exitIndex = [array]::IndexOf(@($actions.Id), 'exit')
    $script:mock.Answers.Clear()
    $script:mock.Answers.Enqueue([string]$index)
    foreach ($answer in $Answers) { $script:mock.Answers.Enqueue($answer) }
    $script:mock.Answers.Enqueue([string]$exitIndex)
    return (Invoke-CoworkerManagerSession -Package $Package -Layout $layout)
}

# Synthetic release pair: the source is the legacy nine-script layout, the target the current
# release-only layout. The tested pair is injected for the duration of a single test.
$sourceRelease = New-SyntheticRelease -Tag 'v1.0.0' -KeeperContent 'synthetic keeper 1.0.0' -Legacy
$targetRelease = New-SyntheticRelease -Tag 'v1.1.0' -KeeperContent 'synthetic keeper 1.1.0'
$targetPackage = New-VerifiedTestPackage -Release $targetRelease
$sourcePackage = New-VerifiedTestPackage -Release $sourceRelease
$targetKeeperSha = $targetRelease.KeeperSha256
$sourceKeeperSha = $sourceRelease.KeeperSha256
$testedPair = [pscustomobject]@{ SourceTag = 'v1.0.0'; SourceKeeperSha256 = $sourceKeeperSha; TargetTag = 'v1.1.0'; KeepDataTested = $false }

function Set-TestedPairs {
    param([object[]] $Pairs)
    $script:ManagerTestedReleasePairs = @($Pairs)
}

# ---------------------------------------------------------------------------
# Menu gating
# ---------------------------------------------------------------------------

Check 'menu: removal offered for a running or stopped trusted keeper only' {
    Set-TestedPairs @()
    $running = Get-CoworkerMenuActions -Status (New-MaintenanceStatus @{ ServiceRunning = $true })
    $stopped = Get-CoworkerMenuActions -Status (New-MaintenanceStatus @{ ServiceRunning = $false })
    Expect ((Get-ActionById $running 'remove').Enabled) 'running keeper does not offer removal'
    Expect ((Get-ActionById $stopped 'remove').Enabled) 'stopped keeper does not offer removal'
    $interrupted = Get-CoworkerMenuActions -Status (New-MaintenanceStatus @{ JournalState = 'Present'; JournalOperation = 'upgrade' })
    Expect (-not (Get-ActionById $interrupted 'remove').Enabled) 'interrupted journal offers removal'
    Expect ((Get-ActionById $interrupted 'remove').Reason -ceq (Get-CoworkerText -Key 'remove.journalPending')) 'interrupted reason is not the journal reason'
    $untrusted = Get-CoworkerMenuActions -Status (New-MaintenanceStatus @{ TrustState = 'Untrusted'; TrustReasonKey = 'trust.keeperHash' })
    Expect (-not (Get-ActionById $untrusted 'remove').Enabled) 'untrusted install offers removal'
    $clean = Get-CoworkerMenuActions -Status (& $absentStatus)
    Expect (-not (Get-ActionById $clean 'remove').Enabled) 'clean state offers removal'
}

Check 'menu: a scope conflict does not block removal' {
    $conflict = New-MaintenanceStatus @{ ScopeState = 'Invalid'; ScopeCanonical = '' }
    Expect ($conflict.State -ceq 'Unknown') 'scope conflict should leave the state Unknown'
    Expect ((Get-CoworkerRemovalAvailability -Status $conflict).Enabled) 'scope conflict blocks removal'
}

Check 'menu: upgrade without a tested pair is disabled before any prompt' {
    Set-TestedPairs @()
    $actions = Get-CoworkerMenuActions -Status (New-MaintenanceStatus @{ ServiceRunning = $true; TrustState = 'Untrusted'; TrustReasonKey = 'trust.keeperHash' }) -CurrentTag 'v1.1.0'
    $upgrade = Get-ActionById $actions 'upgrade'
    Expect (-not $upgrade.Enabled) 'upgrade enabled without a tested pair'
    Expect ($upgrade.Reason -ceq (Get-CoworkerText -Key 'maint.noTestedPair')) "upgrade reason was '$($upgrade.Reason)'"
}

Check 'menu: upgrade is enabled for a running install with a tested pair, and refused when already current' {
    Set-TestedPairs @($testedPair)
    $actions = Get-CoworkerMenuActions -Status (New-MaintenanceStatus @{ ServiceRunning = $true; TrustState = 'Untrusted'; TrustReasonKey = 'trust.keeperHash' }) -CurrentTag 'v1.1.0'
    Expect ((Get-ActionById $actions 'upgrade').Enabled) 'upgrade not enabled with a tested pair'
    $current = Get-CoworkerMenuActions -Status (New-MaintenanceStatus @{ ServiceRunning = $true }) -CurrentTag 'v1.1.0'
    Expect ((Get-ActionById $current 'upgrade').Reason -ceq (Get-CoworkerText -Key 'maint.alreadyCurrent')) 'current install did not say no upgrade is needed'
    $stopped = Get-CoworkerMenuActions -Status (New-MaintenanceStatus @{ ServiceRunning = $false; TrustState = 'Untrusted'; TrustReasonKey = 'trust.keeperHash' }) -CurrentTag 'v1.1.0'
    Expect ((Get-ActionById $stopped 'upgrade').Reason -ceq (Get-CoworkerText -Key 'menu.notApplicable' -Arguments @('Mixed'))) 'stopped keeper upgrade reason is wrong'
    Set-TestedPairs @()
}

Check 'menu: rollback without a tested pair is disabled; recovery is enabled for an interrupted journal' {
    Set-TestedPairs @()
    $running = Get-CoworkerMenuActions -Status (New-MaintenanceStatus @{ ServiceRunning = $true }) -CurrentTag 'v1.1.0'
    $rollback = Get-ActionById $running 'rollback'
    Expect (-not $rollback.Enabled -and $rollback.Reason -ceq (Get-CoworkerText -Key 'maint.noTestedPair')) 'rollback without a pair is not disabled with the pair reason'
    $interrupted = Get-CoworkerMenuActions -Status (New-MaintenanceStatus @{ JournalState = 'Present'; JournalOperation = 'upgrade' }) -CurrentTag 'v1.1.0'
    Expect ((Get-ActionById $interrupted 'recover').Enabled) 'recovery not enabled for an interrupted journal'
    $clean = Get-CoworkerMenuActions -Status (New-MaintenanceStatus @{ ServiceRunning = $true }) -CurrentTag 'v1.1.0'
    Expect (-not (Get-ActionById $clean 'recover').Enabled) 'recovery enabled without a journal'
}

Check 'removal fingerprint covers approved facts and ignores scope state' {
    $base = Get-CoworkerRemovalFingerprint -Status (New-MaintenanceStatus @{}) -PurgeRequested $false
    Expect ($base -ceq (Get-CoworkerRemovalFingerprint -Status (New-MaintenanceStatus @{}) -PurgeRequested $false)) 'fingerprint is not stable'
    Expect ($base -cne (Get-CoworkerRemovalFingerprint -Status (New-MaintenanceStatus @{}) -PurgeRequested $true)) 'purge choice is not covered'
    Expect ($base -cne (Get-CoworkerRemovalFingerprint -Status (New-MaintenanceStatus @{ ServiceRunning = $true }) -PurgeRequested $false)) 'service run state is not covered'
    Expect ($base -cne (Get-CoworkerRemovalFingerprint -Status (New-MaintenanceStatus @{ RetainedNames = @('app.env', 'work.db') }) -PurgeRequested $false)) 'retained data is not covered'
    Expect ($base -ceq (Get-CoworkerRemovalFingerprint -Status (New-MaintenanceStatus @{ ScopeState = 'Invalid'; ScopeCanonical = '' }) -PurgeRequested $false)) 'scope state changes the removal fingerprint'
}

Check 'removal script location: refuses a package inside the app or config folder' {
    Expect-Throw -Body { Assert-CoworkerRemovalScriptLocation -Layout $layout -BundleDir (Join-Path $layout.AppRoot 'bundle') } -Pattern 'inside the app or data folder'
    Expect-Throw -Body { Assert-CoworkerRemovalScriptLocation -Layout $layout -BundleDir $layout.ConfigRoot } -Pattern 'inside the app or data folder'
    Assert-CoworkerRemovalScriptLocation -Layout $layout -BundleDir $bundleDirRemoval
}

# ---------------------------------------------------------------------------
# Removal
# ---------------------------------------------------------------------------

Check 'removal keeps settings and data when PURGE is not typed' {
    New-Item -ItemType Directory -Path $layout.ConfigRoot -Force | Out-Null
    $after = New-MaintenanceStatus @{ ServiceState = 'Absent'; AppInstalled = $false; TrustState = 'NotApplicable'; TrustReasonKey = 'trust.noService'; ScopeState = 'Missing'; ScopeCanonical = '' }
    $code = Invoke-RemovalFixture -Answers @('', 'REMOVE') -Status (New-MaintenanceStatus @{}) -AfterStatus $after -InstallAction {
        param($arguments)
        $script:mock.Status = $script:mock.AfterStatus
    }
    Expect ($code -eq 0) "exit code $code"
    Expect ($script:mock.InstallCalls.Count -eq 1) 'uninstall was not called exactly once'
    $call = $script:mock.InstallCalls[0]
    Expect ($call.ScriptPath -ceq (Join-Path $bundleDirRemoval 'Uninstall-CoworkerKeeper.ps1')) 'uninstall did not run from the verified package'
    Expect (-not $call.Arguments.ContainsKey('PurgeData')) 'keep path requested a purge'
    Expect ($call.Arguments['ParserPath'] -ceq (Join-Path $bundleDirRemoval 'coworker-deploy-parser.exe')) 'parser path is not the bundled parser'
    Expect ($script:mock.LockEnters -eq 1 -and $script:mock.LockDepth -eq 0) 'operation lock was not entered once and released'
    Expect (Test-Path -LiteralPath $layout.ConfigRoot -PathType Container) 'keep path deleted the data folder'
}

Check 'removal purges settings and data only after typed PURGE and REMOVE' {
    New-Item -ItemType Directory -Path $layout.ConfigRoot -Force | Out-Null
    $after = New-MaintenanceStatus @{ ServiceState = 'Absent'; AppInstalled = $false; RetainedNames = @(); TrustState = 'NotApplicable'; TrustReasonKey = 'trust.noService'; ScopeState = 'Missing'; ScopeCanonical = '' }
    $code = Invoke-RemovalFixture -Answers @('PURGE', 'REMOVE') -Status (New-MaintenanceStatus @{}) -AfterStatus $after -InstallAction {
        param($arguments)
        $script:mock.Status = $script:mock.AfterStatus
        Remove-Item -LiteralPath $layout.ConfigRoot -Recurse -Force
    }
    Expect ($code -eq 0) "exit code $code"
    $arguments = $script:mock.InstallCalls[0].Arguments
    Expect ($arguments['PurgeData'] -eq $true -and $arguments['ConfirmPurge'] -eq $true) 'purge switches were not passed as a pair'
    Expect (-not (Test-Path -LiteralPath $layout.ConfigRoot)) 'purge left the data folder'
}

Check 'removal reports failure when a requested purge leaves data behind' {
    New-Item -ItemType Directory -Path $layout.ConfigRoot -Force | Out-Null
    $after = New-MaintenanceStatus @{ ServiceState = 'Absent'; AppInstalled = $false; RetainedNames = @(); TrustState = 'NotApplicable'; TrustReasonKey = 'trust.noService'; ScopeState = 'Missing'; ScopeCanonical = '' }
    $code = Invoke-RemovalFixture -Answers @('PURGE', 'REMOVE') -Status (New-MaintenanceStatus @{}) -AfterStatus $after -InstallAction {
        param($arguments)
        $script:mock.Status = $script:mock.AfterStatus
    }
    Expect ($code -eq 2) "exit code $code"
    Remove-Item -LiteralPath $layout.ConfigRoot -Recurse -Force
}

Check 'removal reports failure when the listener survives' {
    New-Item -ItemType Directory -Path $layout.ConfigRoot -Force | Out-Null
    $after = New-MaintenanceStatus @{ ServiceState = 'Absent'; AppInstalled = $false; TrustState = 'NotApplicable'; TrustReasonKey = 'trust.noService'; ScopeState = 'Missing'; ScopeCanonical = '' }
    Reset-MaintenanceMocks
    $script:mock.PortListening = $true
    $script:mock.Status = New-MaintenanceStatus @{}
    $script:mock.AfterStatus = $after
    $script:mock.Answers.Enqueue(''); $script:mock.Answers.Enqueue('REMOVE')
    $script:mock.InstallAction = { param($arguments) $script:mock.Status = $script:mock.AfterStatus }
    $code = Invoke-CoworkerRemovalOperation -Generation $removalGeneration -Layout $layout
    Expect ($code -eq 2) "exit code $code"
    Remove-Item -LiteralPath $layout.ConfigRoot -Recurse -Force
}

$absentAfter = { New-MaintenanceStatus @{ ServiceState = 'Absent'; AppInstalled = $false; RetainedNames = @(); TrustState = 'NotApplicable'; TrustReasonKey = 'trust.noService'; ScopeState = 'Missing'; ScopeCanonical = '' } }

Check 'removal without a structured uninstall outcome is not success' {
    $result = Invoke-RemovalWithOutput -Parameters @{ Answers = @('', 'REMOVE'); Status = (New-MaintenanceStatus @{}); AfterStatus = (& $absentAfter); Outcome = $null; InstallAction = { param($arguments) $script:mock.Status = $script:mock.AfterStatus } }
    Expect ($result.Code -eq 2) "exit code $($result.Code)"
}

Check 'removal fails when the Main health probe fails after an otherwise complete removal' {
    $result = Invoke-RemovalWithOutput -Parameters @{ Answers = @('', 'REMOVE'); Status = (New-MaintenanceStatus @{}); AfterStatus = (& $absentAfter); MainHealth = (New-MainHealthFixture -Ok $false -Detail 'HTTP 503'); InstallAction = { param($arguments) $script:mock.Status = $script:mock.AfterStatus } }
    Expect ($result.Code -eq 2) "exit code $($result.Code)"
    Expect ($result.Text.Contains('HTTP 503')) 'failed Main health detail not reported'
}

Check 'removal treats an unverifiable Main health derivation as not success' {
    $result = Invoke-RemovalWithOutput -Parameters @{ Answers = @('', 'REMOVE'); Status = (New-MaintenanceStatus @{}); AfterStatus = (& $absentAfter); MainHealth = (New-MainHealthFixture -Ok $false -Detail 'APP_PORT missing'); InstallAction = { param($arguments) $script:mock.Status = $script:mock.AfterStatus } }
    Expect ($result.Code -eq 2) "exit code $($result.Code)"
}

Check 'removal with unresolved ACL grants is not success and names the entries' {
    $unresolved = 'C:\Users\example\data'
    $outcome = New-UninstallOutcomeFixture @{ Outcome = 'Partial'; AclUnresolved = @($unresolved) }
    $result = Invoke-RemovalWithOutput -Parameters @{ Answers = @('', 'REMOVE'); Status = (New-MaintenanceStatus @{}); AfterStatus = (& $absentAfter); Outcome = $outcome; InstallAction = { param($arguments) $script:mock.Status = $script:mock.AfterStatus } }
    Expect ($result.Code -eq 2) "exit code $($result.Code)"
    Expect ($result.Text.Contains($unresolved)) 'unresolved grant path not reported'
}

Check 'successful removal reports retained credentials, plugin files and app root state' {
    $outcome = New-UninstallOutcomeFixture @{ CredentialsRetained = $true; AppRootState = 'Retained'; AppRootRemaining = @('.env', 'credit-manager-active-path.txt'); PluginFilesRemaining = @('credit-manager-active-path.txt') }
    $result = Invoke-RemovalWithOutput -Parameters @{ Answers = @('', 'REMOVE'); Status = (New-MaintenanceStatus @{}); AfterStatus = (& $absentAfter); Outcome = $outcome; InstallAction = { param($arguments) $script:mock.Status = $script:mock.AfterStatus } }
    Expect ($result.Code -eq 0) "exit code $($result.Code)"
    Expect ($result.Text.Contains('credit-manager-active-path.txt')) 'plugin file not reported'
    Expect ($result.Text.Contains('Retained')) 'app root state not reported'
}

Check 'a removed receipt does not make a clean reinstall Mixed, and retained settings make it RetainedData' {
    $clean = New-MaintenanceStatus @{ ServiceState = 'Absent'; AppInstalled = $false; ReceiptState = 'removed'; RetainedNames = @(); TrustState = 'NotApplicable'; TrustReasonKey = 'trust.noService' }
    Expect ($clean.State -ceq 'CleanInstall') "state was $($clean.State)"
    $retained = New-MaintenanceStatus @{ ServiceState = 'Absent'; AppInstalled = $false; ReceiptState = 'removed'; RetainedNames = @('.env'); TrustState = 'NotApplicable'; TrustReasonKey = 'trust.noService' }
    Expect ($retained.State -ceq 'RetainedData') "state was $($retained.State)"
}

Check 'an interrupted removal is Interrupted and resumes only with proven ownership' {
    $interrupted = New-MaintenanceStatus @{ ServiceState = 'Absent'; AppInstalled = $true; ReceiptState = 'removing'; RetainedNames = @(); TrustState = 'NotApplicable'; TrustReasonKey = 'trust.noService' }
    Expect ($interrupted.State -ceq 'Interrupted') "state was $($interrupted.State)"
    $proven = New-MaintenanceStatus @{ ServiceState = 'Absent'; AppInstalled = $true; ReceiptState = 'removing'; RemovalOwnership = 'Proven'; RetainedNames = @(); TrustState = 'NotApplicable'; TrustReasonKey = 'trust.noService' }
    Expect ((Get-CoworkerRemovalAvailability -Status $proven).Enabled) 'proven partial removal cannot resume'
    $unproven = New-MaintenanceStatus @{ ServiceState = 'Absent'; AppInstalled = $true; ReceiptState = 'removing'; RemovalOwnership = 'Unproven'; RetainedNames = @(); TrustState = 'NotApplicable'; TrustReasonKey = 'trust.noService' }
    Expect (-not (Get-CoworkerRemovalAvailability -Status $unproven).Enabled) 'unproven partial removal offered a resume'
}

Check 'removal ownership is proven only for the layout own service and roots' {
    $receipt = [pscustomobject]@{ State = 'removing'; Operation = 'removal'; ServiceName = $layout.ServiceName; AppRoot = $layout.AppRoot; ConfigRoot = $layout.ConfigRoot }
    Expect ((Get-CoworkerRemovalOwnership -Layout $layout -Receipt $receipt -ServiceState 'Absent' -TrustState 'NotApplicable') -ceq 'Proven') 'own receipt not proven'
    $foreign = [pscustomobject]@{ State = 'removing'; Operation = 'removal'; ServiceName = 'OtherService'; AppRoot = $layout.AppRoot; ConfigRoot = $layout.ConfigRoot }
    Expect ((Get-CoworkerRemovalOwnership -Layout $layout -Receipt $foreign -ServiceState 'Absent' -TrustState 'NotApplicable') -ceq 'Foreign') 'foreign receipt not refused'
    Expect ((Get-CoworkerRemovalOwnership -Layout $layout -Receipt $receipt -ServiceState 'Present' -TrustState 'Untrusted') -ceq 'Unproven') 'untrusted service proven'
}

Check 'Main health URL is derived from the incumbent env and unverifiable values are refused' {
    Expect ((Get-CoworkerMainHealthUrl -Entries @{ APP_PORT = '8317'; APP_BASE_PATH = '/team' }) -ceq 'http://127.0.0.1:8317/team/healthz') 'base path URL'
    Expect ((Get-CoworkerMainHealthUrl -Entries @{ APP_PORT = '8317' }) -ceq 'http://127.0.0.1:8317/healthz') 'root URL'
    Expect-Throw -Body { Get-CoworkerMainHealthUrl -Entries @{ APP_BASE_PATH = '/team' } } -Pattern 'APP_PORT'
    Expect-Throw -Body { Get-CoworkerMainHealthUrl -Entries @{ APP_PORT = '8317'; APP_BASE_PATH = 'team' } } -Pattern 'relative'
}

Check 'static contract: the uninstall outcome carries every key the controller reads, and progress uses the receipt states' {
    $uninstallPath = Join-Path $windowsDir 'Uninstall-CoworkerKeeper.ps1'
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($uninstallPath, [ref]$null, [ref]$errors)
    Expect ($null -eq $errors -or $errors.Count -eq 0) 'uninstall script does not parse'
    $literalKeys = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.HashtableAst] }, $true) |
        ForEach-Object { $_.KeyValuePairs } | ForEach-Object { [string]$_.Item1.Value })
    $controllerReads = @('Schema', 'Outcome', 'ServiceState', 'FirewallState', 'AclUnresolved', 'ManagedFilesRemaining',
        'VersionsState', 'CredentialsPath', 'CredentialsRetained', 'ConfigRootState', 'AppRootState', 'AppRootRemaining',
        'PluginFilesRemaining', 'PurgeRequested')
    foreach ($key in $controllerReads) { Expect ($literalKeys -contains $key) "outcome key '$key' is not emitted" }
    $stringValues = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true) | ForEach-Object { [string]$_.Value })
    foreach ($state in @('removing', 'removed')) { Expect ($stringValues -contains $state) "receipt state '$state' is never written" }
    $manageSource = [IO.File]::ReadAllText((Join-Path $windowsDir 'Manage-CoworkerKeeper.ps1'))
    Expect ($manageSource.Contains('Invoke-CoworkerUninstallScript')) 'controller does not run the uninstall through the outcome reader'
}

Check 'service ownership: each registration and receipt boundary is decided by the pure rule' {
    $base = @{
        Registration = [pscustomobject]@{ PathName = "`"$($layout.AppRoot)\winsw.exe`""; StartName = $script:CoworkerServiceIdentity }
        WinSwIdentifier = $layout.ServiceName; ServiceName = $layout.ServiceName
        ExpectedPathName = "`"$($layout.AppRoot)\winsw.exe`""; ExpectedStartName = $script:CoworkerServiceIdentity
        HasInstallReceipt = $false; HasRemovalReceipt = $false; RemovalStep = ''
    }
    function Get-Proof([string] $Presence, [hashtable] $Overrides = @{}) {
        $arguments = @{} + $base
        foreach ($key in $Overrides.Keys) { $arguments[$key] = $Overrides[$key] }
        return (Test-CoworkerServiceOwnershipProof -Presence $Presence @arguments)
    }
    Expect (-not (Get-Proof 'Indeterminate').Allowed) 'indeterminate service was allowed'
    Expect (-not (Get-Proof 'Absent').Allowed) 'absent service without receipts was allowed'
    Expect ((Get-Proof 'Absent' @{ HasInstallReceipt = $true }).Allowed) 'absent service with install receipt was refused'
    Expect ((Get-Proof 'Absent' @{ HasRemovalReceipt = $true; RemovalStep = 'files' }).Allowed) 'absent service past the service step was refused'
    Expect (-not (Get-Proof 'Absent' @{ HasRemovalReceipt = $true; RemovalStep = 'started'; HasInstallReceipt = $true }).Allowed) 'absent service on a started removal was allowed'
    Expect ((Get-Proof 'Present').Allowed) 'proven present service was refused'
    Expect (-not (Get-Proof 'Present' @{ Registration = $null }).Allowed) 'unreadable registration was allowed'
    Expect (-not (Get-Proof 'Present' @{ WinSwIdentifier = 'OtherService' }).Allowed) 'foreign winsw identifier was allowed'
    Expect (-not (Get-Proof 'Present' @{ Registration = [pscustomobject]@{ PathName = "$($layout.AppRoot)\winsw.exe"; StartName = $script:CoworkerServiceIdentity } }).Allowed) 'unquoted WinSW path was allowed'
    Expect (-not (Get-Proof 'Present' @{ Registration = [pscustomobject]@{ PathName = $base.Registration.PathName; StartName = 'LocalSystem' } }).Allowed) 'foreign account was allowed'
    Expect (-not (Get-Proof 'PendingDeletion').Allowed) 'pending deletion without receipt was allowed'
    Expect ((Get-Proof 'PendingDeletion' @{ HasRemovalReceipt = $true; RemovalStep = 'service' }).Allowed) 'pending deletion with receipt was refused'
    Expect (-not (Get-Proof 'PendingDeletion' @{ HasRemovalReceipt = $true; RemovalStep = 'started' }).Allowed) 'pending deletion before the service step was allowed'
    Expect (-not (Get-Proof 'Present' @{ Registration = $null; HasRemovalReceipt = $true; RemovalStep = 'started' }).Allowed) 'started removal without registration was allowed'
}

Check 'purge mode is bound to the removing receipt in both directions' {
    Expect (Test-CoworkerPurgeModeMatchesReceipt -Receipt $null -PurgeRequested $true) 'no receipt refused a purge'
    $keep = [pscustomobject]@{ State = 'removing'; Operation = 'removal'; PurgeRequested = $false }
    $purge = [pscustomobject]@{ State = 'removing'; Operation = 'removal'; PurgeRequested = $true }
    Expect (-not (Test-CoworkerPurgeModeMatchesReceipt -Receipt $keep -PurgeRequested $true)) 'keep was upgraded to purge'
    Expect (-not (Test-CoworkerPurgeModeMatchesReceipt -Receipt $purge -PurgeRequested $false)) 'purge was downgraded to keep'
    Expect (Test-CoworkerPurgeModeMatchesReceipt -Receipt $purge -PurgeRequested $true) 'matching purge refused'
    $unrecorded = [pscustomobject]@{ State = 'removing'; Operation = 'removal' }
    Expect (-not (Test-CoworkerPurgeModeMatchesReceipt -Receipt $unrecorded -PurgeRequested $false)) 'unrecorded mode was accepted'
    $completed = [pscustomobject]@{ State = 'completed'; Operation = 'install' }
    Expect (Test-CoworkerPurgeModeMatchesReceipt -Receipt $completed -PurgeRequested $true) 'install receipt constrained the purge mode'
}

Check 'purge validation is skipped only for a resumed purge whose config root is already gone' {
    $files = [pscustomobject]@{ State = 'removing'; Step = 'files' }
    $purging = [pscustomobject]@{ State = 'removing'; Step = 'purging' }
    $started = [pscustomobject]@{ State = 'removing'; Step = 'started' }
    Expect (-not (Test-CoworkerPurgeValidationRequired -PurgeRequested $false -Receipt $null -ConfigRootPresent $true)) 'keep required validation'
    Expect (Test-CoworkerPurgeValidationRequired -PurgeRequested $true -Receipt $null -ConfigRootPresent $true) 'fresh purge skipped validation'
    Expect (-not (Test-CoworkerPurgeValidationRequired -PurgeRequested $true -Receipt $purging -ConfigRootPresent $false)) 'purging resume required the gone config root'
    Expect (-not (Test-CoworkerPurgeValidationRequired -PurgeRequested $true -Receipt $files -ConfigRootPresent $false)) 'files resume required the gone config root'
    Expect (Test-CoworkerPurgeValidationRequired -PurgeRequested $true -Receipt $purging -ConfigRootPresent $true) 'present config root skipped validation'
    Expect (Test-CoworkerPurgeValidationRequired -PurgeRequested $true -Receipt $started -ConfigRootPresent $false) 'started resume skipped validation'
}

Check 'deletion targets: a link or a changed canonical path blocks deletion' {
    Expect (Test-CoworkerDeletionTargetStable -ExpectedCanonical 'C:\a\b' -ObservedCanonical 'C:\a\b' -ObservedIsReparse $false) 'stable target refused'
    Expect (-not (Test-CoworkerDeletionTargetStable -ExpectedCanonical 'C:\a\b' -ObservedCanonical 'C:\a\b' -ObservedIsReparse $true)) 'reparse target allowed'
    Expect (-not (Test-CoworkerDeletionTargetStable -ExpectedCanonical 'C:\a\b' -ObservedCanonical 'D:\x\b' -ObservedIsReparse $false)) 'changed target allowed'
}

Check 'WinSW identifier is read from winsw.xml; missing or unparseable files yield nothing' {
    $folder = Join-Path $tempRoot 'winsw-id'
    New-Item -ItemType Directory -Path $folder -Force | Out-Null
    Expect ((Get-CoworkerWinSwIdentifier -AppRoot $folder) -ceq '') 'missing winsw.xml produced an identifier'
    [IO.File]::WriteAllText((Join-Path $folder 'winsw.xml'), '<service><id>CPAUsageKeeperCoworker</id></service>')
    Expect ((Get-CoworkerWinSwIdentifier -AppRoot $folder) -ceq 'CPAUsageKeeperCoworker') 'identifier not read'
    [IO.File]::WriteAllText((Join-Path $folder 'winsw.xml'), '<service><id>')
    Expect ((Get-CoworkerWinSwIdentifier -AppRoot $folder) -ceq '') 'malformed winsw.xml produced an identifier'
}

Check 'backup facts: a changed fact refuses, an identical fact passes' {
    $approved = [pscustomobject]@{ Path = 'C:\x\b.db'; Sha256 = ('a' * 64); Length = 10; LastWriteUtc = '2026-12-16T00:00:00.0000000Z' }
    Assert-CoworkerBackupFactUnchanged -Approved $approved -Current ([pscustomobject]@{ Path = 'C:\x\b.db'; Sha256 = ('a' * 64); Length = 10; LastWriteUtc = '2026-12-16T00:00:00.0000000Z' }) -Label 'Backup'
    Expect-Throw -Body { Assert-CoworkerBackupFactUnchanged -Approved $approved -Current ([pscustomobject]@{ Path = 'C:\x\b.db'; Sha256 = ('b' * 64); Length = 10; LastWriteUtc = '2026-12-16T00:00:00.0000000Z' }) -Label 'Backup' } -Pattern 'changed after it was approved'
}

Check 'removal ownership: a started removal does not prove an absent service' {
    $receipt = [pscustomobject]@{ State = 'removing'; Operation = 'removal'; Step = 'started'; ServiceName = $layout.ServiceName; AppRoot = $layout.AppRoot; ConfigRoot = $layout.ConfigRoot }
    Expect ((Get-CoworkerRemovalOwnership -Layout $layout -Receipt $receipt -ServiceState 'Absent' -TrustState 'NotApplicable') -ceq 'Unproven') 'started removal proved an absent service'
    $receipt.Step = 'files'
    Expect ((Get-CoworkerRemovalOwnership -Layout $layout -Receipt $receipt -ServiceState 'Absent' -TrustState 'NotApplicable') -ceq 'Proven') 'files stage did not prove an absent service'
}

Check 'removal: a purge mismatch with the removing receipt is refused before the uninstall runs' {
    $status = New-MaintenanceStatus @{ ReceiptState = 'removing'; ReceiptPurgeRequested = $true; RemovalOwnership = 'Proven'; ServiceState = 'Absent'; AppInstalled = $true; TrustState = 'NotApplicable' }
    $result = Invoke-RemovalWithOutput -Parameters @{ Answers = @('', 'REMOVE'); Status = $status; AfterStatus = (& $absentAfter); InstallAction = { throw 'uninstall must not run' } }
    Expect ($result.Code -eq 1) "exit code $($result.Code)"
    Expect ($script:mock.InstallCalls.Count -eq 0) 'uninstall ran despite a purge mismatch'
}

# Uninstall ordering through the parser API only. The script is never executed here.
$uninstallAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $windowsDir 'Uninstall-CoworkerKeeper.ps1'), [ref]$null, [ref]$null)
$uninstallCommands = @($uninstallAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true))
function Get-CommandOffsets {
    param([string] $Name)
    return @($uninstallCommands | Where-Object { $_.GetCommandName() -ceq $Name } | ForEach-Object { $_.Extent.StartOffset })
}

Check 'uninstall ordering: the service proof and purge mode precede every receipt write and every change' {
    $proof = Get-CommandOffsets 'Test-CoworkerServiceOwnershipProof'
    $mode = Get-CommandOffsets 'Test-CoworkerPurgeModeMatchesReceipt'
    $writes = Get-CommandOffsets 'Write-UninstallReceipt'
    Expect ($proof.Count -ge 1 -and $mode.Count -ge 1 -and $writes.Count -ge 1) 'proof, mode or receipt call missing'
    $firstWrite = ($writes | Measure-Object -Minimum).Minimum
    Expect (($proof | Measure-Object -Minimum).Minimum -lt $firstWrite) 'service proof is not before the first receipt write'
    Expect (($mode | Measure-Object -Minimum).Minimum -lt $firstWrite) 'purge mode check is not before the first receipt write'
    $proofOffset = ($proof | Measure-Object -Minimum).Minimum
    foreach ($mutator in @('sc.exe', 'Stop-Service', 'Remove-NetFirewallRule', 'Remove-Item', 'Save-CoworkerAclLedger', 'Invoke-CoworkerAclLedgerRevert')) {
        foreach ($offset in (Get-CommandOffsets $mutator)) {
            Expect ($offset -gt $proofOffset) "$mutator runs before the service proof"
        }
    }
}

Check 'uninstall ordering: the purging stage is persisted first, then config root, then .env, then the empty app root' {
    $purgingWrite = @($uninstallCommands | Where-Object {
            $_.GetCommandName() -ceq 'Write-UninstallReceipt' -and $_.Extent.Text.Contains("'purging'")
        } | ForEach-Object { $_.Extent.StartOffset })
    Expect ($purgingWrite.Count -eq 1) 'purging stage is not persisted exactly once'
    $removes = @($uninstallCommands | Where-Object { $_.GetCommandName() -ceq 'Remove-Item' } | Sort-Object { $_.Extent.StartOffset })
    $config = @($removes | Where-Object { $_.Extent.Text.Contains('CoworkerConfigRoot') })
    $env = @($removes | Where-Object { $_.Extent.Text.Contains('$envFile') })
    $appRoot = @($removes | Where-Object { $_.Extent.Text.Contains('CoworkerAppRoot') })
    Expect ($config.Count -eq 1 -and $env.Count -eq 1 -and $appRoot.Count -eq 1) 'purge deletions are not each present once'
    Expect ($purgingWrite[0] -lt $config[0].Extent.StartOffset) 'purging stage is persisted after the config root deletion'
    Expect ($config[0].Extent.StartOffset -lt $env[0].Extent.StartOffset) 'config root is deleted after .env'
    Expect ($env[0].Extent.StartOffset -lt $appRoot[0].Extent.StartOffset) 'app root is removed before .env'
    $guards = @(Get-CommandOffsets 'Assert-CoworkerDeletionTarget')
    Expect ($guards.Count -ge 2) 'purge deletions are not guarded by the stability check'
    Expect ($guards[0] -lt $config[0].Extent.StartOffset) 'config root deletion is not guarded'
    $filesWrite = @($uninstallCommands | Where-Object { $_.GetCommandName() -ceq 'Write-UninstallReceipt' -and $_.Extent.Text.Contains("'files'") } | ForEach-Object { $_.Extent.StartOffset })
    Expect ($filesWrite[0] -lt $purgingWrite[0]) 'files stage is recorded after the purging stage'
}

Check 'removal refuses without changes when a non-approved word is typed three times' {
    $code = Invoke-RemovalFixture -Answers @('', 'yes', 'yes', 'yes') -Status (New-MaintenanceStatus @{}) -AfterStatus (New-MaintenanceStatus @{}) -InstallAction { throw 'must not run' }
    Expect ($code -eq 0) "exit code $code"
    Expect ($script:mock.InstallCalls.Count -eq 0) 'uninstall ran without REMOVE'
}

Check 'removal recheck under the lock refuses drift before the first write' {
    Reset-MaintenanceMocks
    $script:mock.Status = New-MaintenanceStatus @{ ServiceRunning = $false }
    $script:mock.AfterStatus = New-MaintenanceStatus @{}
    $script:mock.OnLock = { $script:mock.Status = New-MaintenanceStatus @{ ServiceRunning = $true } }
    $script:mock.Answers.Enqueue(''); $script:mock.Answers.Enqueue('REMOVE')
    $script:mock.InstallAction = { throw 'must not run after drift' }
    $code = Invoke-CoworkerRemovalOperation -Generation $removalGeneration -Layout $layout
    Expect ($code -eq 1) "exit code $code"
    Expect ($script:mock.InstallCalls.Count -eq 0) 'uninstall ran after drift'
    Expect ($script:mock.LockDepth -eq 0) 'lock was not released after drift'
}

Check 'removal refused by the packaged script before any change returns 1' {
    $code = Invoke-RemovalFixture -Answers @('', 'REMOVE') -Status (New-MaintenanceStatus @{}) -AfterStatus (New-MaintenanceStatus @{}) -InstallAction { throw 'operation journal exists' }
    Expect ($code -eq 1) "exit code $code"
    Expect ($script:mock.InstallCalls.Count -eq 1) 'uninstall was not attempted'
}

Check 'removal failing after a change started returns 2 and is not retried' {
    $after = New-MaintenanceStatus @{ ServiceState = 'Absent'; AppInstalled = $false; RetainedNames = @('app.env'); TrustState = 'NotApplicable'; TrustReasonKey = 'trust.noService'; ScopeState = 'Missing'; ScopeCanonical = '' }
    New-Item -ItemType Directory -Path $layout.ConfigRoot -Force | Out-Null
    $code = Invoke-RemovalFixture -Answers @('', 'REMOVE') -Status (New-MaintenanceStatus @{}) -AfterStatus $after -InstallAction {
        param($arguments)
        $script:mock.Status = $script:mock.AfterStatus
        throw 'ACL revert failed'
    }
    Expect ($code -eq 2) "exit code $code"
    Expect ($script:mock.InstallCalls.Count -eq 1) 'uninstall was retried'
}

Check 'removal refuses when the packaged uninstall script is missing, before any prompt' {
    $missingBundle = Join-Path $tempRoot 'removal-missing'
    New-Item -ItemType Directory -Path $missingBundle -Force | Out-Null
    $code = $null
    Reset-MaintenanceMocks
    $script:mock.Status = New-MaintenanceStatus @{}
    $code = Invoke-CoworkerRemovalOperation -Generation ([pscustomobject]@{ BundleDir = $missingBundle; KeeperSha256 = ('a' * 64); WinSwSha256 = ('b' * 64); Tag = 'v9.9.9' }) -Layout $layout
    Expect ($code -eq 1) "exit code $code"
    Expect ($script:mock.Prompts.Count -eq 0) 'prompted before the script check'
}

Check 'menu dispatch reaches the removal operation' {
    New-Item -ItemType Directory -Path $layout.ConfigRoot -Force | Out-Null
    $after = New-MaintenanceStatus @{ ServiceState = 'Absent'; AppInstalled = $false; RetainedNames = @('app.env'); TrustState = 'NotApplicable'; TrustReasonKey = 'trust.noService'; ScopeState = 'Missing'; ScopeCanonical = '' }
    Reset-MaintenanceMocks
    $script:mock.Status = New-MaintenanceStatus @{}
    $script:mock.AfterStatus = $after
    $script:mock.Answers.Enqueue(''); $script:mock.Answers.Enqueue('REMOVE')
    $script:mock.InstallAction = { param($arguments) $script:mock.Status = $script:mock.AfterStatus }
    $code = Invoke-CoworkerMenuAction -Id 'remove' -Package ([pscustomobject]@{}) -Generation $removalGeneration -Layout $layout
    Expect ($code -eq 0) "exit code $code"
    Expect ($script:mock.InstallCalls.Count -eq 1) 'menu dispatch did not run removal'
    Remove-Item -LiteralPath $layout.ConfigRoot -Recurse -Force
}

# ---------------------------------------------------------------------------
# Upgrade: positive flow through the menu, and every refusal before the first write
# ---------------------------------------------------------------------------

function Set-UpgradeScenario {
    param(
        [pscustomobject] $InstalledPackage = $sourcePackage,
        [string] $AppRoot = $layout.AppRoot,
        [string[]] $Results = @()
    )
    Reset-MaintenanceMocks
    Set-TestedPairs @($testedPair)
    Set-InstalledRelease -AppRoot $AppRoot -Package $InstalledPackage
    $script:mock.AppRoot = $AppRoot
    $script:mock.Running = $true
    $script:mock.InstalledPackages.Enqueue($targetPackage)
    foreach ($result in $Results) { $script:mock.VerifyResults.Enqueue([bool]::Parse($result)) }
    $script:mock.InstallAction = {
        param($arguments)
        Set-InstalledRelease -AppRoot $script:mock.AppRoot -Package $script:mock.InstalledPackages.Dequeue()
    }
}

Check 'upgrade through the menu: source proven, pair tested, checks pass, exit 0' {
    Set-UpgradeScenario
    $code = Invoke-MenuOperation -ActionId 'upgrade' -Package $targetPackage -Answers @('v1.0.0', $sourceRelease.ZipPath, $sourceRelease.ChecksumPath, 'low', 'yes', 'yes', 'UPGRADE')
    Expect ($code -eq 0) "exit code $code"
    Expect ($script:mock.InstallCalls.Count -eq 1) "upgrade script calls: $($script:mock.InstallCalls.Count)"
    $call = $script:mock.InstallCalls[0]
    Expect ($call.ScriptPath -ceq (Join-Path $targetPackage.BundleDir 'Upgrade-CoworkerKeeper.ps1')) 'upgrade did not run from the verified target bundle'
    Expect ($call.Arguments['KeeperZipPath'] -ceq $targetPackage.ZipPath -and $call.Arguments['KeeperSha256'] -ceq $targetPackage.Sha256) 'upgrade was not given the verified target ZIP and hash'
    Expect ($call.Arguments['ParserPath'] -ceq (Join-Path $targetPackage.BundleDir 'coworker-deploy-parser.exe')) 'upgrade parser is not the bundled parser'
    Expect ($call.Arguments['PricingModel'] -ceq 'low') 'upgrade did not receive the pricing model chosen in the review'
    Expect ($script:mock.VerifyCalls.Count -eq 1 -and $script:mock.VerifyCalls[0].Tag -ceq 'v1.1.0') 'post-upgrade checks did not target the new release'
    Expect (-not (Test-Path -LiteralPath $script:mock.StagingRoot -PathType Container) -or @(Get-ChildItem -LiteralPath $script:mock.StagingRoot).Count -eq 0) 'source staging was not cleaned up'
    Expect ($script:mock.LockDepth -eq 0) 'lock not released'
}

Check 'upgrade: failed post-upgrade checks run the approved reversal from the recovery point' {
    $reversalLayout = New-MaintenanceLayout -Root (Join-Path $tempRoot 'reversal')
    Set-UpgradeScenario -AppRoot $reversalLayout.AppRoot -Results @('false', 'true')
    New-RecoveryPoint -AppRoot $reversalLayout.AppRoot -Name '20261216-000000' -Version 'v1.0.0' -Package $sourcePackage -WithSnapshot | Out-Null
    $script:mock.InstalledPackages.Enqueue($sourcePackage)
    foreach ($answer in @('v1.0.0', $sourceRelease.ZipPath, $sourceRelease.ChecksumPath, 'low', 'yes', 'yes', 'UPGRADE')) { $script:mock.Answers.Enqueue($answer) }
    $generation = Get-CoworkerTrustedGeneration -Package $targetPackage
    $code = Invoke-CoworkerUpgradeOperation -Package $targetPackage -Generation $generation -Layout $reversalLayout
    Expect ($code -eq 3) "exit code $code"
    Expect ($script:mock.InstallCalls.Count -eq 2) "install calls: $($script:mock.InstallCalls.Count)"
    $reversal = $script:mock.InstallCalls[1]
    Expect ($reversal.ScriptPath -ceq (Join-Path $targetPackage.BundleDir 'Rollback-CoworkerKeeper.ps1')) 'reversal did not run the verified current Rollback script'
    Expect ($reversal.Arguments['RestoreDatabase'] -eq $true) 'untested keep-data reversal did not restore the database snapshot'
    Expect ($reversal.Arguments['RecoveryDir'] -like '*20261216-000000') 'reversal did not use the upgrade recovery point'
    Expect (-not $reversal.Arguments.ContainsKey('PriorStartMode') -and -not $reversal.Arguments.ContainsKey('PriorDelayedAuto')) 'reversal passed prior start-mode overrides'
    Expect ($script:mock.VerifyCalls[1].Tag -ceq 'v1.0.0' -and $script:mock.VerifyCalls[1].GateBundle -ceq $targetPackage.BundleDir) 'reversal checks did not use the restored tag with the current gate'
}

Check 'upgrade: no tested pair blocks before any prompt through the menu' {
    Set-UpgradeScenario
    Set-TestedPairs @()
    $output = & { Invoke-MenuOperation -ActionId 'upgrade' -Package $targetPackage -Answers @() } *>&1
    $code = @($output | Where-Object { $_ -is [int] })
    Expect ($code.Count -eq 1 -and $code[0] -eq 0) "exit code $code"
    Expect (($output | Out-String).Contains((Get-CoworkerText -Key 'menu.unavailable' -Arguments @('')).Trim())) 'menu.unavailable not printed for the disabled upgrade'
    Expect ($script:mock.InstallCalls.Count -eq 0) 'upgrade ran without a tested pair'
    # Two reads are expected: the disabled pick, then Exit when the loop returns to the menu.
    Expect ($script:mock.Prompts.Count -le 2) 'prompted beyond the menu choice without a tested pair'
}

Check 'upgrade: a source ZIP that is not the tested pair is refused before the first write' {
    Set-UpgradeScenario
    $otherSource = New-SyntheticRelease -Tag 'v1.0.0' -KeeperContent 'synthetic other build' -Legacy
    $otherChecksum = Join-Path (Split-Path -Parent $otherSource.ZipPath) 'other-SHA256SUMS.txt'
    [IO.File]::WriteAllText($otherChecksum, "$($otherSource.Sha256)  $(Split-Path -Leaf $otherSource.ZipPath)`n")
    $code = Invoke-MenuOperation -ActionId 'upgrade' -Package $targetPackage -Answers @('v1.0.0', $otherSource.ZipPath, $otherChecksum, 'low', 'yes', 'yes', 'UPGRADE')
    Expect ($code -eq 1) "exit code $code"
    Expect ($script:mock.InstallCalls.Count -eq 0) 'upgrade ran for an untested source build'
}

Check 'upgrade: a checksum row that does not match the ZIP is refused before any write' {
    Set-UpgradeScenario
    $badChecksum = Join-Path (Split-Path -Parent $sourceRelease.ZipPath) 'bad-SHA256SUMS.txt'
    [IO.File]::WriteAllText($badChecksum, ('0' * 64) + '  ' + (Split-Path -Leaf $sourceRelease.ZipPath) + "`n")
    $code = Invoke-MenuOperation -ActionId 'upgrade' -Package $targetPackage -Answers @('v1.0.0', $sourceRelease.ZipPath, $badChecksum, 'low', 'yes', 'yes', 'UPGRADE')
    Expect ($code -eq 1) "exit code $code"
    Expect ($script:mock.InstallCalls.Count -eq 0) 'upgrade ran after a checksum mismatch'
}

Check 'upgrade: an install that is not the approved source release is refused' {
    Set-UpgradeScenario -InstalledPackage $targetPackage
    $output = & { Invoke-MenuOperation -ActionId 'upgrade' -Package $targetPackage -Answers @('v1.0.0', $sourceRelease.ZipPath, $sourceRelease.ChecksumPath, 'low', 'yes', 'yes', 'UPGRADE') } *>&1
    $code = @($output | Where-Object { $_ -is [int] })
    Expect ($code.Count -eq 1 -and $code[0] -eq 0) "exit code $code"
    Expect (($output | Out-String).Contains((Get-CoworkerText -Key 'menu.unavailable' -Arguments @('')).Trim())) 'menu.unavailable not printed for the disabled upgrade'
    Expect ($script:mock.InstallCalls.Count -eq 0) 'upgrade ran on an install not proven to be the source'
}

Check 'upgrade: same-version and downgrade are refused' {
    $sameRelease = New-SyntheticRelease -Tag 'v1.1.0' -KeeperContent 'synthetic keeper 1.1.0 legacy' -Legacy
    Reset-MaintenanceMocks
    Set-TestedPairs @([pscustomobject]@{ SourceTag = 'v1.1.0'; SourceKeeperSha256 = $sameRelease.KeeperSha256; TargetTag = 'v1.1.0'; KeepDataTested = $false })
    Set-InstalledRelease -AppRoot $layout.AppRoot -Package (New-VerifiedTestPackage -Release $sameRelease)
    $script:mock.Running = $true
    $script:mock.InstallAction = { throw 'must not run for a same-version upgrade' }
    $code = Invoke-MenuOperation -ActionId 'upgrade' -Package $targetPackage -Answers @('v1.1.0', $sameRelease.ZipPath, $sameRelease.ChecksumPath, 'low', 'yes', 'yes', 'UPGRADE')
    Expect ($code -eq 1) "exit code $code"
    Expect ($script:mock.InstallCalls.Count -eq 0) 'same-version upgrade ran'
    Set-TestedPairs @()
}

Check 'upgrade: drift under the lock stops before the first write' {
    Set-UpgradeScenario
    $script:mock.OnLock = { Set-InstalledKeeper -KeeperSha256 ('d' * 64) -AppRoot $layout.AppRoot }
    $code = Invoke-MenuOperation -ActionId 'upgrade' -Package $targetPackage -Answers @('v1.0.0', $sourceRelease.ZipPath, $sourceRelease.ChecksumPath, 'low', 'yes', 'yes', 'UPGRADE')
    Expect ($code -eq 1) "exit code $code"
    Expect ($script:mock.InstallCalls.Count -eq 0) 'upgrade ran after drift'
    $script:mock.OnLock = $null
}

# ---------------------------------------------------------------------------
# Rollback: positive flow through the menu with the recovery point hash proven
# ---------------------------------------------------------------------------

function Set-RollbackScenario {
    param([bool] $KeepDataTested = $false)
    Reset-MaintenanceMocks
    $script:ManagerTestedReleasePairs = @([pscustomobject]@{ SourceTag = 'v1.0.0'; SourceKeeperSha256 = $sourceKeeperSha; TargetTag = 'v1.1.0'; KeepDataTested = $KeepDataTested })
    Set-InstalledRelease -AppRoot $layout.AppRoot -Package $targetPackage
    $script:mock.AppRoot = $layout.AppRoot
    $script:mock.Running = $true
    $script:mock.InstalledPackages.Enqueue($sourcePackage)
    $script:mock.InstallAction = {
        param($arguments)
        Set-InstalledRelease -AppRoot $script:mock.AppRoot -Package $script:mock.InstalledPackages.Dequeue()
    }
    New-RecoveryPoint -AppRoot $layout.AppRoot -Name '20261215-120000' -Version 'v1.0.0' -Package $sourcePackage -WithSnapshot | Out-Null
}

Check 'rollback through the menu: recovery point proven, snapshot restored with approval, checks pass' {
    Set-RollbackScenario
    $script:mock.VerifyResults.Clear()
    $code = Invoke-MenuOperation -ActionId 'rollback' -Package $targetPackage -Answers @('v1.0.0', $sourceRelease.ZipPath, $sourceRelease.ChecksumPath, 'yes', 'low', 'yes', 'ROLLBACK')
    Expect ($code -eq 0) "exit code $code"
    Expect ($script:mock.InstallCalls.Count -eq 1) "rollback script calls: $($script:mock.InstallCalls.Count)"
    $call = $script:mock.InstallCalls[0]
    Expect ($call.ScriptPath -ceq (Join-Path $targetPackage.BundleDir 'Rollback-CoworkerKeeper.ps1')) 'rollback did not run from the verified current bundle'
    Expect ($call.Arguments['RestoreDatabase'] -eq $true) 'database snapshot restore was not requested'
    Expect (-not $call.Arguments.ContainsKey('PriorStartMode') -and -not $call.Arguments.ContainsKey('PriorDelayedAuto')) 'standalone rollback passed prior start-mode overrides'
    Expect ($script:mock.VerifyCalls[0].Tag -ceq 'v1.0.0' -and $script:mock.VerifyCalls[0].GateBundle -ceq $targetPackage.BundleDir) 'restored release was not checked with the current gate'
}

Check 'rollback with keep-data chosen on a pair tested for keep-data omits the database restore' {
    Set-RollbackScenario -KeepDataTested $true
    $code = Invoke-MenuOperation -ActionId 'rollback' -Package $targetPackage -Answers @('v1.0.0', $sourceRelease.ZipPath, $sourceRelease.ChecksumPath, 'KEEP', 'low', 'yes', 'ROLLBACK')
    Expect ($code -eq 0) "exit code $code"
    Expect (-not $script:mock.InstallCalls[0].Arguments.ContainsKey('RestoreDatabase')) 'keep-data rollback restored the database'
}

Check 'reversal of an upgrade without a database snapshot is blocked, and the service is held without a start' {
    $noDbLayout = New-MaintenanceLayout -Root (Join-Path $tempRoot 'reversal-nodb')
    Set-UpgradeScenario -AppRoot $noDbLayout.AppRoot -Results @('false')
    New-RecoveryPoint -AppRoot $noDbLayout.AppRoot -Name '20261216-010000' -Version 'v1.0.0' -Package $sourcePackage | Out-Null
    foreach ($answer in @('v1.0.0', $sourceRelease.ZipPath, $sourceRelease.ChecksumPath, 'low', 'yes', 'yes', 'UPGRADE')) { $script:mock.Answers.Enqueue($answer) }
    $code = Invoke-CoworkerUpgradeOperation -Package $targetPackage -Generation (Get-CoworkerTrustedGeneration -Package $targetPackage) -Layout $noDbLayout
    Expect ($code -eq 2) "exit code $code"
    Expect ($script:mock.InstallCalls.Count -eq 1) 'a reversal script ran without a database snapshot'
    Expect ($script:mock.Events -contains 'hold:start=disabled' -and $script:mock.Events -contains 'hold:stop') 'service was not held'
    Expect (-not (@($script:mock.Events | Where-Object { $_ -like 'start*' }).Count)) 'service was started'
}

Check 'a hold whose state cannot be verified is still never followed by a start' {
    $holdLayout = New-MaintenanceLayout -Root (Join-Path $tempRoot 'reversal-holdfail')
    Set-UpgradeScenario -AppRoot $holdLayout.AppRoot -Results @('false')
    $script:mock.HoldStartMode = 'Auto'
    New-RecoveryPoint -AppRoot $holdLayout.AppRoot -Name '20261216-020000' -Version 'v1.0.0' -Package $sourcePackage | Out-Null
    foreach ($answer in @('v1.0.0', $sourceRelease.ZipPath, $sourceRelease.ChecksumPath, 'low', 'yes', 'yes', 'UPGRADE')) { $script:mock.Answers.Enqueue($answer) }
    $code = Invoke-CoworkerUpgradeOperation -Package $targetPackage -Generation (Get-CoworkerTrustedGeneration -Package $targetPackage) -Layout $holdLayout
    Expect ($code -eq 2) "exit code $code"
    Expect (-not (@($script:mock.Events | Where-Object { $_ -like 'start*' }).Count)) 'service was started after an unverified hold'
}

Check 'rollback choosing RESTORE on a point with no database snapshot is refused before any write' {
    Set-RollbackScenario -KeepDataTested $true
    Remove-Item -LiteralPath (Join-Path (Join-Path $layout.AppRoot 'versions') '20261215-120000/app.db.backup') -Force
    $code = Invoke-MenuOperation -ActionId 'rollback' -Package $targetPackage -Answers @('v1.0.0', $sourceRelease.ZipPath, $sourceRelease.ChecksumPath, 'RESTORE', 'low', 'yes', 'ROLLBACK')
    Expect ($code -eq 1) "exit code $code"
    Expect ($script:mock.InstallCalls.Count -eq 0) 'rollback restored a database that is not in the point'
}

Check 'upgrade probes pricing before the downtime approval and again under the lock before the first write' {
    Set-UpgradeScenario
    $code = Invoke-MenuOperation -ActionId 'upgrade' -Package $targetPackage -Answers @('v1.0.0', $sourceRelease.ZipPath, $sourceRelease.ChecksumPath, 'low', 'yes', 'yes', 'UPGRADE')
    Expect ($code -eq 0) "exit code $code"
    $probes = @(0..($script:mock.Events.Count - 1) | Where-Object { $script:mock.Events[$_] -ceq 'probe' })
    $downtime = Get-EventIndex -Pattern 'stops during the upgrade'
    $lock = Get-EventIndex -Pattern '^lock$' -Exact:$false
    $install = Get-EventIndex -Pattern '^install:Upgrade-CoworkerKeeper\.ps1$'
    Expect ($probes.Count -eq 2) "probe count $($probes.Count)"
    Expect ($probes[0] -lt $downtime -and $downtime -lt $lock -and $lock -lt $probes[1] -and $probes[1] -lt $install) 'pricing check is not ordered before downtime and again before the write'
}

Check 'upgrade stops when the pricing probe fails, before downtime is approved or anything is written' {
    Set-UpgradeScenario
    $script:mock.ProbeResults.Enqueue([pscustomobject]@{ Ok = $false; Failure = 'connection refused'; Warnings = @(); Revision = '' })
    $code = Invoke-MenuOperation -ActionId 'upgrade' -Package $targetPackage -Answers @('v1.0.0', $sourceRelease.ZipPath, $sourceRelease.ChecksumPath, 'low', 'yes', 'yes', 'UPGRADE')
    Expect ($code -eq 1) "exit code $code"
    Expect ($script:mock.InstallCalls.Count -eq 0) 'upgrade ran after a failed pricing probe'
    Expect ((Get-EventIndex -Pattern 'stops during the upgrade') -lt 0) 'downtime was approved after a failed pricing probe'
}

Check 'upgrade proceeds when the pricing probe returns valid warnings' {
    Set-UpgradeScenario
    $script:mock.ProbeResults.Enqueue([pscustomobject]@{ Ok = $true; Failure = ''; Warnings = @('model is unpriced'); Revision = 'rev-1' })
    $code = Invoke-MenuOperation -ActionId 'upgrade' -Package $targetPackage -Answers @('v1.0.0', $sourceRelease.ZipPath, $sourceRelease.ChecksumPath, 'low', 'yes', 'yes', 'UPGRADE')
    Expect ($code -eq 0) "exit code $code"
    Expect ($script:mock.InstallCalls.Count -eq 1) 'valid warnings blocked the upgrade'
}

Check 'upgrade refuses without a change when the pricing revision changes under the lock' {
    Set-UpgradeScenario
    $script:mock.ProbeResults.Enqueue([pscustomobject]@{ Ok = $true; Failure = ''; Warnings = @(); Revision = 'rev-1' })
    $script:mock.ProbeResults.Enqueue([pscustomobject]@{ Ok = $true; Failure = ''; Warnings = @(); Revision = 'rev-2' })
    $code = Invoke-MenuOperation -ActionId 'upgrade' -Package $targetPackage -Answers @('v1.0.0', $sourceRelease.ZipPath, $sourceRelease.ChecksumPath, 'low', 'yes', 'yes', 'UPGRADE')
    Expect ($code -eq 1) "exit code $code"
    Expect ($script:mock.InstallCalls.Count -eq 0) 'upgrade ran after the pricing revision changed'
}

Check 'upgrade refuses when an installed managed script differs from the verified source' {
    Set-UpgradeScenario
    [IO.File]::WriteAllText((Join-Path $layout.AppRoot 'Rollback-CoworkerKeeper.ps1'), 'tampered rollback script')
    $code = Invoke-MenuOperation -ActionId 'upgrade' -Package $targetPackage -Answers @('v1.0.0', $sourceRelease.ZipPath, $sourceRelease.ChecksumPath, 'low', 'yes', 'yes', 'UPGRADE')
    Expect ($code -eq 1) "exit code $code"
    Expect ($script:mock.InstallCalls.Count -eq 0) 'upgrade ran over a tampered installed script'
}

Check 'rollback whose restored release fails its checks is held and never started' {
    Set-RollbackScenario
    $script:mock.VerifyResults.Enqueue($false)
    $code = Invoke-MenuOperation -ActionId 'rollback' -Package $targetPackage -Answers @('v1.0.0', $sourceRelease.ZipPath, $sourceRelease.ChecksumPath, 'yes', 'low', 'yes', 'ROLLBACK')
    Expect ($code -eq 3) "exit code $code"
    Expect ($script:mock.Events -contains 'hold:stop') 'failed restore was not held'
    Expect (-not (@($script:mock.Events | Where-Object { $_ -like 'start*' }).Count)) 'failed restore was started'
}

Check 'rollback that leaves installed files different from the restored release is held' {
    Set-RollbackScenario
    $script:mock.InstallAction = {
        param($arguments)
        Set-InstalledRelease -AppRoot $layout.AppRoot -Package $script:mock.InstalledPackages.Dequeue()
        [IO.File]::WriteAllText((Join-Path $layout.AppRoot 'Upgrade-CoworkerKeeper.ps1'), 'tampered after restore')
    }
    $code = Invoke-MenuOperation -ActionId 'rollback' -Package $targetPackage -Answers @('v1.0.0', $sourceRelease.ZipPath, $sourceRelease.ChecksumPath, 'yes', 'low', 'yes', 'ROLLBACK')
    Expect ($code -eq 3) "exit code $code"
    Expect ($script:mock.Events -contains 'hold:stop') 'tampered restore was not held'
}

Check 'rollback refuses when a recovery point script copy differs from the verified source' {
    Set-RollbackScenario
    [IO.File]::WriteAllText((Join-Path $layout.AppRoot 'versions/20261215-120000/scripts-backup/Rollback-CoworkerKeeper.ps1'), 'tampered point script')
    $code = Invoke-MenuOperation -ActionId 'rollback' -Package $targetPackage -Answers @('v1.0.0', $sourceRelease.ZipPath, $sourceRelease.ChecksumPath, 'yes', 'low', 'yes', 'ROLLBACK')
    Expect ($code -eq 1) "exit code $code"
    Expect ($script:mock.InstallCalls.Count -eq 0) 'rollback restored a tampered recovery point'
}

Check 'release tags compare by numeric core, then numeric beta, with stable after its betas' {
    Expect ((Compare-CoworkerReleaseTag -Left 'v2.2.2-coworker-beta01' -Right 'v2.2.2-coworker-beta02') -eq -1) 'beta01 is not before beta02'
    Expect ((Compare-CoworkerReleaseTag -Left 'v2.2.2-coworker-beta10' -Right 'v2.2.2-coworker-beta09') -eq 1) 'beta numbers compared as text'
    Expect ((Compare-CoworkerReleaseTag -Left 'v2.2.2-coworker-beta02' -Right 'v2.2.2') -eq -1) 'beta is not before its stable release'
    Expect ((Compare-CoworkerReleaseTag -Left 'v2.2.2' -Right 'v2.2.3-coworker-beta01') -eq -1) 'stable is not before a later beta'
    Expect ((Compare-CoworkerReleaseTag -Left 'v2.10.0' -Right 'v2.9.9') -eq 1) 'core versions compared as text'
    Expect ((Compare-CoworkerReleaseTag -Left 'v1.0.0' -Right 'v1.0.0') -eq 0) 'equal tags differ'
}

Check 'unsupported release tags are refused' {
    foreach ($tag in @('v1.0.0-rc1', 'v1.0.0-coworker-beta1', '1.0.0', 'v01.0.0', 'v1.0.0-coworker-beta001')) {
        Expect-Throw -Body { ConvertTo-CoworkerReleaseTagOrder -Tag $tag } -Pattern 'not supported'
    }
}

Check 'a step from a stable release into a beta is refused, beta to stable is allowed' {
    Expect (-not (Test-CoworkerReleaseChannelStep -Earlier 'v1.0.0' -Later 'v1.0.1-coworker-beta01')) 'stable to beta was allowed'
    Expect (Test-CoworkerReleaseChannelStep -Earlier 'v1.0.0-coworker-beta02' -Later 'v1.0.0') 'beta to stable was refused'
    Expect (Test-CoworkerReleaseChannelStep -Earlier 'v1.0.0' -Later 'v1.1.0') 'stable to stable was refused'
}

Check 'inventory proof names each differing file and refuses an incomplete source inventory' {
    Expect ((Get-CoworkerRequiredInventoryKeys).Count -eq 12) 'required inventory is not twelve files'
    $inventory = @($sourcePackage.Inventory)
    $actual = @{}
    foreach ($item in $inventory) { $actual[[string]$item.RelativePath] = [string]$item.Sha256 }
    Expect (@(Get-CoworkerInventoryMismatches -Inventory $inventory -Actual $actual).Count -eq 0) 'identical files reported as mismatched'
    $actual['coworker-deploy/Rollback-CoworkerKeeper.ps1'] = ('0' * 64)
    $mismatch = @(Get-CoworkerInventoryMismatches -Inventory $inventory -Actual $actual)
    Expect ($mismatch.Count -eq 1 -and $mismatch[0] -ceq 'coworker-deploy/Rollback-CoworkerKeeper.ps1') 'changed script not named'
    $incomplete = @($inventory | Where-Object { $_.RelativePath -cne 'coworker-deploy/WinSW-x64.exe' })
    Expect-Throw -Body { Get-CoworkerInventoryMismatches -Inventory $incomplete -Actual $actual } -Pattern 'not listed'
}

Check 'gate call passes the operator model and its readiness wait stays bounded' {
    $upgradeText = [IO.File]::ReadAllText((Join-Path $windowsDir 'Upgrade-CoworkerKeeper.ps1'))
    Expect ($upgradeText -match "\`$gateArguments\['PricingModel'\] = \`$PricingModel") 'upgrade gate does not forward the pricing model'
    Expect ($upgradeText -match "Test-CoworkerKeeperDeployment\.ps1'\) @gateArguments") 'upgrade gate is not invoked with the forwarded arguments'
    $gateText = [IO.File]::ReadAllText((Join-Path $windowsDir 'Test-CoworkerKeeperDeployment.ps1'))
    $timeouts = @([regex]::Matches($gateText, '-TimeoutSeconds (\d+)') | ForEach-Object { [int]$_.Groups[1].Value })
    Expect ($timeouts.Count -gt 0 -and @($timeouts | Where-Object { $_ -gt 60 }).Count -eq 0) "gate readiness wait is not bounded: $($timeouts -join ',')"
}

Check 'rollback: no recovery point with the proven hash is refused before any write' {
    Set-RollbackScenario
    Remove-Item -LiteralPath (Join-Path (Join-Path $layout.AppRoot 'versions') '20261215-120000') -Recurse -Force
    $code = Invoke-MenuOperation -ActionId 'rollback' -Package $targetPackage -Answers @('v1.0.0', $sourceRelease.ZipPath, $sourceRelease.ChecksumPath, 'yes', 'low', 'yes', 'ROLLBACK')
    Expect ($code -eq 1) "exit code $code"
    Expect ($script:mock.InstallCalls.Count -eq 0) 'rollback ran without a recovery point'
}

# ---------------------------------------------------------------------------
# Interrupted recovery: journal-directed, same generation needs no pair
# ---------------------------------------------------------------------------

Check 'recovery of the same generation needs no tested pair and runs the journal-directed restore' {
    Reset-MaintenanceMocks
    Set-TestedPairs @()
    Set-InstalledRelease -AppRoot $layout.AppRoot -Package $targetPackage
    $script:mock.Running = $false
    $script:mock.Journal = [pscustomobject]@{ Operation = 'upgrade'; Fields = @{ status = 'in-progress' } }
    $script:mock.InstallAction = { param($arguments) if ($arguments.ContainsKey('RecoverInterrupted')) { $script:mock.Journal = $null } }
    $code = Invoke-MenuOperation -ActionId 'recover' -Package $targetPackage -Answers @('RECOVER')
    Expect ($code -eq 0) "exit code $code"
    Expect ($script:mock.InstallCalls.Count -eq 1 -and $script:mock.InstallCalls[0].Arguments['RecoverInterrupted'] -eq $true) 'recovery did not dispatch the journal-directed restore'
    Expect ($script:mock.InstallCalls[0].ScriptPath -ceq (Join-Path $targetPackage.BundleDir 'Rollback-CoworkerKeeper.ps1')) 'recovery did not run the verified Rollback script'
    Expect (@($script:mock.Prompts | Where-Object { $_ -match 'ZIP|checksum' }).Count -eq 0) 'same-generation recovery asked for a source ZIP'
}

Check 'recovery of an install that matches neither package nor a tested source is refused before prompts' {
    Reset-MaintenanceMocks
    Set-TestedPairs @()
    Set-InstalledKeeper -KeeperSha256 ('e' * 64) -AppRoot $layout.AppRoot
    $script:mock.Journal = [pscustomobject]@{ Operation = 'rollback'; Fields = @{ status = 'in-progress' } }
    $script:mock.InstallAction = { throw 'must not run' }
    $code = Invoke-MenuOperation -ActionId 'recover' -Package $targetPackage -Answers @()
    Expect ($code -eq 1) "exit code $code"
    Expect ($script:mock.InstallCalls.Count -eq 0) 'recovery ran without proof'
}

Check 'recovery proven by the approved source ZIP and tested pair dispatches the journal restore' {
    Reset-MaintenanceMocks
    Set-TestedPairs @($testedPair)
    Set-InstalledRelease -AppRoot $layout.AppRoot -Package $sourcePackage
    $script:mock.Journal = [pscustomobject]@{ Operation = 'upgrade'; Fields = @{ status = 'in-progress' } }
    $script:mock.InstallAction = { param($arguments) if ($arguments.ContainsKey('RecoverInterrupted')) { $script:mock.Journal = $null } }
    $code = Invoke-MenuOperation -ActionId 'recover' -Package $targetPackage -Answers @('v1.0.0', $sourceRelease.ZipPath, $sourceRelease.ChecksumPath, 'RECOVER')
    Expect ($code -eq 0) "exit code $code"
    Expect ($script:mock.InstallCalls.Count -eq 1) 'source-proven recovery did not dispatch'
    Set-TestedPairs @()
}

# Journal-directed recovery. The journal's recorded point is proven against its authenticated archive
# before the confirmation and again under the lock; a stage that restores nothing from a point needs no proof.
function New-JournalRecoveryFixture {
    param(
        [string] $Name,
        [string] $Phase,
        [string] $PointName = '20261215-120000',
        [switch] $NoRecordedPoint,
        [switch] $Tampered
    )
    $recLayout = New-MaintenanceLayout -Root (Join-Path $tempRoot $Name)
    Reset-MaintenanceMocks
    Set-TestedPairs @($testedPair)
    Set-InstalledRelease -AppRoot $recLayout.AppRoot -Package $targetPackage
    $pointDirectory = New-RecoveryPoint -AppRoot $recLayout.AppRoot -Name $PointName -Version 'v1.0.0' -Package $sourcePackage
    if ($Tampered) { [IO.File]::WriteAllText((Join-Path $pointDirectory 'scripts-backup/Rollback-CoworkerKeeper.ps1'), 'tampered point script') }
    $fields = @{ status = 'in-progress'; operation = 'upgrade' }
    if ($Phase) { $fields['phase'] = $Phase }
    if (-not $NoRecordedPoint) { $fields['recovery_dir'] = $pointDirectory }
    $script:mock.Running = $false
    $script:mock.Journal = [pscustomobject]@{ Operation = 'upgrade'; Fields = $fields }
    $script:mock.InstallAction = { param($arguments) if ($arguments.ContainsKey('RecoverInterrupted')) { $script:mock.Journal = $null } }
    return $recLayout
}

function Invoke-JournalRecovery {
    param([pscustomobject] $RecLayout)
    return (Invoke-CoworkerRecoveryOperation -Package $targetPackage -Generation (Get-CoworkerTrustedGeneration -Package $targetPackage) -Layout $RecLayout)
}

function Add-SourceRecoveryAnswers {
    foreach ($answer in @($sourceRelease.ZipPath, $sourceRelease.ChecksumPath, 'RECOVER')) { $script:mock.Answers.Enqueue($answer) }
}

Check 'recovery: the journal-selected point is proven against its archive and the restore is dispatched' {
    $recLayout = New-JournalRecoveryFixture -Name 'recovery-proven' -Phase 'binary-swapped'
    Add-SourceRecoveryAnswers
    $code = Invoke-JournalRecovery -RecLayout $recLayout
    Expect ($code -eq 0) "exit code $code"
    Expect ($script:mock.InstallCalls.Count -eq 1 -and $script:mock.InstallCalls[0].Arguments['RecoverInterrupted'] -eq $true) 'proven point did not dispatch the journal restore'
}

Check 'recovery: a journal-selected point whose script copy was tampered is refused before any write' {
    $recLayout = New-JournalRecoveryFixture -Name 'recovery-tampered' -Phase 'binary-swapped' -Tampered
    Add-SourceRecoveryAnswers
    $code = Invoke-JournalRecovery -RecLayout $recLayout
    Expect ($code -eq 1) "exit code $code"
    Expect ($script:mock.InstallCalls.Count -eq 0) 'tampered recovery point was restored'
}

Check 'recovery: a valid point that the journal does not name is never substituted for the recorded one' {
    $recLayout = New-JournalRecoveryFixture -Name 'recovery-substitute' -Phase 'binary-swapped' -PointName '20261215-120000' -Tampered
    New-RecoveryPoint -AppRoot $recLayout.AppRoot -Name '20261214-090000' -Version 'v1.0.0' -Package $sourcePackage | Out-Null
    Add-SourceRecoveryAnswers
    $code = Invoke-JournalRecovery -RecLayout $recLayout
    Expect ($code -eq 1) "exit code $code"
    Expect ($script:mock.InstallCalls.Count -eq 0) 'a substituted recovery point was restored'
}

Check 'recovery: a point changed after review and before the lock is refused under the lock' {
    $recLayout = New-JournalRecoveryFixture -Name 'recovery-under-lock' -Phase 'binary-swapped'
    $changedScript = Join-Path (Join-Path (Join-Path $recLayout.AppRoot 'versions') '20261215-120000') 'scripts-backup/Rollback-CoworkerKeeper.ps1'
    $script:mock.OnLock = { [IO.File]::WriteAllText($changedScript, 'changed under the lock') }
    Add-SourceRecoveryAnswers
    $code = Invoke-JournalRecovery -RecLayout $recLayout
    $script:mock.OnLock = $null
    Expect ($code -eq 1) "exit code $code"
    Expect ($script:mock.InstallCalls.Count -eq 0) 'recovery wrote after the point changed under the lock'
}

Check 'recovery: a stage that restores nothing from a point proceeds without proving one' {
    $recLayout = New-JournalRecoveryFixture -Name 'recovery-finalize' -Phase 'scripts-refreshed' -NoRecordedPoint
    $script:mock.Answers.Enqueue('RECOVER')
    $code = Invoke-JournalRecovery -RecLayout $recLayout
    Expect ($code -eq 0) "exit code $code"
    Expect ($script:mock.InstallCalls.Count -eq 1) 'finalize-stage recovery was blocked'
}

Check 'recovery: a restoring or unrecognised stage without a recorded point is refused' {
    foreach ($phase in @('binary-swapped', 'future-unknown-phase')) {
        $recLayout = New-JournalRecoveryFixture -Name ("recovery-nopoint-" + $phase) -Phase $phase -NoRecordedPoint
        Add-SourceRecoveryAnswers
        $code = Invoke-JournalRecovery -RecLayout $recLayout
        Expect ($code -eq 1) "phase $phase exit code $code"
        Expect ($script:mock.InstallCalls.Count -eq 0) "phase $phase restored without a recorded point"
    }
}

Check 'recovery: a recorded point outside the versions folder is refused' {
    $recLayout = New-JournalRecoveryFixture -Name 'recovery-outside' -Phase 'binary-swapped' -NoRecordedPoint
    $outside = New-RecoveryPoint -AppRoot (Join-Path $tempRoot 'recovery-elsewhere') -Name '20261215-120000' -Version 'v1.0.0' -Package $sourcePackage
    $script:mock.Journal.Fields['recovery_dir'] = $outside
    Add-SourceRecoveryAnswers
    $code = Invoke-JournalRecovery -RecLayout $recLayout
    Expect ($code -eq 1) "exit code $code"
    Expect ($script:mock.InstallCalls.Count -eq 0) 'a point outside versions was restored'
}

Check 'reversal does not start while a journal remains, and the service is held' {
    Reset-MaintenanceMocks
    Set-TestedPairs @($testedPair)
    $script:mock.Journal = [pscustomobject]@{ Operation = 'upgrade'; Fields = @{ status = 'in-progress' } }
    $script:mock.InstallAction = { throw 'the reversal must not run with a journal present' }
    $code = Invoke-CoworkerReversal -Layout $layout -CurrentGeneration (Get-CoworkerTrustedGeneration -Package $targetPackage) `
        -Release $sourcePackage -Pair $testedPair -Model 'low'
    Expect ($code -eq 2) "exit code $code"
    Expect ($script:mock.InstallCalls.Count -eq 0) 'reversal ran with a journal present'
    Expect ($script:mock.Events -contains 'hold:stop') 'service was not held'
}

Check 'every maintenance catalog key used by the new code exists' {
    foreach ($key in @(
            'menu.remove', 'menu.upgrade', 'menu.rollback', 'menu.recover', 'maint.noTestedPair',
            'maint.refused', 'maint.failed', 'maint.changed', 'maint.fingerprint', 'maint.interrupted',
            'maint.alreadyCurrent', 'maint.untestedPair', 'maint.notNewer', 'maint.sourceNotInstalled', 'maint.stopped',
            'maint.zipPrompt', 'maint.checksumPrompt', 'maint.sourceTagPrompt', 'maint.sourceTagInvalid', 'maint.sourceNoKeeper',
            'maint.tagUnsupported', 'maint.channelUnsafe', 'maint.notOlder', 'maint.pricingBlocked', 'maint.pricingChanged',
            'maint.inventoryIncomplete', 'maint.inventoryMismatch', 'maint.recoveryNoProvenance', 'maint.recoveryTampered',
            'maint.untestedKeepData', 'maint.held', 'maint.holdFailed', 'maint.downtimeQ', 'maint.reversalQ', 'maint.upgradeQ', 'maint.upgradeDone',
            'maint.upgradeVerifyFailed', 'maint.reversed', 'maint.reversalFailed', 'maint.noRecoveryPoint',
            'maint.journalNoPoint', 'maint.pointNotJournal', 'maint.reversalJournal', 'maint.recoverPoint',
            'maint.startModeUnknown', 'maint.dataChoiceQ', 'maint.dataChoiceInvalid', 'maint.dataLossQ', 'maint.noDatabaseSnapshot',
            'maint.rollbackDowntimeQ', 'maint.rollbackQ', 'maint.rollbackDone', 'maint.rollbackVerifyFailed',
            'maint.noJournal', 'maint.recoverNotProven', 'maint.recoverJournal', 'maint.proofSame', 'maint.proofSource',
            'maint.recoverQ', 'recover.pending', 'remove.journalPending', 'remove.summary', 'remove.keepsData',
            'remove.purgePrompt', 'remove.purgeWarn', 'remove.removeQ', 'remove.changed', 'remove.refused', 'remove.failed',
            'remove.locationUnsafe', 'remove.scriptMissing', 'remove.fingerprint', 'remove.checkService', 'remove.checkApp',
            'remove.checkListener', 'remove.checkPurged', 'remove.checkKept', 'remove.checkPass', 'remove.checkFail',
            'remove.pending', 'remove.done', 'remove.notDone', 'prompt.typedInvalid'
        )) {
        Expect ($script:CoworkerTextCatalog.ContainsKey($key)) "missing catalog key $key"
    }
}

Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath $script:holdRecordRoot -Recurse -Force -ErrorAction SilentlyContinue
Write-Host ''
Write-Host "$script:passed passed, $script:failed failed"
if ($script:failed -gt 0) { exit 1 }
