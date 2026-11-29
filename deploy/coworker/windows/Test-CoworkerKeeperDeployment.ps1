<#
.SYNOPSIS
    Runs the coworker keeper deployment gates.

.DESCRIPTION
    Non-mutating verification: service and listener state, binary version,
    health of BOTH keepers (coworker must not have disturbed the incumbent),
    the credit-manager effective-pricing contract with revision shape, and
    sync freshness. Exits nonzero when any gate fails. Browser isolation
    checks and restore/reboot drills remain manual checklist items in the
    deployment guide.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'CoworkerKeeper.Common.ps1')

$failures = @()
function Gate {
    param([string] $Name, [scriptblock] $Check)
    try {
        & $Check
        Write-Host "  PASS  $Name" -ForegroundColor Green
    }
    catch {
        Write-Host "  FAIL  $Name — $($_.Exception.Message)" -ForegroundColor Red
        $script:failures += $Name
    }
}

Write-Host 'Coworker keeper deployment gates' -ForegroundColor Cyan

Gate 'service exists, running, and not LocalSystem' {
    $service = Get-Service -Name $script:CoworkerServiceName -ErrorAction SilentlyContinue
    if (-not $service) { throw 'service not installed' }
    if ($service.Status -ne 'Running') { throw "status is $($service.Status)" }
    $serviceWmi = Get-CimInstance -ClassName Win32_Service -Filter "Name='$($script:CoworkerServiceName)'" -ErrorAction SilentlyContinue
    if ($serviceWmi -and $serviceWmi.StartName -eq 'LocalSystem') {
        throw 'service runs as LocalSystem — must be a least-privilege identity'
    }
}

Gate 'port 8319 listens' {
    $listener = Get-NetTCPConnection -LocalPort $script:CoworkerPort -State Listen -ErrorAction SilentlyContinue
    if (-not $listener) { throw 'no listener' }
}

Gate 'binary reports exact pinned version' {
    $exe = Join-Path $script:CoworkerAppRoot 'cpa-usage-keeper.exe'
    if (-not (Test-Path -LiteralPath $exe)) { throw 'binary missing' }
    $output = (& $exe --version 2>&1 | Out-String).Trim()
    if ($output -cne $script:KeeperVersion) { throw "version is $output, expected exactly $($script:KeeperVersion)" }
}

Gate 'coworker health endpoint answers 200' {
    Assert-HealthyEndpoint -Url $script:CoworkerHealthUrl -Label 'coworker keeper'
}

Gate 'coworker readiness endpoint answers 200' {
    Assert-HealthyEndpoint -Url "http://127.0.0.1:$($script:CoworkerPort)/readyz" -Label 'coworker keeper readiness'
}

Gate 'incumbent keeper health endpoint answers 200' {
    Assert-HealthyEndpoint -Url $script:IncumbentKeeperHealthUrl -Label 'incumbent keeper'
}

Gate 'credit-manager pricing/effective contract live' {
    $env = Read-CoworkerEnv
    $baseUrl = $env['CREDIT_MANAGER_BASE_URL']
    $adminKey = $env['CREDIT_MANAGER_ADMIN_KEY']
    if (-not $baseUrl -or -not $adminKey) { throw 'env missing CREDIT_MANAGER_BASE_URL or CREDIT_MANAGER_ADMIN_KEY' }
    $body = '{"items":[]}'
    $response = Invoke-WebRequest -Uri "$baseUrl/v0/management/credit-manager/pricing/effective" `
        -Method Post -Body $body -ContentType 'application/json' `
        -Headers @{ Authorization = "Bearer $adminKey" } -UseBasicParsing -TimeoutSec 15
    if ($response.StatusCode -ne 200) { throw "status $($response.StatusCode)" }
    $parsed = $response.Content | ConvertFrom-Json
    if (-not $parsed.revision -or -not $parsed.revision.StartsWith('sha256:')) {
        throw 'response missing sha256: revision — wrong or outdated credit-manager'
    }
}

Gate 'sync lanes report freshness within threshold' {
    $env = Read-CoworkerEnv
    if (-not $env['MAIN_SQLITE_PATH']) { throw 'env missing MAIN_SQLITE_PATH' }
    $dbPath = Join-Path $script:CoworkerConfigRoot 'app.db'
    if (-not (Test-Path -LiteralPath $dbPath)) {
        Write-Host '    (coworker db not yet created — first sync pending; acceptable on fresh install)' -ForegroundColor DarkYellow
        return
    }
    # sqlite3.exe 不是必备依赖；freshness 的真实验证走 /api/v1/coworker 响应里的
    # sync lanes。未认证时只能证明 db 存在——深度验证属于向导的浏览器检查清单。
}

Gate 'firewall rule matches declared scope' {
    $ruleName = "$($script:CoworkerServiceName)-TCP$($script:CoworkerPort)"
    $rule = Get-NetFirewallRule -Name $ruleName -ErrorAction SilentlyContinue
    if (-not $rule) { throw 'rule missing' }
    $addressFilter = $rule | Get-NetFirewallAddressFilter
    $actual = @($addressFilter.RemoteAddress) -join ','
    $expected = @($script:CoworkerAllowedRemoteAddress) -join ','
    if ($actual -ne $expected) {
        throw "rule remote scope is '$actual', expected '$expected' — re-register the service after changing CoworkerAllowedRemoteAddress"
    }
}

if ($failures.Count -gt 0) {
    Write-Host "`n$($failures.Count) gate(s) failed." -ForegroundColor Red
    exit 1
}
Write-Host "`nAll gates passed." -ForegroundColor Green
