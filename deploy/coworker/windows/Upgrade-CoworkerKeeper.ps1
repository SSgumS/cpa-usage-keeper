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
    [string] $ParserPath
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'CoworkerKeeper.Common.ps1')

Assert-Pwsh7
Assert-Administrator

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
if ($svcWmi) {
    $originalStartMode = $svcWmi.StartMode
    $originalDelayedAuto = [bool]$svcWmi.DelayedAutoStart
    if ($originalStartMode -eq 'Disabled') {
        Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
        throw "Service $($script:CoworkerServiceName) is already disabled — it was left that way deliberately. Enable it before upgrading."
    }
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
        Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
        throw "Could not disable the service before upgrade (sc.exe config exit code $disableCode) — refusing to proceed with restart still configured."
    }
    # Null CIM is verification FAILURE, not success: the whole point is to
    # prove restarts cannot be queued before the database is snapshotted, and
    # an unreadable state proves nothing.
    $svcAfterDisable = Get-CimInstance -ClassName Win32_Service -Filter "Name='$($script:CoworkerServiceName)'" -ErrorAction SilentlyContinue
    if (-not $svcAfterDisable) {
        if ($originalStartMode) { Restore-CoworkerStartModeQuietly -Mode $originalStartMode -DelayedAuto $originalDelayedAuto }
        Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
        throw "Service start mode unreadable after disabling — cannot verify the disable took effect; refusing to snapshot."
    }
    if ($svcAfterDisable.StartMode -ne 'Disabled') {
        Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
        throw "Service start mode verified as '$($svcAfterDisable.StartMode)' after disabling — refusing to snapshot under a possible queued restart."
    }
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
    Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
    throw "Could not establish service state ($($_.Exception.Message)) — cannot prove the writer stopped; refusing to snapshot a possibly live database."
}
if ($svcState -and $svcState.Status -ne 'Stopped') {
    if ($originalStartMode) { Restore-CoworkerStartModeQuietly -Mode $originalStartMode -DelayedAuto $originalDelayedAuto }
    Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
    throw "Service still reports $($svcState.Status) after stop — refusing to snapshot a live database."
}

Write-Step 'Capturing recovery point'
# The binary is untouched during this whole phase, so the correct recovery for
# any failure here is a plain restart of the still-current binary — never a
# rollback. A stopped service must never be the end state of a failed upgrade.
$dbBackedUp = $false
$timestamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$versionsRoot = Join-Path $script:CoworkerAppRoot 'versions'
$recoveryDir = Join-Path $versionsRoot $timestamp
if (Test-Path -LiteralPath $recoveryDir) {
    # Two upgrades inside one second must never overwrite one recovery point.
    $recoveryDir = Join-Path $versionsRoot ($timestamp + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
}
# Capture into a hidden staging directory and publish by rename only after the
# WHOLE set is captured. A visible partial directory would silently become the
# newest recovery point — and rollback would accept a snapshot missing its WAL.
# (A legitimately absent -wal/-shm after clean close is fine; what must never
# happen is a capture that failed partway posing as complete.)
$stagingDir = Join-Path $versionsRoot ('.capturing-' + [guid]::NewGuid().ToString('N'))
try {
    New-Item -ItemType Directory -Force -Path $stagingDir | Out-Null
    Copy-Item -LiteralPath $targetExe -Destination (Join-Path $stagingDir 'cpa-usage-keeper.exe') -Force -ErrorAction Stop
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
    throw
}

Write-Step 'Swapping binary'
try {
    Copy-Item -LiteralPath $stagedExe.FullName -Destination $targetExe -Force -ErrorAction Stop
}
catch {
    $copyError = $_.Exception.Message
    Write-Host "Binary copy failed — restoring previous binary" -ForegroundColor Yellow
    Copy-Item -LiteralPath (Join-Path $recoveryDir 'cpa-usage-keeper.exe') -Destination $targetExe -Force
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
    Start-Service -Name $script:CoworkerServiceName -ErrorAction Stop
}
catch {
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
            -PriorStartMode $originalStartMode -PriorDelayedAuto:$originalDelayedAuto -ParserPath $ParserPath
    }
    else {
        & (Join-Path $PSScriptRoot 'Rollback-CoworkerKeeper.ps1') -RecoveryDir $recoveryDir `
            -PriorStartMode $originalStartMode -PriorDelayedAuto:$originalDelayedAuto -ParserPath $ParserPath
    }
    throw "Upgrade failed to start the service and was rolled back."
}
$gatesFailed = $false
try {
    # Gates run from the DEPLOYMENT folder (the new generation), not the
    # installed one: refreshing installed scripts before downtime used to be
    # the only way to avoid stale gate logic, but it overwrote files outside
    # any recovery point. Running the new gates from here lets the refresh move
    # to the post-gate commit where it can be backed up properly. The staged
    # version is still passed explicitly for the same reason as before.
    & (Join-Path $PSScriptRoot 'Test-CoworkerKeeperDeployment.ps1') -ExpectedVersion $stagedVersion -ParserPath $ParserPath
    if ($LASTEXITCODE -ne 0) { $gatesFailed = $true }
}
catch {
    $gatesFailed = $true
}
if ($gatesFailed) {
    Write-Host "Post-upgrade gates failed — invoking rollback" -ForegroundColor Yellow
    if ($dbBackedUp) {
        & (Join-Path $PSScriptRoot 'Rollback-CoworkerKeeper.ps1') -RecoveryDir $recoveryDir -RestoreDatabase `
            -PriorStartMode $originalStartMode -PriorDelayedAuto:$originalDelayedAuto -ParserPath $ParserPath
    }
    else {
        & (Join-Path $PSScriptRoot 'Rollback-CoworkerKeeper.ps1') -RecoveryDir $recoveryDir `
            -PriorStartMode $originalStartMode -PriorDelayedAuto:$originalDelayedAuto -ParserPath $ParserPath
    }
    throw "Upgrade failed and was rolled back."
}

Write-Step 'Refreshing installed scripts at commit'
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
        if ($restoreIncomplete) {
            throw "Upgrade committed the binary and database but the script refresh FAILED and could not be fully reverted — the installed script set is MIXED. Backups and inventories are at $scriptsBackupDir; reconcile before running the keeper. Original refresh error: $($refreshError)"
        }
        Write-Host 'Script refresh failed; previous generation verified restored.' -ForegroundColor Yellow
        throw "Upgrade committed the binary but the script refresh failed and was reverted — the installed script set matches the OLD binary while the NEW binary is in place. Re-run the script refresh manually or reinstall scripts from the deployment folder. Original refresh error: $refreshError"
    }
}

Write-Host "Upgrade complete. Recovery point kept at $recoveryDir" -ForegroundColor Green
