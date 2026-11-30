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
    [string] $KeeperSha256
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'CoworkerKeeper.Common.ps1')

Assert-Pwsh7
Assert-Administrator

$targetExe = Join-Path $script:CoworkerAppRoot 'cpa-usage-keeper.exe'
if (-not (Test-Path -LiteralPath $targetExe)) {
    throw 'Coworker keeper is not installed — use Install-CoworkerKeeper.ps1'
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
    if (-not $stagedExe) { throw 'cpa-usage-keeper.exe missing inside the release zip' }
    $stagedVersion = (& $stagedExe.FullName --version 2>&1 | Out-String).Trim()
    # Exit code matters as much as output: stderr is merged above, so a crashing
    # binary's diagnostic would otherwise pass a bare non-empty check.
    if ($LASTEXITCODE -ne 0) { throw "staged binary --version exited $LASTEXITCODE — the verified zip does not prove this host can run it" }
    Write-Host "  staged version: $stagedVersion"
    if (-not $stagedVersion) { throw 'staged binary produced no version output' }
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

Write-Step 'Stopping service before capturing recovery point'
try {
    Stop-Service -Name $script:CoworkerServiceName -Force -ErrorAction Stop
}
catch {
    Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
    throw "Service stop failed: $($_.Exception.Message) — refusing to snapshot a database whose writer may still be running."
}
# Prove the writer stopped with POSITIVE evidence: SCM must report Stopped, or
# the service must be verifiably absent. A swallowed lookup failure is
# indeterminate, not proof — snapshotting a possibly-live database yields a
# torn set whose WAL frames may never be recoverable.
$svcErr = $null
$svc = Get-Service -Name $script:CoworkerServiceName -ErrorAction SilentlyContinue -ErrorVariable svcErr
if ($svcErr -and @($svcErr).Count -gt 0) {
    Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
    throw "Could not query service state ($(@($svcErr)[0])) — cannot prove the writer stopped; refusing to snapshot a possibly live database."
}
if ($svc -and $svc.Status -ne 'Stopped') {
    Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
    throw "Service still reports $($svc.Status) after stop — refusing to snapshot a live database."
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

    # Database snapshot as ONE set: main db plus WAL/SHM sidecars, copied together
    # while the writer is verifiably stopped. A bare app.db copy in WAL mode is a
    # torn snapshot — committed frames can live only in the -wal file.
    $dbPath = Join-Path $script:CoworkerDataRoot 'app.db'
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
    try {
        Start-Service -Name $script:CoworkerServiceName -ErrorAction Stop
    }
    catch {
        Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
        throw "Capture failed AND the unchanged service could not be restarted ($($_.Exception.Message)) — the service is stopped; start it manually. Original error: $captureError"
    }
    # SCM-reported start is not readiness — verify the unchanged binary serves.
    Wait-HealthyEndpoint -Url (Get-CoworkerHealthUrls).Readyz -Label 'coworker keeper readiness after capture-failure restart' -TimeoutSeconds 45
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
    try {
        Start-Service -Name $script:CoworkerServiceName -ErrorAction Stop
    }
    catch {
        Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
        throw "Binary copy failed AND the service could not be restarted ($($_.Exception.Message)) — the service is stopped with the previous binary in place; start it manually. Original error: $copyError"
    }
    # Same readiness requirement as the capture-failure path: "Running" is not "serving".
    Wait-HealthyEndpoint -Url (Get-CoworkerHealthUrls).Readyz -Label 'coworker keeper readiness after copy-failure restart' -TimeoutSeconds 45
    Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
    throw
}
Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue

Write-Step 'Restarting and verifying'
try {
    Start-Service -Name $script:CoworkerServiceName -ErrorAction Stop
}
catch {
    # Symmetry with the gate-failure path below: a new binary that migrated the
    # schema before dying leaves the old binary facing a foreign-generation
    # database, so the same snapshot decision applies to both failure modes.
    # Use the updater's OWN rollback script, not the installed one: it ships the
    # script generation matching the recovery-point format this upgrade wrote.
    Write-Host "Service failed to start — invoking rollback" -ForegroundColor Yellow
    if ($dbBackedUp) {
        & (Join-Path $PSScriptRoot 'Rollback-CoworkerKeeper.ps1') -RecoveryDir $recoveryDir -RestoreDatabase
    }
    else {
        & (Join-Path $PSScriptRoot 'Rollback-CoworkerKeeper.ps1') -RecoveryDir $recoveryDir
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
    & (Join-Path $PSScriptRoot 'Test-CoworkerKeeperDeployment.ps1') -ExpectedVersion $stagedVersion
    if ($LASTEXITCODE -ne 0) { $gatesFailed = $true }
}
catch {
    $gatesFailed = $true
}
if ($gatesFailed) {
    Write-Host "Post-upgrade gates failed — invoking rollback" -ForegroundColor Yellow
    if ($dbBackedUp) {
        & (Join-Path $PSScriptRoot 'Rollback-CoworkerKeeper.ps1') -RecoveryDir $recoveryDir -RestoreDatabase
    }
    else {
        & (Join-Path $PSScriptRoot 'Rollback-CoworkerKeeper.ps1') -RecoveryDir $recoveryDir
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
    # Transactional refresh: back up EVERY present target first, record which
    # targets were absent, then copy. Any copy failure restores the backups and
    # removes what this attempt newly created, so a failed refresh cannot leave
    # a mixed script generation behind.
    $scriptsBackupDir = Join-Path $recoveryDir 'scripts-backup'
    New-Item -ItemType Directory -Force -Path $scriptsBackupDir | Out-Null
    $newScripts = Get-ChildItem -LiteralPath $PSScriptRoot -Filter '*.ps1'
    $backedUp = @()
    $originallyAbsent = @()
    foreach ($script in $newScripts) {
        $target = Join-Path $script:CoworkerAppRoot $script.Name
        if (Test-Path -LiteralPath $target -PathType Leaf) {
            Copy-Item -LiteralPath $target -Destination (Join-Path $scriptsBackupDir $script.Name) -Force -ErrorAction Stop
            $backedUp += $script.Name
        }
        else {
            $originallyAbsent += $script.Name
        }
    }
    # Both inventories recorded so a rollback can restore AND remove correctly.
    Write-Utf8NoBom -Path (Join-Path $scriptsBackupDir 'scripts-backup.txt') -Text (
        "replaced=$($backedUp -join ',')`nabsent=$($originallyAbsent -join ',')`n")
    $refreshFailed = $false
    try {
        foreach ($script in $newScripts) {
            Copy-Item -LiteralPath $script.FullName -Destination (Join-Path $script:CoworkerAppRoot $script.Name) -Force -ErrorAction Stop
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
        if ($restoreIncomplete) {
            throw "Upgrade committed the binary and database but the script refresh FAILED and could not be fully reverted — the installed script set is MIXED. Backups and inventories are at $scriptsBackupDir; reconcile before running the keeper. Original refresh error: $($refreshError)"
        }
        Write-Host 'Script refresh failed; previous generation verified restored.' -ForegroundColor Yellow
    }
}

Write-Host "Upgrade complete. Recovery point kept at $recoveryDir" -ForegroundColor Green
