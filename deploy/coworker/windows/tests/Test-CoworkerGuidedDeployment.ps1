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

. (Join-Path $PSScriptRoot 'Use-SuiteTempRoot.ps1') -SuiteScriptPath $PSCommandPath -SuiteParameters $PSBoundParameters
if ($null -ne $suiteExitCode) { exit $suiteExitCode }

$ErrorActionPreference = 'Stop'
$windowsDir = Split-Path -Parent $PSScriptRoot
. (Join-Path $windowsDir 'Manage-CoworkerKeeper.ps1')
. (Join-Path $PSScriptRoot 'Use-IsolatedCoworkerState.ps1')
# Kept before the backup mock below replaces the function, so the real command can still be exercised.
$script:realKeeperBackupCommand = (Get-Command -Name Invoke-CoworkerKeeperBackupCommand -CommandType Function).ScriptBlock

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
        AppRoot          = (Join-Path $Root 'cpa-usage-keeper-coworker')
        ConfigRoot       = (Join-Path (Join-Path $Root 'profile') '.cpa-usage-keeper-coworker')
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
        Language         = 'fa'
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
        RetainedNames = @(); TrustState = 'NotApplicable'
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
        [string] $Profile = 'Domain, Private',
        [string] $Protocol = 'TCP',
        [string] $LocalPort = '8319',
        [string[]] $RemoteAddress = @('192.168.10.20'),
        [string[]] $LocalAddress = @('Any'),
        [string] $RemotePort = 'Any',
        [string] $Package = '',
        [string] $Owner = ''
    )
    return [pscustomobject]@{
        Name          = $Name
        DisplayName   = $Name
        Direction     = $Direction
        Action        = $Action
        Enabled       = $Enabled
        Profile       = $Profile
        Owner         = $Owner
        PortFilter        = [pscustomobject]@{ Protocol = $Protocol; LocalPort = @($LocalPort); RemotePort = @($RemotePort) }
        AddressFilter     = [pscustomobject]@{ RemoteAddress = $RemoteAddress; LocalAddress = $LocalAddress }
        ApplicationFilter = [pscustomobject]@{ Program = 'Any'; Package = $Package }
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

Check 'scope grammar: Any, wildcard, empty, public, malformed and out-of-private-range entries refused' {
    foreach ($bad in @('Any', 'any', '*', '', '0.0.0.0/0', '8.8.8.8', '169.254.1.1', '127.0.0.1', '100.64.0.1', '172.32.0.1',
            '192.168.10.300', '10.0.0.0/255.0.255.0', 'example.com', 'LocalSubnet', '192.168.1.0/24,8.8.8.8', '192.168.1.0/24,',
            'a,,b', '192.168.0.0/15', '172.15.255.255-172.16.0.5', '10.255.255.255-11.0.0.0')) {
        Expect-Throw { ConvertTo-CoworkerNetworkScope -Text $bad } '' | Out-Null
    }
}

Check 'scope grammar: comma lists, private keyword, merging and mask form' {
    $two = ConvertTo-CoworkerNetworkScope -Text '192.168.2.0/24,192.168.22.0/24'
    Expect ($two.Canonical -ceq '192.168.2.0/24,192.168.22.0/24' -and $two.RangeCount -eq 2 -and $two.Count -eq 512) 'two subnets'
    $all = '10.0.0.0/8,172.16.0.0/12,192.168.0.0/16'
    foreach ($text in @('private', ' PRIVATE ', 'private,192.168.5.0/24')) {
        $p = ConvertTo-CoworkerNetworkScope -Text $text
        Expect ($p.Canonical -ceq $all -and $p.Count -eq 17891328) "private keyword: $text"
    }
    $mixed = ConvertTo-CoworkerNetworkScope -Text ' 192.168.1.5, 10.1.0.0/16 ,172.16.0.1-172.16.0.9'
    Expect ($mixed.Canonical -ceq '10.1.0.0/16,172.16.0.1-172.16.0.9,192.168.1.5') "mixed: $($mixed.Canonical)"
    Expect ((ConvertTo-CoworkerNetworkScope -Text '192.168.1.0/24,192.168.1.10').Canonical -ceq '192.168.1.0/24') 'contained entry'
    Expect ((ConvertTo-CoworkerNetworkScope -Text '192.168.0.0/24,192.168.1.0/24').Canonical -ceq '192.168.0.0/23') 'adjacent blocks'
    Expect ((ConvertTo-CoworkerNetworkScope -Text '192.168.1.0/24,192.168.2.0/24').Canonical -ceq '192.168.1.0-192.168.2.255') 'adjacent unaligned'
    Expect ((ConvertTo-CoworkerNetworkScope -Text '192.168.1.0/255.255.255.0').Canonical -ceq '192.168.1.0/24') 'mask form'
    foreach ($size in 1..24) {
        $text = ConvertTo-CoworkerRangeText -Start 167772160 -End (167772160 + [math]::Pow(2, $size) - 1)
        Expect ($text -ceq "10.0.0.0/$(32 - $size)") "aligned block 2^$size written as $text"
    }
    Expect ((ConvertTo-CoworkerScopeRanges -Scope '192.168.1.0/24,') -eq $null) 'trailing comma should be unparseable'
}

Check 'remote address set comparison absorbs order, mask form and merged ranges' {
    $expected = '192.168.2.0/24,192.168.22.0/24'
    Expect (Test-CoworkerRemoteAddressSetEqual -Actual @('192.168.22.0/24', '192.168.2.0/24') -Expected $expected) 'reordered'
    Expect (Test-CoworkerRemoteAddressSetEqual -Actual @('192.168.2.0/255.255.255.0', '192.168.22.0/255.255.255.0') -Expected $expected) 'mask form'
    Expect (Test-CoworkerRemoteAddressSetEqual -Actual @('192.168.0.0/24', '192.168.1.0/24') -Expected '192.168.0.0/23') 'merged'
    Expect (Test-CoworkerRemoteAddressSetEqual -Actual @('Any') -Expected 'Any') 'Any'
    Expect (-not (Test-CoworkerRemoteAddressSetEqual -Actual @('192.168.2.0/24') -Expected $expected)) 'missing token equal'
    Expect (-not (Test-CoworkerRemoteAddressSetEqual -Actual @('192.168.2.0/24', '192.168.22.0/24', '10.0.0.1') -Expected $expected)) 'extra token equal'
    Expect (-not (Test-CoworkerRemoteAddressSetEqual -Actual @('Any') -Expected $expected)) 'Any vs list'
    Expect (-not (Test-CoworkerRemoteAddressSetEqual -Actual @('192.168.2.0/24') -Expected 'Any')) 'list vs Any'
    Expect (-not (Test-CoworkerRemoteAddressSetEqual -Actual @('LocalSubnet') -Expected $expected)) 'keyword'
    Expect (-not (Test-CoworkerRemoteAddressSetEqual -Actual @() -Expected $expected)) 'empty'
    $tokens = @(Get-CoworkerScopeTokens -Scope $expected)
    Expect ($tokens.Count -eq 2 -and $tokens[0] -ceq '192.168.2.0/24' -and @(Get-CoworkerScopeTokens -Scope 'Any')[0] -ceq 'Any') 'tokens'
}

Check 'foreign exposure evaluates against the allowed range set' {
    $allowed = '192.168.2.0/24,192.168.22.0/24'
    $rule = { param($remote) [pscustomobject]@{ Name = 'foreign'; Direction = 'Inbound'; Action = 'Allow'; Enabled = $true; Protocol = 'TCP'; LocalPort = '8080'; Profile = 'Private'; RemoteAddress = $remote } }
    foreach ($case in @(
            @{ Remote = @('192.168.22.0/28'); Exposed = $false },
            @{ Remote = @('192.168.2.0/255.255.255.0'); Exposed = $false },
            @{ Remote = @('192.168.0.0/16'); Exposed = $true },
            @{ Remote = @('192.168.2.0-192.168.22.255'); Exposed = $true },
            @{ Remote = @('LocalSubnet'); Exposed = $true })) {
        $result = Test-CoworkerForeignExposure -Rules @(& $rule $case.Remote) -Port 8080 -AllowedRemoteAddress $allowed -KeeperProgramPath 'C:\keeper\cpa-usage-keeper.exe'
        Expect ($result.Exposed -eq $case.Exposed) "remote $($case.Remote): exposed=$($result.Exposed)"
    }
}

Check 'protected scope file: multi-range and legacy schemas' {
    $dir = Join-Path $tempRoot 'protected-scope-multi'
    $path = Join-Path $dir 'network-scope.json'
    Save-CoworkerProtectedNetworkScope -Scope (ConvertTo-CoworkerNetworkScope -Text '192.168.2.0/24,192.168.22.0/24') -Path $path
    Expect ((Get-Content -LiteralPath $path -Raw) -match '"Schema":2') 'multi-range should use schema 2'
    Expect ((Read-CoworkerProtectedNetworkScope -Path $path).Canonical -ceq '192.168.2.0/24,192.168.22.0/24') 'multi round trip'
    Save-CoworkerProtectedNetworkScope -Scope (ConvertTo-CoworkerNetworkScope -Text '192.168.10.0/24') -Path $path
    Expect ((Get-Content -LiteralPath $path -Raw) -match '"Schema":1') 'small single scope should keep schema 1'
    Save-CoworkerProtectedNetworkScope -Scope (ConvertTo-CoworkerNetworkScope -Text 'private') -Path $path
    Expect ((Get-Content -LiteralPath $path -Raw) -match '"Schema":2') 'private should use schema 2'
    [IO.File]::WriteAllText($path, '{"Schema":1,"Scope":"100.64.0.5"}')
    Expect ((Read-CoworkerProtectedNetworkScope -Path $path).Canonical -ceq '100.64.0.5') 'legacy non-private schema 1 must still load'
    [IO.File]::WriteAllText($path, '{"Schema":1,"Scope":"192.168.1.0/24,192.168.2.0/24"}')
    Expect-Throw { Read-CoworkerProtectedNetworkScope -Path $path } 'unsupported shape'
    [IO.File]::WriteAllText($path, '{"Schema":2,"Scope":"8.8.8.8"}')
    Expect-Throw { Read-CoworkerProtectedNetworkScope -Path $path } 'refused'
    [IO.File]::WriteAllText($path, '{"Schema":2,"Scope":"192.168.22.0/24,192.168.2.0/24"}')
    Expect-Throw { Read-CoworkerProtectedNetworkScope -Path $path } 'canonical'
    [IO.File]::WriteAllText($path, '{"Schema":"2","Scope":"192.168.2.0/24"}')
    Expect-Throw { Read-CoworkerProtectedNetworkScope -Path $path } 'unsupported shape'
    [IO.File]::WriteAllText($path, '{"Schema":3,"Scope":"192.168.2.0/24"}')
    Expect-Throw { Read-CoworkerProtectedNetworkScope -Path $path } 'unsupported shape'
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

Check 'language: missing package language is en; en accepted; others refused; fallback and unknown key rules hold' {
    Expect ((Resolve-CoworkerLanguage -Package ([pscustomobject]@{ Tag = 'x' })) -ceq 'en') 'default not en'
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
    Expect ((Get-CoworkerManagerState -Status (New-StatusFixture @{ ServiceState = 'Present'; AppInstalled = $true; TrustState = 'Untrusted'; UpgradeSourceTag = 'v1.0.0' })) -eq 'Upgradable') 'pinned source not Upgradable'
    Expect ((Get-CoworkerManagerState -Status (New-StatusFixture @{ JournalState = 'Present'; UpgradeSourceTag = 'v1.0.0' })) -eq 'Interrupted') 'journal does not win over Upgradable'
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
    $noEnv = Get-CoworkerMenuActions -Status (New-StatusFixture)
    Expect (($noEnv | Where-Object Id -eq 'install').Enabled) 'install disabled on clean host without an incumbent env'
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

Check 'Main database: SQLite header and own database checks' {
    $root = Join-Path $tempRoot 'db-checks'
    New-Item -ItemType Directory -Path $root | Out-Null
    $layout = New-TestLayout -Root $root
    $good = New-SqliteFixture -Path (Join-Path $root 'source/app.db')
    $ownPath = Join-Path $layout.ConfigRoot 'app.db'
    Expect-Throw { Assert-CoworkerMainDatabaseChoice -Path $ownPath -Layout $layout } 'coworker database itself'
    Expect ((Assert-CoworkerMainDatabaseChoice -Path $good -Layout $layout) -ceq (ConvertTo-CoworkerManagerPath -Path $good)) 'valid source refused'
    $plain = Join-Path $root 'plain.txt'
    [IO.File]::WriteAllText($plain, 'hello')
    Expect ((Assert-CoworkerMainDatabaseChoice -Path $plain -Layout $layout) -ceq (ConvertTo-CoworkerManagerPath -Path $plain)) 'non-SQLite source refused'
    Expect ((Get-CoworkerMainDatabaseRisks -Path $plain -IncumbentWorkDir $root).Key -contains 'loc.warn.mainNotSqlite') 'non-SQLite source not reported'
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

Check 'layout: Import then Get-CoworkerDefaultLayout reflects a newly written record' {
    $savedAppRoot = $script:CoworkerAppRoot
    $savedRecordPath = $script:CoworkerDeploymentLocationsPath
    $recordRoot = Join-Path $tempRoot 'layout-record'
    $script:CoworkerAppRoot = Join-Path $recordRoot 'cpa-usage-keeper-coworker'
    $script:CoworkerDeploymentLocationsPath = Join-Path $recordRoot 'state' 'deployment-locations.json'
    try {
        $incumbent = Join-Path $recordRoot 'incumbent'
        $workDir = Join-Path $incumbent 'work'
        $configRoot = Join-Path (Join-Path $recordRoot 'profile') '.cpa-usage-keeper-coworker'
        # The real ProfileList never lists a temp folder, so writing and importing the record would both be refused without this stand-in.
        $profileParent = Split-Path -Parent $configRoot
        ${function:Get-CoworkerProfileListPaths} = { @($profileParent) }.GetNewClosure()
        # The runner's temp folder is writable by its own user, so the real app-folder ACL check would refuse every fixture; decision logic stays real.
        ${function:Get-CoworkerAppRootAclFacts} = { param([string] $Path) @([pscustomobject]@{ Path = $Path; Role = 'Target'; Owner = 'S-1-5-32-544'; Aces = @() }) }
        Write-CoworkerDeploymentLocations -Locations @{
            AppRoot          = $script:CoworkerAppRoot
            IncumbentAppRoot = $incumbent
            IncumbentWorkDir = $workDir
            MainSqlitePath   = Join-Path $workDir 'app.db'
            ConfigRoot       = $configRoot
        }
        Import-CoworkerDeploymentLocations
        $layout = Get-CoworkerDefaultLayout
        Expect ($layout.ConfigRoot -ceq $configRoot) "ConfigRoot was '$($layout.ConfigRoot)'"
        Expect ($layout.IncumbentAppRoot -ceq $incumbent) "IncumbentAppRoot was '$($layout.IncumbentAppRoot)'"
        Expect ($layout.IncumbentEnvPath -ceq (Join-Path $incumbent '.env')) "IncumbentEnvPath was '$($layout.IncumbentEnvPath)'"
    }
    finally {
        $script:CoworkerAppRoot = $savedAppRoot
        $script:CoworkerDeploymentLocationsPath = $savedRecordPath
        Import-CoworkerDeploymentLocations -Path (Join-Path $recordRoot 'absent.json')
    }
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
function Invoke-WithGuidedSeams {
    param([hashtable] $Seams, [Parameter(Mandatory)] [scriptblock] $Body)
    $saved = @{}
    foreach ($name in $Seams.Keys) {
        $saved[$name] = (Get-Item -LiteralPath "function:$name").ScriptBlock
        Set-Item -LiteralPath "function:$name" -Value $Seams[$name]
    }
    try { return (& $Body) }
    finally {
        foreach ($name in $saved.Keys) { Set-Item -LiteralPath "function:$name" -Value $saved[$name] }
    }
}

function Reset-Mocks {
    $script:mock = @{
        ServicePresence = 'Absent'; ServiceRunState = 'Stopped'; Journal = $null; Receipt = $null
        Receipts = [System.Collections.Generic.List[object]]::new(); Scope = $null
        SavedScopes = [System.Collections.Generic.List[string]]::new(); ExposureHits = @(); PortInUse = $false
        Adapters = @([pscustomobject]@{ IPAddress = '192.168.10.5'; PrefixLength = 24; Category = 'Private' })
        Profiles = @([pscustomobject]@{ InterfaceIndex = 1; NetworkCategory = 'Private' })
        FirewallRules = @(); FirewallQueryFailure = ''; FirewallWrites = [System.Collections.Generic.List[string]]::new(); ProfileParent = ''; FreeBytes = [long]50GB
        PricingJson = ''; PricingCalls = [System.Collections.Generic.List[object]]::new()
        LockEnters = 0; LockDepth = 0; Answers = [System.Collections.Generic.Queue[object]]::new()
        Prompts = [System.Collections.Generic.List[string]]::new(); ReadyOk = $true; ReadyCalls = 0
        Acl = 'acl-initial'; Identity = $null; Generation = $null; AclFacts = $null
        BackupCalls = [System.Collections.Generic.List[object]]::new(); BackupFailure = $null; BackupWritesSidecars = $false; BackupWritesEmpty = $false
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
function Get-CoworkerForeignExposure {
    [CmdletBinding()]
    param([int] $Port, [string] $AllowedRemoteAddress)
    $hits = @($script:mock.ExposureHits)
    return [pscustomobject]@{ Exposed = ($hits.Count -gt 0); Hits = $hits }
}
function New-ExposureHits {
    param([int] $Count)
    return @(1..$Count | ForEach-Object { [pscustomobject]@{ Name = "{foreign-$_}"; DisplayName = "Foreign rule $_"; Reason = "profile 'Public' is wider than Private" } })
}
function Get-CoworkerAvailableFreeBytes { param([string] $Path) return [long]$script:mock.FreeBytes }
# The keeper's copy is synthetic: it records the call, optionally leaves WAL sidecars beside the Main database,
# and either writes the copy or fails with a partial file that the controller must remove.
function Invoke-CoworkerKeeperBackupCommand {
    param([string] $KeeperPath, [string] $SourcePath, [string] $DestinationPath)
    $script:mock.BackupCalls.Add([pscustomobject]@{
            KeeperPath = $KeeperPath; SourcePath = $SourcePath; DestinationPath = $DestinationPath
            LockDepth = $script:mock.LockDepth; Receipts = $script:mock.Receipts.Count; SavedScopes = $script:mock.SavedScopes.Count
        })
    if ($script:mock.BackupWritesSidecars) {
        foreach ($suffix in '-wal', '-shm') { [IO.File]::WriteAllText("$SourcePath$suffix", 'sidecar') }
    }
    if ($null -ne $script:mock.BackupFailure) {
        [IO.File]::WriteAllText("$DestinationPath.partial", 'partial copy')
        throw $script:mock.BackupFailure
    }
    [IO.File]::WriteAllText($DestinationPath, $(if ($script:mock.BackupWritesEmpty) { '' } else { 'SQLite format 3 copy' }))
}
function Get-CoworkerProfileListPaths { return @($script:mock.ProfileParent) }
# The runner's temp folder is writable by its own user, so the real app-folder ACL check would refuse every fixture; decision logic stays real.
function Get-CoworkerAppRootAclFacts {
    param([string] $Path)
    if ($null -ne $script:mock.AclFacts) { return @($script:mock.AclFacts) }
    return @([pscustomobject]@{ Path = $Path; Role = 'Target'; Owner = 'S-1-5-32-544'; Aces = @() })
}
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
    # A query that fails for a reason other than "no match" (Windows System Error 53) must never read as an empty listing.
    if ($script:mock.FirewallQueryFailure -and $Action -eq $script:mock.FirewallQueryFailure) {
        Write-Error -Message 'The network path was not found.' -ErrorId 'Windows System Error 53' -Category ResourceUnavailable
        return
    }
    $rows = @($script:mock.FirewallRules | Where-Object {
            (-not $Name -or $_.Name -ceq $Name) -and
            (-not $Direction -or $_.Direction -eq $Direction) -and
            (-not $Action -or $_.Action -eq $Action) -and
            (-not $Enabled -or "$($_.Enabled)" -eq $Enabled)
        })
    # The real cmdlet reports an empty query as a non-terminating CmdletizationQuery_NotFound error, not an empty array.
    if ($rows.Count -eq 0) {
        $notFoundId = if ($Name) { 'CmdletizationQuery_NotFound_InstanceID' } else { 'CmdletizationQuery_NotFound' }
        Write-Error -Message 'No MSFT_NetFirewallRule objects found with property matching the query.' -ErrorId $notFoundId -Category ObjectNotFound
        return
    }
    return $rows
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
# Firewall writes record what they did and change the mocked rule set, so the coverage probe sees them.
function New-NetFirewallRule {
    [CmdletBinding()]
    param([string] $Name, [string] $DisplayName, [string] $Direction, [string] $Protocol, $LocalPort,
        [string[]] $RemoteAddress, [string] $Action, [string[]] $Profile)
    $rule = New-FirewallRuleFixture -Name $Name -Direction $Direction -Action $Action -Profile ($Profile -join ', ') -Protocol $Protocol `
        -LocalPort "$LocalPort" -RemoteAddress $RemoteAddress
    $script:mock.FirewallRules = @($script:mock.FirewallRules) + @($rule)
    $script:mock.FirewallWrites.Add("new:$Name")
    return $rule
}
function Set-NetFirewallRule {
    [CmdletBinding()]
    param([Parameter(ValueFromPipeline = $true)] $InputObject, [string] $Name, [string] $Direction, [string] $Action, $Enabled,
        [string[]] $Profile, [string] $Protocol, $LocalPort, [string[]] $RemoteAddress, $RemotePort, $LocalAddress)
    process {
        $target = if ($InputObject) { $InputObject } else { @($script:mock.FirewallRules | Where-Object { $_.Name -ceq $Name })[0] }
        $script:mock.FirewallWrites.Add("set:$($target.Name)")
        $target.Direction = $Direction
        $target.Action = $Action
        $target.Enabled = "$Enabled"
        $target.Profile = $Profile -join ', '
        $target.PortFilter.Protocol = $Protocol
        $target.PortFilter.LocalPort = @($LocalPort | ForEach-Object { "$_" })
        $target.PortFilter.RemotePort = @($RemotePort | ForEach-Object { "$_" })
        $target.AddressFilter.RemoteAddress = @($RemoteAddress)
        $target.AddressFilter.LocalAddress = @($LocalAddress | ForEach-Object { "$_" })
    }
}
function Remove-NetFirewallRule {
    [CmdletBinding()]
    param([Parameter(ValueFromPipeline = $true)] $InputObject)
    process {
        $script:mock.FirewallWrites.Add("remove:$($InputObject.Name)")
        $script:mock.FirewallRules = @($script:mock.FirewallRules | Where-Object { -not [object]::ReferenceEquals($_, $InputObject) })
    }
}

# Fixture with an incumbent env (canary OIDC secret), a SQLite Main database inside WORK_DIR,
# a verified synthetic package, and a layout under the temp root.
function New-HappyFixture {
    param([string] $Name)
    $root = Join-Path $tempRoot $Name
    New-Item -ItemType Directory -Path $root | Out-Null
    $layout = New-TestLayout -Root $root
    New-Item -ItemType Directory -Path (Split-Path -Parent $layout.ConfigRoot) -Force | Out-Null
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
    # The installer stub creates no firewall rule, so the own rule a real install leaves for the
    # default review scope is present from the start; verification checks it.
    $script:mock.FirewallRules = @(New-FirewallRuleFixture)
    $script:mock.ProfileParent = Split-Path -Parent $layout.ConfigRoot
    $script:mock.Generation = Get-CoworkerTrustedGeneration -Package $package
    $script:CoworkerProtectedStateRoot = Join-Path $root 'protected-state'
    return [pscustomobject]@{ Root = $root; Layout = $layout; Package = $package; MainDatabase = $mainDatabase; EnvPath = $layout.IncumbentEnvPath; Work = $work; StateRoot = $script:CoworkerProtectedStateRoot }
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

# Review answers in order. Overrides are keyed by the 12-slot numbering below (index 11 is the final
# typed confirmation). Slot 1 is dropped before returning, because a valid Main database default is not asked.
# The folder confirmation answer is prepended outside the numbering, so returned index N is slot N
# for N >= 2 and the returned array has 12 entries: accept, continue, then slots 2..11.
function New-ReviewSteps {
    param($Fixture, [hashtable] $Overrides = @{})
    $steps = [object[]]@(
        'yes'                       # 0 continue to review
        ''                          # 1 Main database default (asked only when the default is invalid)
        'yes'                       # 2 read approval for direct folder files
        'yes'                       # 3 inherited settings
        '192.168.10.20'             # 4 scope
        'yes'                       # 5 scope approval
        'yes'                       # 6 maintenance window confirmation
        'low'                       # 7 pricing model
        'CANARY-MGMT-7f3a'          # 8 management key (secret)
        'CANARY-LOGIN-9c1e'         # 9 login password (secret)
        'CANARY-LOGIN-9c1e'         # 10 login password confirmation
        'INSTALL'                   # 11 final confirmation
    )
    foreach ($index in $Overrides.Keys) { $steps[[int]$index] = $Overrides[$index] }
    $answers = [System.Collections.Generic.List[object]]::new($steps)
    $answers.RemoveAt(1)
    $answers.Insert(0, $script:locationsAccept)
    return , $answers.ToArray()
}

function Set-Answers {
    param([object[]] $Items)
    $script:mock.Answers = [System.Collections.Generic.Queue[object]]::new()
    foreach ($item in $Items) { $script:mock.Answers.Enqueue($item) }
}

# Menu index of an action, read from the menu itself so registered extensions shift it correctly.
function Get-MenuAnswer {
    param([string] $Id)
    $ids = @(Get-CoworkerMenuActions -Status (New-StatusFixture) | ForEach-Object { $_.Id })
    $index = [array]::IndexOf($ids, $Id)
    if ($index -lt 0) { throw "menu has no action '$Id'" }
    return [string]$index
}

# Session answers: the given answers, then the Exit index, so the loop ends by Exit.
function Set-SessionAnswers {
    param([object[]] $Items)
    Set-Answers -Items (@($Items) + @(Get-MenuAnswer -Id 'exit'))
}

# With no registered extensions, install is menu index 1.
$script:menuInstall = '1'

# Answer to the folder confirmation that keeps the listed folders.
$script:locationsAccept = 'yes'

# ---------------------------------------------------------------------------
# Location validators: a refusal names the rule it broke; an acceptance returns the canonical path.
function New-LocationFixture {
    param([string] $Name)
    $root = Join-Path $tempRoot $Name
    New-Item -ItemType Directory -Path $root | Out-Null
    $layout = New-TestLayout -Root $root
    $profileParent = Split-Path -Parent $layout.ConfigRoot
    New-Item -ItemType Directory -Path $profileParent -Force | Out-Null
    $script:mock.ProfileParent = $profileParent
    $workDir = Join-Path $root 'incumbent-work'
    New-Item -ItemType Directory -Path $workDir | Out-Null
    return [pscustomobject]@{ Root = $root; Layout = $layout; ProfileParent = $profileParent; WorkDir = $workDir }
}

function New-IncumbentEnvFolder {
    param([string] $Path, [string] $WorkDir)
    New-Item -ItemType Directory -Path $Path -Force | Out-Null
    [IO.File]::WriteAllLines((Join-Path $Path '.env'), @("WORK_DIR=$($WorkDir -replace '\\', '/')", 'APP_PORT=8317'))
    return $Path
}

Check 'locations: incumbent validator refuses relative, missing, no .env and inside own roots; warns on a symlinked folder and accepts a valid one' {
    $fixture = New-LocationFixture -Name 'locations-incumbent'
    $layout = $fixture.Layout
    $valid = New-IncumbentEnvFolder -Path (Join-Path $fixture.Root 'incumbent-ok') -WorkDir $fixture.WorkDir
    $result = Assert-CoworkerIncumbentFolderChoice -Path $valid -Layout $layout -ParserPath 'unused-parser.exe'
    Expect ($result.Path -ceq (ConvertTo-CoworkerManagerPath -Path $valid)) 'valid folder not returned canonical'
    Expect ((Split-Path -Leaf $result.Inspection.DefaultDatabasePath) -ceq 'app.db') 'Main database default not derived from WORK_DIR'

    $noEnv = Join-Path $fixture.Root 'incumbent-no-env'
    New-Item -ItemType Directory -Path $noEnv | Out-Null
    $link = Join-Path $fixture.Root 'incumbent-link'
    New-Item -ItemType SymbolicLink -Path $link -Target $valid | Out-Null
    $inApp = New-IncumbentEnvFolder -Path (Join-Path $layout.AppRoot 'incumbent') -WorkDir $fixture.WorkDir
    $inConfig = New-IncumbentEnvFolder -Path (Join-Path $layout.ConfigRoot 'incumbent') -WorkDir $fixture.WorkDir
    Expect-Throw { Assert-CoworkerIncumbentFolderChoice -Path 'relative\incumbent' -Layout $layout -ParserPath 'unused-parser.exe' } 'absolute|fully qualified'
    Expect-Throw { Assert-CoworkerIncumbentFolderChoice -Path (Join-Path $fixture.Root 'incumbent-missing') -Layout $layout -ParserPath 'unused-parser.exe' } 'not found'
    Expect-Throw { Assert-CoworkerIncumbentFolderChoice -Path $noEnv -Layout $layout -ParserPath 'unused-parser.exe' } '\.env'
    Expect ((Get-CoworkerIncumbentRisks -Path $link).Key -contains 'loc.warn.reparsePointRead') 'a link to the incumbent folder was not reported'
    Expect ((Assert-CoworkerIncumbentFolderChoice -Path $link -Layout $layout -ParserPath 'unused-parser.exe').Path -ceq (ConvertTo-CoworkerManagerPath -Path $link)) 'a link to the incumbent folder was refused'
    Expect-Throw { Assert-CoworkerIncumbentFolderChoice -Path $inApp -Layout $layout -ParserPath 'unused-parser.exe' } 'overlaps'
    Expect-Throw { Assert-CoworkerIncumbentFolderChoice -Path $inConfig -Layout $layout -ParserPath 'unused-parser.exe' } 'overlaps'

    $protectedSaved = $script:CoworkerProtectedStateRoot
    $script:CoworkerProtectedStateRoot = Join-Path $fixture.Root 'protected-state'
    try {
        $inProtected = New-IncumbentEnvFolder -Path (Join-Path $script:CoworkerProtectedStateRoot 'incumbent') -WorkDir $fixture.WorkDir
        Expect-Throw { Assert-CoworkerIncumbentFolderChoice -Path $inProtected -Layout $layout -ParserPath 'unused-parser.exe' } 'overlaps'
    }
    finally { $script:CoworkerProtectedStateRoot = $protectedSaved }
}

Check 'locations: Main DB warns on outside WORK_DIR, a link, non-SQLite and a profile-root folder; refuses coworker folders and the coworker database' {
    $fixture = New-LocationFixture -Name 'locations-main-db'
    $layout = $fixture.Layout
    $work = $fixture.WorkDir
    $good = New-SqliteFixture -Path (Join-Path $work 'app.db')
    Expect ((Assert-CoworkerMainDatabaseLocation -Path $good -Layout $layout) -ceq (ConvertTo-CoworkerManagerPath -Path $good)) 'valid Main database refused'

    $outside = New-SqliteFixture -Path (Join-Path $fixture.Root 'elsewhere/app.db')
    Expect ((Assert-CoworkerMainDatabaseLocation -Path $outside -Layout $layout) -ceq (ConvertTo-CoworkerManagerPath -Path $outside)) 'outside Main database refused'
    Expect ((Get-CoworkerMainDatabaseRisks -Path $outside -IncumbentWorkDir $work).Key -contains 'loc.warn.mainOutsideWorkDir') 'outside WORK_DIR not reported'
    $link = Join-Path $work 'linked.db'
    New-Item -ItemType SymbolicLink -Path $link -Target $good | Out-Null
    Expect ((Assert-CoworkerMainDatabaseLocation -Path $link -Layout $layout) -ceq (ConvertTo-CoworkerManagerPath -Path $link)) 'link to another database refused'
    Expect ((Get-CoworkerMainDatabaseRisks -Path $link -IncumbentWorkDir $work).Key -contains 'loc.warn.reparsePointRead') 'link not reported'
    $plain = Join-Path $work 'plain.db'
    [IO.File]::WriteAllText($plain, 'not sqlite')
    Expect ((Assert-CoworkerMainDatabaseLocation -Path $plain -Layout $layout) -ceq (ConvertTo-CoworkerManagerPath -Path $plain)) 'non-SQLite file refused'
    Expect ((Get-CoworkerMainDatabaseRisks -Path $plain -IncumbentWorkDir $work).Key -contains 'loc.warn.mainNotSqlite') 'non-SQLite file not reported'
    $profileDatabase = New-SqliteFixture -Path (Join-Path $fixture.ProfileParent 'app.db')
    Expect ((Get-CoworkerMainDatabaseRisks -Path $profileDatabase -IncumbentWorkDir $fixture.ProfileParent).Key -contains 'loc.warn.mainProtectedFolder') 'profile-root database not reported'
    $ownFolder = New-SqliteFixture -Path (Join-Path $layout.ConfigRoot 'sub/app.db')
    Expect-Throw { Assert-CoworkerMainDatabaseLocation -Path $ownFolder -Layout $layout } 'own folders'
    $ownDatabase = New-SqliteFixture -Path (Join-Path $layout.ConfigRoot 'app.db')
    $linkToOwn = Join-Path $work 'linked-to-own.db'
    New-Item -ItemType SymbolicLink -Path $linkToOwn -Target $ownDatabase | Out-Null
    Expect-Throw { Assert-CoworkerMainDatabaseLocation -Path $linkToOwn -Layout $layout } 'coworker database itself'
}

Check 'locations: ConfigRoot accepts a non-ProfileList parent and a wrong leaf with warnings; refuses an incumbent overlap and a file' {
    $fixture = New-LocationFixture -Name 'locations-config-root'
    $layout = $fixture.Layout
    $valid = $layout.ConfigRoot
    Expect ((Assert-CoworkerConfigRootChoice -Path $valid -Layout $layout -IncumbentWorkDir $fixture.WorkDir) -ceq (ConvertTo-CoworkerManagerPath -Path $valid)) 'valid ConfigRoot not returned canonical'

    $otherParent = Join-Path $fixture.Root 'not-a-profile'
    New-Item -ItemType Directory -Path $otherParent | Out-Null
    $outsideProfile = Join-Path $otherParent '.cpa-usage-keeper-coworker'
    Expect ((Assert-CoworkerConfigRootChoice -Path $outsideProfile -Layout $layout -IncumbentWorkDir $fixture.WorkDir) -ceq (ConvertTo-CoworkerManagerPath -Path $outsideProfile)) 'a data folder outside a profile was refused'
    $wrongLeaf = Join-Path $fixture.ProfileParent 'cpa-data'
    Expect ((Assert-CoworkerConfigRootChoice -Path $wrongLeaf -Layout $layout -IncumbentWorkDir $fixture.WorkDir) -ceq (ConvertTo-CoworkerManagerPath -Path $wrongLeaf)) 'a data folder with another name was refused'
    Expect ((Get-CoworkerConfigRootRisks -Path $wrongLeaf).Key -contains 'loc.warn.configRootName') 'wrong data folder name not reported'

    $incumbentOverlap = $layout | Select-Object *
    $incumbentOverlap.IncumbentAppRoot = $fixture.ProfileParent
    Expect-Throw { Assert-CoworkerConfigRootChoice -Path $valid -Layout $incumbentOverlap -IncumbentWorkDir $fixture.WorkDir } 'overlaps'
    Expect-Throw { Assert-CoworkerConfigRootChoice -Path $valid -Layout $layout -IncumbentWorkDir $fixture.ProfileParent } 'overlaps'

    $fileFixture = New-LocationFixture -Name 'locations-config-file'
    [IO.File]::WriteAllText($fileFixture.Layout.ConfigRoot, 'not a folder')
    Expect-Throw { Assert-CoworkerConfigRootChoice -Path $fileFixture.Layout.ConfigRoot -Layout $fileFixture.Layout -IncumbentWorkDir $fileFixture.WorkDir } 'not a folder'
}

Check 'locations: Main DB refuses a \\?\ device-prefix path before any other rule' {
    $fixture = New-LocationFixture -Name 'locations-main-device-prefix'
    $layout = $fixture.Layout
    $database = New-SqliteFixture -Path (Join-Path $fixture.WorkDir 'app.db')
    Expect-Throw { Assert-CoworkerMainDatabaseLocation -Path ('\\?\' + $database) -Layout $layout } 'device prefix'
}

Check 'locations: Main DB refuses a \\.\ device-prefix path before any other rule' {
    $fixture = New-LocationFixture -Name 'locations-main-device-dot'
    $layout = $fixture.Layout
    $database = New-SqliteFixture -Path (Join-Path $fixture.WorkDir 'app.db')
    Expect-Throw { Assert-CoworkerMainDatabaseLocation -Path ('\\.\' + $database) -Layout $layout } 'device prefix'
}

Check 'locations: a WORK_DIR with a \\?\ device prefix is unusable, so the Main database is asked without a default' {
    $fixture = New-LocationFixture -Name 'locations-work-dir-device'
    $layout = $fixture.Layout
    $database = New-SqliteFixture -Path (Join-Path $fixture.WorkDir 'app.db')
    Expect ((Assert-CoworkerMainDatabaseLocation -Path $database -Layout $layout) -ceq (ConvertTo-CoworkerManagerPath -Path $database)) 'device-prefixed WORK_DIR refused the Main database'
    Expect ((Get-CoworkerMainDatabaseRisks -Path $database -IncumbentWorkDir ('\\?\' + $fixture.WorkDir)).Key -contains 'loc.warn.workDirUnknown') 'device-prefixed WORK_DIR not reported'
}

Check 'locations: an incumbent .env with a \\.\ device-prefixed WORK_DIR is accepted and the Main database is asked without a default' {
    $fixture = New-LocationFixture -Name 'locations-incumbent-device-work-dir'
    $layout = $fixture.Layout
    $incumbent = Join-Path $fixture.Root 'incumbent-device-work-dir'
    New-Item -ItemType Directory -Path $incumbent | Out-Null
    [IO.File]::WriteAllLines((Join-Path $incumbent '.env'), @(('WORK_DIR=//./' + ($fixture.WorkDir -replace '\\', '/')), 'APP_PORT=8317'))
    $result = Assert-CoworkerIncumbentFolderChoice -Path $incumbent -Layout $layout -ParserPath 'unused-parser.exe'
    Expect ($result.Path -ceq (ConvertTo-CoworkerManagerPath -Path $incumbent)) 'incumbent with a device-prefixed WORK_DIR refused'
    Expect ((Get-CoworkerMainDatabaseRisks -Path (Join-Path $fixture.WorkDir 'app.db') -IncumbentWorkDir ([string]$result.Inspection.IncumbentWorkDir)).Key -contains 'loc.warn.workDirUnknown') 'device-prefixed WORK_DIR not reported'
}

Check 'relative WORK_DIR: the choice functions accept an app and data folder beside the current folder' {
    $fixture = New-LocationFixture -Name 'relative-work-choice'
    $holder = Join-Path $fixture.Root 'holder'
    $app = Join-Path $holder 'cpa-usage-keeper-coworker'
    $data = Join-Path $holder '.cpa-usage-keeper-coworker'
    New-Item -ItemType Directory -Path $app -Force | Out-Null
    Push-Location -LiteralPath $holder
    try {
        Expect (-not [string]::IsNullOrEmpty((Assert-CoworkerAppRootChoice -Path $app -Layout $fixture.Layout -IncumbentWorkDir '.'))) 'app folder beside the current folder was refused'
        Expect (-not [string]::IsNullOrEmpty((Assert-CoworkerConfigRootChoice -Path $data -Layout $fixture.Layout -IncumbentWorkDir '.'))) 'data folder beside the current folder was refused'
    }
    finally { Pop-Location }
}
Check 'locations: an empty incumbent WORK_DIR accepts the Main database with a workDirUnknown warning' {
    $fixture = New-LocationFixture -Name 'locations-empty-work-dir'
    $layout = $fixture.Layout
    $good = New-SqliteFixture -Path (Join-Path $fixture.Root 'elsewhere/app.db')
    Expect ((Assert-CoworkerMainDatabaseLocation -Path $good -Layout $layout) -ceq (ConvertTo-CoworkerManagerPath -Path $good)) 'Main database refused without WORK_DIR'
    Expect ((Get-CoworkerMainDatabaseRisks -Path $good -IncumbentWorkDir '').Key -contains 'loc.warn.workDirUnknown') 'empty WORK_DIR not reported'
}

Check 'locations: an incumbent .env without WORK_DIR is accepted; the risk names the missing WORK_DIR' {
    $fixture = New-LocationFixture -Name 'locations-no-work-dir-validator'
    $layout = $fixture.Layout
    $noWork = Join-Path $fixture.Root 'incumbent-no-work'
    New-Item -ItemType Directory -Path $noWork | Out-Null
    [IO.File]::WriteAllLines((Join-Path $noWork '.env'), @('APP_PORT=8317'))
    $result = Assert-CoworkerIncumbentFolderChoice -Path $noWork -Layout $layout -ParserPath 'unused-parser.exe'
    Expect ($result.Path -ceq (ConvertTo-CoworkerManagerPath -Path $noWork)) 'incumbent without WORK_DIR refused'
    Expect ([string]::IsNullOrEmpty([string]$result.Inspection.IncumbentWorkDir)) 'WORK_DIR not empty'
    Expect ((Get-CoworkerMainDatabaseRisks -Path (Join-Path $fixture.WorkDir 'app.db') -IncumbentWorkDir '').Key -contains 'loc.warn.workDirUnknown') 'missing WORK_DIR not reported'
}

Check 'resolve location: a default path with a control character is printed without it' {
    Reset-Mocks
    $fixture = New-LocationFixture -Name 'resolve-control-character'
    $valid = Join-Path $fixture.Root 'accepted'
    $candidate = '/x/bad' + [char]27 + '[2Jdb'
    Set-Answers -Items @($valid)
    $text = (& { Resolve-CoworkerLocationValue -Candidate $candidate -CandidateSource 'default' -LabelKey 'loc.labelMainDb' -PromptKey 'loc.mainDbPrompt' -FixKey 'loc.fixMainDb' -Validate { param($Path) if ($Path -ceq $valid) { return $Path } throw 'refused by the test' } } *>&1 | Out-String)
    Expect (-not $text.Contains([string][char]27)) 'the escape character was printed'
    Expect ($text.Contains('/x/bad?[2Jdb')) "the sanitized default path was not printed: $text"
}

# Runs the resolution once and keeps its messages and outcome, whether it returned or threw.
function Invoke-LocationResolution {
    param([pscustomobject] $Layout, [pscustomobject] $Generation)
    $script:locationResult = $null
    $script:locationError = $null
    $text = (& {
            try { $script:locationResult = Resolve-CoworkerInstallLocations -Layout $Layout -Generation $Generation }
            catch { $script:locationError = $_ }
        } *>&1 | Out-String)
    return [pscustomobject]@{ Result = $script:locationResult; Error = $script:locationError; Text = $text }
}

Check 'guided: an incumbent .env without WORK_DIR is accepted, the Main database is asked with no default, and the summary warns' {
    Reset-Mocks
    $previousLanguage = $script:CoworkerActiveLanguage
    $script:CoworkerActiveLanguage = 'en'
    $fixture = New-LocationFixture -Name 'no-work-dir-warning'
    $noWork = Join-Path $fixture.Root 'incumbent-no-work'
    New-Item -ItemType Directory -Path $noWork | Out-Null
    [IO.File]::WriteAllLines((Join-Path $noWork '.env'), @('APP_PORT=8317'))
    $typedDatabase = New-SqliteFixture -Path (Join-Path $fixture.Root 'typed-main/app.db')
    $script:mock.Prompts.Clear()
    Set-Answers -Items @($noWork, $typedDatabase)
    $run = Invoke-LocationResolution -Layout $fixture.Layout -Generation ([pscustomobject]@{ BundleDir = $fixture.Root })
    Expect ($null -eq $run.Error) "resolution failed: $($run.Error.Exception.Message)"
    Expect ($run.Result.Layout.IncumbentAppRoot -ceq (ConvertTo-CoworkerManagerPath -Path $noWork)) 'incumbent without WORK_DIR was not accepted'
    Expect ($run.Text.Contains((Get-CoworkerText -Key 'loc.none'))) 'the Main database default was not shown as none'
    $mainPrompts = @($script:mock.Prompts | Where-Object { $_ -ceq (Get-CoworkerText -Key 'loc.mainDbPrompt') })
    Expect ($mainPrompts.Count -eq 1) "Main database asked $($mainPrompts.Count) times"
    Expect ($run.Result.MainDatabase -ceq (ConvertTo-CoworkerManagerPath -Path $typedDatabase)) 'the typed Main database was not used'
    $warnings = @(Get-CoworkerLocationWarnings -Locations $run.Result)
    Expect ($warnings.Key -contains 'loc.warn.workDirUnknown') 'WORK_DIR warning missing'
    $summary = & { Write-CoworkerLocationSummary -Summary $run.Result.Summary -Warnings $warnings } *>&1 | Out-String
    Expect ($summary -match 'WARNING: .*WORK_DIR in the Main Keeper \.env is not set') "warning not printed in the summary: $summary"
    Expect ($global:CoworkerStubInstallCalls.Count -eq 0) 'installer called before approval'
    $script:CoworkerActiveLanguage = $previousLanguage
}

Check 'reason text: every location reason and label key has English and Persian text' {
    $reasonKeys = @(
        'loc.reason.pathEmpty', 'loc.reason.pathDevicePrefix', 'loc.reason.pathUnc', 'loc.reason.pathShortName',
        'loc.reason.pathNotFullyQualified', 'loc.reason.pathNotAbsolute', 'loc.reason.reparsePoint',
        'loc.reason.incumbentNotFound', 'loc.reason.incumbentNoEnv', 'loc.reason.incumbentOverlapsAppRoot',
        'loc.reason.incumbentOverlapsConfigRoot', 'loc.reason.incumbentOverlapsProtected', 'loc.defaultInvalid',
        'loc.reason.mainSameAsOwn', 'loc.reason.mainNotFound', 'loc.reason.mainInsideOwn',
        'loc.reason.configRootNotFolder', 'loc.reason.configOverlapsAppRoot', 'loc.reason.configOverlapsIncumbentApp',
        'loc.reason.configOverlapsWorkDir', 'loc.reason.configOverlapsProtected',
        'loc.reason.appOverlapsIncumbent', 'loc.reason.appOverlapsProtected', 'loc.reason.appNotFolder',
        'loc.reason.appRootForeignFile', 'loc.reason.configRootForeignDb', 'loc.reason.driveMissing',
        'loc.warn.appRootName', 'loc.warn.appRootAcl', 'loc.warn.appRootNotEmpty',
        'loc.warn.configRootName', 'loc.warn.configRootNotProfile', 'loc.warn.configRootVolumeRoot',
        'loc.warn.workDirUnknown', 'loc.warn.mainNotSqlite', 'loc.warn.mainOutsideWorkDir', 'loc.warn.mainProtectedFolder',
        'loc.warn.reparsePoint', 'loc.warn.freeSpace', 'loc.warn.freeSpaceUnknown', 'loc.warn.inspectFailed', 'loc.warning',
        'loc.labelAppRoot', 'loc.appRootPrompt', 'loc.fixAppRoot', 'loc.heading',
        'loc.reasonLabel.incumbent', 'loc.reasonLabel.workDir', 'loc.reasonLabel.mainDb', 'loc.reasonLabel.configRoot',
        'loc.confirmNote', 'loc.confirmPrompt', 'loc.confirmInvalid'
    )
    $reasonKeys = @($reasonKeys) + @($script:CoworkerInspectThingText.Keys | ForEach-Object { "loc.thing.$_" })
    foreach ($key in $reasonKeys) {
        Expect ($script:CoworkerTextCatalog.ContainsKey($key)) "catalog has no $key"
        Expect ([string]$script:CoworkerTextCatalog[$key]['en'] -ne '') "$key has no English text"
        Expect ([regex]::IsMatch([string]$script:CoworkerTextCatalog[$key]['fa'], '[\u0600-\u06FF]')) "$key has no Persian text"
    }
    Expect (-not $script:CoworkerTextCatalog.ContainsKey('loc.warn.appRootInProfile')) 'the profile warning text is still in the catalog'
    foreach ($key in @('loc.warn.appRootAcl', 'loc.warn.appRootName', 'guided.create', 'loc.summary', 'loc.confirmPrompt', 'loc.confirmInvalid')) {
        $placeholders = { param($language) @([regex]::Matches([string]$script:CoworkerTextCatalog[$key][$language], '\{\d\}') | ForEach-Object Value | Sort-Object -Unique) -join ',' }
        Expect ((& $placeholders 'en') -ceq (& $placeholders 'fa')) "$key placeholders differ between English and Persian"
    }
}

Check 'location warnings: a Persian inspection row names the probe in Persian, and the English row matches the installer message' {
    $risk = New-CoworkerInspectFailedRisk -Location 'AppRoot' -Thing 'appOwnerAcl' -Reason 'access denied (synthetic)'
    $persian = Get-CoworkerLocationWarningText -Warning $risk -Language 'fa'
    Expect ($persian -notmatch 'owner and ACL') "English probe name in a Persian row: $persian"
    Expect ([regex]::IsMatch($persian, '[\u0600-\u06FF]')) 'Persian inspection row has no Persian text'
    $english = Get-CoworkerLocationWarningText -Warning $risk -Language 'en'
    Expect ($english -ceq $risk.Message) "English inspection row differs from the installer message: $english"
}

Check 'reason text: English keeps the validator wording; a Persian session prints the Persian reason' {
    Reset-Mocks
    $fixture = New-LocationFixture -Name 'reason-text-language'
    $valid = Join-Path $fixture.Root 'accepted'
    $uncPath = '\\server\share\app.db'
    $thrown = $null
    try { Assert-CoworkerLocationPath -Path $uncPath -Label 'Main database path' | Out-Null } catch { $thrown = $_.Exception }
    Expect ($null -ne $thrown) 'UNC path accepted'
    Expect ((Get-CoworkerReasonText -Exception $thrown -Language 'en') -ceq 'Main database path must not be a UNC path (\\server\share); use a local drive path.') 'English reason changed'
    $previousLanguage = $script:CoworkerActiveLanguage
    $script:CoworkerActiveLanguage = 'fa'
    try {
        Set-Answers -Items @($valid)
        $text = (& { Resolve-CoworkerLocationValue -Candidate $uncPath -CandidateSource 'default' -LabelKey 'loc.labelMainDb' -PromptKey 'loc.mainDbPrompt' -FixKey 'loc.fixMainDb' -Validate { param($Path) Assert-CoworkerLocationPath -Path $Path -Label 'Main database path' } } *>&1 | Out-String)
    }
    finally { $script:CoworkerActiveLanguage = $previousLanguage }
    $persianReason = Get-CoworkerText -Key 'loc.reason.pathUnc' -Arguments @(Get-CoworkerText -Key 'loc.reasonLabel.mainDb' -Language 'fa') -Language 'fa'
    Expect ($text.Contains($persianReason)) "Persian reason not printed: $text"
    Expect (-not $text.Contains('must not be a UNC path')) 'English reason printed in a Persian session'
}

Check 'locations: a missing incumbent default shows the reason; each bad answer is refused with a reason; a valid folder is accepted' {
    Reset-Mocks
    $previousLanguage = $script:CoworkerActiveLanguage
    $script:CoworkerActiveLanguage = 'en'
    $fixture = New-LocationFixture -Name 'locations-incumbent-prompt'
    $layout = $fixture.Layout
    $mainDatabase = New-SqliteFixture -Path (Join-Path $fixture.WorkDir 'app.db')
    $valid = New-IncumbentEnvFolder -Path (Join-Path $fixture.Root 'incumbent-ok') -WorkDir $fixture.WorkDir
    $generation = [pscustomobject]@{ BundleDir = $fixture.Root }
    $inApp = New-IncumbentEnvFolder -Path (Join-Path $layout.AppRoot 'incumbent') -WorkDir $fixture.WorkDir
    $inConfig = New-IncumbentEnvFolder -Path (Join-Path $layout.ConfigRoot 'incumbent') -WorkDir $fixture.WorkDir
    $noEnv = Join-Path $fixture.Root 'incumbent-no-env'
    New-Item -ItemType Directory -Path $noEnv | Out-Null
    $link = Join-Path $fixture.Root 'incumbent-link'
    New-Item -ItemType SymbolicLink -Path $link -Target $valid | Out-Null
    $refusals = @(
        @{ Answer = 'relative\incumbent'; Reason = 'absolute|fully qualified' }
        @{ Answer = (Join-Path $fixture.Root 'incumbent-missing'); Reason = 'not found' }
        @{ Answer = $noEnv; Reason = '\.env' }
        @{ Answer = $inApp; Reason = 'overlaps' }
        @{ Answer = $inConfig; Reason = 'overlaps' }
    )
    foreach ($refusal in $refusals) {
        Set-Answers -Items @($refusal.Answer, $valid)
        $run = Invoke-LocationResolution -Layout $layout -Generation $generation
        Expect ($null -eq $run.Error) "resolution failed for '$($refusal.Answer)': $($run.Error.Exception.Message)"
        Expect ($run.Text.Contains((Get-CoworkerText -Key 'loc.refused' -Arguments @('')))) "no refusal printed for '$($refusal.Answer)'"
        Expect ($run.Text -match $refusal.Reason) "reason '$($refusal.Reason)' not printed for '$($refusal.Answer)'"
        Expect ($run.Result.Layout.IncumbentAppRoot -ceq (ConvertTo-CoworkerManagerPath -Path $valid)) "valid folder not accepted after '$($refusal.Answer)'"
    }

    $protectedSaved = $script:CoworkerProtectedStateRoot
    $script:CoworkerProtectedStateRoot = Join-Path $fixture.Root 'protected-state'
    try {
        $inProtected = New-IncumbentEnvFolder -Path (Join-Path $script:CoworkerProtectedStateRoot 'incumbent') -WorkDir $fixture.WorkDir
        Set-Answers -Items @($inProtected, $valid)
        $run = Invoke-LocationResolution -Layout $layout -Generation $generation
        Expect ($run.Text -match 'overlaps') 'protected-state folder not refused'
        Expect ($run.Result.Layout.IncumbentAppRoot -ceq (ConvertTo-CoworkerManagerPath -Path $valid)) 'valid folder not accepted after a protected-state refusal'
    }
    finally { $script:CoworkerProtectedStateRoot = $protectedSaved }
    $script:CoworkerActiveLanguage = $previousLanguage

    $script:mock.Prompts.Clear()
    Set-Answers -Items @($valid)
    $run = Invoke-LocationResolution -Layout $layout -Generation $generation
    Expect ($null -eq $run.Error) "valid folder refused: $($run.Error.Exception.Message)"
    Expect ($run.Result.MainDatabase -ceq (ConvertTo-CoworkerManagerPath -Path $mainDatabase)) 'Main database not derived from the folder WORK_DIR'
    Expect ($script:mock.Prompts.Count -eq 1) "asked again: $($script:mock.Prompts.Count) prompts"
    Expect ($run.Result.Summary[0].Source -ceq (Get-CoworkerText -Key 'loc.sourceEntered')) 'entered source not reported for the incumbent folder'
    Expect ($run.Result.Summary[1].Source -ceq (Get-CoworkerText -Key 'loc.sourceDefault')) 'default source not reported for the Main database'
}

Check 'locations: give-up on each location names the checked paths and the fix, then cancels with 0 before any change' {
    $cases = @(
        @{
            Name = 'incumbent'; Arrange = { param($fixture) $fixture.Layout.IncumbentAppRoot = Join-Path $fixture.Root 'incumbent-missing'; $fixture.Layout.IncumbentEnvPath = Join-Path $fixture.Layout.IncumbentAppRoot '.env' }
            Answers = @('relative\a', 'relative\b', 'relative\c'); FixKey = 'loc.fixIncumbent'
        }
        @{
            Name = 'mainDb'; Arrange = { param($fixture) Remove-Item -LiteralPath $fixture.MainDatabase -Force }
            Answers = @((Join-Path $tempRoot 'give-up-elsewhere/a.db'), (Join-Path $tempRoot 'give-up-elsewhere/b.db'), (Join-Path $tempRoot 'give-up-elsewhere/c.db')); FixKey = 'loc.fixMainDb'
        }
        @{
            Name = 'configRoot'
            Arrange = { param($fixture)
                $fixture.Layout.ConfigRoot = Join-Path $fixture.Root 'profile/.cpa-usage-keeper-coworker'
                New-Item -ItemType Directory -Path (Split-Path -Parent $fixture.Layout.ConfigRoot) -Force | Out-Null
                [IO.File]::WriteAllText($fixture.Layout.ConfigRoot, 'not a folder')
            }
            Answers = { param($fixture) @('relative\.cpa-usage-keeper-coworker', (Join-Path $fixture.Work '.cpa-usage-keeper-coworker'), $fixture.Layout.ConfigRoot) }
            FixKey = 'loc.fixConfigRoot'
        }
    )
    foreach ($case in $cases) {
        $fixture = New-HappyFixture -Name "give-up-$($case.Name)"
        & $case.Arrange $fixture
        $answers = if ($case.Answers -is [scriptblock]) { @(& $case.Answers $fixture) } else { @($case.Answers) }
        Set-Answers -Items $answers
        $output = & { Invoke-CoworkerGuidedInstall -Package $fixture.Package -Generation $script:mock.Generation -Layout $fixture.Layout } *>&1
        $text = $output | Out-String
        $codes = @($output | Where-Object { $_ -is [int] })
        Expect ($codes.Count -eq 1 -and $codes[0] -eq 0) "$($case.Name): exit $($codes -join ',')"
        Expect ($text.Contains((Get-CoworkerText -Key $case.FixKey))) "$($case.Name): fix not printed"
        Expect ($text.Contains($answers[-1])) "$($case.Name): last checked path not printed"
        Expect ($text.Contains((Get-CoworkerText -Key 'op.canceled'))) "$($case.Name): cancel not printed"
        Expect ($script:mock.Prompts.Count -eq 3) "$($case.Name): asked $($script:mock.Prompts.Count) times"
        Expect ($global:CoworkerStubInstallCalls.Count -eq 0) "$($case.Name): installer called"
        Expect ($script:mock.Receipts.Count -eq 0) "$($case.Name): receipt written"
        Expect ($script:mock.SavedScopes.Count -eq 0) "$($case.Name): scope saved"
        Expect ($script:mock.LockEnters -eq 0) "$($case.Name): operation lock taken"
    }
}

Check 'locations: every location prompt comes before the first approval, and none follows it' {
    $fixture = New-HappyFixture -Name 'locations-order'
    $validIncumbent = New-IncumbentEnvFolder -Path (Join-Path $fixture.Root 'incumbent-ok') -WorkDir $fixture.Work
    $validConfigRoot = $fixture.Layout.ConfigRoot
    $fixture.Layout.IncumbentAppRoot = Join-Path $fixture.Root 'incumbent-missing'
    $fixture.Layout.IncumbentEnvPath = Join-Path $fixture.Layout.IncumbentAppRoot '.env'
    $fixture.Layout.ConfigRoot = Join-Path $fixture.Root 'profile/cpa-data'
    [IO.File]::WriteAllText($fixture.Layout.ConfigRoot, 'not a folder')
    Set-Answers -Items @($validIncumbent, $validConfigRoot, $script:locationsAccept, 'yes', 'c')
    $output = & { Invoke-CoworkerGuidedInstall -Package $fixture.Package -Generation $script:mock.Generation -Layout $fixture.Layout } *>&1
    $codes = @($output | Where-Object { $_ -is [int] })
    Expect ($codes.Count -eq 1 -and $codes[0] -eq 0) "exit $($codes -join ',')"
    $prompts = @($script:mock.Prompts)
    $locationPrompts = @((Get-CoworkerText -Key 'loc.incumbentPrompt'), (Get-CoworkerText -Key 'loc.configRootPrompt'))
    $continue = Get-CoworkerText -Key 'guided.continue'
    $approvalIndex = -1
    for ($index = 0; $index -lt $prompts.Count; $index++) {
        if ($prompts[$index].StartsWith($continue, [StringComparison]::Ordinal)) { $approvalIndex = $index; break }
    }
    Expect ($approvalIndex -ge 0) 'the continue approval was not asked'
    Expect (@($prompts[0..($approvalIndex - 1)] | Where-Object { $_ -in $locationPrompts }).Count -eq 2) 'both location prompts must precede the approval'
    Expect (@($prompts[$approvalIndex..($prompts.Count - 1)] | Where-Object { $_ -in $locationPrompts }).Count -eq 0) 'a location prompt followed the approval'
    $confirmIndex = [array]::IndexOf($prompts, (Get-CoworkerText -Key 'loc.confirmPrompt' -Arguments @(4)))
    Expect ($confirmIndex -eq ($approvalIndex - 1)) "the folder confirmation must follow both location prompts and precede the approval (index $confirmIndex)"
}

Check 'locations: a valid ConfigRoot answer recomputes the install state, so retained data is offered' {
    $fixture = New-HappyFixture -Name 'locations-config-recompute'
    $validConfigRoot = $fixture.Layout.ConfigRoot
    New-Item -ItemType Directory -Path $validConfigRoot -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $validConfigRoot 'old-settings.env'), 'OLD=1')
    $fixture.Layout.ConfigRoot = Join-Path $fixture.Root 'profile/cpa-data'
    [IO.File]::WriteAllText($fixture.Layout.ConfigRoot, 'not a folder')
    Set-Answers -Items @($validConfigRoot, $script:locationsAccept, 'yes', 'c')
    $output = & { Invoke-CoworkerGuidedInstall -Package $fixture.Package -Generation $script:mock.Generation -Layout $fixture.Layout } *>&1
    $text = $output | Out-String
    $codes = @($output | Where-Object { $_ -is [int] })
    Expect ($codes.Count -eq 1 -and $codes[0] -eq 0) "exit $($codes -join ',')"
    Expect ($text.Contains('old-settings.env')) 'retained data of the entered ConfigRoot not shown'
    $retainedQuestion = Get-CoworkerText -Key 'guided.retainedQ'
    Expect (@($script:mock.Prompts | Where-Object { $_.StartsWith($retainedQuestion, [StringComparison]::Ordinal) }).Count -eq 1) 'retained consent not asked after the state was recomputed'
    Expect ($global:CoworkerStubInstallCalls.Count -eq 0) 'installer called after cancel'
}

# ---------------------------------------------------------------------------
# Folder confirmation: every folder is listed numbered and confirmed; any of them can be changed by number.

# Runs the guided install directly in an English session and keeps its text and exit codes.
function Invoke-GuidedInstallEnglish {
    param($Fixture)
    $previousLanguage = $script:CoworkerActiveLanguage
    $script:CoworkerActiveLanguage = 'en'
    try { $output = & { Invoke-CoworkerGuidedInstall -Package $Fixture.Package -Generation $script:mock.Generation -Layout $Fixture.Layout } *>&1 }
    finally { $script:CoworkerActiveLanguage = $previousLanguage }
    return [pscustomobject]@{ Text = ($output | Out-String); Codes = @($output | Where-Object { $_ -is [int] }) }
}

# Runs a whole session with an English package, so the printed text is English.
function Invoke-GuidedSessionEnglish {
    param($Fixture)
    $package = $Fixture.Package | Select-Object * -ExcludeProperty Language
    $output = & { Invoke-CoworkerManagerSession -Package $package -Layout $Fixture.Layout } *>&1
    return [pscustomobject]@{ Text = ($output | Out-String); Codes = @($output | Where-Object { $_ -is [int] }) }
}

function Get-PromptCount {
    param([string] $Key, [object[]] $Arguments = @())
    $prompt = Get-CoworkerText -Key $Key -Arguments $Arguments -Language 'en'
    return @($script:mock.Prompts | Where-Object { $_ -ceq $prompt }).Count
}

function Expect-NoInstallChange {
    param([string] $Context)
    Expect ($global:CoworkerStubInstallCalls.Count -eq 0) "${Context}: installer called"
    Expect ($script:mock.Receipts.Count -eq 0) "${Context}: receipt written"
    Expect ($script:mock.SavedScopes.Count -eq 0) "${Context}: scope saved"
    Expect ($script:mock.LockEnters -eq 0) "${Context}: operation lock taken"
}

function Expect-CanceledBeforePreview {
    param($Run, [string] $Context)
    Expect ($Run.Codes.Count -eq 1 -and $Run.Codes[0] -eq 0) "${Context}: exit $($Run.Codes -join ',')"
    Expect ($Run.Text.Contains((Get-CoworkerText -Key 'op.canceled' -Language 'en'))) "${Context}: cancel not printed"
    $continue = Get-CoworkerText -Key 'guided.continue' -Language 'en'
    Expect (@($script:mock.Prompts | Where-Object { $_.StartsWith($continue, [StringComparison]::Ordinal) }).Count -eq 0) "${Context}: the preview approval was asked"
    Expect-NoInstallChange -Context $Context
}

Check 'folders: with every default valid, the four folders are listed numbered and confirmed once before the preview approval' {
    $fixture = New-HappyFixture -Name 'folders-accept'
    # The fixture app folder is made the machine default, so all four folders come from defaults.
    $savedDefaultAppRoot = $script:CoworkerDefaultAppRoot
    $script:CoworkerDefaultAppRoot = $fixture.Layout.AppRoot
    try {
        Set-Answers -Items @($script:locationsAccept, 'c')
        $run = Invoke-GuidedInstallEnglish -Fixture $fixture
    }
    finally { $script:CoworkerDefaultAppRoot = $savedDefaultAppRoot }
    Expect ($run.Codes.Count -eq 1 -and $run.Codes[0] -eq 0) "exit $($run.Codes -join ',')"
    $lines = @($run.Text -split '\r?\n')
    foreach ($row in @('1) Main Keeper folder (incumbent):', '2) Main database (app.db):', '3) Coworker data folder:', '4) Coworker app folder:')) {
        $line = @($lines | Where-Object { $_.StartsWith($row, [StringComparison]::Ordinal) })[0]
        Expect (([string]$line).TrimEnd().EndsWith('(default)')) "row not marked default: $line"
    }
    foreach ($key in @('loc.incumbentPrompt', 'loc.mainDbPrompt', 'loc.configRootPrompt', 'loc.appRootPrompt')) {
        Expect ((Get-PromptCount -Key $key) -eq 0) "$key was asked although its default is valid"
    }
    $prompts = @($script:mock.Prompts)
    Expect ($prompts.Count -eq 2) "asked $($prompts.Count) times"
    Expect ($prompts[0] -ceq (Get-CoworkerText -Key 'loc.confirmPrompt' -Arguments @(4) -Language 'en')) "first prompt was '$($prompts[0])'"
    Expect ($prompts[1].StartsWith((Get-CoworkerText -Key 'guided.continue' -Language 'en'), [StringComparison]::Ordinal)) 'the preview approval did not follow the confirmation'
    foreach ($row in @('1) Main Keeper folder (incumbent):', '2) Main database (app.db):', '3) Coworker data folder:', '4) Coworker app folder:')) {
        Expect ($run.Text.Contains($row)) "numbered row missing: $row"
    }
    Expect ($run.Text.Contains((Get-CoworkerText -Key 'loc.confirmNote' -Language 'en'))) 'confirmation note not printed'
    Expect ($run.Text.Contains('(default)')) 'default source not shown'
    Expect-NoInstallChange -Context 'accept'
}

Check 'folders: changing the app folder by number reprints the list and installs into the new folder' {
    $fixture = New-HappyFixture -Name 'folders-change-app'
    $alt = Join-Path $fixture.Root 'alt/cpa-usage-keeper-coworker'
    $canonicalAlt = ConvertTo-CoworkerManagerPath -Path $alt
    Set-SessionAnswers -Items (@($script:menuInstall, '4', $alt) + (New-ReviewSteps -Fixture $fixture))
    $layoutBefore = $fixture.Layout | ConvertTo-Json -Compress
    $run = Invoke-GuidedSessionEnglish -Fixture $fixture
    Expect ($run.Codes.Count -eq 1 -and $run.Codes[0] -eq 0) "exit $($run.Codes -join ','); output: $($run.Text)"
    Expect (($fixture.Layout | ConvertTo-Json -Compress) -ceq $layoutBefore) 'the guided run changed the layout it was given'
    Expect ($global:CoworkerStubInstallCalls.Count -eq 1) "install calls: $($global:CoworkerStubInstallCalls.Count)"
    Expect ($global:CoworkerStubInstallCalls[0].Parameters.AppRoot -ceq $canonicalAlt) "installer AppRoot was '$($global:CoworkerStubInstallCalls[0].Parameters.AppRoot)'"
    $headings = [regex]::Matches($run.Text, [regex]::Escape((Get-CoworkerText -Key 'loc.heading' -Language 'en'))).Count
    Expect ($headings -eq 2) "folder list printed $headings times"
    Expect ($run.Text.Contains("4) Coworker app folder: $canonicalAlt (entered)")) 'changed app folder not shown as entered'
    Expect ($run.Text.Contains("new coworker app folder $canonicalAlt")) 'install preview does not name the changed app folder'
}

Check 'folders: an invalid replacement is refused with its reason and asked again' {
    $fixture = New-HappyFixture -Name 'folders-invalid-app'
    $alt = Join-Path $fixture.Root 'alt/cpa-usage-keeper-coworker'
    Set-Answers -Items @('4', 'relative\cpa-usage-keeper-coworker', (Join-Path $fixture.Work 'cpa-usage-keeper-coworker'), $alt, $script:locationsAccept, 'c')
    $run = Invoke-GuidedInstallEnglish -Fixture $fixture
    Expect ($run.Codes.Count -eq 1 -and $run.Codes[0] -eq 0) "exit $($run.Codes -join ',')"
    Expect ([regex]::Matches($run.Text, 'Refused: ').Count -eq 2) "refusals printed: $([regex]::Matches($run.Text, 'Refused: ').Count)"
    Expect ($run.Text -match 'absolute|fully qualified') 'relative path reason not printed'
    Expect ($run.Text.Contains('Refused: ' + (Get-CoworkerText -Key 'loc.reason.appOverlapsIncumbent' -Language 'en'))) 'app folder inside WORK_DIR not refused'
    Expect ((Get-PromptCount -Key 'loc.appRootPrompt') -eq 3) "app folder asked $(Get-PromptCount -Key 'loc.appRootPrompt') times"
    Expect ($run.Text.Contains("4) Coworker app folder: $(ConvertTo-CoworkerManagerPath -Path $alt) (entered)")) 'accepted replacement not listed'
    Expect-NoInstallChange -Context 'invalid replacement'
}

Check 'folders: a replacement with another name is accepted and its WARNING is listed under the folder' {
    $fixture = New-HappyFixture -Name 'folders-warned-app'
    $wrongName = Join-Path $fixture.Root 'alt/wrong-name'
    Set-Answers -Items @('4', $wrongName, $script:locationsAccept, 'c')
    $run = Invoke-GuidedInstallEnglish -Fixture $fixture
    Expect ($run.Codes.Count -eq 1 -and $run.Codes[0] -eq 0) "exit $($run.Codes -join ',')"
    Expect ($run.Text -notmatch 'Refused: ') 'a folder name warning was refused'
    Expect ($run.Text.Contains("4) Coworker app folder: $(ConvertTo-CoworkerManagerPath -Path $wrongName) (entered)")) 'accepted replacement not listed'
    Expect ($run.Text -match 'WARNING: The coworker app folder is not named cpa-usage-keeper-coworker') 'name warning not printed'
}

Check 'folders: an app folder in Downloads that another user can write installs with one owner WARNING and no profile WARNING' {
    $fixture = New-HappyFixture -Name 'folders-downloads-session'
    $profileRoot = Join-Path $fixture.Root 'Users/Fixture'
    $parentPath = Join-Path $profileRoot 'Downloads/CPA'
    $appPath = Join-Path $parentPath 'cpa-usage-keeper-coworker'
    $ownerSid = 'S-1-5-21-1-2-3-1001'
    $script:mock.ProfileParent = $profileRoot
    $script:mock.AclFacts = @(
        [pscustomobject]@{ Path = $appPath; Role = 'Target'; Owner = 'S-1-5-32-544'; Aces = @() }
        [pscustomobject]@{ Path = $parentPath; Role = 'Parent'; Owner = $ownerSid; Aces = @() }
    )
    # The Windows branch is evaluated only while the app folder risks run; path syntax and the rest of
    # the flow keep the Linux fixture paths. The drive-letter rule itself is covered in InstallSafety.
    # The wrapper names Get-CoworkerAppRootRisks, the function it wraps; it is the only seam that depends on a name.
    $script:appRootRisksOriginal = (Get-Item -LiteralPath 'function:Get-CoworkerAppRootRisks').ScriptBlock
    $script:appRootRisksRunning = $false
    $windowsOnlyForRisks = { $script:appRootRisksRunning }
    $appRootRisksWrapper = {
        param([string] $Path, $ProfileSnapshot)
        $script:appRootRisksRunning = $true
        try { return (& $script:appRootRisksOriginal @PSBoundParameters) }
        finally { $script:appRootRisksRunning = $false }
    }
    $incumbentPath = Split-Path -Parent $fixture.Layout.IncumbentEnvPath
    Set-SessionAnswers -Items (@($script:menuInstall, '1', $incumbentPath, '4', $appPath) + (New-ReviewSteps -Fixture $fixture))
    $run = Invoke-WithGuidedSeams -Seams @{ 'Test-CoworkerOnWindows' = $windowsOnlyForRisks; 'Get-CoworkerAppRootRisks' = $appRootRisksWrapper; 'Get-CoworkerCurrentUserSid' = { 'S-1-5-21-1-2-3-1000' } } -Body {
        Invoke-GuidedSessionEnglish -Fixture $fixture
    }
    Expect ($run.Codes.Count -eq 1 -and $run.Codes[0] -eq 0) "exit $($run.Codes -join ',')"
    Expect ($run.Text -notmatch 'Refused: ') 'the app folder was refused'
    Expect ((Get-PromptCount -Key 'loc.incumbentPrompt') -eq 1) "incumbent asked $(Get-PromptCount -Key 'loc.incumbentPrompt') times"
    Expect ((Get-PromptCount -Key 'loc.appRootPrompt') -eq 1) "app folder asked $(Get-PromptCount -Key 'loc.appRootPrompt') times"
    $row = $run.Text.IndexOf('4) Coworker app folder:')
    $ownerWarning = $run.Text.IndexOf('WARNING: ' + (Get-CoworkerText -Key 'loc.warn.appRootAcl' -Arguments @($parentPath, $ownerSid) -Language 'en'))
    Expect ($row -ge 0 -and $ownerWarning -gt $row) 'owner WARNING not printed under row 4'
    Expect (-not $run.Text.Contains('inside a Windows user profile')) 'a profile WARNING is still printed'
    Expect ($global:CoworkerStubInstallCalls.Count -eq 1) "install calls: $($global:CoworkerStubInstallCalls.Count)"
    Expect ($global:CoworkerStubInstallCalls[0].Parameters.AppRoot -ceq (ConvertTo-CoworkerManagerPath -Path $appPath)) "installer AppRoot was $($global:CoworkerStubInstallCalls[0].Parameters.AppRoot)"
    Expect ($global:CoworkerStubInstallCalls[0].Parameters.SuppressLocationWarnings -eq $true) 'controller did not tell the installer its warnings were already shown'
}

Check 'default Main database: a relative incumbent WORK_DIR shows no default, even when the current folder holds the database' {
    $fixture = New-HappyFixture -Name 'folders-relative-default'
    $folder = Join-Path $fixture.Root 'cwd'
    New-Item -ItemType Directory -Path (Join-Path $folder 'data') -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $folder 'data/app.db'), 'not used')
    [IO.File]::WriteAllLines($fixture.Layout.IncumbentEnvPath, @('WORK_DIR=data', 'APP_PORT=8317'))
    Push-Location -LiteralPath $folder
    try { $inspection = Get-CoworkerInstallInspection -Layout $fixture.Layout -ParserPath 'unused-parser.exe' }
    finally { Pop-Location }
    Expect ($inspection.DefaultDatabasePath -ceq '') "default shown as '$($inspection.DefaultDatabasePath)'"
}

Check 'folders: a Main database in the folder that holds the default app folder is refused and asked again, not after the approvals' {
    $fixture = New-HappyFixture -Name 'folders-main-overlap'
    $site = Join-Path $fixture.Root 'site'
    $incumbent = New-IncumbentEnvFolder -Path (Join-Path $site 'incumbent') -WorkDir $fixture.Work
    $layout = $fixture.Layout | Select-Object *
    $layout.IncumbentAppRoot = $incumbent
    $layout.IncumbentEnvPath = Join-Path $incumbent '.env'
    $layout.AppRoot = Join-Path $site 'cpa-usage-keeper-coworker'
    $moved = $fixture | Select-Object *
    $moved.Layout = $layout
    $siteDatabase = New-SqliteFixture -Path (Join-Path $site 'app.db') -Tail 'site'
    $elsewhereDatabase = New-SqliteFixture -Path (Join-Path $fixture.Root 'elsewhere/app.db') -Tail 'elsewhere'
    Set-SessionAnswers -Items (@($script:menuInstall, '2', $siteDatabase, $elsewhereDatabase) + (New-ReviewSteps -Fixture $moved))
    $run = Invoke-GuidedSessionEnglish -Fixture $moved
    Expect ($run.Codes.Count -eq 1 -and $run.Codes[0] -eq 0) "exit $($run.Codes -join ','); output: $($run.Text)"
    Expect ($run.Text.Contains((Get-CoworkerText -Key 'loc.reason.appOverlapsMainFolder' -Language 'en'))) 'overlap with the Main database folder not explained'
    Expect ((Get-PromptCount -Key 'loc.mainDbPrompt') -ge 2) "Main database asked $(Get-PromptCount -Key 'loc.mainDbPrompt') times"
    Expect ($global:CoworkerStubInstallCalls.Count -eq 1) "install calls: $($global:CoworkerStubInstallCalls.Count)"
    Expect ($global:CoworkerStubInstallCalls[0].Parameters.MainSqlitePath -ceq (ConvertTo-CoworkerManagerPath -Path $elsewhereDatabase)) 'the re-asked Main database was not installed'
}

Check 'locations: the app folder, data folder and record checks run the Windows path rules on a Windows host' {
    $fixture = New-LocationFixture -Name 'locations-windows-rules'
    $appRoot = Join-Path $fixture.Root 'win/cpa-usage-keeper-coworker'
    $dataRoot = Join-Path $fixture.ProfileParent '.cpa-usage-keeper-coworker'
    $absolutePath = { param([string] $Path, [string] $Label) if (-not [IO.Path]::IsPathRooted($Path)) { throw "$Label must be absolute (test seam)." } return [IO.Path]::GetFullPath($Path).TrimEnd('/') }
    Invoke-WithGuidedSeams -Seams @{
        'Test-CoworkerOnWindows'            = { $true }
        'Assert-CoworkerAbsoluteWindowsPath' = $absolutePath
        'Assert-CoworkerDriveAvailable'      = { param([string] $Path) }
    } -Body {
        Expect ((Assert-CoworkerAppRootChoice -Path $appRoot -Layout $fixture.Layout -IncumbentWorkDir $fixture.WorkDir) -ceq $appRoot) 'app folder choice was not accepted under Windows rules'
        Expect ((Assert-CoworkerConfigRootChoice -Path $dataRoot -Layout $fixture.Layout -IncumbentWorkDir $fixture.WorkDir) -ceq $dataRoot) 'data folder choice was not accepted under Windows rules'
        Assert-CoworkerCanonicalRecordedPath -Value $appRoot -Name 'AppRoot' -Source 'test record'
    }
}

Check 'guided summary: a location inspection that throws is listed as a warning on its row, never thrown' {
    $fixture = New-HappyFixture -Name 'summary-inspection'
    $locations = [pscustomobject]@{ Layout = $fixture.Layout; MainDatabase = $fixture.MainDatabase; IncumbentWorkDir = $fixture.Work }
    $warnings = @(Invoke-WithGuidedSeams -Seams @{ 'Get-CoworkerIncumbentRisks' = { param([string] $Path) throw 'link probe failed (synthetic)' } } -Body {
            Get-CoworkerLocationWarnings -Locations $locations
        })
    $inspection = @($warnings | Where-Object { $_.Key -ceq 'loc.warn.inspectFailed' })
    Expect ($inspection.Count -eq 1) "inspection warnings: $($inspection.Count)"
    Expect ($inspection.Count -eq 1 -and $inspection[0].Id -ceq 'incumbent') 'inspection failure not on the incumbent row'
}

Check 'folders: a change that overlaps another folder is refused and asked again' {
    $fixture = New-HappyFixture -Name 'folders-overlap'
    $alt = Join-Path $fixture.Root 'alt/cpa-usage-keeper-coworker'
    Set-Answers -Items @('4', (Join-Path $fixture.Work 'cpa-usage-keeper-coworker'), $alt, $script:locationsAccept, 'c')
    $run = Invoke-GuidedInstallEnglish -Fixture $fixture
    Expect ($run.Codes.Count -eq 1 -and $run.Codes[0] -eq 0) "app overlap: exit $($run.Codes -join ',')"
    Expect ($run.Text.Contains((Get-CoworkerText -Key 'loc.reason.appOverlapsIncumbent' -Language 'en'))) 'app folder inside WORK_DIR not refused'
    Expect ((Get-PromptCount -Key 'loc.appRootPrompt') -eq 2) "app folder asked $(Get-PromptCount -Key 'loc.appRootPrompt') times"

    # A new incumbent whose WORK_DIR holds the current coworker folders is refused by the app-folder rule in Get-CoworkerIncumbentChange.
    $fixture = New-HappyFixture -Name 'folders-overlap-incumbent'
    $wide = New-IncumbentEnvFolder -Path (Join-Path $fixture.Root 'incumbent-wide') -WorkDir $fixture.Root
    Set-Answers -Items @('1', $wide, $fixture.Layout.IncumbentAppRoot, $script:locationsAccept, 'c')
    $run = Invoke-GuidedInstallEnglish -Fixture $fixture
    Expect ($run.Codes.Count -eq 1 -and $run.Codes[0] -eq 0) "incumbent overlap: exit $($run.Codes -join ',')"
    Expect ($run.Text.Contains('Refused: ' + (Get-CoworkerText -Key 'loc.reason.appOverlapsIncumbent' -Language 'en'))) 'incumbent whose WORK_DIR holds the coworker app folder not refused with the app-folder overlap reason'
    Expect ((Get-PromptCount -Key 'loc.incumbentPrompt') -eq 2) "incumbent asked $(Get-PromptCount -Key 'loc.incumbentPrompt') times"
    Expect-NoInstallChange -Context 'overlap'
}

Check 'folders: a new incumbent whose WORK_DIR holds the data folder is refused before any app folder or Main database question' {
    $fixture = New-HappyFixture -Name 'folders-incumbent-config-overlap'
    # WORK_DIR is the profile folder that holds the data folder; it has no app.db, so nothing after the refusal may run.
    $profileWork = New-IncumbentEnvFolder -Path (Join-Path $fixture.Root 'incumbent-profile-work') -WorkDir (Split-Path -Parent $fixture.Layout.ConfigRoot)
    Set-Answers -Items @('1', $profileWork, $fixture.Layout.IncumbentAppRoot, $script:locationsAccept, 'c')
    $run = Invoke-GuidedInstallEnglish -Fixture $fixture
    Expect ($run.Codes.Count -eq 1 -and $run.Codes[0] -eq 0) "exit $($run.Codes -join ',')"
    Expect ($run.Text.Contains('Refused: ' + (Get-CoworkerText -Key 'loc.reason.configOverlapsWorkDir' -Language 'en'))) 'data folder inside the new WORK_DIR not refused with its reason'
    Expect ((Get-PromptCount -Key 'loc.incumbentPrompt') -eq 2) "incumbent asked $(Get-PromptCount -Key 'loc.incumbentPrompt') times"
    Expect ((Get-PromptCount -Key 'loc.appRootPrompt') -eq 0) "app folder asked $(Get-PromptCount -Key 'loc.appRootPrompt') times"
    Expect ((Get-PromptCount -Key 'loc.mainDbPrompt') -eq 0) "Main database asked $(Get-PromptCount -Key 'loc.mainDbPrompt') times"
    Expect (-not $run.Text.Contains('Main database (app.db): cannot use')) 'the Main database default was checked after the refusal'
    Expect-NoInstallChange -Context 'data folder overlap'
}

Check 'folders: a changed path with a KEY=value-shaped segment is printed sanitized in the list' {
    $fixture = New-HappyFixture -Name 'folders-sanitized-row'
    $tokenPath = Join-Path $fixture.Root 'TOKEN=abc/cpa-usage-keeper-coworker'
    Set-Answers -Items @('4', $tokenPath, 'c')
    $run = Invoke-GuidedInstallEnglish -Fixture $fixture
    $rows = @(($run.Text -split '\r?\n') | Where-Object { $_.StartsWith('4) Coworker app folder:', [StringComparison]::Ordinal) })
    Expect ($rows.Count -eq 2) "app folder row printed $($rows.Count) times"
    Expect ($rows[-1].Contains('TOKEN=[redacted]') -and $rows[-1].EndsWith('(entered)')) "reprinted row not sanitized: $($rows[-1])"
    Expect (-not $run.Text.Contains('TOKEN=abc')) 'the raw KEY=value segment was printed'
    Expect-CanceledBeforePreview -Run $run -Context 'sanitized row'
}

Check 'folders: giving up on an incumbent change cancels with 0 before any change' {
    $fixture = New-HappyFixture -Name 'folders-incumbent-give-up'
    Set-Answers -Items @('1', 'relative\a', 'relative\b', 'relative\c')
    $run = Invoke-GuidedInstallEnglish -Fixture $fixture
    Expect ($run.Text.Contains((Get-CoworkerText -Key 'loc.fixIncumbent' -Language 'en'))) 'fix not printed'
    Expect ($run.Text.Contains('relative\c')) 'last checked path not printed'
    Expect ((Get-PromptCount -Key 'loc.incumbentPrompt') -eq 3) "incumbent asked $(Get-PromptCount -Key 'loc.incumbentPrompt') times"
    Expect (-not (Test-Path -LiteralPath $fixture.Layout.ConfigRoot)) 'coworker data folder created'
    Expect (-not (Test-Path -LiteralPath $fixture.Layout.AppRoot)) 'coworker app folder created'
    Expect-CanceledBeforePreview -Run $run -Context 'incumbent give-up'
}

Check 'folders: changing the incumbent folder re-derives the Main database from its WORK_DIR' {
    $fixture = New-HappyFixture -Name 'folders-change-incumbent'
    $work2 = Join-Path $fixture.Root 'work2'
    $database2 = New-SqliteFixture -Path (Join-Path $work2 'app.db') -Tail 'main2'
    $incumbent2 = New-IncumbentEnvFolder -Path (Join-Path $fixture.Root 'incumbent2') -WorkDir $work2
    Set-SessionAnswers -Items (@($script:menuInstall, '1', $incumbent2) + (New-ReviewSteps -Fixture $fixture))
    $run = Invoke-GuidedSessionEnglish -Fixture $fixture
    Expect ($run.Codes.Count -eq 1 -and $run.Codes[0] -eq 0) "exit $($run.Codes -join ','); output: $($run.Text)"
    Expect ($global:CoworkerStubInstallCalls.Count -eq 1) "install calls: $($global:CoworkerStubInstallCalls.Count)"
    $arguments = $global:CoworkerStubInstallCalls[0].Parameters
    Expect ($arguments.IncumbentAppRoot -ceq (ConvertTo-CoworkerManagerPath -Path $incumbent2)) "installer IncumbentAppRoot was '$($arguments.IncumbentAppRoot)'"
    $canonicalDatabase2 = ConvertTo-CoworkerManagerPath -Path $database2
    Expect ($arguments.MainSqlitePath -ceq $canonicalDatabase2) "installer MainSqlitePath was '$($arguments.MainSqlitePath)'"
    Expect ($run.Text.Contains("2) Main database (app.db): $canonicalDatabase2 (default)")) 'reprinted list does not show the re-derived Main database'
}

Check 'folders: a refusal from the four-folder check is printed and asks the same folder again' {
    $reasonKey = 'loc.reason.configOverlapsAppRoot'
    $originalAssert = (Get-Item -Path 'function:Assert-CoworkerInstallLocations').ScriptBlock
    Set-Item -Path 'function:Assert-CoworkerInstallLocations' -Value {
        param($Layout, $MainDatabasePath, $IncumbentWorkDir, $ParserPath)
        $global:CoworkerWholeSetCalls++
        if ($global:CoworkerWholeSetCalls -eq 1) {
            throw (New-CoworkerReasonException -Key 'loc.reason.configOverlapsAppRoot' -Message 'The coworker data folder overlaps the coworker app folder.')
        }
    }
    try {
        $cases = @(
            @{ Number = '4'; PromptKey = 'loc.appRootPrompt'; Answer = { param($fixture) Join-Path $fixture.Root 'alt/cpa-usage-keeper-coworker' } }
            @{ Number = '3'; PromptKey = 'loc.configRootPrompt'; Answer = { param($fixture) $fixture.Layout.ConfigRoot } }
            @{ Number = '2'; PromptKey = 'loc.mainDbPrompt'; Answer = { param($fixture) $fixture.MainDatabase } }
            @{ Number = '1'; PromptKey = 'loc.incumbentPrompt'; Answer = { param($fixture) $fixture.Layout.IncumbentAppRoot } }
        )
        foreach ($case in $cases) {
            $fixture = New-HappyFixture -Name "folders-whole-set-$($case.Number)"
            $global:CoworkerWholeSetCalls = 0
            $answer = & $case.Answer $fixture
            Set-Answers -Items @($case.Number, $answer, $answer, $script:locationsAccept, 'c')
            $run = Invoke-GuidedInstallEnglish -Fixture $fixture
            Expect ($run.Codes.Count -eq 1 -and $run.Codes[0] -eq 0) "$($case.PromptKey): exit $($run.Codes -join ',')"
            Expect ($run.Text.Contains('Refused: ' + (Get-CoworkerText -Key $reasonKey -Language 'en'))) "$($case.PromptKey): the four-folder refusal was not printed"
            Expect ((Get-PromptCount -Key $case.PromptKey) -eq 2) "$($case.PromptKey): asked $(Get-PromptCount -Key $case.PromptKey) times"
            Expect-NoInstallChange -Context $case.PromptKey
        }
    }
    finally {
        Set-Item -Path 'function:Assert-CoworkerInstallLocations' -Value $originalAssert
        Remove-Variable -Name CoworkerWholeSetCalls -Scope Global -ErrorAction SilentlyContinue
    }
}

Check 'folders: an incumbent change keeps an entered Main database that still fits the new WORK_DIR' {
    $fixture = New-HappyFixture -Name 'folders-incumbent-keeps-main'
    $other = New-SqliteFixture -Path (Join-Path $fixture.Work 'other.db') -Tail 'other'
    $incumbent2 = New-IncumbentEnvFolder -Path (Join-Path $fixture.Root 'incumbent2') -WorkDir $fixture.Work
    Set-Answers -Items @('2', $other, '1', $incumbent2, $script:locationsAccept, 'c')
    $run = Invoke-GuidedInstallEnglish -Fixture $fixture
    Expect ($run.Codes.Count -eq 1 -and $run.Codes[0] -eq 0) "exit $($run.Codes -join ',')"
    $row = "2) Main database (app.db): $(ConvertTo-CoworkerManagerPath -Path $other) (entered)"
    Expect ([regex]::Matches($run.Text, [regex]::Escape($row)).Count -eq 2) 'entered Main database not kept after the incumbent change'
    Expect ($run.Text.Contains("1) Main Keeper folder (incumbent): $(ConvertTo-CoworkerManagerPath -Path $incumbent2) (entered)")) 'new incumbent not listed'
    Expect ((Get-PromptCount -Key 'loc.mainDbPrompt') -eq 1) "Main database asked $(Get-PromptCount -Key 'loc.mainDbPrompt') times"
}

Check 'folders: an incumbent change derives a default Main database again even when the old one lies inside the new WORK_DIR' {
    $fixture = New-HappyFixture -Name 'folders-incumbent-rederives-main'
    $shared = Join-Path $fixture.Root 'shared'
    $inner = Join-Path $shared 'inner'
    $innerDatabase = New-SqliteFixture -Path (Join-Path $inner 'app.db') -Tail 'inner'
    $sharedDatabase = New-SqliteFixture -Path (Join-Path $shared 'app.db') -Tail 'shared'
    [IO.File]::WriteAllLines($fixture.EnvPath, @("WORK_DIR=$($inner -replace '\\', '/')", 'APP_PORT=8317'))
    $incumbent2 = New-IncumbentEnvFolder -Path (Join-Path $fixture.Root 'incumbent2') -WorkDir $shared
    Set-Answers -Items @('1', $incumbent2, $script:locationsAccept, 'c')
    $run = Invoke-GuidedInstallEnglish -Fixture $fixture
    Expect ($run.Codes.Count -eq 1 -and $run.Codes[0] -eq 0) "exit $($run.Codes -join ',')"
    Expect ($run.Text.Contains("2) Main database (app.db): $(ConvertTo-CoworkerManagerPath -Path $innerDatabase) (default)")) 'old default not listed first'
    Expect ($run.Text.Contains("2) Main database (app.db): $(ConvertTo-CoworkerManagerPath -Path $sharedDatabase) (default)")) 'Main database not derived again from the new WORK_DIR'
    Expect ((Get-PromptCount -Key 'loc.mainDbPrompt') -eq 0) 'Main database asked although the new default is valid'
}

Check 'folders: an incumbent change whose new default Main database is invalid says so and asks for it' {
    $fixture = New-HappyFixture -Name 'folders-incumbent-main-invalid'
    $work3Database = New-SqliteFixture -Path (Join-Path $fixture.Root 'work3/other.db') -Tail 'work3'
    $incumbent3 = New-IncumbentEnvFolder -Path (Join-Path $fixture.Root 'incumbent3') -WorkDir (Join-Path $fixture.Root 'work3')
    Set-Answers -Items @('1', $incumbent3, $work3Database, $script:locationsAccept, 'c')
    $run = Invoke-GuidedInstallEnglish -Fixture $fixture
    Expect ($run.Codes.Count -eq 1 -and $run.Codes[0] -eq 0) "exit $($run.Codes -join ',')"
    Expect ($run.Text.Contains('Main database (app.db): cannot use ')) 'invalid new default not reported'
    Expect ((Get-PromptCount -Key 'loc.mainDbPrompt') -eq 1) "Main database asked $(Get-PromptCount -Key 'loc.mainDbPrompt') times"
    Expect ($run.Text.Contains("2) Main database (app.db): $(ConvertTo-CoworkerManagerPath -Path $work3Database) (entered)")) 'entered Main database not listed'
}

Check 'folders: an incumbent change replaces an entered Main database that no longer fits with the new default' {
    $fixture = New-HappyFixture -Name 'folders-incumbent-replaces-main'
    $other = New-SqliteFixture -Path (Join-Path $fixture.Work 'other.db') -Tail 'other'
    $work2Database = New-SqliteFixture -Path (Join-Path $fixture.Root 'work2/app.db') -Tail 'work2'
    $incumbent2 = New-IncumbentEnvFolder -Path (Join-Path $fixture.Root 'incumbent2') -WorkDir (Join-Path $fixture.Root 'work2')
    Set-Answers -Items @('2', $other, '1', $incumbent2, $script:locationsAccept, 'c')
    $run = Invoke-GuidedInstallEnglish -Fixture $fixture
    Expect ($run.Codes.Count -eq 1 -and $run.Codes[0] -eq 0) "exit $($run.Codes -join ',')"
    Expect ($run.Text.Contains("2) Main database (app.db): $(ConvertTo-CoworkerManagerPath -Path $work2Database) (default)")) 'entered Main database outside the new WORK_DIR not replaced by the new default'
    Expect ((Get-PromptCount -Key 'loc.incumbentPrompt') -eq 1) "incumbent asked $(Get-PromptCount -Key 'loc.incumbentPrompt') times"
    Expect ((Get-PromptCount -Key 'loc.mainDbPrompt') -eq 1) "Main database asked $(Get-PromptCount -Key 'loc.mainDbPrompt') times"
}

Check 'folders: a default app folder is derived again from the new incumbent, never checked against the old default; the input is unchanged' {
    $fixture = New-HappyFixture -Name 'folders-incumbent-default-app'
    $previousLanguage = $script:CoworkerActiveLanguage
    $script:CoworkerActiveLanguage = 'en'
    $originalDefault = (Get-Item -Path 'function:Get-CoworkerDefaultAppRootFor').ScriptBlock
    # Derives from its argument, so a default taken from the old incumbent would land in the wrong folder.
    Set-Item -Path 'function:Get-CoworkerDefaultAppRootFor' -Value {
        param([string] $IncumbentAppRoot)
        Join-Path (Split-Path -Parent $IncumbentAppRoot) 'cpa-usage-keeper-coworker'
    }
    try {
        # The old incumbent sits in <root>/a/keeper, so its default app folder <root>/a/cpa-usage-keeper-coworker
        # lies inside the new incumbent <root>/a; the new default <root>/cpa-usage-keeper-coworker fits.
        $parentIncumbent = New-IncumbentEnvFolder -Path (Join-Path $fixture.Root 'a') -WorkDir $fixture.Work
        $nestedIncumbent = New-IncumbentEnvFolder -Path (Join-Path $fixture.Root 'a/keeper') -WorkDir $fixture.Work
        $sideIncumbent = New-IncumbentEnvFolder -Path (Join-Path $fixture.Root 'side/incumbent2') -WorkDir $fixture.Work
        $inWorkIncumbent = New-IncumbentEnvFolder -Path (Join-Path $fixture.Work 'incumbent-in-work') -WorkDir $fixture.Work
        $alt = Join-Path $fixture.Root 'alt/cpa-usage-keeper-coworker'
        $cases = @(
            @{ Name = 'nested'; From = $nestedIncumbent; Answers = @($parentIncumbent); AppRoot = (Join-Path $fixture.Root 'cpa-usage-keeper-coworker'); Source = 'default'; AppPrompts = 0 }
            @{ Name = 'side'; From = $fixture.Layout.IncumbentAppRoot; Answers = @($sideIncumbent); AppRoot = (Join-Path $fixture.Root 'side/cpa-usage-keeper-coworker'); Source = 'default'; AppPrompts = 0 }
            @{ Name = 'invalid'; From = $fixture.Layout.IncumbentAppRoot; Answers = @($inWorkIncumbent, $alt); AppRoot = $alt; Source = 'entered'; AppPrompts = 1 }
        )
        foreach ($case in $cases) {
            $layout = $fixture.Layout | Select-Object *
            $layout.IncumbentAppRoot = $case.From
            $layout.IncumbentEnvPath = Join-Path $case.From '.env'
            $layout.AppRoot = Get-CoworkerDefaultAppRootFor -IncumbentAppRoot $case.From
            $script:mock.Prompts.Clear()
            $resolution = Invoke-LocationResolution -Layout $layout -Generation $script:mock.Generation
            Expect ($null -eq $resolution.Error) "$($case.Name): resolution failed: $($resolution.Error.Exception.Message)"
            $resolution.Result.Sources['appRoot'] = 'default'
            $before = @($resolution.Result.Layout, $resolution.Result.Sources, $resolution.Result.MainDatabase) | ConvertTo-Json -Compress -Depth 4
            Set-Answers -Items $case.Answers
            $script:updated = $null
            $text = (& { $script:updated = Update-CoworkerInstallLocation -Locations $resolution.Result -Id 'incumbent' -Generation $script:mock.Generation } *>&1 | Out-String)
            Expect ($null -ne $script:updated) "$($case.Name): change failed: $text"
            Expect ($script:updated.Layout.AppRoot -ceq (ConvertTo-CoworkerManagerPath -Path $case.AppRoot)) "$($case.Name): app folder was '$($script:updated.Layout.AppRoot)'"
            Expect ($script:updated.Sources['appRoot'] -ceq $case.Source) "$($case.Name): app folder source was '$($script:updated.Sources['appRoot'])'"
            Expect ((Get-PromptCount -Key 'loc.incumbentPrompt') -eq 1) "$($case.Name): incumbent asked $(Get-PromptCount -Key 'loc.incumbentPrompt') times"
            Expect ((Get-PromptCount -Key 'loc.appRootPrompt') -eq $case.AppPrompts) "$($case.Name): app folder asked $(Get-PromptCount -Key 'loc.appRootPrompt') times"
            if ($case.AppPrompts) { Expect ($text.Contains('Coworker app folder: cannot use ')) "$($case.Name): invalid new default app folder not reported" }
            $after = @($resolution.Result.Layout, $resolution.Result.Sources, $resolution.Result.MainDatabase) | ConvertTo-Json -Compress -Depth 4
            Expect ($after -ceq $before) "$($case.Name): the input locations were changed"
        }
    }
    finally {
        Set-Item -Path 'function:Get-CoworkerDefaultAppRootFor' -Value $originalDefault
        $script:CoworkerActiveLanguage = $previousLanguage
    }
}

Check 'folders: an app folder changed to one that holds an install is refused by the recomputed state (exit 1)' {
    $fixture = New-HappyFixture -Name 'folders-app-holds-install'
    $alt = Join-Path $fixture.Root 'alt/cpa-usage-keeper-coworker'
    New-Item -ItemType Directory -Path $alt -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $alt $script:ManagerKeeperBinaryName), 'synthetic installed keeper')
    Set-Answers -Items @('4', $alt, $script:locationsAccept)
    $run = Invoke-GuidedInstallEnglish -Fixture $fixture
    Expect ($run.Codes.Count -eq 1 -and $run.Codes[0] -eq 1) "exit $($run.Codes -join ',')"
    Expect ($run.Text.Contains('Install is refused in state')) 'state refusal not printed'
    $continue = Get-CoworkerText -Key 'guided.continue' -Language 'en'
    Expect (@($script:mock.Prompts | Where-Object { $_.StartsWith($continue, [StringComparison]::Ordinal) }).Count -eq 0) 'the preview approval was asked'
    Expect-NoInstallChange -Context 'app folder holding an install'
}

Check 'folders: changing the Main database to one outside WORK_DIR warns and installs with it' {
    $fixture = New-HappyFixture -Name 'folders-change-main'
    $outside = New-SqliteFixture -Path (Join-Path $fixture.Root 'elsewhere/app.db')
    $other = New-SqliteFixture -Path (Join-Path $fixture.Work 'other.db') -Tail 'other'
    Set-SessionAnswers -Items (@($script:menuInstall, '2', $outside) + (New-ReviewSteps -Fixture $fixture))
    $run = Invoke-GuidedSessionEnglish -Fixture $fixture
    Expect ($run.Codes.Count -eq 1 -and $run.Codes[0] -eq 0) "exit $($run.Codes -join ','); output: $($run.Text)"
    Expect ($run.Text.Contains('WARNING: ' + (Get-CoworkerText -Key 'loc.warn.mainOutsideWorkDir' -Language 'en'))) 'Main database outside WORK_DIR not shown as a warning'
    Expect ($run.Text -notmatch 'Refused: ') 'outside Main database refused'
    Expect ($global:CoworkerStubInstallCalls.Count -eq 1) "install calls: $($global:CoworkerStubInstallCalls.Count)"
    Expect ($global:CoworkerStubInstallCalls[0].Parameters.MainSqlitePath -ceq (ConvertTo-CoworkerManagerPath -Path $outside)) 'changed Main database not passed to the installer'
}

Check 'folders: changing the data folder recomputes the install state, so its retained data is offered' {
    $fixture = New-HappyFixture -Name 'folders-change-config'
    $profile2 = Join-Path $fixture.Root 'profile2'
    $config2 = Join-Path $profile2 '.cpa-usage-keeper-coworker'
    New-Item -ItemType Directory -Path $config2 -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $config2 'old-settings.env'), 'OLD=1')
    $originalProfiles = (Get-Item -Path 'function:Get-CoworkerProfileListPaths').ScriptBlock
    Set-Item -Path 'function:Get-CoworkerProfileListPaths' -Value ([scriptblock]::Create("return @('$($script:mock.ProfileParent)', '$profile2')"))
    try {
        Set-Answers -Items @('3', $config2, $script:locationsAccept, 'yes', 'c')
        $run = Invoke-GuidedInstallEnglish -Fixture $fixture
    }
    finally { Set-Item -Path 'function:Get-CoworkerProfileListPaths' -Value $originalProfiles }
    Expect ($run.Codes.Count -eq 1 -and $run.Codes[0] -eq 0) "exit $($run.Codes -join ','); output: $($run.Text)"
    Expect ($run.Text.Contains('old-settings.env')) 'retained data of the changed data folder not shown'
    $retainedQuestion = Get-CoworkerText -Key 'guided.retainedQ' -Language 'en'
    Expect (@($script:mock.Prompts | Where-Object { $_.StartsWith($retainedQuestion, [StringComparison]::Ordinal) }).Count -eq 1) 'retained consent not asked after the change'
    Expect-NoInstallChange -Context 'data folder change'
}

Check 'folders: giving up on a change names the checked paths and the fix, then cancels with 0 before any change' {
    $fixture = New-HappyFixture -Name 'folders-give-up'
    Set-Answers -Items @('4', 'relative\a', 'relative\b', 'relative\c')
    $run = Invoke-GuidedInstallEnglish -Fixture $fixture
    Expect ($run.Text.Contains((Get-CoworkerText -Key 'loc.fixAppRoot' -Language 'en'))) 'fix not printed'
    Expect ($run.Text.Contains('relative\c')) 'last checked path not printed'
    Expect ((Get-PromptCount -Key 'loc.appRootPrompt') -eq 3) "app folder asked $(Get-PromptCount -Key 'loc.appRootPrompt') times"
    Expect-CanceledBeforePreview -Run $run -Context 'give-up'
}

Check 'folders: three invalid confirmation answers cancel with 0; c cancels at once' {
    $fixture = New-HappyFixture -Name 'folders-invalid-confirm'
    Set-Answers -Items @('Yes', '5', '0')
    $run = Invoke-GuidedInstallEnglish -Fixture $fixture
    $invalid = [regex]::Matches($run.Text, [regex]::Escape((Get-CoworkerText -Key 'loc.confirmInvalid' -Arguments @(4) -Language 'en'))).Count
    Expect ($invalid -eq 3) "invalid answer message printed $invalid times"
    Expect-CanceledBeforePreview -Run $run -Context 'invalid answers'

    $fixture = New-HappyFixture -Name 'folders-cancel-confirm'
    Set-Answers -Items @('c')
    $run = Invoke-GuidedInstallEnglish -Fixture $fixture
    Expect ((Get-PromptCount -Key 'loc.confirmPrompt' -Arguments @(4)) -eq 1) 'confirmation not asked exactly once'
    Expect-CanceledBeforePreview -Run $run -Context 'cancel'
}

Check 'folders: a Persian session asks the confirmation in Persian' {
    $fixture = New-HappyFixture -Name 'folders-persian'
    $previousLanguage = $script:CoworkerActiveLanguage
    $script:CoworkerActiveLanguage = 'fa'
    try {
        Set-Answers -Items @($script:locationsAccept, 'c')
        Invoke-CoworkerGuidedInstall -Package $fixture.Package -Generation $script:mock.Generation -Layout $fixture.Layout 6>$null 3>$null | Out-Null
    }
    finally { $script:CoworkerActiveLanguage = $previousLanguage }
    Expect ($script:mock.Prompts[0] -ceq (Get-CoworkerText -Key 'loc.confirmPrompt' -Arguments @(4) -Language 'fa')) "first prompt was '$($script:mock.Prompts[0])'"
}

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
    Set-SessionAnswers -Items (@($script:menuInstall) + (New-ReviewSteps -Fixture $fixture))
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
    Expect ($arguments.AppRoot -ceq $fixture.Layout.AppRoot) 'coworker app folder not passed to the installer'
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

Check 'locations: valid defaults ask no location question, and the installer gets the canonical locations' {
    $fixture = New-HappyFixture -Name 'locations-defaults'
    Set-SessionAnswers -Items (@($script:menuInstall) + (New-ReviewSteps -Fixture $fixture))
    $output = & { Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout } *>&1
    $text = $output | Out-String
    $codes = @($output | Where-Object { $_ -is [int] })
    Expect ($codes.Count -eq 1 -and $codes[0] -eq 0) "exit $($codes -join ',')"
    $locationPrompts = @((Get-CoworkerText -Key 'loc.incumbentPrompt'), (Get-CoworkerText -Key 'loc.mainDbPrompt'), (Get-CoworkerText -Key 'loc.configRootPrompt'))
    Expect (@($script:mock.Prompts | Where-Object { $_ -in $locationPrompts }).Count -eq 0) 'a location prompt appeared for valid defaults'
    Expect ($text.Contains((Get-CoworkerText -Key 'loc.sourceDefault'))) 'default source not shown in the summary'
    $arguments = $global:CoworkerStubInstallCalls[0].Parameters
    Expect ($arguments.IncumbentAppRoot -ceq (ConvertTo-CoworkerManagerPath -Path $fixture.Layout.IncumbentAppRoot)) 'incumbent root not passed canonical'
    Expect ($arguments.ConfigRoot -ceq (ConvertTo-CoworkerManagerPath -Path $fixture.Layout.ConfigRoot)) 'ConfigRoot not passed canonical'
    Expect ($arguments.MainSqlitePath -ceq (ConvertTo-CoworkerManagerPath -Path $fixture.MainDatabase)) 'Main database not passed canonical'
}

Check 'maintenance window: declining the window question exits 0 with no change' {
    $fixture = New-HappyFixture -Name 'window-decline'
    $steps = New-ReviewSteps -Fixture $fixture
    Set-SessionAnswers -Items (@($script:menuInstall) + @($steps[0..5]) + @('no', 'no', 'no'))
    $run = Invoke-GuidedSessionEnglish -Fixture $fixture
    Expect ($run.Codes.Count -eq 1 -and $run.Codes[0] -eq 0) "exit $($run.Codes -join ',')"
    Expect ($run.Text.Contains((Get-CoworkerText -Key 'op.canceled' -Language 'en'))) 'cancel not printed'
    $window = Get-CoworkerText -Key 'guided.windowQ' -Language 'en'
    Expect (@($script:mock.Prompts | Where-Object { $_.StartsWith($window, [StringComparison]::Ordinal) }).Count -eq 3) 'window question not asked three times'
    Expect ($script:mock.PricingCalls.Count -eq 0) 'pricing probe ran after the window was declined'
    Expect-NoInstallChange -Context 'window declined'
}

Check 'cancel at the scope prompt makes no change and returns 0' {
    $fixture = New-HappyFixture -Name 'cancel'
    $steps = New-ReviewSteps -Fixture $fixture -Overrides @{ 4 = 'c' }
    Set-SessionAnswers -Items (@($script:menuInstall) + $steps)
    $code = Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout 6>$null 3>$null
    Expect ($code -eq 0) "exit $code"
    Expect ($global:CoworkerStubInstallCalls.Count -eq 0) 'install ran after cancel'
    Expect ($script:mock.SavedScopes.Count -eq 0) 'scope saved after cancel'
    Expect ($script:mock.Receipts.Count -eq 0) 'receipt written after cancel'
}

Check 'menu: a digit string too large for Int32 counts as an invalid entry and three in a row end the session with no operation' {
    $fixture = New-HappyFixture -Name 'menu-huge-digits'
    $huge = '99999999999'
    Set-Answers -Items @($huge, $huge, $huge)
    $output = & { Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout } *>&1
    $text = $output | Out-String
    $codes = @($output | Where-Object { $_ -is [int] })
    Expect ($codes.Count -eq 1 -and $codes[0] -eq 0) "exit $($codes -join ',')"
    Expect ($text.Contains((Get-CoworkerText -Key 'session.attemptsEnded'))) 'attempts-ended message not shown'
    Expect ($global:CoworkerStubInstallCalls.Count -eq 0) 'an operation ran for invalid entries'
}

Check 'menu: a digit string too large for Int32 after an operation keeps the accumulated code (exit 2)' {
    $fixture = New-HappyFixture -Name 'menu-huge-digits-accumulated'
    $originalOperation = (Get-Item -Path 'function:Invoke-CoworkerMenuAction').ScriptBlock
    Set-Item -Path 'function:Invoke-CoworkerMenuAction' -Value { 2 }
    try {
        Set-Answers -Items @($script:menuInstall, '99999999999', '99999999999', '99999999999')
        $code = Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout 6>$null 3>$null
    }
    finally {
        Set-Item -Path 'function:Invoke-CoworkerMenuAction' -Value $originalOperation
    }
    Expect ($code -eq 2) "exit $code"
}

Check 'loop: an unexpected throw outside an operation ends the session with the more severe of the accumulated code and 1' {
    $fixture = New-HappyFixture -Name 'loop-unexpected-throw'
    $originalOperation = (Get-Item -Path 'function:Invoke-CoworkerMenuAction').ScriptBlock
    $originalWrite = (Get-Item -Path 'function:Write-CoworkerText').ScriptBlock
    Set-Item -Path 'function:Invoke-CoworkerMenuAction' -Value { 2 }
    Set-Item -Path 'function:Write-CoworkerText' -Value {
        param([Parameter(Mandatory)] [string] $Key, [object[]] $Arguments = @(), [string] $Color = '')
        if ($Key -ceq 'menu.invalid') { throw 'unexpected failure outside an operation' }
        & $originalWrite -Key $Key -Arguments $Arguments -Color $Color
    }
    try {
        Set-Answers -Items @($script:menuInstall, 'x')
        $code = Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout 6>$null 3>$null
    }
    finally {
        Set-Item -Path 'function:Invoke-CoworkerMenuAction' -Value $originalOperation
        Set-Item -Path 'function:Write-CoworkerText' -Value $originalWrite
    }
    Expect ($code -eq 2) "exit $code"
}

Check 'ACL drift between review and final confirmation stops before any change (exit 1)' {
    $fixture = New-HappyFixture -Name 'acl-drift'
    $drift = { $script:mock.Acl = 'acl-changed-after-review'; 'INSTALL' }
    Set-SessionAnswers -Items (@($script:menuInstall) + (New-ReviewSteps -Fixture $fixture -Overrides @{ 11 =$drift }))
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
    Set-SessionAnswers -Items (@($script:menuInstall) + (New-ReviewSteps -Fixture $fixture -Overrides @{ 2 = $addFile }))
    $code = Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout 6>$null 3>$null
    Expect ($code -eq 1) "exit $code"
    Expect ($global:CoworkerStubInstallCalls.Count -eq 0) 'install ran after the folder listing changed'
    Expect ($script:mock.SavedScopes.Count -eq 0) 'scope saved after the folder listing changed'
    Expect ($script:mock.Receipts.Count -eq 0) 'receipt written after the folder listing changed'
}

Check 'Main folder: an ACL change after the listing is shown and before its approval is refused before any change (exit 1)' {
    $fixture = New-HappyFixture -Name 'folder-acl-drift'
    $changeAcl = { $script:mock.Acl = 'acl-changed-after-display'; 'yes' }
    Set-SessionAnswers -Items (@($script:menuInstall) + (New-ReviewSteps -Fixture $fixture -Overrides @{ 2 = $changeAcl }))
    $code = Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout 6>$null 3>$null
    Expect ($code -eq 1) "exit $code"
    Expect ($global:CoworkerStubInstallCalls.Count -eq 0) 'install ran after the folder ACL changed'
    Expect ($script:mock.SavedScopes.Count -eq 0) 'scope saved after the folder ACL changed'
}

Check 'an adapter change between review and final confirmation does not stop the install' {
    $fixture = New-HappyFixture -Name 'adapter-change'
    $change = { $script:mock.Adapters = @([pscustomobject]@{ IPAddress = '192.168.10.6'; PrefixLength = 24; Category = 'Private' }); 'INSTALL' }
    Set-SessionAnswers -Items (@($script:menuInstall) + (New-ReviewSteps -Fixture $fixture -Overrides @{ 11 =$change }))
    $code = Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout 6>$null 3>$null
    Expect ($code -eq 0) "exit $code"
    Expect ($global:CoworkerStubInstallCalls.Count -eq 1) 'an adapter change stopped the install'
}

Check 'snapshot: no adapter facts are fingerprinted and the fingerprint note names no subnets' {
    Expect (-not (Get-Command Get-CoworkerAdapterFacts -ErrorAction SilentlyContinue)) 'adapter facts still defined'
    Expect (-not (Get-Command Get-CoworkerConnectedIPv4Adapters -ErrorAction SilentlyContinue)) 'connected adapter helper still defined'
    foreach ($language in @('en', 'fa')) {
        Expect ([string]$script:CoworkerTextCatalog['guided.fingerprintNote'][$language] -notmatch 'Private') "fingerprint note names Private subnets in $language"
    }
}

Check 'locations drift: incumbent folder becomes a link between review and INSTALL -> exit 1, no installer call' {
    $fixture = New-HappyFixture -Name 'locations-link-drift'
    $script:driftIncumbentRoot = $fixture.Layout.IncumbentAppRoot
    $turnIntoLink = {
        $moved = "$($script:driftIncumbentRoot)-moved"
        Move-Item -LiteralPath $script:driftIncumbentRoot -Destination $moved
        New-Item -ItemType SymbolicLink -Path $script:driftIncumbentRoot -Target $moved | Out-Null
        'INSTALL'
    }
    Set-SessionAnswers -Items (@($script:menuInstall) + (New-ReviewSteps -Fixture $fixture -Overrides @{ 11 =$turnIntoLink }))
    $code = Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout 6>$null 3>$null
    Expect ($code -eq 1) "exit $code"
    Expect ($global:CoworkerStubInstallCalls.Count -eq 0) 'install ran after the incumbent folder became a link'
    Expect ($script:mock.SavedScopes.Count -eq 0) 'scope saved after the incumbent folder became a link'
    Expect ($script:mock.Receipts.Count -eq 0) 'receipt written after the incumbent folder became a link'
}

Check 'locations drift: incumbent .env deleted between review and INSTALL -> exit 1, no installer call' {
    $fixture = New-HappyFixture -Name 'locations-env-drift'
    $script:driftEnvPath = $fixture.EnvPath
    $deleteEnv = {
        Remove-Item -LiteralPath $script:driftEnvPath -Force
        'INSTALL'
    }
    Set-SessionAnswers -Items (@($script:menuInstall) + (New-ReviewSteps -Fixture $fixture -Overrides @{ 11 =$deleteEnv }))
    $code = Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout 6>$null 3>$null
    Expect ($code -eq 1) "exit $code"
    Expect ($global:CoworkerStubInstallCalls.Count -eq 0) 'install ran after the incumbent .env was deleted'
    Expect ($script:mock.SavedScopes.Count -eq 0) 'scope saved after the incumbent .env was deleted'
    Expect ($script:mock.Receipts.Count -eq 0) 'receipt written after the incumbent .env was deleted'
}

Check 'Main database backup: one copy under the lock, before any receipt or scope, to the path the review shows' {
    $fixture = New-HappyFixture -Name 'backup-happy'
    Set-SessionAnswers -Items (@($script:menuInstall) + (New-ReviewSteps -Fixture $fixture))
    $output = & { Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout } *>&1
    $text = $output | Out-String
    $codes = @($output | Where-Object { $_ -is [int] })
    Expect ($codes.Count -eq 1 -and $codes[0] -eq 0) "exit codes: $($codes -join ','); output: $text"
    Expect ($script:mock.BackupCalls.Count -eq 1) "backup calls: $($script:mock.BackupCalls.Count)"
    $call = $script:mock.BackupCalls[0]
    Expect ($call.LockDepth -ge 1) 'backup ran outside the operation lock'
    Expect ($call.Receipts -eq 0 -and $call.SavedScopes -eq 0) 'backup ran after a receipt or scope change'
    Expect ($call.SourcePath -ceq (ConvertTo-CoworkerManagerPath -Path $fixture.MainDatabase)) 'backup source is not the Main database'
    Expect ($call.KeeperPath -ceq (Join-Path $script:mock.Generation.Root $script:ManagerKeeperBinaryName)) 'backup did not run the keeper from the package root'
    Expect ($call.DestinationPath.StartsWith((Get-CoworkerMainBackupFolder), [StringComparison]::OrdinalIgnoreCase)) 'copy is not in the protected backup folder'
    Expect ($call.DestinationPath -match '[\\/]app-\d{8}T\d{6}Z\.db$') "copy name is not app-<UTC stamp>.db: $($call.DestinationPath)"
    Expect ($text.Contains($call.DestinationPath)) 'review does not show the path the backup received'
    Expect ($text.Contains($fixture.StateRoot)) 'preview does not show where the copy goes'
    Expect (Test-Path -LiteralPath $call.DestinationPath -PathType Leaf) 'copy missing after install'
    Expect ($global:CoworkerStubInstallCalls.Count -eq 1) "install calls: $($global:CoworkerStubInstallCalls.Count)"
    Expect ($global:CoworkerStubInstallCalls[0].Parameters.MainSqlitePath -ceq (ConvertTo-CoworkerManagerPath -Path $fixture.MainDatabase)) 'installer did not receive the Main database'
}

Check 'Main database backup: a cancel at INSTALL or a drift before it takes no copy and creates no backup folder' {
    $cancel = New-HappyFixture -Name 'backup-cancel'
    Set-SessionAnswers -Items (@($script:menuInstall) + (New-ReviewSteps -Fixture $cancel -Overrides @{ 11 = 'no' }))
    $cancelCode = Invoke-CoworkerManagerSession -Package $cancel.Package -Layout $cancel.Layout 6>$null 3>$null
    Expect ($cancelCode -eq 0) "cancel exit $cancelCode"
    Expect ($script:mock.BackupCalls.Count -eq 0) 'copy taken after a cancel at INSTALL'
    Expect (-not (Test-Path -LiteralPath (Get-CoworkerMainBackupFolder))) 'backup folder created after a cancel at INSTALL'

    $acl = New-HappyFixture -Name 'backup-acl-drift'
    $aclDrift = { $script:mock.Acl = 'acl-changed-before-backup'; 'INSTALL' }
    Set-SessionAnswers -Items (@($script:menuInstall) + (New-ReviewSteps -Fixture $acl -Overrides @{ 11 = $aclDrift }))
    $aclCode = Invoke-CoworkerManagerSession -Package $acl.Package -Layout $acl.Layout 6>$null 3>$null
    Expect ($aclCode -eq 1) "ACL drift exit $aclCode"
    Expect ($script:mock.BackupCalls.Count -eq 0) 'copy taken after ACL drift'
    Expect (-not (Test-Path -LiteralPath (Get-CoworkerMainBackupFolder))) 'backup folder created after ACL drift'

    $folder = New-HappyFixture -Name 'backup-folder-drift'
    $folderDir = Split-Path -Parent $folder.MainDatabase
    $addFile = { [IO.File]::WriteAllText((Join-Path $folderDir 'added-before-backup.txt'), 'appeared'); 'INSTALL' }
    Set-SessionAnswers -Items (@($script:menuInstall) + (New-ReviewSteps -Fixture $folder -Overrides @{ 11 = $addFile }))
    $folderCode = Invoke-CoworkerManagerSession -Package $folder.Package -Layout $folder.Layout 6>$null 3>$null
    Expect ($folderCode -eq 1) "folder drift exit $folderCode"
    Expect ($script:mock.BackupCalls.Count -eq 0) 'copy taken after the Main folder listing changed'
    Expect (-not (Test-Path -LiteralPath (Get-CoworkerMainBackupFolder))) 'backup folder created after the Main folder listing changed'
}

Check 'Main database backup failure stops the install with exit 1, no receipt, scope or install call, and no partial file' {
    $fixture = New-HappyFixture -Name 'backup-failure'
    $script:mock.BackupFailure = 'copy failed (synthetic)'
    Set-SessionAnswers -Items (@($script:menuInstall) + (New-ReviewSteps -Fixture $fixture))
    $output = & { Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout } *>&1
    $text = $output | Out-String
    $codes = @($output | Where-Object { $_ -is [int] })
    Expect ($codes.Count -eq 1 -and $codes[0] -eq 1) "exit $($codes -join ',')"
    Expect ($text.Contains('copy failed (synthetic)')) 'backup failure not reported'
    Expect ($global:CoworkerStubInstallCalls.Count -eq 0) 'installer called after a failed backup'
    Expect ($script:mock.Receipts.Count -eq 0) 'receipt written after a failed backup'
    Expect ($script:mock.SavedScopes.Count -eq 0) 'scope saved after a failed backup'
    Expect ($script:mock.LockDepth -eq 0) 'lock not released after a failed backup'
    $folder = Get-CoworkerMainBackupFolder
    Expect (@(Get-ChildItem -LiteralPath $folder -Filter '*.partial*' -Force).Count -eq 0) 'partial file left behind'
    Expect (@(Get-ChildItem -LiteralPath $folder -Filter '*.db' -Force).Count -eq 0) 'copy left behind after a failed backup'
}

Check 'Main database backup: short free space refuses before any secret prompt (exit 1)' {
    $fixture = New-HappyFixture -Name 'backup-space'
    $script:mock.FreeBytes = 1
    Set-SessionAnswers -Items (@($script:menuInstall) + (New-ReviewSteps -Fixture $fixture))
    $output = @(Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout 6>&1 3>&1)
    $code = $output[-1]
    Expect ($code -eq 1) "exit $code"
    $required = [math]::Ceiling((Get-CoworkerMainCopyBudgetBytes -DatabasePath $fixture.MainDatabase) / 1MB)
    $refusal = Get-CoworkerText -Key 'backup.noSpace' -Arguments @($script:CoworkerProtectedStateRoot, $required) -Language 'fa'
    Expect (($output | Out-String -Width 4096).Contains($refusal)) 'space refusal is not in the session language'
    $keyPrompt = Get-CoworkerText -Key 'secret.keyPrompt' -Language 'fa'
    Expect (@($script:mock.Prompts | Where-Object { $_ -ceq $keyPrompt }).Count -eq 0) 'management key asked before the space check'
    Expect ($script:mock.BackupCalls.Count -eq 0 -and $global:CoworkerStubInstallCalls.Count -eq 0) 'change after short free space'
}

Check 'Main database backup: an empty copy is refused in the session language (exit 1)' {
    $fixture = New-HappyFixture -Name 'backup-empty'
    $script:mock.BackupWritesEmpty = $true
    Set-SessionAnswers -Items (@($script:menuInstall) + (New-ReviewSteps -Fixture $fixture))
    $output = @(Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout 6>&1 3>&1)
    $code = $output[-1]
    Expect ($code -eq 1) "exit $code"
    $refusal = Get-CoworkerText -Key 'backup.empty' -Arguments @($script:mock.BackupCalls[0].DestinationPath) -Language 'fa'
    Expect (($output | Out-String -Width 4096).Contains($refusal)) 'empty-copy refusal is not in the session language'
    Expect ($global:CoworkerStubInstallCalls.Count -eq 0) 'install ran without a copy'
}

Check 'Main database backup: WAL and SHM files the copy leaves beside the Main database do not stop the install' {
    $fixture = New-HappyFixture -Name 'backup-sidecars'
    $script:mock.BackupWritesSidecars = $true
    Set-SessionAnswers -Items (@($script:menuInstall) + (New-ReviewSteps -Fixture $fixture))
    $code = Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout 6>$null 3>$null
    Expect ($code -eq 0) "exit $code"
    Expect ($global:CoworkerStubInstallCalls.Count -eq 1) 'install did not run after the copy left sidecars'
}

Check 'Main database backup: an install failure after a good copy exits 2 and keeps the copy' {
    $fixture = New-HappyFixture -Name 'backup-install-failure'
    $global:CoworkerStubInstallFailure = 'install script stopped (synthetic)'
    Set-SessionAnswers -Items (@($script:menuInstall) + (New-ReviewSteps -Fixture $fixture))
    $code = Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout 6>$null 3>$null
    Expect ($code -eq 2) "exit $code"
    Expect ($script:mock.BackupCalls.Count -eq 1) 'copy not taken before the install failure'
    Expect (Test-Path -LiteralPath $script:mock.BackupCalls[0].DestinationPath -PathType Leaf) 'copy removed after the install failure'
}

Check 'Main database backup: an abandoned partial copy is swept and an older copy is kept' {
    $fixture = New-HappyFixture -Name 'backup-sweep'
    $folder = Get-CoworkerMainBackupFolder
    # The first copy creates the folder: on Windows a folder with inherited rules is refused.
    Invoke-CoworkerMainBackup -Generation $script:mock.Generation -MainDatabasePath $fixture.MainDatabase `
        -BackupPath (Join-Path $folder 'app-20260101T000000Z.db') 6>$null
    [IO.File]::WriteAllText((Join-Path $folder 'app-20260101T000000Z.db'), 'older copy')
    [IO.File]::WriteAllText((Join-Path $folder 'app-20260101T000000Z.db.partial'), 'abandoned')
    $destination = Join-Path $folder 'app-20260102T000000Z.db'
    Invoke-CoworkerMainBackup -Generation $script:mock.Generation -MainDatabasePath $fixture.MainDatabase -BackupPath $destination 6>$null
    Expect (-not (Test-Path -LiteralPath (Join-Path $folder 'app-20260101T000000Z.db.partial'))) 'abandoned partial kept'
    Expect ((Get-Content -LiteralPath (Join-Path $folder 'app-20260101T000000Z.db') -Raw) -ceq 'older copy') 'older copy changed'
    Expect (Test-Path -LiteralPath $destination -PathType Leaf) 'new copy missing'
}

Check 'Main database backup: the real command passes source then destination, and a non-zero keeper exit reports its output' {
    $stubRoot = Join-Path $tempRoot 'backup-command'
    New-Item -ItemType Directory -Path $stubRoot | Out-Null
    $argsFile = Join-Path $stubRoot 'args.txt'
    $okStub = Join-Path $stubRoot 'keeper-ok.ps1'
    [IO.File]::WriteAllText($okStub, @'
param([Parameter(ValueFromRemainingArguments = $true)] [string[]] $Rest)
Set-Content -LiteralPath $env:COWORKER_TEST_BACKUP_ARGS -Value ($Rest -join "`n") -Encoding utf8
exit 0
'@)
    $failStub = Join-Path $stubRoot 'keeper-fail.ps1'
    [IO.File]::WriteAllText($failStub, "Write-Output 'database is locked'`nexit 1")
    $source = Join-Path $stubRoot 'app.db'
    $destination = Join-Path $stubRoot 'copy.db'
    $env:COWORKER_TEST_BACKUP_ARGS = $argsFile
    try {
        & $script:realKeeperBackupCommand -KeeperPath $okStub -SourcePath $source -DestinationPath $destination
        $received = @(Get-Content -LiteralPath $argsFile)
        Expect ($received.Count -eq 4 -and $received[0] -ceq '--backup-database' -and $received[1] -ceq $source -and
            $received[2] -ceq '--backup-output' -and $received[3] -ceq $destination) "argument order: $($received -join ' | ')"
        Expect-Throw -Body { & $script:realKeeperBackupCommand -KeeperPath $failStub -SourcePath $source -DestinationPath $destination } -Pattern 'database is locked'
    }
    finally { Remove-Item Env:COWORKER_TEST_BACKUP_ARGS -ErrorAction SilentlyContinue }
}

Check 'Main database backup: the keeper defines both flags the controller passes' {
    $keeperMain = Get-Content -LiteralPath (Join-Path $windowsDir '../../../cmd/server/main.go') -Raw
    Expect ($keeperMain.Contains('flag.String("backup-database"') -and $keeperMain.Contains('flag.String("backup-output"')) 'keeper does not define both flags'
    $controller = Get-Content -LiteralPath (Join-Path $windowsDir 'Manage-CoworkerKeeper.ps1') -Raw
    Expect ($controller.Contains("'--backup-database'") -and $controller.Contains("'--backup-output'")) 'controller does not pass both flags'
}

Check 'Main database backup: new copy texts exist in both languages with matching placeholders, and removed keys are gone' {
    foreach ($key in @('guided.windowQ', 'guided.backup', 'review.db', 'backup.started', 'backup.saved', 'backup.failed', 'backup.empty', 'backup.noSpace', 'loc.warn.freeSpace')) {
        Expect ($script:CoworkerTextCatalog.ContainsKey($key)) "catalog has no $key"
        Expect ([string]$script:CoworkerTextCatalog[$key]['en'] -ne '') "$key has no English text"
        Expect ([regex]::IsMatch([string]$script:CoworkerTextCatalog[$key]['fa'], '[\u0600-\u06FF]')) "$key has no Persian text"
        $placeholders = { param($language) @([regex]::Matches([string]$script:CoworkerTextCatalog[$key][$language], '\{\d\}') | ForEach-Object Value | Sort-Object -Unique) -join ',' }
        Expect ((& $placeholders 'en') -ceq (& $placeholders 'fa')) "$key placeholders differ between English and Persian"
    }
    foreach ($removed in @('guided.backupIntro', 'guided.mainBackupPrompt', 'guided.mainBackupQ', 'guided.creditPrompt', 'guided.creditMissing', 'guided.creditQ')) {
        Expect (-not $script:CoworkerTextCatalog.ContainsKey($removed)) "removed key $removed is still in the catalog"
    }
}

Check 'malformed scope answers re-ask and a valid one is accepted' {
    $fixture = New-HappyFixture -Name 'malformed-scope'
    $steps = New-ReviewSteps -Fixture $fixture
    $items = @($steps[0..3]) + @('Any', '0.0.0.0/0', '8.8.8.8', '192.168.10.0/24,8.8.8.8') + @($steps[4..11])
    Set-SessionAnswers -Items (@($script:menuInstall) + $items)
    $code = Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout 6>$null 3>$null
    Expect ($code -eq 0) "exit $code"
    Expect ($script:mock.SavedScopes.Count -eq 1 -and $script:mock.SavedScopes[0] -ceq '192.168.10.20') 'valid scope not used'
}

Check 'pricing rejection blocks the install before the final confirmation' {
    $fixture = New-HappyFixture -Name 'bad-pricing'
    $script:mock.PricingJson = (@{ revision = 'sha256:' + ('a' * 64); items = @(@{ provider = ''; model = 'low'; status = 'bogus'; allowed = $true; rule_id = $null }) } | ConvertTo-Json -Depth 8 -Compress)
    Set-SessionAnswers -Items (@($script:menuInstall) + (New-ReviewSteps -Fixture $fixture))
    $code = Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout 6>$null 3>$null
    Expect ($code -eq 1) "exit $code"
    Expect ($global:CoworkerStubInstallCalls.Count -eq 0) 'install ran after a rejected pricing answer'
}

Check 'foreign wide firewall rules only warn: the install proceeds and names at most three of them' {
    $fixture = New-HappyFixture -Name 'exposed'
    $script:mock.ExposureHits = New-ExposureHits -Count 90
    $rulesBefore = @($script:mock.FirewallRules)
    Set-SessionAnswers -Items (@($script:menuInstall) + (New-ReviewSteps -Fixture $fixture))
    $output = & { Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout } *>&1
    $text = $output | Out-String
    $codes = @($output | Where-Object { $_ -is [int] })
    Expect ($codes.Count -eq 1 -and $codes[0] -eq 0) "exit $($codes -join ','); output: $text"
    Expect ($global:CoworkerStubInstallCalls.Count -eq 1) "install calls: $($global:CoworkerStubInstallCalls.Count)"
    Expect ($text.Contains('90 other inbound Allow rule(s)')) 'warning does not give the count'
    Expect ($text.Contains('and 87 more')) 'warning does not give the remainder'
    $named = @(1..90 | Where-Object { $text -match "Foreign rule $_\b" })
    Expect ($named.Count -ge 1 -and $named.Count -le 3) "warning names $($named.Count) rules"
    Expect ($script:mock.FirewallWrites.Count -eq 0 -and @($script:mock.FirewallRules).Count -eq $rulesBefore.Count) 'the controller changed a firewall rule'
}

Check 'a same-named rule that is not the own inbound TCP Allow rule stops the guided install before any change' {
    foreach ($namesake in @(@{ Protocol = 'UDP' }, @{ LocalPort = '8319-8320' }, @{ Direction = 'Outbound' }, @{ Action = 'Block' })) {
        $label = ($namesake.Keys | ForEach-Object { "$_=$($namesake[$_])" }) -join ','
        $fixture = New-HappyFixture -Name ('namesake-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        $script:mock.FirewallRules = @(New-FirewallRuleFixture @namesake)
        Set-SessionAnswers -Items (@($script:menuInstall) + (New-ReviewSteps -Fixture $fixture))
        $code = Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout 6>$null 3>$null
        Expect ($code -eq 1) "$label exit $code"
        Expect ($global:CoworkerStubInstallCalls.Count -eq 0) "$label install ran"
        Expect ($script:mock.SavedScopes.Count -eq 0 -and $script:mock.Receipts.Count -eq 0) "$label change recorded"
        Expect ($script:mock.FirewallWrites.Count -eq 0) "$label firewall changed"
    }
}

Check 'verify: ExposureClear checks only the own rule; foreign exposure prints a warning, not a FAIL' {
    $script:CoworkerActiveLanguage = 'en'
    $fixture = New-HappyFixture -Name 'verify-exposure'
    Set-InstalledFixture -Fixture $fixture -Running
    $script:mock.Scope = ConvertTo-CoworkerNetworkScope -Text '192.168.10.20'
    $script:mock.ExposureHits = New-ExposureHits -Count 5
    $run = { & { Invoke-CoworkerVerificationRun -Package $fixture.Package -Generation $script:mock.Generation -Layout $fixture.Layout -Model 'low' } *>&1 }
    $output = & $run
    $result = @($output | Where-Object { $_ -is [pscustomobject] -and $_.PSObject.Properties.Name -contains 'ExposureClear' })[0]
    $text = $output | Out-String
    Expect ($result.ExposureClear -and $result.Passed) "correct own rule with foreign exposure: clear=$($result.ExposureClear) passed=$($result.Passed)"
    Expect ($text.Contains('5 other inbound Allow rule(s)')) 'foreign exposure not reported'
    Expect (-not $text.Contains((Get-CoworkerText -Key 'verify.exposureFail' -Language 'en'))) 'foreign exposure printed as FAIL'

    foreach ($case in @(
            @{ Label = 'missing'; Rules = @() },
            @{ Label = 'Any scope'; Rules = @(New-FirewallRuleFixture -RemoteAddress @('Any')) },
            @{ Label = 'wider profile'; Rules = @(New-FirewallRuleFixture -Profile 'Private, Public') })) {
        $script:mock.FirewallRules = $case.Rules
        $result = @(& $run | Where-Object { $_ -is [pscustomobject] -and $_.PSObject.Properties.Name -contains 'ExposureClear' })[0]
        Expect (-not $result.ExposureClear -and -not $result.Passed) "$($case.Label): clear=$($result.ExposureClear)"
    }
}

Check 'catalog: the foreign-rule warning is bilingual and the blocking exposure messages are gone' {
    $entry = $script:CoworkerTextCatalog['guided.exposureWarn']
    Expect ($null -ne $entry -and [string]$entry['en'] -match '\{0\}' -and [string]$entry['fa'] -match '\{0\}') 'guided.exposureWarn missing or has no summary placeholder'
    Expect ([regex]::IsMatch([string]$entry['fa'], '[\u0600-\u06FF]')) 'guided.exposureWarn has no Persian text'
    foreach ($retired in @('guided.exposure', 'drift.exposure', 'adopt.foreign')) {
        Expect (-not $script:CoworkerTextCatalog.ContainsKey($retired)) "$retired still in the catalog"
    }
}

Check 'own rule action: Create, Keep, Repair and RefuseNamesake' {
    $scope = '192.168.10.20'
    Expect ((Get-CoworkerOwnedFirewallRuleAction -Rule $null -Port 8319 -Scope $scope) -ceq 'Create') 'missing rule'
    Expect ((Get-CoworkerOwnedFirewallRuleAction -Rule (New-FirewallRuleFixture) -Port 8319 -Scope $scope) -ceq 'Keep') 'correct rule'
    foreach ($drift in @(
            @{ RemoteAddress = @('192.168.10.30') }, @{ RemoteAddress = @('Any') }, @{ Profile = 'Private' }, @{ Profile = 'Private, Public' },
            @{ Enabled = 'False' }, @{ LocalAddress = @('192.168.10.5') }, @{ RemotePort = '50000' })) {
        $label = ($drift.Keys | ForEach-Object { "$_=$($drift[$_])" }) -join ','
        Expect ((Get-CoworkerOwnedFirewallRuleAction -Rule (New-FirewallRuleFixture @drift) -Port 8319 -Scope $scope) -ceq 'Repair') "$label not repaired"
    }
    foreach ($namesake in @(@{ Protocol = 'UDP' }, @{ LocalPort = '8319-8320' }, @{ Direction = 'Outbound' }, @{ Action = 'Block' })) {
        $label = ($namesake.Keys | ForEach-Object { "$_=$($namesake[$_])" }) -join ','
        Expect ((Get-CoworkerOwnedFirewallRuleAction -Rule (New-FirewallRuleFixture @namesake) -Port 8319 -Scope $scope) -ceq 'RefuseNamesake') "$label not refused"
    }
}

Check 'own rule identity: a drifted own rule is still ours; a foreign name or a Block rule is not' {
    Expect (Test-CoworkerFirewallRuleIdentity -Rule (New-FirewallRuleFixture -Enabled 'False' -Profile 'Public' -RemoteAddress @('Any') -LocalAddress @('10.0.0.1')) -Port 8319) 'drifted own rule'
    Expect (Test-CoworkerFirewallRuleIdentity -Rule (New-FirewallRuleFixture -Protocol '6') -Port 8319) 'numeric TCP'
    Expect (-not (Test-CoworkerFirewallRuleIdentity -Rule (New-FirewallRuleFixture -Name 'Other-TCP8319') -Port 8319)) 'foreign name'
    Expect (-not (Test-CoworkerFirewallRuleIdentity -Rule (New-FirewallRuleFixture -Name 'cpausagekeepercoworker-tcp8319') -Port 8319)) 'case-folded name'
    Expect (-not (Test-CoworkerFirewallRuleIdentity -Rule (New-FirewallRuleFixture -Action 'Block') -Port 8319)) 'Block rule'
    Expect (-not (Test-CoworkerFirewallRuleIdentity -Rule (New-FirewallRuleFixture -Protocol 'Any') -Port 8319)) 'Any protocol'
}

Check 'own rule correctness: exact Domain and Private allow for the scope with no stale filters' {
    Expect (Test-CoworkerOwnedFirewallRuleCorrect -Rule (New-FirewallRuleFixture) -Port 8319 -Scope '192.168.10.20') 'correct rule'
    Expect (-not (Test-CoworkerOwnedFirewallRuleCorrect -Rule (New-FirewallRuleFixture -Profile 'Private') -Port 8319 -Scope '192.168.10.20')) 'Private-only rule is correct'
    Expect (-not (Test-CoworkerOwnedFirewallRuleCorrect -Rule (New-FirewallRuleFixture -Profile 'Private, Public') -Port 8319 -Scope '192.168.10.20')) 'Private and Public rule is correct'
    Expect (-not (Test-CoworkerOwnedFirewallRuleCorrect -Rule (New-FirewallRuleFixture -RemoteAddress @('192.168.10.0/24')) -Port 8319 -Scope '192.168.10.20')) 'wider scope'
    Expect (-not (Test-CoworkerOwnedFirewallRuleCorrect -Rule (New-FirewallRuleFixture -LocalAddress @('192.168.10.5')) -Port 8319 -Scope '192.168.10.20')) 'local address'
}

Check 'name availability: only a broken namesake refuses' {
    $script:mock.FirewallRules = @()
    Assert-CoworkerFirewallRuleNameAvailable -Port 8319 -Scope '192.168.10.20'
    $script:mock.FirewallRules = @(New-FirewallRuleFixture -Enabled 'False' -Profile 'Public')
    Assert-CoworkerFirewallRuleNameAvailable -Port 8319 -Scope '192.168.10.20'
    $script:mock.FirewallRules = @(New-FirewallRuleFixture -Protocol 'UDP')
    Expect-Throw { Assert-CoworkerFirewallRuleNameAvailable -Port 8319 -Scope '192.168.10.20' } 'not this installer'
}

Check 'ensure: a missing own rule is created even while foreign wide rules already cover the port' {
    Reset-Mocks
    $script:mock.FirewallRules = @(New-FirewallRuleFixture -Name 'Foreign-Wide' -Profile 'Any' -LocalPort 'Any' -RemoteAddress @('Any'))
    $ledger = @{}
    $transaction = @{}
    $action = Invoke-CoworkerOwnedFirewallRuleEnsure -Port 8319 -Scope '192.168.10.20' -Ledger $ledger -TransactionState $transaction 6>$null
    Expect ($action -ceq 'Create') "action $action"
    Expect ((@($script:mock.FirewallWrites) -join ',') -ceq 'new:CPAUsageKeeperCoworker-TCP8319') "writes: $(@($script:mock.FirewallWrites) -join ',')"
    $own = @(Get-NetFirewallRule -Name 'CPAUsageKeeperCoworker-TCP8319')
    Expect ($own.Count -eq 1 -and (Test-CoworkerOwnedFirewallRuleCorrect -Rule $own[0] -Port 8319 -Scope '192.168.10.20')) 'created rule is not correct'
    Expect ($transaction['FwAction'] -ceq 'created' -and $null -ne $ledger['CreatedRule']) 'creation not recorded'
    Expect ((@(Get-NetFirewallRule -Name 'Foreign-Wide'))[0].Profile -ceq 'Any') 'foreign rule changed'
    Undo-CoworkerOwnedFirewallRuleEnsure -Ledger $ledger 6>$null
    Expect (@(Get-NetFirewallRule -Name 'CPAUsageKeeperCoworker-TCP8319' -ErrorAction SilentlyContinue).Count -eq 0) 'undo left the created rule'
}

Check 'ensure: a drifted own rule is repaired in place and restored by undo; a correct one is kept; a namesake throws' {
    Reset-Mocks
    $script:mock.FirewallRules = @(New-FirewallRuleFixture -Enabled 'False' -Profile 'Domain, Private' -RemoteAddress @('Any'))
    $ledger = @{}
    $action = Invoke-CoworkerOwnedFirewallRuleEnsure -Port 8319 -Scope '192.168.10.20' -Ledger $ledger 6>$null
    Expect ($action -ceq 'Repair') "action $action"
    $own = (@(Get-NetFirewallRule -Name 'CPAUsageKeeperCoworker-TCP8319'))[0]
    Expect (Test-CoworkerOwnedFirewallRuleCorrect -Rule $own -Port 8319 -Scope '192.168.10.20') 'repaired rule is not correct'
    Expect ($null -ne $ledger['Snapshot'] -and $ledger['Snapshot'].Profile -ceq 'Domain, Private') 'snapshot not recorded'
    Undo-CoworkerOwnedFirewallRuleEnsure -Ledger $ledger 6>$null
    $own = (@(Get-NetFirewallRule -Name 'CPAUsageKeeperCoworker-TCP8319'))[0]
    Expect ($own.Profile -ceq 'Domain, Private' -and $own.Enabled -ceq 'False') 'undo did not restore the drifted shape'

    Reset-Mocks
    $script:mock.FirewallRules = @(New-FirewallRuleFixture)
    Expect ((Invoke-CoworkerOwnedFirewallRuleEnsure -Port 8319 -Scope '192.168.10.20' -Ledger @{} 6>$null) -ceq 'Keep') 'correct rule not kept'
    Expect ($script:mock.FirewallWrites.Count -eq 0) 'kept rule was written'

    $script:mock.FirewallRules = @(New-FirewallRuleFixture -Action 'Block')
    Expect-Throw { Invoke-CoworkerOwnedFirewallRuleEnsure -Port 8319 -Scope '192.168.10.20' -Ledger @{} 6>$null } 'not this installer'
    Expect ($script:mock.FirewallWrites.Count -eq 0) 'namesake was written'
}

Check 'ensure: a Private-only own rule is repaired to Domain and Private, and undo restores Private' {
    Reset-Mocks
    $script:mock.FirewallRules = @(New-FirewallRuleFixture -Profile 'Private')
    $ledger = @{}
    $action = Invoke-CoworkerOwnedFirewallRuleEnsure -Port 8319 -Scope '192.168.10.20' -Ledger $ledger 6>$null
    Expect ($action -ceq 'Repair') "action $action"
    $own = (@(Get-NetFirewallRule -Name 'CPAUsageKeeperCoworker-TCP8319'))[0]
    Expect (Test-CoworkerOwnedFirewallRuleCorrect -Rule $own -Port 8319 -Scope '192.168.10.20') 'repaired rule is not Domain and Private'
    Undo-CoworkerOwnedFirewallRuleEnsure -Ledger $ledger 6>$null
    $own = (@(Get-NetFirewallRule -Name 'CPAUsageKeeperCoworker-TCP8319'))[0]
    Expect ("$($own.Profile)" -ceq 'Private') "undo left profile '$($own.Profile)'"
}

Check 'ensure: a Public-only network stops neither create, keep nor repair' {
    Reset-Mocks
    $script:mock.Profiles = @([pscustomobject]@{ InterfaceIndex = 1; NetworkCategory = 'Public' })
    $script:mock.FirewallRules = @()
    Expect ((Invoke-CoworkerOwnedFirewallRuleEnsure -Port 8319 -Scope '192.168.10.20' -Ledger @{} 6>$null) -ceq 'Create') 'create was stopped by coverage'
    Expect ((Invoke-CoworkerOwnedFirewallRuleEnsure -Port 8319 -Scope '192.168.10.20' -Ledger @{} 6>$null) -ceq 'Keep') 'keep was stopped by coverage'
    $script:mock.FirewallRules = @(New-FirewallRuleFixture -Enabled 'False')
    Expect ((Invoke-CoworkerOwnedFirewallRuleEnsure -Port 8319 -Scope '192.168.10.20' -Ledger @{} 6>$null) -ceq 'Repair') 'repair was stopped by coverage'
}

Check 'coverage: a domain-only network is covered by the Domain and Private rule' {
    Reset-Mocks
    $script:mock.Profiles = @([pscustomobject]@{ InterfaceIndex = 1; NetworkCategory = 'DomainAuthenticated' })
    $script:mock.FirewallRules = @(New-FirewallRuleFixture)
    Expect (Test-CoworkerPortCovered -Port 8319 -RemoteScope '192.168.10.20') 'domain-only network not covered'
}

Check 'coverage: a failed firewall query is never coverage, while a correct allow rule with no block rules is' {
    Reset-Mocks
    $script:mock.FirewallRules = @(New-FirewallRuleFixture)
    Expect (Test-CoworkerPortCovered -Port 8319 -RemoteScope '192.168.10.20') 'correct allow rule with no block rules not covered'
    foreach ($failingAction in @('Allow', 'Block')) {
        $script:mock.FirewallQueryFailure = $failingAction
        Expect (-not (Test-CoworkerPortCovered -Port 8319 -RemoteScope '192.168.10.20')) "$failingAction query failure counted as coverage"
    }
}

Check 'firewall wording: the guided texts name the Domain and Private profiles in both languages' {
    foreach ($key in @('guided.open', 'guided.scopeQ', 'adopt.summary', 'adopt.notOwned')) {
        foreach ($language in @('en', 'fa')) {
            Expect ([string]$script:CoworkerTextCatalog[$key][$language] -match 'Domain') "$key $language does not name Domain"
        }
    }
}

Check 'exposure: a drifted own rule is ours, never reported as a foreign rule' {
    Reset-Mocks
    # The guided suite replaces Get-CoworkerForeignExposure with a mock, so load the real one from source.
    $common = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $windowsDir 'CoworkerKeeper.Common.ps1'), [ref]$null, [ref]$null)
    $realFunction = $common.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq 'Get-CoworkerForeignExposure' }, $true)
    Expect ($null -ne $realFunction) 'Get-CoworkerForeignExposure not found in Common'
    $realSource = $realFunction.Extent.Text -replace '^function Get-CoworkerForeignExposure', 'function Get-RealForeignExposure'
    . ([scriptblock]::Create($realSource))
    $script:mock.FirewallRules = @(
        (New-FirewallRuleFixture -Profile 'Domain, Private' -RemoteAddress @('Any')),
        (New-FirewallRuleFixture -Name 'Foreign-Wide' -Profile 'Any' -LocalPort 'Any' -RemoteAddress @('Any')))
    function Get-NetFirewallRule { [CmdletBinding()] param([string] $Name, [string] $PolicyStore, [string] $Direction, [string] $Action, [string] $Enabled) @($script:mock.FirewallRules) }
    $savedAppRoot = $script:CoworkerAppRoot
    $script:CoworkerAppRoot = Join-Path ([IO.Path]::GetTempPath()) 'coworker-exposure-test'
    try { $result = Get-RealForeignExposure -Port 8319 -AllowedRemoteAddress '192.168.10.20' }
    finally { $script:CoworkerAppRoot = $savedAppRoot }
    Remove-Item Function:\Get-NetFirewallRule
    Expect (@($result.Hits).Count -eq 1 -and $result.Hits[0].Name -ceq 'Foreign-Wide') "hits: $((@($result.Hits) | ForEach-Object Name) -join ',')"
}

Check 'coverage: package-bound and owner-bound rules neither cover nor block the port' {
    Reset-Mocks
    $wide = @{ Name = 'Wide'; Profile = 'Any'; LocalPort = 'Any'; RemoteAddress = @('Any') }
    $script:mock.FirewallRules = @(New-FirewallRuleFixture @wide -Package 'S-1-15-2-1-2-3')
    Expect (-not (Test-CoworkerPortCovered -Port 8319 -RemoteScope '192.168.10.20')) 'package rule counted as coverage'
    $script:mock.FirewallRules = @(New-FirewallRuleFixture @wide -Owner 'S-1-5-18')
    Expect (-not (Test-CoworkerPortCovered -Port 8319 -RemoteScope '192.168.10.20')) 'owner rule counted as coverage'
    foreach ($unbound in @('Any', '')) {
        $script:mock.FirewallRules = @(New-FirewallRuleFixture @wide -Package $unbound)
        Expect (Test-CoworkerPortCovered -Port 8319 -RemoteScope '192.168.10.20') "Package '$unbound' not evaluated"
    }
    $script:mock.FirewallRules = @((New-FirewallRuleFixture), (New-FirewallRuleFixture -Name 'AppBlock' -Action 'Block' -RemoteAddress @('Any') -Package 'S-1-15-2-9'))
    Expect (Test-CoworkerPortCovered -Port 8319 -RemoteScope '192.168.10.20') 'package-bound block voided coverage'
    $script:mock.FirewallRules = @((New-FirewallRuleFixture), (New-FirewallRuleFixture -Name 'UserBlock' -Action 'Block' -RemoteAddress @('Any') -Owner 'S-1-5-21-1-2-3-1001'))
    Expect (Test-CoworkerPortCovered -Port 8319 -RemoteScope '192.168.10.20') 'owner-bound block voided coverage'
}

Check 'install failure after the change started returns 2, sanitized, and never prints the canaries' {
    $fixture = New-HappyFixture -Name 'install-fails'
    $global:CoworkerStubInstallFailure = 'install step failed near CANARY-MGMT-7f3a'
    $global:CoworkerStubInstallNoise = 'native output CANARY-LOGIN-9c1e leaked'
    Set-SessionAnswers -Items (@($script:menuInstall) + (New-ReviewSteps -Fixture $fixture))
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
    Set-SessionAnswers -Items (@($script:menuInstall) + (New-ReviewSteps -Fixture $fixture))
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
    Set-SessionAnswers -Items (@($script:menuInstall) + (New-ReviewSteps -Fixture $fixture))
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
    Set-Answers -Items (@($steps[0], $steps[1], 'c'))
    $code = Invoke-CoworkerGuidedInstall -Package $fixture.Package -Generation $script:mock.Generation -Layout $fixture.Layout 6>$null 3>$null
    Expect ($code -eq 0) "exit $code"
    Expect ($global:CoworkerStubInstallCalls.Count -eq 0 -and $script:mock.Receipts.Count -eq 0) 'change after declined retained consent'
}

Check 'retained data: consent names the retained files, then the install completes and regenerates settings' {
    $fixture = New-HappyFixture -Name 'retained-consent'
    New-Item -ItemType Directory -Path $fixture.Layout.ConfigRoot -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $fixture.Layout.ConfigRoot 'old-settings.env'), 'OLD=1')
    $steps = New-ReviewSteps -Fixture $fixture
    Set-SessionAnswers -Items (@($script:menuInstall, $steps[0], $steps[1], 'yes') + @($steps[2..11]))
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
    $steps = New-ReviewSteps -Fixture $fixture -Overrides @{ 11 ={ [IO.File]::WriteAllText((Join-Path $fixture.Layout.ConfigRoot 'late.env'), 'LATE=1'); 'INSTALL' } }
    Set-SessionAnswers -Items (@($script:menuInstall, $steps[0], $steps[1], 'yes') + @($steps[2..11]))
    $code = Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout 6>$null 3>$null
    Expect ($code -eq 1) "exit $code"
    Expect ($global:CoworkerStubInstallCalls.Count -eq 0) 'install ran after retained data changed'
}

Check 'login password entered twice: mismatch re-asks both entries; the confirmed value is the one installed' {
    $fixture = New-HappyFixture -Name 'password-retype'
    $steps = New-ReviewSteps -Fixture $fixture
    $items = @($steps[0..8]) + @('CANARY-LOGIN-9c1e', 'typo-not-same', 'CANARY-LOGIN-9c1e', 'CANARY-LOGIN-9c1e') + @($steps[11])
    Set-SessionAnswers -Items (@($script:menuInstall) + $items)
    $code = Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout 6>$null 3>$null
    Expect ($code -eq 0) "exit $code"
    $plain = [System.Net.NetworkCredential]::new('', $global:CoworkerStubInstallCalls[0].Parameters.LoginPassword).Password
    Expect ($plain -ceq 'CANARY-LOGIN-9c1e') 'installed password is not the confirmed one'
    Expect (@($script:mock.Prompts | Where-Object { $_ -eq (Get-CoworkerText -Key 'secret.loginConfirm') }).Count -eq 2) 'confirmation not asked again'
}

Check 'login password that never matches three times cancels with 0 and installs nothing' {
    $fixture = New-HappyFixture -Name 'password-never'
    $steps = New-ReviewSteps -Fixture $fixture
    $items = @($steps[0..8]) + @('a1', 'a2', 'b1', 'b2', 'c1', 'c2')
    Set-SessionAnswers -Items (@($script:menuInstall) + $items)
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

Check 'owned-rule predicate: exact name, Inbound, Allow, enabled, Domain and Private or Private profile, TCP or 6, single exact port' {
    $ok = New-FirewallRuleFixture
    Expect (Test-CoworkerFirewallRuleOwned -Rule $ok -Port 8319) 'exact owned rule refused'
    Expect (Test-CoworkerFirewallRuleOwned -Rule (New-FirewallRuleFixture -Profile 'Private') -Port 8319) 'Private-only owned rule refused'
    Expect (-not (Test-CoworkerFirewallRuleOwned -Rule (New-FirewallRuleFixture -Profile 'Domain') -Port 8319)) 'Domain-only owned'
    Expect (-not (Test-CoworkerFirewallRuleOwned -Rule (New-FirewallRuleFixture -Profile 'Private, Public') -Port 8319)) 'Private and Public owned'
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

Check 'effective policy: a multi-range scope is covered only when every range is allowed and none is blocked' {
    $script:mock.Profiles = @([pscustomobject]@{ InterfaceIndex = 1; NetworkCategory = 'Private' })
    $two = '192.168.2.0/24,192.168.22.0/24'
    $script:mock.FirewallRules = @(New-FirewallRuleFixture -RemoteAddress @('192.168.2.0/255.255.255.0', '192.168.22.0/255.255.255.0'))
    Expect (Test-CoworkerPortCovered -Port 8319 -RemoteScope $two) 'mask-form two-range rule did not cover'
    $script:mock.FirewallRules = @(New-FirewallRuleFixture -RemoteAddress @('192.168.2.0/24'))
    Expect (-not (Test-CoworkerPortCovered -Port 8319 -RemoteScope $two)) 'one-range rule covered two ranges'
    $script:mock.FirewallRules = @((New-FirewallRuleFixture -RemoteAddress @('192.168.2.0/24', '192.168.22.0/24')), (New-FirewallRuleFixture -Name 'Foreign-Block' -Action 'Block' -RemoteAddress @('192.168.22.128/25')))
    Expect (-not (Test-CoworkerPortCovered -Port 8319 -RemoteScope $two)) 'block on the second range did not void coverage'
}

Check 'adoption: owned rule with several private tokens is adopted; public or Any tokens are refused' {
    $snapshot = { param($tokens) [pscustomobject]@{ Owned = $true; RemoteAddress = $tokens } }
    $ok = Get-CoworkerAdoptionCandidate -Snapshot (& $snapshot @('192.168.22.0/24', '192.168.2.0/24')) -PortCovered $true
    Expect ($ok.Ok -and $ok.Scope.Canonical -ceq '192.168.2.0/24,192.168.22.0/24') 'multi-token private rule not adopted'
    Expect (-not (Get-CoworkerAdoptionCandidate -Snapshot (& $snapshot @('192.168.2.0/24', '8.8.8.8')) -PortCovered $true).Ok) 'public token adopted'
    Expect (-not (Get-CoworkerAdoptionCandidate -Snapshot (& $snapshot @('Any')) -PortCovered $true).Ok) 'Any adopted'
}

Check 'adoption refused when effective policy does not cover the scope; foreign exposure does not block it' {
    $fixture = New-HappyFixture -Name 'adopt-refused'
    Set-InstalledFixture -Fixture $fixture -Running
    $script:mock.FirewallRules = @(New-FirewallRuleFixture)
    $script:mock.Profiles = @()
    $uncovered = Get-CoworkerManagerStatus -Layout $fixture.Layout -Generation $script:mock.Generation
    Expect (-not $uncovered.AdoptionCandidate.Ok -and $uncovered.AdoptionCandidate.ReasonKey -ceq 'adopt.notCovered') "reason $($uncovered.AdoptionCandidate.ReasonKey)"
    $script:mock.Profiles = @([pscustomobject]@{ InterfaceIndex = 1; NetworkCategory = 'Private' })
    $script:mock.ExposureHits = New-ExposureHits -Count 3
    $exposed = Get-CoworkerManagerStatus -Layout $fixture.Layout -Generation $script:mock.Generation
    Expect ($exposed.AdoptionCandidate.Ok -and $exposed.AdoptionCandidate.Scope.Canonical -ceq '192.168.10.20') "candidate refused while foreign rules exist: $($exposed.AdoptionCandidate.ReasonKey)"
    Expect (-not $script:CoworkerTextCatalog.ContainsKey('adopt.foreign')) 'adopt.foreign still in the catalog'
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

# Session loop helpers. Operations are menu extensions whose Invoke block returns a scripted code.
function Register-SessionOperation {
    param([string] $Id, [scriptblock] $Invoke, [scriptblock] $IsAvailable = { $true })
    Register-CoworkerMenuExtension -Id $Id -Label $Id -IsAvailable $IsAvailable -Invoke $Invoke
}

function Get-SingleSessionCode {
    param([object[]] $Output)
    $codes = @($Output | Where-Object { $_ -is [int] })
    if ($codes.Count -ne 1) { throw "expected exactly one int from the session, got $($codes.Count): $($codes -join ',')" }
    return [int]$codes[0]
}

# Runs one session whose operations return the given codes in order, then Exit. Returns the session code.
function Invoke-SessionWithCodes {
    param($Fixture, [int[]] $Codes)
    $script:CoworkerMenuExtensions.Clear()
    try {
        $extensionIds = @()
        for ($position = 0; $position -lt $Codes.Count; $position++) {
            $id = "scripted$position"
            Register-SessionOperation -Id $id -Invoke ([scriptblock]::Create("param(`$ctx) $($Codes[$position])"))
            $extensionIds += "extension:$id"
        }
        Set-SessionAnswers -Items @($extensionIds | ForEach-Object { Get-MenuAnswer -Id $_ })
        $output = & { Invoke-CoworkerManagerSession -Package $Fixture.Package -Layout $Fixture.Layout } *>&1
        return (Get-SingleSessionCode -Output $output)
    }
    finally { $script:CoworkerMenuExtensions.Clear() }
}

Check 'session exit code ranking: 2 beats 3, 3 beats 1, 1 beats 0; an out-of-range code counts as 2' {
    Expect ((Get-CoworkerSessionExitCode -Current 3 -Next 1) -eq 3) '3 then 1'
    Expect ((Get-CoworkerSessionExitCode -Current 1 -Next 3) -eq 3) '1 then 3'
    Expect ((Get-CoworkerSessionExitCode -Current 1 -Next 0) -eq 1) '1 then 0'
    Expect ((Get-CoworkerSessionExitCode -Current 3 -Next 2) -eq 2) '3 then 2'
    Expect ((Get-CoworkerSessionExitCode -Current 2 -Next 3) -eq 2) '2 then 3'
    Expect ((Get-CoworkerSessionExitCode -Current 0 -Next 7) -eq 2) 'out-of-range 7 did not count as 2'
    Expect ((Get-CoworkerSessionExitCode -Current 0 -Next -1) -eq 2) 'negative code did not count as 2'
}

Check 'session loop: two operations then Exit runs both, prints status.refreshed after each, prints the menu three times, returns one int' {
    $fixture = New-HappyFixture -Name 'loop-two-operations'
    try {
        $script:loopRuns = [System.Collections.Generic.List[string]]::new()
        Register-SessionOperation -Id 'first' -Invoke { $script:loopRuns.Add('first'); 0 }
        Register-SessionOperation -Id 'second' -Invoke { $script:loopRuns.Add('second'); 0 }
        Set-SessionAnswers -Items @((Get-MenuAnswer -Id 'extension:first'), (Get-MenuAnswer -Id 'extension:second'))
        $output = & { Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout } *>&1
        $text = $output | Out-String
        Expect ((Get-SingleSessionCode -Output $output) -eq 0) "exit codes: $text"
        Expect (($script:loopRuns -join ',') -ceq 'first,second') "operations ran: $($script:loopRuns -join ',')"
        $refreshed = Get-CoworkerText -Key 'status.refreshed' -Language 'fa'
        Expect (([regex]::Matches($text, [regex]::Escape($refreshed))).Count -eq 2) 'status.refreshed not printed after each operation'
        $menuPrompt = Get-CoworkerText -Key 'menu.choose' -Language 'fa'
        Expect (@($script:mock.Prompts | Where-Object { $_ -ceq $menuPrompt }).Count -eq 3) 'menu not printed three times'
    }
    finally { $script:CoworkerMenuExtensions.Clear() }
}

Check 'session exit code: 3 then 1 gives 3; 2 then 0 gives 2; 1 then 3 gives 3; an operation code of 7 counts as 2' {
    $fixture = New-HappyFixture -Name 'loop-severity'
    Expect ((Invoke-SessionWithCodes -Fixture $fixture -Codes @(3, 1)) -eq 3) '3 then 1 did not give 3'
    Expect ((Invoke-SessionWithCodes -Fixture $fixture -Codes @(2, 0)) -eq 2) '2 then 0 did not give 2'
    Expect ((Invoke-SessionWithCodes -Fixture $fixture -Codes @(1, 3)) -eq 3) '1 then 3 did not give 3'
    Expect ((Invoke-SessionWithCodes -Fixture $fixture -Codes @(0, 7)) -eq 2) 'code 7 did not count as 2'
}

Check 'session exit code: a disabled pick, a cancel and status each give 0' {
    $fixture = New-HappyFixture -Name 'loop-zero'
    try {
        Register-SessionOperation -Id 'disabled' -IsAvailable { $false } -Invoke { 0 }
        Register-SessionOperation -Id 'cancel' -Invoke { throw [System.OperationCanceledException]::new('canceled by test') }
        Set-SessionAnswers -Items @((Get-MenuAnswer -Id 'extension:disabled'), (Get-MenuAnswer -Id 'extension:cancel'), (Get-MenuAnswer -Id 'status'))
        $output = & { Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout } *>&1
        $text = $output | Out-String
        Expect ((Get-SingleSessionCode -Output $output) -eq 0) "exit codes not all zero: $text"
        Expect ($text.Contains((Get-CoworkerText -Key 'op.canceled' -Language 'fa'))) 'cancel not reported'
    }
    finally { $script:CoworkerMenuExtensions.Clear() }
}

Check 'session: a disabled pick prints its reason and the menu returns' {
    $fixture = New-HappyFixture -Name 'loop-disabled-reason'
    try {
        Register-SessionOperation -Id 'disabled' -IsAvailable { $false } -Invoke { 0 }
        Set-SessionAnswers -Items @(Get-MenuAnswer -Id 'extension:disabled')
        $output = & { Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout } *>&1
        $text = $output | Out-String
        $reason = Get-CoworkerText -Key 'menu.notApplicable' -Language 'fa' -Arguments @('CleanInstall')
        Expect ($text.Contains((Get-CoworkerText -Key 'menu.unavailable' -Language 'fa' -Arguments @($reason)))) 'disabled pick did not print its reason'
        $menuPrompt = Get-CoworkerText -Key 'menu.choose' -Language 'fa'
        Expect (@($script:mock.Prompts | Where-Object { $_ -ceq $menuPrompt }).Count -eq 2) 'menu did not return after the disabled pick'
        Expect ((Get-SingleSessionCode -Output $output) -eq 0) 'disabled pick counted toward the exit code'
    }
    finally { $script:CoworkerMenuExtensions.Clear() }
}

Check 'session: invalid entries reset after a valid number; three in a row end the session with session.attemptsEnded' {
    $fixture = New-HappyFixture -Name 'loop-invalid'
    Set-SessionAnswers -Items @('x', 'y', '0', 'x', 'y')
    $output = & { Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout } *>&1
    $text = $output | Out-String
    Expect ((Get-SingleSessionCode -Output $output) -eq 0) "exit after two groups of invalid entries: $text"
    Expect ($text.Contains((Get-CoworkerText -Key 'session.stopped' -Language 'fa'))) 'session closed by something other than Exit'
    Expect (-not $text.Contains((Get-CoworkerText -Key 'session.attemptsEnded' -Language 'fa'))) 'counter did not reset after a valid number'

    Set-Answers -Items @('x', 'y', 'z')
    $output = & { Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout } *>&1
    $text = $output | Out-String
    Expect ((Get-SingleSessionCode -Output $output) -eq 0) 'attempts-ended exit code'
    Expect ($text.Contains((Get-CoworkerText -Key 'session.attemptsEnded' -Language 'fa'))) 'three invalid entries did not end the session'
}

Check 'session: c at the main menu ends the session with the accumulated code' {
    $fixture = New-HappyFixture -Name 'loop-cancel-menu'
    try {
        Register-SessionOperation -Id 'three' -Invoke { 3 }
        Set-Answers -Items @((Get-MenuAnswer -Id 'extension:three'), 'c')
        $output = & { Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout } *>&1
        $text = $output | Out-String
        Expect ((Get-SingleSessionCode -Output $output) -eq 3) 'c did not return the accumulated code'
        Expect ($text.Contains((Get-CoworkerText -Key 'session.stopped' -Language 'fa'))) 'c did not close the session'
    }
    finally { $script:CoworkerMenuExtensions.Clear() }
}

Check 'session: an extension that stops being available is rebuilt as disabled in the next menu' {
    $fixture = New-HappyFixture -Name 'loop-flip'
    try {
        $script:flipRuns = 0
        Register-SessionOperation -Id 'flip' -IsAvailable { $script:flipRuns -eq 0 } -Invoke { $script:flipRuns++; 0 }
        Set-SessionAnswers -Items @((Get-MenuAnswer -Id 'extension:flip'), (Get-MenuAnswer -Id 'extension:flip'))
        $output = & { Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout } *>&1
        Expect ((Get-SingleSessionCode -Output $output) -eq 0) 'flip session exit code'
        Expect ($script:flipRuns -eq 1) "disabled extension ran again: $($script:flipRuns)"
        $menuPrompt = Get-CoworkerText -Key 'menu.choose' -Language 'fa'
        Expect (@($script:mock.Prompts | Where-Object { $_ -ceq $menuPrompt }).Count -eq 3) 'second menu was not shown'
    }
    finally { $script:CoworkerMenuExtensions.Clear() }
}

Check 'session: the lock depth is 0 at every menu read, and an operation that throws inside its lock prints op.failed and counts 1' {
    $fixture = New-HappyFixture -Name 'loop-lock-depth'
    try {
        $script:lockReads = [System.Collections.Generic.List[int]]::new()
        Register-SessionOperation -Id 'locked-throw' -Invoke {
            param($ctx)
            Enter-CoworkerOperationLock -Name 'loop-test'
            try { throw 'boom inside the lock' }
            finally { Exit-CoworkerOperationLock }
        }
        $script:lockedIndex = Get-MenuAnswer -Id 'extension:locked-throw'
        $script:exitIndex = Get-MenuAnswer -Id 'exit'
        Set-Answers -Items @(
            { $script:lockReads.Add($script:mock.LockDepth); $script:lockedIndex },
            { $script:lockReads.Add($script:mock.LockDepth); $script:exitIndex })
        $output = & { Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout } *>&1
        $text = $output | Out-String
        Expect ((Get-SingleSessionCode -Output $output) -eq 1) "exit code after a failed operation: $text"
        Expect (($script:lockReads -join ',') -ceq '0,0') "lock depth at menu reads: $($script:lockReads -join ',')"
        Expect ($text.Contains('boom inside the lock')) 'operation failure not reported with its message'
        Expect ($text.Contains((Get-CoworkerText -Key 'op.failed' -Language 'fa' -Arguments @('boom inside the lock')))) 'op.failed not printed'
        Expect ($script:mock.LockDepth -eq 0) 'lock not released'
    }
    finally { $script:CoworkerMenuExtensions.Clear() }
}

Check 'session: a lock still held after an operation stops the session with manager.stopped and code 2' {
    $fixture = New-HappyFixture -Name 'loop-leaked-lock'
    try {
        Register-SessionOperation -Id 'leaky' -Invoke { $global:CoworkerOperationLock = [pscustomobject]@{ Name = 'leaked'; Depth = 1 }; 0 }
        Set-SessionAnswers -Items @(Get-MenuAnswer -Id 'extension:leaky')
        $output = & { Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout } *>&1
        $text = $output | Out-String
        Expect ((Get-SingleSessionCode -Output $output) -eq 2) 'leaked lock did not give code 2'
        Expect ($text.Contains((Get-CoworkerText -Key 'session.lockHeld' -Language 'fa'))) 'leaked lock not reported'
        $menuPrompt = Get-CoworkerText -Key 'menu.choose' -Language 'fa'
        Expect (@($script:mock.Prompts | Where-Object { $_ -ceq $menuPrompt }).Count -eq 1) 'session continued after a leaked lock'
    }
    finally {
        $global:CoworkerOperationLock = $null
        $script:CoworkerMenuExtensions.Clear()
    }
}

Check 'session: a bundle file tampered between two operations stops before the second operation' {
    $fixture = New-HappyFixture -Name 'loop-tamper'
    try {
        $script:tamperTarget = Join-Path $fixture.Package.BundleDir 'Install-CoworkerKeeper.ps1'
        $script:secondRan = $false
        Register-SessionOperation -Id 'tamper' -Invoke { [IO.File]::AppendAllText($script:tamperTarget, 'tampered'); 0 }
        Register-SessionOperation -Id 'second' -Invoke { $script:secondRan = $true; 0 }
        Set-SessionAnswers -Items @((Get-MenuAnswer -Id 'extension:tamper'), (Get-MenuAnswer -Id 'extension:second'))
        $output = & { Invoke-CoworkerManagerSession -Package $fixture.Package -Layout $fixture.Layout } *>&1
        $text = $output | Out-String
        Expect (-not $script:secondRan) 'second operation ran on a tampered package'
        Expect ((Get-SingleSessionCode -Output $output) -eq 1) 'tampered package did not give code 1'
        Expect ($text.Contains((Get-CoworkerText -Key 'manager.stopped' -Language 'fa' -Arguments @('')).Trim())) 'tampered package not reported as manager.stopped'
    }
    finally { $script:CoworkerMenuExtensions.Clear() }
}

Check 'session: an unreadable locations record found between operations keeps the more severe code (2) and stops' {
    $fixture = New-HappyFixture -Name 'loop-malformed-record'
    $savedState = @{
        RecordPath = $script:CoworkerDeploymentLocationsPath; AppRoot = $script:CoworkerAppRoot; DefaultAppRoot = $script:CoworkerDefaultAppRoot
        DefaultConfigRoot = $script:CoworkerDefaultConfigRoot; DefaultIncumbentAppRoot = $script:CoworkerDefaultIncumbentAppRoot
    }
    try {
        # Without -Layout the session rebuilds the layout from the script defaults on every iteration,
        # so the defaults point at this fixture's temp folders (Linux cannot resolve C:\ paths).
        $script:CoworkerDeploymentLocationsPath = Join-Path $fixture.Root 'deployment-locations.json'
        $script:CoworkerAppRoot = $fixture.Layout.AppRoot
        $script:CoworkerDefaultAppRoot = $fixture.Layout.AppRoot
        $script:CoworkerDefaultConfigRoot = $fixture.Layout.ConfigRoot
        $script:CoworkerDefaultIncumbentAppRoot = $fixture.Layout.IncumbentAppRoot
        $script:corruptRecordPath = $script:CoworkerDeploymentLocationsPath
        $script:secondRan = $false
        Register-SessionOperation -Id 'corrupt' -Invoke { [IO.File]::WriteAllText($script:corruptRecordPath, '{ not json'); 2 }
        Register-SessionOperation -Id 'second' -Invoke { $script:secondRan = $true; 0 }
        Set-SessionAnswers -Items @((Get-MenuAnswer -Id 'extension:corrupt'), (Get-MenuAnswer -Id 'extension:second'))
        $output = & { Invoke-CoworkerManagerSession -Package $fixture.Package } *>&1
        Expect ((Get-SingleSessionCode -Output $output) -eq 2) "malformed record did not keep the accumulated code 2: $($output | Out-String)"
        Expect (-not $script:secondRan) 'operation ran after the locations record became unreadable'
    }
    finally {
        $script:CoworkerDeploymentLocationsPath = $savedState.RecordPath
        $script:CoworkerAppRoot = $savedState.AppRoot
        $script:CoworkerDefaultAppRoot = $savedState.DefaultAppRoot
        $script:CoworkerDefaultConfigRoot = $savedState.DefaultConfigRoot
        $script:CoworkerDefaultIncumbentAppRoot = $savedState.DefaultIncumbentAppRoot
        Import-CoworkerDeploymentLocations -Path $savedState.RecordPath
        $script:CoworkerMenuExtensions.Clear()
    }
}

Check 'language: en is the default; fa package language prints Persian' {
    $fixture = New-HappyFixture -Name 'language'
    $fa = Get-CoworkerText -Key 'status.state' -Arguments @('x') -Language 'fa'
    $en = Get-CoworkerText -Key 'status.state' -Arguments @('x') -Language 'en'
    Set-SessionAnswers -Items @('0')
    $defaultPackage = $fixture.Package | Select-Object * -ExcludeProperty Language
    $enOutput = (& { Invoke-CoworkerManagerSession -Package $defaultPackage -Layout $fixture.Layout } *>&1) | Out-String
    Expect ($enOutput.Contains('State: Clean install') -and -not $enOutput.Contains($fa)) 'default output not English'
    $persianPackage = $fixture.Package
    Set-SessionAnswers -Items @('0')
    $faOutput = (& { Invoke-CoworkerManagerSession -Package $persianPackage -Layout $fixture.Layout } *>&1) | Out-String
    Expect ($faOutput.Contains((Get-CoworkerText -Key 'status.state' -Arguments @((Get-CoworkerText -Key 'state.CleanInstall' -Language 'fa')) -Language 'fa'))) 'persian output not Persian'
    Expect ($en -cne $fa) 'languages identical'
}

Check 'install preview: the heading frames the list as a preview, labels read as plain words, and the app folder is shown as new and separate' {
    $why = Get-CoworkerText -Key 'guided.why' -Language 'en'
    Expect ($why -match 'preview' -and $why -match 'Nothing has been changed') 'heading does not frame the list as a preview'
    Expect ((Get-CoworkerText -Key 'guided.nothingYet' -Language 'en') -match 'preview only') 'closing line does not repeat that this is a preview'
    foreach ($key in @('guided.keep', 'guided.create', 'guided.grant', 'guided.open', 'guided.not')) {
        Expect ((Get-CoworkerText -Key $key -Arguments @('a', 'b', 'c') -Language 'en') -cnotmatch '^\s+(KEEP|CREATE|GRANT|OPEN|NOT)\s') "$key still uses a bare keyword label"
    }
    $create = Get-CoworkerText -Key 'guided.create' -Arguments @('svc', 'C:\app', 'C:\data') -Language 'en'
    Expect ($create -match 'new coworker app folder C:\\app' -and $create -match 'separate from the Main Keeper folder') 'create line does not mark the app folder as new and separate'
    Expect ((Get-CoworkerText -Key 'loc.heading' -Language 'en') -match 'Folders chosen') 'folder list heading missing'
    foreach ($key in @('loc.heading', 'guided.why', 'guided.create', 'guided.nothingYet')) {
        $persian = Get-CoworkerText -Key $key -Arguments @('a', 'b', 'c') -Language 'fa'
        Expect ($persian -cne (Get-CoworkerText -Key $key -Arguments @('a', 'b', 'c') -Language 'en') -and [regex]::IsMatch($persian, '[\u0600-\u06FF]')) "$key has no Persian text"
    }
}

Check 'install preview: printed in order folder heading, folder rows, preview heading, action rows, closing line' {
    $fixture = New-HappyFixture -Name 'preview-order'
    $englishPackage = $fixture.Package | Select-Object * -ExcludeProperty Language
    Set-SessionAnswers -Items @($script:menuInstall, $script:locationsAccept, 'c', 'c')
    $text = ((& { Invoke-CoworkerManagerSession -Package $englishPackage -Layout $fixture.Layout } *>&1) | Out-String)
    $positions = foreach ($marker in @('Folders chosen for this install', 'Main Keeper folder (incumbent):', 'Coworker app folder:', 'Install preview:', 'Stays as is', 'Will create', 'Will grant', 'Will open', 'Will not do', 'This is a preview only')) {
        $index = $text.IndexOf($marker, [StringComparison]::Ordinal)
        Expect ($index -ge 0) "missing in the guided install output: $marker"
        $index
    }
    Expect (($positions -join ',') -ceq ((@($positions) | Sort-Object) -join ',')) "preview blocks out of order: $($positions -join ',')"
}

Check 'session refuses an unsupported package language before any operation' {
    $fixture = New-HappyFixture -Name 'bad-language'
    $bad = $fixture.Package | Select-Object *
    $bad | Add-Member -NotePropertyName Language -NotePropertyValue 'de' -Force
    Set-SessionAnswers -Items @('0')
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
            @($node.KeyValuePairs | ForEach-Object { $_.Item1.Value }) -contains 'MainSqlitePath'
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
    foreach ($state in @('CleanInstall', 'RetainedData', 'Running', 'Stopped', 'Upgradable', 'Interrupted', 'Mixed', 'Unknown')) {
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

Check 'gate summary counts only PASS gates and never prints a passing line as a failure' {
    $script:written = [System.Collections.Generic.List[object]]::new()
    function Write-Host {
        param([Parameter(Position = 0)] $Object, $ForegroundColor, [switch] $NoNewline)
        $script:written.Add([pscustomobject]@{ Text = [string]$Object; Color = [string]$ForegroundColor })
    }
    try {
        $gate = [pscustomobject]@{ ExitCode = 0; Output = @('  PASS  SCM failure actions are restart 10s', '  PASS  firewall rule', '  PASS  pricing', 'All gates passed.') }
        Write-CoworkerGateSummary -Gate $gate
        Expect (-not @($script:written | Where-Object { $_.Color -ceq 'Red' }).Count) "a passing line was printed red: $(($script:written | ForEach-Object Text) -join ' | ')"
        Expect (@($script:written | Where-Object { $_.Text -match '\b3\b' }).Count -ge 1) "the pass count was not 3: $(($script:written | ForEach-Object Text) -join ' | ')"
    }
    finally { Remove-Item -Path Function:\Write-Host -ErrorAction SilentlyContinue }
}

Check 'gate summary shows WARN lines in yellow, FAIL lines in red, and counts only PASS lines' {
    $script:written = [System.Collections.Generic.List[object]]::new()
    function Write-Host {
        param([Parameter(Position = 0)] $Object, $ForegroundColor, [switch] $NoNewline)
        $script:written.Add([pscustomobject]@{ Text = [string]$Object; Color = [string]$ForegroundColor })
    }
    try {
        $gate = [pscustomobject]@{ ExitCode = 1; Output = @(
                '  PASS  firewall coverage matches declared scope',
                'WARN  SCM failure actions not confirmed: actions differ',
                '  FAIL  service identity',
                'All gates passed.') }
        Write-CoworkerGateSummary -Gate $gate
        Expect (@($script:written | Where-Object { $_.Color -ceq 'Yellow' -and $_.Text -match 'SCM failure actions not confirmed' }).Count -eq 1) "WARN line not printed in yellow: $(($script:written | ForEach-Object Text) -join ' | ')"
        Expect (@($script:written | Where-Object { $_.Color -ceq 'Red' -and $_.Text -match 'service identity' }).Count -eq 1) "FAIL line not printed in red: $(($script:written | ForEach-Object Text) -join ' | ')"
        Expect (@($script:written | Where-Object { $_.Text -match '\b1\b' }).Count -ge 1) "the pass count was not 1: $(($script:written | ForEach-Object Text) -join ' | ')"
    }
    finally { Remove-Item -Path Function:\Write-Host -ErrorAction SilentlyContinue }
}

Write-Host ''
Write-Host "$($script:passed) passed, $($script:failed) failed" -ForegroundColor $(if ($script:failed -eq 0) { 'Green' } else { 'Red' })
if ($script:failed -gt 0) { exit 1 }
exit 0
