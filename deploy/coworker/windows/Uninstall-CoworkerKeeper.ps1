<#
.SYNOPSIS
    Removes the coworker keeper service; keeps configuration and data.

.DESCRIPTION
    Stops and removes only the named service and its firewall rule. The env
    file, database, logs, and backups are preserved by default so a reinstall
    keeps the sync state. -PurgeData additionally deletes the config root —
    that requires -ConfirmPurge because it is irreversible. Program files are
    always removed; the incumbent keeper is never touched.

.PARAMETER PurgeData
    Also delete the coworker config/data directory.

.PARAMETER ConfirmPurge
    Explicit acknowledgement for -PurgeData.
#>
[CmdletBinding()]
param(
    [switch] $PurgeData,
    [switch] $ConfirmPurge
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'CoworkerKeeper.Common.ps1')

Assert-Administrator

if ($PurgeData -and -not $ConfirmPurge) {
    throw '-PurgeData deletes the coworker database, logs, and backups irreversibly. Re-run with -ConfirmPurge to proceed.'
}

$winswExe = Join-Path $script:CoworkerAppRoot 'winsw.exe'
$winswXml = Join-Path $script:CoworkerAppRoot 'winsw.xml'

Write-Step 'Removing service'
if (Test-Path -LiteralPath $winswExe) {
    & $winswExe stop $winswXml | Out-Null
    & $winswExe uninstall $winswXml | Out-Null
}
else {
    $service = Get-Service -Name $script:CoworkerServiceName -ErrorAction SilentlyContinue
    if ($service) {
        Stop-Service -Name $script:CoworkerServiceName -Force -ErrorAction SilentlyContinue
        sc.exe delete $script:CoworkerServiceName | Out-Null
    }
}

Write-Step 'Removing firewall rule'
$ruleName = "$($script:CoworkerServiceName)-TCP$($script:CoworkerPort)"
Get-NetFirewallRule -Name $ruleName -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue

Write-Step 'Removing program files'
if (Test-Path -LiteralPath $script:CoworkerAppRoot) {
    Remove-Item -LiteralPath $script:CoworkerAppRoot -Recurse -Force
}

if ($PurgeData) {
    # Safety check: the config root must be the coworker root, never a
    # parent of it (e.g. a user profile or drive root).
    $resolved = (Resolve-Path -LiteralPath $script:CoworkerConfigRoot -ErrorAction SilentlyContinue).Path
    if (-not $resolved -or $resolved -ne $script:CoworkerConfigRoot) {
        throw "Refusing to purge unexpected path: $resolved"
    }
    Write-Host 'Purging coworker config and data (irreversible).' -ForegroundColor Yellow
    Remove-Item -LiteralPath $script:CoworkerConfigRoot -Recurse -Force
}
else {
    Write-Host "Configuration and data preserved at $($script:CoworkerConfigRoot)" -ForegroundColor Green
}
