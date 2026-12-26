<#
.SYNOPSIS
    Synthetic-fixture tests for the install/registration/uninstall safety
    helpers: firewall exposure evaluator, SCM failure-action parsers, ACL
    ledger decisions and persistence, destination preflight, operation journal
    reading, and static contracts of the deployment scripts. Pure functions
    are dot-sourced from Common; nothing touches a real service, firewall or
    DACL, and files are written only under a temp directory.

.EXAMPLE
    pwsh -NoProfile -File deploy/coworker/windows/tests/Test-CoworkerInstallSafety.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$windowsDir = Split-Path -Parent $PSScriptRoot
. (Join-Path $windowsDir 'CoworkerKeeper.Common.ps1')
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

$tempRoot = Join-Path ([IO.Path]::GetTempPath()) "coworker-install-safety-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
New-Item -ItemType Directory -Path $tempRoot | Out-Null

try {
    # --- Bulk firewall filter lookup ----------------------------------------
    # Runs both firewall scans against mocked cmdlets. -Bulk picks how the bulk read behaves.
    function Invoke-FirewallScan {
        param([object[]] $Rules, [ValidateSet('Full', 'Missing', 'Repeated', 'Denied', 'DeniedPort')] [string] $Bulk)
        $script:fwRules = $Rules
        $script:fwBulk = $Bulk
        $script:fwPerRule = @()
        function Get-NetConnectionProfile { [CmdletBinding()] param() [pscustomobject]@{ NetworkCategory = 'Private' } }
        function Get-NetFirewallRule {
            [CmdletBinding()] param($Name, $PolicyStore, $Direction, $Action, $Enabled)
            @($script:fwRules | Where-Object { $_.Action -eq $Action })
        }
        function Get-MockFilter {
            param([string] $Kind, $Rule)
            if ($Rule) { $script:fwPerRule += "$Kind/$($Rule.Name)"; return $Rule.$Kind }
            if ($script:fwBulk -eq 'Denied' -or ($script:fwBulk -eq 'DeniedPort' -and $Kind -eq 'Port')) { throw 'Access is denied.' }
            foreach ($item in $script:fwRules) {
                if ($script:fwBulk -eq 'Missing' -and $item.Name -eq 'Allow-8319') { continue }
                $item.$Kind
                # A second filter under the same rule ID that would answer differently.
                if ($script:fwBulk -eq 'Repeated' -and $item.Name -eq 'Allow-8319') {
                    [pscustomobject]@{ InstanceID = $item.InstanceID; Protocol = 'UDP'; LocalPort = '1'; RemoteAddress = '10.0.0.1'; LocalAddress = 'Any'; Program = 'C:\other.exe'; Service = 'other' }
                }
            }
        }
        function Get-NetFirewallAddressFilter { [CmdletBinding()] param([Parameter(ValueFromPipeline)] $InputObject, $PolicyStore) process { Get-MockFilter 'Address' $InputObject } }
        function Get-NetFirewallPortFilter { [CmdletBinding()] param([Parameter(ValueFromPipeline)] $InputObject, $PolicyStore) process { Get-MockFilter 'Port' $InputObject } }
        function Get-NetFirewallApplicationFilter { [CmdletBinding()] param([Parameter(ValueFromPipeline)] $InputObject, $PolicyStore) process { Get-MockFilter 'Application' $InputObject } }
        function Get-NetFirewallServiceFilter { [CmdletBinding()] param([Parameter(ValueFromPipeline)] $InputObject, $PolicyStore) process { Get-MockFilter 'Service' $InputObject } }
        # The exposure evaluator joins the program path on this root; the default needs a C: drive.
        $appRoot = $script:CoworkerAppRoot
        $script:CoworkerAppRoot = $tempRoot
        try {
            return [pscustomobject]@{
                Covered = Test-CoworkerPortCovered -Port 8319 -RemoteScope 'Any'
                Notice  = Get-CoworkerForeignExposureNotice -Port 8319 -AllowedRemoteAddress '192.168.10.20'
                PerRule = @($script:fwPerRule)
            }
        }
        finally { $script:CoworkerAppRoot = $appRoot }
    }
    function New-FirewallScanRule {
        param([string] $Name, [string] $Action = 'Allow', [string] $Port = '8319')
        $id = "id-$Name"
        return [pscustomobject]@{
            Name = $Name; InstanceID = $id; DisplayName = $Name; Direction = 'Inbound'; Action = $Action; Enabled = 'True'; Profile = 'Private'; Owner = ''
            Address = [pscustomobject]@{ InstanceID = $id; RemoteAddress = 'Any'; LocalAddress = 'Any' }
            Port = [pscustomobject]@{ InstanceID = $id; Protocol = 'TCP'; LocalPort = $Port; RemotePort = 'Any' }
            Application = [pscustomobject]@{ InstanceID = $id; Program = 'Any'; Package = '' }
            Service = [pscustomobject]@{ InstanceID = $id; Service = 'Any' }
        }
    }
    $scanRules = @(
        New-FirewallScanRule -Name 'Allow-8319'
        New-FirewallScanRule -Name 'Allow-9000' -Port '9000'
        New-FirewallScanRule -Name 'Block-9000' -Action 'Block' -Port '9000'
    )
    Check 'firewall bulk: filters are read once per scan, with no per-rule lookup, and a later scan reads again' {
        $result = Invoke-FirewallScan -Rules $scanRules -Bulk 'Full'
        Expect ($result.Covered) 'covering rule not found'
        Expect ($result.Notice -match 'Allow-8319' -and $result.Notice -notmatch 'Allow-9000') "notice: $($result.Notice)"
        Expect ($result.PerRule.Count -eq 0) "per-rule lookups: $($result.PerRule -join ', ')"
        $blocked = Invoke-FirewallScan -Rules (@($scanRules) + @(New-FirewallScanRule -Name 'Block-8319' -Action 'Block')) -Bulk 'Full'
        Expect (-not $blocked.Covered) 'a block rule added after the first scan was not seen'
    }
    foreach ($case in 'Missing', 'Repeated', 'Denied', 'DeniedPort') {
        Check "firewall bulk: $case bulk data falls back to the per-rule lookup with the same result" {
            $full = Invoke-FirewallScan -Rules $scanRules -Bulk 'Full'
            $result = Invoke-FirewallScan -Rules $scanRules -Bulk $case
            Expect ($result.Covered -eq $full.Covered -and $result.Notice -ceq $full.Notice) "covered $($result.Covered), notice: $($result.Notice)"
            $names = @($result.PerRule | ForEach-Object { $_.Split('/')[1] } | Sort-Object -Unique)
            $expected = if ($case -like 'Denied*') { 'Allow-8319,Allow-9000,Block-9000' } else { 'Allow-8319' }
            Expect (($names -join ',') -ceq $expected) "per-rule lookups for '$($names -join ',')', expected '$expected'"
            if ($case -eq 'DeniedPort') { Expect (@($result.PerRule | Where-Object { $_ -notlike 'Port/*' }).Count -eq 0) "other kinds looked up per rule: $($result.PerRule -join ', ')" }
        }
    }

    # --- Firewall exposure evaluator ----------------------------------------
    function New-Rule {
        param([hashtable] $Set = @{})
        $rule = [ordered]@{
            Name = 'Foreign-8319'; Direction = 'Inbound'; Action = 'Allow'; Enabled = $true
            Profile = 'Private'; Protocol = 'TCP'; LocalPort = @('8319'); RemoteAddress = @('Any')
            Program = 'Any'; Service = 'Any'
        }
        foreach ($key in $Set.Keys) { $rule[$key] = $Set[$key] }
        return [pscustomobject]$rule
    }
    function Test-Exposure {
        param([object[]] $Rules, [string] $Allowed = 'Any')
        return Test-CoworkerForeignExposure -Rules $Rules -Port 8319 -OwnedRuleName 'CPAUsageKeeperCoworker-TCP8319' `
            -AllowedRemoteAddress $Allowed -KeeperProgramPath 'C:\Program Files\CLIProxyAPI\cpa-usage-keeper-coworker\cpa-usage-keeper.exe' `
            -ServiceName 'CPAUsageKeeperCoworker'
    }

    Check 'exposure: Private rule inside the Any scope is not exposure' {
        Expect (-not (Test-Exposure @(New-Rule)).Exposed) 'in-scope Private rule flagged'
    }
    Check 'exposure: Public profile is exposure' {
        $r = Test-Exposure @(New-Rule @{ Profile = 'Public' })
        Expect ($r.Exposed -and $r.Hits[0].Reason -match 'Public') "result: $($r.Hits | Out-String)"
    }
    Check 'exposure: Domain and Private profiles are not exposure; Any and Public-bearing profiles are' {
        Expect (-not (Test-Exposure @(New-Rule @{ Profile = 'Domain, Private' })).Exposed) 'Domain, Private flagged'
        Expect (-not (Test-Exposure @(New-Rule @{ Profile = 'Domain' })).Exposed) 'Domain flagged'
        Expect (Test-Exposure @(New-Rule @{ Profile = 'Any' })).Exposed 'Any profile not flagged'
        Expect (Test-Exposure @(New-Rule @{ Profile = 'Domain, Public' })).Exposed 'Domain, Public not flagged'
        Expect (Test-Exposure @(New-Rule @{ Profile = 'Private, Public' })).Exposed 'Private, Public not flagged'
    }
    Check 'exposure: CIDR wider than the allowed subnet is exposure' {
        $r = Test-Exposure @(New-Rule @{ RemoteAddress = @('192.168.0.0/16') }) -Allowed '192.168.1.0/24'
        Expect ($r.Exposed -and $r.Hits[0].Reason -match 'wider') "result: $($r.Hits | Out-String)"
    }
    Check 'exposure: narrower CIDR inside the allowed subnet is not exposure' {
        Expect (-not (Test-Exposure @(New-Rule @{ RemoteAddress = @('192.168.1.0/28') }) -Allowed '192.168.1.0/24').Exposed) 'narrow scope flagged'
    }
    Check 'exposure: Any remote scope against a narrow allowed subnet is exposure' {
        Expect (Test-Exposure @(New-Rule @{ RemoteAddress = @('Any') }) -Allowed '192.168.1.0/24').Exposed 'Any remote not flagged'
    }
    Check 'exposure: the owned rule is ignored by name and by Owned flag' {
        Expect (-not (Test-Exposure @(New-Rule @{ Name = 'CPAUsageKeeperCoworker-TCP8319'; Profile = 'Public' })).Exposed) 'owned name flagged'
        Expect (-not (Test-Exposure @(New-Rule @{ Owned = $true; Profile = 'Public' })).Exposed) 'Owned flag ignored'
    }
    Check 'exposure: unparseable remote scope or profile counts as exposure' {
        Expect (Test-Exposure @(New-Rule @{ RemoteAddress = @('LocalSubnet') }) -Allowed '192.168.1.0/24').Exposed 'LocalSubnet not flagged'
        Expect (Test-Exposure @(New-Rule @{ RemoteAddress = @() })).Exposed 'missing remote scope not flagged'
        Expect (Test-Exposure @(New-Rule @{ Profile = '' })).Exposed 'missing profile not flagged'
    }
    Check 'exposure: port ranges, Any port and unparseable ports are in scope' {
        Expect (Test-Exposure @(New-Rule @{ LocalPort = @('8000-9000'); Profile = 'Public' })).Exposed 'range not matched'
        Expect (Test-Exposure @(New-Rule @{ LocalPort = @('Any'); Profile = 'Public' })).Exposed 'Any port not matched'
        Expect (Test-Exposure @(New-Rule @{ LocalPort = @('RPC'); Profile = 'Public' })).Exposed 'keyword port not treated as in scope'
    }
    Check 'exposure: other ports, other protocols, disabled and block rules are ignored' {
        Expect (-not (Test-Exposure @(New-Rule @{ LocalPort = @('443'); Profile = 'Public' })).Exposed) 'other port flagged'
        Expect (-not (Test-Exposure @(New-Rule @{ Protocol = 'UDP'; Profile = 'Public' })).Exposed) 'UDP flagged'
        Expect (-not (Test-Exposure @(New-Rule @{ Enabled = $false; Profile = 'Public' })).Exposed) 'disabled rule flagged'
        Expect (-not (Test-Exposure @(New-Rule @{ Action = 'Block'; Profile = 'Public' })).Exposed) 'block rule flagged'
    }
    Check 'exposure: rules bound to another program or service are ignored; the keeper program is not' {
        Expect (-not (Test-Exposure @(New-Rule @{ Program = 'C:\Tools\other.exe'; Profile = 'Public'; LocalPort = @('Any') })).Exposed) 'foreign program rule flagged'
        Expect (-not (Test-Exposure @(New-Rule @{ Service = 'Spooler'; Profile = 'Public' })).Exposed) 'foreign service rule flagged'
        Expect (Test-Exposure @(New-Rule @{ Program = 'C:\Program Files\CLIProxyAPI\cpa-usage-keeper-coworker\cpa-usage-keeper.exe'; Profile = 'Public' })).Exposed 'keeper program rule not flagged'
        Expect (Test-Exposure @(New-Rule @{ Program = ''; Profile = 'Public' })).Exposed 'missing program filter not treated as unrestricted'
    }
    Check 'exposure: a package-bound rule is not exposure; Package Any, * or empty is still evaluated' {
        Expect (-not (Test-Exposure @(New-Rule @{ Package = 'S-1-15-2-1-2-3-4'; Profile = 'Public'; LocalPort = @('Any') })).Exposed) 'package rule flagged'
        foreach ($unbound in @('Any', '*', '')) {
            Expect (Test-Exposure @(New-Rule @{ Package = $unbound; Profile = 'Public' })).Exposed "Package '$unbound' skipped"
        }
    }
    Check 'exposure: an owner-bound rule is not exposure; an empty Owner is still evaluated' {
        Expect (-not (Test-Exposure @(New-Rule @{ Owner = 'S-1-5-18'; Profile = 'Public'; LocalPort = @('Any') })).Exposed) 'SYSTEM-owned rule flagged'
        Expect (-not (Test-Exposure @(New-Rule @{ Owner = 'S-1-5-21-1-2-3-1001'; Profile = 'Any' })).Exposed) 'user-owned rule flagged'
        Expect (Test-Exposure @(New-Rule @{ Owner = ''; Profile = 'Public' })).Exposed 'empty Owner skipped'
    }
    Check 'exposure: a hit carries the rule display name' {
        $r = Test-Exposure @(New-Rule @{ Name = '{0a1b}'; DisplayName = 'Wide Rule'; Profile = 'Public' })
        Expect ($r.Exposed -and $r.Hits[0].Name -ceq '{0a1b}' -and $r.Hits[0].DisplayName -ceq 'Wide Rule') "hit: $($r.Hits | Out-String)"
    }
    Check 'exposure summary: no hits yields nothing' {
        $none = [pscustomobject]@{ Exposed = $false; Hits = @() }
        Expect ($null -eq (Format-CoworkerForeignExposureSummary -Result $none -Port 8319 -AllowedRemoteAddress '192.168.1.0/24')) 'summary for no hits'
    }
    Check 'exposure summary: 90 hits give one line with the count, three names and the remainder' {
        $hits = @(1..90 | ForEach-Object { [pscustomobject]@{ Name = "{rule-$_}"; DisplayName = "Rule $_"; Reason = 'profile' } })
        $text = Format-CoworkerForeignExposureSummary -Result ([pscustomobject]@{ Exposed = $true; Hits = $hits }) -Port 8319 -AllowedRemoteAddress '192.168.1.0/24'
        $expected = '90 other inbound Allow rule(s) not managed by this installer admit TCP 8319 beyond Domain or Private/192.168.1.0/24: Rule 1, Rule 2, Rule 3 and 87 more. They were left unchanged.'
        Expect ($text -ceq $expected) "text: $text"
        $two = Format-CoworkerForeignExposureSummary -Result ([pscustomobject]@{ Exposed = $true; Hits = @($hits[0], [pscustomobject]@{ Name = 'Bare'; DisplayName = ''; Reason = 'x' }) }) -Port 8319 -AllowedRemoteAddress 'Any'
        Expect ($two -ceq '2 other inbound Allow rule(s) not managed by this installer admit TCP 8319 beyond Domain or Private/Any: Rule 1, Bare. They were left unchanged.') "two: $two"
    }

    # --- SCM failure actions ------------------------------------------------
    # Synthetic parser input: sc.exe-shaped text written for these tests, not captured from a host.
    $qfailureGood = @'
[SC] QueryServiceConfig2 SUCCESS

SERVICE_NAME: CPAUsageKeeperCoworker
        RESET_PERIOD (in seconds)    : 86400
        REBOOT_MESSAGE               :
        COMMAND_LINE                 :
        FAILURE_ACTIONS              : RESTART -- Delay = 10000 milliseconds.
                                       RESTART -- Delay = 30000 milliseconds.
                                       NONE -- Delay = 0 milliseconds.
'@
    $qfailureNoNone = @'
[SC] QueryServiceConfig2 SUCCESS

SERVICE_NAME: CPAUsageKeeperCoworker
        RESET_PERIOD (in seconds)    : 86400
        REBOOT_MESSAGE               :
        COMMAND_LINE                 :
        FAILURE_ACTIONS              : RESTART -- Delay = 10000 milliseconds.
                                       RESTART -- Delay = 30000 milliseconds.
'@
    Check 'qfailure: restart/restart/none parses and matches the required shape' {
        $parsed = ConvertFrom-ScQFailure -Text $qfailureGood
        Expect ($parsed.Ok -and $parsed.ResetSeconds -eq 86400 -and @($parsed.Actions).Count -eq 3) "parsed: $($parsed | ConvertTo-Json -Depth 4 -Compress)"
        $shape = Test-CoworkerScFailureShape -Parsed $parsed -ResetSeconds 86400 -RestartDelaysMs @(10000, 30000)
        Expect $shape.Ok $shape.Failure
    }
    Check 'qfailure: missing terminal none fails' {
        $parsed = ConvertFrom-ScQFailure -Text $qfailureNoNone
        Expect (-not $parsed.Ok -and -not $parsed.HasTerminalNone) 'restart/restart accepted'
        Expect (-not (Test-CoworkerScFailureShape -Parsed $parsed).Ok) 'shape accepted restart/restart'
    }
    Check 'qfailure: none before a restart, wrong delays, wrong reset and empty output fail' {
        Expect (-not (ConvertFrom-ScQFailure -Text ($qfailureGood -replace 'RESTART -- Delay = 10000', 'NONE -- Delay = 10000')).Ok) 'non-terminal none accepted'
        Expect (-not (Test-CoworkerScFailureShape -Parsed (ConvertFrom-ScQFailure -Text ($qfailureGood -replace '30000', '60000'))).Ok) 'wrong delay accepted'
        Expect (-not (Test-CoworkerScFailureShape -Parsed (ConvertFrom-ScQFailure -Text ($qfailureGood -replace '86400', '0'))).Ok) 'wrong reset accepted'
        Expect (-not (ConvertFrom-ScQFailure -Text '').Ok) 'empty output accepted'
        Expect (-not (ConvertFrom-ScQFailure -Text "[SC] QueryServiceConfig2 SUCCESS`n`nSERVICE_NAME: X`n        RESET_PERIOD (in seconds)    : 0").Ok) 'no actions accepted'
    }
    function New-FailureActionsBytes {
        param([uint32] $Reset, [object[]] $Actions, [uint32] $Offset = 20)
        $bytes = [System.Collections.Generic.List[byte]]::new()
        foreach ($value in @($Reset, [uint32]0, [uint32]0, [uint32]$Actions.Count, $Offset)) { $bytes.AddRange([BitConverter]::GetBytes([uint32]$value)) }
        foreach ($action in $Actions) {
            $bytes.AddRange([BitConverter]::GetBytes([uint32]$action[0]))
            $bytes.AddRange([BitConverter]::GetBytes([uint32]$action[1]))
        }
        return , $bytes.ToArray()
    }
    Check 'stored FailureActions: restart/restart/none parses and matches the required shape' {
        $parsed = ConvertFrom-ScFailureActionsBinary -Bytes (New-FailureActionsBytes -Reset 86400 -Actions @(@(1, 10000), @(1, 30000), @(0, 0)))
        Expect $parsed.Ok $parsed.Failure
        Expect (Test-CoworkerScFailureShape -Parsed $parsed).Ok 'stored shape rejected'
    }
    Check 'stored FailureActions: missing none, bad offset, truncation and unknown type fail' {
        Expect (-not (ConvertFrom-ScFailureActionsBinary -Bytes (New-FailureActionsBytes -Reset 86400 -Actions @(@(1, 10000), @(1, 30000)))).Ok) 'restart/restart accepted'
        Expect (-not (ConvertFrom-ScFailureActionsBinary -Bytes (New-FailureActionsBytes -Reset 86400 -Actions @(@(1, 10000), @(0, 0)) -Offset 24)).Ok) 'bad offset accepted'
        $truncated = New-FailureActionsBytes -Reset 86400 -Actions @(@(1, 10000), @(0, 0))
        Expect (-not (ConvertFrom-ScFailureActionsBinary -Bytes $truncated[0..23]).Ok) 'truncated value accepted'
        Expect (-not (ConvertFrom-ScFailureActionsBinary -Bytes (New-FailureActionsBytes -Reset 86400 -Actions @(@(9, 0)))).Ok) 'unknown type accepted'
        Expect (-not (ConvertFrom-ScFailureActionsBinary -Bytes $null).Ok) 'null value accepted'
    }
    Check 'SCM failure actions: a listing without a NONE line is confirmed by three stored actions, never by two' {
        function sc.exe { $global:LASTEXITCODE = 0; $qfailureNoNone }
        function Get-ItemProperty { [pscustomobject]@{ FailureActions = $fakeStoredBytes } }
        $fakeStoredBytes = New-FailureActionsBytes -Reset 86400 -Actions @(@(1, 10000), @(1, 30000), @(0, 0))
        $confirmed = Get-CoworkerServiceFailureActions -ServiceName 'CPAUsageKeeperCoworker'
        Expect (Test-CoworkerScFailureShape -Parsed $confirmed -ResetSeconds 86400 -RestartDelaysMs @(10000, 30000)).Ok 'three stored actions not confirmed'
        $fakeStoredBytes = New-FailureActionsBytes -Reset 86400 -Actions @(@(1, 10000), @(1, 30000))
        $unconfirmed = Get-CoworkerServiceFailureActions -ServiceName 'CPAUsageKeeperCoworker'
        Expect (-not (Test-CoworkerScFailureShape -Parsed $unconfirmed -ResetSeconds 86400 -RestartDelaysMs @(10000, 30000)).Ok) 'two stored actions confirmed'
    }

    # --- ACL ledger ---------------------------------------------------------
    $readNoSync = [int][System.Security.AccessControl.FileSystemRights]::Read -band (-bnot [int][System.Security.AccessControl.FileSystemRights]::Synchronize)
    $writeData = [int][System.Security.AccessControl.FileSystemRights]::WriteData
    $added = [pscustomobject]@{ Id = 'a1'; Kind = 'added'; Path = 'C:\Users\FixtureUser\.cpa-usage-keeper'; Sid = 'S-1-5-80-1'; Rights = $readNoSync; Inheritance = 1; Propagation = 0; PriorRights = $null }
    $merged = [pscustomobject]@{ Id = 'm1'; Kind = 'merged'; Path = 'C:\Users\FixtureUser\.cpa-usage-keeper'; Sid = 'S-1-5-80-1'; Rights = ($readNoSync -bor $writeData); Inheritance = 1; Propagation = 0; PriorRights = $writeData }
    function Ace { param([int] $Rights, [int] $Inheritance = 1, [int] $Propagation = 0) [pscustomobject]@{ Rights = $Rights; Inheritance = $Inheritance; Propagation = $Propagation } }

    Check 'ledger decision: exact live match of an added ACE removes it' {
        Expect ((Get-CoworkerAclLedgerDecision -Entry $added -LiveAces @(Ace $readNoSync)) -eq 'Remove') 'exact match not removed'
    }
    Check 'ledger decision: a changed mask is reported, never touched' {
        Expect ((Get-CoworkerAclLedgerDecision -Entry $added -LiveAces @(Ace ($readNoSync -bor $writeData))) -eq 'Report') 'changed mask not reported'
        Expect ((Get-CoworkerAclLedgerDecision -Entry $merged -LiveAces @(Ace ([int][System.Security.AccessControl.FileSystemRights]::Modify))) -eq 'Report') 'changed merged mask not reported'
    }
    Check 'ledger decision: a merged ACE still at the recorded mask restores the prior mask' {
        Expect ((Get-CoworkerAclLedgerDecision -Entry $merged -LiveAces @(Ace ($readNoSync -bor $writeData))) -eq 'Restore') 'merged match not restored'
    }
    Check 'ledger decision: already-reverted states are no-ops; duplicates are reported' {
        Expect ((Get-CoworkerAclLedgerDecision -Entry $added -LiveAces @()) -eq 'NoOp') 'absent added ACE not a no-op'
        Expect ((Get-CoworkerAclLedgerDecision -Entry $added -LiveAces @(Ace $readNoSync -Inheritance 3)) -eq 'NoOp') 'other-shape ACE not ignored'
        Expect ((Get-CoworkerAclLedgerDecision -Entry $merged -LiveAces @(Ace $writeData)) -eq 'NoOp') 'restored prior mask not a no-op'
        Expect ((Get-CoworkerAclLedgerDecision -Entry $added -LiveAces @((Ace $readNoSync), (Ace $readNoSync))) -eq 'Report') 'duplicate same-shape ACEs not reported'
    }
    Check 'ledger persistence: round-trip, append and delete-when-empty' {
        $ledgerPath = Join-Path $tempRoot 'acl-ledger.json'
        $missing = Read-CoworkerAclLedger -Path $ledgerPath
        Expect (-not $missing.Exists -and @($missing.Entries).Count -eq 0) 'missing ledger not empty'
        Write-CoworkerAclLedger -Entries @($added) -Path $ledgerPath
        $one = Read-CoworkerAclLedger -Path $ledgerPath
        Expect ($one.Exists -and @($one.Entries).Count -eq 1 -and $one.Entries[0].Id -eq 'a1' -and [int]$one.Entries[0].Rights -eq $readNoSync) 'round-trip lost data'
        Save-CoworkerAclLedger -Entries (@($one.Entries) + @($merged)) -Path $ledgerPath
        Expect (@((Read-CoworkerAclLedger -Path $ledgerPath).Entries).Count -eq 2) 'append lost an entry'
        Save-CoworkerAclLedger -Entries @() -Path $ledgerPath
        Expect (-not (Test-Path -LiteralPath $ledgerPath)) 'empty ledger left on disk'
    }
    Check 'ledger persistence: malformed ledgers are refused' {
        $badPath = Join-Path $tempRoot 'bad-ledger.json'
        foreach ($text in '{not json', '{"version":1}', '{"version":1,"entries":"x"}', '{"version":1,"entries":[1]}') {
            [IO.File]::WriteAllText($badPath, $text)
            $threw = $false
            try { Read-CoworkerAclLedger -Path $badPath | Out-Null } catch { $threw = $true }
            Expect $threw "malformed ledger accepted: $text"
        }
    }

    # --- Destination preflight ----------------------------------------------
    $destinationBase = @{
        AppRoot             = 'C:\Program Files\CLIProxyAPI\cpa-usage-keeper-coworker'
        ConfigRoot          = 'C:\Users\FixtureUser\.cpa-usage-keeper-coworker'
        MainSqlitePath      = 'C:\Users\FixtureUser\.cpa-usage-keeper\app.db'
        IncumbentAppRoot    = 'C:\Program Files\CLIProxyAPI\cpa-usage-keeper'
        IncumbentWorkDir    = 'C:/Users/FixtureUser/.cpa-usage-keeper'
        IncumbentAppPort    = '8318'
        CoworkerPort        = 8319
        PortInUse           = $false
        FreeBytes           = 10GB
        RequiredBytes       = 1GB
        FreeBytesKnown      = $true
    }
    function Test-Destination {
        param([hashtable] $Set = @{})
        $arguments = $destinationBase.Clone()
        foreach ($key in $Set.Keys) { $arguments[$key] = $Set[$key] }
        return Test-CoworkerDestination @arguments
    }
    Check 'destination: the standard layout passes' {
        $r = Test-Destination
        Expect ($r.Ok -and @($r.Warnings).Count -eq 0) ($r.Failures -join '; ')
    }
    $destinationFailures = [ordered]@{
        'app root inside the incumbent root'   = @{ AppRoot = 'C:\Program Files\CLIProxyAPI\cpa-usage-keeper\coworker' }
        'config root inside incumbent WORK_DIR' = @{ ConfigRoot = 'C:\Users\FixtureUser\.cpa-usage-keeper\coworker' }
        'app and config roots overlap'         = @{ AppRoot = 'C:\Users\FixtureUser\.cpa-usage-keeper-coworker\bin' }
        'incumbent port equals coworker port'  = @{ IncumbentAppPort = '8319' }
        'incumbent port missing'               = @{ IncumbentAppPort = '' }
        'incumbent port zero'                  = @{ IncumbentAppPort = '0' }
        'incumbent port negative'              = @{ IncumbentAppPort = '-1' }
        'incumbent port above 65535'           = @{ IncumbentAppPort = '70000' }
        'coworker port in use'                 = @{ PortInUse = $true }
    }
    foreach ($destinationKey in $destinationFailures.Keys) {
        Check "destination: refused when $destinationKey" {
            $r = Test-Destination -Set $destinationFailures[$destinationKey]
            Expect (-not $r.Ok -and $r.Failure) 'unsafe destination accepted'
        }
    }
    Check 'destination: location findings are left to the location risk helpers, so the destination adds no warning for them' {
        $r = Test-Destination -Set @{ ConfigRoot = 'C:\.cpa-usage-keeper-coworker'; MainSqlitePath = 'D:\data\app.db'; IncumbentWorkDir = '' }
        Expect ($r.Ok) ($r.Failures -join '; ')
        Expect (@($r.Warnings).Count -eq 0) "destination added location warnings: $(@($r.Warnings | ForEach-Object { $_.Key }) -join ', ')"
    }
    $destinationWarnings = [ordered]@{
        'free space below main db size'      = @{ FreeBytes = 1MB ; Key = 'loc.warn.freeSpace' }
        'free space not measurable'          = @{ FreeBytesKnown = $false ; Key = 'loc.warn.freeSpaceUnknown' }
    }
    foreach ($destinationKey in $destinationWarnings.Keys) {
        Check "destination: warns but passes when $destinationKey" {
            $expected = $destinationWarnings[$destinationKey]
            $overrides = @{}
            foreach ($key in $expected.Keys) { if ($key -ne 'Key') { $overrides[$key] = $expected[$key] } }
            $r = Test-Destination -Set $overrides
            Expect $r.Ok ($r.Failures -join '; ')
            Expect (@($r.Warnings | Where-Object { $_.Key -ceq $expected.Key }).Count -eq 1) "no $($expected.Key) warning"
        }
    }

    # --- Protected directory shape ------------------------------------------
    $protectedInheritance = [int]([System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit)
    $fullControlRights = [int][System.Security.AccessControl.FileSystemRights]::FullControl
    $modifyRights = [int][System.Security.AccessControl.FileSystemRights]::Modify
    function New-DirectoryAce {
        param(
            [string] $Sid,
            [string] $Type = 'Allow',
            [int] $Rights = $fullControlRights,
            [int] $Inheritance = $protectedInheritance,
            [int] $Propagation = 0,
            [bool] $IsInherited = $false
        )
        [pscustomobject]@{ Sid = $Sid; Type = $Type; Rights = $Rights; Inheritance = $Inheritance; Propagation = $Propagation; IsInherited = $IsInherited }
    }
    $secureDirectoryAces = @((New-DirectoryAce 'S-1-5-18'), (New-DirectoryAce 'S-1-5-32-544'))
    Check 'protected directory: exactly SYSTEM and Administrators FullControl is reusable' {
        $r = Test-CoworkerProtectedDirectoryShape -AreAccessRulesProtected $true -Aces $secureDirectoryAces
        Expect $r.Ok $r.Reason
    }
    Check 'protected directory: any broader, inheriting or differently shaped DACL is refused' {
        $usersAce = New-DirectoryAce 'S-1-5-32-545'
        $denyAdmins = @((New-DirectoryAce 'S-1-5-18'), (New-DirectoryAce 'S-1-5-32-544' -Type 'Deny'))
        $modifyAdmins = @((New-DirectoryAce 'S-1-5-18'), (New-DirectoryAce 'S-1-5-32-544' -Rights $modifyRights))
        $inheritedAdmins = @((New-DirectoryAce 'S-1-5-18'), (New-DirectoryAce 'S-1-5-32-544' -IsInherited $true))
        $objectOnlyAdmins = @((New-DirectoryAce 'S-1-5-18'), (New-DirectoryAce 'S-1-5-32-544' -Inheritance 2))
        $cases = [ordered]@{
            'unprotected DACL'            = @{ Protected = $false; Aces = $secureDirectoryAces }
            'extra Users entry'           = @{ Protected = $true; Aces = @($secureDirectoryAces + $usersAce) }
            'deny entry'                  = @{ Protected = $true; Aces = $denyAdmins }
            'Modify instead of FullControl' = @{ Protected = $true; Aces = $modifyAdmins }
            'inherited entry'             = @{ Protected = $true; Aces = $inheritedAdmins }
            'object-only inheritance'     = @{ Protected = $true; Aces = $objectOnlyAdmins }
            'SYSTEM entry missing'        = @{ Protected = $true; Aces = @((New-DirectoryAce 'S-1-5-32-544')) }
            'no entries'                  = @{ Protected = $true; Aces = @() }
        }
        foreach ($name in $cases.Keys) {
            $r = Test-CoworkerProtectedDirectoryShape -AreAccessRulesProtected $cases[$name].Protected -Aces $cases[$name].Aces
            Expect (-not $r.Ok) "accepted: $name"
        }
    }
    Check 'protected directory: DACL built first, directory created with it in one call, then read back; no Set-Acl' {
        $common = Get-Content -LiteralPath (Join-Path $windowsDir 'CoworkerKeeper.Common.ps1') -Raw
        $securityAt = $common.IndexOf('function New-CoworkerProtectedDirectorySecurity {')
        $fnAt = $common.IndexOf('function New-CoworkerProtectedDirectory {')
        $nextFnAt = $common.IndexOf('function Assert-CoworkerFileNotInUse', $fnAt)
        $builtAt = $common.IndexOf('$sec = New-CoworkerProtectedDirectorySecurity', $fnAt)
        $createAt = $common.IndexOf('[System.IO.FileSystemAclExtensions]::Create([System.IO.DirectoryInfo]::new($Path), $sec)', $fnAt)
        $readBackAt = $common.IndexOf('Assert-CoworkerProtectedDirectoryAtPath -Path $Path', $fnAt)
        Expect ($securityAt -gt 0 -and $fnAt -gt $securityAt -and $builtAt -gt $fnAt -and $createAt -gt $builtAt -and $readBackAt -gt $createAt -and $readBackAt -lt $nextFnAt) 'protected directory is not built, created with its DACL, then read back in that order'
        $helpers = $common.Substring($securityAt, $nextFnAt - $securityAt)
        Expect ($helpers -notmatch 'Set-Acl') 'protected directory helpers still rewrite a DACL with Set-Acl'
    }

    # --- State folder repair -------------------------------------------------
    Check 'state root repair: each condition alone refuses; the owner-shaped folder passes' {
        $allowedOwners = @('S-1-5-18', 'S-1-5-32-544', 'S-1-5-21-1-2-3-1001')
        $ownerShaped = @{
            IsStateRoot = $true; IsLinkOrReparse = $false; AreAccessRulesProtected = $false
            HasDirectFiles = $false; OwnerSid = 'S-1-5-32-544'; AllowedOwnerSids = $allowedOwners
        }
        Expect (Test-CoworkerStateRootRepairable @ownerShaped).Ok 'owner-shaped state folder is refused'
        $refusals = @{
            'not the state root'   = @{ IsStateRoot = $false }
            'a link or junction'   = @{ IsLinkOrReparse = $true }
            'an explicit DACL'     = @{ AreAccessRulesProtected = $true }
            'a file directly inside' = @{ HasDirectFiles = $true }
            'a foreign owner'      = @{ OwnerSid = 'S-1-5-21-9-9-9-1002' }
        }
        foreach ($name in $refusals.Keys) {
            $case = @{} + $ownerShaped
            foreach ($key in $refusals[$name].Keys) { $case[$key] = $refusals[$name][$key] }
            Expect (-not (Test-CoworkerStateRootRepairable @case).Ok) "accepted: $name"
        }
    }
    Check 'state root repair (Windows): inherited owner-shaped folder is repaired with its staging subfolder; other shapes stay unchanged' {
        if (-not $IsWindows) { return }
        $repairRoot = Join-Path $tempRoot 'state-repair'
        $ownerShaped = Join-Path $repairRoot 'owner-shaped'
        $stagingChild = Join-Path $ownerShaped 'maintenance-staging'
        New-Item -ItemType Directory -Path $stagingChild -Force | Out-Null
        $isElevated = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
        try {
            Repair-CoworkerStateRoot -Path $ownerShaped -StateRoot $ownerShaped
            Assert-CoworkerProtectedDirectoryAtPath -Path $ownerShaped
            # The child inherits the protected shape, which drops a non-elevated user's own access to it.
            if ($isElevated) {
                $childRules = @((Get-Acl -LiteralPath $stagingChild).GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]))
                $seen = @($childRules | ForEach-Object { '{0} inherited={1}' -f $_.IdentityReference.Value, $_.IsInherited }) -join '; '
                $inherited = @($childRules | Where-Object IsInherited | ForEach-Object { $_.IdentityReference.Value } | Sort-Object -Unique) -join ','
                Expect ($inherited -ceq 'S-1-5-18,S-1-5-32-544') "staging subfolder did not inherit the protected shape: $seen"
            }
        }
        finally { icacls.exe $ownerShaped /reset /T /C | Out-Null }

        $withFile = Join-Path $repairRoot 'with-file'
        New-Item -ItemType Directory -Path $withFile -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $withFile 'stray.txt'), 'x')
        $sddlBefore = (Get-Acl -LiteralPath $withFile).Sddl
        Repair-CoworkerStateRoot -Path $withFile -StateRoot $withFile
        Expect ((Get-Acl -LiteralPath $withFile).Sddl -ceq $sddlBefore) 'folder with a file was rewritten'

        $otherGrant = Join-Path $repairRoot 'other-grant'
        New-Item -ItemType Directory -Path $otherGrant -Force | Out-Null
        $grant = [System.Security.AccessControl.DirectorySecurity]::new()
        $grant.SetAccessRuleProtection($true, $false)
        $grant.AddAccessRule([System.Security.AccessControl.FileSystemAccessRule]::new(
            [System.Security.Principal.WindowsIdentity]::GetCurrent().User, 'FullControl',
            ([System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit),
            [System.Security.AccessControl.PropagationFlags]::None, 'Allow'))
        Set-Acl -LiteralPath $otherGrant -AclObject $grant
        $sddlBefore = (Get-Acl -LiteralPath $otherGrant).Sddl
        Repair-CoworkerStateRoot -Path $otherGrant -StateRoot $otherGrant
        Expect ((Get-Acl -LiteralPath $otherGrant).Sddl -ceq $sddlBefore) 'explicitly protected folder was rewritten'

        $notRoot = Join-Path $repairRoot 'not-root'
        New-Item -ItemType Directory -Path $notRoot -Force | Out-Null
        $sddlBefore = (Get-Acl -LiteralPath $notRoot).Sddl
        Repair-CoworkerStateRoot -Path $notRoot -StateRoot (Join-Path $repairRoot 'elsewhere')
        Expect ((Get-Acl -LiteralPath $notRoot).Sddl -ceq $sddlBefore) 'a folder that is not the state root was rewritten'
    }
    Check 'state root repair: the staging root creates the state root protected before maintenance-staging' {
        $manage = Get-Content -LiteralPath (Join-Path $windowsDir 'Manage-CoworkerKeeper.ps1') -Raw
        $fnAt = $manage.IndexOf('function Get-CoworkerMaintenanceStagingRoot {')
        $nextFnAt = $manage.IndexOf('function Get-CoworkerRequiredInventoryKeys', $fnAt)
        $body = $manage.Substring($fnAt, $nextFnAt - $fnAt)
        $protectAt = $body.IndexOf('New-CoworkerProtectedDirectory -Path $script:CoworkerProtectedStateRoot')
        $stagingAt = $body.IndexOf("'maintenance-staging'")
        Expect ($fnAt -gt 0 -and $protectAt -gt 0 -and $stagingAt -gt $protectAt) 'staging root does not protect the state root before creating maintenance-staging'
    }
    Check 'state root repair: an existing folder is repaired before its read-back check' {
        $common = Get-Content -LiteralPath (Join-Path $windowsDir 'CoworkerKeeper.Common.ps1') -Raw
        $fnAt = $common.IndexOf('function New-CoworkerProtectedDirectory {')
        $nextFnAt = $common.IndexOf('function Assert-CoworkerFileNotInUse', $fnAt)
        $body = $common.Substring($fnAt, $nextFnAt - $fnAt)
        $repairAt = $body.IndexOf('Repair-CoworkerStateRoot -Path $Path')
        $readBackAt = $body.IndexOf('Assert-CoworkerProtectedDirectoryAtPath -Path $Path')
        Expect ($repairAt -gt 0 -and $readBackAt -gt $repairAt) 'existing folder is not repaired before the read-back check'
    }

    # --- Operation journal --------------------------------------------------
    Check 'journal: fields, entries and operation-aware guidance' {
        $journalPath = Join-Path $tempRoot 'install-journal.txt'
        [IO.File]::WriteAllText($journalPath, "operation=install`nstarted=x`nstatus=in-progress`nincumbent-ace-added=C:\db`n")
        $journal = Get-CoworkerJournal -Path $journalPath
        Expect ($journal.Operation -eq 'install' -and $journal.Status -eq 'in-progress' -and @($journal.Entries).Count -eq 4) 'journal not parsed'
        Expect ((Get-CoworkerJournalGuidance -Journal $journal) -match 'Resolve every entry') 'install guidance missing'
        Expect ((Get-CoworkerJournalGuidance -Journal ([pscustomobject]@{ Operation = 'upgrade' })) -match 'RecoverInterrupted') 'upgrade guidance missing'
    }
    Check 'journal: malformed or incomplete journals are refused' {
        $journalPath = Join-Path $tempRoot 'bad-journal.txt'
        foreach ($text in '', "operation=install`n", "status=in-progress`n", "operation=install`nstatus=x`nno separator`n") {
            [IO.File]::WriteAllText($journalPath, $text)
            $threw = $false
            try { Get-CoworkerJournal -Path $journalPath | Out-Null } catch { $threw = $true }
            Expect $threw "malformed journal accepted: $($text -replace "`n", '\n')"
        }
    }

    # --- Directory grant planning, ledger intent and gate helpers -----------
    $syncBitForPlan = [int][System.Security.AccessControl.FileSystemRights]::Synchronize
    $modifyNoSync = [int][System.Security.AccessControl.FileSystemRights]::Modify -band (-bnot $syncBitForPlan)
    $containerObject = [System.Security.AccessControl.InheritanceFlags]'ContainerInherit,ObjectInherit'
    $objectOnly = [System.Security.AccessControl.InheritanceFlags]'ObjectInherit'
    Check 'grant plan: no existing ACE is an added grant with the exact expected post-state' {
        $plan = New-CoworkerDirectoryGrantPlan -BeforeAces @() -Rights 'Modify' -Inheritance $containerObject
        Expect (-not $plan.Covered -and $plan.Kind -eq 'added' -and $null -eq $plan.PriorRights) "kind $($plan.Kind)"
        Expect ($plan.ExpectedRights -eq $modifyNoSync -and @($plan.ExpectedAces).Count -eq 1) 'expected post-state wrong'
    }
    Check 'grant plan: an existing full grant with container+object inheritance is covered' {
        $plan = New-CoworkerDirectoryGrantPlan -BeforeAces @(Ace $modifyNoSync 3 0) -Rights 'Modify' -Inheritance $containerObject
        Expect $plan.Covered 'covering grant not recognized as covered'
    }
    Check 'grant plan: inherit-only propagation and partial rights do not count as coverage' {
        $inheritOnly = New-CoworkerDirectoryGrantPlan -BeforeAces @(Ace $modifyNoSync 3 2) -Rights 'Modify' -Inheritance $containerObject
        Expect (-not $inheritOnly.Covered -and $inheritOnly.Kind -eq 'added') 'inherit-only ACE counted as coverage'
        $partial = New-CoworkerDirectoryGrantPlan -BeforeAces @(Ace $readNoSync 3 0) -Rights 'Modify' -Inheritance $containerObject
        Expect (-not $partial.Covered -and $partial.Kind -eq 'merged') 'partial read counted as Modify coverage'
    }
    Check 'grant plan: a same-shape explicit ACE is merged and its prior mask recorded' {
        $plan = New-CoworkerDirectoryGrantPlan -BeforeAces @(Ace $readNoSync 3 0) -Rights 'Modify' -Inheritance $containerObject
        Expect ($plan.Kind -eq 'merged' -and $plan.PriorRights -eq $readNoSync) 'prior mask not recorded'
        Expect ($plan.ExpectedRights -eq ($readNoSync -bor $modifyNoSync)) 'merged expected rights wrong'
        Expect (@($plan.ExpectedAces).Count -eq 1 -and $plan.ExpectedAces[0].Rights -eq ($readNoSync -bor $modifyNoSync)) 'merged post-state wrong'
    }
    Check 'grant plan: unrelated ACEs of the same SID survive into the expected post-state' {
        $plan = New-CoworkerDirectoryGrantPlan -BeforeAces @(Ace $readNoSync 1 0) -Rights 'Modify' -Inheritance $containerObject
        Expect (@($plan.ExpectedAces).Count -eq 2 -and $plan.Kind -eq 'added') 'unrelated ACE dropped or grant mis-kinded'
    }
    Check 'grant plan: incumbent read reaches direct child files only (ObjectInherit + NoPropagateInherit)' {
        $plan = New-CoworkerDirectoryGrantPlan -BeforeAces @() -Rights 'Read' -Inheritance $objectOnly -Propagation 'NoPropagateInherit'
        $expectedInheritance = [int][System.Security.AccessControl.InheritanceFlags]::ObjectInherit
        $expectedPropagation = [int][System.Security.AccessControl.PropagationFlags]::NoPropagateInherit
        Expect ($plan.ExpectedAces[0].Inheritance -eq $expectedInheritance -and $plan.ExpectedAces[0].Propagation -eq $expectedPropagation) "shape $($plan.ExpectedAces[0].Inheritance)/$($plan.ExpectedAces[0].Propagation) is not direct-child-only"
        Expect (-not ($plan.ExpectedAces[0].Inheritance -band [int][System.Security.AccessControl.InheritanceFlags]::ContainerInherit)) 'container inheritance would reach subfolders'
    }
    Check 'grant plan: a propagating ObjectInherit ACE does not cover the direct-child-only shape' {
        $propagating = New-CoworkerDirectoryGrantPlan -BeforeAces @(Ace $readNoSync 2 0) -Rights 'Read' -Inheritance $objectOnly -Propagation 'NoPropagateInherit'
        Expect (-not $propagating.Covered -and $propagating.Kind -eq 'added') 'wider propagating ACE counted as direct-child coverage'
    }
    Check 'grant plan: two same-shape explicit ACEs are ambiguous and refused' {
        $threw = $false
        try { New-CoworkerDirectoryGrantPlan -BeforeAces @((Ace $readNoSync 3 0), (Ace $writeData 3 0)) -Rights 'Modify' -Inheritance $containerObject | Out-Null } catch { $threw = $true }
        Expect $threw 'ambiguous same-shape ACEs were granted over'
    }
    Check 'grant intent: a ledger entry written before a failed Set-Acl decides as a no-op' {
        $plan = New-CoworkerDirectoryGrantPlan -BeforeAces @() -Rights 'Modify' -Inheritance $containerObject
        $intent = [pscustomobject]@{ Kind = $plan.Kind; Rights = $plan.ExpectedRights; Inheritance = 3; Propagation = 0; PriorRights = $plan.PriorRights }
        Expect ((Get-CoworkerAclLedgerDecision -Entry $intent -LiveAces @()) -eq 'NoOp') 'untouched DACL not a no-op'
        $mergedPlan = New-CoworkerDirectoryGrantPlan -BeforeAces @(Ace $readNoSync 3 0) -Rights 'Modify' -Inheritance $containerObject
        $mergedIntent = [pscustomobject]@{ Kind = $mergedPlan.Kind; Rights = $mergedPlan.ExpectedRights; Inheritance = 3; Propagation = 0; PriorRights = $mergedPlan.PriorRights }
        Expect ((Get-CoworkerAclLedgerDecision -Entry $mergedIntent -LiveAces @(Ace $readNoSync 3 0)) -eq 'NoOp') 'untouched merged DACL not a no-op'
    }
    Check 'grant verification: the applied post-state reverts exactly through the ledger' {
        $plan = New-CoworkerDirectoryGrantPlan -BeforeAces @() -Rights 'Modify' -Inheritance $containerObject
        Expect (Test-CoworkerAclStateEqual -A $plan.ExpectedAces -B $plan.ExpectedAces) 'state not equal to itself'
        Expect (-not (Test-CoworkerAclStateEqual -A @() -B $plan.ExpectedAces)) 'missing ACE compared equal'
        $entry = [pscustomobject]@{ Kind = 'added'; Rights = $plan.ExpectedRights; Inheritance = 3; Propagation = 0; PriorRights = $null }
        Expect ((Get-CoworkerAclLedgerDecision -Entry $entry -LiveAces $plan.ExpectedAces) -eq 'Remove') 'applied grant not removable'
    }
    Check 'child read: covered, inherited and protected-without-read decisions' {
        Expect ((Get-CoworkerChildReadDecision -AreAccessRulesProtected $false -HasReadAccess $true) -eq 'Covered') 'readable child not covered'
        Expect ((Get-CoworkerChildReadDecision -AreAccessRulesProtected $false -HasReadAccess $false) -eq 'Inherits') 'unprotected child not inheriting'
        Expect ((Get-CoworkerChildReadDecision -AreAccessRulesProtected $true -HasReadAccess $false) -eq 'FailClosed') 'protected child not failed closed'
        Expect ((Get-CoworkerChildReadDecision -AreAccessRulesProtected $true -HasReadAccess $true) -eq 'Covered') 'protected readable child not covered'
    }
    Check 'ledger revert: a directory removed by uninstall is already resolved' {
        $gone = [pscustomobject]@{ Path = (Join-Path $tempRoot 'removed-dir'); Sid = 'S-1-5-80-1'; Rights = $modifyNoSync; Inheritance = 3; Propagation = 0; PriorRights = $null; Kind = 'added' }
        Expect ((Invoke-CoworkerAclLedgerRevert -Entry $gone) -eq 'NoOp') 'missing directory not treated as resolved'
    }
    Check 'incumbent port: derived from APP_PORT with the preflight rules' {
        Expect ((Get-CoworkerIncumbentAppPort -Entries @{ 'APP_PORT' = '8318' }) -eq 8318) 'APP_PORT 8318 not derived'
        Expect ((Get-CoworkerIncumbentAppPort -Entries @{ 'app_port' = ' 8320 ' }) -eq 8320) 'case or whitespace not handled'
    }
    Check 'incumbent port: missing, non-numeric, out-of-range or coworker-port values are refused' {
        foreach ($entries in @(@{}, @{ 'APP_PORT' = '' }, @{ 'APP_PORT' = 'abc' }, @{ 'APP_PORT' = '0' }, @{ 'APP_PORT' = '70000' }, @{ 'APP_PORT' = '8319' })) {
            $threw = $false
            try { Get-CoworkerIncumbentAppPort -Entries $entries | Out-Null } catch { $threw = $true }
            Expect $threw "accepted: $($entries | Out-String)"
        }
    }
    Check 'WinSW definition: exactly one autoRefresh=false under service is accepted' {
        $xmlPath = Join-Path $tempRoot 'winsw-good.xml'
        [IO.File]::WriteAllText($xmlPath, "<service><id>x</id><autoRefresh>false</autoRefresh></service>")
        Assert-CoworkerWinSwAutoRefreshDisabled -XmlPath $xmlPath
    }
    Check 'WinSW definition: true, duplicate, nested, missing, malformed and absent files are refused' {
        $cases = [ordered]@{
            'true'      = '<service><autoRefresh>true</autoRefresh></service>'
            'duplicate' = '<service><autoRefresh>false</autoRefresh><autoRefresh>false</autoRefresh></service>'
            'nested'    = '<service><x><autoRefresh>false</autoRefresh></x></service>'
            'missing'   = '<service><id>x</id></service>'
            'malformed' = '<service><autoRefresh>false</service>'
        }
        foreach ($name in $cases.Keys) {
            $xmlPath = Join-Path $tempRoot "winsw-$name.xml"
            [IO.File]::WriteAllText($xmlPath, $cases[$name])
            $threw = $false
            try { Assert-CoworkerWinSwAutoRefreshDisabled -XmlPath $xmlPath } catch { $threw = $true }
            Expect $threw "accepted: $name"
        }
        $threw = $false
        try { Assert-CoworkerWinSwAutoRefreshDisabled -XmlPath (Join-Path $tempRoot 'winsw-absent.xml') } catch { $threw = $true }
        Expect $threw 'absent definition accepted'
    }
    Check 'static: the grant writes its ledger intent before the DACL is set' {
        $common = Get-Content -LiteralPath (Join-Path $windowsDir 'CoworkerKeeper.Common.ps1') -Raw
        $grantAt = $common.IndexOf('function Grant-CoworkerDirectoryAccess')
        $ledgerAt = $common.IndexOf('Write-CoworkerAclLedger -Entries (@($ledger.Entries) + @($ledgerEntry))', $grantAt)
        $setAt = $common.IndexOf('Set-Acl -LiteralPath $Path -AclObject $acl', $grantAt)
        Expect ($grantAt -gt 0 -and $ledgerAt -gt $grantAt -and $setAt -gt $ledgerAt) 'ledger intent does not precede Set-Acl'
    }
    Check 'static: installer publishes only re-proven staged bytes and mutates ACLs only through the grant' {
        $source = Get-Content -LiteralPath (Join-Path $windowsDir 'Install-CoworkerKeeper.ps1') -Raw
        Expect ((@([regex]::Matches($source, 'Get-FileHash -LiteralPath \$extractedExe\.FullName')).Count -ge 2)) 'staged binary not re-hashed before publish'
        Expect ($source -notmatch 'Set-Acl') 'installer mutates a DACL directly'
        Expect ($source.Contains('Grant-CoworkerDirectoryAccess -Path $incumbentDbDir -Rights ''Read'' -Inheritance ''ObjectInherit'' -Propagation ''NoPropagateInherit''')) 'incumbent grant not routed through the ledgered direct-child grant'
    }
    Check 'static: deployment gate derives the incumbent port and checks each database file' {
        $source = Get-Content -LiteralPath (Join-Path $windowsDir 'Test-CoworkerKeeperDeployment.ps1') -Raw
        Expect ($source -notmatch '-Port 8318') 'hardcoded incumbent port remains'
        foreach ($marker in 'Get-CoworkerIncumbentAppPort', 'Assert-CoworkerWinSwAutoRefreshDisabled', 'Test-CoworkerFileReadGranted') {
            Expect ($source.Contains($marker)) "'$marker' missing"
        }
    }

    # --- Static script contracts --------------------------------------------
    $scriptNames = @($script:CoworkerManagedScriptNames)
    Check 'all nine managed scripts parse with the pwsh 7 parser' {
        Expect ($scriptNames.Count -eq 9) "managed inventory has $($scriptNames.Count) scripts"
        foreach ($name in $scriptNames) {
            $errors = $null
            [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $windowsDir $name), [ref]$null, [ref]$errors) | Out-Null
            Expect (@($errors).Count -eq 0) "$name has parse errors: $(@($errors) | ForEach-Object Message)"
        }
    }
    Check 'no script declares a [string] ManagementKey or LoginPassword parameter' {
        foreach ($name in $scriptNames) {
            $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $windowsDir $name), [ref]$null, [ref]$null)
            $parameters = $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.ParameterAst] }, $true)
            foreach ($parameter in $parameters) {
                if ($parameter.Name.VariablePath.UserPath -notin @('ManagementKey', 'LoginPassword')) { continue }
                Expect ($parameter.StaticType -eq [securestring]) "$name declares $($parameter.Name) as $($parameter.StaticType)"
            }
        }
    }
    Check 'Register: WinSW XML has autoRefresh=false and no onfailure; SCM actions end in none' {
        $source = Get-Content -LiteralPath (Join-Path $windowsDir 'Register-CoworkerKeeperService.ps1') -Raw
        Expect ($source -match '<autoRefresh>false</autoRefresh>') 'autoRefresh=false missing'
        Expect ($source -notmatch '<onfailure') 'WinSW onfailure still present'
        Expect ($source -match 'actions= restart/10000/restart/30000/none/0\s') 'terminal none/0 missing from sc.exe failure'
        Expect ($source -match 'Test-CoworkerScFailureShape') 'failure actions not verified'
        Expect ($source -match '\$binPath = "`"\$winswExe`""') 'PathName not quoted'
        Expect ($source -match 'Assert-CoworkerRegisteredService -ExpectedPathName \$binPath') 'PathName/StartName not verified'
    }
    Check 'Register: foreign rules only warn and the own rule is always ensured' {
        $source = Get-Content -LiteralPath (Join-Path $windowsDir 'Register-CoworkerKeeperService.ps1') -Raw
        Expect ($source -match 'if \(-not \$OwnedByCaller\) \{\s*Write-CoworkerForeignExposureWarning') 'foreign exposure warning missing or not limited to standalone runs'
        Expect ($source -match 'Invoke-CoworkerOwnedFirewallRuleEnsure') 'own rule not ensured through the shared helper'
        Expect ($source -match 'Undo-CoworkerOwnedFirewallRuleEnsure') 'own rule claims not unwound on failure'
        foreach ($file in @('Register-CoworkerKeeperService.ps1', 'CoworkerKeeper.Common.ps1')) {
            $text = Get-Content -LiteralPath (Join-Path $windowsDir $file) -Raw
            Expect (-not $text.Contains('Port already allowed by an existing firewall rule')) "$file still skips the own rule when another rule covers the port"
            Expect ($text -notmatch 'elseif \(Test-CoworkerPortCovered') "$file still branches on foreign coverage"
        }
    }
    Check 'linked Main database: the installer and gates act on the real database file and its folder' {
        $installSource = Get-Content -LiteralPath (Join-Path $windowsDir 'Install-CoworkerKeeper.ps1') -Raw
        Expect ($installSource -match '\$mainDatabaseRealPath = Get-CoworkerPhysicalPath') 'real database path not resolved once'
        Expect ($installSource -match '\$mainDatabaseRealFolder = \[IO\.Path\]::GetDirectoryName\(\$mainDatabaseRealPath\)') 'real database folder not derived from the real path'
        Expect (-not ($installSource -match 'Split-Path -LiteralPath \$MainSqlitePath')) 'a folder is still derived from the typed path'
        Expect (-not ($installSource -match 'GetDirectoryName\(\$canonMain\)')) 'a folder is still derived from the typed path'
        Expect (-not ($installSource -match '@\(\$MainSqlitePath, ')) 'the grant and exclusion list still use the typed path'
        $gatesSource = Get-Content -LiteralPath (Join-Path $windowsDir 'Test-CoworkerKeeperDeployment.ps1') -Raw
        Expect (@([regex]::Matches($gatesSource, '\$mainDb = Get-CoworkerPhysicalPath')).Count -eq 2) 'gates do not resolve the Main database path before reading permissions'
    }
    Check 'Register -Commit: a failed restart-action set or check warns and still commits; a wrong start mode stops' {
        # Runs the real Register script in a child pwsh against a stub Common: sc.exe, SCM and CIM are stubbed.
        $commitDir = Join-Path $tempRoot ('register-commit-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $commitDir | Out-Null
        Copy-Item -LiteralPath (Join-Path $windowsDir 'Register-CoworkerKeeperService.ps1') -Destination $commitDir
        $stub = @'
$script:CoworkerServiceName = 'CPAUsageKeeperCoworker'
$script:CoworkerAppRoot = $PSScriptRoot
$script:CoworkerConfigRoot = $PSScriptRoot
function Assert-Pwsh7 { }
function Assert-Administrator { }
function Assert-CoworkerLocationsResolved { }
function Enter-CoworkerOperationLock { }
function Exit-CoworkerOperationLock { }
function Write-Step { param([string] $Text) }
function Get-CoworkerEnvPath { Join-Path $PSScriptRoot '.env' }
function Test-CoworkerServicePresence { 'Present' }
function Set-CoworkerServiceStartMode { param($ScStartMode) }
function Get-CoworkerServiceFailureActions { [pscustomobject]@{} }
function Test-CoworkerScFailureShape { param($Parsed, $ResetSeconds, $RestartDelaysMs) [pscustomobject]@{ Ok = ($env:STUB_SHAPE_OK -eq '1'); Failure = 'actions differ' } }
function Get-CimInstance { [CmdletBinding()] param($ClassName, $Filter) [pscustomobject]@{ StartMode = $env:STUB_START_MODE } }
function sc.exe {
    if ($args[0] -eq 'failure' -and $env:STUB_SC_RECORD) { Add-Content -LiteralPath $env:STUB_SC_RECORD -Value ($args -join ' ') }
    $global:LASTEXITCODE = [int]$env:STUB_SC_EXIT
}
'@
        Set-Content -LiteralPath (Join-Path $commitDir 'CoworkerKeeper.Common.ps1') -Value $stub -Encoding utf8
        $runCommit = {
            param([string] $ScExit, [string] $ShapeOk, [string] $StartMode)
            $env:STUB_SC_EXIT = $ScExit
            $env:STUB_SHAPE_OK = $ShapeOk
            $env:STUB_START_MODE = $StartMode
            $output = & ([Environment]::ProcessPath) -NoProfile -NonInteractive -File (Join-Path $commitDir 'Register-CoworkerKeeperService.ps1') -Commit 2>&1 | Out-String
            [pscustomobject]@{ Exit = $LASTEXITCODE; Output = $output }
        }
        $recordPath = Join-Path $commitDir 'sc-failure-calls.txt'
        $env:STUB_SC_RECORD = $recordPath
        $failedSc = & $runCommit '5' '1' 'Auto'
        Expect ($failedSc.Exit -eq 0) "failed sc.exe stopped the commit: exit $($failedSc.Exit) $($failedSc.Output)"
        Expect ($failedSc.Output -match 'WARN[^\r\n]*SCM failure actions') 'failed sc.exe printed no WARN line'
        Expect ($failedSc.Output.Contains('committed')) 'commit did not complete after the warning'
        $unverified = & $runCommit '0' '0' 'Auto'
        Expect ($unverified.Exit -eq 0 -and $unverified.Output -match 'WARN[^\r\n]*SCM failure actions') "unverified actions: exit $($unverified.Exit) $($unverified.Output)"
        Remove-Item -LiteralPath $recordPath -ErrorAction SilentlyContinue
        $clean = & $runCommit '0' '1' 'Auto'
        Expect ($clean.Exit -eq 0 -and $clean.Output -notmatch 'WARN') "clean commit warned: $($clean.Output)"
        $failureCalls = @(Get-Content -LiteralPath $recordPath -ErrorAction SilentlyContinue)
        Expect ($failureCalls.Count -eq 1) "sc.exe failure calls on commit: $($failureCalls.Count)"
        Expect ($failureCalls[0] -match 'reset=\s*(\d+)') "no reset in sc.exe failure call: $($failureCalls[0])"
        $resetSeconds = [uint32]$Matches[1]
        Expect ($failureCalls[0] -match 'actions=\s*(\S+)') "no actions in sc.exe failure call: $($failureCalls[0])"
        # sc.exe counts an action only when it reads a delay after the action word.
        $recordedTokens = @($Matches[1] -split '/')
        $recordedActions = @()
        for ($index = 0; $index -lt $recordedTokens.Count; $index++) {
            $type = switch ($recordedTokens[$index]) { 'run' { 3 } 'restart' { 1 } 'reboot' { 2 } default { 0 } }
            if ($index + 1 -lt $recordedTokens.Count -and $recordedTokens[$index + 1] -match '^\d+$') {
                $recordedActions += , @($type, [uint32]$recordedTokens[$index + 1])
                $index++
            }
        }
        $recordedBytes = New-FailureActionsBytes -Reset $resetSeconds -Actions $recordedActions
        $storedAsWritten = ConvertFrom-ScFailureActionsBinary -Bytes $recordedBytes
        $writtenShape = Test-CoworkerScFailureShape -Parsed $storedAsWritten -ResetSeconds 86400 -RestartDelaysMs @(10000, 30000)
        Expect $writtenShape.Ok "sc.exe wrote actions that fail the shape: $($writtenShape.Failure)"
        $manual = & $runCommit '0' '1' 'Manual'
        Expect ($manual.Exit -ne 0 -and $manual.Output.Contains('Commit verification failed')) "wrong start mode did not stop: exit $($manual.Exit)"
    }
    Check 'Deployment gate: SCM failure actions are a WARN, not a Gate' {
        $source = Get-Content -LiteralPath (Join-Path $windowsDir 'Test-CoworkerKeeperDeployment.ps1') -Raw
        Expect (-not ($source -match "Gate 'SCM failure actions")) 'SCM failure actions are still a Gate'
        Expect ($source -match 'WARN[^\r\n]*SCM failure actions') 'SCM failure actions do not warn'
    }
    Check 'firewall: own rule scope is compared as an address set and passed as token arrays' {
        $common = Get-Content -LiteralPath (Join-Path $windowsDir 'CoworkerKeeper.Common.ps1') -Raw
        $correctAt = $common.IndexOf('function Test-CoworkerOwnedFirewallRuleCorrect')
        $nextAt = $common.IndexOf("`nfunction ", $correctAt + 10)
        Expect ($correctAt -gt 0 -and $common.Substring($correctAt, $nextAt - $correctAt).Contains('Test-CoworkerRemoteAddressSetEqual')) 'set comparison missing'
        $ensureAt = $common.IndexOf('function Invoke-CoworkerOwnedFirewallRuleEnsure')
        Expect ($ensureAt -gt 0 -and @([regex]::Matches($common.Substring($ensureAt), '-RemoteAddress \(Get-CoworkerScopeTokens')).Count -ge 2) 'token array missing'
        foreach ($file in @('Register-CoworkerKeeperService.ps1', 'CoworkerKeeper.Common.ps1')) {
            $text = Get-Content -LiteralPath (Join-Path $windowsDir $file) -Raw
            Expect ($text -notmatch '-RemoteAddress \$script:CoworkerAllowedRemoteAddress') "$file passes a joined string to the firewall"
        }
    }
    Check 'firewall: no script blocks on foreign exposure' {
        foreach ($file in (Get-ChildItem -LiteralPath $windowsDir -Filter '*.ps1' -File)) {
            Expect (-not (Get-Content -LiteralPath $file.FullName -Raw).Contains('Assert-CoworkerNoForeignExposure')) "$($file.Name) still references Assert-CoworkerNoForeignExposure"
        }
    }
    Check 'Uninstall: finds the own rule by name only, removes it once from that lookup, decided by identity' {
        $path = Join-Path $windowsDir 'Uninstall-CoworkerKeeper.ps1'
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$null)
        $commands = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true))
        $lookups = @($commands | Where-Object { $_.GetCommandName() -eq 'Get-NetFirewallRule' })
        Expect ($lookups.Count -ge 1) 'no firewall rule lookup'
        foreach ($lookup in $lookups) {
            $names = @($lookup.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] } | ForEach-Object ParameterName)
            Expect ($names -contains 'Name' -and -not ($names | Where-Object { $_ -in @('DisplayName', 'Group', 'PolicyStore', 'Direction', 'Action', 'All') })) "lookup not by name only: $($lookup.Extent.Text)"
        }
        $removals = @($commands | Where-Object { $_.GetCommandName() -eq 'Remove-NetFirewallRule' })
        Expect ($removals.Count -eq 1) "Remove-NetFirewallRule count $($removals.Count)"
        $pipeline = $removals[0].Parent
        Expect ($pipeline -is [System.Management.Automation.Language.PipelineAst] -and $pipeline.PipelineElements.Count -eq 2 -and
            $pipeline.PipelineElements[0].Extent.Text -ceq '$rule') "removal not piped from the looked-up rule: $($pipeline.Extent.Text)"
        $source = Get-Content -LiteralPath $path -Raw
        Expect ($source -match '\$owned = Test-CoworkerFirewallRuleIdentity -Rule \$rule') 'removal not decided by the identity check'
        Expect ($source -notmatch 'Test-CoworkerFirewallRuleOwned') 'uninstall still uses the strict ownership check'
        Expect ($source.Contains("`$firewallState = 'Foreign'")) 'same-named foreign rule branch missing'
    }
    # Static: the order of Upgrade's steps around service downtime runs only on Windows; this pins that order.
    Check 'Upgrade: ensures the own firewall rule before downtime and before the gates' {
        $source = Get-Content -LiteralPath (Join-Path $windowsDir 'Upgrade-CoworkerKeeper.ps1') -Raw
        $ensureAt = $source.IndexOf('Invoke-CoworkerOwnedFirewallRuleEnsure')
        $disableAt = $source.IndexOf("Write-Step 'Disabling service before capturing recovery point'")
        $gateAt = $source.IndexOf("Test-CoworkerKeeperDeployment.ps1') @gateArguments")
        Expect ($ensureAt -gt 0 -and $ensureAt -lt $disableAt -and $disableAt -lt $gateAt) 'own rule not ensured before downtime and the gates'
        Expect ($source -match 'Undo-CoworkerOwnedFirewallRuleEnsure') 'a failed ensure is not unwound'
    }
    # Static: the order of Install's steps before the journal runs only on Windows; this pins that order.
    Check 'Install: secrets, preflight and approval all precede the journal' {
        $source = Get-Content -LiteralPath (Join-Path $windowsDir 'Install-CoworkerKeeper.ps1') -Raw
        $journalAt = $source.IndexOf("Start-CoworkerJournal -Operation 'install'")
        Expect ($journalAt -gt 0) 'journal start missing'
        foreach ($marker in "Read-Host 'CPA management key' -AsSecureString", 'Test-CoworkerDestination', 'Assert-CoworkerFirewallRuleNameAvailable', 'Write-CoworkerForeignExposureWarning', 'if (-not $ApproveIncumbentDirectoryRead)') {
            $at = $source.IndexOf($marker)
            Expect ($at -gt 0 -and $at -lt $journalAt) "'$marker' does not precede the journal"
        }
        Expect ($source -match 'New-CoworkerProtectedDirectory -Path \(Join-Path \$script:CoworkerAppRoot ''versions''\)') 'versions not created protected'
        Expect ($source -match 'Grant-CoworkerDirectoryAccess -Path \$incumbentDbDir') 'incumbent grant not written through the ledgered grant'
        Expect ($source -match 'Test-CoworkerKeeperDeployment\.ps1''\) -PricingModel \$PricingModel -BeforeCommit') 'pre-commit gate switch missing'
        Expect ($source -match 'Test-CoworkerFirewallRuleIdentity -Rule \$fwRule') 'compensation does not remove a drifted attempt-created rule by identity'
    }
    Check 'Deployment gate: firewall coverage is a WARN outside every Gate block and names the Public network' {
        $gatesPath = Join-Path $windowsDir 'Test-CoworkerKeeperDeployment.ps1'
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($gatesPath, [ref]$null, [ref]$null)
        $coverageCalls = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Test-CoworkerPortCovered' }, $true))
        Expect ($coverageCalls.Count -eq 1) "coverage probe calls: $($coverageCalls.Count)"
        $inGate = $false
        for ($node = $coverageCalls[0].Parent; $node; $node = $node.Parent) {
            if ($node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Gate') { $inGate = $true }
        }
        Expect (-not $inGate) 'firewall coverage is still a gate'
        $source = Get-Content -LiteralPath $gatesPath -Raw
        Expect ($source -match 'WARN[^\r\n]*Public network') 'coverage WARN does not name the Public network'
        Expect ($source.Contains('Domain and Private')) 'own rule gate does not name Domain and Private'
    }

    Check 'Deployment gate: identity, failure actions, exposure and ledger gates present' {
        $source = Get-Content -LiteralPath (Join-Path $windowsDir 'Test-CoworkerKeeperDeployment.ps1') -Raw
        foreach ($marker in 'Assert-CoworkerRegisteredService', 'Get-CoworkerServiceFailureActions', 'Test-CoworkerOwnedFirewallRuleCorrect', 'Read-CoworkerAclLedger', 'Get-CoworkerAclLedgerDecision') {
            Expect ($source.Contains($marker)) "'$marker' missing"
        }
        # Foreign rules are reported by a WARN line outside every Gate block, so they never fail the gates.
        $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $windowsDir 'Test-CoworkerKeeperDeployment.ps1'), [ref]$null, [ref]$null)
        $notices = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Get-CoworkerForeignExposureNotice' }, $true))
        Expect ($notices.Count -eq 1) "foreign exposure notice calls: $($notices.Count)"
        $inGate = $false
        for ($node = $notices[0].Parent; $node; $node = $node.Parent) {
            if ($node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Gate') { $inGate = $true }
        }
        Expect (-not $inGate) 'foreign exposure is still a gate'
    }
    # Static by necessity: Install, Upgrade and Rollback run their flows only on Windows, so these call
    # sites cannot be executed here. An AST walk pins every protected-directory call to its link stop-at;
    # the stop-at behavior itself is covered by the behavioral protected-directory checks.
    Check 'call sites: every protected directory created by Install, Upgrade and Rollback passes its link stop-at' {
        foreach ($name in 'Install-CoworkerKeeper.ps1', 'Upgrade-CoworkerKeeper.ps1', 'Rollback-CoworkerKeeper.ps1') {
            $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $windowsDir $name), [ref]$null, [ref]$null)
            $calls = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'New-CoworkerProtectedDirectory' }, $true))
            Expect ($calls.Count -gt 0) "$name creates no protected directory"
            foreach ($call in $calls) {
                $stopAt = @($call.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] -and $_.ParameterName -ceq 'ReparseCheckStopAt' })
                Expect ($stopAt.Count -eq 1) "$name line $($call.Extent.StartLineNumber) has no -ReparseCheckStopAt"
            }
        }
    }
    # Static: the switch's effect needs a Windows install run, so this pins how the guided controller wires it.
    Check 'Install: location warnings are suppressible by the guided controller, and only the installer owns the switch' {
        $path = Join-Path $windowsDir 'Install-CoworkerKeeper.ps1'
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$null)
        $names = @($ast.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
        Expect ($names -contains 'SuppressLocationWarnings') 'installer has no SuppressLocationWarnings switch'
        $writeWarnings = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'Write-Warning' }, $true))
        Expect ($writeWarnings.Count -gt 0) 'installer prints no warnings'
        foreach ($warning in $writeWarnings) {
            $guarded = $false
            for ($node = $warning.Parent; $null -ne $node; $node = $node.Parent) {
                if ($node -is [System.Management.Automation.Language.IfStatementAst] -and
                    $node.Clauses[0].Item1.Extent.Text -ceq '-not $SuppressLocationWarnings') { $guarded = $true; break }
            }
            Expect $guarded "installer Write-Warning at line $($warning.Extent.StartLineNumber) ignores -SuppressLocationWarnings"
        }
        # Static: the probes behind those warnings are skipped too, so a suppressed run does no ACL or link work.
        foreach ($probe in 'Get-CoworkerProfileListSnapshot', 'Get-CoworkerIncumbentRisks', 'Get-CoworkerAppRootRisks', 'Get-CoworkerConfigRootRisks', 'Get-CoworkerMainDatabaseRisks') {
            $calls = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq $probe }, $true))
            Expect ($calls.Count -gt 0) "installer does not call $probe"
            foreach ($call in $calls) {
                $guarded = $false
                for ($node = $call.Parent; $null -ne $node; $node = $node.Parent) {
                    if ($node -is [System.Management.Automation.Language.IfStatementAst] -and
                        $node.Clauses[0].Item1.Extent.Text -ceq '-not $SuppressLocationWarnings') { $guarded = $true; break }
                }
                Expect $guarded "$probe at line $($call.Extent.StartLineNumber) runs while -SuppressLocationWarnings is set"
            }
        }
    }
    # Static: the guard's position against the record write exists only inside Install's Windows flow.
    Check 'Install: foreign-overwrite guard runs before the locations record is written' {
        $install = Get-Content -LiteralPath (Join-Path $windowsDir 'Install-CoworkerKeeper.ps1') -Raw
        $guardAt = $install.IndexOf('Assert-CoworkerNoForeignOverwrite')
        $recordAt = $install.IndexOf('Write-CoworkerDeploymentLocations')
        Expect ($guardAt -gt 0 -and $guardAt -lt $recordAt) 'foreign-overwrite guard does not precede the record write'
    }
    # Static: the purge flow runs only on Windows, so this pins that the leaf guard precedes the recursive delete.
    Check 'Uninstall: purge refuses a config root without the coworker leaf before any recursive delete' {
        $source = Get-Content -LiteralPath (Join-Path $windowsDir 'Uninstall-CoworkerKeeper.ps1') -Raw
        $leafGuardAt = $source.IndexOf('-cne $script:CoworkerConfigRootLeaf')
        $recursiveDeleteAt = $source.IndexOf('-Recurse')
        Expect ($leafGuardAt -gt 0 -and $recursiveDeleteAt -gt $leafGuardAt) 'leaf guard does not precede the recursive purge'
    }
    # Static: Uninstall runs its removal only on Windows, so this pins that each recursive delete is preceded by
    # the deletion-target guard for the same path.
    Check 'Uninstall: every recursive delete is preceded by the deletion-target guard for the same path' {
        $path = Join-Path $windowsDir 'Uninstall-CoworkerKeeper.ps1'
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$null)
        $commands = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true))
        $guards = @($commands | Where-Object { $_.GetCommandName() -ceq 'Assert-CoworkerDeletionTarget' })
        $recursive = @($commands | Where-Object { $_.GetCommandName() -ceq 'Remove-Item' -and $_.Extent.Text -match '-Recurse\b' })
        Expect ($recursive.Count -ge 3) "recursive deletes found: $($recursive.Count)"
        foreach ($delete in $recursive) {
            $target = [regex]::Match($delete.Extent.Text, '-LiteralPath\s+(\S+)').Groups[1].Value
            $guarded = @($guards | Where-Object {
                    $_.Extent.StartOffset -lt $delete.Extent.StartOffset -and
                    ([regex]::Match($_.Extent.Text, '-Path\s+(\S+)').Groups[1].Value) -ceq $target
                })
            Expect ($guarded.Count -ge 1) "recursive delete of $target at line $($delete.Extent.StartLineNumber) has no deletion-target guard first"
        }
    }
    Check 'Uninstall: refuses on a journal, never deletes it, reverts through the ledger' {
        $source = Get-Content -LiteralPath (Join-Path $windowsDir 'Uninstall-CoworkerKeeper.ps1') -Raw
        $refuseAt = $source.IndexOf('Refusing to uninstall while the')
        $removeAt = $source.IndexOf("Write-Step 'Removing service'")
        Expect ($refuseAt -gt 0 -and $refuseAt -lt $removeAt) 'journal refusal does not precede removal'
        Expect ($source -notmatch 'Remove-Item[^\r\n]*journal') 'uninstall deletes a journal'
        Expect ($source -notmatch 'install-journal\.txt') 'uninstall still special-cases the journal file'
        Expect ($source -match 'Invoke-CoworkerAclLedgerRevert') 'ledger revert missing'
        Expect ($source -match 'Save-CoworkerAclLedger') 'unresolved ledger entries not persisted'
    }
    # --- Protected directory: parent resolution, redirects, staging capacity --
    Check 'parent directory resolves for a nested path' {
        $nested = Join-Path $tempRoot 'nested/deeper'
        Expect ((Get-CoworkerParentDirectory -Path $nested) -eq [IO.Path]::GetFullPath((Join-Path $tempRoot 'nested'))) 'parent of nested path wrong'
    }
    Check 'parent directory of a drive or filesystem root is empty' {
        Expect (-not (Get-CoworkerParentDirectory -Path ([IO.Path]::GetPathRoot($tempRoot)))) 'root reported a parent'
    }
    Check 'source: no Split-Path combines -LiteralPath with -Parent' {
        $offenders = @()
        foreach ($file in (Get-ChildItem -LiteralPath $windowsDir -Filter '*.ps1' -File)) {
            if ((Get-Content -LiteralPath $file.FullName -Raw) -match 'Split-Path\s+-LiteralPath[^\r\n]*-Parent') { $offenders += $file.Name }
        }
        Expect ($offenders.Count -eq 0) "Split-Path -LiteralPath -Parent in: $($offenders -join ', ')"
    }

    $redirectTarget = Join-Path $tempRoot 'redirect-target'
    New-Item -ItemType Directory -Path $redirectTarget | Out-Null
    $redirectLink = Join-Path $tempRoot 'redirect-link'
    New-Item -ItemType SymbolicLink -Path $redirectLink -Target $redirectTarget | Out-Null
    Check 'reparse guard accepts ordinary and not-yet-created paths' {
        Assert-CoworkerNoReparsePointOnPath -Path (Join-Path $redirectTarget 'child/grandchild')
    }
    Check 'reparse guard refuses a link anywhere on the path' {
        $refused = $false
        try { Assert-CoworkerNoReparsePointOnPath -Path (Join-Path $redirectLink 'versions') } catch { $refused = $true }
        Expect $refused 'link ancestor accepted'
    }
    Check 'protected directory refuses a link ancestor and creates nothing through it' {
        $refused = $false
        try { New-CoworkerProtectedDirectory -Path (Join-Path $redirectLink 'versions') | Out-Null } catch { $refused = $true }
        Expect $refused 'protected directory created through a link'
        Expect (-not (Test-Path -LiteralPath (Join-Path $redirectTarget 'versions'))) 'directory appeared behind the link'
    }
    Check 'staging capacity matches the Go rule ceil(1.25 x (db + wal))' {
        Expect ((Get-CoworkerRequiredStagingBytes -DatabaseBytes 1000) -eq 1250) '1000 bytes requires 1250'
        Expect ((Get-CoworkerRequiredStagingBytes -DatabaseBytes 1001) -eq 1252) '1251.25 must round up to 1252'
        Expect ((Get-CoworkerRequiredStagingBytes -DatabaseBytes 100 -WalBytes 23) -eq 154) 'WAL must be counted, SHM excluded'
        Expect ((Get-CoworkerRequiredStagingBytes -DatabaseBytes 0) -eq 0) 'empty database must need no space'
    }
    Check 'installer preflight sizes staging with the shared capacity rule' {
        $source = Get-Content -LiteralPath (Join-Path $windowsDir 'Install-CoworkerKeeper.ps1') -Raw
        $preflightStart = $source.IndexOf('$mainDatabaseBytes =')
        $preflightEnd = $source.IndexOf('$freeBytes = Get-CoworkerAvailableFreeBytes')
        Expect ($preflightStart -gt 0 -and $preflightEnd -gt $preflightStart) 'space preflight block not found'
        $preflight = $source.Substring($preflightStart, $preflightEnd - $preflightStart)
        Expect ($preflight -match 'Get-CoworkerRequiredStagingBytes') 'preflight does not use the shared rule'
        Expect ($preflight -notmatch '-shm') 'preflight still counts the SHM sidecar'
    }

    # Replaces Windows-only functions for one block, then restores the originals. The seams are
    # visible to the functions the block calls, so the Windows branches run on a Linux host.
    function Invoke-WithFunctionSeams {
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

    Check 'linked folder (Windows): a grant through a junction lands on the target and the ledger names the target' {
        if (-not $IsWindows) { return }
        $linkRoot = Join-Path $tempRoot 'link-grant'
        $target = Join-Path $linkRoot 'target'
        $junction = Join-Path $linkRoot 'junction'
        New-Item -ItemType Directory -Path $target -Force | Out-Null
        New-Item -ItemType Junction -Path $junction -Target $target | Out-Null
        $writtenLedger = [System.Collections.Generic.List[object]]::new()
        $savedAppRoot = $script:CoworkerAppRoot
        $savedIdentity = $script:CoworkerServiceIdentity
        try {
            $script:CoworkerAppRoot = $linkRoot
            $script:CoworkerServiceIdentity = 'BUILTIN\Users'
            # The ledger and journal are protected files that a non-elevated run cannot replace, so their writers are seamed.
            # The ACL change itself is real.
            Invoke-WithFunctionSeams -Seams @{
                'Read-CoworkerAclLedger'   = { [pscustomobject]@{ Path = ''; Version = 1; Entries = @(); Exists = $false } }
                'Write-CoworkerAclLedger'  = { param([object[]] $Entries = @(), [string] $Path) $writtenLedger.Clear(); $writtenLedger.AddRange([object[]]@($Entries)) }
                'Add-CoworkerJournalEntry' = { param([string] $Entry, [System.Collections.IDictionary] $Fields) }
            } -Body {
                Grant-CoworkerDirectoryAccess -Path $junction -Rights 'Read' -AclSnapshots ([System.Collections.Generic.List[object]]::new())
            }
            $physicalTarget = Get-CoworkerPhysicalPath -Path $target
            $targetGrant = Get-CoworkerSidAclState -Path $target -Sid 'S-1-5-32-545'
            Expect (@($targetGrant).Count -gt 0) 'the grant did not land on the target folder'
            Expect ($writtenLedger.Count -eq 1 -and $writtenLedger[0].Path -ieq $physicalTarget) "ledger names $(@($writtenLedger | ForEach-Object Path)), not the target $physicalTarget"
        }
        finally {
            $script:CoworkerAppRoot = $savedAppRoot
            $script:CoworkerServiceIdentity = $savedIdentity
        }
    }
    Check 'exposure warning: never throws; a listing failure warns that the rules could not be checked' {
        Invoke-WithFunctionSeams -Seams @{ 'Get-CoworkerForeignExposure' = { throw 'firewall service unavailable' } } -Body {
            $warnings = @(Write-CoworkerForeignExposureWarning -Port 8319 -AllowedRemoteAddress 'Any' 3>&1)
            Expect ($warnings.Count -eq 1 -and "$($warnings[0])" -match 'could not check') "warnings: $($warnings -join ' | ')"
        }
        Invoke-WithFunctionSeams -Seams @{ 'Get-CoworkerForeignExposure' = {
                [pscustomobject]@{ Exposed = $true; Hits = @([pscustomobject]@{ Name = 'Wide'; DisplayName = 'Wide'; Reason = 'x' }) } } } -Body {
            $warnings = @(Write-CoworkerForeignExposureWarning -Port 8319 -AllowedRemoteAddress 'Any' 3>&1)
            Expect ($warnings.Count -eq 1 -and "$($warnings[0])" -match '^1 other inbound Allow rule') "warnings: $($warnings -join ' | ')"
        }
        Invoke-WithFunctionSeams -Seams @{ 'Get-CoworkerForeignExposure' = { [pscustomobject]@{ Exposed = $false; Hits = @() } } } -Body {
            $warnings = @(Write-CoworkerForeignExposureWarning -Port 8319 -AllowedRemoteAddress 'Any' 3>&1)
            Expect ($warnings.Count -eq 0) "warned with no hits: $($warnings -join ' | ')"
        }
    }

    # --- Deployment locations record ----------------------------------------
    $originalLocationsState = @{
        AppRoot            = $script:CoworkerAppRoot
        ProtectedStateRoot = $script:CoworkerProtectedStateRoot
        RecordPath         = $script:CoworkerDeploymentLocationsPath
    }
    $locationsFixtureRoot = Join-Path $tempRoot 'locations'
    New-Item -ItemType Directory -Path $locationsFixtureRoot | Out-Null
    $locationsAbsentPath = Join-Path $locationsFixtureRoot 'absent-record.json'
    function Use-LocationsFixture {
        param([Parameter(Mandatory)] [scriptblock] $Body)
        $script:CoworkerAppRoot = Join-Path $locationsFixtureRoot 'cpa-usage-keeper-coworker'
        $script:CoworkerProtectedStateRoot = Join-Path $locationsFixtureRoot 'state'
        $script:CoworkerDeploymentLocationsPath = Join-Path $script:CoworkerProtectedStateRoot 'deployment-locations.json'
        # The real ProfileList never lists a temp folder, so Windows would refuse every record written with the fixture's ConfigRoot.
        $fixtureProfileEntry = Join-Path $locationsFixtureRoot 'profile'
        ${function:Get-CoworkerProfileListPaths} = { @($fixtureProfileEntry) }.GetNewClosure()
        # The runner's temp folder is writable by its own user, so the real app-folder ACL check would refuse every fixture; decision logic stays real.
        ${function:Get-CoworkerAppRootAclFacts} = { param([string] $Path) @([pscustomobject]@{ Path = $Path; Role = 'Target'; Owner = 'S-1-5-32-544'; Aces = @() }) }
        try { & $Body }
        finally {
            $script:CoworkerAppRoot = $originalLocationsState.AppRoot
            $script:CoworkerProtectedStateRoot = $originalLocationsState.ProtectedStateRoot
            $script:CoworkerDeploymentLocationsPath = $originalLocationsState.RecordPath
            Import-CoworkerDeploymentLocations -Path $locationsAbsentPath
        }
    }
    function New-LocationsValues {
        $incumbent = Join-Path $locationsFixtureRoot 'incumbent'
        $work = Join-Path $incumbent 'work'
        return @{
            AppRoot          = $script:CoworkerAppRoot
            IncumbentAppRoot = $incumbent
            IncumbentWorkDir = $work
            MainSqlitePath   = Join-Path $work 'app.db'
            ConfigRoot       = Join-Path (Join-Path $locationsFixtureRoot 'profile') '.cpa-usage-keeper-coworker'
        }
    }
    function New-LocationsDocument {
        param([hashtable] $Overrides = @{})
        $values = New-LocationsValues
        $document = [ordered]@{ Schema = 1; Owner = $script:CoworkerOwnerName }
        foreach ($name in @('AppRoot', 'IncumbentAppRoot', 'IncumbentWorkDir', 'MainSqlitePath', 'ConfigRoot')) {
            $document[$name] = $values[$name]
        }
        foreach ($key in $Overrides.Keys) { $document[$key] = $Overrides[$key] }
        return $document
    }
    function Expect-Refused {
        param([scriptblock] $Body, [string] $Label)
        $refused = $false
        try { & $Body | Out-Null } catch { $refused = $true }
        Expect $refused "$Label was accepted"
    }

    Check 'locations: default ConfigRoot comes from the user profile with the fixed leaf' {
        Use-LocationsFixture {
            Import-CoworkerDeploymentLocations -Path $locationsAbsentPath
            $expected = Join-Path ([Environment]::GetFolderPath('UserProfile')) '.cpa-usage-keeper-coworker'
            Expect ($script:CoworkerConfigRoot -ceq $expected) "ConfigRoot was '$($script:CoworkerConfigRoot)'"
            Expect ((Split-Path -Leaf $script:CoworkerConfigRoot) -ceq '.cpa-usage-keeper-coworker') 'ConfigRoot leaf is not the fixed name'
        }
    }
    Check 'locations: machine-wide incumbent default derives from the CPA install root' {
        Use-LocationsFixture {
            Import-CoworkerDeploymentLocations -Path $locationsAbsentPath
            Expect ($script:IncumbentAppRoot -ceq 'C:\Program Files\CLIProxyAPI\cpa-usage-keeper') "IncumbentAppRoot was '$($script:IncumbentAppRoot)'"
            Expect ($originalLocationsState.AppRoot -ceq 'C:\Program Files\CLIProxyAPI\cpa-usage-keeper-coworker') 'CoworkerAppRoot is not built from the CPA install root'
        }
    }
    Check 'locations record: write then read round-trips canonical values' {
        Use-LocationsFixture {
            $values = New-LocationsValues
            Write-CoworkerDeploymentLocations -Locations $values
            $read = Read-CoworkerDeploymentLocations
            foreach ($name in $values.Keys) {
                Expect ($read[$name] -ceq $values[$name]) "$name did not round-trip"
            }
        }
    }
    Check 'app folder: a recorded custom app folder round-trips and Import applies it' {
        Use-LocationsFixture {
            $values = New-LocationsValues
            $values.AppRoot = Join-Path (Join-Path $locationsFixtureRoot 'custom-cpa') 'cpa-usage-keeper-coworker'
            Write-CoworkerDeploymentLocations -Locations $values
            Expect ((Read-CoworkerDeploymentLocations).AppRoot -ceq $values.AppRoot) 'custom AppRoot did not round-trip'
            Import-CoworkerDeploymentLocations
            Expect ($script:CoworkerAppRoot -ceq $values.AppRoot) "Import left CoworkerAppRoot at '$($script:CoworkerAppRoot)'"
        }
    }
    Check 'app folder: a wrong name is a warning, not a refusal' {
        Use-LocationsFixture {
            $otherName = Join-Path $locationsFixtureRoot 'other-name'
            Expect ((Assert-CoworkerAppRootValue -Path $otherName) -ceq $otherName) 'a non-standard app folder name was refused'
            $nameRisks = @(Get-CoworkerAppRootRisks -Path $otherName)
            Expect (@($nameRisks | Where-Object { $_.Key -ceq 'loc.warn.appRootName' }).Count -eq 1) 'name risk missing'
        }
    }
    Check 'app folder: a profile folder is a warning on Windows and silent elsewhere' {
        Use-LocationsFixture {
            $inProfile = 'C:\Users\Fixture\Downloads\cpa-usage-keeper-coworker'
            Invoke-WithFunctionSeams -Seams @{
                'Test-CoworkerOnWindows'       = { $true }
                'Get-CoworkerProfileListPaths' = { @('C:\Users\SomeoneElse', 'C:\Users\Fixture') }
                'Get-CoworkerCurrentUserSid'   = { 'S-1-5-21-1-2-3-1000' }
                'Assert-CoworkerLocationPath'  = { param([string] $Path, [string] $Label) $Path }
                'Get-CoworkerAppRootAclFacts'  = { @([pscustomobject]@{ Path = 'D:\'; Role = 'Target'; Owner = 'S-1-5-32-544'; Aces = @() }) }
            } -Body {
                Expect ((Assert-CoworkerAppRootValue -Path $inProfile) -ceq $inProfile) 'profile folder refused'
                Expect (@(Get-CoworkerAppRootRisks -Path $inProfile).Key -notcontains 'loc.warn.appRootInProfile') 'profile folder still draws a profile warning'
                Expect ((Assert-CoworkerAppRootValue -Path 'D:\Tools\CPA\cpa-usage-keeper-coworker') -ceq 'D:\Tools\CPA\cpa-usage-keeper-coworker') 'standard folder refused'
            }
            Invoke-WithFunctionSeams -Seams @{
                'Test-CoworkerOnWindows'       = { $false }
                'Get-CoworkerProfileListPaths' = { @() }
                'Assert-CoworkerLocationPath'  = { param([string] $Path, [string] $Label) $Path }
            } -Body {
                Expect (@(Get-CoworkerAppRootRisks -Path $inProfile).Key -notcontains 'loc.warn.appRootInProfile') 'profile risk reported off Windows'
            }
        }
    }
    Check 'app folder: a user-owned Downloads folder is accepted with warnings, not refused' {
        Use-LocationsFixture {
            $appRoot = 'C:\Users\Fixture\Downloads\CPA\cpa-usage-keeper-coworker'
            $userSid = 'S-1-5-21-1-2-3-1001'
            $userParent = [pscustomobject]@{
                Path = 'C:\Users\Fixture\Downloads\CPA'; Role = 'Parent'; Owner = $userSid
                Aces = @([pscustomobject]@{ Sid = $userSid; Type = 'Allow'; Rights = [int64]0x1F01FF; Inheritance = 3; Propagation = 0 })
            }
            Invoke-WithFunctionSeams -Seams @{
                'Test-CoworkerOnWindows'       = { $true }
                'Get-CoworkerProfileListPaths' = { @('C:\Users\Fixture') }
                'Assert-CoworkerLocationPath'  = { param([string] $Path, [string] $Label) $Path }
                'Get-CoworkerAppRootAclFacts'  = { @($userParent) }
                'Get-CoworkerCurrentUserSid'   = { 'S-1-5-21-1-2-3-1000' }
            } -Body {
                $canonical = Assert-CoworkerAppRootValue -Path $appRoot
                Expect ($canonical -ceq $appRoot) 'observed app folder was not returned'
                $risks = @(Get-CoworkerAppRootRisks -Path $appRoot)
                $aclRisk = @($risks | Where-Object { $_.Key -ceq 'loc.warn.appRootAcl' })
                Expect ($aclRisk.Count -eq 1 -and $aclRisk[0].Arguments[0] -ceq $userParent.Path -and $aclRisk[0].Arguments[1] -ceq $userSid) 'owner ACL risk missing the folder and SID'
                Expect ($risks.Key -notcontains 'loc.warn.appRootInProfile') 'profile folder still draws a profile warning'
            }
        }
    }
    Check 'app folder ACL: the current user is trusted; another user still warns' {
        $me = 'S-1-5-21-1-2-3-1000'
        $other = 'S-1-5-21-1-2-3-1001'
        $ownedByMe = [pscustomobject]@{
            Path = 'C:\Users\Fixture\Downloads\CPA'; Role = 'Parent'; Owner = $me
            Aces = @([pscustomobject]@{ Sid = $me; Type = 'Allow'; Rights = [int64]0x1F01FF; Inheritance = 3; Propagation = 0 })
        }
        Expect (Test-CoworkerAppRootAclFacts -Facts @($ownedByMe) -CurrentUserSid $me).Ok 'the current user own folder was warned'
        Expect (-not (Test-CoworkerAppRootAclFacts -Facts @($ownedByMe) -CurrentUserSid $other).Ok) 'another user owned folder was accepted'
        Expect (-not (Test-CoworkerAppRootAclFacts -Facts @($ownedByMe)).Ok) 'the owner was trusted without being the current user'
    }
    Check 'app folder: the default sits beside the Main Keeper when only the current user can write there' {
        Use-LocationsFixture {
            $me = 'S-1-5-21-1-2-3-1000'
            $downloads = [pscustomobject]@{
                Path = 'C:\Users\Fixture\Downloads\CPA'; Role = 'Parent'; Owner = $me
                Aces = @([pscustomobject]@{ Sid = $me; Type = 'Allow'; Rights = [int64]0x1F01FF; Inheritance = 3; Propagation = 0 })
            }
            Invoke-WithFunctionSeams -Seams @{
                'Test-CoworkerOnWindows'       = { $true }
                'Get-CoworkerCurrentUserSid'   = { $me }
                'Get-CoworkerProfileListPaths' = { @('C:\Users\Fixture') }
                'Assert-CoworkerLocationPath'  = { param([string] $Path, [string] $Label) $Path }
                'Get-CoworkerAppRootAclFacts'  = { @($downloads) }
            } -Body {
                $beside = Get-CoworkerDefaultAppRootFor -IncumbentAppRoot 'C:\Users\Fixture\Downloads\CPA\cpa-usage-keeper'
                Expect ($beside -ceq 'C:\Users\Fixture\Downloads\CPA\cpa-usage-keeper-coworker') "default was '$beside'"
            }
        }
    }
    Check 'app folder: a reparse component is reported as a link only when it has a link type' {
        $source = Get-Content -LiteralPath (Join-Path $windowsDir 'CoworkerKeeper.Common.ps1') -Raw
        $fnAt = $source.IndexOf('function Get-CoworkerReparseComponent {')
        $nextAt = $source.IndexOf("`nfunction ", $fnAt + 10)
        Expect ($fnAt -gt 0 -and $source.Substring($fnAt, $nextAt - $fnAt) -match '\$item\.LinkType') 'reparse component is reported without a link type (cloud placeholders would be called links)'
    }
    Check 'app folder ACL (Windows): a writing account is named, not shown as a SID' {
        if (-not $IsWindows) { return }
        Use-LocationsFixture {
            $guests = 'S-1-5-32-546'
            $appRoot = 'D:\Tools\CPA\cpa-usage-keeper-coworker'
            $writable = [pscustomobject]@{
                Path = 'D:\Tools\CPA\cpa-usage-keeper-coworker'; Role = 'Target'; Owner = 'S-1-5-32-544'
                Aces = @([pscustomobject]@{ Sid = $guests; Type = 'Allow'; Rights = [int64]0x1F01FF; Inheritance = 0; Propagation = 0 })
            }
            Invoke-WithFunctionSeams -Seams @{
                'Test-CoworkerOnWindows'       = { $true }
                'Get-CoworkerCurrentUserSid'   = { 'S-1-5-21-1-2-3-1000' }
                'Get-CoworkerProfileListPaths' = { @() }
                'Assert-CoworkerLocationPath'  = { param([string] $Path, [string] $Label) $Path }
                'Get-CoworkerAppRootAclFacts'  = { @($writable) }
            } -Body {
                $aclRisk = @(Get-CoworkerAppRootRisks -Path $appRoot | Where-Object { $_.Key -ceq 'loc.warn.appRootAcl' })
                Expect ($aclRisk.Count -eq 1 -and $aclRisk[0].Arguments[1] -match 'Guests') "owner risk named '$($aclRisk[0].Arguments[1])' instead of the account"
            }
        }
    }
    Check 'app folder: default sits beside the Main Keeper folder unless another user can write there' {
        Use-LocationsFixture {
            Invoke-WithFunctionSeams -Seams @{
                'Test-CoworkerOnWindows'       = { $true }
                'Get-CoworkerProfileListPaths' = { @('C:\Users\Fixture') }
                'Assert-CoworkerLocationPath'  = { param([string] $Path, [string] $Label) $Path }
                'Get-CoworkerAppRootAclFacts'  = { @([pscustomobject]@{ Path = 'D:\'; Role = 'Target'; Owner = 'S-1-5-32-544'; Aces = @() }) }
                'Get-CoworkerCurrentUserSid'   = { 'S-1-5-21-1-2-3-1000' }
            } -Body {
                $beside = Get-CoworkerDefaultAppRootFor -IncumbentAppRoot 'D:\Tools\CPA\cpa-usage-keeper'
                Expect ($beside -ceq 'D:\Tools\CPA\cpa-usage-keeper-coworker') "sibling default was '$beside'"
                $otherWritable = [pscustomobject]@{
                    Path = 'C:\Users\Fixture\Downloads\CPA'; Role = 'Parent'; Owner = 'S-1-5-21-1-2-3-1001'
                    Aces = @([pscustomobject]@{ Sid = 'S-1-5-21-1-2-3-1001'; Type = 'Allow'; Rights = [int64]0x1F01FF; Inheritance = 3; Propagation = 0 })
                }
                Invoke-WithFunctionSeams -Seams @{ 'Get-CoworkerAppRootAclFacts' = { @($otherWritable) } } -Body {
                    $fallback = Get-CoworkerDefaultAppRootFor -IncumbentAppRoot 'C:\Users\Fixture\Downloads\CPA\cpa-usage-keeper'
                    Expect ($fallback -ceq $script:CoworkerDefaultAppRoot) "a profile folder another user can write did not fall back: '$fallback'"
                }
                Expect ((Get-CoworkerDefaultAppRootFor -IncumbentAppRoot '') -ceq $script:CoworkerDefaultAppRoot) 'empty incumbent did not fall back'
            }
        }
    }
    Check 'app folder ACL: users who can write, delete or re-permission the folder chain are flagged' {
        $admins = 'S-1-5-32-544'; $system = 'S-1-5-18'; $users = 'S-1-5-32-545'
        function New-Ace { param($Sid, $Rights, $Inheritance = 0, $Propagation = 0, $Type = 'Allow') [pscustomobject]@{ Sid = $Sid; Type = $Type; Rights = [int64]$Rights; Inheritance = $Inheritance; Propagation = $Propagation } }
        function New-Fact { param($Path, $Role, $Aces, $Owner = 'S-1-5-32-544') [pscustomobject]@{ Path = $Path; Role = $Role; Owner = $Owner; Aces = @($Aces) } }
        $readExecute = 0x1200A9
        $modify = 0x1301BF
        $fullControl = 0x1F01FF
        $trustedInstaller = 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464'
        $programFiles = @(
            (New-Fact 'C:\Program Files\CLIProxyAPI\cpa-usage-keeper-coworker' 'Target' @((New-Ace $admins $fullControl), (New-Ace $users $readExecute 3)) $admins),
            (New-Fact 'C:\Program Files\CLIProxyAPI' 'Parent' @((New-Ace $admins $fullControl 3), (New-Ace $users $readExecute 3)) $admins),
            (New-Fact 'C:\Program Files' 'Ancestor' @((New-Ace $system $fullControl), (New-Ace $users $readExecute)) $trustedInstaller),
            (New-Fact 'C:\' 'Ancestor' @((New-Ace $users $modify 3 2)) $system)
        )
        Expect ((Test-CoworkerAppRootAclFacts -Facts $programFiles).Ok) 'the default Program Files chain was refused'
        $driveRootSubfolder = @(
            (New-Fact 'D:\Apps' 'Parent' @((New-Ace $admins $fullControl 3), (New-Ace $users $modify 3))),
            (New-Fact 'D:\' 'Ancestor' @((New-Ace $users 0x4 0)))
        )
        $verdict = Test-CoworkerAppRootAclFacts -Facts $driveRootSubfolder
        Expect ((-not $verdict.Ok) -and $verdict.Path -ceq 'D:\Apps' -and $verdict.Sid -ceq $users) 'an inheritable Users Modify on the parent was accepted'
        $inheritOnlyOnAncestor = @((New-Fact 'D:\' 'Ancestor' @((New-Ace $users $modify 3 2))))
        Expect ((Test-CoworkerAppRootAclFacts -Facts $inheritOnlyOnAncestor).Ok) 'an inherit-only rule on a higher ancestor was refused'
        $deletableAncestor = @((New-Fact 'D:\Apps' 'Ancestor' @((New-Ace $users 0x40 0))))
        Expect (-not (Test-CoworkerAppRootAclFacts -Facts $deletableAncestor).Ok) 'delete-subfolders on a higher ancestor was accepted'
        $writableTarget = @((New-Fact 'D:\Apps\cpa-usage-keeper-coworker' 'Target' @((New-Ace $users 0x2 0))))
        Expect (-not (Test-CoworkerAppRootAclFacts -Facts $writableTarget).Ok) 'a writable existing app folder was accepted'
        $inheritOnlyTarget = @((New-Fact 'D:\Apps\cpa-usage-keeper-coworker' 'Target' @((New-Ace $users $modify 3 2))))
        Expect (-not (Test-CoworkerAppRootAclFacts -Facts $inheritOnlyTarget).Ok) 'an inherit-only Modify on the target (flows to the executable) was accepted'
        $noPropagateParent = @((New-Fact 'D:\Apps' 'Parent' @((New-Ace $users $modify 1 4))))
        Expect (-not (Test-CoworkerAppRootAclFacts -Facts $noPropagateParent).Ok) 'a NoPropagateInherit Modify on the parent (still reaches the child) was accepted'
        $userOwned = @((New-Fact 'D:\Apps' 'Parent' @((New-Ace $admins $fullControl 3))))
        $userOwned[0] | Add-Member -NotePropertyName Owner -NotePropertyValue 'S-1-5-21-1-2-3-1001' -Force
        $ownerVerdict = Test-CoworkerAppRootAclFacts -Facts $userOwned
        Expect ((-not $ownerVerdict.Ok) -and $ownerVerdict.Sid -ceq 'S-1-5-21-1-2-3-1001') 'a folder owned by a standard user was accepted'
        $ownerOnAncestor = @((New-Fact 'D:\' 'Ancestor' @() 'S-1-5-21-1-2-3-1001'))
        Expect (-not (Test-CoworkerAppRootAclFacts -Facts $ownerOnAncestor).Ok) 'a standard-user owner on a higher ancestor was accepted'
        $ownerOnTarget = @((New-Fact 'D:\Apps\cpa-usage-keeper-coworker' 'Target' @() 'S-1-5-21-1-2-3-1001'))
        Expect (-not (Test-CoworkerAppRootAclFacts -Facts $ownerOnTarget).Ok) 'a standard-user owner on the target was accepted'
        $noOwnerProperty = @([pscustomobject]@{ Path = 'D:\Apps'; Role = 'Parent'; Aces = @() })
        Expect (-not (Test-CoworkerAppRootAclFacts -Facts $noOwnerProperty).Ok) 'a fact without an owner was accepted'
        $adminOwned = @((New-Fact 'D:\Apps' 'Parent' @((New-Ace $admins $fullControl 3))))
        $adminOwned[0] | Add-Member -NotePropertyName Owner -NotePropertyValue $admins -Force
        Expect ((Test-CoworkerAppRootAclFacts -Facts $adminOwned).Ok) 'an Administrators-owned folder was refused'
        $denyOnly = @((New-Fact 'D:\Apps' 'Parent' @((New-Ace $users $modify 3 0 'Deny'))))
        Expect ((Test-CoworkerAppRootAclFacts -Facts $denyOnly).Ok) 'a Deny rule was treated as a grant'
    }
    Check 'app folder: rollback archives and pre-rollback-data are coworker-owned names, not foreign content' {
        foreach ($owned in @('pre-rollback-data', 'versions', 'cpa-usage-keeper.exe.rollback-archive-20260101-000000-abcdef',
                'coworker-deploy-parser.exe.rollback-archive-20260101-000000-abcdef', 'scripts.rollback-archive-20260101-000000-abcdef')) {
            Expect (Test-CoworkerAppRootKnownEntry -Name $owned) "$owned is not a known coworker item"
        }
        foreach ($foreign in @('notes.txt', 'scripts', 'scripts.txt', 'readme.rollback-archive-note')) {
            Expect (-not (Test-CoworkerAppRootKnownEntry -Name $foreign)) "$foreign is treated as coworker-owned"
        }
    }
    Check 'app folder: a standard-named folder holding pre-rollback-data and rollback archives draws no foreign-content warning' {
        Use-LocationsFixture {
            $appRoot = Join-Path $locationsFixtureRoot 'standard-rollback/cpa-usage-keeper-coworker'
            New-Item -ItemType Directory -Path (Join-Path $appRoot 'pre-rollback-data') -Force | Out-Null
            New-Item -ItemType Directory -Path (Join-Path $appRoot 'scripts.rollback-archive-20260101-000000-abcdef') -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $appRoot 'cpa-usage-keeper.exe.rollback-archive-20260101-000000-abcdef') -Value 'archived'
            $risks = @(Get-CoworkerAppRootRisks -Path $appRoot)
            Expect ($risks.Key -notcontains 'loc.warn.appRootNotEmpty') 'coworker-owned rollback items drew a foreign-content warning'
        }
    }
    Check 'service and listener identity: a path reached through a link matches its executable, a foreign path does not' {
        $real = '/srv/real/cpa-usage-keeper-coworker/winsw.exe'
        $linked = '/srv/linked/cpa-usage-keeper-coworker/winsw.exe'
        $resolve = { param([string] $Path) if ($Path.StartsWith('/srv/linked/')) { return ($Path -replace '^/srv/linked/', '/srv/real/') } return $Path }
        Invoke-WithFunctionSeams -Seams @{ 'Get-CoworkerPhysicalPath' = $resolve } -Body {
            Expect (Test-CoworkerServicePathNameMatches -PathName "`"$linked`"" -ExpectedPathName "`"$real`"") 'a PathName through a link did not match its executable'
            Expect (-not (Test-CoworkerServicePathNameMatches -PathName $real -ExpectedPathName "`"$real`"")) 'an unquoted PathName was accepted'
            Expect (-not (Test-CoworkerServicePathNameMatches -PathName '"/srv/other/winsw.exe"' -ExpectedPathName "`"$real`"")) 'a different executable was accepted'
            Expect (Test-CoworkerListenerIsKeeper -ExecutablePath ($linked -replace 'winsw\.exe$', 'cpa-usage-keeper.exe') -ExpectedExecutable ($real -replace 'winsw\.exe$', 'cpa-usage-keeper.exe')) 'a listener running through a link was not the keeper'
            Expect (-not (Test-CoworkerListenerIsKeeper -ExecutablePath '/srv/other/cpa-usage-keeper.exe' -ExpectedExecutable '/srv/real/cpa-usage-keeper-coworker/cpa-usage-keeper.exe')) 'a foreign listener was accepted as the keeper'
        }
    }
    Check 'drive root: removing a trailing separator keeps the separator on a root' {
        Expect ((Remove-CoworkerTrailingSeparator -FullPath 'D:\') -ceq 'D:\') 'a drive root lost its separator'
        Expect ((Remove-CoworkerTrailingSeparator -FullPath 'D:\data\') -ceq 'D:\data') 'a folder kept its trailing separator'
        Expect ((Remove-CoworkerTrailingSeparator -FullPath '/') -ceq '/') 'a POSIX root lost its separator'
    }
    Check 'data folder: the drive-root warning fires only when the data folder itself is a drive root' {
        $unknownProfiles = [pscustomobject]@{ Known = $false; Paths = @(); Reason = '' }
        Expect ((Get-CoworkerConfigRootRisks -Path 'D:\' -ProfileSnapshot $unknownProfiles).Key -contains 'loc.warn.configRootVolumeRoot') 'a drive root as data folder drew no whole-drive warning'
        Expect ((Get-CoworkerConfigRootRisks -Path 'D:\data\.cpa-usage-keeper-coworker' -ProfileSnapshot $unknownProfiles).Key -notcontains 'loc.warn.configRootVolumeRoot') 'a data folder on a drive root drew the whole-drive warning'
    }
    Check 'links: a link on the Main database or the incumbent .env is reported as a reading link' {
        $seam = { param([string] $Path) if ($Path -like '*app.db') { return '/srv/work/app.db' } if ($Path -like '*.env') { return '/srv/incumbent/.env' } return '' }
        Invoke-WithFunctionSeams -Seams @{ 'Get-CoworkerReparseComponent' = $seam } -Body {
            $profiles = [pscustomobject]@{ Known = $true; Paths = @(); Reason = '' }
            $mainKeys = @((Get-CoworkerMainDatabaseRisks -Path '/srv/work/app.db' -IncumbentWorkDir '/srv/work' -ProfileSnapshot $profiles).Key)
            Expect ($mainKeys -contains 'loc.warn.reparsePointRead') 'a Main database link was not reported as a reading link'
            $incumbentKeys = @((Get-CoworkerIncumbentRisks -Path '/srv/incumbent').Key)
            Expect ($incumbentKeys -contains 'loc.warn.reparsePointRead') 'an incumbent .env link was not reported as a reading link'
        }
    }
    Check 'default Main database: a relative WORK_DIR gives no default, even when the current folder holds the database' {
        $folder = Join-Path ([IO.Path]::GetTempPath()) ('cwd-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path (Join-Path $folder 'data') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $folder 'data/app.db') -Value 'not a database'
        $entries = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
        $entries['WORK_DIR'] = 'data'
        Push-Location -LiteralPath $folder
        try { Expect ((Get-CoworkerDefaultMainDatabasePath -Entries $entries) -ceq '') 'a relative WORK_DIR produced a default Main database' }
        finally {
            Pop-Location
            Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    Check 'app folder: an existing file at the app folder path is refused' {
        Use-LocationsFixture {
            $filePath = Join-Path $locationsFixtureRoot 'cpa-usage-keeper-coworker'
            Set-Content -LiteralPath $filePath -Value 'not a folder'
            try { Expect-Refused { Assert-CoworkerAppRootValue -Path $filePath } 'app folder path that is a file' }
            finally { Remove-Item -LiteralPath $filePath -Force }
        }
    }
    Check 'locations record: an AppRoot overlapping the incumbent WORK_DIR or the Main database folder is refused' {
        Use-LocationsFixture {
            $values = New-LocationsValues
            $values.IncumbentWorkDir = Join-Path $script:CoworkerAppRoot 'work'
            $values.MainSqlitePath = Join-Path $values.IncumbentWorkDir 'app.db'
            Expect-Refused { Write-CoworkerDeploymentLocations -Locations $values } 'record with AppRoot holding the incumbent WORK_DIR'
        }
    }
    Check 'locations record: absent file reads as null' {
        Use-LocationsFixture {
            $neverWritten = Join-Path (Join-Path $locationsFixtureRoot 'never-written') 'deployment-locations.json'
            Expect ($null -eq (Read-CoworkerDeploymentLocations -Path $neverWritten)) 'absent record did not read as null'
        }
    }
    Check 'locations record: a directory or a link on the record path is refused' {
        Use-LocationsFixture {
            $directoryRecord = Join-Path $locationsFixtureRoot 'record-directory'
            New-Item -ItemType Directory -Path $directoryRecord | Out-Null
            Expect-Refused { Read-CoworkerDeploymentLocations -Path $directoryRecord } 'directory as record'

            # The writer creates this folder with the protected ACL; a plain New-Item folder would inherit one and be refused on Windows.
            $realFolder = Join-Path $locationsFixtureRoot 'record-target'
            Write-CoworkerDeploymentLocations -Locations (New-LocationsValues) -Path (Join-Path $realFolder 'deployment-locations.json')
            $linkFolder = Join-Path $locationsFixtureRoot 'record-link'
            New-Item -ItemType SymbolicLink -Path $linkFolder -Target $realFolder | Out-Null
            Expect-Refused { Read-CoworkerDeploymentLocations -Path (Join-Path $linkFolder 'deployment-locations.json') } 'record behind a link'
        }
    }
    Check 'locations record: each malformed case throws' {
        Use-LocationsFixture {
            $cases = @(
                @{ Name = 'bad JSON'; Raw = '{ not json' }
                @{ Name = 'wrong schema'; Overrides = @{ Schema = 2 } }
                @{ Name = 'wrong owner'; Overrides = @{ Owner = 'Someone Else' } }
                @{ Name = 'relative path'; Overrides = @{ IncumbentAppRoot = 'relative\incumbent' } }
                @{ Name = 'device prefix'; Overrides = @{ ConfigRoot = '\\?\' + (Join-Path (Join-Path $locationsFixtureRoot 'profile') '.cpa-usage-keeper-coworker') } }
                @{ Name = 'non-canonical path'; Overrides = @{ IncumbentAppRoot = (Join-Path $locationsFixtureRoot 'incumbent') + [IO.Path]::DirectorySeparatorChar } }
                @{ Name = 'ConfigRoot inside AppRoot'; Overrides = @{ ConfigRoot = Join-Path (Join-Path $script:CoworkerAppRoot 'nested') '.cpa-usage-keeper-coworker' } }
                @{ Name = 'AppRoot inside the protected state root'; Overrides = @{ AppRoot = Join-Path $script:CoworkerProtectedStateRoot 'cpa-usage-keeper-coworker' } }
                @{ Name = 'IncumbentAppRoot inside the protected state root'; Overrides = @{ IncumbentAppRoot = Join-Path $script:CoworkerProtectedStateRoot 'incumbent' } }
            )
            $accepted = [System.Collections.Generic.List[string]]::new()
            $index = 0
            foreach ($case in $cases) {
                $index++
                $caseDir = Join-Path $locationsFixtureRoot "malformed-$index"
                New-Item -ItemType Directory -Path $caseDir | Out-Null
                $recordPath = Join-Path $caseDir 'deployment-locations.json'
                if ($case.ContainsKey('Raw')) {
                    [IO.File]::WriteAllText($recordPath, $case.Raw)
                }
                else {
                    $document = New-LocationsDocument -Overrides $case.Overrides
                    [IO.File]::WriteAllText($recordPath, (ConvertTo-Json -InputObject $document -Depth 3))
                }
                $refused = $false
                try { Read-CoworkerDeploymentLocations -Path $recordPath | Out-Null } catch { $refused = $true }
                if (-not $refused) { $accepted.Add($case.Name) }
            }
            Expect ($accepted.Count -eq 0) "accepted malformed record(s): $($accepted -join ', ')"
        }
    }
    Check 'locations record: a non-standard AppRoot name or ConfigRoot leaf reads silently' {
        Use-LocationsFixture {
            $caseDir = Join-Path $locationsFixtureRoot 'nonstandard-record'
            # An elevated Windows read requires the record folder to be protected, as the installer creates it.
            New-CoworkerProtectedDirectory -Path $caseDir | Out-Null
            $recordPath = Join-Path $caseDir 'deployment-locations.json'
            $document = New-LocationsDocument -Overrides @{
                AppRoot    = Join-Path $locationsFixtureRoot 'other-app'
                ConfigRoot = Join-Path (Join-Path $locationsFixtureRoot 'profile') 'Documents'
            }
            [IO.File]::WriteAllText($recordPath, (ConvertTo-Json -InputObject $document -Depth 3))
            $output = @(& { Read-CoworkerDeploymentLocations -Path $recordPath } 3>&1 6>&1)
            Expect ($output.Count -eq 1 -and $output[0] -is [hashtable]) "record read printed output: $($output | Out-String)"
            Expect ($output[0].AppRoot -ceq $document.AppRoot) 'non-standard AppRoot not returned'
            Expect ($output[0].ConfigRoot -ceq $document.ConfigRoot) 'non-standard ConfigRoot not returned'
        }
    }
    Check 'locations record: Write refuses invalid input and writes nothing' {
        Use-LocationsFixture {
            $badValues = New-LocationsValues
            $badValues.ConfigRoot = Join-Path $badValues.AppRoot 'nested\.cpa-usage-keeper-coworker'
            $refusedPath = Join-Path (Join-Path $locationsFixtureRoot 'refused-state') 'deployment-locations.json'
            Expect-Refused { Write-CoworkerDeploymentLocations -Locations $badValues -Path $refusedPath } 'ConfigRoot inside AppRoot written'
            Expect (-not (Test-Path -LiteralPath $refusedPath)) 'refused write left a record behind'
            Expect (-not (Test-Path -LiteralPath (Split-Path -Parent $refusedPath))) 'refused write created its folder'
        }
    }
    Check 'locations import: no record keeps defaults and empty WorkDir/MainSqlitePath' {
        Use-LocationsFixture {
            Import-CoworkerDeploymentLocations -Path $locationsAbsentPath
            Expect ($script:IncumbentWorkDir -ceq '') 'WorkDir not empty without a record'
            Expect ($script:CoworkerMainSqlitePath -ceq '') 'MainSqlitePath not empty without a record'
            Expect (-not $script:CoworkerLocationsFromRecord) 'record flag set without a record'
        }
    }
    Check 'locations import: a record overrides all four values' {
        Use-LocationsFixture {
            $values = New-LocationsValues
            Write-CoworkerDeploymentLocations -Locations $values
            Import-CoworkerDeploymentLocations
            Expect ($script:IncumbentAppRoot -ceq $values.IncumbentAppRoot) 'IncumbentAppRoot not overridden'
            Expect ($script:CoworkerConfigRoot -ceq $values.ConfigRoot) 'ConfigRoot not overridden'
            Expect ($script:IncumbentWorkDir -ceq $values.IncumbentWorkDir) 'IncumbentWorkDir not overridden'
            Expect ($script:CoworkerMainSqlitePath -ceq $values.MainSqlitePath) 'MainSqlitePath not overridden'
            Expect $script:CoworkerLocationsFromRecord 'record flag not set from a record'
        }
    }
    Check 'locations: forbidden roots are the non-empty distinct incumbent locations' {
        Use-LocationsFixture {
            $values = New-LocationsValues
            Write-CoworkerDeploymentLocations -Locations $values
            Import-CoworkerDeploymentLocations
            $roots = @(Get-CoworkerIncumbentForbiddenRoots)
            $profileRoot = Join-Path ([Environment]::GetFolderPath('UserProfile')) '.cpa-usage-keeper'
            Expect ($roots.Count -eq 3) "expected 3 distinct roots, got: $($roots -join '; ')"
            Expect ($roots -contains $values.IncumbentAppRoot) 'incumbent app root missing'
            Expect ($roots -contains $values.IncumbentWorkDir) 'incumbent WORK_DIR missing'
            Expect ($roots -contains $profileRoot) 'profile .cpa-usage-keeper missing'
            Import-CoworkerDeploymentLocations -Path $locationsAbsentPath
            $defaultRoots = @(Get-CoworkerIncumbentForbiddenRoots)
            Expect ($defaultRoots.Count -eq 2) "expected 2 default roots, got: $($defaultRoots -join '; ')"
        }
    }
    Check 'locations: unresolved ConfigRoot throws' {
        Use-LocationsFixture {
            Import-CoworkerDeploymentLocations -Path $locationsAbsentPath
            Assert-CoworkerLocationsResolved
            $savedConfigRoot = $script:CoworkerConfigRoot
            try {
                $script:CoworkerConfigRoot = ''
                Expect-Refused { Assert-CoworkerLocationsResolved } 'empty ConfigRoot'
            }
            finally { $script:CoworkerConfigRoot = $savedConfigRoot }
        }
    }

    Check 'location path: refuses UNC paths in every form' {
        foreach ($path in @('\\server\share\app', '\\localhost\C$\app', '//server/share/app', '\\localhost\C$')) {
            Expect-Refused { Assert-CoworkerLocationPath -Path $path -Label 'test path' } "UNC path '$path' accepted"
        }
        $refusal = $null
        try { Assert-CoworkerLocationPath -Path '\\server\share\app' -Label 'test path' | Out-Null } catch { $refusal = $_.Exception.Message }
        Expect ($refusal -match 'UNC') "UNC refusal does not name UNC: $refusal"
    }
    Check 'location path: refuses the device namespace before the UNC rule' {
        $refusal = $null
        try { Assert-CoworkerLocationPath -Path '\\?\UNC\server\share\app' -Label 'test path' | Out-Null } catch { $refusal = $_.Exception.Message }
        Expect ($refusal -match 'device prefix') "device prefix not reported first: $refusal"
    }
    Check 'location path: refuses 8.3 short-name segments and accepts long names' {
        foreach ($path in @('/srv/PROGRA~1/cpa', '/srv/app/RUNNER~1/app.db', '/srv/work~2/app.db')) {
            $refusal = $null
            try { Assert-CoworkerLocationPath -Path $path -Label 'test path' | Out-Null } catch { $refusal = $_.Exception.Message }
            Expect ($refusal -match '8\.3') "8.3 path '$path' not refused with a short-name reason: $refusal"
        }
        # Windows requires a drive letter, so the accepted long path must be platform-shaped.
        $longPath = if ($IsWindows) { 'C:\srv\long-name\app.db' } else { '/srv/long-name/app.db' }
        Expect ((Assert-CoworkerLocationPath -Path $longPath -Label 'test path') -ceq $longPath) 'long-name path refused'
    }
    Check 'locations record: UNC and 8.3 values are refused on read and on write' {
        Use-LocationsFixture {
            $cases = @(
                @{ Name = 'UNC incumbent'; Overrides = @{ IncumbentAppRoot = '\\server\share\incumbent' } }
                @{ Name = 'UNC ConfigRoot'; Overrides = @{ ConfigRoot = '\\server\share\.cpa-usage-keeper-coworker' } }
                @{ Name = '8.3 Main database'; Overrides = @{ MainSqlitePath = (Join-Path $locationsFixtureRoot 'PROGRA~1/app.db') } }
                @{ Name = '8.3 WORK_DIR'; Overrides = @{ IncumbentWorkDir = (Join-Path $locationsFixtureRoot 'WORK~1') } }
            )
            $index = 0
            foreach ($case in $cases) {
                $index++
                $caseDir = Join-Path $locationsFixtureRoot "short-name-$index"
                New-Item -ItemType Directory -Path $caseDir | Out-Null
                $recordPath = Join-Path $caseDir 'deployment-locations.json'
                [IO.File]::WriteAllText($recordPath, (ConvertTo-Json -InputObject (New-LocationsDocument -Overrides $case.Overrides) -Depth 3))
                Expect-Refused { Read-CoworkerDeploymentLocations -Path $recordPath } "$($case.Name) record read"
            }
            $values = New-LocationsValues
            $values.IncumbentAppRoot = '\\server\share\incumbent'
            $refusedPath = Join-Path (Join-Path $locationsFixtureRoot 'unc-state') 'deployment-locations.json'
            Expect-Refused { Write-CoworkerDeploymentLocations -Locations $values -Path $refusedPath } 'UNC record write'
            Expect (-not (Test-Path -LiteralPath (Split-Path -Parent $refusedPath))) 'refused UNC write created its folder'
        }
    }
    Check 'locations record: an unprotected state folder is refused on Windows with its path and the fix' {
        Use-LocationsFixture {
            Write-CoworkerDeploymentLocations -Locations (New-LocationsValues)
            $stateFolder = Split-Path -Parent $script:CoworkerDeploymentLocationsPath
            Invoke-WithFunctionSeams -Seams @{
                'Test-CoworkerOnWindows'               = { $true }
                'Assert-CoworkerProtectedDirectoryAtPath' = { param([string] $Path) throw "Directory $Path has a different ACL (test)." }
            } -Body {
                $message = $null
                try { Read-CoworkerDeploymentLocations | Out-Null } catch { $message = $_.Exception.Message }
                Expect ($null -ne $message) 'unprotected state folder read'
                Expect ($message.Contains($stateFolder)) "refusal does not name the state folder: $message"
                Expect ($message -match 'Fix:') "refusal names no fix: $message"
            }
        }
    }
    Check 'locations record: the state folder is checked before the record is read' {
        Use-LocationsFixture {
            Write-CoworkerDeploymentLocations -Locations (New-LocationsValues)
            $checked = [System.Collections.Generic.List[string]]::new()
            Invoke-WithFunctionSeams -Seams @{
                'Test-CoworkerOnWindows'                  = { $true }
                'Assert-CoworkerProtectedDirectoryAtPath' = { param([string] $Path) $checked.Add($Path); throw 'stop before reading' }
            } -Body {
                try { Read-CoworkerDeploymentLocations | Out-Null } catch { }
            }
            Expect ($checked.Count -eq 1 -and $checked[0] -ceq (Split-Path -Parent $script:CoworkerDeploymentLocationsPath)) 'state folder not asserted first'
        }
    }
    Check 'locations record: refusal messages say to delete the record only when no Coworker Keeper is installed' {
        $deleteRule = 'Delete deployment-locations.json only if no Coworker Keeper is installed'
        $thrownText = {
            param([scriptblock] $Body)
            try { & $Body | Out-Null } catch { return $_.Exception.Message }
            return ''
        }
        Use-LocationsFixture {
            $directoryRecord = Join-Path $locationsFixtureRoot 'recovery-directory-record'
            New-Item -ItemType Directory -Path $directoryRecord | Out-Null
            $message = & $thrownText { Read-CoworkerDeploymentLocations -Path $directoryRecord }
            Expect ($message.Contains($deleteRule)) "directory refusal lacks recovery wording: $message"

            $badJsonRecord = Join-Path $locationsFixtureRoot 'recovery-bad-json-record.json'
            [IO.File]::WriteAllText($badJsonRecord, '{ not json')
            $message = & $thrownText { Read-CoworkerDeploymentLocations -Path $badJsonRecord }
            Expect ($message.Contains($deleteRule)) "invalid JSON refusal lacks recovery wording: $message"

            $aclRecord = Join-Path $locationsFixtureRoot 'recovery-acl-record.json'
            [IO.File]::WriteAllText($aclRecord, '{}')
            Invoke-WithFunctionSeams -Seams @{
                'Test-CoworkerOnWindows'                  = { $true }
                'Assert-CoworkerProtectedDirectoryAtPath' = { throw 'folder grants Users write access (test seam)' }
            } -Body {
                $message = & $thrownText { Read-CoworkerDeploymentLocations -Path $aclRecord }
                Expect ($message.Contains($deleteRule)) "protected-folder refusal lacks recovery wording: $message"
                Expect ($message.Contains('restore SYSTEM and Administrators-only permissions')) "protected-folder refusal lacks the ACL fix: $message"
            }
        }
    }
    Check 'locations record: a ConfigRoot outside a profile draws a warning, found among several profiles, and only on Windows' {
        Use-LocationsFixture {
            $values = New-LocationsValues
            $profileEntry = Split-Path -Parent $values.ConfigRoot
            $outside = Join-Path $locationsFixtureRoot 'outside-profile\.cpa-usage-keeper-coworker'
            Invoke-WithFunctionSeams -Seams @{
                'Test-CoworkerOnWindows'       = { $false }
                'Get-CoworkerProfileListPaths' = { @() }
            } -Body {
                Expect (@(Get-CoworkerConfigRootRisks -Path $outside).Key -notcontains 'loc.warn.configRootNotProfile') 'profile risk reported off Windows'
            }
            Invoke-WithFunctionSeams -Seams @{
                'Test-CoworkerOnWindows'       = { $true }
                'Get-CoworkerProfileListPaths' = { @('C:\Users\SomeoneElse', $profileEntry, 'C:\WINDOWS\ServiceProfiles\LocalService') }
            } -Body {
                Expect (@(Get-CoworkerConfigRootRisks -Path $values.ConfigRoot).Count -eq 0) 'profile entry among several draws a risk'
                Expect (@(Get-CoworkerConfigRootRisks -Path $outside).Key -contains 'loc.warn.configRootNotProfile') 'outside-profile risk missing'
            }
            Invoke-WithFunctionSeams -Seams @{
                'Test-CoworkerOnWindows'       = { $true }
                'Get-CoworkerProfileListPaths' = { @('C:\Users\SomeoneElse') }
            } -Body {
                $risks = @(Get-CoworkerConfigRootRisks -Path 'C:\.cpa-usage-keeper-coworker')
                Expect ($risks.Key -notcontains 'loc.warn.configRootVolumeRoot') 'a folder on a drive root drew the whole-drive warning'
                Expect ($risks.Key -contains 'loc.warn.configRootNotProfile') 'a folder on a drive root did not draw the profile warning'
            }
        }
    }

    Check 'profile list: one read serves every location risk that needs it' {
        $script:profileReads = 0
        $seams = @{
            'Test-CoworkerOnWindows'       = { $true }
            'Get-CoworkerAppRootAclFacts'  = { throw 'acl skipped (synthetic)' }
            'Get-CoworkerProfileListPaths' = { $script:profileReads++; @('C:\Users\Fixture') }
        }
        Invoke-WithFunctionSeams -Seams $seams -Body {
            $snapshot = Get-CoworkerProfileListSnapshot
            Expect ($snapshot.Known -and @($snapshot.Paths).Count -eq 1) 'snapshot did not carry the read paths'
            Get-CoworkerAppRootRisks -Path 'C:\Users\Fixture\cpa-usage-keeper-coworker' -ProfileSnapshot $snapshot | Out-Null
            Get-CoworkerConfigRootRisks -Path 'C:\Users\Fixture\.cpa-usage-keeper-coworker' -ProfileSnapshot $snapshot | Out-Null
            Get-CoworkerMainDatabaseRisks -Path 'C:\Users\Fixture\app.db' -IncumbentWorkDir 'C:\Users\Fixture\work' -ProfileSnapshot $snapshot | Out-Null
            Expect ($script:profileReads -eq 1) "ProfileList was read $($script:profileReads) times for one run"
        }
    }
    Check 'profile list: a failed read is returned as data, reported once when a helper reads it alone, and never again when a shared snapshot carries it' {
        Invoke-WithFunctionSeams -Seams @{
            'Test-CoworkerOnWindows'       = { $true }
            'Get-CoworkerProfileListPaths' = { throw 'registry unavailable (synthetic)' }
        } -Body {
            $snapshot = Get-CoworkerProfileListSnapshot
            Expect (-not $snapshot.Known -and $snapshot.Reason -like '*registry unavailable*') 'failed read not returned as data'
            $shared = @(Get-CoworkerConfigRootRisks -Path 'C:\Users\Fixture\.cpa-usage-keeper-coworker' -ProfileSnapshot $snapshot)
            Expect (@($shared | Where-Object { $_.Key -ceq 'loc.warn.inspectFailed' }).Count -eq 0) 'a shared failed read was reported again'
            Expect ($shared.Key -notcontains 'loc.warn.configRootNotProfile') 'a failed read drew a profile warning'
            $alone = @(Get-CoworkerConfigRootRisks -Path 'C:\Users\Fixture\.cpa-usage-keeper-coworker')
            $reports = @($alone | Where-Object { $_.Key -ceq 'loc.warn.inspectFailed' -and $_.Arguments[0] -ceq 'profileList' })
            Expect ($reports.Count -eq 1) "a standalone failed read was reported $($reports.Count) times"
        }
    }
    Check 'protected directory: created under a root reached through a link when the walk stops at that root, refused above it' {
        Use-LocationsFixture {
            $realRoot = Join-Path $locationsFixtureRoot 'linked-real'
            New-Item -ItemType Directory -Path $realRoot -Force | Out-Null
            $linkedRoot = Join-Path $locationsFixtureRoot 'linked-root'
            New-Item -ItemType SymbolicLink -Path $linkedRoot -Target $realRoot | Out-Null
            New-CoworkerProtectedDirectory -Path (Join-Path $linkedRoot 'versions') -ReparseCheckStopAt $linkedRoot | Out-Null
            Expect (Test-Path -LiteralPath (Join-Path $realRoot 'versions') -PathType Container) 'directory not created under the linked root'
            $refusedAbove = $false
            try { New-CoworkerProtectedDirectory -Path (Join-Path $linkedRoot 'unstopped') | Out-Null } catch { $refusedAbove = $true }
            Expect $refusedAbove 'a link above the stop point was accepted'
            $innerLink = Join-Path $linkedRoot 'inner'
            New-Item -ItemType SymbolicLink -Path $innerLink -Target $realRoot | Out-Null
            $refusedBelow = $false
            try { New-CoworkerProtectedDirectory -Path (Join-Path $innerLink 'versions') -ReparseCheckStopAt $linkedRoot | Out-Null } catch { $refusedBelow = $true }
            Expect $refusedBelow 'a link below the stop point was accepted'
        }
    }
    Check 'risk helpers: a failing ACL, ProfileList, link, header or file-open probe is reported as an inspection warning' {
        Use-LocationsFixture {
            $database = Join-Path $locationsFixtureRoot 'inspect/app.db'
            New-Item -ItemType Directory -Path (Split-Path -Parent $database) -Force | Out-Null
            Set-Content -LiteralPath $database -Value 'SQLite format 3' -NoNewline
            $seams = @{
                'Test-CoworkerOnWindows'       = { $true }
                'Get-CoworkerAppRootAclFacts'  = { param([string] $Path) throw 'access denied (synthetic)' }
                'Get-CoworkerProfileListPaths' = { throw 'registry unavailable (synthetic)' }
                'Get-CoworkerReparseComponent' = { throw 'link probe failed (synthetic)' }
                'Test-CoworkerSqliteFileHeader' = { throw 'file open failed (synthetic)' }
            }
            Invoke-WithFunctionSeams -Seams $seams -Body {
                $results = [ordered]@{
                    AppRoot    = @(Get-CoworkerAppRootRisks -Path 'C:\Apps\cpa-usage-keeper-coworker')
                    ConfigRoot = @(Get-CoworkerConfigRootRisks -Path 'C:\Users\Fixture\.cpa-usage-keeper-coworker')
                    MainDb     = @(Get-CoworkerMainDatabaseRisks -Path $database -IncumbentWorkDir 'C:\Work')
                    Incumbent  = @(Get-CoworkerIncumbentRisks -Path 'C:\Apps\CLIProxyAPI\cpa-usage-keeper')
                }
                foreach ($name in $results.Keys) {
                    $inspections = @($results[$name] | Where-Object { $_.Key -ceq 'loc.warn.inspectFailed' })
                    Expect ($inspections.Count -ge 1) "$name reported no inspection warning"
                    foreach ($inspection in $inspections) {
                        Expect ($inspection.Message -cmatch '^Could not inspect .+: .+') "$name inspection message: $($inspection.Message)"
                        Expect ($inspection.Arguments.Count -eq 2) "$name inspection arguments: $($inspection.Arguments.Count)"
                        Expect ($script:CoworkerInspectThingText.ContainsKey([string]$inspection.Arguments[0])) "$name inspection names a thing without a catalog key: $($inspection.Arguments[0])"
                    }
                }
            }
        }
    }
    Check 'risk helpers: a link probe that fails on a folder with no link never refuses the install' {
        Invoke-WithFunctionSeams -Seams @{ 'Get-CoworkerReparseComponent' = { throw 'link probe failed (synthetic)' } } -Body {
            $risks = @(Get-CoworkerIncumbentRisks -Path 'C:\Apps\CLIProxyAPI\cpa-usage-keeper')
            Expect ($risks.Key -contains 'loc.warn.inspectFailed') 'failed link probe not reported'
        }
    }
    Check 'foreign overwrite: a non-standard app folder holding a payload file is refused unless the record names it' {
        Use-LocationsFixture {
            $foreignApp = Join-Path $locationsFixtureRoot 'foreign-app'
            New-Item -ItemType Directory -Path $foreignApp -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $foreignApp 'winsw.xml') -Value '<service/>'
            $foreignConfig = Join-Path $locationsFixtureRoot 'profile\.cpa-usage-keeper-coworker'
            Expect-Refused { Assert-CoworkerNoForeignOverwrite -AppRoot $foreignApp -ConfigRoot $foreignConfig } 'foreign winsw.xml accepted'
            $recorded = New-LocationsValues
            $recorded.AppRoot = $foreignApp
            Write-CoworkerDeploymentLocations -Locations $recorded
            try { Assert-CoworkerNoForeignOverwrite -AppRoot $foreignApp -ConfigRoot $foreignConfig }
            catch { throw "recorded foreign folder refused: $($_.Exception.Message)" }
            finally { Remove-Item -LiteralPath $script:CoworkerDeploymentLocationsPath -Force -ErrorAction SilentlyContinue }
        }
    }
    Check 'foreign overwrite: a non-standard app folder holding the keeper program is refused unless the record names it' {
        Use-LocationsFixture {
            $foreignApp = Join-Path $locationsFixtureRoot 'foreign-keeper-exe'
            New-Item -ItemType Directory -Path $foreignApp -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $foreignApp 'cpa-usage-keeper.exe') -Value 'MZ'
            $foreignConfig = Join-Path $locationsFixtureRoot 'profile\.cpa-usage-keeper-coworker'
            Expect-Refused { Assert-CoworkerNoForeignOverwrite -AppRoot $foreignApp -ConfigRoot $foreignConfig } 'foreign cpa-usage-keeper.exe accepted'
            $recorded = New-LocationsValues
            $recorded.AppRoot = $foreignApp
            Write-CoworkerDeploymentLocations -Locations $recorded
            try { Assert-CoworkerNoForeignOverwrite -AppRoot $foreignApp -ConfigRoot $foreignConfig }
            catch { throw "recorded keeper folder refused: $($_.Exception.Message)" }
            finally { Remove-Item -LiteralPath $script:CoworkerDeploymentLocationsPath -Force -ErrorAction SilentlyContinue }
        }
    }
    Check 'foreign overwrite: a non-standard app folder holding versions or pre-rollback-data is refused unless the record names it' {
        Use-LocationsFixture {
            $standardData = Join-Path $locationsFixtureRoot 'profile\.cpa-usage-keeper-coworker'
            foreach ($ownedName in @('versions', 'pre-rollback-data')) {
                $foreignApp = Join-Path $locationsFixtureRoot "foreign-$ownedName"
                New-Item -ItemType Directory -Path (Join-Path $foreignApp $ownedName) -Force | Out-Null
                Expect-Refused { Assert-CoworkerNoForeignOverwrite -AppRoot $foreignApp -ConfigRoot $standardData } "foreign $ownedName accepted"
                $recorded = New-LocationsValues
                $recorded.AppRoot = $foreignApp
                Write-CoworkerDeploymentLocations -Locations $recorded
                try { Assert-CoworkerNoForeignOverwrite -AppRoot $foreignApp -ConfigRoot $standardData }
                catch { throw "recorded folder holding $ownedName refused: $($_.Exception.Message)" }
                finally { Remove-Item -LiteralPath $script:CoworkerDeploymentLocationsPath -Force -ErrorAction SilentlyContinue }
            }
            $standardApp = Join-Path $locationsFixtureRoot 'standard-versions\cpa-usage-keeper-coworker'
            New-Item -ItemType Directory -Path (Join-Path $standardApp 'versions') -Force | Out-Null
            Assert-CoworkerNoForeignOverwrite -AppRoot $standardApp -ConfigRoot $standardData
        }
    }
    Check 'foreign overwrite: a non-standard data folder holding app.db is refused unless the record names it' {
        Use-LocationsFixture {
            $appRoot = Join-Path $locationsFixtureRoot 'standard-app\cpa-usage-keeper-coworker'
            $foreignData = Join-Path $locationsFixtureRoot 'foreign-data'
            New-Item -ItemType Directory -Path $foreignData -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $foreignData 'app.db') -Value 'SQLite format 3'
            Expect-Refused { Assert-CoworkerNoForeignOverwrite -AppRoot $appRoot -ConfigRoot $foreignData } 'foreign app.db accepted'
            $standardData = Join-Path $locationsFixtureRoot 'profile\.cpa-usage-keeper-coworker'
            New-Item -ItemType Directory -Path $standardData -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $standardData 'app.db') -Value 'SQLite format 3'
            Assert-CoworkerNoForeignOverwrite -AppRoot $appRoot -ConfigRoot $standardData
        }
    }
    Check 'physical overlap: a data folder linked into the incumbent WORK_DIR is not disjoint' {
        Use-LocationsFixture {
            $work = Join-Path $locationsFixtureRoot 'physical-work'
            New-Item -ItemType Directory -Path $work -Force | Out-Null
            $link = Join-Path $locationsFixtureRoot 'physical-link'
            New-Item -ItemType SymbolicLink -Path $link -Target $work | Out-Null
            Expect (-not (Test-CoworkerLocationsDisjoint $link $work)) 'link to WORK_DIR counted as disjoint'
            Expect (-not (Test-CoworkerLocationsDisjoint (Join-Path $link 'data') $work)) 'child of a link to WORK_DIR counted as disjoint'
            Expect (Test-CoworkerLocationsDisjoint (Join-Path $locationsFixtureRoot 'physical-other') $work) 'unrelated folders reported as overlapping'
            Expect ((Get-CoworkerPhysicalPath (Join-Path $link 'data')) -ceq (Join-Path $work 'data')) 'physical path did not resolve the link'
        }
    }
    Check 'reparse stop: the walk skips the stop folder and its ancestors but still refuses a link below it' {
        $stopRoot = Join-Path $tempRoot 'stop-root'
        New-Item -ItemType Directory -Path $stopRoot -Force | Out-Null
        $linkBelow = Join-Path $stopRoot 'versions-link'
        New-Item -ItemType SymbolicLink -Path $linkBelow -Target $redirectTarget | Out-Null
        Assert-CoworkerNoReparsePointOnPath -Path (Join-Path $redirectLink 'versions') -StopAt $redirectLink
        $refused = $false
        try { Assert-CoworkerNoReparsePointOnPath -Path (Join-Path $linkBelow 'versions') -StopAt $stopRoot } catch { $refused = $true }
        Expect $refused 'link below the stop folder accepted'
        Assert-CoworkerNoReparsePointOnPath -Path (Join-Path $stopRoot 'versions') -StopAt $stopRoot
    }
    Check 'location risks: findings are returned as data and never thrown' {
        Use-LocationsFixture {
            $workDir = Join-Path $locationsFixtureRoot 'risk-work'
            $outside = Join-Path $locationsFixtureRoot 'risk-outside\app.db'
            $mainRisks = @(Get-CoworkerMainDatabaseRisks -Path $outside -IncumbentWorkDir $workDir)
            Expect ($mainRisks.Key -contains 'loc.warn.mainOutsideWorkDir') 'outside Main database not reported'
            $unknownRisks = @(Get-CoworkerMainDatabaseRisks -Path $outside -IncumbentWorkDir '')
            Expect ($unknownRisks.Key -contains 'loc.warn.workDirUnknown') 'empty WORK_DIR not reported'
            $notSqlite = Join-Path $locationsFixtureRoot 'risk-not-sqlite.db'
            Set-Content -LiteralPath $notSqlite -Value 'plain text'
            Expect ((@(Get-CoworkerMainDatabaseRisks -Path $notSqlite -IncumbentWorkDir $locationsFixtureRoot).Key) -contains 'loc.warn.mainNotSqlite') 'non-SQLite file not reported'
            $configRisks = @(Get-CoworkerConfigRootRisks -Path (Join-Path $locationsFixtureRoot 'data-named-other'))
            Expect ($configRisks.Key -contains 'loc.warn.configRootName') 'non-standard data folder name not reported'
            foreach ($risk in @($mainRisks + $unknownRisks + $configRisks)) {
                Expect ($risk.Message -is [string] -and $risk.Message.Length -gt 0 -and $risk.Key -like 'loc.warn.*') 'risk without key or message'
            }
        }
    }

    Check 'relative WORK_DIR: the current folder cannot decide an overlap, and the destination and deployment checks accept the app folder' {
        Use-LocationsFixture {
            $holder = Join-Path $locationsFixtureRoot 'relative-holder'
            $app = Join-Path $holder 'cpa-usage-keeper-coworker'
            New-Item -ItemType Directory -Path $app -Force | Out-Null
            $data = Join-Path (Join-Path $locationsFixtureRoot 'relative-data') '.cpa-usage-keeper-coworker'
            $incumbent = Join-Path $locationsFixtureRoot 'relative-incumbent'
            Push-Location -LiteralPath $holder
            try {
                Expect (Test-CoworkerLocationsDisjoint -A $app -B '.') 'a relative WORK_DIR was resolved against the current folder'
                $workDir = Get-CoworkerUsableWorkDir -Path '.'
                Expect ($workDir -ceq '') 'a relative WORK_DIR was treated as usable'
                $arguments = $destinationBase.Clone()
                $arguments['AppRoot'] = $app
                $arguments['ConfigRoot'] = $data
                $arguments['IncumbentAppRoot'] = $incumbent
                $arguments['IncumbentWorkDir'] = $workDir
                $destination = Test-CoworkerDestination @arguments
                Expect ($destination.Ok) ($destination.Failures -join '; ')
                Assert-CoworkerDeploymentPathsSafe -AppRoot $app -ConfigRoot $data -IncumbentAppRoot $incumbent -IncumbentWorkDir $workDir
            }
            finally { Pop-Location }
        }
    }
    Check 'incumbent folder: a link on the folder draws one link warning, not one for the folder and one for its .env' {
        Use-LocationsFixture {
            $realIncumbent = Join-Path $locationsFixtureRoot 'incumbent-real'
            New-Item -ItemType Directory -Path $realIncumbent -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $realIncumbent '.env') -Value 'APP_PORT=8318'
            $linkedIncumbent = Join-Path $locationsFixtureRoot 'incumbent-linked'
            New-Item -ItemType SymbolicLink -Path $linkedIncumbent -Target $realIncumbent | Out-Null
            $reparse = @(Get-CoworkerIncumbentRisks -Path $linkedIncumbent | Where-Object { $_.Key -ceq 'loc.warn.reparsePointRead' })
            Expect ($reparse.Count -eq 1) "linked incumbent folder drew $($reparse.Count) link warnings"
        }
    }
    Check 'incumbent folder: a failing link probe is reported once, not once per probe' {
        Invoke-WithFunctionSeams -Seams @{ 'Get-CoworkerReparseComponent' = { param([string] $Path) throw 'link probe failed (synthetic)' } } -Body {
            $inspections = @(Get-CoworkerIncumbentRisks -Path 'C:\Apps\CLIProxyAPI\cpa-usage-keeper' | Where-Object { $_.Key -ceq 'loc.warn.inspectFailed' })
            Expect ($inspections.Count -eq 1) "failing link probe was reported $($inspections.Count) times"
        }
    }

    # --- Location parameters and record wiring in the scripts ----------------
    function Get-OnlyCommandOffset {
        param([System.Management.Automation.Language.Ast] $Ast, [string] $Name)
        $matches = @($Ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq $Name }, $true))
        Expect ($matches.Count -gt 0) "$Name is not called"
        return $matches[0].Extent.StartOffset
    }
    Check 'static: Install has IncumbentAppRoot and ConfigRoot parameters and no literal MainSqlitePath default' {
        $installPath = Join-Path $windowsDir 'Install-CoworkerKeeper.ps1'
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($installPath, [ref]$null, [ref]$null)
        $parameters = @{}
        foreach ($parameter in $ast.ParamBlock.Parameters) { $parameters[$parameter.Name.VariablePath.UserPath] = $parameter }
        foreach ($name in 'IncumbentAppRoot', 'AppRoot', 'ConfigRoot') {
            Expect ($parameters.ContainsKey($name) -and $parameters[$name].StaticType -eq [string]) "$name parameter missing or not [string]"
        }
        Expect ($parameters.ContainsKey('MainSqlitePath') -and $null -eq $parameters['MainSqlitePath'].DefaultValue) 'MainSqlitePath has a default value'
        $source = Get-Content -LiteralPath $installPath -Raw
        Expect ($source -notmatch 'C:\\Users\\') 'Install still carries a literal user profile path'
    }
    Check 'static: Install reads the location parameters from PSBoundParameters' {
        $source = Get-Content -LiteralPath (Join-Path $windowsDir 'Install-CoworkerKeeper.ps1') -Raw
        $dotSourceAt = $source.IndexOf("'CoworkerKeeper.Common.ps1')")
        Expect ($dotSourceAt -gt 0) 'Common dot-source missing'
        foreach ($name in 'IncumbentAppRoot', 'AppRoot', 'ConfigRoot') {
            $boundAt = $source.IndexOf("`$PSBoundParameters['$name']")
            Expect ($boundAt -gt $dotSourceAt) "$name is not read from PSBoundParameters after the dot-source"
        }
    }
    Check 'static: Install writes the locations record after both path guards and before the journal (AST)' {
        $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $windowsDir 'Install-CoworkerKeeper.ps1'), [ref]$null, [ref]$null)
        $pathsAt = Get-OnlyCommandOffset -Ast $ast -Name 'Assert-CoworkerDeploymentPathsSafe'
        $payloadAt = Get-OnlyCommandOffset -Ast $ast -Name 'Assert-CoworkerPayloadTargetsSafe'
        $recordAt = Get-OnlyCommandOffset -Ast $ast -Name 'Write-CoworkerDeploymentLocations'
        $journalAt = Get-OnlyCommandOffset -Ast $ast -Name 'Start-CoworkerJournal'
        Expect ($pathsAt -lt $recordAt) 'record written before the destination path guard'
        Expect ($payloadAt -lt $recordAt) 'record written before the payload target guard'
        Expect ($recordAt -lt $journalAt) 'record written after the journal starts'
    }
    Check 'static: Install refuses a bound MainSqlitePath before any use of it (AST)' {
        $installPath = Join-Path $windowsDir 'Install-CoworkerKeeper.ps1'
        $source = Get-Content -LiteralPath $installPath -Raw
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($installPath, [ref]$null, [ref]$null)
        $assertCalls = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Assert-CoworkerLocationPath' -and $node.Extent.Text -match "-Label\s+'MainSqlitePath'" }, $true))
        Expect ($assertCalls.Count -eq 1) "expected one Assert-CoworkerLocationPath call for MainSqlitePath, found $($assertCalls.Count)"
        $assertCall = $assertCalls[0]
        $boundGuardAt = $source.IndexOf("PSBoundParameters.ContainsKey('MainSqlitePath')")
        Expect ($boundGuardAt -gt 0 -and $boundGuardAt -lt $assertCall.Extent.StartOffset) 'the MainSqlitePath check is not guarded by a bound-parameter test'
        $paramEnd = $ast.ParamBlock.Extent.EndOffset
        $uses = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.VariableExpressionAst] -and $node.VariablePath.UserPath -ceq 'MainSqlitePath' -and $node.Extent.StartOffset -ge $paramEnd }, $true))
        Expect ($uses.Count -gt 0) 'MainSqlitePath is never used'
        $firstUseAt = ($uses | ForEach-Object { $_.Extent.StartOffset } | Measure-Object -Minimum).Minimum
        Expect ($firstUseAt -ge $assertCall.Extent.StartOffset -and $firstUseAt -lt $assertCall.Extent.EndOffset) 'MainSqlitePath is used before the location check'
    }
    Check 'static: Uninstall purge list calls Get-CoworkerIncumbentForbiddenRoots' {
        $source = Get-Content -LiteralPath (Join-Path $windowsDir 'Uninstall-CoworkerKeeper.ps1') -Raw
        Expect ($source.Contains('$incumbentForbidden = @(Get-CoworkerIncumbentForbiddenRoots)')) 'purge list does not call the shared helper'
        Expect ($source -notmatch 'C:\\Users\\') 'Uninstall still carries a literal user profile path'
    }
    Check 'static: Update-CreditManagerDll config candidate uses CpaInstallRoot' {
        $source = Get-Content -LiteralPath (Join-Path $windowsDir 'Update-CreditManagerDll.ps1') -Raw
        Expect ($source.Contains('Join-Path $script:CpaInstallRoot ''config.yaml''')) 'config candidate not built from CpaInstallRoot'
        Expect ($source -notmatch 'C:\\Program Files\\CLIProxyAPI') 'literal CPA install root remains'
    }
    Check 'static: each mutating script asserts resolved locations before taking the lock' {
        foreach ($name in 'Install-CoworkerKeeper.ps1', 'Register-CoworkerKeeperService.ps1', 'Test-CoworkerKeeperDeployment.ps1', 'Upgrade-CoworkerKeeper.ps1', 'Rollback-CoworkerKeeper.ps1', 'Uninstall-CoworkerKeeper.ps1') {
            $source = Get-Content -LiteralPath (Join-Path $windowsDir $name) -Raw
            $assertAt = $source.IndexOf('Assert-CoworkerLocationsResolved')
            Expect ($assertAt -gt 0) "$name does not assert resolved locations"
            $returnAt = $source.IndexOf('if ($FunctionsOnly) { return }')
            if ($returnAt -gt 0) { Expect ($assertAt -gt $returnAt) "$name asserts before the FunctionsOnly return" }
            $lockAt = $source.IndexOf('Enter-CoworkerOperationLock')
            if ($lockAt -gt 0) { Expect ($assertAt -lt $lockAt) "$name asserts after taking the lock" }
        }
    }
    Check 'static: every C:\Users path in deploy/coworker or the launcher names a placeholder account' {
        $allowedAccounts = @('Fixture', 'FixtureUser', 'SomeoneElse', 'RUNNER~1', 'example', '<user>')
        $userPathPattern = '(?i)[A-Za-z]:[\\/]+Users[\\/]+([^\\/\s''"\)\]\*]+)'
        $coworkerDir = Split-Path -Parent $windowsDir
        $repoRoot = Split-Path -Parent (Split-Path -Parent $coworkerDir)
        $launcherPath = Join-Path $repoRoot 'scripts' 'Start-CoworkerDeployment.ps1'
        $files = @(Get-ChildItem -LiteralPath $coworkerDir -Recurse -File) + @(Get-Item -LiteralPath $launcherPath)
        $offenders = @(
            $files | Select-String -Pattern $userPathPattern -AllMatches | Where-Object {
                @($_.Matches | Where-Object { $_.Groups[1].Value -notin $allowedAccounts }).Count -gt 0
            } | ForEach-Object { $_.Path } | Sort-Object -Unique
        )
        Expect ($offenders.Count -eq 0) "a C:\Users path names an account other than the placeholders, in: $($offenders -join ', ')"
    }
}
finally {
    Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "$($script:passed) passed, $($script:failed) failed"
if ($script:failed -gt 0) { exit 1 }
exit 0
