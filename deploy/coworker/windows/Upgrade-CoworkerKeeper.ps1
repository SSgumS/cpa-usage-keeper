<#
.SYNOPSIS
    Upgrades the coworker keeper binary with verified rollback on failure.

.DESCRIPTION
    Stages and verifies the new binary first (hash + version), stops the
    service and proves the writer actually stopped, captures a recovery point
    (binary + coworker database set as ONE consistent snapshot), swaps the
    binary, restarts, and runs the deployment gates with the staged version
    passed explicitly. Failure before the swap restarts the unchanged binary;
    failure after the swap invokes Rollback automatically. The incumbent
    keeper is never touched.

.PARAMETER KeeperZipPath
    Optional path to a pre-downloaded release zip. When omitted the script
    downloads the pinned release itself.

.PARAMETER KeeperSha256
    Optional SHA256 override. Almost never needed: the script fetches
    checksums.txt from the release and verifies automatically.
#>
[CmdletBinding()]
param(
    [string] $KeeperZipPath,
    [string] $KeeperSha256,
    [string] $ParserPath,
    # Pricing model for the post-upgrade gate, as chosen in the guided review. Empty uses the gate's default.
    [string] $PricingModel,
    [switch] $FunctionsOnly
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'CoworkerKeeper.Common.ps1')

# ---------------------------------------------------------------------------
# Recovery-point manifest and retention helpers (DL-018). Kept as pure
# filesystem functions so they can be exercised on Linux temp fixtures.
# ---------------------------------------------------------------------------
function Test-CoworkerRecoveryPointManifest {
    param([Parameter(Mandatory)] [string] $RecoveryDir)
    $manifestPath = Join-Path $RecoveryDir 'manifest.txt'
    if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) { return $false }
    try {
        $bytes = [IO.File]::ReadAllBytes($manifestPath)
        if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) { return $false }
        if ($bytes.Length -ge 2 -and (($bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE) -or ($bytes[0] -eq 0xFE -and $bytes[1] -eq 0xFF))) { return $false }
        $text = [System.Text.UTF8Encoding]::new($false, $true).GetString($bytes)
    }
    catch { return $false }
    if ($text.Contains("`r")) { return $false }
    $records = @($text -split "`n")
    if ($records.Count -gt 0 -and [string]::Equals($records[$records.Count - 1], '', [System.StringComparison]::Ordinal)) {
        $records = @($records[0..($records.Count - 2)])
    }
    if ($records.Count -lt 3) { return $false }
    if (-not [string]::Equals($records[$records.Count - 1], 'complete', [System.StringComparison]::Ordinal)) { return $false }
    $allowed = @('cpa-usage-keeper.exe', 'version.txt', 'app.db.backup', 'app.db.backup-wal', 'app.db.backup-shm', 'coworker-deploy-parser.exe', 'scripts-complete', 'complete')
    $hasBinary = $false
    $hasVersion = $false
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($record in $records) {
        if (-not $allowed.Contains($record)) { return $false }
        if (-not $seen.Add($record)) { return $false }
        if ([string]::Equals($record, 'cpa-usage-keeper.exe', [System.StringComparison]::Ordinal)) { $hasBinary = $true }
        if ([string]::Equals($record, 'version.txt', [System.StringComparison]::Ordinal)) { $hasVersion = $true }
        if ([string]::Equals($record, 'complete', [System.StringComparison]::Ordinal) -or
            [string]::Equals($record, 'scripts-complete', [System.StringComparison]::Ordinal)) { continue }
        if (-not (Test-Path -LiteralPath (Join-Path $RecoveryDir $record) -PathType Leaf)) { return $false }
    }
    $dbDeclared = @($records | Where-Object { $_ -like 'app.db.backup*' })
    if ($dbDeclared.Count -gt 0 -and -not $seen.Contains('app.db.backup')) { return $false }
    if ($hasBinary -and $hasVersion) {
        if ($seen.Contains('scripts-complete')) {
            $backupDir = Join-Path $RecoveryDir 'scripts-backup'
            foreach ($name in $script:CoworkerManagedScriptNames) {
                if (-not (Test-Path -LiteralPath (Join-Path $backupDir $name) -PathType Leaf)) { return $false }
            }
        }
        return $true
    }
    return $false
}

function Get-CoworkerRecoveryPointRetention {
    param(
        [Parameter(Mandatory)] [string] $VersionsRoot,
        # The point the caller just captured: retained whenever it is manifest-valid,
        # regardless of where its name sorts against older points.
        [string] $KeepPath
    )
    $keep = $null
    $remove = [System.Collections.Generic.List[string]]::new()
    $remnants = [System.Collections.Generic.List[string]]::new()
    if (-not (Test-Path -LiteralPath $VersionsRoot -PathType Container)) {
        return [pscustomobject]@{ Keep = $null; Remove = @(); Remnants = @() }
    }
    # -Force so dot-prefixed .capturing-* remnants are visible on every platform
    # (a dot prefix is not the Windows Hidden attribute and is skipped by
    # Get-ChildItem without -Force on Unix-like filesystems).
    $dirs = @(Get-ChildItem -LiteralPath $VersionsRoot -Directory -Force -ErrorAction SilentlyContinue)
    $valid = [System.Collections.Generic.List[object]]::new()
    foreach ($dir in $dirs) {
        if ($dir.Name.StartsWith('.capturing-', [System.StringComparison]::OrdinalIgnoreCase)) {
            $remnants.Add($dir.FullName)
            continue
        }
        if (Test-CoworkerRecoveryPointManifest -RecoveryDir $dir.FullName) {
            $valid.Add($dir)
        }
        else {
            $remove.Add($dir.FullName)
        }
    }
    $sorted = @($valid | Sort-Object Name -Descending)
    if ($KeepPath) {
        $justCaptured = @($sorted | Where-Object { [string]::Equals($_.FullName, $KeepPath, [System.StringComparison]::OrdinalIgnoreCase) })
        if ($justCaptured.Count -gt 0) {
            $keep = $justCaptured[0].FullName
            foreach ($other in @($sorted | Where-Object { $_.FullName -ne $justCaptured[0].FullName })) {
                $remove.Add($other.FullName)
            }
        }
    }
    elseif ($sorted.Count -gt 0) {
        $keep = $sorted[0].FullName
        foreach ($old in @($sorted | Select-Object -Skip 1)) {
            $remove.Add($old.FullName)
        }
    }
    return [pscustomobject]@{
        Keep = $keep
        Remove = @($remove)
        Remnants = @($remnants)
    }
}

function Invoke-CoworkerRecoveryPointRetention {
    param(
        [Parameter(Mandatory)] [string] $VersionsRoot,
        [string] $KeepPath
    )
    $plan = Get-CoworkerRecoveryPointRetention -VersionsRoot $VersionsRoot -KeepPath $KeepPath
    $failed = [System.Collections.Generic.List[string]]::new()
    foreach ($path in @($plan.Remove) + @($plan.Remnants)) {
        Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction SilentlyContinue
        if (Test-Path -LiteralPath $path) { $failed.Add($path) }
    }
    if ($failed.Count -gt 0) {
        Write-Host "WARNING: could not remove old recovery artefacts: $($failed -join ', ')" -ForegroundColor Red
    }
    return $plan
}

# Journal fields written BEFORE the service is disabled. The prior running state
# lets recovery restart the service on an unchanged installation; the staged
# version lets recovery prove a committed generation before finalizing it.
function New-CoworkerUpgradeJournalFields {
    param(
        [Parameter(Mandatory)] [string] $PriorStartMode,
        [Parameter(Mandatory)] [bool] $PriorDelayedAuto,
        [Parameter(Mandatory)] [string] $PriorState,
        [Parameter(Mandatory)] [string] $RecoveryDir,
        [Parameter(Mandatory)] [string] $StagedVersion
    )
    return ,([ordered]@{
        prior_start_mode   = $PriorStartMode
        prior_delayed_auto = $PriorDelayedAuto.ToString().ToLowerInvariant()
        prior_state        = $PriorState
        recovery_dir       = $RecoveryDir
        staged_version     = $StagedVersion
    })
}

# Restores the captured binary only when the recovery copy matches the hash of
# the live binary captured earlier. A mismatched or missing copy never overwrites
# the target: it throws and leaves the target as it is.
function Restore-CoworkerPreviousBinary {
    param(
        [Parameter(Mandatory)] [string] $RecoveryExe,
        [Parameter(Mandatory)] [string] $TargetExe,
        [Parameter(Mandatory)] [string] $ExpectedSha256
    )
    if (-not (Test-Path -LiteralPath $RecoveryExe -PathType Leaf)) {
        throw "Recovery binary missing at $RecoveryExe."
    }
    $expected = $ExpectedSha256.ToLowerInvariant()
    $recoveryHash = (Get-FileHash -LiteralPath $RecoveryExe -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($recoveryHash -cne $expected) {
        throw "Recovery binary SHA256 mismatch: expected $expected, got $recoveryHash. Target left unchanged."
    }
    Invoke-CoworkerAtomicFileReplace -SourcePath $RecoveryExe -TargetPath $TargetExe -ExpectedSha256 $expected
}

if ($FunctionsOnly) { return }

Assert-Pwsh7
Assert-Administrator
Assert-CoworkerLocationsResolved
# A refused run (for example an open journal from another operation) must not stop and disable a
# service it never touched; only a run past the journal gate may hold it on failure.
$holdOnFailure = $false
Enter-CoworkerOperationLock
try {

# A journal from an earlier operation means the machine is in an unknown
# half-finished state. Refuse before touching anything; only Rollback
# -RecoverInterrupted may consume it.
Assert-NoCoworkerJournal
$holdOnFailure = $true

$targetExe = Join-Path $script:CoworkerAppRoot 'cpa-usage-keeper.exe'
if (-not (Test-Path -LiteralPath $targetExe)) {
    throw 'Coworker keeper is not installed — use Install-CoworkerKeeper.ps1'
}

# Layout migration is deliberately NOT automated (§ plan out-of-scope), but the
# detector must key on EVIDENCE OF THE OLD CONTRACT, not on stray files: a
# legacy uninstall preserves the config-root .env and data\app.db by design,
# so a mere existence test would refuse forever while its own advice (reinstall)
# cannot satisfy it. The authoritative signal is the installed winsw.xml: the
# old generation passed `-env <config root>\.env` and set <workingdirectory> to
# the config root; this generation passes no -env and works from the app root.
$installedXml = Join-Path $script:CoworkerAppRoot 'winsw.xml'
if (Test-Path -LiteralPath $installedXml -PathType Leaf) {
    $xmlText = [IO.File]::ReadAllText($installedXml)
    $legacyEnvArg = $xmlText -match '-env\s+"?[^"<]*\.cpa-usage-keeper-coworker[\\/]\.env'
    $legacyWorkDir = $xmlText -match '<workingdirectory>[^<]*\.cpa-usage-keeper-coworker[\\/]?</workingdirectory>'
    if ($legacyEnvArg -or $legacyWorkDir) {
        throw @"
This installation uses the PRE-MIGRATION layout (winsw.xml still passes -env and
runs from the config root) and cannot be upgraded in place:
  Nothing was changed. Choose one:
  1. Uninstall-CoworkerKeeper.ps1  (no -PurgeData), delete the stale
     $($script:CoworkerConfigRoot)\.env and $($script:CoworkerConfigRoot)\data yourself
     (or move data\app.db to $($script:CoworkerConfigRoot)\app.db first to keep the
     database), then run Install-CoworkerKeeper.ps1 — Install adopts an existing
     app.db in the config root.
  2. Migrate manually: copy the old .env next to the exe, move data\app.db
     (+ -wal/-shm) into the config root, rewrite winsw.xml (drop the -env
     argument, set <workingdirectory> to the app root), then re-run this script.
"@
    }
}

Write-Step 'Resolving and verifying new package'
if (-not $KeeperZipPath) {
    $KeeperZipPath = Save-KeeperReleaseZip
}
else {
    Assert-KeeperZipVerified -ZipPath $KeeperZipPath -ExpectedSha256 $KeeperSha256
}

Write-Step 'Staging new binary'
$stageDir = Join-Path $env:TEMP ("coworker-upgrade-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $stageDir | Out-Null
try {
    Expand-Archive -LiteralPath $KeeperZipPath -DestinationPath $stageDir -Force
    $stagedExe = Get-ChildItem -Path $stageDir -Recurse -Filter 'cpa-usage-keeper.exe' | Select-Object -First 1
    if (-not $stagedExe) {
        throw 'cpa-usage-keeper.exe missing inside the release zip'
    }
    $stagedVersion = (& $stagedExe.FullName --version 2>&1 | Out-String).Trim()
    if ($LASTEXITCODE -ne 0) {
        throw "Staged binary --version exited $LASTEXITCODE — the verified zip does not prove this host can run it"
    }
    if ($stagedVersion -cne $script:KeeperVersion) {
        throw "Staged binary --version '$stagedVersion' does not match the pinned $($script:KeeperVersion)"
    }
}
catch {
    Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
    throw
}

# Script refresh deliberately does NOT happen here. The deployment gates now
# run directly from this deployment folder (the new generation), so there is
# no need to overwrite installed scripts before downtime — that used to put
# unrecoverable changes outside every recovery point. The refresh moves to the
# post-gate commit where it is backed up into the recovery point.

# Capacity is proven before downtime as well as after the stop: a short volume refuses here with no
# service change, and the post-stop check below still measures the quiesced database.
Write-Step 'Checking recovery point capacity before downtime'
try {
    # The recovery point plus the archive a rollback takes, so an undo never stops for want of room.
    $databasePath = Join-Path $script:CoworkerConfigRoot 'app.db'
    Assert-CoworkerVolumeBudget -Path $script:CoworkerAppRoot -RequiredBytes (
        (Get-CoworkerCaptureBudgetBytes -ExePath $targetExe -DatabasePath $databasePath) +
        (Get-CoworkerRollbackArchiveBytes -AppRoot $script:CoworkerAppRoot -DatabasePath $databasePath))
}
catch {
    Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
    throw
}

# The own firewall rule is ensured before any downtime, so a missing or drifted rule is created or
# repaired while the old generation still serves. A same-named foreign rule refuses here with no
# service change. The gates then prove the rule, first against the installed version: whatever is
# already broken refuses here, so that a failure after the swap points at the new one.
$firewallLedger = @{}
try {
    # Without a saved scope the ensure would use Any and could widen a rule narrowed by hand.
    $ruleName = "$($script:CoworkerServiceName)-TCP$($script:CoworkerPort)"
    if ($null -ne (Read-CoworkerProtectedNetworkScope) -or -not (Get-NetFirewallRule -Name $ruleName -ErrorAction SilentlyContinue)) {
        Invoke-CoworkerOwnedFirewallRuleEnsure -Ledger $firewallLedger | Out-Null
    }

    Write-Step 'Checking the installed version before downtime'
    $installedVersion = (& $targetExe --version 2>&1 | Out-String).Trim()
    $preflightArguments = @{ ExpectedVersion = $installedVersion; ParserPath = $ParserPath }
    if ($PricingModel) { $preflightArguments['PricingModel'] = $PricingModel }
    & (Join-Path $PSScriptRoot 'Test-CoworkerKeeperDeployment.ps1') @preflightArguments
    if ($LASTEXITCODE -ne 0) {
        throw 'The installed keeper fails the deployment checks (see the FAIL lines above). Nothing was changed.'
    }
}
catch {
    Undo-CoworkerOwnedFirewallRuleEnsure -Ledger $firewallLedger
    Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
    throw
}

Write-Step 'Disabling service before capturing recovery point'
# Disable BEFORE stop (#4): a Stopped observation alone does not cancel queued
# restart actions — the SCM recovery configuration can bring the keeper back
# up mid-snapshot, which is exactly how a torn WAL set is produced. The
# original start mode is recorded and only ever restored once a complete,
# verified generation is safe to run.
$originalStartMode = $null
$originalDelayedAuto = $false
# sc.exe start= takes auto|demand|disabled|delayed-auto; CIM reports
# Auto|Manual|Disabled plus a separate DelayedAutoStart bit. Mapping one to
# the other inline is how 'manual' (invalid) reaches sc.exe — one helper does
# the translation and every restore path uses it.
function Restore-CoworkerStartMode {
    param([string] $Mode, [bool] $DelayedAuto)
    if (-not $Mode) { return }
    $scMode = ConvertTo-ScStartMode -Mode $Mode -DelayedAuto $DelayedAuto
    if (-not $scMode) { throw "Unsupported original service start mode '$Mode' — restore it manually in services.msc." }
    Set-CoworkerServiceStartMode -ScStartMode $scMode
}

# Best-effort variant for compensation lanes: a failed restore must WARN and
# attach to the compensation-incomplete record, never throw over — throwing
# here would mask the original error that started the unwind.
function Restore-CoworkerStartModeQuietly {
    param([string] $Mode, [bool] $DelayedAuto)
    if (-not $Mode) { return }
    try {
        Restore-CoworkerStartMode -Mode $Mode -DelayedAuto $DelayedAuto
    }
    catch {
        Write-Host "WARNING: could not restore the service start mode ($($_.Exception.Message)) — set it manually in services.msc." -ForegroundColor Red
    }
}

# Exit-code probe first: a NULL CIM result otherwise means both "no service"
# and "could not read the service", and the unreadable case would silently
# skip the disable guard with queued restarts still armed.
$upgradePresence = Test-CoworkerServicePresence
if ($upgradePresence -eq 'PendingDeletion') {
    Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
    throw "Service $($script:CoworkerServiceName) is marked for deletion — it still exists and may be running. Wait for the deletion to complete in services.msc before upgrading."
}
if ($upgradePresence -ne 'Present') {
    Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
    throw "Service $($script:CoworkerServiceName) is not present — nothing to upgrade. Install first."
}
$svcWmi = Get-CimInstance -ClassName Win32_Service -Filter "Name='$($script:CoworkerServiceName)'" -ErrorAction SilentlyContinue
if (-not $svcWmi) {
    Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
    throw "Service $($script:CoworkerServiceName) is present but its configuration is unreadable — cannot capture the start mode; refusing to proceed."
}
# Plan the recovery point and protect versions BEFORE the journal and before
# any service mutation: the journal records the planned recovery dir and the
# versions tree must already be admin-only when the first backup lands.
$timestamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$versionsRoot = Join-Path $script:CoworkerAppRoot 'versions'
$recoveryDir = Join-Path $versionsRoot $timestamp
if (Test-Path -LiteralPath $recoveryDir) {
    # Two upgrades inside one second must never overwrite one recovery point.
    $recoveryDir = Join-Path $versionsRoot ($timestamp + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
}
if (Test-Path -LiteralPath $versionsRoot -PathType Leaf) {
    Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
    throw "versions path $versionsRoot is a file — cannot create a protected recovery-point directory."
}
New-CoworkerProtectedDirectory -Path $versionsRoot -ReparseCheckStopAt $script:CoworkerAppRoot | Out-Null
if ($svcWmi) {
    $originalStartMode = $svcWmi.StartMode
    $originalDelayedAuto = [bool]$svcWmi.DelayedAutoStart
    if ($originalStartMode -eq 'Disabled') {
        Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
        throw "Service $($script:CoworkerServiceName) is already disabled — it was left that way deliberately. Enable it before upgrading."
    }
    # Durable journal BEFORE disabling: a crash from here on leaves a record of
    # the operation, the prior start mode AND running state, the planned recovery
    # point and the gate-verified version the upgrade would finalize to.
    $priorState = [string]$svcWmi.State
    if ($priorState -notin @('Running', 'Stopped')) {
        Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
        throw "Service state is '$priorState' (transitional) — the running state cannot be recorded for recovery. Wait for it to settle and retry; no change was made."
    }
    try {
        Assert-CoworkerServiceAvailableForOperation -StartMode ([string]$originalStartMode) -State $priorState -Operation 'an upgrade'
    }
    catch {
        Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
        throw
    }
    Start-CoworkerJournal -Operation 'upgrade' -Fields (New-CoworkerUpgradeJournalFields `
        -PriorStartMode ([string]$originalStartMode) -PriorDelayedAuto $originalDelayedAuto `
        -PriorState $priorState -RecoveryDir $recoveryDir -StagedVersion $stagedVersion)
    Add-CoworkerJournalEntry -Entry 'phase=journal-started'
    $savedPrefDisable = $PSNativeCommandUseErrorActionPreference
    $PSNativeCommandUseErrorActionPreference = $false
    try {
        & sc.exe config $script:CoworkerServiceName start= disabled | Out-Null
        $disableCode = $LASTEXITCODE
    }
    catch {
        $disableCode = -1
    }
    finally {
        $PSNativeCommandUseErrorActionPreference = $savedPrefDisable
    }
    if ($disableCode -ne 0) {
        Complete-CoworkerJournal -Status 'unwound'
        Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
        throw "Could not disable the service before upgrade (sc.exe config exit code $disableCode) — refusing to proceed with restart still configured."
    }
    # Null CIM is verification FAILURE, not success: the whole point is to
    # prove restarts cannot be queued before the database is snapshotted, and
    # an unreadable state proves nothing.
    $svcAfterDisable = Get-CimInstance -ClassName Win32_Service -Filter "Name='$($script:CoworkerServiceName)'" -ErrorAction SilentlyContinue
    if (-not $svcAfterDisable) {
        if ($originalStartMode) { Restore-CoworkerStartModeQuietly -Mode $originalStartMode -DelayedAuto $originalDelayedAuto }
        Complete-CoworkerJournal -Status 'unwound'
        Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
        throw "Service start mode unreadable after disabling — cannot verify the disable took effect; refusing to snapshot."
    }
    if ($svcAfterDisable.StartMode -ne 'Disabled') {
        if ($originalStartMode) { Restore-CoworkerStartModeQuietly -Mode $originalStartMode -DelayedAuto $originalDelayedAuto }
        Complete-CoworkerJournal -Status 'unwound'
        Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
        throw "Service start mode verified as '$($svcAfterDisable.StartMode)' after disabling — refusing to snapshot under a possible queued restart."
    }
    Add-CoworkerJournalEntry -Entry 'phase=service-disabled'
}
try {
    Stop-Service -Name $script:CoworkerServiceName -Force -ErrorAction Stop
}
catch {
    # Restore the start mode we changed: a failed upgrade must not leave the
    # service disabled at boot. Quiet variant — a failed restore must never
    # mask the original stop error.
    if ($originalStartMode) {
        Restore-CoworkerStartModeQuietly -Mode $originalStartMode -DelayedAuto $originalDelayedAuto
    }
    Complete-CoworkerJournal -Status 'unwound'
    Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
    throw "Service stop failed: $($_.Exception.Message) — refusing to snapshot a database whose writer may still be running."
}
# Prove the writer stopped: the service must report Stopped or be definitively
# absent. The SCM probe separates "absent" from "unreadable"; an indeterminate
# answer refuses the snapshot.
$svcState = $null
try {
    $presenceGate = Test-CoworkerServicePresence
    if ($presenceGate -eq 'PendingDeletion') {
        throw "service is marked for deletion — it may still be running; cannot prove the writer stopped."
    }
    if ($presenceGate -eq 'Present') {
        $svcState = Get-Service -Name $script:CoworkerServiceName -ErrorAction Stop
    }
}
catch {
    if ($originalStartMode) { Restore-CoworkerStartModeQuietly -Mode $originalStartMode -DelayedAuto $originalDelayedAuto }
    Complete-CoworkerJournal -Status 'unwound'
    Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
    throw "Could not establish service state ($($_.Exception.Message)) — cannot prove the writer stopped; refusing to snapshot a possibly live database."
}
if ($svcState -and $svcState.Status -ne 'Stopped') {
    if ($originalStartMode) { Restore-CoworkerStartModeQuietly -Mode $originalStartMode -DelayedAuto $originalDelayedAuto }
    Complete-CoworkerJournal -Status 'unwound'
    Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
    throw "Service still reports $($svcState.Status) after stop — refusing to snapshot a live database."
}
Add-CoworkerJournalEntry -Entry 'phase=writer-stopped'

Write-Step 'Capturing recovery point'
# The binary is untouched during this whole phase, so the correct recovery for
# any failure here is a plain restart of the still-current binary — never a
# rollback. A stopped service must never be the end state of a failed upgrade.
$dbBackedUp = $false
# Repair protection before every capture: versions may predate the protected
# DACL or have been altered; recovery points hold DB copies.
New-CoworkerProtectedDirectory -Path $versionsRoot -ReparseCheckStopAt $script:CoworkerAppRoot | Out-Null
# Capture into a hidden staging directory and publish by rename only after the
# WHOLE set is captured. A visible partial directory would silently become the
# newest recovery point — and rollback would accept a snapshot missing its WAL.
# (A legitimately absent -wal/-shm after clean close is fine; what must never
# happen is a capture that failed partway posing as complete.)
$captureDbPath = Join-Path $script:CoworkerConfigRoot 'app.db'
Assert-CoworkerVolumeBudget -Path $versionsRoot -RequiredBytes (Get-CoworkerCaptureBudgetBytes -ExePath $targetExe -DatabasePath $captureDbPath)
$stagingDir = Join-Path $versionsRoot ('.capturing-' + [guid]::NewGuid().ToString('N'))
try {
    New-Item -ItemType Directory -Force -Path $stagingDir | Out-Null
    $liveExeSha256 = (Get-FileHash -LiteralPath $targetExe -Algorithm SHA256).Hash.ToLowerInvariant()
    $capturedExePath = Join-Path $stagingDir 'cpa-usage-keeper.exe'
    Copy-Item -LiteralPath $targetExe -Destination $capturedExePath -Force -ErrorAction Stop
    $capturedExeSha256 = (Get-FileHash -LiteralPath $capturedExePath -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($capturedExeSha256 -cne $liveExeSha256) {
        throw "Recovery binary copy SHA256 mismatch: live $liveExeSha256, captured $capturedExeSha256. The recovery point would not be the running binary; refusing to capture."
    }
    $currentVersion = (& $targetExe --version 2>&1 | Out-String).Trim()
    Write-Utf8NoBom -Path (Join-Path $stagingDir 'version.txt') -Text ($currentVersion + "`n")

    # Capture the retiring script generation INTO the recovery point (#6):
    # rollback must return the exact scripts matching the binary it restores,
    # or the deployment gate's version pin comes from the wrong generation.
    # All nine installed scripts are required — an incomplete set can never
    # silently perform a binary-only rollback.
    $scriptsBackupDir = Join-Path $stagingDir 'scripts-backup'
    New-Item -ItemType Directory -Force -Path $scriptsBackupDir | Out-Null
    $scriptNames = $script:CoworkerManagedScriptNames
    foreach ($name in $scriptNames) {
        $installedScript = Join-Path $script:CoworkerAppRoot $name
        if (-not (Test-Path -LiteralPath $installedScript -PathType Leaf)) {
            throw "installed script $name missing from $($script:CoworkerAppRoot) — the recovery point would be incomplete; refusing to capture."
        }
        Copy-Item -LiteralPath $installedScript -Destination (Join-Path $scriptsBackupDir $name) -Force -ErrorAction Stop
    }
    Write-Utf8NoBom -Path (Join-Path $scriptsBackupDir 'scripts-backup.txt') -Text (
        "replaced=$($scriptNames -join ',')`nabsent=`n")

    # The deployment parser belongs to the script generation: a rollback must
    # restore the parser that shipped with the retiring scripts, or the old
    # generation runs against a binary it was never built with.
    $installedParser = Join-Path $script:CoworkerAppRoot 'coworker-deploy-parser.exe'
    $script:upgradeHadParser = $false
    if (Test-Path -LiteralPath $installedParser -PathType Leaf) {
        Copy-Item -LiteralPath $installedParser -Destination (Join-Path $stagingDir 'coworker-deploy-parser.exe') -Force -ErrorAction Stop
        $script:upgradeHadParser = $true
    }

    # Database snapshot as ONE set: main db plus WAL/SHM sidecars, copied together
    # while the writer is verifiably stopped. A bare app.db copy in WAL mode is a
    # torn snapshot — committed frames can live only in the -wal file.
    $dbPath = Join-Path $script:CoworkerConfigRoot 'app.db'
    if (Test-Path -LiteralPath $dbPath -PathType Leaf) {
        foreach ($part in @(
            @{ Source = $dbPath; Dest = 'app.db.backup' },
            @{ Source = "$dbPath-wal"; Dest = 'app.db.backup-wal' },
            @{ Source = "$dbPath-shm"; Dest = 'app.db.backup-shm' }
        )) {
            if (Test-Path -LiteralPath $part.Source -PathType Leaf) {
                Copy-Item -LiteralPath $part.Source -Destination (Join-Path $stagingDir $part.Dest) -Force -ErrorAction Stop
            }
        }
        $dbBackedUp = $true
        Write-Host '  database set snapshot captured (writer stopped, WAL included)'
    }
    else {
        Write-Host '  no coworker database yet — binary-only recovery point' -ForegroundColor DarkYellow
    }
    # Completion manifest: the LAST write before publication, listing every
    # captured member. Rollback requires it — a staging remnant or interrupted
    # capture can never pose as a complete point because the manifest only
    # exists when the whole set was captured. A legitimately absent -wal/-shm
    # (clean close) is simply not listed.
    $manifestMembers = @('cpa-usage-keeper.exe', 'version.txt')
    if ($script:upgradeHadParser) { $manifestMembers += 'coworker-deploy-parser.exe' }
    # Declaration that scripts-backup\ is part of this point — rollback keys on
    # it to distinguish a torn generation from a legacy point.
    $manifestMembers += 'scripts-complete'
    foreach ($memberFile in @('app.db.backup', 'app.db.backup-wal', 'app.db.backup-shm')) {
        if (Test-Path -LiteralPath (Join-Path $stagingDir $memberFile) -PathType Leaf) {
            $manifestMembers += $memberFile
        }
    }
    # Terminal marker: a manifest truncated mid-write ends in a partial member
    # name, so 'complete' as the REQUIRED final line is the truncation proof.
    $manifestMembers += 'complete'
    Write-Utf8NoBom -Path (Join-Path $stagingDir 'manifest.txt') -Text (($manifestMembers -join "`n") + "`n")

    # Publish: same-volume rename, so no partial point is ever visible.
    Move-Item -LiteralPath $stagingDir -Destination $recoveryDir -ErrorAction Stop
    Add-CoworkerJournalEntry -Entry 'phase=recovery-captured'
    # Recorded after publication: recovery restores the database only from this decision.
    Add-CoworkerJournalEntry -Fields @{ restore_database = $dbBackedUp.ToString().ToLowerInvariant() }
}
catch {
    $captureError = $_.Exception.Message
    Write-Host "Recovery-point capture failed: $captureError" -ForegroundColor Yellow
    Remove-Item -LiteralPath $stagingDir -Recurse -Force -ErrorAction SilentlyContinue
    Write-Host 'Nothing was swapped — restarting the unchanged binary.' -ForegroundColor Yellow
    Restore-CoworkerStartModeQuietly -Mode $originalStartMode -DelayedAuto $originalDelayedAuto
    try {
        Start-Service -Name $script:CoworkerServiceName -ErrorAction Stop
    }
    catch {
        Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
        throw "Capture failed AND the unchanged service could not be restarted ($($_.Exception.Message)) — the service is stopped; start it manually. Original error: $captureError"
    }
    # SCM-reported start is not readiness — verify the unchanged binary serves.
    # A readiness timeout is reported, never thrown over the original error.
    try {
        Wait-HealthyEndpoint -Url (Get-CoworkerHealthUrls -ParserPath $ParserPath).Readyz -Label 'coworker keeper readiness after capture-failure restart' -TimeoutSeconds 45
    }
    catch {
        Write-Host "WARNING: the unchanged service restarted but did not reach readiness: $($_.Exception.Message)" -ForegroundColor Red
    }
    Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
    # The unchanged generation is running again and nothing was committed:
    # close the journal so later operations are not blocked by a resolved state.
    Complete-CoworkerJournal -Status 'unwound'
    throw
}

Write-Step 'Swapping binary'
$stagedExeSha256 = (Get-FileHash -LiteralPath $stagedExe.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
try {
    # Pre-mutation marker: a crash inside the replace is classed as changed.
    Add-CoworkerJournalEntry -Entry 'phase=binary-replace-started'
    Invoke-CoworkerAtomicFileReplace -SourcePath $stagedExe.FullName -TargetPath $targetExe -ExpectedSha256 $stagedExeSha256
    Add-CoworkerJournalEntry -Entry 'phase=binary-swapped'
}
catch {
    $copyError = $_.Exception.Message
    Write-Host "Binary replace failed — restoring previous binary" -ForegroundColor Yellow
    try {
        Restore-CoworkerPreviousBinary -RecoveryExe (Join-Path $recoveryDir 'cpa-usage-keeper.exe') -TargetExe $targetExe -ExpectedSha256 $liveExeSha256
    }
    catch {
        throw "Binary replace failed ($copyError) AND the previous binary could not be restored with a verified hash ($($_.Exception.Message)). The journal stays at binary-replace-started, so recovery restores the recovery point; do not start the service manually."
    }
    Restore-CoworkerStartModeQuietly -Mode $originalStartMode -DelayedAuto $originalDelayedAuto
    try {
        Start-Service -Name $script:CoworkerServiceName -ErrorAction Stop
    }
    catch {
        Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
        throw "Binary copy failed AND the service could not be restarted ($($_.Exception.Message)) — the service is stopped with the previous binary in place; start it manually. Original error: $copyError"
    }
    # Same readiness requirement as the capture-failure path: "Running" is not "serving".
    try {
        Wait-HealthyEndpoint -Url (Get-CoworkerHealthUrls -ParserPath $ParserPath).Readyz -Label 'coworker keeper readiness after copy-failure restart' -TimeoutSeconds 45
    }
    catch {
        Write-Host "WARNING: the unchanged service restarted but did not reach readiness: $($_.Exception.Message)" -ForegroundColor Red
    }
    Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
    Complete-CoworkerJournal -Status 'unwound'
    throw
}
Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue

Write-Step 'Restarting and verifying'
try {
    # Re-enable BEFORE starting: a disabled service refuses Start-Service (SCM
    # error 1058). The file swap is complete at this point, so a crash-restart
    # is ordinary recovery behavior, not the mid-write resurrection the
    # disable guard exists to prevent. INSIDE the try: a failed restore must
    # reach the same rollback lane as a failed start — the new binary is
    # already in place either way.
    Restore-CoworkerStartMode -Mode $originalStartMode -DelayedAuto $originalDelayedAuto
    # The gates accept only copies made after this moment.
    $upgradeStartedUtc = [datetime]::UtcNow
    Start-Service -Name $script:CoworkerServiceName -ErrorAction Stop
    Add-CoworkerJournalEntry -Entry 'phase=service-started'
}
catch {
    $startError = $_.Exception.Message
    # Symmetry with the gate-failure path below: a new binary that migrated the
    # schema before dying leaves the old binary facing a foreign-generation
    # database, so the same snapshot decision applies to both failure modes.
    # Use the updater's OWN rollback script, not the installed one: it ships the
    # script generation matching the recovery-point format this upgrade wrote.
    Write-Host "Service failed to start — invoking rollback" -ForegroundColor Yellow
    # The service may still be Disabled here (restore threw inside the try).
    # Rollback re-disables anyway; pass the mode this upgrade captured so the
    # restored generation ends with the operator's original startup policy,
    # and so rollback never treats our own disable as a pre-existing refusal.
    if ($dbBackedUp) {
        & (Join-Path $PSScriptRoot 'Rollback-CoworkerKeeper.ps1') -RecoveryDir $recoveryDir -RestoreDatabase `
            -PriorStartMode $originalStartMode -PriorDelayedAuto:$originalDelayedAuto -ParserPath $ParserPath -InheritedJournal
    }
    else {
        & (Join-Path $PSScriptRoot 'Rollback-CoworkerKeeper.ps1') -RecoveryDir $recoveryDir `
            -PriorStartMode $originalStartMode -PriorDelayedAuto:$originalDelayedAuto -ParserPath $ParserPath -InheritedJournal
    }
    # Rollback returns only after /readyz verified the restored generation; a
    # failed rollback throws and leaves this journal for -RecoverInterrupted.
    Complete-CoworkerJournal -Status 'rolled-back'
    throw "Upgrade rolled back: the new version did not start the service ($startError)."
}
$gatesFailed = $false
$gateError = 'the checks after the swap failed (see the FAIL lines above)'
try {
    # Gates run from the DEPLOYMENT folder (the new generation), not the
    # installed one: refreshing installed scripts before downtime used to be
    # the only way to avoid stale gate logic, but it overwrote files outside
    # any recovery point. Running the new gates from here lets the refresh move
    # to the post-gate commit where it can be backed up properly. The staged
    # version is still passed explicitly for the same reason as before.
    # The gate's waits are bounded; the pricing model is the one the operator chose.
    $gateArguments = @{ ExpectedVersion = $stagedVersion; ParserPath = $ParserPath; UpgradeStartedUtc = $upgradeStartedUtc }
    if ($PricingModel) { $gateArguments['PricingModel'] = $PricingModel }
    & (Join-Path $PSScriptRoot 'Test-CoworkerKeeperDeployment.ps1') @gateArguments
    if ($LASTEXITCODE -ne 0) { $gatesFailed = $true }
}
catch {
    $gatesFailed = $true
    $gateError = $_.Exception.Message
}
if ($gatesFailed) {
    Write-Host "Post-upgrade gates failed — invoking rollback" -ForegroundColor Yellow
    if ($dbBackedUp) {
        & (Join-Path $PSScriptRoot 'Rollback-CoworkerKeeper.ps1') -RecoveryDir $recoveryDir -RestoreDatabase `
            -PriorStartMode $originalStartMode -PriorDelayedAuto:$originalDelayedAuto -ParserPath $ParserPath -InheritedJournal
    }
    else {
        & (Join-Path $PSScriptRoot 'Rollback-CoworkerKeeper.ps1') -RecoveryDir $recoveryDir `
            -PriorStartMode $originalStartMode -PriorDelayedAuto:$originalDelayedAuto -ParserPath $ParserPath -InheritedJournal
    }
    Complete-CoworkerJournal -Status 'rolled-back'
    throw "Upgrade rolled back: $gateError."
}
Add-CoworkerJournalEntry -Entry 'phase=gates-passed'

Write-Step 'Refreshing installed scripts at commit'
Add-CoworkerJournalEntry -Entry 'phase=commit-started'
# Only after every gate passes: the refresh is now backed up into the recovery
# point itself, so a rollback can return the scripts too. Originally-absent
# scripts are tracked so a rollback can remove what the refresh added rather
# than merely overwriting.
if ($PSScriptRoot -eq $script:CoworkerAppRoot) {
    Write-Host '  running from the installed folder — script refresh skipped' -ForegroundColor DarkYellow
}
else {
    # Transactional refresh against the capture-time backup: the recovery point
    # already holds the complete retiring generation (all nine scripts), so the
    # copy failure lane restores FROM THAT backup — never a second, possibly
    # inconsistent copy taken after downtime.
    $scriptsBackupDir = Join-Path $recoveryDir 'scripts-backup'
    # Fixed inventory, never a glob: a stray file in the deployment folder
    # must not infiltrate the install where no capture/restore/removal knows it.
    $newScripts = @($script:CoworkerManagedScriptNames | ForEach-Object {
        $p = Join-Path $PSScriptRoot $_
        if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { throw "deployment folder is missing $_ — refusing a partial script refresh." }
        Get-Item -LiteralPath $p
    })
    # Restore/removal lanes are driven by the fixed nine-script inventory, not
    # by whatever happens to sit in either folder.
    $fixedScriptNames = $script:CoworkerManagedScriptNames
    $backedUp = @($fixedScriptNames | Where-Object { Test-Path -LiteralPath (Join-Path $scriptsBackupDir $_) -PathType Leaf })
    $originallyAbsent = @($fixedScriptNames | Where-Object { -not (Test-Path -LiteralPath (Join-Path $script:CoworkerAppRoot $_) -PathType Leaf) })
    $refreshFailed = $false
    $bundleParser = Join-Path $PSScriptRoot 'coworker-deploy-parser.exe'
    $script:upgradeSwappedParser = $false
    try {
        foreach ($script in $newScripts) {
            Copy-Item -LiteralPath $script.FullName -Destination (Join-Path $script:CoworkerAppRoot $script.Name) -Force -ErrorAction Stop
        }
        # Parser travels with the generation: a bundle that ships one swaps it
        # in the same transaction, so the new scripts always run against the
        # parser built with them. Recovery already captured the retiring one.
        if (Test-Path -LiteralPath $bundleParser -PathType Leaf) {
            # Flag BEFORE the copy: Copy-Item is not atomic, and a truncated
            # parser must be reverted exactly like a script that half-copied.
            $script:upgradeSwappedParser = $true
            Copy-Item -LiteralPath $bundleParser -Destination (Join-Path $script:CoworkerAppRoot 'coworker-deploy-parser.exe') -Force -ErrorAction Stop
        }
    }
    catch {
        $refreshFailed = $true
        $refreshError = $_.Exception.Message
        Write-Host "Script refresh failed ($refreshError) — restoring the previous generation." -ForegroundColor Yellow
    }
    if ($refreshFailed) {
        # Every restore/removal is VERIFIED. Claiming "restored" and then
        # "upgrade complete" over a mixed script generation hands the operator
        # a broken install labelled healthy.
        $restoreIncomplete = $false
        foreach ($name in $backedUp) {
            $dest = Join-Path $script:CoworkerAppRoot $name
            try {
                Copy-Item -LiteralPath (Join-Path $scriptsBackupDir $name) -Destination $dest -Force -ErrorAction Stop
            }
            catch {
                Write-Host "WARNING: could not restore script $name — the original is kept at $(Join-Path $scriptsBackupDir $name)." -ForegroundColor Red
                $restoreIncomplete = $true
            }
        }
        foreach ($name in $originallyAbsent) {
            $dest = Join-Path $script:CoworkerAppRoot $name
            Remove-Item -LiteralPath $dest -Force -ErrorAction SilentlyContinue
            if (Test-Path -LiteralPath $dest) {
                Write-Host "WARNING: could not remove newly added script $name — remove it manually." -ForegroundColor Red
                $restoreIncomplete = $true
            }
        }
        if ($script:upgradeSwappedParser) {
            # Restore the parser alongside the old scripts so they get the
            # command and response format they were built for.
            $capturedParser = Join-Path $recoveryDir 'coworker-deploy-parser.exe'
            $liveParserPath = Join-Path $script:CoworkerAppRoot 'coworker-deploy-parser.exe'
            if (Test-Path -LiteralPath $capturedParser -PathType Leaf) {
                try {
                    Copy-Item -LiteralPath $capturedParser -Destination $liveParserPath -Force -ErrorAction Stop
                }
                catch {
                    Write-Host "WARNING: could not restore the previous parser — the original is kept at $capturedParser." -ForegroundColor Red
                    $restoreIncomplete = $true
                }
            }
            else {
                # Restore the prior absence of a local parser rather than
                # silently changing which parser the old scripts resolve.
                Remove-Item -LiteralPath $liveParserPath -Force -ErrorAction SilentlyContinue
                if (Test-Path -LiteralPath $liveParserPath) {
                    Write-Host "WARNING: could not remove the introduced parser during reversion — remove it manually." -ForegroundColor Red
                    $restoreIncomplete = $true
                }
            }
        }
        # The new binary stays in place, so the installed generation is mixed whether
        # or not the old scripts came back. Keep the journal and hold the service
        # stopped; -RecoverInterrupted restores the binary and scripts together.
        Add-CoworkerJournalEntry -Entry 'phase=scripts-refresh-failed'
        Invoke-CoworkerRecoveryHold | Out-Null
        $scriptState = if ($restoreIncomplete) { 'some previous script copies could not be restored' } else { 'the previous scripts were restored' }
        throw "Upgrade committed the binary but the script refresh failed ($refreshError) and $scriptState. The installed generation is MIXED: the service is held stopped and the journal is kept. Run Rollback-CoworkerKeeper.ps1 -RecoverInterrupted to restore one consistent set. Script backups: $scriptsBackupDir."
    }
}
Add-CoworkerJournalEntry -Entry 'phase=scripts-refreshed'

# Committed: keep only the newest manifest-valid recovery point and remove
# stale .capturing-* remnants. Retention failures are warnings — the upgrade
# itself is already verified and must not be reported as failed.
$retention = Invoke-CoworkerRecoveryPointRetention -VersionsRoot $versionsRoot -KeepPath $recoveryDir
# The journal clears LAST, only after the operation is complete and verified.
Complete-CoworkerJournal -Status 'completed'

Write-Host "Upgrade complete. Recovery point kept at $recoveryDir" -ForegroundColor Green
}
catch {
    # Any unexpected failure while the upgrade journal is open holds the service verified stopped and disabled.
    if ($holdOnFailure) { Invoke-CoworkerRecoveryHold | Out-Null }
    throw
}
finally {
    Exit-CoworkerOperationLock
}
