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

Assert-Administrator

$winswExe = Join-Path $script:CoworkerAppRoot 'winsw.exe'
$winswXml = Join-Path $script:CoworkerAppRoot 'winsw.xml'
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
    $stagedVersion = & $stagedExe.FullName --version 2>&1 | Out-String
    Write-Host "  staged version: $($stagedVersion.Trim())"
}
catch {
    Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
    throw
}

Write-Step 'Stopping service before capturing recovery point'
# 顺序不可换：WAL 模式下复制写入中的 app.db 会得到撕裂快照。
# 先停写者再复制，备份才有崩溃一致性语义；incumbent 数据库从不参与。
& $winswExe stop $winswXml | Out-Null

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
$gatesFailed = $false
try {
    & (Join-Path $script:CoworkerAppRoot 'Test-CoworkerKeeperDeployment.ps1')
    if ($LASTEXITCODE -ne 0) { $gatesFailed = $true }
}
catch {
    $gatesFailed = $true
}
if ($gatesFailed) {
    Write-Host "Post-upgrade gates failed — invoking rollback" -ForegroundColor Yellow
    & (Join-Path $script:CoworkerAppRoot 'Rollback-CoworkerKeeper.ps1') -RecoveryDir $recoveryDir
    throw "Upgrade failed and was rolled back."
}

Write-Host "Upgrade complete. Recovery point kept at $recoveryDir" -ForegroundColor Green
