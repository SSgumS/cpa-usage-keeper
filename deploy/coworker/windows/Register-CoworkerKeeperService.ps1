<#
.SYNOPSIS
    Registers the coworker keeper as a service under its virtual account.

.DESCRIPTION
    Writes the WinSW v3 XML (runtime config: executable, args, working dir,
    log rotation) and registers the service through sc.exe — NOT through
    `winsw install`. The reason is load-bearing: NT SERVICE\<name> virtual
    accounts are created lazily by the SCM and do not resolve through
    LookupAccountName until the service exists. WinSW resolves the account
    before creating the service, so `winsw install` fails on every fresh
    machine. sc.exe stores the account string without validation; once the
    SCM entry exists, the virtual account resolves everywhere — including
    the ACL grants the installer applies afterwards.

    The service is created STOPPED, its SCM identity is proven to be exactly
    NT SERVICE\<name> (never LocalSystem), the firewall is probed, and only
    then is it started. Every failure after creation unwinds the SCM entry —
    a half-registered Automatic service must never survive.

    Idempotent: existing service is reconfigured in place. Stale firewall
    rules of ours are updated in place — never removed into a zero-coverage
    window.

.PARAMETER CreateOnly
    Strictly create-or-refuse: writes nothing, creates the service STOPPED,
    and verifies the SCM identity — then returns without firewall or start.
    An existing service with this name is an error, never a reconfiguration
    target: the installer's preflight proved absence, so anything present now
    belongs to somebody else. Used by the installer because ACL grants need
    the virtual account to resolve, which only happens once the SCM entry
    exists. Files need not exist in this phase. Never use standalone.

.PARAMETER OwnedByCaller
    Set by the installer when an earlier -CreateOnly call in the SAME install
    attempt already created the SCM entry. Registration failures then delete
    the entry, because it cannot predate this attempt. Without this switch a
    pre-existing service is never deleted — a failed reconfiguration of a
    working service must not become an outage.

.PARAMETER Commit
    Post-gate commit: the deployment gates have passed, so the service may now
    be promoted from Manual to Automatic start and given its recovery actions.
    Register keeps the service Manual throughout verification precisely so this
    is the ONE place auto-start and restart policy are enabled.
#>
[CmdletBinding()]
param(
    [switch] $CreateOnly,
    [switch] $OwnedByCaller,
    [switch] $Commit,
    # Explicit create/replace contract for the XML write. The installer
    # classified winsw.xml BEFORE handing control: if it was absent, Register
    # must write through exclusive create and a file that arrived meanwhile
    # must FAIL this write — never be overwritten as if replacing it were
    # authorized. In repair mode no caller intent exists, so existing XML is
    # simply overwritten as part of repair.
    [ValidateSet('Auto', 'CreateExclusive', 'Replace')]
    [string] $XmlWriteMode = 'Auto',
    # In-process transaction state. The installer passes a hashtable; Register
    # records exactly what it claimed (service created, XML created, firewall
    # created/reconciled + snapshot) the moment each claim succeeds. This
    # replaces fixed-name temp handoff files, which could go stale and be
    # mistaken for fresh proof.
    [hashtable] $TransactionState
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'CoworkerKeeper.Common.ps1')

Assert-Pwsh7
Assert-Administrator
Assert-CoworkerLocationsResolved
Enter-CoworkerOperationLock
try {

$exePath = Join-Path $script:CoworkerAppRoot 'cpa-usage-keeper.exe'
$winswExe = Join-Path $script:CoworkerAppRoot 'winsw.exe'
$winswXml = Join-Path $script:CoworkerAppRoot 'winsw.xml'
$envPath = Get-CoworkerEnvPath
$logDir = Join-Path $script:CoworkerConfigRoot 'logs'

if ($Commit) {
    # Commit phase: gates passed, so auto-start and recovery may be enabled.
    # Doing this anywhere earlier would let a failed installation look alive.
    Write-Step 'Committing service to automatic start with recovery actions'
    # Exit-code probe: an unreadable service is not an absent one, and commit
    # over a service whose state cannot be proven is not a commit.
    if ((Test-CoworkerServicePresence) -ne 'Present') {
        throw "Cannot commit: service $script:CoworkerServiceName does not exist — install first."
    }
    Set-CoworkerServiceStartMode -ScStartMode 'auto'
    # Two restarts (10s, 30s) then an explicit terminal none; failure counter
    # resets after a day. The terminal none is load-bearing: the SCM repeats
    # the last failure action forever, so restart/restart would loop endlessly.
    $savedFailurePref = $PSNativeCommandUseErrorActionPreference
    $PSNativeCommandUseErrorActionPreference = $false
    try {
        sc.exe failure $script:CoworkerServiceName reset= 86400 actions= restart/10000/restart/30000/none | Out-Null
        $failureExit = $LASTEXITCODE
    }
    finally {
        $PSNativeCommandUseErrorActionPreference = $savedFailurePref
    }
    if ($failureExit -ne 0) {
        throw "sc.exe failure-actions configuration failed with exit code $failureExit"
    }
    $parsedFailure = Get-CoworkerServiceFailureActions
    $shape = Test-CoworkerScFailureShape -Parsed $parsedFailure -ResetSeconds 86400 -RestartDelaysMs @(10000, 30000)
    if (-not $shape.Ok) {
        throw "SCM failure-action verification failed: $($shape.Failure)"
    }
    # Proof, not assumption: read the configured start mode back from SCM.
    $svcNow = Get-CimInstance -ClassName Win32_Service -Filter "Name='$($script:CoworkerServiceName)'" -ErrorAction SilentlyContinue
    if (-not $svcNow -or $svcNow.StartMode -ne 'Auto') {
        throw "Commit verification failed: SCM reports StartMode '$($svcNow.StartMode)', expected 'Auto'."
    }
    Write-Host 'Service committed to automatic start with recovery actions.' -ForegroundColor Green
    return
}

if (-not $CreateOnly) {
    foreach ($required in @($exePath, $winswExe, $envPath)) {
        if (-not (Test-Path -LiteralPath $required)) {
            throw "Required file missing: $required"
        }
    }
}

function ConvertTo-XmlText {
    param([Parameter(Mandatory)] [AllowEmptyString()] [string] $Value)
    return [System.Security.SecurityElement]::Escape($Value)
}

if (-not $CreateOnly) {
Write-Step 'Writing WinSW v3 service definition'
# Runtime configuration only: executable, arguments, working directory, log
# rotation. The service account is NOT in here — it is set through sc.exe,
# because the account name cannot resolve before the service exists.
# In -CreateOnly mode this write is skipped: the installer hardens the app-root
# ACL after this phase, and a file written before hardening would never inherit
# the service identity's read access.
$xml = @"
<service>
  <id>$(ConvertTo-XmlText $script:CoworkerServiceName)</id>
  <name>CPA Usage Keeper Coworker</name>
  <description>Independent coworker usage keeper instance (port $($script:CoworkerPort)); read-only sync from the incumbent keeper, never a CPA collector.</description>
  <executable>$(ConvertTo-XmlText $exePath)</executable>
  <workingdirectory>$(ConvertTo-XmlText $script:CoworkerAppRoot)</workingdirectory>
  <logpath>$(ConvertTo-XmlText $logDir)</logpath>
  <log mode="roll-by-size">
    <sizeThreshold>10240</sizeThreshold>
    <keepFiles>8</keepFiles>
  </log>
  <autoRefresh>false</autoRefresh>
</service>
"@
# Parse before replacing anything: a malformed definition must never reach SCM.
try {
    [xml]$xml | Out-Null
}
catch {
    throw "Generated WinSW XML is malformed — refusing to install: $($_.Exception.Message)"
}
# Exclusive semantics on the write itself, driven by the caller's explicit
# contract, not a fresh independent Test-Path: the installer's classification
# is the intent, and a foreign file arriving after it must never be silently
# treated as authorization to replace.
if ($XmlWriteMode -eq 'CreateExclusive') {
    # Exclusive create IS the ownership test: CreateNew atomically claims the
    # name or fails. A path-existence pre-check would race between check and
    # open; more importantly, the claim must be recorded as a FACT the caller
    # can trust even if the subsequent write fails — otherwise Install would
    # delete a file it never created.
    $xmlClaimed = $false
    try {
        $claimedXml = [IO.File]::Open($winswXml, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    }
    catch [System.IO.IOException] {
        throw "winsw.xml already exists but the caller classified it as new — a foreign file arrived mid-install. Refusing to overwrite it."
    }
    # Record the claim the instant it succeeds, BEFORE the content write: a
    # write failure must still leave this invocation as the proven owner, or
    # the file would be untracked while being attempt-created.
    if ($TransactionState) { $TransactionState['XmlCreated'] = $true }
    try {
        $bytes = [System.Text.UTF8Encoding]::new($false).GetBytes($xml.TrimEnd() + "`n")
        $claimedXml.Write($bytes, 0, $bytes.Length)
        $claimedXml.Flush()
    }
    finally {
        $claimedXml.Close()
    }
}
else {
    Write-Utf8NoBom -Path $winswXml -Text ($xml.TrimEnd() + "`n")
}
}

Write-Step 'Registering service through sc.exe'
# sc.exe argument quirk: the space after each '=' is required syntax.
$binPath = "`"$winswExe`""
# Ownership of the SCM entry is claimed ONLY on a successful `sc create` by
# this invocation — never inferred from a name lookup or a successful
# reconfiguration. In -CreateOnly the installer has just proved absence, so
# anything now present arrived after preflight and is foreign by definition;
# reconfiguring it would corrupt somebody else's service. Refuse instead.
$createdService = $false
$existing = $null
if ((Test-CoworkerServicePresence) -eq 'Present') {
    $existing = Get-Service -Name $script:CoworkerServiceName -ErrorAction Stop
}
# Repair-lane state, initialized for every lane: the standalone-create and
# -CreateOnly paths read these guards too, and an undefined read works only by
# accident under non-strict mode.
$repairPriorMode = $null
$repairPriorDelayed = $false
$repairStoppedByUs = $false
# Firewall ownership ledgers, read by the catch lane below: an early throw
# must find initialized values, not rely on non-strict-mode undefined reads.
$script:createdFirewallRule = $null
$script:ruleSnapshot = $null

if ($CreateOnly) {
    if ($existing) {
        throw "Service $script:CoworkerServiceName already exists — the installer's preflight proved absence, so this entry cannot belong to this attempt. Refusing to reconfigure a foreign service. Resolve it in services.msc before retrying."
    }
    sc.exe create $script:CoworkerServiceName binPath= $binPath start= disabled obj= $script:CoworkerServiceIdentity | Out-Null
    $createExit = $LASTEXITCODE
    if ($createExit -ne 0) {
        # 1073 = service already exists (another creator won the race) — not ours.
        throw "sc.exe create failed with exit code $createExit"
    }
    $createdService = $true
    if ($TransactionState) { $TransactionState['ServiceCreated'] = $true }
    Assert-CoworkerRegisteredService -ExpectedPathName $binPath | Out-Null
}
elseif ($existing) {
    # Full registration in repair mode: reconfigure in place, never owned.
    # Capture the prior start mode BEFORE stopping anything: if capture fails,
    # the service keeps running untouched — no outage from a mere probe. The
    # verification lane drops the service to demand, and without restoring it
    # afterwards a committed Automatic service silently loses its boot start.
    $repairPriorWmi = Get-CimInstance -ClassName Win32_Service -Filter "Name='$($script:CoworkerServiceName)'" -ErrorAction SilentlyContinue
    if (-not $repairPriorWmi) {
        # Unreadable config is not "no prior mode": proceeding would drop the
        # service to demand with nothing to restore from — a silent permanent
        # boot-start downgrade of a committed Automatic service.
        throw "Service $($script:CoworkerServiceName) exists but its configuration is unreadable — cannot capture its start mode; refusing to reconfigure it blindly."
    }
    $repairPriorMode = $repairPriorWmi.StartMode
    $repairPriorDelayed = [bool]$repairPriorWmi.DelayedAutoStart
    if ($repairPriorMode -eq 'Disabled' -and -not $OwnedByCaller) {
        # A deliberately disabled service is an operator decision, not a
        # reconfiguration target. BUT the installer's two-phase flow creates
        # the service disabled on purpose and then re-enters here with
        # -OwnedByCaller — that disable is OURS, and refusing it would make
        # every fresh install impossible.
        throw "Service $($script:CoworkerServiceName) is disabled — enable it in services.msc before reconfiguring."
    }
    # Remember what WE stopped: compensation restarts exactly that, never more
    # (a Manual service the operator left stopped must stay stopped).
    $repairStoppedByUs = $false
    if ($existing.Status -ne 'Stopped') {
        Stop-Service -Name $script:CoworkerServiceName -Force -ErrorAction Stop
        $repairStoppedByUs = $true
        # Verified stop: a surviving process would still answer /healthz and
        # make every verification below vacuous.
        $stopDeadline = (Get-Date).AddSeconds(20)
        $stopped = $false
        while ((Get-Date) -lt $stopDeadline) {
            $probeRepair = Get-Service -Name $script:CoworkerServiceName -ErrorAction SilentlyContinue
            if ($probeRepair -and $probeRepair.Status -eq 'Stopped') { $stopped = $true; break }
            Start-Sleep -Milliseconds 500
        }
        if (-not $stopped) {
            throw "Service $($script:CoworkerServiceName) did not reach Stopped within 20s — refusing to reconfigure an instance that may still be serving."
        }
    }
    # Manual start throughout verification: an Automatic service must never be
    # configured while the keeper is unproven, because a boot loop or a failed
    # gate would leave it respawning. Commit flips it to auto only after the
    # deployment gates pass. On config failure the service must not stay down:
    # it was running before this invocation and nothing of ours is in play.
    sc.exe config $script:CoworkerServiceName binPath= $binPath start= demand obj= $script:CoworkerServiceIdentity | Out-Null
    $configExit = $LASTEXITCODE
    if ($configExit -ne 0) {
        if ($repairPriorMode -eq 'Auto') {
            $repairCfgTarget = ConvertTo-ScStartMode -Mode $repairPriorMode -DelayedAuto $repairPriorDelayed
            if ($repairCfgTarget) { Set-CoworkerServiceStartMode -ScStartMode $repairCfgTarget }
        }
        if ($repairStoppedByUs) {
            try { Start-Service -Name $script:CoworkerServiceName -ErrorAction Stop } catch {
                Write-Host "WARNING: the prior service could not be restarted after the failed reconfiguration ($($_.Exception.Message)) — start it manually." -ForegroundColor Red
            }
        }
        throw "sc.exe config failed with exit code $configExit — service state unknown, refusing to continue."
    }
    Assert-CoworkerRegisteredService -ExpectedPathName $binPath | Out-Null
}
else {
    sc.exe create $script:CoworkerServiceName binPath= $binPath start= demand obj= $script:CoworkerServiceIdentity | Out-Null
    $createExit = $LASTEXITCODE
    if ($createExit -ne 0) {
        throw "sc.exe create failed with exit code $createExit"
    }
    $createdService = $true
    if ($TransactionState) { $TransactionState['ServiceCreated'] = $true }
    Assert-CoworkerRegisteredService -ExpectedPathName $binPath | Out-Null
}
# From here the service exists in SCM. Every failure path below must leave no
# half-registered service behind — a registered-but-unverified service with
# Automatic start would come back on reboot looking healthy.
try {
    sc.exe description $script:CoworkerServiceName "Independent coworker usage keeper instance (port $($script:CoworkerPort)); read-only sync from the incumbent keeper." | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "sc.exe description failed with exit code $LASTEXITCODE"
    }
    # Recovery actions are NOT set here. They are part of the commit phase:
    # configuring them before the gates pass means a keeper that fails startup
    # proof gets respawned by the SCM in a loop while the install is unwinding.
    # Set-CoworkerServiceCommit applies them together with Automatic start.

    Write-Step 'Verifying the service identity is the virtual account'
    # The whole isolation model rests on this. The gate must prove the truth
    # from SCM, not trust how the service was registered.
    Assert-CoworkerRegisteredService -ExpectedPathName $binPath | Out-Null

    if ($CreateOnly) {
        # Installer phase boundary: identity is proven, the account now
        # resolves for ACL grants. Firewall and start happen in the full run.
        Write-Host 'Service entry created stopped; identity verified.' -ForegroundColor Green
        return
    }

    Write-Step 'Ensuring the port is reachable from the declared scope'
    Assert-CoworkerNoForeignExposure
    $ruleName = "$($script:CoworkerServiceName)-TCP$($script:CoworkerPort)"
    # Ownership heuristic: firewall rules carry no owner field, so the exact
    # deployment-specific name plus our traffic shape is the only available
    # proof. A rule matching name but a foreign shape is treated as foreign —
    # editing or deleting someone else's rule is worse than leaving residue.
    $ourRule = Get-NetFirewallRule -Name $ruleName -ErrorAction SilentlyContinue
    $ourRuleMatches = $false
    $ourRuleOwned = $false
    if ($ourRule) {
        $addrFilter = $ourRule | Get-NetFirewallAddressFilter
        $portFilter = $ourRule | Get-NetFirewallPortFilter
        # One shared predicate across Register and Uninstall — a divergence
        # means one script reconciles a rule the other refuses to remove.
        $ourRuleOwned = Test-CoworkerFirewallRuleOwned -Rule $ourRule -Port $script:CoworkerPort
        # A correctly shaped rule also carries no stale filters this toolset
        # never writes: no local-address or remote-port restrictions.
        $noStaleFilters = (
            (-not $addrFilter.LocalAddress -or (@($addrFilter.LocalAddress) -contains 'Any')) -and
            (-not $portFilter.RemotePort -or "$($portFilter.RemotePort)" -eq 'Any')
        )
        $ourRuleMatches = (
            $ourRuleOwned -and
            $noStaleFilters -and
            $ourRule.Action -eq 'Allow' -and
            $ourRule.Enabled -eq 'True' -and
            $ourRule.Profile -eq 'Private' -and
            (Test-CoworkerRemoteAddressSetEqual -Actual @($addrFilter.RemoteAddress) -Expected $script:CoworkerAllowedRemoteAddress) -and
            ((@($portFilter.LocalPort) -join ',') -eq "$($script:CoworkerPort)")
        )
    }

    if ($ourRuleMatches) {
        # A correctly shaped rule is not coverage when a block rule overrides
        # it — probe effectiveness here exactly like the update/create paths.
        if (-not (Test-CoworkerPortCovered)) {
            throw "The coworker firewall rule exists and is shaped correctly, but the port still probes as unreachable — a block rule or policy overrides it. Fix the firewall policy before continuing."
        }
        Write-Step 'Port already covered by the configured rule'
    }
    elseif ($ourRuleOwned) {
        # Reconcile BEFORE the foreign-coverage check: the stale rule itself
        # (e.g. an old broad Any scope) would otherwise satisfy the probe and
        # the declared narrower scope would never take effect. Rewrite in
        # place — remove/recreate would open a zero-coverage window on failure.
        Write-Step "Updating the coworker firewall rule to TCP $($script:CoworkerPort) / scope $($script:CoworkerAllowedRemoteAddress)"
        # Snapshot the rule's original shape BEFORE rewriting: a failure after
        # this point must restore what was there, not leave a half-reconciled
        # rule. Recorded against the inspected instance so a same-named swap-in
        # cannot be restored-over either.
        # Snapshot EVERY field the reconcile will change. LocalAddress and
        # RemotePort are not optional extras: restoring only the named-shape
        # fields and forcing both to Any silently widens a rule that originally
        # restricted them. The instance name+store are recorded so a restore
        # that no longer matches can refuse rather than rewrite a replacement.
        $snapAddrFilter = $ourRule | Get-NetFirewallAddressFilter
        $snapPortFilter = $ourRule | Get-NetFirewallPortFilter
        $script:ruleSnapshot = @{
            Direction     = $ourRule.Direction
            Action        = $ourRule.Action
            Enabled       = $ourRule.Enabled
            Profile       = $ourRule.Profile
            RemoteAddress = @($snapAddrFilter.RemoteAddress)
            LocalAddress  = @($snapAddrFilter.LocalAddress)
            LocalPort     = @($snapPortFilter.LocalPort)
            RemotePort    = @($snapPortFilter.RemotePort)
            Protocol      = $snapPortFilter.Protocol
            RuleName      = $ourRule.Name
        }
        # Bind the write to the INSPECTED instance: Set-NetFirewallRule by name
        # alone could act on a same-named rule swapped in between inspection and
        # write. -AssociatedNetFirewallRule from the inspected object keeps the
        # update on the exact rule whose shape was just verified.
        # Record the reconciliation intent and snapshot BEFORE the write: a
        # probe failure must not strand compensation solely inside Register —
        # the caller needs the original settings regardless of how this ends.
        if ($TransactionState) {
            $TransactionState['FwAction'] = 'reconciled'
            $TransactionState['FwSnapshot'] = $script:ruleSnapshot
        }
        $ourRule | Set-NetFirewallRule -Direction Inbound -Action Allow -Enabled True -Profile Private `
            -Protocol TCP -LocalPort $script:CoworkerPort -RemoteAddress (Get-CoworkerScopeTokens -Scope $script:CoworkerAllowedRemoteAddress) `
            -RemotePort Any -LocalAddress Any `
            -ErrorAction Stop | Out-Null
        if (-not (Test-CoworkerPortCovered)) {
            throw "Firewall rule update did not produce a reachable port — a block rule or policy may override it. Fix the firewall policy before continuing."
        }
    }
    elseif (Test-CoworkerPortCovered) {
        # A pre-existing rule already allows the port; create nothing.
        Write-Step 'Port already allowed by an existing firewall rule — creating nothing'
        if ($TransactionState) { $TransactionState['FwAction'] = 'none' }
    }
    else {
        Write-Step "Creating firewall rule for TCP $($script:CoworkerPort) only"
        # Track the created instance so a later start/health failure removes
        # exactly this rule — an attempt-created rule must not outlive a failed
        # install.
        $script:createdFirewallRule = New-NetFirewallRule -Name $ruleName -DisplayName 'CPA Usage Keeper Coworker' `
            -Direction Inbound -Protocol TCP -LocalPort $script:CoworkerPort `
            -RemoteAddress (Get-CoworkerScopeTokens -Scope $script:CoworkerAllowedRemoteAddress) `
            -Action Allow -Profile Private -ErrorAction Stop
        # Creation is a FACT this invocation can prove — record it in-process,
        # never inferred afterwards from a name probe.
        if ($TransactionState) { $TransactionState['FwAction'] = 'created' }
        if (-not (Test-CoworkerPortCovered)) {
            throw "Firewall rule was created but the port still probes as unreachable — a block rule or policy may override it. Fix the firewall policy before continuing."
        }
    }

    Write-Step 'Starting service'
    Start-Service -Name $script:CoworkerServiceName -ErrorAction Stop

    Write-Step 'Waiting for the service to answer /healthz'
    Wait-HealthyEndpoint -Url (Get-CoworkerHealthUrls).Health -Label 'coworker keeper' -TimeoutSeconds 45

    # Repair lane only: the service was dropped to demand for verification,
    # but a committed Automatic service must not stay downgraded — restore
    # exactly what was there before this invocation. Create lanes leave the
    # mode alone: the installer's commit step owns that decision.
    if ($repairPriorMode -eq 'Auto') {
        $repairTarget = ConvertTo-ScStartMode -Mode $repairPriorMode -DelayedAuto $repairPriorDelayed
        Set-CoworkerServiceStartMode -ScStartMode $repairTarget
    }
}
catch {
    $reason = $_.Exception.Message
    Write-Host "Registration failed: $reason" -ForegroundColor Yellow
    # Remove a firewall rule this invocation created before failing — an
    # attempt-created rule must never outlive a failed install. A rule this
    # invocation only RECONFIGURED is different: restore its original shape.
    if ($script:createdFirewallRule) {
        try {
            $script:createdFirewallRule | Remove-NetFirewallRule -ErrorAction SilentlyContinue
        }
        catch {
            Write-Host "WARNING: could not remove the firewall rule created by this invocation — inspect it in the firewall console." -ForegroundColor Red
        }
    }
    elseif ($script:ruleSnapshot) {
        try {
            $snap = $script:ruleSnapshot
            $ruleName = "$($script:CoworkerServiceName)-TCP$($script:CoworkerPort)"
            # Restore EXACTLY what was captured: forcing RemotePort/LocalAddress
            # to Any here would silently widen a rule that originally restricted
            # them, and a restore that widens a pre-existing rule is worse than
            # no restore at all.
            Set-NetFirewallRule -Name $ruleName -Direction $snap.Direction -Action $snap.Action -Enabled $snap.Enabled `
                -Profile $snap.Profile -Protocol $snap.Protocol -LocalPort $snap.LocalPort `
                -RemoteAddress $snap.RemoteAddress -RemotePort $snap.RemotePort -LocalAddress $snap.LocalAddress -ErrorAction Stop | Out-Null
            Write-Host '  restored the firewall rule to its pre-reconcile shape.' -ForegroundColor Yellow
        }
        catch {
            Write-Host "WARNING: the coworker firewall rule was rewritten but could not be restored to its original shape — review it in the firewall console." -ForegroundColor Red
        }
    }
    if (-not $createdService -and -not $OwnedByCaller) {
        # The service pre-existed this invocation or creation failed partway —
        # deleting it would turn a reconfiguration failure into an outage. It
        # may carry partial settings from this attempt; that is reported, not
        # silently destroyed.
        Write-Host "The service entry was not created by this invocation — leaving it in place. Inspect 'sc.exe qc $script:CoworkerServiceName' before retrying." -ForegroundColor Yellow
        # The repair lane dropped this service to demand and stopped it: a
        # committed Automatic service must not stay downgraded and dead because
        # a verification step failed. Best effort only — the original error is
        # the one that matters, and it must never be masked.
        if ($repairPriorMode -eq 'Auto') {
            $repairRestoreTarget = ConvertTo-ScStartMode -Mode $repairPriorMode -DelayedAuto $repairPriorDelayed
            try {
                Set-CoworkerServiceStartMode -ScStartMode $repairRestoreTarget
            }
            catch {
                Write-Host "WARNING: could not restore the prior start mode ($($_.Exception.Message)) — set it manually in services.msc." -ForegroundColor Red
            }
        }
        # Restart is independent of start mode: a running MANUAL service the
        # repair stopped deserves its process back exactly as much as an
        # Automatic one — the gate is only "did WE stop it".
        if ($repairStoppedByUs) {
            try {
                Start-Service -Name $script:CoworkerServiceName -ErrorAction Stop
                Write-Host '  prior service restarted with its original startup policy.' -ForegroundColor Yellow
            }
            catch {
                Write-Host "WARNING: the prior service could not be restarted ($($_.Exception.Message)) — it is stopped; start it manually." -ForegroundColor Red
            }
        }
        throw "Service reconfiguration failed (existing registration preserved): $reason"
    }
    Write-Host 'Removing the service entry this invocation created.' -ForegroundColor Yellow
    Stop-Service -Name $script:CoworkerServiceName -Force -ErrorAction SilentlyContinue
    # A failing native command must not abort the unwind before the exit code is
    # read (and must not replace the original error) — pin the preference off
    # for this call, restore it after.
    $savedNativePref = $PSNativeCommandUseErrorActionPreference
    $PSNativeCommandUseErrorActionPreference = $false
    try {
        & sc.exe delete $script:CoworkerServiceName | Out-Null
        $deleteExit = $LASTEXITCODE
    }
    catch {
        # An invocation error (binary missing, access denied to spawn) must not
        # stop the rest of the unwind or swallow the original error.
        Write-Host "WARNING: could not invoke sc.exe delete: $($_.Exception.Message)" -ForegroundColor Red
        $deleteExit = -1
    }
    finally {
        $PSNativeCommandUseErrorActionPreference = $savedNativePref
    }
    # Proof of absence, not an error-suppressed null: a successful delete can
    # still mean marked-for-deletion, and a swallowed lookup failure must never
    # read as "gone".
    if ($deleteExit -ne 0) {
        throw "Service registration failed AND cleanup is INCOMPLETE (sc.exe delete exit $deleteExit) — remove '$script:CoworkerServiceName' manually in services.msc. Original error: $reason"
    }
    try {
        Wait-CoworkerServiceAbsent -TimeoutSeconds 20
    }
    catch {
        throw "Service registration failed AND cleanup is INCOMPLETE ($($_.Exception.Message)) — remove '$script:CoworkerServiceName' manually in services.msc. Original error: $reason"
    }
    throw "Service registration failed and was unwound: $reason"
}
Write-Host 'Service registered, running under the virtual account, and healthy.' -ForegroundColor Green
}
finally {
    Exit-CoworkerOperationLock
}
