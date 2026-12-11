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
    [string] $ParserPath
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'CoworkerKeeper.Common.ps1')

Assert-Pwsh7
Assert-Administrator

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
        throw "Service $($script:CoworkerServiceName) is already disabled — enable it before rolling back."
    }
    # Upgrade-invoked lane: the caller's disable explains the state, and the
    # caller's capture is the truth about what to restore — not 'Disabled'.
    if ($PriorStartMode) {
        $rollbackStartMode = $PriorStartMode
        $rollbackDelayedAuto = [bool]$PriorDelayedAuto
    }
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
    if ($rollbackStartMode) {
        try { Restore-CoworkerRollbackStartMode } catch {
            Write-Host "WARNING: could not restore the service start mode ($($_.Exception.Message)) — set it manually in services.msc." -ForegroundColor Red
        }
    }
    throw "Service stop failed: $($_.Exception.Message) — refusing to swap files under a possibly running process."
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
    if ($rollbackStartMode) {
        try { Restore-CoworkerRollbackStartMode } catch {
            Write-Host "WARNING: could not restore the service start mode ($($_.Exception.Message)) — set it manually in services.msc." -ForegroundColor Red
        }
    }
    throw "Could not prove the keeper writer stopped within 20s — refusing to swap files under a possibly live process."
}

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
$archiveSuffix = '.rollback-archive-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6)
# Exact inventory, not just existing files: every member of the live set is
# recorded as present (with a copy) or absent. Restore must reproduce BOTH —
# a file the original inventory lacked must not survive a reversion, or the
# reverted system runs a database generation that never existed before.
$archivedPairs = [System.Collections.Generic.List[object]]::new()
$absentMembers = [System.Collections.Generic.List[string]]::new()
foreach ($live in @($targetExe) + @('', '-wal', '-shm' | ForEach-Object { "$dbPath$_" })) {
    if (Test-Path -LiteralPath $live -PathType Leaf) {
        $archivedPairs.Add([pscustomobject]@{ Live = $live; Archive = "$live$archiveSuffix" })
    }
    else {
        $absentMembers.Add($live)
    }
}
$archiveError = $null
try {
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
    throw "Archiving the pre-rollback state failed ($archiveError) — nothing was swapped and the unchanged service is running. No files were changed."
}

try {
    # Activate: binary first, then remove live db members and place the
    # manifest-declared set. Foreign-generation sidecars are removed before the
    # restore copies land, so an old -wal never replays into the main file.
    Copy-Item -LiteralPath $backupExe -Destination $targetExe -Force -ErrorAction Stop

    # Scripts and binary swap as ONE generation: the deployment gate's version
    # pin lives in the scripts, so restoring the binary without its matching
    # scripts hands Test the wrong expectation.
    if ($restoreScripts) {
    Write-Step 'Restoring the matching script generation'
    foreach ($name in $rollbackScriptNames) {
        Copy-Item -LiteralPath (Join-Path $scriptBackupDir $name) -Destination (Join-Path $script:CoworkerAppRoot $name) -Force -ErrorAction Stop
    }
    # Restore the parser built with the recovered scripts; a newer parser
    # may expose a different command or response format.
    $rollbackParser = Join-Path $RecoveryDir 'coworker-deploy-parser.exe'
    if ((& $ordinalContains $manifestMembers 'coworker-deploy-parser.exe') -and (Test-Path -LiteralPath $rollbackParser -PathType Leaf)) {
        Copy-Item -LiteralPath $rollbackParser -Destination (Join-Path $script:CoworkerAppRoot 'coworker-deploy-parser.exe') -Force -ErrorAction Stop
    }
    }

    if ($RestoreDatabase) {
        Write-Step 'Restoring coworker database snapshot (coworker-only; incumbent untouched)'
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
            Copy-Item -LiteralPath $part.Source -Destination $part.Dest -Force -ErrorAction Stop
        }
    }

    # Candidate verification INSIDE the transaction: a binary that copies fine
    # but never becomes ready is a failed rollback, and leaving it installed
    # would strand the service in a non-serving state with the archive unused.
    Write-Step 'Starting and verifying the restored version'
    # Re-enable BEFORE starting: a disabled service refuses Start-Service (SCM
    # error 1058). The swap is complete at this point — a crash-restart now is
    # ordinary recovery, not the mid-write resurrection the disable prevents.
    Restore-CoworkerRollbackStartMode
    Start-Service -Name $script:CoworkerServiceName -ErrorAction Stop
    Wait-HealthyEndpoint -Url (Get-CoworkerHealthUrls -ParserPath $ParserPath).Readyz -Label 'coworker keeper readiness after rollback' -TimeoutSeconds 45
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
    $revertFailed = $false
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
    throw "Rollback failed and was reverted to the pre-rollback state (verified ready): $activationError"
}

# Service start and readiness already happened inside the activation
# transaction above — reaching this line means the rollback is verified ready.
$restoredVersion = (& $targetExe --version 2>&1 | Out-String).Trim()
# The rollback archive holds plaintext database copies and the discarded
# binary. Once readiness has verified the restored generation, it is dead
# weight — prune it. Failures here are WARNINGS only: the rollback itself
# succeeded and must not be reported as failed because of cleanup.
$pruned = $true
foreach ($pair in @($archivedPairs)) {
    if (-not $pair -or -not (Test-Path -LiteralPath $pair.Archive)) { continue }
    Remove-Item -LiteralPath $pair.Archive -Force -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $pair.Archive) { $pruned = $false }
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

Write-Host "Rollback complete. Running version: $restoredVersion — readiness verified." -ForegroundColor Green
