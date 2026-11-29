<#
.SYNOPSIS
    Swaps the credit-manager plugin DLL inside CPA with the pinned release.

.DESCRIPTION
    Downloads the pinned credit-manager release zip and checksums.txt itself,
    verifies the zip hash automatically, extracts the DLL, backs up the
    current one beside the target, and swaps. No manual hash handling.

    CPA must be stopped BEFORE running this script and started AFTER;
    the script refuses to overwrite a DLL that is in use.

.PARAMETER CreditTargetPath
    Absolute path of the live credit-manager.dll inside the CPA plugin tree.

.PARAMETER RestoreBackup
    Restores the DLL from the adjacent backup instead of downloading a release.

.EXAMPLE
    .\Update-CreditManagerDll.ps1 -CreditTargetPath 'D:\CLIProxyAPI\plugins\windows\amd64\credit-manager.dll'
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $CreditTargetPath,
    [switch] $RestoreBackup
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'CoworkerKeeper.Common.ps1')

Assert-Administrator

$backup = "$CreditTargetPath.backup-$($script:CreditManagerVersion)"
if ($RestoreBackup) {
    if (-not (Test-Path -LiteralPath $backup -PathType Leaf)) {
        throw "Credit Manager DLL backup not found at $backup. No files were changed."
    }
    Write-Step "Restoring Credit Manager DLL from $backup"
    Copy-Item -LiteralPath $backup -Destination $CreditTargetPath -Force
    Write-Host 'Credit Manager DLL restored. Start CPA and verify pricing before running Coworker.' -ForegroundColor Green
    return
}

Write-Step "Downloading credit-manager $($script:CreditManagerVersion) release"
$zipPath = Join-Path $env:TEMP $script:CreditManagerAssetName
if (-not (Test-Path -LiteralPath $zipPath)) {
    Invoke-WebRequest -Uri "$($script:CreditManagerDownloadBase)/$($script:CreditManagerAssetName)" -OutFile $zipPath -UseBasicParsing
}

Write-Step 'Fetching release checksums and verifying zip'
$checksumsText = (Invoke-WebRequest -Uri "$($script:CreditManagerDownloadBase)/checksums.txt" -UseBasicParsing).Content
$expected = Get-ReleaseChecksumRow -ChecksumsText $checksumsText -AssetName $script:CreditManagerAssetName
Test-FileHash -Path $zipPath -ExpectedSha256 $expected -Label 'Credit Manager release zip'

Write-Step 'Extracting DLL'
$stageDir = Join-Path $env:TEMP ('cm-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $stageDir | Out-Null
try {
    Expand-Archive -LiteralPath $zipPath -DestinationPath $stageDir -Force
    $candidate = Get-ChildItem -Path $stageDir -Recurse -Filter 'credit-manager.dll' | Select-Object -First 1
    if (-not $candidate) { throw 'credit-manager.dll missing inside the release zip' }

    if (Test-Path -LiteralPath $CreditTargetPath) {
        Write-Step "Backing up current DLL to $backup"
        Copy-Item -LiteralPath $CreditTargetPath -Destination $backup -Force
    }

    Write-Step "Swapping DLL at $CreditTargetPath"
    Copy-Item -LiteralPath $candidate.FullName -Destination $CreditTargetPath -Force
}
finally {
    Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host 'Credit Manager DLL updated.' -ForegroundColor Green
Write-Host "  target: $CreditTargetPath"
Write-Host 'Next: start CPA and pass the pricing/effective gate before installing the coworker keeper.'
