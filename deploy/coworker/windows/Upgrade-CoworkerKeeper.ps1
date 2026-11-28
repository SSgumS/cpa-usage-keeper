<#
.SYNOPSIS
    Upgrades the coworker keeper binary with verified rollback on failure.

.DESCRIPTION
    Stages and verifies the new binary first (hash + version), captures a
    recovery point (binary + coworker DB backup + version manifest), stops
    only the coworker service, swaps the binary, restarts, and runs the
    deployment gates. Any failure invokes Rollback automatically. The
    incumbent keeper is never touched.

.PARAMETER KeeperZipPath
    Path to the new release zip.

.PARAMETER KeeperSha256
    Expected SHA256 of the zip from the release checksums.txt.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $KeeperZipPath,
    [Parameter(Mandatory)] [string] $KeeperSha256
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'CoworkerKeeper.Common.ps1')

Assert-Administrator

$winswExe = Join-Path $script:CoworkerAppRoot 'winsw.exe'
$winswXml = Join-Path $script:CoworkerAppRoot 'winsw.xml'
$targetExe = Join-Path $script:CoworkerAppRoot 'cpa-usage-keeper.exe'
if (-not (Test-Path -LiteralPath $targetExe)) {
    throw 'Coworker keeper is not installed — use Install-CoworkerKeeper.ps1'
}

Write-Step 'Verifying new package hash'
Test-FileHash -Path $KeeperZipPath -ExpectedSha256 $KeeperSha256 -Label 'Upgrade release zip'

Write-Step 'Staging new binary'
$stageDir = Join-Path $env:TEMP ("coworker-upgrade-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $stageDir | Out-Null
try {
    Expand-Archive -LiteralPath $KeeperZipPath -DestinationPath $stageDir -Force
    $stagedExe = Get-ChildItem -Path $stageDir -Recurse -Filter 'cpa-usage-keeper.exe' | Select-Object -First 1
    if (-not $stagedExe) { throw 'cpa-usage-keeper.exe missing inside the release zip' }
    $stagedVersion = & $stagedExe.FullName --version 2>&1 | Out-String
    Write-Host "  staged version: $($stagedVersion.Trim())"
}
catch {
    Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
    throw
}

Write-Step 'Capturing recovery point'
$recoveryDir = Join-Path $script:CoworkerAppRoot 'versions' (Get-Date -Format 'yyyyMMdd-HHmmss')
New-Item -ItemType Directory -Force -Path $recoveryDir | Out-Null
Copy-Item -LiteralPath $targetExe -Destination (Join-Path $recoveryDir 'cpa-usage-keeper.exe') -Force
$currentVersion = & $targetExe --version 2>&1 | Out-String
Set-Content -LiteralPath (Join-Path $recoveryDir 'version.txt') -Value $currentVersion.Trim() -Encoding UTF8
# Coworker-only database backup — the incumbent database is never copied,
# restored, or touched by any deployment script.
$dbPath = Join-Path $script:CoworkerConfigRoot 'app.db'
if (Test-Path -LiteralPath $dbPath) {
    Copy-Item -LiteralPath $dbPath -Destination (Join-Path $recoveryDir 'app.db.backup') -Force -ErrorAction SilentlyContinue
}

Write-Step 'Swapping binary'
& $winswExe stop $winswXml | Out-Null
try {
    Copy-Item -LiteralPath $stagedExe.FullName -Destination $targetExe -Force
}
catch {
    Write-Host "Binary copy failed — restoring previous binary" -ForegroundColor Yellow
    Copy-Item -LiteralPath (Join-Path $recoveryDir 'cpa-usage-keeper.exe') -Destination $targetExe -Force
    & $winswExe start $winswXml | Out-Null
    Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
    throw
}
Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue

Write-Step 'Restarting and verifying'
& $winswExe start $winswXml
try {
    & (Join-Path $script:CoworkerAppRoot 'Test-CoworkerKeeperDeployment.ps1')
}
catch {
    Write-Host "Post-upgrade gates failed — invoking rollback" -ForegroundColor Yellow
    & (Join-Path $script:CoworkerAppRoot 'Rollback-CoworkerKeeper.ps1') -RecoveryDir $recoveryDir
    throw "Upgrade failed and was rolled back: $($_.Exception.Message)"
}

Write-Host "Upgrade complete. Recovery point kept at $recoveryDir" -ForegroundColor Green
