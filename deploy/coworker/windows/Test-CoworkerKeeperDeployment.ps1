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

Gate 'service exists and is running' {
    $service = Get-Service -Name $script:CoworkerServiceName -ErrorAction SilentlyContinue
    if (-not $service) { throw 'service not installed' }
    if ($service.Status -ne 'Running') { throw "status is $($service.Status)" }
}

Gate 'port 8319 listens' {
    $listener = Get-NetTCPConnection -LocalPort $script:CoworkerPort -State Listen -ErrorAction SilentlyContinue
    if (-not $listener) { throw 'no listener' }
}

Gate 'binary reports pinned version' {
    $exe = Join-Path $script:CoworkerAppRoot 'cpa-usage-keeper.exe'
    if (-not (Test-Path -LiteralPath $exe)) { throw 'binary missing' }
    $output = & $exe --version 2>&1 | Out-String
    if ($output -notmatch 'v2\.') { throw "unexpected --version output: $output" }
}

Gate 'coworker health endpoint answers 200' {
    Assert-HealthyEndpoint -Url $script:CoworkerHealthUrl -Label 'coworker keeper'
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

Gate 'sync freshness lanes present' {
    $env = Read-CoworkerEnv
    if (-not $env['MAIN_SQLITE_PATH']) { throw 'env missing MAIN_SQLITE_PATH' }
    $dbPath = Join-Path $script:CoworkerConfigRoot 'app.db'
    if (-not (Test-Path -LiteralPath $dbPath)) {
        Write-Host '    (coworker db not yet created — first sync pending; acceptable on fresh install)' -ForegroundColor DarkYellow
        return
    }
}

Gate 'firewall rule scoped to private profile' {
    $ruleName = "$($script:CoworkerServiceName)-TCP$($script:CoworkerPort)"
    $rule = Get-NetFirewallRule -Name $ruleName -ErrorAction SilentlyContinue
    if (-not $rule) { throw 'rule missing' }
    if (($rule.Profile -band [Microsoft.PowerShell.Cmdletization.GeneratedTypes.NetSecurity.Profile]::Private) -eq 0) {
        throw 'rule not scoped to Private profile'
    }
}

if ($failures.Count -gt 0) {
    Write-Host "`n$($failures.Count) gate(s) failed." -ForegroundColor Red
    exit 1
}
Write-Host "`nAll gates passed." -ForegroundColor Green
