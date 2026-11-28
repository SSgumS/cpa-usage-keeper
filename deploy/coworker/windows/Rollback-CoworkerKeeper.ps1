<#
.SYNOPSIS
    Restores the previous coworker keeper binary from a recovery point.

.DESCRIPTION
    Stops the coworker service, restores the binary captured by the last
    upgrade, restarts, and verifies basic health. If the upgrade ran an
    incompatible database migration, the operator may pass -RestoreDatabase
    to also restore the coworker-only database backup — the incumbent
    database is NEVER part of any rollback.

.PARAMETER RecoveryDir
    Recovery directory created by Upgrade-CoworkerKeeper.ps1. Defaults to
    the newest directory under versions\.

.PARAMETER RestoreDatabase
    Also restore the coworker app.db backup from the recovery point. Only
    use when the failed upgrade migrated the schema incompatibly.
#>
[CmdletBinding()]
param(
    [string] $RecoveryDir,
    [switch] $RestoreDatabase
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'CoworkerKeeper.Common.ps1')

Assert-Administrator

$versionsRoot = Join-Path $script:CoworkerAppRoot 'versions'
if (-not $RecoveryDir) {
    $latest = Get-ChildItem -LiteralPath $versionsRoot -Directory -ErrorAction SilentlyContinue |
        Sort-Object Name -Descending | Select-Object -First 1
    if (-not $latest) {
        throw "No recovery point found under $versionsRoot — cannot roll back."
    }
    $RecoveryDir = $latest.FullName
}
$backupExe = Join-Path $RecoveryDir 'cpa-usage-keeper.exe'
if (-not (Test-Path -LiteralPath $backupExe)) {
    throw "Recovery point $RecoveryDir does not contain a binary."
}

$winswExe = Join-Path $script:CoworkerAppRoot 'winsw.exe'
$winswXml = Join-Path $script:CoworkerAppRoot 'winsw.xml'
$targetExe = Join-Path $script:CoworkerAppRoot 'cpa-usage-keeper.exe'

Write-Step "Rolling back binary from $RecoveryDir"
& $winswExe stop $winswXml | Out-Null
Copy-Item -LiteralPath $backupExe -Destination $targetExe -Force

if ($RestoreDatabase) {
    $backupDb = Join-Path $RecoveryDir 'app.db.backup'
    $dbPath = Join-Path $script:CoworkerConfigRoot 'app.db'
    if (Test-Path -LiteralPath $backupDb) {
        Write-Step 'Restoring coworker database backup (coworker-only; incumbent untouched)'
        if (Test-Path -LiteralPath $dbPath) {
            Copy-Item -LiteralPath $dbPath -Destination "$dbPath.failed-upgrade" -Force
        }
        Copy-Item -LiteralPath $backupDb -Destination $dbPath -Force
    }
    else {
        Write-Host 'No database backup in recovery point; schema rollback skipped.' -ForegroundColor Yellow
    }
}

Write-Step 'Restarting service'
& $winswExe start $winswXml
Start-Sleep -Seconds 3
$service = Get-Service -Name $script:CoworkerServiceName -ErrorAction SilentlyContinue
if (-not $service -or $service.Status -ne 'Running') {
    throw 'Service failed to start after rollback — inspect logs before retrying.'
}

$restoredVersion = & $targetExe --version 2>&1 | Out-String
Write-Host "Rollback complete. Running version: $($restoredVersion.Trim())" -ForegroundColor Green
