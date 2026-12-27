<#
.SYNOPSIS
    Offline tests for the guided maintenance operations (remove, upgrade and
    interrupted recovery) in Manage-CoworkerKeeper.ps1.

    Real code runs for menu gating, the operator prompts, trust (Test-CoworkerInstalledKeeperTrust),
    the launcher's package checks (ZIP layout, pins, extraction) and the
    package proof. Host boundaries are mocked: service and SCM facts, the journal, the operation
    lock, the nested Upgrade/recovery/Uninstall calls, the verification gate and readiness, the
    listener probe, the receipt and the staging root. Synthetic ZIPs carry only text placeholders; nothing runs.
    The real controller's pinned pairs are checked once; flow checks inject synthetic pairs.

.EXAMPLE
    pwsh -NoProfile -NonInteractive -File deploy/coworker/windows/tests/Test-CoworkerMaintenance.ps1
#>
[CmdletBinding()]
param()

. (Join-Path $PSScriptRoot 'Use-SuiteTempRoot.ps1') -SuiteScriptPath $PSCommandPath -SuiteParameters $PSBoundParameters
if ($null -ne $suiteExitCode) { exit $suiteExitCode }

$ErrorActionPreference = 'Stop'
$windowsDir = Split-Path -Parent $PSScriptRoot
$launcherPath = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..\..\scripts\Start-CoworkerDeployment.ps1'))
. $launcherPath
. (Join-Path $windowsDir 'Manage-CoworkerKeeper.ps1')
. ([IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..\..\scripts\CoworkerReleasePair.ps1')))
. (Join-Path $PSScriptRoot 'Use-IsolatedCoworkerState.ps1')
$script:realPairs = @($script:ManagerTestedReleasePairs)
$script:realInstallScript = ${function:Invoke-CoworkerInstallScript}
$script:realKeeperGate = ${function:Invoke-CoworkerKeeperGate}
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
        Secret = [Security.SecureString]::new(); AppRoot = ''
        Answers = [System.Collections.Generic.Queue[string]]::new()
        Prompts = [System.Collections.Generic.List[string]]::new()
        InstallCalls = [System.Collections.Generic.List[object]]::new()
        VerifyCalls = [System.Collections.Generic.List[object]]::new()
        LockEnters = 0; LockDepth = 0; PortListening = $false
        UninstallOutcome = (New-UninstallOutcomeFixture); MainHealth = (New-MainHealthFixture)
        InstallLines = @(); Receipt = $null; ReceiptWrites = [System.Collections.Generic.List[object]]::new()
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
        UpgradeSourceTag = (Get-CoworkerUpgradeSourceTag -Identity $identity -TrustReasonKey $trust.ReasonKey -TargetTag ([string]$Generation.Tag))
    }
    $status | Add-Member -NotePropertyName State -NotePropertyValue (Get-CoworkerManagerState -Status $status) -Force
    return $status
}
function Get-CoworkerJournal { param([string] $Path) return $script:mock.Journal }
function Get-CoworkerInstalledKeeperIdentity { param($Layout) return $script:mock.Identity }
function Read-CoworkerOwnershipReceipt { return $script:mock.Receipt }
function Write-CoworkerReceiptSafe { param([hashtable] $Receipt) $script:mock.ReceiptWrites.Add($Receipt) }
function Invoke-WebRequest { $script:mock.Events.Add('web') }
function Invoke-RestMethod { $script:mock.Events.Add('web') }
function Get-CoworkerServiceRunState { param($ServiceName) if ($script:mock.Running) { 'Running' } else { 'Stopped' } }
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
    return , $script:mock.InstallLines
}
function Invoke-CoworkerUninstallScript {
    param([string] $ScriptPath, [hashtable] $Arguments)
    $script:mock.InstallCalls.Add([pscustomobject]@{ ScriptPath = $ScriptPath; Arguments = $Arguments })
    & $script:mock.InstallAction $Arguments
    return [pscustomobject]@{ Outcome = $script:mock.UninstallOutcome; Lines = @() }
}
function Get-CoworkerMainHealthCheck { param($Layout, $Generation) return $script:mock.MainHealth }
function Invoke-CoworkerVerificationRun {
    param($Package, $Generation, $Layout, [string] $Model = '', [int] $ReadinessTimeoutSeconds = 90, [switch] $MirrorUnconfirmed)
    $script:mock.VerifyCalls.Add([pscustomobject]@{ Tag = [string]$Generation.Tag; Model = $Model; MirrorUnconfirmed = [bool]$MirrorUnconfirmed })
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
function New-TestPair {
    param([pscustomobject] $Source, [string] $SourceTag, [string] $TargetTag)
    $inventory = [ordered]@{}
    foreach ($key in (Get-CoworkerRequiredInventoryKeys)) {
        $inventory[$key] = [string](@($Source.Inventory | Where-Object { $_.RelativePath -ceq $key })[0].Sha256)
    }
    return [pscustomobject]@{ SourceTag = $SourceTag; TargetTag = $TargetTag; SourceInventory = $inventory }
}
$testedPair = New-TestPair -Source $sourcePackage -SourceTag 'v1.0.0' -TargetTag 'v1.1.0'

function Set-TestedPairs {
    param([object[]] $Pairs)
    $script:ManagerTestedReleasePairs = @($Pairs)
}
$upgradable = @{ ServiceRunning = $true; TrustState = 'Untrusted'; TrustReasonKey = 'trust.keeperHash'; UpgradeSourceTag = 'v1.0.0' }

# ---------------------------------------------------------------------------
# Pinned release pairs
# ---------------------------------------------------------------------------

Check 'pinned pairs: one pair with twelve hashes, its source older than its target' {
    Expect ($script:realPairs.Count -eq 1) "pair count $($script:realPairs.Count)"
    $pair = $script:realPairs[0]
    Expect ($pair.SourceInventory.Count -eq 12) "the pair lists $($pair.SourceInventory.Count) files"
    foreach ($key in (Get-CoworkerRequiredInventoryKeys)) {
        Expect ([string]$pair.SourceInventory[$key] -cmatch '^[0-9a-f]{64}$') "no SHA-256 for $key"
    }
    Expect ((Compare-CoworkerReleaseTag -Left $pair.SourceTag -Right $pair.TargetTag) -lt 0) "$($pair.SourceTag) is not older than $($pair.TargetTag)"
    $release = ConvertTo-CoworkerPairRelease -Pair $pair
    Expect ($release.Tag -ceq $pair.SourceTag -and @($release.Inventory).Count -eq 12) 'the release object is wrong'
}

Check 'release selection: the newest published coworker beta below the built version is the source' {
    $published = @('v2.2.3-coworker-beta08', 'v2.2.3-coworker-beta10', 'v2.2.3-coworker-beta09', 'v2.2.2-coworker-beta99', 'v2.9.0-beta01')
    $next = Get-CoworkerReleaseSelection -PublishedTags $published
    Expect ($next.Target -ceq 'v2.2.3-coworker-beta11' -and $next.Source -ceq 'v2.2.3-coworker-beta10') "next: $($next.Source) to $($next.Target)"
    $named = Get-CoworkerReleaseSelection -PublishedTags $published -Tag 'v2.2.3-coworker-beta10'
    Expect ($named.Target -ceq 'v2.2.3-coworker-beta10' -and $named.Source -ceq 'v2.2.3-coworker-beta09') "named: $($named.Source) to $($named.Target)"
    $newBase = Get-CoworkerReleaseSelection -PublishedTags $published -Tag 'v2.10.0-coworker-beta01'
    Expect ($newBase.Source -ceq 'v2.2.3-coworker-beta10') "new base: $($newBase.Source)"
    Expect-Throw { Get-CoworkerReleaseSelection -PublishedTags $published -Tag 'v2.2.2-coworker-beta01' } 'no published coworker beta below'
    Expect-Throw { Get-CoworkerReleaseSelection -PublishedTags @('v2.9.0-beta01') } 'no published coworker beta'
    Expect-Throw { Get-CoworkerReleaseSelection -PublishedTags @('v2.2.3-coworker-beta99') } 'no next beta'
}

Check 'pair generation: the single entry takes the tags and the hashes of the source ZIP' {
    $work = Join-Path $script:holdRecordRoot 'pair'
    New-Item -ItemType Directory -Path $work | Out-Null
    $manager = Join-Path $work 'Manage-CoworkerKeeper.ps1'
    Copy-Item -LiteralPath (Join-Path $windowsDir 'Manage-CoworkerKeeper.ps1') -Destination $manager
    $before = [IO.File]::ReadAllText($manager)
    $keys = @($script:realPairs[0].SourceInventory.Keys)
    $zip = Join-Path $work 'source.zip'
    $expected = @{}
    $archive = [IO.Compression.ZipFile]::Open($zip, 'Create')
    try {
        foreach ($key in @($keys) + @('coworker-deploy/Manage-CoworkerKeeper.ps1', 'README.md')) {
            $bytes = [Text.Encoding]::UTF8.GetBytes("content of $key")
            $stream = $archive.CreateEntry("top/$key").Open()
            try { $stream.Write($bytes, 0, $bytes.Length) } finally { $stream.Dispose() }
            $expected[$key] = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
        }
    }
    finally { $archive.Dispose() }
    Set-CoworkerTestedReleasePair -ManagerPath $manager -SourceZip $zip -SourceTag 'v2.2.3-coworker-beta41' -TargetTag 'v2.2.3-coworker-beta42'
    $written = [IO.File]::ReadAllText($manager)
    $block = [regex]::Match($written, '(?ms)^\$script:ManagerTestedReleasePairs = @\(.*?^\)').Value
    $pairs = @(& ([scriptblock]::Create($block + "`n`$script:ManagerTestedReleasePairs")))
    Expect ($pairs.Count -eq 1 -and $pairs[0].SourceTag -ceq 'v2.2.3-coworker-beta41' -and $pairs[0].TargetTag -ceq 'v2.2.3-coworker-beta42') 'tags not written'
    Expect ($pairs[0].SourceInventory.Count -eq 12) "$($pairs[0].SourceInventory.Count) files"
    foreach ($key in $keys) { Expect ($pairs[0].SourceInventory[$key] -ceq $expected[$key]) "hash of $key" }
    $strip = { param($Text) $Text -replace '[0-9a-f]{64}', 'H' -replace 'v2\.2\.3-coworker-beta\d\d', 'T' }
    Expect ((& $strip $written) -ceq (& $strip $before)) 'more than the tags and hashes changed'

    $short = Join-Path $work 'short.zip'
    Copy-Item -LiteralPath $zip -Destination $short
    $archive = [IO.Compression.ZipFile]::Open($short, 'Update')
    try { $archive.GetEntry("top/$($keys[0])").Delete() } finally { $archive.Dispose() }
    Expect-Throw { Set-CoworkerTestedReleasePair -ManagerPath $manager -SourceZip $short -SourceTag 'v2.2.3-coworker-beta43' -TargetTag 'v2.2.3-coworker-beta44' } 'installable files'
    Expect ([IO.File]::ReadAllText($manager) -ceq $written) 'a refused ZIP changed the manager'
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

Check 'menu: upgrade is enabled for a running Upgradable install, and refused when already current or stopped' {
    Set-TestedPairs @($testedPair)
    $status = New-MaintenanceStatus $upgradable
    Expect ($status.State -ceq 'Upgradable') "state $($status.State)"
    $actions = Get-CoworkerMenuActions -Status $status -CurrentTag 'v1.1.0'
    Expect ((Get-ActionById $actions 'upgrade').Enabled) 'upgrade not enabled for an Upgradable install'
    $current = Get-CoworkerMenuActions -Status (New-MaintenanceStatus @{ ServiceRunning = $true }) -CurrentTag 'v1.1.0'
    Expect ((Get-ActionById $current 'upgrade').Reason -ceq (Get-CoworkerText -Key 'maint.alreadyCurrent')) 'current install did not say no upgrade is needed'
    $stoppedStatus = New-MaintenanceStatus ($upgradable + @{} )
    $stoppedStatus.ServiceRunning = $false
    $stopped = Get-CoworkerMenuActions -Status $stoppedStatus -CurrentTag 'v1.1.0'
    Expect ((Get-ActionById $stopped 'upgrade').Reason -ceq (Get-CoworkerText -Key 'maint.stopped')) 'stopped keeper reason does not say to start the service'
    $unknown = Get-CoworkerMenuActions -Status (New-MaintenanceStatus @{ ServiceRunning = $true; TrustState = 'Untrusted'; TrustReasonKey = 'trust.keeperHash' }) -CurrentTag 'v1.1.0'
    $reason = (Get-ActionById $unknown 'upgrade').Reason
    Expect ((Get-ActionById $unknown 'upgrade').Enabled -eq $false -and $reason.Contains('v1.0.0')) "unsupported version reason was '$reason'"
    Set-TestedPairs @()
}

Check 'text: a refusal states that nothing changed exactly once, whatever the inner message language' {
    # Persian phrases come from the catalog or code points, so this file stays ASCII.
    $done = -join [char[]]@(0x0627, 0x0646, 0x062C, 0x0627, 0x0645)
    $given = -join [char[]]@(0x062F, 0x0627, 0x062F, 0x0647)
    $drift = Get-CoworkerText -Key 'drift.values' -Language 'fa'
    $anyChange = [regex]::Match($drift, "(\S+ \S+) $given (\S+)\.")
    Expect $anyChange.Success 'drift.values no longer carries the Persian sentence'
    $phrase = 'nothing was changed|no change was made|' + $anyChange.Groups[1].Value + " ($given|$done) " + $anyChange.Groups[2].Value
    $inners = @(
        'The package cannot be held safely; nothing was changed.'
        'NOTHING WAS CHANGED.'
        'Another Coworker Keeper deployment operation holds the machine-wide lock (Global\CoworkerKeeper). Wait for it to finish, then retry. No change was made.'
        (Get-CoworkerText -Key 'drift.values' -Language 'en')
        (Get-CoworkerText -Key 'plugin.keyRejected' -Language 'en')
        $drift
        (Get-CoworkerText -Key 'plugin.keyRejected' -Language 'fa')
        ($anyChange.Groups[1].Value + " $done " + $anyChange.Groups[2].Value + '.')
    )
    foreach ($key in @('install.refused', 'maint.refused', 'remove.refused')) {
        foreach ($language in @('fa', 'en')) {
            foreach ($inner in $inners) {
                $text = Get-CoworkerText -Key $key -Arguments @($inner) -Language $language
                $count = [regex]::Matches($text, $phrase, 'IgnoreCase').Count
                Expect ($count -eq 1 -and $text.EndsWith($inner)) "$key ($language) stated it $count times: '$text'"
            }
            $plain = Get-CoworkerText -Key $key -Arguments @('Boom.') -Language $language
            $full = $script:CoworkerTextCatalog[$key][$language] -f 'Boom.'
            Expect ($plain -ceq $full) "$key ($language) changed a plain refusal: '$plain'"
        }
    }
    $other = Get-CoworkerText -Key 'loc.refused' -Arguments @('Nothing was changed.') -Language 'en'
    Expect ($other -ceq 'Refused: Nothing was changed.') "another key changed: '$other'"
}

Check 'state: Upgradable names the Upgrade item and Interrupted names the Recover item, in fa and en' {
    foreach ($language in @('fa', 'en')) {
        Expect ((Get-CoworkerText -Key 'state.Upgradable' -Language $language) -ne '') "no state text for $language"
        Expect ((Get-CoworkerText -Key 'next.Upgradable' -Language $language).Contains((Get-CoworkerText -Key 'menu.upgrade' -Language $language))) "next.Upgradable ($language) does not name Upgrade"
        Expect ((Get-CoworkerText -Key 'next.Interrupted' -Language $language).Contains((Get-CoworkerText -Key 'menu.recover' -Language $language))) "next.Interrupted ($language) does not name Recover"
        foreach ($key in @('upgrade.summary', 'maint.rolledBack', 'maint.needsRecover', 'maint.unsupportedSource', 'recover.done', 'recover.retryUpgrade', 'maint.recoverUnknownVersion')) {
            Expect ($script:CoworkerTextCatalog[$key].ContainsKey('fa') -and $script:CoworkerTextCatalog[$key].ContainsKey('en')) "$key lacks fa or en"
        }
    }
}

Check 'menu: recovery is enabled only for an interrupted journal, and no other maintenance row exists' {
    Set-TestedPairs @()
    $interrupted = Get-CoworkerMenuActions -Status (New-MaintenanceStatus @{ JournalState = 'Present'; JournalOperation = 'upgrade' }) -CurrentTag 'v1.1.0'
    Expect ((Get-ActionById $interrupted 'recover').Enabled) 'recovery not enabled for an interrupted journal'
    $clean = Get-CoworkerMenuActions -Status (New-MaintenanceStatus @{ ServiceRunning = $true }) -CurrentTag 'v1.1.0'
    Expect (-not (Get-ActionById $clean 'recover').Enabled) 'recovery enabled without a journal'
    Expect ((@($clean.Id) -join ',') -ceq 'status,install,verify,pricing,plugin,adopt,remove,upgrade,recover,exit') "menu ids: $(@($clean.Id) -join ',')"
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
    param([string] $AppRoot = $layout.AppRoot, [pscustomobject] $InstalledPackage = $sourcePackage)
    Reset-MaintenanceMocks
    Set-TestedPairs @($testedPair)
    Set-InstalledRelease -AppRoot $AppRoot -Package $InstalledPackage
    $script:mock.AppRoot = $AppRoot
    $script:mock.InstallAction = {
        param($arguments)
        Set-InstalledRelease -AppRoot $script:mock.AppRoot -Package $targetPackage
    }
}

# Runs the upgrade operation and returns its exit code plus everything it printed.
function Invoke-Upgrade {
    param([string[]] $Answers = @('UPGRADE'))
    foreach ($answer in $Answers) { $script:mock.Answers.Enqueue($answer) }
    $generation = Get-CoworkerTrustedGeneration -Package $targetPackage
    $output = & { Invoke-CoworkerUpgradeOperation -Package $targetPackage -Generation $generation -Layout $layout } *>&1
    $codes = @($output | Where-Object { $_ -is [int] })
    return [pscustomobject]@{ Code = $(if ($codes.Count -eq 1) { $codes[0] } else { -1 }); Text = (($output | ForEach-Object { [string]$_ }) -join "`n") }
}

Check 'upgrade: one typed word, no secret, no path, no web request, and the receipt follows the new package' {
    Set-UpgradeScenario
    $script:mock.Receipt = [pscustomobject]@{ Schema = 1; Owner = 'x'; State = 'completed'; Operation = 'install'; Tag = 'v1.0.0'; PackageSha256 = ('0' * 64) }
    $result = Invoke-Upgrade
    Expect ($result.Code -eq 0) "exit code $($result.Code): $($result.Text)"
    Expect ($script:mock.Prompts.Count -eq 1 -and $script:mock.Prompts[0] -ceq (Get-CoworkerText -Key 'maint.upgradeQ')) "prompts: $($script:mock.Prompts -join ' | ')"
    Expect (@($script:mock.Events | Where-Object { $_ -in @('secret', 'probe', 'web') }).Count -eq 0) "events: $($script:mock.Events -join ',')"
    Expect ($result.Text.Contains('v1.0.0') -and $result.Text.Contains('v1.1.0')) 'summary does not name both versions'
    Expect ($script:mock.InstallCalls.Count -eq 1) "upgrade script calls: $($script:mock.InstallCalls.Count)"
    $call = $script:mock.InstallCalls[0]
    Expect ($call.ScriptPath -ceq (Join-Path $targetPackage.BundleDir 'Upgrade-CoworkerKeeper.ps1')) 'upgrade did not run from the verified target bundle'
    Expect ($call.Arguments['KeeperZipPath'] -ceq $targetPackage.ZipPath -and $call.Arguments['KeeperSha256'] -ceq $targetPackage.Sha256) 'upgrade was not given the verified target ZIP and hash'
    Expect ($call.Arguments['ParserPath'] -ceq (Join-Path $targetPackage.BundleDir 'coworker-deploy-parser.exe')) 'upgrade parser is not the bundled parser'
    Expect (-not $call.Arguments.ContainsKey('PricingModel')) 'upgrade was given a pricing model'
    Expect ($script:mock.VerifyCalls.Count -eq 1 -and $script:mock.VerifyCalls[0].Model -ceq '') 'post-upgrade verification was wrong'
    Expect ($script:mock.ReceiptWrites.Count -eq 1 -and $script:mock.ReceiptWrites[0].Tag -ceq 'v1.1.0' -and $script:mock.ReceiptWrites[0].PackageSha256 -ceq $targetPackage.Sha256) 'receipt was not updated'
    Expect ($script:mock.LockDepth -eq 0) 'lock not released'
}

Check 'upgrade: warnings from the upgrade reach the owner, and an unproven mirror is not a full pass' {
    Set-UpgradeScenario
    $script:mock.InstallLines = @('  PASS  one', '  WARN  port 8319 is not reachable', '  WARN  mirror copies every table from the main keeper - quota_cycles (failed: sync)')
    $result = Invoke-Upgrade
    Expect ($result.Code -eq 0) "exit code $($result.Code): $($result.Text)"
    foreach ($text in @((Get-CoworkerText -Key 'maint.upgradeWarnings'), 'port 8319 is not reachable', 'quota_cycles (failed: sync)', (Get-CoworkerText -Key 'maint.upgradeMirrorUnconfirmed'))) {
        Expect ($result.Text.Contains($text)) "missing '$text' in: $($result.Text)"
    }
    Expect (-not $result.Text.Contains('PASS  one') -and -not $result.Text.Contains((Get-CoworkerText -Key 'maint.upgradeDone'))) "claimed a full pass: $($result.Text)"
    Expect ($script:mock.VerifyCalls[0].MirrorUnconfirmed) 'verification may still claim all checks passed'
    foreach ($key in @('maint.upgradeWarnings', 'maint.upgradeMirrorUnconfirmed')) {
        Expect ($script:CoworkerTextCatalog[$key].ContainsKey('fa') -and $script:CoworkerTextCatalog[$key].ContainsKey('en')) "$key lacks fa or en"
    }
}

Check 'upgrade: a failed later check keeps the new version, reports pending verification and exits 3' {
    Set-UpgradeScenario
    $script:mock.VerifyResults.Enqueue($false)
    $result = Invoke-Upgrade
    Expect ($result.Code -eq 3) "exit code $($result.Code)"
    Expect ($script:mock.InstallCalls.Count -eq 1) 'something ran after the failed check'
    Expect ($result.Text.Contains((Get-CoworkerText -Key 'install.verifyPending'))) 'pending verification text missing'
}

Check 'upgrade: a changed installed byte in any of the twelve files refuses before any write' {
    foreach ($leaf in @('cpa-usage-keeper.exe', 'coworker-deploy-parser.exe', 'winsw.exe') + $installedScripts) {
        Set-UpgradeScenario
        [IO.File]::AppendAllText((Join-Path $layout.AppRoot $leaf), 'x')
        $result = Invoke-Upgrade
        Expect ($result.Code -eq 1) "$leaf exit code $($result.Code)"
        Expect ($script:mock.InstallCalls.Count -eq 0 -and $script:mock.Prompts.Count -eq 0) "$leaf was not refused before the prompt"
    }
}

Check 'upgrade: declining the typed word changes nothing' {
    Set-UpgradeScenario
    $result = Invoke-Upgrade -Answers @('no', 'no', 'no')
    Expect ($result.Code -eq 0 -and $script:mock.InstallCalls.Count -eq 0) "exit code $($result.Code)"
}

Check 'upgrade: drift under the lock stops before the first write' {
    Set-UpgradeScenario
    $script:mock.OnLock = { [IO.File]::AppendAllText((Join-Path $layout.AppRoot 'Upgrade-CoworkerKeeper.ps1'), 'x') }
    $result = Invoke-Upgrade
    Expect ($result.Code -eq 1 -and $script:mock.InstallCalls.Count -eq 0) "exit code $($result.Code)"
}

Check 'upgrade: a preflight refusal that changes nothing exits 1' {
    Set-UpgradeScenario
    $script:mock.InstallAction = { throw "install script failed: deployment gates failed`n  FAIL  Main health" }
    $result = Invoke-Upgrade
    Expect ($result.Code -eq 1) "exit code $($result.Code)"
    Expect ($result.Text.Contains('FAIL  Main health')) 'failing gate line not shown'
}

Check 'upgrade: an undone upgrade says the previous version runs, shows the gate line and exits 3' {
    Set-UpgradeScenario
    $script:mock.InstallAction = { throw "Upgrade rolled back: gates failed`n  FAIL  mirror quota_cycles" }
    $result = Invoke-Upgrade
    Expect ($result.Code -eq 3) "exit code $($result.Code)"
    Expect ($result.Text.Contains('FAIL  mirror quota_cycles') -and $result.Text.Contains('v1.0.0 is running')) "text: $($result.Text)"
}

Check 'upgrade: an undone claim without a proven running previous version exits 2' {
    Set-UpgradeScenario
    $script:mock.InstallAction = { $script:mock.Running = $false; throw 'Upgrade rolled back: gates failed' }
    $result = Invoke-Upgrade
    Expect ($result.Code -eq 2) "exit code $($result.Code)"
}

Check 'upgrade: a failure that leaves a journal says to choose Recover and exits 2' {
    Set-UpgradeScenario
    $script:mock.InstallAction = {
        $script:mock.Journal = [pscustomobject]@{ Operation = 'upgrade'; Fields = @{ status = 'in-progress' } }
        throw 'Upgrade rolled back: restore did not finish'
    }
    $result = Invoke-Upgrade
    Expect ($result.Code -eq 2) "exit code $($result.Code)"
    Expect ($result.Text.Contains((Get-CoworkerText -Key 'menu.recover'))) 'Recover item not named'
}

Check 'upgrade: no tested pair blocks before any prompt through the menu' {
    Set-UpgradeScenario
    Set-TestedPairs @()
    $output = & { Invoke-MenuOperation -ActionId 'upgrade' -Package $targetPackage -Answers @() } *>&1
    Expect (($output | Out-String).Contains((Get-CoworkerText -Key 'menu.unavailable' -Arguments @('')).Trim())) 'menu.unavailable not printed for the disabled upgrade'
    Expect ($script:mock.InstallCalls.Count -eq 0) 'upgrade ran without a tested pair'
}

Check 'install script boundary: FAIL lines join the error and the rolled-back prefix stays first' {
    $stub = Join-Path $tempRoot 'failing-upgrade.ps1'
    [IO.File]::WriteAllText($stub, "param([string] `$Message)`nWrite-Host '  PASS  one'`nWrite-Host '  FAIL  gate two'`nthrow `$Message`n")
    $messages = foreach ($text in @('Upgrade rolled back: gates failed', 'preflight failed')) {
        try { & $script:realInstallScript -ScriptPath $stub -Arguments @{ Message = $text } | Out-Null } catch { $_.Exception.Message }
    }
    Expect ($messages[0].StartsWith('Upgrade rolled back: gates failed') -and $messages[0].Contains('FAIL  gate two')) "got '$($messages[0])'"
    Expect ($messages[1].StartsWith('install script failed: preflight failed') -and -not $messages[1].Contains('PASS  one')) "got '$($messages[1])'"
}

Check 'verification gate accepts no pricing model' {
    $bundle = Join-Path $tempRoot 'gate-bundle'
    New-Item -ItemType Directory -Path $bundle -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $bundle 'Test-CoworkerKeeperDeployment.ps1'), "param([string] `$PricingModel)`nWrite-Host `"model-bound=`$(`$PSBoundParameters.ContainsKey('PricingModel'))`"`n")
    $gate = & $script:realKeeperGate -BundleDir $bundle
    Expect ($gate.ExitCode -eq 0 -and ($gate.Output -join "`n").Contains('model-bound=False')) "output: $($gate.Output -join ' ')"
}

# The manager runs in a child script scope below a script that holds the launcher's variables, as it
# does in production. Only host boundaries are replaced; status, trust and pins are the real code.
Check 'upgrade from a manager started with & below the launcher variables' {
    $callLayout = New-MaintenanceLayout -Root (Join-Path $tempRoot 'call-operator')
    Set-UpgradeScenario -AppRoot $callLayout.AppRoot
    $inner = Join-Path $tempRoot 'inner.ps1'
    [IO.File]::WriteAllText($inner, @'
param($ManagerPath, $IsolationPath, $Package, $Layout, $Pair, $Target, $FixtureWinSw)
. $ManagerPath
. $IsolationPath
$script:CoworkerActiveLanguage = 'en'
$script:WinSWSha256 = $FixtureWinSw
$script:ManagerTestedReleasePairs = @($Pair)
$script:installed = $false
function Test-CoworkerServicePresence { 'Present' }
function Get-CoworkerServiceRunState { param($ServiceName) 'Running' }
function Get-CoworkerJournal { $null }
function Enter-CoworkerOperationLock { }
function Exit-CoworkerOperationLock { }
function Get-CoworkerInstalledKeeperIdentity {
    param($Layout)
    return [pscustomobject]@{
        ServiceFound = $true; PathName = '"' + (Join-Path $Layout.AppRoot 'winsw.exe') + '"'; StartName = $script:CoworkerServiceIdentity
        WinSwSha256 = $FixtureWinSw; KeeperSha256 = (Get-FileHash -LiteralPath (Join-Path $Layout.AppRoot 'cpa-usage-keeper.exe')).Hash.ToLowerInvariant()
    }
}
function Read-CoworkerLine { param($Prompt) 'UPGRADE' }
function Invoke-CoworkerInstallScript {
    param($ScriptPath, $Arguments)
    Copy-Item -LiteralPath (Join-Path $Target.Root 'cpa-usage-keeper.exe') -Destination $Layout.AppRoot -Force
    foreach ($file in Get-ChildItem -LiteralPath $Target.BundleDir -Filter '*.ps1') {
        if ($file.Name -ne 'Manage-CoworkerKeeper.ps1') { Copy-Item -LiteralPath $file.FullName -Destination $Layout.AppRoot -Force }
    }
}
function Invoke-CoworkerVerificationRun { [pscustomobject]@{ Passed = $true } }
Invoke-CoworkerUpgradeOperation -Package $Package -Generation (Get-CoworkerTrustedGeneration -Package $Package) -Layout $Layout
'@)
    $outer = Join-Path $tempRoot 'outer.ps1'
    [IO.File]::WriteAllText($outer, "param(`$Launcher, `$Inner, `$Arguments)`n. `$Launcher`n& `$Inner @Arguments`n")
    $output = & $outer -Launcher $launcherPath -Inner $inner -Arguments @{
        ManagerPath = (Join-Path $windowsDir 'Manage-CoworkerKeeper.ps1'); IsolationPath = (Join-Path $PSScriptRoot 'Use-IsolatedCoworkerState.ps1')
        Package = $targetPackage; Layout = $callLayout; Pair = $testedPair; Target = $targetPackage
        FixtureWinSw = $script:winswSha256
    } *>&1
    $codes = @($output | Where-Object { $_ -is [int] })
    Expect ($codes.Count -eq 1 -and $codes[0] -eq 0) "output: $(($output | ForEach-Object { [string]$_ }) -join ' | ')"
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

# ---------------------------------------------------------------------------
# Interrupted recovery: the service identity and the recovery point are proven, not the installed files
# ---------------------------------------------------------------------------

# Installed starts as the package (new exe and scripts); the recovery point holds the pinned source.
function New-JournalRecoveryFixture {
    param(
        [string] $Name,
        [string] $Phase,
        [pscustomobject] $Installed = $targetPackage,
        [string] $PointName = '20261215-120000',
        [string] $PointVersion = 'v1.0.0',
        [switch] $NoRecordedPoint,
        [switch] $Tampered
    )
    $recLayout = New-MaintenanceLayout -Root (Join-Path $tempRoot $Name)
    Reset-MaintenanceMocks
    Set-TestedPairs @($testedPair)
    Set-InstalledRelease -AppRoot $recLayout.AppRoot -Package $Installed
    $pointDirectory = New-RecoveryPoint -AppRoot $recLayout.AppRoot -Name $PointName -Version $PointVersion -Package $sourcePackage
    if ($Tampered) { [IO.File]::WriteAllText((Join-Path $pointDirectory 'scripts-backup/Rollback-CoworkerKeeper.ps1'), 'tampered point script') }
    $fields = @{ status = 'in-progress'; staged_version = 'v1.1.0' }
    if ($Phase) { $fields['phase'] = $Phase }
    if (-not $NoRecordedPoint) { $fields['recovery_dir'] = $pointDirectory }
    $script:mock.Running = $false
    $script:mock.Journal = [pscustomobject]@{ Operation = 'upgrade'; Fields = $fields }
    $script:mock.AppRoot = $recLayout.AppRoot
    $script:mock.InstallAction = { param($arguments) if ($arguments.ContainsKey('RecoverInterrupted')) { $script:mock.Journal = $null; $script:mock.Running = $true } }
    return $recLayout
}

function Invoke-JournalRecovery {
    param([pscustomobject] $RecLayout, [string[]] $Answers = @('RECOVER'))
    foreach ($answer in $Answers) { $script:mock.Answers.Enqueue($answer) }
    $generation = Get-CoworkerTrustedGeneration -Package $targetPackage
    $output = & { Invoke-CoworkerRecoveryOperation -Package $targetPackage -Generation $generation -Layout $RecLayout } *>&1
    $codes = @($output | Where-Object { $_ -is [int] })
    return [pscustomobject]@{ Code = $(if ($codes.Count -eq 1) { $codes[0] } else { -1 }); Text = (($output | ForEach-Object { [string]$_ }) -join "`n") }
}

function Expect-Recovered {
    param($Result, [string] $Label)
    Expect ($Result.Code -eq 0) "$Label exit code $($Result.Code): $($Result.Text)"
    Expect ($script:mock.InstallCalls.Count -eq 1 -and $script:mock.InstallCalls[0].Arguments['RecoverInterrupted'] -eq $true) "$Label did not dispatch the journal restore"
    Expect ($script:mock.InstallCalls[0].ScriptPath -ceq (Join-Path $targetPackage.BundleDir 'Rollback-CoworkerKeeper.ps1')) "$Label did not run the verified Rollback script"
    Expect ($script:mock.Prompts.Count -eq 1 -and $script:mock.Prompts[0] -ceq (Get-CoworkerText -Key 'maint.recoverQ')) "$Label prompts: $($script:mock.Prompts -join ' | ')"
}

Check 'recovery: a new exe with old scripts is restored from the pinned source point, and Upgrade can be retried' {
    $recLayout = New-JournalRecoveryFixture -Name 'recovery-mixed' -Phase 'binary-swapped'
    Copy-Item -LiteralPath (Join-Path $sourcePackage.BundleDir 'Upgrade-CoworkerKeeper.ps1') -Destination $recLayout.AppRoot -Force
    $script:mock.InstallAction = {
        param($arguments)
        Set-InstalledRelease -AppRoot $script:mock.AppRoot -Package $sourcePackage
        $script:mock.Journal = $null
        $script:mock.Running = $true
    }
    $result = Invoke-JournalRecovery -RecLayout $recLayout
    Expect-Recovered $result 'mixed'
    Expect ($result.Text.Contains((Get-CoworkerText -Key 'recover.done' -Arguments @('v1.0.0'))) -and $result.Text.Contains((Get-CoworkerText -Key 'recover.retryUpgrade'))) "text: $($result.Text)"
}

Check 'recovery: a truncated script and a failed script refresh are recovered' {
    foreach ($phase in @('binary-swapped', 'scripts-refresh-failed')) {
        $recLayout = New-JournalRecoveryFixture -Name "recovery-truncated-$phase" -Phase $phase
        [IO.File]::WriteAllText((Join-Path $recLayout.AppRoot 'Upgrade-CoworkerKeeper.ps1'), 'synth')
        Expect-Recovered (Invoke-JournalRecovery -RecLayout $recLayout) $phase
    }
}

Check 'recovery: stages that restore nothing accept the package or a pinned source exe' {
    $recLayout = New-JournalRecoveryFixture -Name 'recovery-writer-stopped' -Phase 'writer-stopped' -Installed $sourcePackage -NoRecordedPoint
    Expect-Recovered (Invoke-JournalRecovery -RecLayout $recLayout) 'writer-stopped'
    $recLayout = New-JournalRecoveryFixture -Name 'recovery-finalize' -Phase 'scripts-refreshed' -NoRecordedPoint
    $result = Invoke-JournalRecovery -RecLayout $recLayout
    Expect-Recovered $result 'scripts-refreshed'
    Expect ($result.Text.Contains((Get-CoworkerText -Key 'recover.done' -Arguments @('v1.1.0'))) -and -not $result.Text.Contains((Get-CoworkerText -Key 'recover.retryUpgrade'))) "text: $($result.Text)"
}

Check 'recovery: scripts-refreshed with the old exe, or an exe of no known release, is refused' {
    $recLayout = New-JournalRecoveryFixture -Name 'recovery-finalize-old' -Phase 'scripts-refreshed' -Installed $sourcePackage -NoRecordedPoint
    $result = Invoke-JournalRecovery -RecLayout $recLayout
    Expect ($result.Code -eq 1 -and $script:mock.InstallCalls.Count -eq 0) "old exe exit code $($result.Code)"
    $recLayout = New-JournalRecoveryFixture -Name 'recovery-unknown-exe' -Phase 'writer-stopped' -NoRecordedPoint
    Set-InstalledKeeper -KeeperSha256 ('e' * 64) -AppRoot $recLayout.AppRoot
    $result = Invoke-JournalRecovery -RecLayout $recLayout
    Expect ($result.Code -eq 1 -and $script:mock.InstallCalls.Count -eq 0) "unknown exe exit code $($result.Code)"
    Expect ($result.Text.Contains((Get-CoworkerText -Key 'maint.recoverUnknownVersion' -Arguments @('v1.1.0')))) "text: $($result.Text)"
}

Check 'recovery: a point of an unknown release is refused naming the installer to use' {
    $recLayout = New-JournalRecoveryFixture -Name 'recovery-unknown-point' -Phase 'binary-swapped' -PointVersion 'v0.9.0'
    $result = Invoke-JournalRecovery -RecLayout $recLayout
    Expect ($result.Code -eq 1 -and $script:mock.InstallCalls.Count -eq 0) "exit code $($result.Code)"
    Expect ($result.Text.Contains((Get-CoworkerText -Key 'maint.recoverUnknownVersion' -Arguments @('v1.1.0')))) "text: $($result.Text)"
}

Check 'recovery: an altered recovery point is refused, and never substituted' {
    $recLayout = New-JournalRecoveryFixture -Name 'recovery-tampered' -Phase 'binary-swapped' -Tampered
    New-RecoveryPoint -AppRoot $recLayout.AppRoot -Name '20261214-090000' -Version 'v1.0.0' -Package $sourcePackage | Out-Null
    $result = Invoke-JournalRecovery -RecLayout $recLayout
    Expect ($result.Code -eq 1 -and $script:mock.InstallCalls.Count -eq 0) "exit code $($result.Code)"
}

Check 'recovery: an altered winsw.exe or a foreign service identity is refused' {
    foreach ($case in @('winsw', 'path', 'account')) {
        $recLayout = New-JournalRecoveryFixture -Name "recovery-identity-$case" -Phase 'binary-swapped'
        if ($case -eq 'winsw') { $script:mock.Identity.WinSwSha256 = ('d' * 64) }
        if ($case -eq 'path') { $script:mock.Identity.PathName = '"C:\other\winsw.exe"' }
        if ($case -eq 'account') { $script:mock.Identity.StartName = 'LocalSystem' }
        $result = Invoke-JournalRecovery -RecLayout $recLayout
        Expect ($result.Code -eq 1 -and $script:mock.InstallCalls.Count -eq 0 -and $script:mock.Prompts.Count -eq 0) "$case exit code $($result.Code)"
    }
}

Check 'recovery: a point changed after review and before the lock is refused under the lock' {
    $recLayout = New-JournalRecoveryFixture -Name 'recovery-under-lock' -Phase 'binary-swapped'
    $changedScript = Join-Path (Join-Path (Join-Path $recLayout.AppRoot 'versions') '20261215-120000') 'scripts-backup/Rollback-CoworkerKeeper.ps1'
    $script:mock.OnLock = { [IO.File]::WriteAllText($changedScript, 'changed under the lock') }
    $result = Invoke-JournalRecovery -RecLayout $recLayout
    $script:mock.OnLock = $null
    Expect ($result.Code -eq 1 -and $script:mock.InstallCalls.Count -eq 0) "exit code $($result.Code)"
}

Check 'recovery: a restoring or unrecognised stage without a recorded point is refused' {
    foreach ($phase in @('binary-swapped', 'future-unknown-phase')) {
        $recLayout = New-JournalRecoveryFixture -Name ("recovery-nopoint-" + $phase) -Phase $phase -NoRecordedPoint
        $result = Invoke-JournalRecovery -RecLayout $recLayout
        Expect ($result.Code -eq 1) "phase $phase exit code $($result.Code)"
        Expect ($script:mock.InstallCalls.Count -eq 0) "phase $phase restored without a recorded point"
    }
}

Check 'recovery: a recorded point outside the versions folder is refused' {
    $recLayout = New-JournalRecoveryFixture -Name 'recovery-outside' -Phase 'binary-swapped' -NoRecordedPoint
    $outside = New-RecoveryPoint -AppRoot (Join-Path $tempRoot 'recovery-elsewhere') -Name '20261215-120000' -Version 'v1.0.0' -Package $sourcePackage
    $script:mock.Journal.Fields['recovery_dir'] = $outside
    $result = Invoke-JournalRecovery -RecLayout $recLayout
    Expect ($result.Code -eq 1 -and $script:mock.InstallCalls.Count -eq 0) "exit code $($result.Code)"
}

Check 'every maintenance catalog key used by the new code exists' {
    foreach ($key in @(
            'menu.remove', 'menu.upgrade', 'menu.recover', 'maint.noTestedPair',
            'maint.refused', 'maint.failed', 'maint.changed', 'maint.fingerprint', 'maint.interrupted',
            'maint.alreadyCurrent', 'maint.notNewer', 'maint.stopped', 'maint.tagUnsupported', 'maint.channelUnsafe',
            'maint.inventoryIncomplete', 'maint.inventoryMismatch', 'maint.recoveryNoProvenance', 'maint.recoveryTampered',
            'maint.upgradeQ', 'maint.upgradeDone', 'maint.journalNoPoint',
            'maint.pointNotJournal', 'maint.recoverPoint', 'maint.noJournal', 'maint.recoverNotProven', 'maint.recoverJournal',
            'maint.proofSame', 'maint.proofSource', 'maint.recoverQ',
            'remove.journalPending', 'remove.summary', 'remove.keepsData',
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
