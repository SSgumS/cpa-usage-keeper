<#
.SYNOPSIS
    Restores the previous coworker keeper binary from a recovery point.

.DESCRIPTION
    Stops the coworker service, restores the binary captured by the last
    upgrade, restarts, and requires readiness — not just SCM Running. If the
    upgrade ran an incompatible database migration, the operator may pass
    -RestoreDatabase to also restore the coworker-only database snapshot —
    main db and WAL/SHM sidecars as one consistent set, never mixed with
    foreign-generation sidecars. The incumbent database is NEVER part of any
    rollback.

.PARAMETER RecoveryDir
    Recovery directory created by Upgrade-CoworkerKeeper.ps1. Defaults to
    the newest directory under versions\.

.PARAMETER RestoreDatabase
    Also restore the coworker app.db snapshot from the recovery point. Only
    use when the failed upgrade migrated the schema incompatibly.

.PARAMETER RecoverInterrupted
    Consume an operation journal (operation=upgrade|rollback) left by an
    interrupted Upgrade or Rollback: restore binary, scripts, parser, optional
    DB set and the prior start mode from the journal's recovery point, then
    complete the journal only after /readyz.

.PARAMETER InheritedJournal
    Internal switch used when Upgrade invokes Rollback on a failed activation;
    the rollback reuses the existing upgrade journal instead of refusing on it.
#>
[CmdletBinding()]
param(
    [string] $RecoveryDir,
    [switch] $RestoreDatabase,
    # When invoked BY Upgrade after a failed activation, the upgrade's own
    # disable-before-stop is the reason the service is Disabled — that state
    # must not read as a pre-existing refusal. These carry the operator's
    # ORIGINAL startup policy, captured before any mutation, and take
    # precedence over whatever SCM currently reports.
    [string] $PriorStartMode,
    [switch] $PriorDelayedAuto,
    [string] $ParserPath,
    [switch] $RecoverInterrupted,
    [switch] $InheritedJournal,
    [switch] $FunctionsOnly
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'CoworkerKeeper.Common.ps1')

# ---------------------------------------------------------------------------
# Operation journal helpers (DL-017). Pure parsing helpers are defined before
# the FunctionsOnly return so tests can exercise them offline.
# ---------------------------------------------------------------------------
function Get-CoworkerJournalFieldList {
    param($Journal)
    if (-not $Journal) { throw 'Operation journal is missing.' }
    $values = [ordered]@{}
    if ($Journal.PSObject.Properties.Match('Fields').Count -gt 0 -and $Journal.Fields) {
        foreach ($key in $Journal.Fields.Keys) {
            $value = $Journal.Fields[$key]
            if ($value -is [array]) {
                if ($value.Count -gt 0) { $values[$key] = [string]$value[$value.Count - 1] }
            }
            else { $values[$key] = [string]$value }
        }
    }
    if (-not $values.Contains('operation') -and $Journal.PSObject.Properties.Match('Operation').Count -gt 0) {
        $values['operation'] = [string]$Journal.Operation
    }
    return $values
}

function Get-CoworkerJournalPlan {
    param($Journal)
    $fields = Get-CoworkerJournalFieldList -Journal $Journal
    $operation = if ($fields.Contains('operation')) { $fields['operation'] } else { '' }
    if ($operation -notin @('upgrade', 'rollback')) {
        throw "Journal operation '$operation' is not an interrupted upgrade/rollback — refusing to consume it."
    }
    # Only an unfinished operation is recoverable. A journal whose last status
    # is terminal belongs to an operation that already finished: rolling it back
    # would undo a completed generation.
    if ($fields.Contains('status') -and $fields['status'] -ne 'in-progress') {
        throw "Journal records status '$($fields['status'])' — the operation already finished, so there is nothing to recover. The journal was NOT deleted."
    }
    $startMode = if ($fields.Contains('prior_start_mode')) { $fields['prior_start_mode'] } else { '' }
    if ($startMode -notin @('Auto', 'Manual', 'Disabled')) {
        throw "Journal prior_start_mode '$startMode' is invalid — cannot restore the startup policy."
    }
    $delayed = $false
    if ($fields.Contains('prior_delayed_auto')) {
        $delayedText = $fields['prior_delayed_auto']
        if ($delayedText -notin @('true', 'false')) {
            throw "Journal prior_delayed_auto '$delayedText' is invalid."
        }
        $delayed = ($delayedText -eq 'true')
    }
    $recovery = if ($fields.Contains('recovery_dir')) { $fields['recovery_dir'] } else { '' }
    if (-not $recovery) { throw 'Journal has no recovery_dir — cannot locate the recovery point.' }
    $restoreDb = $false
    $restoreDbRecorded = $false
    if ($fields.Contains('restore_database')) {
        $restoreDbText = $fields['restore_database']
        if ($restoreDbText -notin @('true', 'false')) {
            throw "Journal restore_database '$restoreDbText' is invalid."
        }
        $restoreDbRecorded = $true
        $restoreDb = ($restoreDbText -eq 'true')
    }
    $compensationTargets = [System.Collections.Generic.List[object]]::new()
    $compensationAbsent = [System.Collections.Generic.List[object]]::new()
    $entries = if ($Journal.PSObject.Properties.Match('Entries').Count -gt 0) { @($Journal.Entries) } else { @() }
    foreach ($entry in $entries) {
        if ($entry -cmatch '^compensation_target=(.*)$') {
            $parts = ConvertFrom-CoworkerCompensationRecord -Value $Matches[1] -FieldCount 4
            $compensationTargets.Add([pscustomobject]@{ Kind = $parts[0]; Live = $parts[1]; Archive = $parts[2]; Sha256 = $parts[3] })
        }
        elseif ($entry -cmatch '^compensation_absent=(.*)$') {
            $parts = ConvertFrom-CoworkerCompensationRecord -Value $Matches[1] -FieldCount 2
            $compensationAbsent.Add([pscustomobject]@{ Kind = $parts[0]; Live = $parts[1] })
        }
    }
    return [pscustomobject]@{
        Operation       = $operation
        RecoveryDir     = $recovery
        PriorStartMode  = $startMode
        PriorDelayedAuto = $delayed
        RestoreDatabase = $restoreDb
        RestoreDatabaseRecorded = $restoreDbRecorded
        HoldRecorded    = [bool]$fields.Contains('hold')
        CompensationTargets = @($compensationTargets)
        CompensationAbsent  = @($compensationAbsent)
        Phase           = if ($fields.Contains('phase')) { $fields['phase'] } else { '' }
        PriorState      = if ($fields.Contains('prior_state')) { $fields['prior_state'] } else { '' }
        StagedVersion   = if ($fields.Contains('staged_version')) { $fields['staged_version'] } else { '' }
    }
}

# A recovery point is restored only from inside the protected versions folder, so a
# journal edited to point elsewhere cannot make recovery copy arbitrary files in.
function Assert-CoworkerRecoveryDirContained {
    param([Parameter(Mandatory)] [string] $RecoveryDir)
    $versionsDir = [IO.Path]::Combine($script:CoworkerAppRoot, 'versions')
    if (-not (Test-CoworkerLocationWithin -Child $RecoveryDir -Parent $versionsDir)) {
        throw "Recovery point '$RecoveryDir' is outside the protected versions folder — refusing to restore from it. No files were changed."
    }
}

# Compensation inventory record: "kind|live|archive|sha256" for a restore target and
# "kind|live" for a member that must be absent. Kinds are a closed set and every live
# path must sit inside a deployment root, so a tampered journal cannot direct writes
# elsewhere. Only restore targets carry an archive, which must sit inside the app root.
$script:CoworkerCompensationKinds = @('bin', 'script', 'parser', 'db')
function ConvertFrom-CoworkerCompensationRecord {
    param([Parameter(Mandatory)] [string] $Value, [Parameter(Mandatory)] [int] $FieldCount)
    $fields = @($Value -split '\|')
    if ($fields.Count -ne $FieldCount) { throw 'Journal compensation record is malformed. Journal left intact; no archive was restored.' }
    if ($script:CoworkerCompensationKinds -cnotcontains $fields[0]) {
        throw "Journal compensation kind '$($fields[0])' is unknown. Journal left intact; no archive was restored."
    }
    $live = $fields[1]
    $insideAppRoot = Test-CoworkerPathWithin $live $script:CoworkerAppRoot
    $insideConfigRoot = [bool]$script:CoworkerConfigRoot -and (Test-CoworkerPathWithin $live $script:CoworkerConfigRoot)
    if (-not $insideAppRoot -and -not $insideConfigRoot) {
        throw "Journal compensation target '$live' is outside the deployment roots. Journal left intact; no archive was restored."
    }
    if ($FieldCount -eq 4) {
        if ($fields[3] -cnotmatch '^[0-9a-f]{64}$') { throw 'Journal compensation hash is invalid. Journal left intact; no archive was restored.' }
        if (-not (Test-CoworkerPathWithin $fields[2] $script:CoworkerAppRoot)) {
            throw "Journal compensation archive '$($fields[2])' is outside the app root. Journal left intact; no archive was restored."
        }
    }
    return $fields
}

# Builds the complete restore inventory and hashes every archive copy. Runs BEFORE the
# first compensating write: a missing or unreadable archive throws here, so nothing live
# has been touched yet, and every restore target carries the hash recovery will verify.
function New-CoworkerCompensationInventoryLines {
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Targets,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Absent
    )
    $lines = [System.Collections.Generic.List[string]]::new()
    foreach ($target in $Targets) {
        $sha = (Get-FileHash -LiteralPath $target.Archive -Algorithm SHA256).Hash.ToLowerInvariant()
        $lines.Add("compensation_target=$($target.Kind)|$($target.Live)|$($target.Archive)|$sha")
    }
    foreach ($member in $Absent) {
        $lines.Add("compensation_absent=$($member.Kind)|$($member.Live)")
    }
    return $lines.ToArray()
}

# Sets the recorded startup policy. A recorded hold leaves the service Disabled on
# purpose, so restoring the prior policy is the only way to start it again.
function Restore-CoworkerHeldStartMode {
    param([Parameter(Mandatory)] $Plan, [Parameter(Mandatory)] [hashtable] $Ops)
    $scMode = ConvertTo-ScStartMode -Mode $Plan.PriorStartMode -DelayedAuto $Plan.PriorDelayedAuto
    if (-not $scMode) { throw "Unsupported journal start mode '$($Plan.PriorStartMode)' - journal left intact." }
    & $Ops.SetStartMode $scMode
}

# Compensation recovery, lane chosen by the last phase marker of the revert:
#   started  - copies may be partial. The writer must be proven Stopped. Every recorded
#              target is restored from its hash-verified archive, every recorded absence is
#              removed, all targets are verified, then 'verified' is recorded before any start.
#   verified - every copy was verified before the start. The service may have run since
#              and written the database, so only non-database members are re-verified.
#   ready    - readiness was reached before. Non-database members are re-verified.
# Lanes started and verified/ready end with the start (prior policy restored first when a
# hold was recorded), readiness, and the 'ready' marker. The database is never copied
# after the service may have run.
function Invoke-CoworkerCompensationRecovery {
    param(
        [Parameter(Mandatory)] $Plan,
        [Parameter(Mandatory)] [hashtable] $Ops
    )
    if (@($Plan.CompensationTargets).Count -eq 0) {
        throw 'The journal records a compensation without its restore inventory. Journal left intact; no archive was restored.'
    }
    $presence = & $Ops.GetPresence
    if ($presence -ne 'Present') { throw "Service presence is '$presence' - journal left intact for manual review." }
    $state = & $Ops.GetServiceState
    if ($Plan.Phase -ceq 'rollback-compensation-started') {
        if ([string]$state.State -cne 'Stopped') {
            throw "Service state is '$($state.State)', not Stopped - the writer is not proven stopped. Journal left intact; no archive was restored."
        }
        foreach ($target in @($Plan.CompensationTargets)) {
            if ([string](& $Ops.GetFileSha256 $target.Archive) -cne $target.Sha256) {
                throw "Archive $($target.Archive) no longer matches its recorded hash. Journal left intact; no archive was restored."
            }
        }
        foreach ($target in @($Plan.CompensationTargets)) {
            & $Ops.CopyFile $target.Archive $target.Live
        }
        foreach ($member in @($Plan.CompensationAbsent)) {
            if (& $Ops.PathExists $member.Live) { & $Ops.RemoveFile $member.Live }
        }
        foreach ($target in @($Plan.CompensationTargets)) {
            if ([string](& $Ops.GetFileSha256 $target.Live) -cne $target.Sha256) {
                throw "Restored $($target.Live) does not match its recorded hash. Journal left intact; the service was not started."
            }
        }
        foreach ($member in @($Plan.CompensationAbsent)) {
            if (& $Ops.PathExists $member.Live) { throw "$($member.Live) survived the reversion. Journal left intact; the service was not started." }
        }
        & $Ops.AppendJournal 'phase=rollback-compensation-verified'
    }
    else {
        if ([string]$state.State -cnotin @('Running', 'Stopped')) {
            throw "Service state is '$($state.State)' (transitional) - journal left intact; retry once it settles."
        }
        foreach ($target in @($Plan.CompensationTargets | Where-Object { $_.Kind -cne 'db' })) {
            if ([string](& $Ops.GetFileSha256 $target.Live) -cne $target.Sha256) {
                throw "Restored $($target.Live) no longer matches its recorded hash. Journal left intact."
            }
        }
        foreach ($member in @($Plan.CompensationAbsent | Where-Object { $_.Kind -cne 'db' })) {
            if (& $Ops.PathExists $member.Live) { throw "$($member.Live) reappeared after the reversion. Journal left intact." }
        }
    }
    $current = & $Ops.GetServiceState
    if ([string]$current.StartMode -cne $Plan.PriorStartMode) {
        Restore-CoworkerHeldStartMode -Plan $Plan -Ops $Ops
    }
    if ([string]$current.State -cne 'Running') { & $Ops.StartService }
    & $Ops.WaitReady
    if ($Plan.Phase -cne 'rollback-compensation-ready') { & $Ops.AppendJournal 'phase=rollback-compensation-ready' }
    return 'compensated'
}

# A recovered generation whose journal recorded a Stopped service is left stopped: the
# prior startup policy is restored, nothing is started, the journal closes as recovered,
# and verification is left to the operator.
function Invoke-CoworkerStoppedRecoveryCompletion {
    param([Parameter(Mandatory)] $Plan, [Parameter(Mandatory)] [hashtable] $Ops)
    Restore-CoworkerHeldStartMode -Plan $Plan -Ops $Ops
    & $Ops.CompleteJournal 'recovered'
    return 'verification pending'
}

# An inherited rollback (called by a failed Upgrade) must carry the database choice the
# upgrade journal recorded, never a different one: the journal is the operator's decision.
function Assert-CoworkerInheritedDatabaseDecision {
    param([Parameter(Mandatory)] $Plan, [Parameter(Mandatory)] [bool] $RestoreDatabase)
    if (-not $Plan.RestoreDatabaseRecorded) { return }
    if ([bool]$Plan.RestoreDatabase -ne $RestoreDatabase) {
        throw "Inherited rollback asked for database restore=$RestoreDatabase, but the upgrade journal records restore=$([bool]$Plan.RestoreDatabase). No files were changed."
    }
}

# The database is replaced only by a recorded decision. A recovery point that holds a
# database snapshot with no recorded decision is ambiguous, so recovery blocks; the
# snapshot's presence alone is never consent. A recorded decision is final: an operator
# -RestoreDatabase flag cannot override a journal that declined it.
function Resolve-CoworkerRecoveryDatabaseDecision {
    param([Parameter(Mandatory)] $Plan, [switch] $RequestedRestore)
    if ($Plan.RestoreDatabaseRecorded) {
        if ($RequestedRestore -and -not $Plan.RestoreDatabase) {
            throw 'Recovery was asked to restore the database, but the journal records that the database replacement was not approved. No files were changed.'
        }
        return [bool]$Plan.RestoreDatabase
    }
    $manifestPath = Join-Path $Plan.RecoveryDir 'manifest.txt'
    if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
        if ($RequestedRestore) { throw 'Recovery was asked to restore the database, but the recovery point has no manifest. No files were changed.' }
        return $false
    }
    $members = [IO.File]::ReadAllText($manifestPath) -split "`r?`n" | ForEach-Object { $_.Trim() }
    if ($members -contains 'app.db.backup') {
        throw "The recovery point holds a database snapshot, but the journal records no database decision. Recovery is blocked so the database is not replaced without approval. No files were changed; reconcile manually."
    }
    if ($RequestedRestore) { throw 'Recovery was asked to restore the database, but the recovery point holds no database snapshot. No files were changed.' }
    return $false
}

# Prior start-mode overrides belong to a run that inherits or recovers an existing journal. A standalone
# rollback captures the live service state and owns the journal it starts, so an override there is refused.
function Assert-CoworkerPriorOverrideScope {
    param(
        [AllowEmptyString()] [string] $PriorStartMode,
        [bool] $PriorDelayedAuto,
        [bool] $InheritedJournal,
        [bool] $RecoverInterrupted
    )
    if ([string]::IsNullOrEmpty($PriorStartMode) -and -not $PriorDelayedAuto) { return }
    if ($InheritedJournal -or $RecoverInterrupted) { return }
    throw 'Prior start-mode overrides are reserved for journal-inherited or recovered runs. A standalone rollback captures the live service state and starts its own journal. No files were changed.'
}

# Journal field sets for the two operations. Built here, not inline, so the
# recorded prior running state and version are testable.
function New-CoworkerRollbackJournalFields {
    param(
        [Parameter(Mandatory)] [string] $PriorStartMode,
        [Parameter(Mandatory)] [bool] $PriorDelayedAuto,
        [Parameter(Mandatory)] [string] $PriorState,
        [Parameter(Mandatory)] [string] $RecoveryDir,
        [Parameter(Mandatory)] [bool] $RestoreDatabase
    )
    return ,([ordered]@{
        prior_start_mode   = $PriorStartMode
        prior_delayed_auto = $PriorDelayedAuto.ToString().ToLowerInvariant()
        prior_state        = $PriorState
        recovery_dir       = $RecoveryDir
        restore_database   = $RestoreDatabase.ToString().ToLowerInvariant()
    })
}

# Recovery lane for an interrupted operation, keyed by the LAST phase marker.
# Markers are written AFTER their step completes, except the *-started markers,
# which are written BEFORE a mutation so a crash inside that step is classed
# correctly. A rollback (standalone, or inherited from a failed Upgrade) writes
# only rollback- prefixed markers, so an upgrade journal carrying them is never
# read as an upgrade phase. Lanes:
#   unchanged - no live binary, scripts or database has been replaced
#   changed   - the live generation is or may be replaced: restore the recovery point
#   finalize  - the restored or committed generation is proven; only finish the journal
#   unknown   - not a phase this code writes; leave the journal intact
function Get-CoworkerRecoveryStage {
    param([Parameter(Mandatory)] [string] $Operation, [string] $Phase)
    if (@('upgrade', 'rollback') -cnotcontains $Operation) { return 'unknown' }
    if ([string]::IsNullOrEmpty($Phase)) { return 'unchanged' }
    if ($Phase.StartsWith('rollback-', [System.StringComparison]::Ordinal)) {
        if ($Phase -ceq 'rollback-readyz-passed') { return 'finalize' }
        if ($Phase -ceq 'rollback-compensation-started' -or $Phase -ceq 'rollback-compensation-verified') { return 'compensate' }
        if ($Phase -ceq 'rollback-compensation-ready') { return 'compensated' }
        $rollbackChangedPhases = @(
            'rollback-started', 'rollback-service-disabled', 'rollback-writer-stopped',
            'rollback-binary-replace-started', 'rollback-binary-restored',
            'rollback-scripts-restore-started', 'rollback-scripts-restored',
            'rollback-database-restore-started', 'rollback-database-restored'
        )
        if ($rollbackChangedPhases -ccontains $Phase) { return 'changed' }
        return 'unknown'
    }
    if ($Operation -ceq 'rollback') { return 'unknown' }
    $upgradeUnchangedPhases = @('journal-started', 'service-disabled', 'writer-stopped', 'recovery-captured')
    $upgradeChangedPhases = @('binary-replace-started', 'binary-swapped', 'service-started', 'gates-passed', 'commit-started', 'scripts-refresh-failed')
    if ($upgradeUnchangedPhases -ccontains $Phase) { return 'unchanged' }
    if ($upgradeChangedPhases -ccontains $Phase) { return 'changed' }
    if ($Phase -ceq 'scripts-refreshed') { return 'finalize' }
    return 'unknown'
}

# Service operations used by recovery, injected so the decision flow runs
# against fakes in tests and against SCM in production (New-CoworkerRecoveryOps).
# Every member is a scriptblock returning or throwing; nothing else touches SCM.
function Invoke-CoworkerUnchangedRecovery {
    param([Parameter(Mandatory)] $Plan, [Parameter(Mandatory)] [hashtable] $Ops)
    if ($Plan.PriorState -notin @('Running', 'Stopped')) {
        throw 'The journal does not record the prior running state, so the service cannot be restored to a proven state. Journal left intact.'
    }
    $presence = & $Ops.GetPresence
    if ($presence -ne 'Present') {
        throw "Service presence is '$presence' — journal left intact for manual review."
    }
    $current = & $Ops.GetServiceState
    if ($current.State -notin @('Running', 'Stopped')) {
        throw "Service state is '$($current.State)' (transitional) — journal left intact; retry once it settles."
    }
    if ($current.StartMode -ne $Plan.PriorStartMode -and $current.StartMode -ne 'Disabled') {
        throw "Service start mode is '$($current.StartMode)', matching neither the journal's prior mode nor the recovery disable — journal left intact."
    }
    if ($Plan.PriorState -eq 'Stopped' -and $current.State -eq 'Running') {
        throw 'Service is running but the journal recorded it as stopped — ambiguous; journal left intact.'
    }
    $scMode = ConvertTo-ScStartMode -Mode $Plan.PriorStartMode -DelayedAuto $Plan.PriorDelayedAuto
    if (-not $scMode) { throw "Unsupported journal start mode '$($Plan.PriorStartMode)' — journal left intact." }
    & $Ops.SetStartMode $scMode
    if ($Plan.PriorState -eq 'Running') {
        if ($current.State -ne 'Running') { & $Ops.StartService }
        & $Ops.WaitReady
    }
    return 'recovered'
}

# The new generation was gate-verified and committed (phase after scripts-refreshed
# for upgrade, readyz-passed for rollback). Finalize: prove the installed binary is
# the expected one, make sure the service runs with the recorded start mode, prove
# readiness, prune the recovery point. Binary and database are never touched here.
function Invoke-CoworkerFinalization {
    param([Parameter(Mandatory)] $Plan, [Parameter(Mandatory)] [hashtable] $Ops)
    # Readiness reached by a rollback (inside an upgrade journal or a standalone
    # rollback journal) finalizes to the RESTORED version in its recovery point.
    # Only a committed upgrade finalizes to the staged version.
    $restoredFinal = ($Plan.Phase -ceq 'rollback-readyz-passed')
    if ($restoredFinal) {
        $versionFile = Join-Path $Plan.RecoveryDir 'version.txt'
        if (-not (Test-Path -LiteralPath $versionFile -PathType Leaf)) {
            throw "Recovery point $($Plan.RecoveryDir) has no version.txt — cannot prove the restored binary. Journal left intact."
        }
        $expectedVersion = ([IO.File]::ReadAllText($versionFile)).Trim()
    }
    else {
        if ($Plan.Operation -cne 'upgrade') {
            throw "Phase '$($Plan.Phase)' is not finalizable for a $($Plan.Operation) journal — journal left intact."
        }
        if (-not $Plan.StagedVersion) {
            throw 'The journal has no staged_version, so the installed binary cannot be proven to be the gate-verified generation. Journal left intact.'
        }
        $expectedVersion = $Plan.StagedVersion
    }
    $presence = & $Ops.GetPresence
    if ($presence -ne 'Present') { throw "Service presence is '$presence' — journal left intact." }
    $current = & $Ops.GetServiceState
    if ($current.StartMode -ne $Plan.PriorStartMode) {
        # A recorded hold leaves the service Disabled on purpose; the prior policy is restored before readiness.
        if (-not ($Plan.HoldRecorded -and $current.StartMode -ceq 'Disabled')) {
            throw "Service start mode is '$($current.StartMode)', not the recorded '$($Plan.PriorStartMode)' — journal left intact."
        }
        Restore-CoworkerHeldStartMode -Plan $Plan -Ops $Ops
    }
    $installedVersion = & $Ops.GetInstalledVersion
    if ($installedVersion -cne $expectedVersion) {
        throw "Installed binary reports '$installedVersion' but the journal expects '$expectedVersion' — refusing to finalize; journal left intact."
    }
    if ($current.State -ne 'Running') { & $Ops.StartService }
    & $Ops.WaitReady
    if (-not $restoredFinal) { & $Ops.RunRetention $Plan.RecoveryDir }
    return 'finalized'
}

# A journal whose status is already terminal is a leftover of an operation that
# finished (its final delete failed). Clear it only when the service is present
# and not left Disabled; otherwise the state is ambiguous and the journal stays.
function Invoke-CoworkerTerminalJournalCleanup {
    param([Parameter(Mandatory)] $Journal, [Parameter(Mandatory)] [hashtable] $Ops)
    $terminal = @('completed', 'recovered', 'rolled-back', 'unwound', 'reverted')
    $status = [string]$Journal.Fields['status']
    if ($status -notin $terminal) {
        throw "Journal status '$status' is neither in-progress nor a known terminal state — journal left intact."
    }
    $presence = & $Ops.GetPresence
    if ($presence -ne 'Present') { throw "Service presence is '$presence' — stale journal left intact." }
    $current = & $Ops.GetServiceState
    if ($current.StartMode -eq 'Disabled') {
        throw "Stale journal with status '$status' while the service is Disabled — ambiguous; journal left intact."
    }
    return 'cleared'
}

# Real SCM and filesystem adapters for the recovery flow. Closures are created
# with GetNewClosure so each scriptblock keeps its own captured values.
function New-CoworkerRecoveryOps {
    param([Parameter(Mandatory)] [string] $TargetExe, [string] $ParserPath)
    $serviceName = $script:CoworkerServiceName
    $appRoot = $script:CoworkerAppRoot
    $upgradeScript = Join-Path $PSScriptRoot 'Upgrade-CoworkerKeeper.ps1'
    return @{
        GetPresence     = { Test-CoworkerServicePresence }.GetNewClosure()
        GetServiceState = {
            $svc = Get-CimInstance -ClassName Win32_Service -Filter "Name='$serviceName'" -ErrorAction Stop
            if (-not $svc) { throw "Service $serviceName configuration is unreadable." }
            [pscustomobject]@{ StartMode = [string]$svc.StartMode; State = [string]$svc.State }
        }.GetNewClosure()
        SetStartMode    = { param([string] $ScStartMode) Set-CoworkerServiceStartMode -ScStartMode $ScStartMode }.GetNewClosure()
        StartService    = { Start-Service -Name $serviceName -ErrorAction Stop }.GetNewClosure()
        WaitReady       = {
            Wait-HealthyEndpoint -Url (Get-CoworkerHealthUrls -ParserPath $ParserPath).Readyz `
                -Label 'coworker keeper readiness during recovery' -TimeoutSeconds 45
        }.GetNewClosure()
        GetInstalledVersion = { (& $TargetExe --version 2>&1 | Out-String).Trim() }.GetNewClosure()
        GetFileSha256   = { param([string] $Path) (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant() }
        CopyFile        = { param([string] $Source, [string] $Destination) Copy-Item -LiteralPath $Source -Destination $Destination -Force -ErrorAction Stop }
        RemoveFile      = { param([string] $Path) Remove-Item -LiteralPath $Path -Force -ErrorAction Stop }
        PathExists      = { param([string] $Path) Test-Path -LiteralPath $Path -PathType Leaf }
        AppendJournal   = { param([string] $Entry) Add-CoworkerJournalEntry -Entry $Entry }
        CompleteJournal = { param([string] $Status) Complete-CoworkerJournal -Status $Status }
        RunRetention    = {
            param([string] $KeepPath)
            . $upgradeScript -FunctionsOnly
            Invoke-CoworkerRecoveryPointRetention -VersionsRoot (Join-Path $appRoot 'versions') -KeepPath $KeepPath | Out-Null
        }.GetNewClosure()
    }
}

# Bounded count of pre-rollback database archives kept after a successful rollback.
# The just-captured archive is always kept; older ones beyond this count are removed.
$script:PreRollbackDataKeepCount = 3

# Unique path for the live database archive taken before a rollback touches it.
# The caller creates it with New-CoworkerProtectedDirectory inside its transaction,
# so a failed create is handled by that transaction's compensation.
function New-CoworkerPreRollbackDataPath {
    param([Parameter(Mandatory)] [string] $Root, [Parameter(Mandatory)] [string] $Stamp)
    return (Join-Path $Root ($Stamp + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6)))
}

# Selects pre-rollback archives to remove. The archive named by KeepPath is always
# kept; the remaining slots up to Keep go to the newest other archives by name.
function Get-CoworkerPreRollbackDataRetention {
    param(
        [Parameter(Mandatory)] [string] $Root,
        [string] $KeepPath,
        [Parameter(Mandatory)] [int] $Keep
    )
    if ($Keep -lt 1) { throw 'Pre-rollback data retention must keep at least one archive.' }
    if (-not (Test-Path -LiteralPath $Root -PathType Container)) { return @() }
    $dirs = @(Get-ChildItem -LiteralPath $Root -Directory -Force | Sort-Object Name -Descending)
    $keepers = [System.Collections.Generic.List[string]]::new()
    if ($KeepPath) {
        foreach ($dir in @($dirs | Where-Object { [string]::Equals($_.FullName, $KeepPath, [System.StringComparison]::OrdinalIgnoreCase) })) {
            $keepers.Add($dir.FullName)
        }
    }
    foreach ($dir in $dirs) {
        if ($keepers.Count -ge $Keep) { break }
        if (-not $keepers.Contains($dir.FullName)) { $keepers.Add($dir.FullName) }
    }
    return @($dirs | Where-Object { -not $keepers.Contains($_.FullName) } | ForEach-Object { $_.FullName })
}

function Invoke-CoworkerPreRollbackDataRetention {
    param(
        [Parameter(Mandatory)] [string] $Root,
        [string] $KeepPath,
        [Parameter(Mandatory)] [int] $Keep
    )
    $remove = @(Get-CoworkerPreRollbackDataRetention -Root $Root -KeepPath $KeepPath -Keep $Keep)
    $failed = [System.Collections.Generic.List[string]]::new()
    foreach ($path in $remove) {
        Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction SilentlyContinue
        if (Test-Path -LiteralPath $path) { $failed.Add($path) }
    }
    if ($failed.Count -gt 0) {
        Write-Host "WARNING: could not remove old pre-rollback data archives: $($failed -join ', ')" -ForegroundColor Red
    }
    return $remove
}

# Non-owned rollbacks (inherited from a failed upgrade, or interrupted re-entry)
# may hold a generation that already failed readiness. Only the standalone owner
# may re-enable, start or revert to the prior generation after a failure; the
# others hold the service stopped and leave the journal and archives in place.
function Invoke-CoworkerRollbackRestartGate {
    param(
        [Parameter(Mandatory)] [bool] $Owned,
        [Parameter(Mandatory)] [string] $FailureReason,
        [Parameter(Mandatory)] [string] $HeldState,
        [Parameter(Mandatory)] [scriptblock] $Restart
    )
    if (-not $Owned) {
        throw "$FailureReason Not restarted: the held generation may be the failed version. Service: $HeldState. The journal, pre-rollback archives and recovery point are intact. Re-run rollback with -RecoverInterrupted after resolving the cause."
    }
    & $Restart
}

# Non-owned failures disable the held service BEFORE it is stopped, so a reboot
# or crash-restart cannot start the failed generation. A disable that cannot be
# proven throws with the journal and archives retained.
function Disable-CoworkerHeldGeneration {
    param(
        [Parameter(Mandatory)] [bool] $Owned,
        [Parameter(Mandatory)] [string] $FailureReason,
        [Parameter(Mandatory)] [hashtable] $Ops
    )
    if ($Owned) { return }
    try {
        & $Ops.SetStartMode 'disabled'
        $observed = [string](& $Ops.GetServiceState).StartMode
    }
    catch {
        throw "$FailureReason Could not disable the held service before stopping it ($($_.Exception.Message)). Its startup type may still allow a start on reboot. The journal and archives are retained; set the service to Disabled in services.msc before anything else, then re-run with -RecoverInterrupted."
    }
    if ($observed -cne 'Disabled') {
        throw "$FailureReason Startup type reads '$observed' after the disable, not 'Disabled'. The journal and archives are retained; set the service to Disabled in services.msc before anything else, then re-run with -RecoverInterrupted."
    }
}

if ($FunctionsOnly) { return }

Assert-CoworkerPriorOverrideScope -PriorStartMode $PriorStartMode -PriorDelayedAuto ([bool]$PriorDelayedAuto) `
    -InheritedJournal ([bool]$InheritedJournal) -RecoverInterrupted ([bool]$RecoverInterrupted)

Assert-Pwsh7
Assert-Administrator
Assert-CoworkerLocationsResolved
# A standalone rollback refused at the journal gate must not hold a service it never touched.
$holdOnFailure = $true
Enter-CoworkerOperationLock
try {

# Journal gate: an existing journal blocks every normal rollback; only
# -RecoverInterrupted (or Upgrade's -InheritedJournal call) may consume one.
if ($RecoverInterrupted) {
    $journal = Assert-NoCoworkerJournal -AllowedOperations @('upgrade', 'rollback')
    if (-not $journal) {
        throw 'No operation journal found — nothing to recover.'
    }
    $recoveryOps = New-CoworkerRecoveryOps -TargetExe (Join-Path $script:CoworkerAppRoot 'cpa-usage-keeper.exe') -ParserPath $ParserPath
    if ([string]$journal.Fields['status'] -cne 'in-progress') {
        Invoke-CoworkerTerminalJournalCleanup -Journal $journal -Ops $recoveryOps | Out-Null
        Complete-CoworkerJournal -Status 'stale-cleared'
        Write-Host "Cleared a stale journal whose operation already finished (status=$($journal.Fields['status']))." -ForegroundColor DarkYellow
        return
    }
    try {
        $journalPlan = Get-CoworkerJournalPlan -Journal $journal
    }
    catch {
        # A journal that cannot be interpreted is still a crash record: keep
        # it and stop rather than guessing.
        throw "Operation journal at $($journal.Path) cannot be used for recovery: $($_.Exception.Message) The journal was NOT deleted."
    }
    Assert-CoworkerRecoveryDirContained -RecoveryDir $journalPlan.RecoveryDir
    # Every recovery run is an explicit, numbered resume attempt. A marker may repeat only inside a new attempt.
    Add-CoworkerJournalEntry -Entry ('resume-attempt=' + (Get-CoworkerNextResumeAttempt -Entries $journal.Entries))
    $recoveryStage = Get-CoworkerRecoveryStage -Operation $journalPlan.Operation -Phase $journalPlan.Phase
    switch ($recoveryStage) {
        'unchanged' {
            Invoke-CoworkerUnchangedRecovery -Plan $journalPlan -Ops $recoveryOps | Out-Null
            Complete-CoworkerJournal -Status 'recovered'
            Write-Host "Interrupted $($journalPlan.Operation) left the installation unchanged; prior start mode and running state restored." -ForegroundColor Green
            return
        }
        'finalize' {
            Invoke-CoworkerFinalization -Plan $journalPlan -Ops $recoveryOps | Out-Null
            Complete-CoworkerJournal -Status 'recovered'
            Write-Host "Interrupted $($journalPlan.Operation) had already committed the new generation; finalized without restoring the previous one." -ForegroundColor Green
            return
        }
        'compensate' {
            Invoke-CoworkerCompensationRecovery -Plan $journalPlan -Ops $recoveryOps | Out-Null
            Complete-CoworkerJournal -Status 'reverted'
            Write-Host "Interrupted $($journalPlan.Operation) was compensated on disk: the verified pre-rollback state is running and ready." -ForegroundColor Green
            return
        }
        'compensated' {
            Invoke-CoworkerCompensationRecovery -Plan $journalPlan -Ops $recoveryOps | Out-Null
            Complete-CoworkerJournal -Status 'reverted'
            Write-Host "Interrupted $($journalPlan.Operation) was already compensated; the verified pre-rollback state is ready. Database archives were not copied after the service could run." -ForegroundColor Green
            return
        }
        'changed' { }
        default {
            throw "Journal phase '$($journalPlan.Phase)' is not a recognised recovery phase for $($journalPlan.Operation) — journal NOT deleted."
        }
    }
    $RecoveryDir = $journalPlan.RecoveryDir
    $PriorStartMode = $journalPlan.PriorStartMode
    $PriorDelayedAuto = $journalPlan.PriorDelayedAuto
    $RestoreDatabase = Resolve-CoworkerRecoveryDatabaseDecision -Plan $journalPlan -RequestedRestore:$RestoreDatabase
}
elseif ($InheritedJournal) {
    # Called from Upgrade on a failed activation: reuse the upgrade journal
    # that Upgrade itself started. The caller owns it and completes it only
    # after this rollback returns verified; no unwind here may delete it.
    $journal = Assert-NoCoworkerJournal -AllowedOperations @('upgrade', 'rollback')
    if (-not $journal) {
        $journal = $null
    }
    else {
        Assert-CoworkerInheritedDatabaseDecision -Plan (Get-CoworkerJournalPlan -Journal $journal) -RestoreDatabase ([bool]$RestoreDatabase)
    }
}
else {
    $holdOnFailure = $false
    Assert-NoCoworkerJournal
    $holdOnFailure = $true
}
# Only a standalone rollback owns the journal it starts. A recovering or
# inherited journal is never completed or deleted on an unwind path.
$ownsJournal = -not ($RecoverInterrupted -or $InheritedJournal)

$versionsRoot = Join-Path $script:CoworkerAppRoot 'versions'
if (-not $RecoveryDir) {
    # A '.capturing-' directory is an unpublished staging remnant — a dot
    # prefix does NOT set the Windows Hidden attribute, so it must be excluded
    # explicitly or an interrupted capture becomes the newest "recovery point".
    $latest = Get-ChildItem -LiteralPath $versionsRoot -Directory -ErrorAction SilentlyContinue |
        Where-Object { -not $_.Name.StartsWith('.capturing-', [System.StringComparison]::OrdinalIgnoreCase) } |
        Sort-Object Name -Descending | Select-Object -First 1
    if (-not $latest) {
        throw "No recovery point found under $versionsRoot — cannot roll back."
    }
    $RecoveryDir = $latest.FullName
}
# Case-insensitive: NTFS is case-insensitive, so '.CAPTURING-x' names the same
# unpublished remnant as '.capturing-x'.
if ((Split-Path -Path $RecoveryDir -Leaf).StartsWith('.capturing-', [System.StringComparison]::OrdinalIgnoreCase)) {
    throw "Refusing to restore from '$RecoveryDir' — it is an unpublished capture remnant, possibly incomplete. No files were changed."
}

# Proof of completeness: Upgrade writes manifest.txt as the LAST step before
# publishing, listing every captured member. Absent, empty, or incomplete
# means the capture never finished — including a WAL-less database snapshot
# that would silently lose committed frames on restore.
$manifestPath = Join-Path $RecoveryDir 'manifest.txt'
if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
    throw "Recovery point $RecoveryDir has no completion manifest — it is either an interrupted capture or a legacy point that cannot be proven complete. No files were changed."
}
# The manifest is a fixed grammar, not a free-form list: the binary and version
# are mandatory, the database members are an explicit SET (all three or the
# main file alone — a main file with a declared-but-missing WAL is exactly the
# torn snapshot this must never restore), names are unique, and a final
# 'complete' marker proves the write finished rather than truncating mid-line.
# Raw records are validated EXACTLY as written — no trimming, no filtering.
# Trimming would let 'complete ' pass the marker test while a space-suffixed
# member name then fails to match any real file, and filtering blanks would
# hide a record appended after the terminator. Ordinal comparison throughout:
# PowerShell's default -eq/-contains/-notcontains are culture-aware and treat
# zero-width characters as equal, so 'complete'+U+200D would otherwise pass.
# Byte-level decoding, not ReadAllLines: that API auto-detects UTF-16/UTF-32
# via BOM and silently strips a UTF-8 BOM, so the same accepted records would
# appear for encodings the updater never writes. The manifest is written by
# Write-Utf8NoBom, so anything else is a foreign or corrupted file — fail on
# it rather than guess. Strict UTF-8 also rejects malformed sequences instead
# of substituting U+FFFD, which could make a bad byte look like a valid name.
$manifestBytes = [IO.File]::ReadAllBytes($manifestPath)
if ($manifestBytes.Length -ge 3 -and $manifestBytes[0] -eq 0xEF -and $manifestBytes[1] -eq 0xBB -and $manifestBytes[2] -eq 0xBF) {
    throw "Recovery point $RecoveryDir has a BOM-prefixed manifest — the updater writes UTF-8 without BOM. No files were changed."
}
if ($manifestBytes.Length -ge 2 -and (($manifestBytes[0] -eq 0xFF -and $manifestBytes[1] -eq 0xFE) -or ($manifestBytes[0] -eq 0xFE -and $manifestBytes[1] -eq 0xFF))) {
    throw "Recovery point $RecoveryDir has a UTF-16 manifest — the updater writes UTF-8 without BOM. No files were changed."
}
try {
    $manifestText = [System.Text.UTF8Encoding]::new($false, $true).GetString($manifestBytes)
}
catch {
    throw "Recovery point $RecoveryDir has a manifest that is not valid UTF-8. No files were changed."
}
# CRLF is not part of the grammar the updater writes; reject it so a Windows
# line-ending translation cannot smuggle a trailing '\r' into a member name.
if ($manifestText.Contains("`r")) {
    throw "Recovery point $RecoveryDir has a CR-containing manifest — the updater writes LF-only. No files were changed."
}
# Split on LF and drop ONLY the single trailing empty element a terminal LF
# produces. Filtering every blank would silently accept a manifest with
# leading, interior, or post-'complete' blank records — malformed files would
# pass validation, contradicting the grammar this parser claims to enforce.
$rawRecords = @($manifestText -split "`n")
if ($rawRecords.Count -gt 0 -and [string]::Equals($rawRecords[$rawRecords.Count - 1], '', [System.StringComparison]::Ordinal)) {
    $rawRecords = @($rawRecords[0..($rawRecords.Count - 2)])
}
if ($rawRecords.Count -eq 0) {
    throw "Recovery point $RecoveryDir has an empty manifest. No files were changed."
}
$allowedMembers = @('cpa-usage-keeper.exe', 'version.txt', 'app.db.backup', 'app.db.backup-wal', 'app.db.backup-shm', 'coworker-deploy-parser.exe', 'scripts-complete', 'complete')
$ordinalContains = {
    param([string[]] $Set, [string] $Value)
    foreach ($s in $Set) {
        if ([string]::Equals($s, $Value, [System.StringComparison]::Ordinal)) { return $true }
    }
    return $false
}
foreach ($record in $rawRecords) {
    if (-not (& $ordinalContains $allowedMembers $record)) {
        throw "Recovery point $RecoveryDir has a malformed manifest: entry '$record' is not an allowed name. No files were changed."
    }
}
$seenOrdinal = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
foreach ($record in $rawRecords) {
    if (-not $seenOrdinal.Add($record)) {
        throw "Recovery point $RecoveryDir has a malformed manifest: duplicate entry '$record'. No files were changed."
    }
}
$manifestMembers = $rawRecords
# Terminal marker and mandatory members, all ordinal.
if ($manifestMembers.Count -lt 3 -or
    -not (& $ordinalContains $manifestMembers 'cpa-usage-keeper.exe') -or
    -not (& $ordinalContains $manifestMembers 'version.txt') -or
    -not [string]::Equals($manifestMembers[-1], 'complete', [System.StringComparison]::Ordinal)) {
    throw "Recovery point $RecoveryDir has an incomplete manifest — a genuine capture records the binary, version, and a terminal 'complete' marker. No files were changed."
}
# Declared-but-missing database sidecars make the set torn; a wal listed
# without the main file is nonsense in either direction.
$dbDeclared = @($manifestMembers | Where-Object { $_ -like 'app.db.backup*' })
if ($dbDeclared.Count -gt 0 -and -not (& $ordinalContains $dbDeclared 'app.db.backup')) {
    throw "Recovery point $RecoveryDir declares database sidecars without the main file — refusing a torn snapshot. No files were changed."
}
foreach ($member in $manifestMembers) {
    # Markers, not files: the terminator and the script-generation declaration
    # carry meaning but no bytes on disk.
    if ([string]::Equals($member, 'complete', [System.StringComparison]::Ordinal)) { continue }
    if ([string]::Equals($member, 'scripts-complete', [System.StringComparison]::Ordinal)) { continue }
    if (-not (Test-Path -LiteralPath (Join-Path $RecoveryDir $member) -PathType Leaf)) {
        throw "Recovery point $RecoveryDir is incomplete: manifest member '$member' is missing. No files were changed."
    }
}

$backupExe = Join-Path $RecoveryDir 'cpa-usage-keeper.exe'
if (-not (Test-Path -LiteralPath $backupExe -PathType Leaf)) {
    throw "Recovery point $RecoveryDir does not contain a binary."
}

# Validate all artifacts BEFORE any mutation — a missing snapshot discovered
# mid-restore must not leave the deployment half-rolled-back. -RestoreDatabase
# is bound to the manifest, not to whatever files happen to sit in the
# directory: a binary-only capture restored with -RestoreDatabase would
# otherwise resurrect an UNDECLARED database from the disk, and a missing
# declared sidecar is exactly the torn snapshot this exists to prevent.
# Recovery points written by the fixed Upgrade always carry the complete
# retiring script set. A point without it predates that contract and cannot
# prove the scripts matching its binary. Points written before that contract
# (no scripts-complete marker) stay restorable as binary-only: refusing them
# would turn every legacy recovery point into a dead end exactly when an
# operator needs it.
$rollbackScriptNames = $script:CoworkerManagedScriptNames
$scriptBackupDir = Join-Path $RecoveryDir 'scripts-backup'
$missingScripts = @($rollbackScriptNames | Where-Object {
    -not (Test-Path -LiteralPath (Join-Path $scriptBackupDir $_) -PathType Leaf)
})
# A point whose manifest declares the script generation must carry it. Points
# written before that contract carry no declaration and stay restorable —
# demanding what the older Upgrader never wrote would make every legacy point
# a dead end exactly when an operator needs it.
$pointDeclaresScripts = (& $ordinalContains $rawRecords 'scripts-complete')
if ($pointDeclaresScripts -and $missingScripts.Count -gt 0) {
    throw "Recovery point $RecoveryDir declares a script generation but is missing $($missingScripts.Count) script(s) ($($missingScripts -join ', ')) — refusing a torn generation. No files were changed."
}
if ($pointDeclaresScripts) { $restoreScripts = $true } else { $restoreScripts = $false }


$backupDb = Join-Path $RecoveryDir 'app.db.backup'
if ($RestoreDatabase) {
if (-not (& $ordinalContains $manifestMembers 'app.db.backup')) {
        throw "-RestoreDatabase was requested but the manifest declares no database — this is a binary-only recovery point. No files were changed."
    }
    if (-not (Test-Path -LiteralPath $backupDb -PathType Leaf)) {
        throw "-RestoreDatabase was requested but $backupDb is missing in the recovery point. No files were changed."
    }
}

$targetExe = Join-Path $script:CoworkerAppRoot 'cpa-usage-keeper.exe'

# Every lane that reaches here archives the live set before it swaps. Room for that archive is
# proven before the journal, the disable and the stop: a refusal changes nothing, and an inherited
# or recovered run keeps its journal and hold.
try {
    Assert-CoworkerVolumeBudget -Path $script:CoworkerAppRoot -RequiredBytes (Get-CoworkerRollbackArchiveBytes `
            -AppRoot $script:CoworkerAppRoot -DatabasePath (Join-Path $script:CoworkerConfigRoot 'app.db'))
}
catch {
    $next = if ($ownsJournal) { 'Free disk space, then run the rollback again.' }
    else { 'Free disk space, then open the installer and choose Recover.' }
    throw "$($_.Exception.Message) $next"
}

Write-Step "Rolling back binary from $RecoveryDir"
# Disable BEFORE stop (#4): a Stopped observation does not cancel SCM queued
# restart actions, and a keeper that respawns mid-swap corrupts the archive /
# restore sequence. The original mode is restored only when a fully verified
# generation is running again.
$rollbackStartMode = $null
$rollbackDelayedAuto = $false
# Exit-code probe first: a null CIM result otherwise conflates "no service"
# with "cannot read the service", and the unreadable case would silently skip
# the disable guard with queued restarts still armed.
$rollbackPresence = Test-CoworkerServicePresence
if ($rollbackPresence -eq 'PendingDeletion') {
    throw "Service $($script:CoworkerServiceName) is marked for deletion — it still exists but is being removed. Wait for the deletion to complete or resolve it in services.msc before rolling back."
}
if ($rollbackPresence -ne 'Present') {
    throw "Service $($script:CoworkerServiceName) is not present — nothing to roll back."
}
$svcWmiRb = Get-CimInstance -ClassName Win32_Service -Filter "Name='$($script:CoworkerServiceName)'" -ErrorAction SilentlyContinue
if (-not $svcWmiRb) {
    throw "Service $($script:CoworkerServiceName) is present but its configuration is unreadable — cannot capture the start mode; refusing to proceed."
}
if ($svcWmiRb) {
    $rollbackStartMode = $svcWmiRb.StartMode
    $rollbackDelayedAuto = [bool]$svcWmiRb.DelayedAutoStart
    if ($rollbackStartMode -eq 'Disabled' -and -not $PriorStartMode) {
        if ($RecoverInterrupted) {
            throw "Service $($script:CoworkerServiceName) is disabled and the journal records no prior start mode — cannot restore the startup policy; the journal was NOT deleted."
        }
        throw "Service $($script:CoworkerServiceName) is already disabled — enable it before rolling back."
    }
    # Inherited or recovered lane: the journal's capture is the truth about what to restore — not 'Disabled'.
    if ($RecoverInterrupted -or $InheritedJournal) {
        if (-not $PriorStartMode) {
            throw 'The inherited or recovered journal records no prior start mode — cannot restore the startup policy. No files were changed.'
        }
        $rollbackStartMode = $PriorStartMode
        $rollbackDelayedAuto = [bool]$PriorDelayedAuto
    }
    else {
        # Standalone rollback owns its journal: the live state is recorded BEFORE disabling.
        $rollbackPriorState = [string]$svcWmiRb.State
        if ($rollbackPriorState -notin @('Running', 'Stopped')) {
            throw "Service state is '$rollbackPriorState' (transitional) — wait for it to settle before rolling back; no change was made."
        }
        Assert-CoworkerServiceAvailableForOperation -StartMode ([string]$rollbackStartMode) -State $rollbackPriorState -Operation 'a rollback'
        Start-CoworkerJournal -Operation 'rollback' -Fields (New-CoworkerRollbackJournalFields `
            -PriorStartMode ([string]$rollbackStartMode) -PriorDelayedAuto ([bool]$rollbackDelayedAuto) `
            -PriorState $rollbackPriorState -RecoveryDir $RecoveryDir -RestoreDatabase ([bool]$RestoreDatabase))
    }
    # Rollback-prefixed markers only: an inherited rollback writes into the upgrade
    # journal, and an unprefixed marker there would be read as an upgrade phase.
    Add-CoworkerJournalEntry -Entry 'phase=rollback-started'
    $savedPrefRb = $PSNativeCommandUseErrorActionPreference
    $PSNativeCommandUseErrorActionPreference = $false
    try {
        & sc.exe config $script:CoworkerServiceName start= disabled | Out-Null
        $rbDisableCode = $LASTEXITCODE
    }
    catch {
        $rbDisableCode = -1
    }
    finally {
        $PSNativeCommandUseErrorActionPreference = $savedPrefRb
    }
    if ($rbDisableCode -ne 0) {
        throw "Could not disable the service before rollback (sc.exe config exit code $rbDisableCode) — refusing to proceed with restart still configured."
    }
    Add-CoworkerJournalEntry -Entry 'phase=rollback-service-disabled'
}
function Restore-CoworkerRollbackStartMode {
    if (-not $rollbackStartMode) { return }
    $scMode = ConvertTo-ScStartMode -Mode $rollbackStartMode -DelayedAuto $rollbackDelayedAuto
    if (-not $scMode) { throw "Unsupported original start mode '$rollbackStartMode' — restore it manually in services.msc." }
    Set-CoworkerServiceStartMode -ScStartMode $scMode
}
try {
    Stop-Service -Name $script:CoworkerServiceName -Force -ErrorAction Stop
}
catch {
    $stopError = $_.Exception.Message
    Invoke-CoworkerRollbackRestartGate -Owned $ownsJournal -FailureReason "Service stop failed: $stopError." -HeldState 'startup type Disabled, writer not proven stopped' -Restart {
    if ($rollbackStartMode) {
        try { Restore-CoworkerRollbackStartMode } catch {
            Write-Host "WARNING: could not restore the service start mode ($($_.Exception.Message)) — set it manually in services.msc." -ForegroundColor Red
        }
    }
    if ($ownsJournal) { Complete-CoworkerJournal -Status 'unwound' }
    throw "Service stop failed: $stopError — refusing to swap files under a possibly running process."
    }
}
# Prove the writer stopped BEFORE any file swap: SCM Stopped or definitive
# absence. PendingDeletion means handles may still be open — not proof.
$rbQuiesced = $false
$rbDeadline = (Get-Date).AddSeconds(20)
while ((Get-Date) -lt $rbDeadline) {
    $rbPresence = $null
    try { $rbPresence = Test-CoworkerServicePresence } catch { break }
    if ($rbPresence -eq 'Absent') { $rbQuiesced = $true; break }
    if ($rbPresence -eq 'Present') {
        $rbSvc = Get-Service -Name $script:CoworkerServiceName -ErrorAction SilentlyContinue
        if ($rbSvc -and $rbSvc.Status -eq 'Stopped') { $rbQuiesced = $true; break }
    }
    Start-Sleep -Milliseconds 600
}
if (-not $rbQuiesced) {
    Invoke-CoworkerRollbackRestartGate -Owned $ownsJournal -FailureReason 'Could not prove the keeper writer stopped within 20s.' -HeldState 'startup type Disabled, writer state unproven' -Restart {
    if ($rollbackStartMode) {
        try { Restore-CoworkerRollbackStartMode } catch {
            Write-Host "WARNING: could not restore the service start mode ($($_.Exception.Message)) — set it manually in services.msc." -ForegroundColor Red
        }
    }
    if ($ownsJournal) { Complete-CoworkerJournal -Status 'unwound' }
    throw "Could not prove the keeper writer stopped within 20s — refusing to swap files under a possibly live process."
    }
}
Add-CoworkerJournalEntry -Entry 'phase=rollback-writer-stopped'

# --- C. Archive the live script set alongside binary and database ---

# ---------------------------------------------------------------------------
# Archive-then-activate. Nothing live is overwritten or removed until the
# COMPLETE current state (live binary + live database set) is archived with
# a unique suffix and every archive copy has returned. Activation then swaps
# the binary and places the manifest-declared database set; ANY failure during
# activation restores the archived state in full instead of leaving a torn
# mix — the worst end state is the pre-rollback system, never a half-write.
# ---------------------------------------------------------------------------
$dbPath = Join-Path $script:CoworkerConfigRoot 'app.db'
$archiveStamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$archiveSuffix = $script:CoworkerRollbackArchiveMarker + $archiveStamp + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6)
# Database archive is protected and bounded, never plaintext beside the live file.
# Binary and script archives stay in the app root under the suffix as before.
$preRollbackDataRoot = Join-Path $script:CoworkerAppRoot 'pre-rollback-data'
$preRollbackDataDir = New-CoworkerPreRollbackDataPath -Root $preRollbackDataRoot -Stamp $archiveStamp
# Exact inventory, not just existing files: every member of the live set is
# recorded as present (with a copy) or absent. Restore must reproduce BOTH —
# a file the original inventory lacked must not survive a reversion, or the
# reverted system runs a database generation that never existed before.
$archivedPairs = [System.Collections.Generic.List[object]]::new()
$absentMembers = [System.Collections.Generic.List[string]]::new()
foreach ($live in @($targetExe) + @('', '-wal', '-shm' | ForEach-Object { "$dbPath$_" })) {
    if (Test-Path -LiteralPath $live -PathType Leaf) {
        $archivePath = if ($live -ceq $targetExe) { "$live$archiveSuffix" } else { Join-Path $preRollbackDataDir (Split-Path -Leaf $live) }
        $archivedPairs.Add([pscustomobject]@{ Live = $live; Archive = $archivePath })
    }
    else {
        $absentMembers.Add($live)
    }
}
$archiveError = $null
try {
    New-CoworkerProtectedDirectory -Path $preRollbackDataRoot -ReparseCheckStopAt $script:CoworkerAppRoot | Out-Null
    New-CoworkerProtectedDirectory -Path $preRollbackDataDir -ReparseCheckStopAt $script:CoworkerAppRoot | Out-Null
    Add-CoworkerJournalEntry -Fields @{ pre_rollback_archive = $preRollbackDataDir }
    foreach ($pair in $archivedPairs) {
        Copy-Item -LiteralPath $pair.Live -Destination $pair.Archive -Force -ErrorAction Stop
    }
    # The live script generation is part of the archived state (#6): a rollback
    # that swaps binaries must be able to restore the scripts it replaced,
    # including on the compensation path. Fixed inventory — no globs.
    # Archive the parser with the live scripts so a failed rollback can
    # restore the parser protocol that those scripts expect.
    $liveParserRb = Join-Path $script:CoworkerAppRoot 'coworker-deploy-parser.exe'
    $parserArchivePath = $null
    $parserOriginallyAbsent = $true
    if (Test-Path -LiteralPath $liveParserRb -PathType Leaf) {
        $parserArchivePath = "$liveParserRb$archiveSuffix"
        Copy-Item -LiteralPath $liveParserRb -Destination $parserArchivePath -Force -ErrorAction Stop
        $parserOriginallyAbsent = $false
    }
    $scriptArchiveDir = Join-Path $script:CoworkerAppRoot ("scripts$archiveSuffix")
    New-Item -ItemType Directory -Force -Path $scriptArchiveDir | Out-Null
    $archivedScripts = [System.Collections.Generic.List[string]]::new()
    $absentScripts = [System.Collections.Generic.List[string]]::new()
    foreach ($name in $rollbackScriptNames) {
        $liveScript = Join-Path $script:CoworkerAppRoot $name
        if (Test-Path -LiteralPath $liveScript -PathType Leaf) {
            Copy-Item -LiteralPath $liveScript -Destination (Join-Path $scriptArchiveDir $name) -Force -ErrorAction Stop
            $archivedScripts.Add($name)
        }
        else {
            $absentScripts.Add($name)
        }
    }
    if ($archivedPairs.Count -gt 1 -or $archivedScripts.Count -gt 0) {
        Write-Host "  pre-rollback state archived as *$archiveSuffix" -ForegroundColor DarkYellow
    }
}
catch {
    # Archiving failed BEFORE any swap: the live system is untouched, so the
    # correct compensation is re-enabling and restarting the unchanged
    # binary — never a rollback of anything.
    $archiveError = $_.Exception.Message
    Invoke-CoworkerRollbackRestartGate -Owned $ownsJournal -FailureReason "Archiving the pre-rollback state failed ($archiveError)." -HeldState 'stopped, startup type Disabled' -Restart {
    if ($rollbackStartMode) {
        try { Restore-CoworkerRollbackStartMode } catch {
            Write-Host "WARNING: could not restore the service start mode ($($_.Exception.Message)) — set it manually in services.msc." -ForegroundColor Red
        }
    }
    try {
        Start-Service -Name $script:CoworkerServiceName -ErrorAction Stop
    }
    catch {
        throw "Archiving the pre-rollback state failed ($archiveError) AND the unchanged service could not be restarted ($($_.Exception.Message)) — the service is stopped; start it manually."
    }
    if ($ownsJournal) { Complete-CoworkerJournal -Status 'unwound' }
    throw "Archiving the pre-rollback state failed ($archiveError) — nothing was swapped and the unchanged service is running. No files were changed."
    }
}

try {
    # Activate: binary first, then remove live db members and place the
    # manifest-declared set. Foreign-generation sidecars are removed before the
    # restore copies land, so an old -wal never replays into the main file.
    # Pre-mutation marker: a crash inside the replace is classed as changed.
    Add-CoworkerJournalEntry -Entry 'phase=rollback-binary-replace-started'
    $backupExeSha256 = (Get-FileHash -LiteralPath $backupExe -Algorithm SHA256).Hash.ToLowerInvariant()
    Invoke-CoworkerAtomicFileReplace -SourcePath $backupExe -TargetPath $targetExe -ExpectedSha256 $backupExeSha256
    Add-CoworkerJournalEntry -Entry 'phase=rollback-binary-restored'

    # Scripts and binary swap as ONE generation: the deployment gate's version
    # pin lives in the scripts, so restoring the binary without its matching
    # scripts hands Test the wrong expectation.
    if ($restoreScripts) {
    Write-Step 'Restoring the matching script generation'
    Add-CoworkerJournalEntry -Entry 'phase=rollback-scripts-restore-started'
    foreach ($name in $rollbackScriptNames) {
        Invoke-CoworkerAtomicFileReplace -SourcePath (Join-Path $scriptBackupDir $name) -TargetPath (Join-Path $script:CoworkerAppRoot $name)
    }
    # Restore the parser built with the recovered scripts; a newer parser
    # may expose a different command or response format.
    $rollbackParser = Join-Path $RecoveryDir 'coworker-deploy-parser.exe'
    if ((& $ordinalContains $manifestMembers 'coworker-deploy-parser.exe') -and (Test-Path -LiteralPath $rollbackParser -PathType Leaf)) {
        Invoke-CoworkerAtomicFileReplace -SourcePath $rollbackParser -TargetPath (Join-Path $script:CoworkerAppRoot 'coworker-deploy-parser.exe')
    }
    }
    Add-CoworkerJournalEntry -Entry 'phase=rollback-scripts-restored'

    if ($RestoreDatabase) {
        Write-Step 'Restoring coworker database snapshot (coworker-only; incumbent untouched)'
        Add-CoworkerJournalEntry -Entry 'phase=rollback-database-restore-started'
        foreach ($ext in @('', '-wal', '-shm')) {
            $live = "$dbPath$ext"
            if (Test-Path -LiteralPath $live -PathType Leaf) {
                Remove-Item -LiteralPath $live -Force -ErrorAction Stop
            }
        }
        foreach ($part in @(
            @{ Member = 'app.db.backup'; Source = $backupDb; Dest = $dbPath },
            @{ Member = 'app.db.backup-wal'; Source = "$backupDb-wal"; Dest = "$dbPath-wal" },
            @{ Member = 'app.db.backup-shm'; Source = "$backupDb-shm"; Dest = "$dbPath-shm" }
        )) {
            if (-not (& $ordinalContains $manifestMembers $part.Member)) { continue }
            Invoke-CoworkerAtomicFileReplace -SourcePath $part.Source -TargetPath $part.Dest
        }
        Add-CoworkerJournalEntry -Entry 'phase=rollback-database-restored'
    }

    # Candidate verification INSIDE the transaction: a binary that copies fine
    # but never becomes ready is a failed rollback, and leaving it installed
    # would strand the service in a non-serving state with the archive unused.
    # A recovery whose journal recorded a Stopped service must not start it: the
    # swap is complete, so it is closed offline and verification is left pending.
    if ($RecoverInterrupted -and $journalPlan.PriorState -ceq 'Stopped') {
        Invoke-CoworkerStoppedRecoveryCompletion -Plan $journalPlan -Ops $recoveryOps | Out-Null
        Write-Host 'Recovered offline: the service was recorded as Stopped and was NOT started. Verification pending: start it and confirm readiness manually.' -ForegroundColor Yellow
        return
    }
    Write-Step 'Starting and verifying the restored version'
    # Re-enable BEFORE starting: a disabled service refuses Start-Service (SCM
    # error 1058). The swap is complete at this point — a crash-restart now is
    # ordinary recovery, not the mid-write resurrection the disable prevents.
    Restore-CoworkerRollbackStartMode
    Start-Service -Name $script:CoworkerServiceName -ErrorAction Stop
    Wait-HealthyEndpoint -Url (Get-CoworkerHealthUrls -ParserPath $ParserPath).Readyz -Label 'coworker keeper readiness after rollback' -TimeoutSeconds 45
    Add-CoworkerJournalEntry -Entry 'phase=rollback-readyz-passed'
}
catch {
    # Activation failed: restore the archived pre-rollback state IN FULL —
    # present files from their archive copies, and files that did not exist in
    # the original inventory are REMOVED so no foreign-generation database
    # generation survives the reversion. Restoration is verified per member;
    # an unverifiable reversion keeps the service stopped, never restarted
    # into a state that cannot be proven.
    $activationError = $_.Exception.Message
    Write-Host "Rollback activation failed ($activationError) — restoring the pre-rollback state from the archive." -ForegroundColor Yellow
    # STOP AND PROVE QUIESCENCE FIRST. The candidate may already be RUNNING —
    # a readiness timeout leaves the process alive — and copying the archive
    # over live files, or deleting a member a live writer holds, produces a
    # torn restore. No proof of shutdown means: keep everything, report.
    Disable-CoworkerHeldGeneration -Owned $ownsJournal -FailureReason "Rollback activation failed ($activationError)." -Ops @{
        SetStartMode    = { param([string] $ScStartMode) Set-CoworkerServiceStartMode -ScStartMode $ScStartMode }
        GetServiceState = { Get-CimInstance -ClassName Win32_Service -Filter "Name='$($script:CoworkerServiceName)'" -ErrorAction Stop }
    }
    Stop-Service -Name $script:CoworkerServiceName -Force -ErrorAction SilentlyContinue
    $stopDeadline = (Get-Date).AddSeconds(20)
    $stillLive = $true
    while ((Get-Date) -lt $stopDeadline) {
        # A swallowed lookup failure must NOT read as shutdown: it is
        # indeterminate, and copying the archive over live files (or deleting
        # a sidecar a live writer holds) produces a torn SQLite set. Only a
        # verified 'Stopped' or a verified absence clears $stillLive.
        # Exit-code probe, not error-suppressed nulls: absence and unreadable
        # are different answers, and only absence-or-stopped clears the writer.
        $presenceNow = $null
        try { $presenceNow = Test-CoworkerServicePresence } catch { Start-Sleep -Milliseconds 500; continue }
        if ($presenceNow -eq 'Absent') { $stillLive = $false; break }
        $svcNow = Get-Service -Name $script:CoworkerServiceName -ErrorAction SilentlyContinue
        if ($svcNow -and $svcNow.Status -eq 'Stopped') { $stillLive = $false; break }
        Start-Sleep -Milliseconds 500
    }
    if ($stillLive) {
        throw "Rollback activation failed AND the candidate service could not be proven stopped — refusing to modify files under a possibly live writer. The archive survives at *$archiveSuffix; stop the service manually, then restore from the archive. Original error: $activationError"
    }
    Invoke-CoworkerRollbackRestartGate -Owned $ownsJournal -FailureReason "Rollback activation failed ($activationError)." -HeldState 'stopped, startup type Disabled' -Restart {
    $revertFailed = $false
    # Complete restore inventory BEFORE the first compensating write. Every archive is
    # hashed here, and the 'started' marker is recorded last: a crash before it leaves
    # the pre-rollback markers, a crash after it resumes from this inventory.
    $compensationTargets = [System.Collections.Generic.List[object]]::new()
    foreach ($pair in @($archivedPairs)) {
        $pairKind = if ($pair.Live -ceq $targetExe) { 'bin' } else { 'db' }
        $compensationTargets.Add([pscustomobject]@{ Kind = $pairKind; Live = $pair.Live; Archive = $pair.Archive })
    }
    foreach ($name in $archivedScripts) {
        $compensationTargets.Add([pscustomobject]@{ Kind = 'script'; Live = (Join-Path $script:CoworkerAppRoot $name); Archive = (Join-Path $scriptArchiveDir $name) })
    }
    if ($parserArchivePath) {
        $compensationTargets.Add([pscustomobject]@{ Kind = 'parser'; Live = $liveParserRb; Archive = $parserArchivePath })
    }
    $compensationAbsent = [System.Collections.Generic.List[object]]::new()
    foreach ($name in $absentScripts) {
        $compensationAbsent.Add([pscustomobject]@{ Kind = 'script'; Live = (Join-Path $script:CoworkerAppRoot $name) })
    }
    if ($parserOriginallyAbsent) {
        $compensationAbsent.Add([pscustomobject]@{ Kind = 'parser'; Live = $liveParserRb })
    }
    foreach ($absent in @($absentMembers)) {
        if (-not $absent) { continue }
        $absentKind = if ($absent -ceq $targetExe) { 'bin' } else { 'db' }
        $compensationAbsent.Add([pscustomobject]@{ Kind = $absentKind; Live = $absent })
    }
    foreach ($line in (New-CoworkerCompensationInventoryLines -Targets $compensationTargets -Absent $compensationAbsent)) {
        Add-CoworkerJournalEntry -Entry $line
    }
    Add-CoworkerJournalEntry -Entry 'phase=rollback-compensation-started'
    foreach ($name in $archivedScripts) {
        $dest = Join-Path $script:CoworkerAppRoot $name
        try {
            Copy-Item -LiteralPath (Join-Path $scriptArchiveDir $name) -Destination $dest -Force -ErrorAction Stop
        }
        catch {
            Write-Host "WARNING: could not restore script $name — the original is kept at $(Join-Path $scriptArchiveDir $name)." -ForegroundColor Red
            $revertFailed = $true
        }
    }
    foreach ($name in $absentScripts) {
        # A script absent before the rollback must not survive the reversion:
        # it belongs to the failed generation.
        $dest = Join-Path $script:CoworkerAppRoot $name
        Remove-Item -LiteralPath $dest -Force -ErrorAction SilentlyContinue
        if (Test-Path -LiteralPath $dest) {
            Write-Host "WARNING: could not remove script $name during reversion — remove it manually." -ForegroundColor Red
            $revertFailed = $true
        }
    }
    foreach ($pair in @($archivedPairs)) {
        try {
            Copy-Item -LiteralPath $pair.Archive -Destination $pair.Live -Force -ErrorAction Stop
        }
        catch {
            Write-Host "WARNING: could not restore $($pair.Live) — its archived copy survives at $($pair.Archive); restore manually." -ForegroundColor Red
            $revertFailed = $true
        }
    }
    # Revert to exactly what the live scripts used before activation,
    # including the absence of a local parser.
    if ($parserArchivePath -and (Test-Path -LiteralPath $parserArchivePath -PathType Leaf)) {
        try {
            Copy-Item -LiteralPath $parserArchivePath -Destination $liveParserRb -Force -ErrorAction Stop
        }
        catch {
            Write-Host "WARNING: could not restore the parser — its archived copy survives at $parserArchivePath; restore manually." -ForegroundColor Red
            $revertFailed = $true
        }
    }
    elseif ($parserOriginallyAbsent) {
        Remove-Item -LiteralPath $liveParserRb -Force -ErrorAction SilentlyContinue
        if (Test-Path -LiteralPath $liveParserRb) {
            Write-Host "WARNING: could not remove the introduced parser during reversion — remove it manually." -ForegroundColor Red
            $revertFailed = $true
        }
    }
    # Remove what did not exist in the original inventory. A WAL written by the
    # failed activation must never replay into the restored main database.
    foreach ($absent in @($absentMembers)) {
        if (-not $absent) { continue }
        if (Test-Path -LiteralPath $absent -PathType Leaf) {
            try {
                Remove-Item -LiteralPath $absent -Force -ErrorAction Stop
            }
            catch {
                Write-Host "WARNING: could not remove $absent — it belongs to the failed generation and must not replay. Remove it manually." -ForegroundColor Red
                $revertFailed = $true
            }
        }
    }
    if ($revertFailed) {
        throw "Rollback failed AND the pre-rollback state could not be fully restored — the service is stopped and the system is in a mixed state. Review the archived copies (*$archiveSuffix) and repair manually before starting. Original error: $activationError"
    }
    # Every restored target must equal its archive copy and every absent member must be
    # gone before the service can start. The database is checked here only, before start.
    foreach ($target in $compensationTargets) {
        $archiveSha = (Get-FileHash -LiteralPath $target.Archive -Algorithm SHA256).Hash
        $liveSha = (Get-FileHash -LiteralPath $target.Live -Algorithm SHA256).Hash
        if ($liveSha -cne $archiveSha) {
            throw "Reverted $($target.Live) does not match its archived copy - the service was not started. Original error: $activationError"
        }
    }
    foreach ($member in $compensationAbsent) {
        if (Test-Path -LiteralPath $member.Live -PathType Leaf) {
            throw "$($member.Live) survived the reversion - the service was not started. Original error: $activationError"
        }
    }
    Add-CoworkerJournalEntry -Entry 'phase=rollback-compensation-verified'
    # Same 1058 rule as the activation lane: the service is still disabled
    # here, so re-enable before asking SCM to start it. The reverted file set
    # is complete and verified, so a crash-restart is ordinary recovery.
    if ($rollbackStartMode) {
        try { Restore-CoworkerRollbackStartMode } catch {
            Write-Host "WARNING: could not restore the service start mode ($($_.Exception.Message)) — set it manually in services.msc before starting." -ForegroundColor Red
        }
    }
    try {
        Start-Service -Name $script:CoworkerServiceName -ErrorAction Stop
        Wait-HealthyEndpoint -Url (Get-CoworkerHealthUrls -ParserPath $ParserPath).Readyz -Label 'coworker keeper readiness after reverted rollback' -TimeoutSeconds 45
    }
    catch {
        throw "Pre-rollback state restored and verified on disk, but the service did not reach readiness: $($_.Exception.Message) — inspect logs before starting it manually. Original rollback error: $activationError"
    }
    # Verified ready. An owned journal closes as terminal; an inherited one stays for its
    # caller, and recovery from 'compensated' finalizes it without replaying the archives.
    Add-CoworkerJournalEntry -Entry 'phase=rollback-compensation-ready'
    if ($ownsJournal) { Complete-CoworkerJournal -Status 'reverted' }
    throw "Rollback failed and was reverted to the pre-rollback state (verified ready): $activationError"
    }
}

# Service start and readiness already happened inside the activation
# transaction above — reaching this line means the rollback is verified ready.
$restoredVersion = (& $targetExe --version 2>&1 | Out-String).Trim()
# The discarded binary archive is dead weight once readiness verifies the
# restored generation. The database archive is NOT discarded here: it is the
# only copy of the newer generation, so it is kept in the protected directory
# and pruned by count only. Failures here are WARNINGS only: the rollback itself
# succeeded and must not be reported as failed because of cleanup.
$pruned = $true
foreach ($pair in @($archivedPairs | Where-Object { $_.Live -ceq $targetExe })) {
    if (-not $pair -or -not (Test-Path -LiteralPath $pair.Archive)) { continue }
    Remove-Item -LiteralPath $pair.Archive -Force -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $pair.Archive) { $pruned = $false }
}
Write-Host "  pre-rollback database archive kept (protected): $preRollbackDataDir" -ForegroundColor DarkYellow
try {
    Invoke-CoworkerPreRollbackDataRetention -Root $preRollbackDataRoot -KeepPath $preRollbackDataDir -Keep $script:PreRollbackDataKeepCount | Out-Null
}
catch {
    Write-Host "WARNING: pre-rollback data retention failed ($($_.Exception.Message))." -ForegroundColor Red
}
# The parser archive holds a binary copy named outside Uninstall's inventory —
# nothing else would ever remove it.
if ($parserArchivePath -and (Test-Path -LiteralPath $parserArchivePath)) {
    Remove-Item -LiteralPath $parserArchivePath -Force -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $parserArchivePath) { $pruned = $false }
}
if (Test-Path -LiteralPath $scriptArchiveDir) {
    Remove-Item -LiteralPath $scriptArchiveDir -Recurse -Force -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $scriptArchiveDir) { $pruned = $false }
}
if ($pruned) {
    Write-Host "  pre-rollback archive pruned (*$archiveSuffix)." -ForegroundColor DarkYellow
}
else {
    Write-Host "WARNING: some pre-rollback archive copies could not be removed — they are at *$archiveSuffix; delete them manually." -ForegroundColor Red
}

# The operation journal clears LAST, only after /readyz verified the restored
# generation. A failure before this line leaves the journal for recovery.
if ($RecoverInterrupted) {
    Complete-CoworkerJournal -Status 'recovered'
}
elseif ($ownsJournal) {
    Complete-CoworkerJournal -Status 'completed'
}
# InheritedJournal: the calling Upgrade completes its own journal after this returns.

Write-Host "Rollback complete. Running version: $restoredVersion — readiness verified." -ForegroundColor Green
}
catch {
    # Any failure while a journal is open holds the service: stopped and startup disabled, verified.
    if ($holdOnFailure) { Invoke-CoworkerRecoveryHold | Out-Null }
    throw
}
finally {
    Exit-CoworkerOperationLock
}
