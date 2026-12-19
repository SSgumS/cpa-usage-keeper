<#
.SYNOPSIS
    Offline tests for the guided Coworker Keeper controller (Manage-CoworkerKeeper.ps1).
    Pure helpers run against the real code. Host boundaries (services, firewall cmdlets,
    ACL fingerprints, adapters, lock, prompts, pricing, health and the gate) are mocked, so
    the suite runs the same on any host. The installer runs as a stub built from the real
    installer's parameter block, so splatted names are bound for real. Files go only under a
    temp directory.

.EXAMPLE
    pwsh -NoProfile -NonInteractive -File deploy/coworker/windows/tests/Test-CoworkerGuidedDeployment.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$windowsDir = Split-Path -Parent $PSScriptRoot
. (Join-Path $windowsDir 'Manage-CoworkerKeeper.ps1')

# The plugin hold record sits under the app root on the system drive. Point it at a temp folder so the
# menu gate never reads that drive; this suite never creates a hold record.
$script:holdRecordRoot = Join-Path ([IO.Path]::GetTempPath()) ('coworker-guided-hold-' + [guid]::NewGuid().ToString('N'))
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

$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ("coworker-guided-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tempRoot | Out-Null

function New-SqliteFixture {
    param([string] $Path, [string] $Tail = '')
    New-Item -ItemType Directory -Path (Split-Path -Parent $Path) -Force | Out-Null
    [IO.File]::WriteAllBytes($Path, [System.Text.Encoding]::ASCII.GetBytes("SQLite format 3`0" + $Tail))
    return $Path
}

function New-TestLayout {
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

# The installer stub keeps the REAL parameter block (so splatted names bind for real) and
# records what it was called with. Nothing else of the installer runs.
function New-InstallStubText {
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $windowsDir 'Install-CoworkerKeeper.ps1'), [ref]$null, [ref]$errors)
    $paramText = $ast.ParamBlock.Extent.Text
    $body = @'
__PARAMS__
$global:CoworkerStubInstallCalls.Add([pscustomobject]@{ Parameters = $PSBoundParameters; LockDepth = $global:CoworkerLockDepth })
if ($global:CoworkerStubInstallNoise) { Write-Output $global:CoworkerStubInstallNoise }
if ($global:CoworkerStubInstallFailure) { throw $global:CoworkerStubInstallFailure }
$global:CoworkerStubInstalled = $true
'@
    return $body.Replace('__PARAMS__', $paramText)
}

$script:gateStubText = @'
param([string] $PricingModel)
$global:CoworkerStubGateCalls.Add($PricingModel)
Write-Output 'PASS synthetic gate check'
Write-Output 'note OIDC_CLIENT_SECRET=CANARY-OIDC-5d2b'
if ($global:CoworkerStubGateExit -ne 0) { Write-Output 'FAIL synthetic gate check OIDC_CLIENT_SECRET=CANARY-OIDC-5d2b' }
exit $global:CoworkerStubGateExit
'@

function New-TestPackage {
    param([string] $Root)
    $staging = Join-Path $Root 'staging'
    New-Item -ItemType Directory -Path $staging -Force | Out-Null
    $pkgRoot = Join-Path $staging 'pkg'
    $bundle = Join-Path $pkgRoot 'coworker-deploy'
    New-Item -ItemType Directory -Path $bundle -Force | Out-Null
    $inventory = [System.Collections.Generic.List[object]]::new()
    $addEntry = {
        param([string] $RelativePath, [string] $Path)
        $inventory.Add([pscustomobject]@{
                RelativePath = $RelativePath
                Sha256       = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
                Length       = (Get-Item -LiteralPath $Path).Length
            })
    }
    foreach ($name in @($script:ManagerInstalledScriptNames) + @($script:ManagerReleaseOnlyName) + @($script:ManagerRequiredBundleBinaries)) {
        $path = Join-Path $bundle $name
        if ($name -eq 'Install-CoworkerKeeper.ps1') { [IO.File]::WriteAllText($path, (New-InstallStubText)) }
        elseif ($name -eq 'Test-CoworkerKeeperDeployment.ps1') { [IO.File]::WriteAllText($path, $script:gateStubText) }
        else { [IO.File]::WriteAllText($path, "synthetic $name") }
        & $addEntry "coworker-deploy/$name" $path
    }
    $keeper = Join-Path $pkgRoot $script:ManagerKeeperBinaryName
    [IO.File]::WriteAllText($keeper, 'synthetic keeper binary')
    & $addEntry $script:ManagerKeeperBinaryName $keeper
    $winswHash = (Get-FileHash -LiteralPath (Join-Path $bundle 'WinSW-x64.exe') -Algorithm SHA256).Hash.ToLowerInvariant()
    # Fixture WinSW is synthetic, so the pinned hash is replaced for this test process only.
    # The real pin is exercised by the pure trust checks, which run before any package is built.
    $script:WinSWSha256 = $winswHash
    return [pscustomobject]@{
        Tag              = 'v2.2.2-coworker-beta01'
        Sha256           = ('b' * 64)
        SourcePath       = (Join-Path $Root 'downloads/cpa.zip')
        ZipPath          = (Join-Path $staging 'cpa.zip')
        StagingDirectory = $staging
        Root             = $pkgRoot
        BundleDir        = $bundle
        Generation       = 'Current14'
        Inventory        = $inventory.ToArray()
    }
}

function New-StatusFixture {
    param([hashtable] $Overrides = @{})
    $values = [ordered]@{
        ServiceState = 'Absent'; ServiceRunning = $false; AppInstalled = $false; JournalState = 'None'
        JournalOperation = ''; ReceiptState = 'None'; ScopeState = 'Missing'; ScopeCanonical = ''
        IncumbentEnvPresent = $true; RetainedNames = @(); TrustState = 'NotApplicable'
        TrustReasonKey = 'trust.notInstalled'; AdoptionCandidate = $null
    }
    foreach ($key in $Overrides.Keys) { $values[$key] = $Overrides[$key] }
    $status = [pscustomobject]$values
    $status | Add-Member -NotePropertyName State -NotePropertyValue (Get-CoworkerManagerState -Status $status) -Force
    return $status
}

function New-TrustedIdentity {
    param([pscustomobject] $Layout, [pscustomobject] $Generation)
    return [pscustomobject]@{
        ServiceFound = $true
        PathName     = '"' + (Join-Path $Layout.AppRoot $script:ManagerInstalledWinSwName) + '"'
        StartName    = $script:CoworkerServiceIdentity
        WinSwPath    = (Join-Path $Layout.AppRoot $script:ManagerInstalledWinSwName)
        WinSwSha256  = $script:WinSWSha256
        KeeperSha256 = $Generation.KeeperSha256
    }
}

function New-FirewallRuleFixture {
    param(
        [string] $Name = 'CPAUsageKeeperCoworker-TCP8319',
        [string] $Direction = 'Inbound',
        [string] $Action = 'Allow',
        [string] $Enabled = 'True',
        [string] $Profile = 'Private',
        [string] $Protocol = 'TCP',
        [string] $LocalPort = '8319',
        [string[]] $RemoteAddress = @('192.168.10.20')
    )
    return [pscustomobject]@{
        Name          = $Name
        Direction     = $Direction
        Action        = $Action
        Enabled       = $Enabled
        Profile       = $Profile
        PortFilter        = [pscustomobject]@{ Protocol = $Protocol; LocalPort = @($LocalPort) }
        AddressFilter     = [pscustomobject]@{ RemoteAddress = $RemoteAddress }
        ApplicationFilter = [pscustomobject]@{ Program = 'Any' }
        ServiceFilter     = [pscustomobject]@{ Service = 'Any' }
    }
}

# ---------------------------------------------------------------------------
Write-Host 'Coworker guided deployment controller' -ForegroundColor Cyan

Check 'scope grammar: host, CIDR canonical, a-b range accepted within budget' {
    $host1 = ConvertTo-CoworkerNetworkScope -Text '192.168.10.20'
    Expect ($host1.Canonical -ceq '192.168.10.20' -and $host1.Count -eq 1) 'single host'
    $cidr = ConvertTo-CoworkerNetworkScope -Text '192.168.10.77/24'
    Expect ($cidr.Canonical -ceq '192.168.10.0/24' -and $cidr.Count -eq 256 -and $cidr.Last -eq '192.168.10.255') 'cidr canonical'
    $range = ConvertTo-CoworkerNetworkScope -Text '192.168.10.10-192.168.10.40'
    Expect ($range.Canonical -ceq '192.168.10.10-192.168.10.40' -and $range.Count -eq 31) 'range'
}

Check 'scope grammar: Any, wildcard, empty, oversized, malformed refused' {
    foreach ($bad in @('Any', 'any', '*', '', '0.0.0.0/0', '192.168.0.0/23', '10.0.0.1-10.0.2.0', '192.168.10.300', 'example.com')) {
        Expect-Throw { ConvertTo-CoworkerNetworkScope -Text $bad } '' | Out-Null
    }
}

Check 'subnet check: inside connected Private subnet passes; Public, outside or straddling fails' {
    $adapters = @([pscustomobject]@{ IPAddress = '192.168.10.5'; PrefixLength = 24; Category = 'Private' })
    Expect (Test-CoworkerScopeInConnectedPrivateSubnet -Scope (ConvertTo-CoworkerNetworkScope -Text '192.168.10.20') -Adapters $adapters).Ok 'inside subnet refused'
    Expect (-not (Test-CoworkerScopeInConnectedPrivateSubnet -Scope (ConvertTo-CoworkerNetworkScope -Text '192.168.11.20') -Adapters $adapters).Ok) 'outside subnet accepted'
    $publicAdapter = @([pscustomobject]@{ IPAddress = '192.168.10.5'; PrefixLength = 24; Category = 'Public' })
    Expect (-not (Test-CoworkerScopeInConnectedPrivateSubnet -Scope (ConvertTo-CoworkerNetworkScope -Text '192.168.10.20') -Adapters $publicAdapter).Ok) 'public profile accepted'
    $straddle = ConvertTo-CoworkerNetworkScope -Text '192.168.10.250-192.168.11.5'
    Expect (-not (Test-CoworkerScopeInConnectedPrivateSubnet -Scope $straddle -Adapters $adapters).Ok) 'straddling range accepted'
}

Check 'protected scope file: save, read back canonical; malformed, non-canonical, Any refused' {
    $dir = Join-Path $tempRoot 'protected-scope'
    $path = Join-Path $dir 'network-scope.json'
    Save-CoworkerProtectedNetworkScope -Scope (ConvertTo-CoworkerNetworkScope -Text '192.168.10.0/24') -Path $path
    Expect ((Read-CoworkerProtectedNetworkScope -Path $path).Canonical -ceq '192.168.10.0/24') 'round trip failed'
    [IO.File]::WriteAllText($path, '{"Schema":1,"Scope":"192.168.10.5/24"}')
    Expect-Throw { Read-CoworkerProtectedNetworkScope -Path $path } 'canonical'
    [IO.File]::WriteAllText($path, '{"Schema":1,"Scope":"Any"}')
    Expect-Throw { Read-CoworkerProtectedNetworkScope -Path $path } 'refused'
    [IO.File]::WriteAllText($path, 'not json')
    Expect-Throw { Read-CoworkerProtectedNetworkScope -Path $path } 'not valid JSON'
    Expect ($null -eq (Read-CoworkerProtectedNetworkScope -Path (Join-Path $dir 'absent.json'))) 'absent file should be null'
}

Check 'ownership receipt: round trip; foreign owner refused' {
    $path = Join-Path $tempRoot 'receipt' 'install-receipt.json'
    Write-CoworkerOwnershipReceipt -Receipt @{ State = 'intent'; ServiceName = 'CPAUsageKeeperCoworker' } -Path $path
    $receipt = Read-CoworkerOwnershipReceipt -Path $path
    Expect ($receipt.State -ceq 'intent' -and $receipt.Owner -ceq 'Manage-CoworkerKeeper') 'round trip failed'
    [IO.File]::WriteAllText($path, '{"Schema":1,"Owner":"Other"}')
    Expect-Throw { Read-CoworkerOwnershipReceipt -Path $path } 'owner'
}

# Pure trust rules against the REAL pinned WinSW hash. Runs before any fixture package
# replaces the pin for the offline flows below.
Check 'trust: exact service identity, quoted winsw path, pinned WinSW and keeper hash are required' {
    $layout = New-TestLayout -Root $tempRoot
    $generation = [pscustomobject]@{ WinSwSha256 = $script:WinSWSha256; KeeperSha256 = ('c' * 64) }
    $good = New-TrustedIdentity -Layout $layout -Generation $generation
    $good.KeeperSha256 = ('c' * 64)
    Expect ((Test-CoworkerInstalledKeeperTrust -Identity $good -Generation $generation -Layout $layout).Trusted) 'exact identity refused'
    $cases = @(
        @{ Key = 'trust.noService'; Mutate = { param($i) $i.ServiceFound = $false } }
        @{ Key = 'trust.pathName'; Mutate = { param($i) $i.PathName = (Join-Path $layout.AppRoot 'winsw.exe') } }
        @{ Key = 'trust.pathName'; Mutate = { param($i) $i.PathName = '"' + (Join-Path $layout.IncumbentAppRoot 'winsw.exe') + '"' } }
        @{ Key = 'trust.startName'; Mutate = { param($i) $i.StartName = 'LocalSystem' } }
        @{ Key = 'trust.winswHash'; Mutate = { param($i) $i.WinSwSha256 = ('d' * 64) } }
        @{ Key = 'trust.keeperHash'; Mutate = { param($i) $i.KeeperSha256 = ('d' * 64) } }
        @{ Key = 'trust.keeperHash'; Mutate = { param($i) $i.KeeperSha256 = '' } }
    )
    foreach ($case in $cases) {
        $identity = New-TrustedIdentity -Layout $layout -Generation $generation
        $identity.KeeperSha256 = ('c' * 64)
        & $case.Mutate $identity
        $result = Test-CoworkerInstalledKeeperTrust -Identity $identity -Generation $generation -Layout $layout
        Expect ((-not $result.Trusted) -and $result.ReasonKey -ceq $case.Key) "expected $($case.Key) got $($result.ReasonKey)"
    }
}

Check 'sanitizer: literal secrets and secret-shaped KEY=value redacted; ordinary values kept' {
    $clean = Get-CoworkerSanitizedText -Text 'token CANARY-MGMT-7f3a and OIDC_CLIENT_SECRET=CANARY-OIDC-5d2b; HTTPS_PROXY=http://proxy.invalid/' -Secrets @('CANARY-MGMT-7f3a')
    Expect (-not $clean.Contains('CANARY-MGMT-7f3a')) 'literal secret kept'
    Expect (-not $clean.Contains('CANARY-OIDC-5d2b')) 'secret-shaped key value kept'
    Expect ($clean.Contains('HTTPS_PROXY=http://proxy.invalid/')) 'ordinary value redacted'
    Expect ((Get-CoworkerSanitizedText -Text '' -Secrets @('x')) -eq '') 'empty text'
}

Check 'language: missing package language is fa; en accepted; others refused; fallback and unknown key rules hold' {
    Expect ((Resolve-CoworkerLanguage -Package ([pscustomobject]@{ Tag = 'x' })) -ceq 'fa') 'default not fa'
    Expect ((Resolve-CoworkerLanguage -Package ([pscustomobject]@{ Language = 'en' })) -ceq 'en') 'en refused'
    Expect-Throw { Resolve-CoworkerLanguage -Package ([pscustomobject]@{ Language = 'de' }) } 'not supported'
    Expect-Throw { Resolve-CoworkerLanguage -Package ([pscustomobject]@{ Language = 'EN' }) } 'not supported'
    Expect ((Get-CoworkerText -Key 'menu.exit' -Language 'en') -ceq 'Exit') 'english text wrong'
    Expect ((Get-CoworkerText -Key 'menu.exit' -Language 'fa') -cne 'Exit') 'persian text missing'
    Expect ((Get-CoworkerText -Key 'status.state' -Arguments @('Running') -Language 'en') -ceq 'State: Running') 'format arguments'
    $script:CoworkerTextCatalog['test.enOnly'] = @{ en = 'english only' }
    Expect ((Get-CoworkerText -Key 'test.enOnly' -Language 'fa') -ceq 'english only') 'no english fallback'
    $script:CoworkerTextCatalog.Remove('test.enOnly')
    Expect-Throw { Get-CoworkerText -Key 'no.such.key' } 'Unknown message key'
    foreach ($entry in $script:CoworkerTextCatalog.GetEnumerator()) {
        Expect ([string]$entry.Value['en'] -ne '') "catalog key $($entry.Key) has no English text"
    }
}

Check 'status classification: clean, retained, running, stopped, interrupted, mixed, unknown' {
    Expect ((Get-CoworkerManagerState -Status (New-StatusFixture)) -eq 'CleanInstall') 'clean'
    Expect ((Get-CoworkerManagerState -Status (New-StatusFixture @{ RetainedNames = @('settings.env') })) -eq 'RetainedData') 'retained data'
    Expect ((Get-CoworkerManagerState -Status (New-StatusFixture @{ ServiceState = 'Present'; AppInstalled = $true; ServiceRunning = $true; TrustState = 'Trusted' })) -eq 'Running') 'running'
    Expect ((Get-CoworkerManagerState -Status (New-StatusFixture @{ ServiceState = 'Present'; AppInstalled = $true; TrustState = 'Trusted' })) -eq 'Stopped') 'stopped'
    Expect ((Get-CoworkerManagerState -Status (New-StatusFixture @{ ServiceState = 'Present'; AppInstalled = $true; TrustState = 'Untrusted' })) -eq 'Mixed') 'untrusted identity counted as running or stopped'
    Expect ((Get-CoworkerManagerState -Status (New-StatusFixture @{ JournalState = 'Present' })) -eq 'Interrupted') 'journal'
    Expect ((Get-CoworkerManagerState -Status (New-StatusFixture @{ ReceiptState = 'intent' })) -eq 'Interrupted') 'intent receipt'
    Expect ((Get-CoworkerManagerState -Status (New-StatusFixture @{ ReceiptState = 'failed' })) -eq 'Mixed') 'failed receipt treated as clean'
    Expect ((Get-CoworkerManagerState -Status (New-StatusFixture @{ ServiceState = 'Present' })) -eq 'Mixed') 'service without app'
    Expect ((Get-CoworkerManagerState -Status (New-StatusFixture @{ ServiceState = 'Indeterminate' })) -eq 'Unknown') 'indeterminate service'
    Expect ((Get-CoworkerManagerState -Status (New-StatusFixture @{ ReceiptState = 'Invalid' })) -eq 'Unknown') 'invalid receipt'
    Expect ((Get-CoworkerManagerState -Status (New-StatusFixture @{ TrustState = 'Unavailable' })) -eq 'Unknown') 'unreadable identity'
}

Check 'menu gating: install on clean or retained state with incumbent env; verify only on trusted installed state' {
    $clean = Get-CoworkerMenuActions -Status (New-StatusFixture)
    Expect (($clean | Where-Object Id -eq 'install').Enabled) 'install disabled on clean host'
    Expect (-not ($clean | Where-Object Id -eq 'verify').Enabled) 'verify enabled with nothing installed'
    $retained = Get-CoworkerMenuActions -Status (New-StatusFixture @{ RetainedNames = @('settings.env') })
    Expect (($retained | Where-Object Id -eq 'install').Enabled) 'install disabled on retained data'
    $running = Get-CoworkerMenuActions -Status (New-StatusFixture @{ ServiceState = 'Present'; AppInstalled = $true; ServiceRunning = $true; TrustState = 'Trusted' })
    $install = $running | Where-Object Id -eq 'install'
    Expect (-not $install.Enabled -and $install.Reason -ne '') 'install not blocked on running host'
    Expect (($running | Where-Object Id -eq 'verify').Enabled) 'verify disabled on trusted running host'
    $untrusted = Get-CoworkerMenuActions -Status (New-StatusFixture @{ ServiceState = 'Present'; AppInstalled = $true; ServiceRunning = $true; TrustState = 'Untrusted' })
    Expect (-not ($untrusted | Where-Object Id -eq 'verify').Enabled) 'verify enabled for untrusted identity'
    $noEnv = Get-CoworkerMenuActions -Status (New-StatusFixture @{ IncumbentEnvPresent = $false })
    Expect (-not ($noEnv | Where-Object Id -eq 'install').Enabled) 'install enabled without incumbent env'
}

Check 'menu extension hook: registered action appears when available and dispatches with context' {
    $script:CoworkerMenuExtensions.Clear()
    Register-CoworkerMenuExtension -Id 'probe' -Label 'Probe' -IsAvailable { param($s) $s.State -eq 'Running' } -Invoke { param($ctx) return 0 }
    $shown = Get-CoworkerMenuActions -Status (New-StatusFixture @{ ServiceState = 'Present'; AppInstalled = $true; ServiceRunning = $true; TrustState = 'Trusted' })
    Expect (($shown | Where-Object Id -eq 'extension:probe').Enabled) 'extension not offered'
    $hidden = Get-CoworkerMenuActions -Status (New-StatusFixture)
    Expect (-not ($hidden | Where-Object Id -eq 'extension:probe').Enabled) 'extension offered in the wrong state'
    Expect-Throw { Register-CoworkerMenuExtension -Id 'probe' -Label 'Again' -IsAvailable { $true } -Invoke { 0 } } 'already registered'
    $script:CoworkerMenuExtensions.Clear()
}

Check 'Main database: SQLite header, own database, and backup copy checks' {
    $root = Join-Path $tempRoot 'db-checks'
    New-Item -ItemType Directory -Path $root | Out-Null
    $layout = New-TestLayout -Root $root
    $good = New-SqliteFixture -Path (Join-Path $root 'source/app.db')
    $ownPath = Join-Path $layout.ConfigRoot 'app.db'
    Expect-Throw { Assert-CoworkerMainDatabaseChoice -Path $ownPath -Layout $layout } 'coworker database itself'
    Expect ((Assert-CoworkerMainDatabaseChoice -Path $good -Layout $layout) -ceq (ConvertTo-CoworkerManagerPath -Path $good)) 'valid source refused'
    $plain = Join-Path $root 'plain.txt'
    [IO.File]::WriteAllText($plain, 'hello')
    Expect-Throw { Assert-CoworkerMainDatabaseChoice -Path $plain -Layout $layout } 'SQLite header'
    Expect-Throw { Assert-CoworkerBackupCopy -BackupPath $good -SourcePath $good -Label 'backup' } 'separate copy'
    $empty = Join-Path $root 'empty.db'
    [IO.File]::WriteAllBytes($empty, [byte[]]::new(0))
    Expect-Throw { Assert-CoworkerBackupCopy -BackupPath $empty -SourcePath $good -Label 'backup' } 'SQLite header|empty'
    $copy = New-SqliteFixture -Path (Join-Path $root 'copy/app-copy.db')
    Expect ((Assert-CoworkerBackupCopy -BackupPath $copy -SourcePath $good -Label 'backup') -ceq (ConvertTo-CoworkerManagerPath -Path $copy)) 'valid copy refused'
    $pathError = if ($IsWindows) { 'fully qualified path with a drive letter or UNC prefix' } else { 'absolute path' }
    Expect-Throw { Assert-CoworkerAbsoluteWindowsPath -Path 'relative.db' -Label 'path' } $pathError
}

Check 'default Main database path comes from incumbent WORK_DIR, not a hardcoded user folder' {
    $entries = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
    $workDir = Join-Path $tempRoot 'incumbent-work'
    $entries['WORK_DIR'] = $workDir + [IO.Path]::DirectorySeparatorChar
    $default = Get-CoworkerDefaultMainDatabasePath -Entries $entries
    Expect ($default -ceq (Join-Path $workDir 'app.db')) "default was '$default'"
    Expect ((Get-CoworkerDefaultMainDatabasePath -Entries ([System.Collections.Generic.Dictionary[string, string]]::new())) -eq '') 'no WORK_DIR should yield empty'
}

Check 'verified package: valid synthetic package passes; trusted generation exposes the keeper hash' {
    $root = Join-Path $tempRoot 'package-valid'
    New-Item -ItemType Directory -Path $root | Out-Null
    $package = New-TestPackage -Root $root
    Assert-CoworkerVerifiedPackage -Package $package
    $generation = Get-CoworkerTrustedGeneration -Package $package
    $keeperItem = @($package.Inventory | Where-Object RelativePath -eq $script:ManagerKeeperBinaryName)[0]
    Expect ($generation.KeeperSha256 -ceq $keeperItem.Sha256) 'keeper hash not taken from inventory'
    Expect ($generation.Tag -ceq $package.Tag) 'tag not carried'
}

Check 'verified package: tampered bundle or keeper, missing inventory, wrong generation, bad tag, escaped paths refused' {
    $root = Join-Path $tempRoot 'package-tamper'
    New-Item -ItemType Directory -Path $root | Out-Null
    $package = New-TestPackage -Root $root
    [IO.File]::AppendAllText((Join-Path $package.BundleDir 'Install-CoworkerKeeper.ps1'), 'tampered')
    Expect-Throw { Assert-CoworkerVerifiedPackage -Package $package } 'does not match'

    $root2 = Join-Path $tempRoot 'package-keeper'
    New-Item -ItemType Directory -Path $root2 | Out-Null
    $keeperPackage = New-TestPackage -Root $root2
    [IO.File]::AppendAllText((Join-Path $keeperPackage.Root $script:ManagerKeeperBinaryName), 'tampered keeper')
    Expect-Throw { Assert-CoworkerVerifiedPackage -Package $keeperPackage } 'cpa-usage-keeper.exe'
    Expect-Throw { Get-CoworkerTrustedGeneration -Package $keeperPackage } 'cpa-usage-keeper.exe'

    $root3 = Join-Path $tempRoot 'package-missing'
    New-Item -ItemType Directory -Path $root3 | Out-Null
    $missing = New-TestPackage -Root $root3
    $missing.Inventory = @($missing.Inventory | Where-Object { $_.RelativePath -notlike '*Manage-CoworkerKeeper.ps1' })
    Expect-Throw { Assert-CoworkerVerifiedPackage -Package $missing } 'does not list'

    $root4 = Join-Path $tempRoot 'package-generation'
    New-Item -ItemType Directory -Path $root4 | Out-Null
    $legacy = New-TestPackage -Root $root4
    $legacy.Generation = 'Legacy13'
    Expect-Throw { Assert-CoworkerVerifiedPackage -Package $legacy } 'Current14'

    $root5 = Join-Path $tempRoot 'package-tag'
    New-Item -ItemType Directory -Path $root5 | Out-Null
    $badTag = New-TestPackage -Root $root5
    $badTag.Tag = 'latest'
    Expect-Throw { Assert-CoworkerVerifiedPackage -Package $badTag } 'malformed'

    $root6 = Join-Path $tempRoot 'package-escape'
    New-Item -ItemType Directory -Path $root6 | Out-Null
    $escape = New-TestPackage -Root $root6
    $escape.ZipPath = Join-Path $root6 'elsewhere.zip'
    Expect-Throw { Assert-CoworkerVerifiedPackage -Package $escape } 'staging'

    $root7 = Join-Path $tempRoot 'package-root-escape'
    New-Item -ItemType Directory -Path $root7 | Out-Null
    $rootEscape = New-TestPackage -Root $root7
    $rootEscape.Root = Join-Path $root7 'elsewhere'
    Expect-Throw { Assert-CoworkerVerifiedPackage -Package $rootEscape } 'root is outside'

    Expect-Throw { Assert-CoworkerVerifiedPackage -Package $null } 'verified package'
}

# ---------------------------------------------------------------------------
# Boundary mocks. Defined after the real-file checks so they replace the Windows-only
# implementations for this test process only. Every mock records what it saw.
# ---------------------------------------------------------------------------
$script:mock = @{}
function Reset-Mocks {
    $script:mock = @{
        ServicePresence = 'Absent'; ServiceRunState = 'Stopped'; Journal = $null; Receipt = $null
        Receipts = [System.Collections.Generic.List[object]]::new(); Scope = $null
        SavedScopes = [System.Collections.Generic.List[string]]::new(); Exposed = $false; PortInUse = $false
        Adapters = @([pscustomobject]@{ IPAddress = '192.168.10.5'; PrefixLength = 24; Category = 'Private' })
        Profiles = @([pscustomobject]@{ InterfaceIndex = 1; NetworkCategory = 'Private' })
        FirewallRules = @(); ProfileParent = ''; FreeBytes = [long]50GB
        PricingJson = ''; PricingCalls = [System.Collections.Generic.List[object]]::new()
        LockEnters = 0; LockDepth = 0; Answers = [System.Collections.Generic.Queue[object]]::new()
        Prompts = [System.Collections.Generic.List[string]]::new(); ReadyOk = $true; ReadyCalls = 0
        Acl = 'acl-initial'; Identity = $null; Generation = $null
    }
    $global:CoworkerStubInstallCalls = [System.Collections.Generic.List[object]]::new()
    $global:CoworkerStubInstalled = $false
    $global:CoworkerStubInstallFailure = $null
    $global:CoworkerStubInstallNoise = $null
    $global:CoworkerStubGateCalls = [System.Collections.Generic.List[string]]::new()
    $global:CoworkerStubGateExit = 0
    $global:CoworkerLockDepth = 0
    $script:mock.PricingJson = (@{
            revision = 'sha256:' + ('a' * 64)
            items    = @(@{ provider = ''; model = 'low'; status = 'priced'; allowed = $true; rule_id = 'rule-1'
                    price = [ordered]@{ input = 3000000; output = 15000000; reasoning = 0; cached = 0; cache_read = 300000; cache_creation = 3750000 } })
        } | ConvertTo-Json -Depth 8 -Compress)
}

function Test-CoworkerServicePresence {
    if ($global:CoworkerStubInstalled) { return 'Present' }
    return $script:mock.ServicePresence
}
function Get-CoworkerServiceRunState { param([string] $ServiceName) return $script:mock.ServiceRunState }
function Get-CoworkerJournal { param([string] $Path) return $script:mock.Journal }
function Read-CoworkerOwnershipReceipt { param([string] $Path) return $script:mock.Receipt }
function Write-CoworkerOwnershipReceipt {
    param([hashtable] $Receipt, [string] $Path)
    $script:mock.Receipts.Add($Receipt)
}
function Read-CoworkerProtectedNetworkScope { param([string] $Path) return $script:mock.Scope }
function Save-CoworkerProtectedNetworkScope {
    param([pscustomobject] $Scope, [string] $Path)
    $script:mock.SavedScopes.Add([string]$Scope.Canonical)
    $script:mock.Scope = ConvertTo-CoworkerNetworkScope -Text $Scope.Canonical
}
function Get-CoworkerConnectedIPv4Adapters { return , @($script:mock.Adapters) }
function Get-CoworkerForeignExposure {
    [CmdletBinding()]
    param([int] $Port, [string] $AllowedRemoteAddress, [switch] $IncludeOwnedRule)
    return [pscustomobject]@{ Exposed = [bool]$script:mock.Exposed; Hits = @() }
}
function Get-CoworkerAvailableFreeBytes { param([string] $Path) return [long]$script:mock.FreeBytes }
function Get-CoworkerProfileListPaths { return , @($script:mock.ProfileParent) }
function Test-CoworkerPortListener { param([int] $Port) return [bool]$script:mock.PortInUse }
function Read-DotenvEntries {
    param([string] $EnvFilePath, [string] $ParserPath)
    $entries = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
    foreach ($line in [IO.File]::ReadAllLines($EnvFilePath)) {
        if ($line -match '^([A-Z_]+)=(.*)$') { $entries[$Matches[1]] = $Matches[2] }
    }
    return $entries
}
function Invoke-CreditManagerPricingRequest {
    param([string] $BaseUrl, [string] $BearerToken, [string] $Model, [int] $TimeoutSec = 30)
    $script:mock.PricingCalls.Add([pscustomobject]@{ Model = $Model; TokenLength = $BearerToken.Length })
    return ($script:mock.PricingJson | ConvertFrom-Json)
}
function Enter-CoworkerOperationLock {
    param([string] $Name)
    $script:mock.LockEnters++
    $script:mock.LockDepth++
    $global:CoworkerLockDepth = $script:mock.LockDepth
}
function Exit-CoworkerOperationLock {
    $script:mock.LockDepth--
    $global:CoworkerLockDepth = $script:mock.LockDepth
}
function Assert-CoworkerInteractiveConsole { }
function Read-Host {
    param([Parameter(Position = 0)] [string] $Prompt, [switch] $AsSecureString)
    $script:mock.Prompts.Add($Prompt)
    if ($script:mock.Answers.Count -eq 0) { throw "no scripted answer for prompt '$Prompt'" }
    $next = $script:mock.Answers.Dequeue()
    if ($next -is [scriptblock]) { $next = & $next }
    if ($AsSecureString) { return (ConvertTo-SecureString -String ([string]$next) -AsPlainText -Force) }
    return [string]$next
}
function Get-CoworkerHealthUrls {
    param([string] $ParserPath)
    return @{ Health = 'http://127.0.0.1:8319/healthz'; Readyz = 'http://127.0.0.1:8319/readyz'; Base = '' }
}
function Wait-HealthyEndpoint {
    param([string] $Url, [string] $Label, [int] $TimeoutSeconds = 30)
    $script:mock.ReadyCalls++
    if (-not $script:mock.ReadyOk) { throw "$Label did not become ready within ${TimeoutSeconds}s" }
}
function Get-CoworkerPathAclFingerprint { param([string] $Path) return [string]$script:mock.Acl }
function Get-CoworkerInstalledKeeperIdentity {
    param([Parameter(Mandatory)] [pscustomobject] $Layout)
    if ($null -ne $script:mock.Identity) { return $script:mock.Identity }
    if (-not $global:CoworkerStubInstalled) {
        return [pscustomobject]@{ ServiceFound = $false; PathName = ''; StartName = ''; WinSwPath = ''; WinSwSha256 = ''; KeeperSha256 = '' }
    }
    return New-TrustedIdentity -Layout $Layout -Generation $script:mock.Generation
}

# Firewall and profile cmdlets. The real ownership predicate and coverage predicate run on top.
function Get-NetConnectionProfile {
    [CmdletBinding()]
    param()
    return $script:mock.Profiles
}
function Get-NetFirewallRule {
    [CmdletBinding()]
    param([string] $Name, [string] $PolicyStore, [string] $Direction, [string] $Action, [string] $Enabled)
    return @($script:mock.FirewallRules | Where-Object {
            (-not $Name -or $_.Name -ceq $Name) -and
            (-not $Direction -or $_.Direction -eq $Direction) -and
            (-not $Action -or $_.Action -eq $Action) -and
            (-not $Enabled -or "$($_.Enabled)" -eq $Enabled)
        })
}
function Get-NetFirewallPortFilter {
    [CmdletBinding()]
    param([Parameter(ValueFromPipeline = $true)] $InputObject)
    process { if ($InputObject) { $InputObject.PortFilter } }
}
function Get-NetFirewallAddressFilter {
    [CmdletBinding()]
    param([Parameter(ValueFromPipeline = $true)] $InputObject)
    process { if ($InputObject) { $InputObject.AddressFilter } }
}
function Get-NetFirewallApplicationFilter {
    [CmdletBinding()]
    param([Parameter(ValueFromPipeline = $true)] $InputObject)
    process { if ($InputObject) { $InputObject.ApplicationFilter } }
}
function Get-NetFirewallServiceFilter {
    [CmdletBinding()]
    param([Parameter(ValueFromPipeline = $true)] $InputObject)
    process { if ($InputObject) { $InputObject.ServiceFilter } }
}

# Fixture with an incumbent env (canary OIDC secret), a SQLite Main database inside WORK_DIR,
# a verified synthetic package, and a layout under the temp root.
function New-HappyFixture {
    param([string] $Name)
    $root = Join-Path $tempRoot $Name
    New-Item -ItemType Directory -Path $root | Out-Null
    $layout = New-TestLayout -Root $root
    $work = Join-Path $root 'incumbent-work'
    New-Item -ItemType Directory -Path (Split-Path -Parent $layout.IncumbentEnvPath) -Force | Out-Null
    [IO.File]::WriteAllLines($layout.IncumbentEnvPath, @(
            "WORK_DIR=$($work -replace '\\', '/')",
            'APP_PORT=8317',
            'OIDC_CLIENT_SECRET=CANARY-OIDC-5d2b',
            'HTTPS_PROXY=http://proxy.invalid/'))
    $mainDatabase = New-SqliteFixture -Path (Join-Path $work 'app.db') -Tail 'main'
    $package = New-TestPackage -Root $root
    Reset-Mocks
    $script:mock.ProfileParent = Split-Path -Parent $layout.ConfigRoot
    $script:mock.Generation = Get-CoworkerTrustedGeneration -Package $package
    return [pscustomobject]@{ Root = $root; Layout = $layout; Package = $package; MainDatabase = $mainDatabase; EnvPath = $layout.IncumbentEnvPath; Work = $work }
}

# Installed host: service present, keeper file present, identity trusted or deliberately foreign.
function Set-InstalledFixture {
    param($Fixture, [pscustomobject] $Identity = $null, [switch] $Running)
    $script:mock.ServicePresence = 'Present'
    $script:mock.ServiceRunState = if ($Running) { 'Running' } else { 'Stopped' }
    New-Item -ItemType Directory -Path $Fixture.Layout.AppRoot -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $Fixture.Layout.AppRoot $script:ManagerKeeperBinaryName), 'synthetic installed keeper')
    $script:mock.Identity = if ($null -ne $Identity) { $Identity } else { New-TrustedIdentity -Layout $Fixture.Layout -Generation $script:mock.Generation }
}

# Review steps in order. Index 14 is the final typed confirmation.
function New-ReviewSteps {
    param($Fixture, [hashtable] $Overrides = @{})
    $backup = New-SqliteFixture -Path (Join-Path $Fixture.Root 'backup/app-backup.db') -Tail 'backup'
    $creditBackup = Join-Path $Fixture.Root 'backup/credit-manager.txt'
    New-Item -ItemType Directory -Path (Split-Path -Parent $creditBackup) -Force | Out-Null
    [IO.File]::WriteAllText($creditBackup, 'credit manager backup')
    $steps = [object[]]@(
        'yes'                       # 0 continue to review
        ''                          # 1 accept default Main database path
        'yes'                       # 2 read approval for direct folder files
        'yes'                       # 3 inherited settings
        '192.168.10.20'             # 4 scope
        'yes'                       # 5 scope approval
        $backup                     # 6 Main backup path
        'yes'                       # 7 backup confirmation
        $creditBackup               # 8 Credit Manager backup path
        'yes'                       # 9 credit manager and window confirmation
        'low'                       # 10 pricing model
        'CANARY-MGMT-7f3a'          # 11 management key (secret)
        'CANARY-LOGIN-9c1e'         # 12 login password (secret)
        'CANARY-LOGIN-9c1e'         # 13 login password confirmation
        'INSTALL'                   # 14 final confirmation
    )
    foreach ($index in $Overrides.Keys) { $steps[[int]$index] = $Overrides[$index] }
    return , $steps
}

function Set-Answers {
    param([object[]] $Items)
    $script:mock.Answers = [System.Collections.Generic.Queue[object]]::new()
    foreach ($item in $Items) { $script:mock.Answers.Enqueue($item) }
}

# Menu index for Exit with no registered extensions: status 0, install 1, verify 2, pricing 3, adopt 4, exit 5.
$script:menuInstall = '1'
$script:menuExit = '5'

# ---------------------------------------------------------------------------
Check 'status is read-only: no file, directory, lock or prompt side effects' {
    Reset-Mocks
    $root = Join-Path $tempRoot 'status-readonly'
    New-Item -ItemType Directory -Path $root | Out-Null
    $layout = New-TestLayout -Root $root
    $before = @(Get-ChildItem -LiteralPath $root -Recurse -Force | ForEach-Object FullName)
    $status = Get-CoworkerManagerStatus -Layout $layout -Generation $null
    $after = @(Get-ChildItem -LiteralPath $root -Recurse -Force | ForEach-Object FullName)
    Expect ($status.State -eq 'CleanInstall') "state was $($status.State)"
    Expect ((Compare-Object $before $after).Count -eq 0) 'status wrote to disk'
    Expect ($script:mock.LockEnters -eq 0) 'status took the operation lock'
    Expect ($script:mock.Prompts.Count -eq 0) 'status prompted'
}

Check 'status with an untrusted service identity is Mixed and the verify action stays disabled' {
    $fixture = New-HappyFixture -Name 'untrusted-status'
    $foreign = New-TrustedIdentity -Layout $fixture.Layout -Generation $script:mock.Generation
    $foreign.StartName = 'LocalSystem'
    Set-InstalledFixture -Fixture $fixture -Identity $foreign -Running
    $status = Get-CoworkerManagerStatus -Layout $fixture.Layout -Generation $script:mock.Generation
    Expect ($status.TrustState -eq 'Untrusted' -and $status.State -eq 'Mixed') "state $($status.State) trust $($status.TrustState)"
    Expect (-not (@(Get-CoworkerMenuActions -Status $status) | Where-Object Id -eq 'verify').Enabled) 'verify offered'
}

Check 'verify refuses an untrusted identity before any installed file, readiness or gate runs' {
    $script:CoworkerActiveLanguage = 'en'
    $fixture = New-HappyFixture -Name 'verify-untrusted'
    $foreign = New-TrustedIdentity -Layout $fixture.Layout -Generation $script:mock.Generation
    $foreign.PathName = '"C:\Elsewhere\winsw.exe"'
    Set-InstalledFixture -Fixture $fixture -Identity $foreign -Running
    Set-Answers -Items @('low')
    $output = & { Invoke-CoworkerVerifyOperation -Package $fixture.Package -Generation $script:mock.Generation -Layout $fixture.Layout } *>&1
    $code = @($output | Where-Object { $_ -is [int] })
    Expect ($code.Count -eq 1 -and $code[0] -eq 3) "exit $($code -join ',')"
    Expect ($global:CoworkerStubGateCalls.Count -eq 0) 'gate executed on an untrusted install'
    Expect ($script:mock.ReadyCalls -eq 0) 'readiness probed on an untrusted install'
    Expect (($output | Out-String) -match 'no installed file was executed') 'refusal not reported'
}

Check 'verify on a trusted install runs the gate with the chosen model and reports pending checks' {
    $script:CoworkerActiveLanguage = 'en'
    $fixture = New-HappyFixture -Name 'verify-trusted'
    Set-InstalledFixture -Fixture $fixture -Running
    $script:mock.Scope = ConvertTo-CoworkerNetworkScope -Text '192.168.10.20'
    Set-Answers -Items @('low')
    $output = & { Invoke-CoworkerVerifyOperation -Package $fixture.Package -Generation $script:mock.Generation -Layout $fixture.Layout } *>&1
    $code = @($output | Where-Object { $_ -is [int] })
    Expect ($code.Count -eq 1 -and $code[0] -eq 0) "exit $($code -join ',')"
    Expect ($global:CoworkerStubGateCalls.Count -eq 1 -and $global:CoworkerStubGateCalls[0] -ceq 'low') 'gate not run with model'
    Expect (($output | Out-String).Contains((Get-CoworkerText -Key 'pending.items' -Language 'en'))) 'pending checks not listed'
}

Check 'guided happy path via the menu: install under lock, receipts, verified args, canary-free output, completed' {
    $fixture = New-HappyFixture -Name 'happy'
    Set-Answers -Items (@($script:menuInstall) + (New-ReviewSteps -Fixture $fixture))
    $output = & { Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout } *>&1
    $text = ($output | Out-String)
    $codes = @($output | Where-Object { $_ -is [int] })
    Expect ($codes.Count -eq 1 -and $codes[0] -eq 0) "exit codes: $($codes -join ','); output: $text"
    Expect ($global:CoworkerStubInstallCalls.Count -eq 1) "install calls: $($global:CoworkerStubInstallCalls.Count)"
    $call = $global:CoworkerStubInstallCalls[0]
    $arguments = $call.Parameters
    Expect ($arguments.KeeperSha256 -ceq $fixture.Package.Sha256) 'install did not receive the verified ZIP hash'
    Expect ($arguments.KeeperZipPath -ceq $fixture.Package.ZipPath) 'install did not receive the staged ZIP'
    Expect ($arguments.ApproveIncumbentDirectoryRead -eq $true) 'directory read was not approved to install'
    Expect ($arguments.PricingModel -ceq 'low') 'pricing model not passed'
    Expect ($arguments.MainSqlitePath -ceq (ConvertTo-CoworkerManagerPath -Path $fixture.MainDatabase)) 'Main database path not passed'
    Expect ($arguments.ManagementKey -is [securestring] -and $arguments.LoginPassword -is [securestring]) 'secrets not passed as SecureString'
    Expect ($call.LockDepth -ge 1) 'install ran outside the operation lock'
    Expect ($script:mock.LockDepth -eq 0) 'lock not released'
    Expect ($script:mock.SavedScopes.Count -eq 1 -and $script:mock.SavedScopes[0] -ceq '192.168.10.20') 'scope not persisted'
    Expect ($script:mock.PricingCalls.Count -eq 1) 'pricing probe count'
    Expect ((@($script:mock.Receipts | ForEach-Object { $_.State })) -join ',' -ceq 'intent,completed') 'receipt sequence'
    Expect ($global:CoworkerStubGateCalls.Count -eq 1 -and $global:CoworkerStubGateCalls[0] -ceq 'low') 'verification gate not run'
    foreach ($canary in @('CANARY-MGMT-7f3a', 'CANARY-LOGIN-9c1e', 'CANARY-OIDC-5d2b')) {
        Expect (-not $text.Contains($canary)) "canary $canary reached the output"
        Expect (-not ((@($script:mock.Receipts) | ConvertTo-Json -Depth 6) -match [regex]::Escape($canary))) "canary $canary reached a receipt"
    }
    Expect ($text.Contains((Get-CoworkerText -Key 'pending.items' -Language 'fa'))) 'manual checks not shown as pending'
}

Check 'cancel at the scope prompt makes no change and returns 0' {
    $fixture = New-HappyFixture -Name 'cancel'
    $steps = New-ReviewSteps -Fixture $fixture -Overrides @{ 4 = 'c' }
    Set-Answers -Items (@($script:menuInstall) + $steps)
    $code = Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout 6>$null 3>$null
    Expect ($code -eq 0) "exit $code"
    Expect ($global:CoworkerStubInstallCalls.Count -eq 0) 'install ran after cancel'
    Expect ($script:mock.SavedScopes.Count -eq 0) 'scope saved after cancel'
    Expect ($script:mock.Receipts.Count -eq 0) 'receipt written after cancel'
}

Check 'ACL drift between review and final confirmation stops before any change (exit 1)' {
    $fixture = New-HappyFixture -Name 'acl-drift'
    $drift = { $script:mock.Acl = 'acl-changed-after-review'; 'INSTALL' }
    Set-Answers -Items (@($script:menuInstall) + (New-ReviewSteps -Fixture $fixture -Overrides @{ 14 = $drift }))
    $code = Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout 6>$null 3>$null
    Expect ($code -eq 1) "exit $code"
    Expect ($global:CoworkerStubInstallCalls.Count -eq 0) 'install ran after ACL drift'
    Expect ($script:mock.SavedScopes.Count -eq 0) 'scope saved after ACL drift'
    Expect ($script:mock.Receipts.Count -eq 0) 'receipt written after ACL drift'
    Expect ($script:mock.LockDepth -eq 0) 'lock not released after drift'
}

Check 'Main folder: a file that appears after the listing is shown and before its approval is refused before any change (exit 1)' {
    $fixture = New-HappyFixture -Name 'folder-listing-drift'
    $folder = Split-Path -Path $fixture.MainDatabase -Parent
    $addFile = { [IO.File]::WriteAllText((Join-Path $folder 'added-after-display.txt'), 'appeared'); 'yes' }
    Set-Answers -Items (@($script:menuInstall) + (New-ReviewSteps -Fixture $fixture -Overrides @{ 2 = $addFile }))
    $code = Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout 6>$null 3>$null
    Expect ($code -eq 1) "exit $code"
    Expect ($global:CoworkerStubInstallCalls.Count -eq 0) 'install ran after the folder listing changed'
    Expect ($script:mock.SavedScopes.Count -eq 0) 'scope saved after the folder listing changed'
    Expect ($script:mock.Receipts.Count -eq 0) 'receipt written after the folder listing changed'
}

Check 'Main folder: an ACL change after the listing is shown and before its approval is refused before any change (exit 1)' {
    $fixture = New-HappyFixture -Name 'folder-acl-drift'
    $changeAcl = { $script:mock.Acl = 'acl-changed-after-display'; 'yes' }
    Set-Answers -Items (@($script:menuInstall) + (New-ReviewSteps -Fixture $fixture -Overrides @{ 2 = $changeAcl }))
    $code = Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout 6>$null 3>$null
    Expect ($code -eq 1) "exit $code"
    Expect ($global:CoworkerStubInstallCalls.Count -eq 0) 'install ran after the folder ACL changed'
    Expect ($script:mock.SavedScopes.Count -eq 0) 'scope saved after the folder ACL changed'
}

Check 'backup facts: link, live-database alias and empty copies are refused; content changes alter the fingerprint' {
    $fixture = New-HappyFixture -Name 'backup-facts'
    $backup = New-SqliteFixture -Path (Join-Path $fixture.Root 'bf/app-backup.db') -Tail 'one'
    $link = Join-Path $fixture.Root 'bf/link.db'
    New-Item -ItemType SymbolicLink -Path $link -Target $backup | Out-Null
    Expect-Throw -Body { Get-CoworkerBackupFact -Path $link -SourcePath $fixture.MainDatabase -Label 'Main database backup' -SqliteDatabase } -Pattern 'link or reparse point'
    Expect-Throw -Body { Get-CoworkerBackupFact -Path $fixture.MainDatabase -SourcePath $fixture.MainDatabase -Label 'Credit Manager backup' } -Pattern 'separate copy'
    $empty = Join-Path $fixture.Root 'bf/empty.txt'
    [IO.File]::WriteAllText($empty, '')
    Expect-Throw -Body { Get-CoworkerBackupFact -Path $empty -SourcePath $fixture.MainDatabase -Label 'Credit Manager backup' } -Pattern 'is empty'
    $first = Get-CoworkerBackupFact -Path $backup -SourcePath $fixture.MainDatabase -Label 'Main database backup' -SqliteDatabase
    [IO.File]::WriteAllBytes($backup, [Text.Encoding]::ASCII.GetBytes("SQLite format 3`0two"))
    $second = Get-CoworkerBackupFact -Path $backup -SourcePath $fixture.MainDatabase -Label 'Main database backup' -SqliteDatabase
    Expect ($first.Sha256 -cne $second.Sha256) 'content change did not change the recorded hash'
}

Check 'backup replaced after approval stops before any change (exit 1)' {
    $fixture = New-HappyFixture -Name 'backup-replaced'
    $script:replacedBackupPath = Join-Path $fixture.Root 'backup/app-backup.db'
    $replace = {
        [IO.File]::WriteAllBytes($script:replacedBackupPath, [Text.Encoding]::ASCII.GetBytes("SQLite format 3`0replaced"))
        'INSTALL'
    }
    Set-Answers -Items (@($script:menuInstall) + (New-ReviewSteps -Fixture $fixture -Overrides @{ 14 = $replace }))
    $code = Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout 6>$null 3>$null
    Expect ($code -eq 1) "exit $code"
    Expect ($global:CoworkerStubInstallCalls.Count -eq 0) 'install ran after the backup was replaced'
    Expect ($script:mock.SavedScopes.Count -eq 0) 'scope was persisted after the backup was replaced'
}

Check 'backup deleted after approval aborts under the lock before any change (exit 1)' {
    $fixture = New-HappyFixture -Name 'backup-deleted'
    $script:deletedBackupPath = Join-Path $fixture.Root 'backup/app-backup.db'
    $delete = {
        Remove-Item -LiteralPath $script:deletedBackupPath -Force
        'INSTALL'
    }
    Set-Answers -Items (@($script:menuInstall) + (New-ReviewSteps -Fixture $fixture -Overrides @{ 14 = $delete }))
    $code = Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout 6>$null 3>$null
    Expect ($code -eq 1) "exit $code"
    Expect ($global:CoworkerStubInstallCalls.Count -eq 0) 'install ran after the backup was deleted'
    Expect ($script:mock.SavedScopes.Count -eq 0) 'scope was persisted after the backup was deleted'
    Expect ($script:mock.Receipts.Count -eq 0) 'receipt was written after the backup was deleted'
}

Check 'Main backup replaced during its own approval is refused before any change (exit 1)' {
    $fixture = New-HappyFixture -Name 'main-replaced-at-approval'
    $script:replacedBackupPath = Join-Path $fixture.Root 'backup/app-backup.db'
    $replace = {
        [IO.File]::WriteAllBytes($script:replacedBackupPath, [Text.Encoding]::ASCII.GetBytes("SQLite format 3`0during-approval"))
        'yes'
    }
    Set-Answers -Items (@($script:menuInstall) + (New-ReviewSteps -Fixture $fixture -Overrides @{ 7 = $replace }))
    $code = Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout 6>$null 3>$null
    Expect ($code -eq 1) "exit $code"
    Expect ($global:CoworkerStubInstallCalls.Count -eq 0) 'install ran after the Main backup changed during approval'
    Expect ($script:mock.Receipts.Count -eq 0) 'receipt written after the Main backup changed during approval'
}

Check 'Main backup replaced between its approval and the final review is refused (exit 1)' {
    $fixture = New-HappyFixture -Name 'main-replaced-before-review'
    $script:replacedBackupPath = Join-Path $fixture.Root 'backup/app-backup.db'
    $creditPath = Join-Path $fixture.Root 'backup/credit-manager.txt'
    $replace = {
        [IO.File]::WriteAllBytes($script:replacedBackupPath, [Text.Encoding]::ASCII.GetBytes("SQLite format 3`0between"))
        $creditPath
    }
    Set-Answers -Items (@($script:menuInstall) + (New-ReviewSteps -Fixture $fixture -Overrides @{ 8 = $replace }))
    $code = Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout 6>$null 3>$null
    Expect ($code -eq 1) "exit $code"
    Expect ($global:CoworkerStubInstallCalls.Count -eq 0) 'install ran after the Main backup changed before review'
    Expect ($script:mock.SavedScopes.Count -eq 0) 'scope persisted after the Main backup changed before review'
}

Check 'Credit Manager backup replaced after its approval is refused before any change (exit 1)' {
    $fixture = New-HappyFixture -Name 'credit-replaced-after-approval'
    $script:replacedCreditPath = Join-Path $fixture.Root 'backup/credit-manager.txt'
    $replace = {
        [IO.File]::WriteAllText($script:replacedCreditPath, 'credit manager backup replaced')
        'low'
    }
    Set-Answers -Items (@($script:menuInstall) + (New-ReviewSteps -Fixture $fixture -Overrides @{ 10 = $replace }))
    $code = Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout 6>$null 3>$null
    Expect ($code -eq 1) "exit $code"
    Expect ($global:CoworkerStubInstallCalls.Count -eq 0) 'install ran after the Credit Manager backup changed'
    Expect ($script:mock.Receipts.Count -eq 0) 'receipt written after the Credit Manager backup changed'
}

Check 'connected Private subnet drift between review and final confirmation stops before any change (exit 1)' {
    $fixture = New-HappyFixture -Name 'subnet-drift'
    $drift = { $script:mock.Adapters = @([pscustomobject]@{ IPAddress = '192.168.10.6'; PrefixLength = 24; Category = 'Private' }); 'INSTALL' }
    Set-Answers -Items (@($script:menuInstall) + (New-ReviewSteps -Fixture $fixture -Overrides @{ 14 = $drift }))
    $code = Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout 6>$null 3>$null
    Expect ($code -eq 1) "exit $code"
    Expect ($global:CoworkerStubInstallCalls.Count -eq 0) 'install ran after subnet drift'
    Expect ($script:mock.SavedScopes.Count -eq 0) 'scope saved after subnet drift'
}

Check 'malformed scope answers re-ask and a valid one is accepted' {
    $fixture = New-HappyFixture -Name 'malformed-scope'
    $steps = New-ReviewSteps -Fixture $fixture
    $items = @($steps[0..3]) + @('Any', '0.0.0.0/0', '192.168.10.0/16') + @($steps[4..14])
    Set-Answers -Items (@($script:menuInstall) + $items)
    $code = Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout 6>$null 3>$null
    Expect ($code -eq 0) "exit $code"
    Expect ($script:mock.SavedScopes.Count -eq 1 -and $script:mock.SavedScopes[0] -ceq '192.168.10.20') 'valid scope not used'
}

Check 'malformed Main backup refuses before any change' {
    $fixture = New-HappyFixture -Name 'bad-backup'
    $notSqlite = Join-Path $fixture.Root 'backup/not-a-db.db'
    New-Item -ItemType Directory -Path (Split-Path -Parent $notSqlite) -Force | Out-Null
    [IO.File]::WriteAllText($notSqlite, 'plain text backup')
    Set-Answers -Items (@($script:menuInstall) + (New-ReviewSteps -Fixture $fixture -Overrides @{ 6 = $notSqlite }))
    $code = Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout 6>$null 3>$null
    Expect ($code -eq 1) "exit $code"
    Expect ($global:CoworkerStubInstallCalls.Count -eq 0 -and $script:mock.Receipts.Count -eq 0) 'change after bad backup'
}

Check 'pricing rejection blocks the install before the final confirmation' {
    $fixture = New-HappyFixture -Name 'bad-pricing'
    $script:mock.PricingJson = (@{ revision = 'sha256:' + ('a' * 64); items = @(@{ provider = ''; model = 'low'; status = 'bogus'; allowed = $true; rule_id = $null }) } | ConvertTo-Json -Depth 8 -Compress)
    Set-Answers -Items (@($script:menuInstall) + (New-ReviewSteps -Fixture $fixture))
    $code = Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout 6>$null 3>$null
    Expect ($code -eq 1) "exit $code"
    Expect ($global:CoworkerStubInstallCalls.Count -eq 0) 'install ran after a rejected pricing answer'
}

Check 'existing firewall exposure wider than the scope blocks the install' {
    $fixture = New-HappyFixture -Name 'exposed'
    $script:mock.Exposed = $true
    Set-Answers -Items (@($script:menuInstall) + (New-ReviewSteps -Fixture $fixture))
    $code = Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout 6>$null 3>$null
    Expect ($code -eq 1) "exit $code"
    Expect ($global:CoworkerStubInstallCalls.Count -eq 0) 'install ran despite exposure'
}

Check 'install failure after the change started returns 2, sanitized, and never prints the canaries' {
    $fixture = New-HappyFixture -Name 'install-fails'
    $global:CoworkerStubInstallFailure = 'install step failed near CANARY-MGMT-7f3a'
    $global:CoworkerStubInstallNoise = 'native output CANARY-LOGIN-9c1e leaked'
    Set-Answers -Items (@($script:menuInstall) + (New-ReviewSteps -Fixture $fixture))
    $output = & { Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout } *>&1
    $text = $output | Out-String
    $codes = @($output | Where-Object { $_ -is [int] })
    Expect ($codes.Count -eq 1 -and $codes[0] -eq 2) "exit $($codes -join ',')"
    Expect ((@($script:mock.Receipts | ForEach-Object { $_.State })) -join ',' -ceq 'intent,failed') 'receipt sequence'
    Expect (-not $text.Contains('CANARY-MGMT-7f3a')) 'management key canary printed'
    Expect (-not $text.Contains('CANARY-LOGIN-9c1e')) 'login canary printed from nested output'
    Expect ($text.Contains('[redacted]')) 'failure not sanitized'
}

Check 'failed verification reports 3, prints sanitized FAIL line only, and records verification-pending' {
    $fixture = New-HappyFixture -Name 'verify-fails'
    $global:CoworkerStubGateExit = 1
    Set-Answers -Items (@($script:menuInstall) + (New-ReviewSteps -Fixture $fixture))
    $output = & { Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout } *>&1
    $text = $output | Out-String
    $codes = @($output | Where-Object { $_ -is [int] })
    Expect ($codes.Count -eq 1 -and $codes[0] -eq 3) "exit $($codes -join ',')"
    Expect ((@($script:mock.Receipts | ForEach-Object { $_.State })) -join ',' -ceq 'intent,verification-pending') 'receipt sequence'
    Expect (-not $text.Contains('CANARY-OIDC-5d2b')) 'gate canary printed'
    Expect ($text -match 'FAIL') 'gate failure not summarized'
}

Check 'readiness timeout is a verification failure (3), not a pass' {
    $fixture = New-HappyFixture -Name 'not-ready'
    $script:mock.ReadyOk = $false
    Set-Answers -Items (@($script:menuInstall) + (New-ReviewSteps -Fixture $fixture))
    $code = Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout 6>$null 3>$null
    Expect ($code -eq 3) "exit $code"
}

Check 'install is refused on a running host without asking anything' {
    $fixture = New-HappyFixture -Name 'not-clean'
    Set-InstalledFixture -Fixture $fixture -Running
    Set-Answers -Items (New-ReviewSteps -Fixture $fixture)
    $code = Invoke-CoworkerGuidedInstall -Package $fixture.Package -Generation $script:mock.Generation -Layout $fixture.Layout 6>$null 3>$null
    Expect ($code -eq 1) "exit $code"
    Expect ($script:mock.Prompts.Count -eq 0) 'prompted on a refused install'
}

Check 'retained data: menu offers the retained install; declined consent changes nothing' {
    $fixture = New-HappyFixture -Name 'retained-decline'
    New-Item -ItemType Directory -Path $fixture.Layout.ConfigRoot -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $fixture.Layout.ConfigRoot 'old-settings.env'), 'OLD=1')
    $status = Get-CoworkerManagerStatus -Layout $fixture.Layout -Generation $script:mock.Generation
    Expect ($status.State -eq 'RetainedData') "state was $($status.State)"
    $install = Get-CoworkerMenuActions -Status $status | Where-Object Id -eq 'install'
    Expect ($install.Enabled -and $install.Label -ceq (Get-CoworkerText -Key 'menu.installRetained')) 'retained install not offered'
    $steps = New-ReviewSteps -Fixture $fixture
    Set-Answers -Items (@($steps[0], 'c'))
    $code = Invoke-CoworkerGuidedInstall -Package $fixture.Package -Generation $script:mock.Generation -Layout $fixture.Layout 6>$null 3>$null
    Expect ($code -eq 0) "exit $code"
    Expect ($global:CoworkerStubInstallCalls.Count -eq 0 -and $script:mock.Receipts.Count -eq 0) 'change after declined retained consent'
}

Check 'retained data: consent names the retained files, then the install completes and regenerates settings' {
    $fixture = New-HappyFixture -Name 'retained-consent'
    New-Item -ItemType Directory -Path $fixture.Layout.ConfigRoot -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $fixture.Layout.ConfigRoot 'old-settings.env'), 'OLD=1')
    $steps = New-ReviewSteps -Fixture $fixture
    Set-Answers -Items (@($script:menuInstall, $steps[0], 'yes') + @($steps[1..14]))
    $output = & { Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout } *>&1
    $text = $output | Out-String
    $codes = @($output | Where-Object { $_ -is [int] })
    Expect ($codes.Count -eq 1 -and $codes[0] -eq 0) "exit $($codes -join ',')"
    Expect ($text.Contains('old-settings.env')) 'retained names not shown'
    Expect ($global:CoworkerStubInstallCalls.Count -eq 1) 'install not run after consent'
}

Check 'retained data that changes after review stops the install (exit 1)' {
    $fixture = New-HappyFixture -Name 'retained-drift'
    New-Item -ItemType Directory -Path $fixture.Layout.ConfigRoot -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $fixture.Layout.ConfigRoot 'old-settings.env'), 'OLD=1')
    $steps = New-ReviewSteps -Fixture $fixture -Overrides @{ 14 = { [IO.File]::WriteAllText((Join-Path $fixture.Layout.ConfigRoot 'late.env'), 'LATE=1'); 'INSTALL' } }
    Set-Answers -Items (@($script:menuInstall, $steps[0], 'yes') + @($steps[1..14]))
    $code = Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout 6>$null 3>$null
    Expect ($code -eq 1) "exit $code"
    Expect ($global:CoworkerStubInstallCalls.Count -eq 0) 'install ran after retained data changed'
}

Check 'login password entered twice: mismatch re-asks both entries; the confirmed value is the one installed' {
    $fixture = New-HappyFixture -Name 'password-retype'
    $steps = New-ReviewSteps -Fixture $fixture
    $items = @($steps[0..11]) + @('CANARY-LOGIN-9c1e', 'typo-not-same', 'CANARY-LOGIN-9c1e', 'CANARY-LOGIN-9c1e') + @($steps[14])
    Set-Answers -Items (@($script:menuInstall) + $items)
    $code = Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout 6>$null 3>$null
    Expect ($code -eq 0) "exit $code"
    $plain = [System.Net.NetworkCredential]::new('', $global:CoworkerStubInstallCalls[0].Parameters.LoginPassword).Password
    Expect ($plain -ceq 'CANARY-LOGIN-9c1e') 'installed password is not the confirmed one'
    Expect (@($script:mock.Prompts | Where-Object { $_ -eq (Get-CoworkerText -Key 'secret.loginConfirm') }).Count -eq 2) 'confirmation not asked again'
}

Check 'login password that never matches three times cancels with 0 and installs nothing' {
    $fixture = New-HappyFixture -Name 'password-never'
    $steps = New-ReviewSteps -Fixture $fixture
    $items = @($steps[0..11]) + @('a1', 'a2', 'b1', 'b2', 'c1', 'c2')
    Set-Answers -Items (@($script:menuInstall) + $items)
    $code = Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout 6>$null 3>$null
    Expect ($code -eq 0) "exit $code"
    Expect ($global:CoworkerStubInstallCalls.Count -eq 0) 'install ran after unconfirmed password'
}

Check 'adoption: the live owned rule is adopted only when the real predicate, the effective policy and the subnet all hold' {
    $fixture = New-HappyFixture -Name 'adopt-good'
    Set-InstalledFixture -Fixture $fixture -Running
    $script:mock.FirewallRules = @(New-FirewallRuleFixture)
    $status = Get-CoworkerManagerStatus -Layout $fixture.Layout -Generation $script:mock.Generation
    Expect ($status.AdoptionCandidate.Ok) "candidate refused: $($status.AdoptionCandidate.ReasonKey) $($status.AdoptionCandidate.Reason)"
    Expect ($status.AdoptionCandidate.Scope.Canonical -ceq '192.168.10.20') 'adopted scope wrong'
    Expect ((Get-CoworkerMenuActions -Status $status | Where-Object Id -eq 'adopt').Enabled) 'adopt action not offered'
}

Check 'adoption refused: same-name Block rule is foreign and never reads as ours' {
    $fixture = New-HappyFixture -Name 'adopt-block'
    Set-InstalledFixture -Fixture $fixture -Running
    $script:mock.FirewallRules = @(New-FirewallRuleFixture -Action 'Block')
    Expect (-not (Test-CoworkerFirewallRuleOwned -Rule $script:mock.FirewallRules[0] -Port 8319)) 'Block rule owned'
    $status = Get-CoworkerManagerStatus -Layout $fixture.Layout -Generation $script:mock.Generation
    Expect ($status.AdoptionCandidate.ReasonKey -ceq 'adopt.notOwned') "reason $($status.AdoptionCandidate.ReasonKey)"
    Expect (-not (Get-CoworkerMenuActions -Status $status | Where-Object Id -eq 'adopt').Enabled) 'adopt offered for a Block rule'
}

Check 'owned-rule predicate: exact name, Inbound, Allow, enabled, Private, TCP or 6, single exact port' {
    $ok = New-FirewallRuleFixture
    Expect (Test-CoworkerFirewallRuleOwned -Rule $ok -Port 8319) 'exact owned rule refused'
    Expect (Test-CoworkerFirewallRuleOwned -Rule (New-FirewallRuleFixture -Protocol '6') -Port 8319) 'numeric TCP refused'
    Expect (-not (Test-CoworkerFirewallRuleOwned -Rule (New-FirewallRuleFixture -Action 'Block') -Port 8319)) 'Block owned'
    Expect (-not (Test-CoworkerFirewallRuleOwned -Rule (New-FirewallRuleFixture -Profile 'Public') -Port 8319)) 'Public owned'
    Expect (-not (Test-CoworkerFirewallRuleOwned -Rule (New-FirewallRuleFixture -Profile 'Private,Public') -Port 8319)) 'multi-profile owned'
    Expect (-not (Test-CoworkerFirewallRuleOwned -Rule (New-FirewallRuleFixture -LocalPort '8319-8320') -Port 8319)) 'port range owned'
    Expect (-not (Test-CoworkerFirewallRuleOwned -Rule (New-FirewallRuleFixture -Protocol 'UDP') -Port 8319)) 'UDP owned'
    Expect (-not (Test-CoworkerFirewallRuleOwned -Rule (New-FirewallRuleFixture -Direction 'Outbound') -Port 8319)) 'outbound owned'
    Expect (-not (Test-CoworkerFirewallRuleOwned -Rule (New-FirewallRuleFixture -Name 'Other-TCP8319') -Port 8319)) 'foreign name owned'
    Expect (-not (Test-CoworkerFirewallRuleOwned -Rule (New-FirewallRuleFixture -Enabled 'False') -Port 8319)) 'disabled rule owned'
}

Check 'effective policy: no Private fallback when no profile is active; an overlapping Block voids coverage' {
    $script:mock.FirewallRules = @(New-FirewallRuleFixture)
    $script:mock.Profiles = @()
    Expect (-not (Test-CoworkerPortCovered -Port 8319 -RemoteScope '192.168.10.20')) 'coverage assumed Private with no active profile'
    $script:mock.Profiles = @([pscustomobject]@{ InterfaceIndex = 1; NetworkCategory = 'Private' })
    Expect (Test-CoworkerPortCovered -Port 8319 -RemoteScope '192.168.10.20') 'owned allow not covering scope'
    $script:mock.FirewallRules = @((New-FirewallRuleFixture), (New-FirewallRuleFixture -Name 'Foreign-Block' -Action 'Block' -RemoteAddress @('Any')))
    Expect (-not (Test-CoworkerPortCovered -Port 8319 -RemoteScope '192.168.10.20')) 'overlapping block did not void coverage'
}

Check 'adoption refused when effective policy does not cover the scope or foreign exposure exists' {
    $fixture = New-HappyFixture -Name 'adopt-refused'
    Set-InstalledFixture -Fixture $fixture -Running
    $script:mock.FirewallRules = @(New-FirewallRuleFixture)
    $script:mock.Profiles = @()
    $uncovered = Get-CoworkerManagerStatus -Layout $fixture.Layout -Generation $script:mock.Generation
    Expect (-not $uncovered.AdoptionCandidate.Ok -and $uncovered.AdoptionCandidate.ReasonKey -ceq 'adopt.notCovered') "reason $($uncovered.AdoptionCandidate.ReasonKey)"
    $script:mock.Profiles = @([pscustomobject]@{ InterfaceIndex = 1; NetworkCategory = 'Private' })
    $script:mock.Exposed = $true
    $exposed = Get-CoworkerManagerStatus -Layout $fixture.Layout -Generation $script:mock.Generation
    Expect (-not $exposed.AdoptionCandidate.Ok -and $exposed.AdoptionCandidate.ReasonKey -ceq 'adopt.foreign') "reason $($exposed.AdoptionCandidate.ReasonKey)"
}

Check 'adoption writes the scope after approval, and a rule that changed before the lock writes nothing' {
    $fixture = New-HappyFixture -Name 'adopt-write'
    Set-InstalledFixture -Fixture $fixture -Running
    $script:mock.FirewallRules = @(New-FirewallRuleFixture)
    $status = Get-CoworkerManagerStatus -Layout $fixture.Layout -Generation $script:mock.Generation
    Set-Answers -Items @('yes')
    $code = Invoke-CoworkerScopeAdoptionOperation -Layout $fixture.Layout -Candidate $status.AdoptionCandidate 6>$null 3>$null
    Expect ($code -eq 0) "exit $code"
    Expect ($script:mock.SavedScopes.Count -eq 1 -and $script:mock.SavedScopes[0] -ceq '192.168.10.20') 'scope not adopted'

    $script:mock.Scope = $null
    $script:mock.SavedScopes.Clear()
    $script:mock.FirewallRules = @(New-FirewallRuleFixture)
    $status = Get-CoworkerManagerStatus -Layout $fixture.Layout -Generation $script:mock.Generation
    $changed = { $script:mock.FirewallRules = @(New-FirewallRuleFixture -RemoteAddress @('192.168.10.30')); 'yes' }
    Set-Answers -Items @($changed)
    $code = Invoke-CoworkerScopeAdoptionOperation -Layout $fixture.Layout -Candidate $status.AdoptionCandidate 6>$null 3>$null
    Expect ($code -eq 1) "exit $code after rule changed"
    Expect ($script:mock.SavedScopes.Count -eq 0) 'scope written after the rule changed'
}

Check 'one operation per invocation: a status session leaves the next queued answer unread' {
    $fixture = New-HappyFixture -Name 'one-op'
    Set-Answers -Items @('0', 'INSTALL')
    $output = & { Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout } *>&1
    $codes = @($output | Where-Object { $_ -is [int] })
    Expect ($codes.Count -eq 1 -and $codes[0] -eq 0) "exit $($codes -join ',')"
    Expect ($script:mock.Answers.Count -eq 1) "answers left $($script:mock.Answers.Count)"
}

Check 'language: fa is the default; en package language prints English only' {
    $fixture = New-HappyFixture -Name 'language'
    $fa = Get-CoworkerText -Key 'status.state' -Arguments @('x') -Language 'fa'
    $en = Get-CoworkerText -Key 'status.state' -Arguments @('x') -Language 'en'
    Set-Answers -Items @('0')
    $faOutput = (& { Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout } *>&1) | Out-String
    Expect ($faOutput.Contains((Get-CoworkerText -Key 'status.state' -Arguments @((Get-CoworkerText -Key 'state.CleanInstall' -Language 'fa')) -Language 'fa'))) 'default output not Persian'
    $englishPackage = $fixture.Package | Select-Object *
    $englishPackage | Add-Member -NotePropertyName Language -NotePropertyValue 'en' -Force
    Set-Answers -Items @('0')
    $enOutput = (& { Invoke-CoworkerManagerSession -Package $englishPackage -Layout $fixture.Layout } *>&1) | Out-String
    Expect ($enOutput.Contains('State: Clean install') -and -not $enOutput.Contains($fa)) 'english output not English'
    Expect ($en -cne $fa) 'languages identical'
}

Check 'session refuses an unsupported package language before any operation' {
    $fixture = New-HappyFixture -Name 'bad-language'
    $bad = $fixture.Package | Select-Object *
    $bad | Add-Member -NotePropertyName Language -NotePropertyValue 'de' -Force
    Set-Answers -Items @('0')
    Expect-Throw { Invoke-CoworkerManagerSession -Package $bad -Layout $fixture.Layout } 'not supported'
    Expect ($script:mock.Prompts.Count -eq 0) 'prompted with an unsupported language'
}

Check 'static contract: env key lists equal the installer hashtables' {
    $installText = [IO.File]::ReadAllText((Join-Path $windowsDir 'Install-CoworkerKeeper.ps1'))
    foreach ($pair in @(@('overrides', $script:CoworkerEnvOverrideKeys), @('coworkerOnly', $script:CoworkerEnvOnlyKeys))) {
        $match = [regex]::Match($installText, "\`$$($pair[0]) = \[ordered\]@\{(?<body>.*?)\r?\n\}", 'Singleline')
        Expect $match.Success "installer block $($pair[0]) not found"
        $installKeys = @([regex]::Matches($match.Groups['body'].Value, "'([A-Z_]+)'\s*=") | ForEach-Object { $_.Groups[1].Value })
        Expect ((Compare-Object ($installKeys | Sort-Object) (@($pair[1]) | Sort-Object)).Count -eq 0) "key list drift in $($pair[0])"
    }
}

Check 'static contract: the installer splat keys are real installer parameters (AST)' {
    $errors = $null
    $installAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $windowsDir 'Install-CoworkerKeeper.ps1'), [ref]$null, [ref]$errors)
    $installParams = @($installAst.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
    $managerAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $windowsDir 'Manage-CoworkerKeeper.ps1'), [ref]$null, [ref]$errors)
    $hashtable = $managerAst.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.HashtableAst] -and
            @($node.KeyValuePairs | ForEach-Object { $_.Item1.Value }) -contains 'KeeperZipPath'
        }, $true) | Select-Object -First 1
    Expect ($null -ne $hashtable) 'installer splat hashtable not found'
    $keys = @($hashtable.KeyValuePairs | ForEach-Object { $_.Item1.Value })
    Expect ($keys.Count -ge 7) "too few splat keys: $($keys -join ',')"
    foreach ($key in $keys) { Expect ($installParams -ccontains $key) "installer has no parameter '$key'" }
}

Check 'static contract: the controller reads prompts only through the two input boundaries and never exits itself' {
    $text = [IO.File]::ReadAllText((Join-Path $windowsDir 'Manage-CoworkerKeeper.ps1'))
    Expect (([regex]::Matches($text, 'Read-Host')).Count -eq 2) 'Read-Host used outside the input boundaries'
    Expect (-not ($text -cmatch '(?m)^\s*exit(\s|$)')) 'controller calls exit'
    Expect (-not ($text -match 'Invoke-Expression|\biex\b')) 'controller evaluates strings'
}

Check 'static contract: every catalog key the controller uses exists, and state keys exist for every state' {
    $text = [IO.File]::ReadAllText((Join-Path $windowsDir 'Manage-CoworkerKeeper.ps1'))
    $used = [regex]::Matches($text, "-Key '([a-z][A-Za-z0-9.]*)'") | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique
    foreach ($key in $used) { Expect ($script:CoworkerTextCatalog.ContainsKey($key)) "missing catalog key '$key'" }
    foreach ($state in @('CleanInstall', 'RetainedData', 'Running', 'Stopped', 'Interrupted', 'Mixed', 'Unknown')) {
        Expect ($script:CoworkerTextCatalog.ContainsKey("state.$state") -and $script:CoworkerTextCatalog.ContainsKey("next.$state")) "state texts missing for $state"
    }
    foreach ($trust in @('Trusted', 'Untrusted', 'NotApplicable', 'Unavailable')) {
        Expect ($script:CoworkerTextCatalog.ContainsKey("trust.state.$trust")) "trust text missing for $trust"
    }
}

Check 'controller run as a process without a verified package emits exactly one result object' {
    $manager = Join-Path $windowsDir 'Manage-CoworkerKeeper.ps1'
    $psi = [System.Diagnostics.ProcessStartInfo]::new('pwsh')
    foreach ($argument in @('-NoProfile', '-NonInteractive', '-File', $manager)) { $psi.ArgumentList.Add($argument) }
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    $process = [System.Diagnostics.Process]::Start($psi)
    $process.StandardInput.Close()
    $stdout = $process.StandardOutput.ReadToEnd()
    [void]$process.StandardError.ReadToEnd()
    $process.WaitForExit(120000) | Out-Null
    $plainOutput = [regex]::Replace($stdout, "\x1b\[[0-9;]*m", '')
    Expect (([regex]::Matches($plainOutput, 'ExitCode')).Count -eq 1) "output had: $plainOutput"
    $outputLines = @($plainOutput -split "\r?\n" | ForEach-Object { $_.Trim() })
    Expect (($outputLines -contains 'ExitCode') -and ($outputLines -contains '1')) "expected ExitCode 1 for a run without a verified package; output lines: $($outputLines -join ' | ')"
}

Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath $script:holdRecordRoot -Recurse -Force -ErrorAction SilentlyContinue

Write-Host ''
Write-Host "$($script:passed) passed, $($script:failed) failed" -ForegroundColor $(if ($script:failed -eq 0) { 'Green' } else { 'Red' })
if ($script:failed -gt 0) { exit 1 }
exit 0
