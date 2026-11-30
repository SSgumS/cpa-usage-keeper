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
    [switch] $RestoreDatabase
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
$allowedMembers = @('cpa-usage-keeper.exe', 'version.txt', 'app.db.backup', 'app.db.backup-wal', 'app.db.backup-shm', 'complete')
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
    if ([string]::Equals($member, 'complete', [System.StringComparison]::Ordinal)) { continue }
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
$backupDb = Join-Path $RecoveryDir 'app.db.backup'
if ($RestoreDatabase) {
    if ($manifestMembers -notcontains 'app.db.backup') {
        throw "-RestoreDatabase was requested but the manifest declares no database — this is a binary-only recovery point. No files were changed."
    }
    if (-not (Test-Path -LiteralPath $backupDb -PathType Leaf)) {
        throw "-RestoreDatabase was requested but $backupDb is missing in the recovery point. No files were changed."
    }
}

$targetExe = Join-Path $script:CoworkerAppRoot 'cpa-usage-keeper.exe'

Write-Step "Rolling back binary from $RecoveryDir"
try {
    Stop-Service -Name $script:CoworkerServiceName -Force -ErrorAction Stop
}
catch {
    throw "Service stop failed: $($_.Exception.Message) — refusing to swap files under a possibly running process."
}

# ---------------------------------------------------------------------------
# Archive-then-activate. Nothing live is overwritten or removed until the
# COMPLETE current state (live binary + live database set) is archived with
# a unique suffix and every archive copy has returned. Activation then swaps
# the binary and places the manifest-declared database set; ANY failure during
# activation restores the archived state in full instead of leaving a torn
# mix — the worst end state is the pre-rollback system, never a half-write.
# ---------------------------------------------------------------------------
$dbPath = Join-Path $script:CoworkerDataRoot 'app.db'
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
foreach ($pair in $archivedPairs) {
    Copy-Item -LiteralPath $pair.Live -Destination $pair.Archive -Force -ErrorAction Stop
}
if ($archivedPairs.Count -gt 1) {
    Write-Host "  pre-rollback state archived as *$archiveSuffix" -ForegroundColor DarkYellow
}

try {
    # Activate: binary first, then remove live db members and place the
    # manifest-declared set. Foreign-generation sidecars are removed before the
    # restore copies land, so an old -wal never replays into the main file.
    Copy-Item -LiteralPath $backupExe -Destination $targetExe -Force -ErrorAction Stop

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
            if ($manifestMembers -notcontains $part.Member) { continue }
            Copy-Item -LiteralPath $part.Source -Destination $part.Dest -Force -ErrorAction Stop
        }
    }

    # Candidate verification INSIDE the transaction: a binary that copies fine
    # but never becomes ready is a failed rollback, and leaving it installed
    # would strand the service in a non-serving state with the archive unused.
    Write-Step 'Starting and verifying the restored version'
    Start-Service -Name $script:CoworkerServiceName -ErrorAction Stop
    Wait-HealthyEndpoint -Url (Get-CoworkerHealthUrls).Readyz -Label 'coworker keeper readiness after rollback' -TimeoutSeconds 45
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
        $svcErr = $null
        $svcNow = Get-Service -Name $script:CoworkerServiceName -ErrorAction SilentlyContinue -ErrorVariable svcErr
        if ($svcErr -and @($svcErr).Count -gt 0) { continue }
        if (-not $svcNow -or $svcNow.Status -eq 'Stopped') { $stillLive = $false; break }
        Start-Sleep -Milliseconds 500
    }
    if ($stillLive) {
        throw "Rollback activation failed AND the candidate service could not be proven stopped — refusing to modify files under a possibly live writer. The archive survives at *$archiveSuffix; stop the service manually, then restore from the archive. Original error: $activationError"
    }
    $revertFailed = $false
    foreach ($pair in @($archivedPairs)) {
        try {
            Copy-Item -LiteralPath $pair.Archive -Destination $pair.Live -Force -ErrorAction Stop
        }
        catch {
            Write-Host "WARNING: could not restore $($pair.Live) — its archived copy survives at $($pair.Archive); restore manually." -ForegroundColor Red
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
    try {
        Start-Service -Name $script:CoworkerServiceName -ErrorAction Stop
        Wait-HealthyEndpoint -Url (Get-CoworkerHealthUrls).Readyz -Label 'coworker keeper readiness after reverted rollback' -TimeoutSeconds 45
    }
    catch {
        throw "Pre-rollback state restored and verified on disk, but the service did not reach readiness: $($_.Exception.Message) — inspect logs before starting it manually. Original rollback error: $activationError"
    }
    throw "Rollback failed and was reverted to the pre-rollback state (verified ready): $activationError"
}

# Service start and readiness already happened inside the activation
# transaction above — reaching this line means the rollback is verified ready.
$restoredVersion = (& $targetExe --version 2>&1 | Out-String).Trim()
Write-Host "Rollback complete. Running version: $restoredVersion — readiness verified." -ForegroundColor Green
