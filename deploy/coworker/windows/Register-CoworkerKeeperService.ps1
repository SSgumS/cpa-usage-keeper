<#
.SYNOPSIS
    Registers the coworker keeper as a Windows service via WinSW.

.DESCRIPTION
    Writes the WinSW service XML, installs (or reinstalls) the service, and
    applies a LAN-scoped firewall rule. Idempotent: an existing service is
    stopped, updated, and restarted. The service is left STOPPED if any step
    fails — a half-registered service must never silently run a wrong config.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'CoworkerKeeper.Common.ps1')

Assert-Administrator

$exePath = Join-Path $script:CoworkerAppRoot 'cpa-usage-keeper.exe'
$winswExe = Join-Path $script:CoworkerAppRoot 'winsw.exe'
$winswXml = Join-Path $script:CoworkerAppRoot 'winsw.xml'
$envPath = Get-CoworkerEnvPath

foreach ($required in @($exePath, $winswExe, $envPath)) {
    if (-not (Test-Path -LiteralPath $required)) {
        throw "Required file missing: $required"
    }
}

Write-Step 'Writing WinSW service definition'
$logDir = Join-Path $script:CoworkerConfigRoot 'logs'
$xml = @"
<service>
  <id>$($script:CoworkerServiceName)</id>
  <name>CPA Usage Keeper Coworker</name>
  <description>Independent coworker usage keeper instance (port $($script:CoworkerPort)); read-only sync from the incumbent keeper, never a CPA collector.</description>
  <executable>$exePath</executable>
  <arguments>-env "$envPath"</arguments>
  <workingdirectory>$($script:CoworkerConfigRoot)</workingdirectory>
  <logpath>$logDir</logpath>
  <log mode="roll-by-size">
    <sizeThreshold>10240</sizeThreshold>
    <keepFiles>8</keepFiles>
  </log>
  <startmode>Automatic</startmode>
  <serviceaccount>
    <username>NT SERVICE\$($script:CoworkerServiceName)</username>
  </serviceaccount>
  <onfailure action="restart" delay="10 sec"/>
  <onfailure action="restart" delay="30 sec"/>
  <onfailure action="none" />
</service>
"@
Set-Content -LiteralPath $winswXml -Value $xml -Encoding UTF8

Write-Step 'Installing service'
$existing = Get-Service -Name $script:CoworkerServiceName -ErrorAction SilentlyContinue
if ($existing) {
    if ($existing.Status -ne 'Stopped') {
        & $winswExe stop $winswXml | Out-Null
    }
    & $winswExe uninstall $winswXml | Out-Null
}
& $winswExe install $winswXml
if ($LASTEXITCODE -ne 0) {
    throw "winsw install failed with exit code $LASTEXITCODE"
}

Write-Step 'Scoping firewall rule to the declared LAN segment'
if ([string]::IsNullOrWhiteSpace($script:CoworkerAllowedRemoteAddress)) {
    throw 'CoworkerAllowedRemoteAddress is not set in CoworkerKeeper.Common.ps1 — declare the LAN segment (e.g. 192.168.1.0/24) before registering an inbound rule. An unscoped rule is refused by design.'
}
$ruleName = "$($script:CoworkerServiceName)-TCP$($script:CoworkerPort)"
Get-NetFirewallRule -Name $ruleName -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue
New-NetFirewallRule -Name $ruleName -DisplayName 'CPA Usage Keeper Coworker' `
    -Direction Inbound -Protocol TCP -LocalPort $script:CoworkerPort `
    -RemoteAddress $script:CoworkerAllowedRemoteAddress `
    -Action Allow -Profile Private | Out-Null

Write-Step 'Starting service'
& $winswExe start $winswXml
if ($LASTEXITCODE -ne 0) {
    throw "winsw start failed with exit code $LASTEXITCODE — check $logDir"
}

$deadline = (Get-Date).AddSeconds(30)
$running = $false
while ((Get-Date) -lt $deadline) {
    Start-Sleep -Milliseconds 500
    $service = Get-Service -Name $script:CoworkerServiceName -ErrorAction SilentlyContinue
    if ($service -and $service.Status -eq 'Running') {
        $running = $true
        break
    }
}
if (-not $running) {
    throw "Service $($script:CoworkerServiceName) did not reach Running within 30s — inspect $logDir"
}
Write-Host "Service $($script:CoworkerServiceName) running." -ForegroundColor Green
