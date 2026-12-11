<#
.SYNOPSIS
    Runs the coworker keeper deployment gates.

.DESCRIPTION
    Non-mutating verification: service identity proven from SCM, listener owned
    by the actual keeper binary (not any process squatting the port), bounded
    health/readiness waits, exact version match, health of BOTH keepers, the
    credit-manager effective-pricing contract, honest sync state, and firewall
    coverage computed by the same probe Register uses. Exits nonzero when any
    gate fails.

.PARAMETER ExpectedVersion
    Version string the binary must report exactly. Defaults to the pin in
    CoworkerKeeper.Common.ps1; Upgrade passes the staged version explicitly so
    a genuine version jump is not mistaken for a pin mismatch.
#>
[CmdletBinding()]
param(
    [string] $ExpectedVersion,
    [string] $ParserPath
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'CoworkerKeeper.Common.ps1')

Assert-Pwsh7

if (-not $ExpectedVersion) {
    $ExpectedVersion = $script:KeeperVersion
}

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

Write-Host "Coworker keeper deployment gates (port $($script:CoworkerPort))" -ForegroundColor Cyan

Gate 'service exists, running, identity proven from SCM' {
    # Exit-code probe: an unreadable service is not an absent one, and this
    # gate failing triggers a rollback of a possibly healthy deployment.
    if ((Test-CoworkerServicePresence) -ne 'Present') { throw 'service not installed (or state indeterminate)' }
    $service = Get-Service -Name $script:CoworkerServiceName -ErrorAction Stop
    if ($service.Status -ne 'Running') { throw "status is $($service.Status)" }
    $serviceWmi = Get-CimInstance -ClassName Win32_Service -Filter "Name='$($script:CoworkerServiceName)'" -ErrorAction SilentlyContinue
    if (-not $serviceWmi) { throw 'SCM reports the service missing — identity unverifiable' }
    if (-not $serviceWmi.StartName) { throw 'SCM returned no account name — identity unverifiable' }
    if ($serviceWmi.StartName -ne $script:CoworkerServiceIdentity) {
        throw "service runs as '$($serviceWmi.StartName)', expected '$($script:CoworkerServiceIdentity)'"
    }
}

Gate "port $($script:CoworkerPort) listener owned by keeper binary" {
    $listener = Get-NetTCPConnection -LocalPort $script:CoworkerPort -State Listen -ErrorAction SilentlyContinue
    if (-not $listener) { throw 'no listener' }
    $ownerPid = $listener[0].OwningProcess
    $ownerProc = Get-CimInstance -ClassName Win32_Process -Filter "ProcessId=$ownerPid" -ErrorAction SilentlyContinue
    if (-not $ownerProc -or -not $ownerProc.ExecutablePath) { throw "listener owner PID $ownerPid has no readable executable path — cannot prove it is the keeper" }
    $expectedExe = (Join-Path $script:CoworkerAppRoot 'cpa-usage-keeper.exe')
    if ($ownerProc.ExecutablePath -ne $expectedExe) {
        throw "port is owned by '$($ownerProc.ExecutablePath)' (PID $ownerPid), not the coworker keeper at '$expectedExe' — a foreign process is squatting the port"
    }
}

Gate 'binary reports exact expected version' {
    $exe = Join-Path $script:CoworkerAppRoot 'cpa-usage-keeper.exe'
    if (-not (Test-Path -LiteralPath $exe)) { throw 'binary missing' }
    $output = (& $exe --version 2>&1 | Out-String).Trim()
    if ($output -cne $ExpectedVersion) { throw "version is '$output', expected exactly '$ExpectedVersion'" }
}

Gate 'coworker health endpoint answers 200' {
    Wait-HealthyEndpoint -Url (Get-CoworkerHealthUrls -ParserPath $ParserPath).Health -Label 'coworker keeper' -TimeoutSeconds 30
}

Gate 'coworker readiness endpoint answers 200' {
    Wait-HealthyEndpoint -Url (Get-CoworkerHealthUrls -ParserPath $ParserPath).Readyz -Label 'coworker keeper readiness' -TimeoutSeconds 30
}

Gate 'incumbent keeper health endpoint answers 200' {
    # The incumbent's own .env may carry APP_BASE_PATH — derive its health URL
    # from that config rather than assuming a root-level endpoint.
    $incumbentEnv = Join-Path $script:IncumbentAppRoot '.env'
    Assert-HealthyEndpoint -Url (Get-KeeperHealthUrl -EnvFilePath $incumbentEnv -Port 8318 -ParserPath $ParserPath) -Label 'incumbent keeper'
}

Gate 'credit-manager pricing/effective contract live' {
    $env = Read-CoworkerEnv -ParserPath $ParserPath
    $baseUrl = $env['CREDIT_MANAGER_BASE_URL']
    $adminKey = $env['CREDIT_MANAGER_ADMIN_KEY']
    if (-not $baseUrl -or -not $adminKey) { throw 'env missing CREDIT_MANAGER_BASE_URL or CREDIT_MANAGER_ADMIN_KEY' }
    $body = '{"items":[]}'
    # Redirects are refused: a 307/308 whose target echoes a sha256 revision
    # proves nothing about THIS endpoint — same class as the /readyz redirect.
    # The request sits behind a sanitized boundary exactly like the standalone
    # gate: a server can reflect the bearer token into its HTTP reason phrase,
    # and Invoke-WebRequest's exception message carries that phrase verbatim.
    try {
        $response = Invoke-WebRequest -Uri "$baseUrl/v0/management/credit-manager/pricing/effective" `
            -Method Post -Body $body -ContentType 'application/json' `
            -Headers @{ Authorization = "Bearer $adminKey" } -UseBasicParsing -TimeoutSec 15 -MaximumRedirection 0
    }
    catch {
        $httpResponse = $_.Exception.Response
        if ($httpResponse) {
            throw "HTTP $([int] $httpResponse.StatusCode) from pricing/effective. Check CPA and the management key."
        }
        throw 'Could not POST to pricing/effective. Check that CPA is reachable and is not redirecting the request.'
    }
    if ($response.StatusCode -ne 200) { throw "status $($response.StatusCode)" }
    # Parse behind a sanitized boundary: ConvertFrom-Json echoes the malformed
    # fragment in its error, and a crafted response body could put credential-
    # shaped text there. The error must name the failure, not the payload.
    try {
        $parsed = $response.Content | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        throw 'response body is not valid JSON for the pricing/effective contract'
    }
    if (-not $parsed.revision -or -not $parsed.revision.StartsWith('sha256:')) {
        throw 'response missing sha256: revision — wrong or outdated credit-manager'
    }
}

Gate 'service identity has inherited read ACE on incumbent database directory' {
    # Opening the db as the elevated operator proves nothing: Administrators
    # have full control regardless. What must be verified is the ACE itself.
    $env = Read-CoworkerEnv -ParserPath $ParserPath
    $mainDb = $env['MAIN_SQLITE_PATH']
    if (-not $mainDb) { throw 'env missing MAIN_SQLITE_PATH' }
    if (-not (Test-Path -LiteralPath $mainDb -PathType Leaf)) { throw "incumbent db missing at $mainDb" }
    # Per-service virtual account SIDs are derived from the service name, not
    # constant — resolve through the account object instead.
    $ntAccount = New-Object System.Security.Principal.NTAccount($script:CoworkerServiceIdentity)
    try {
        $serviceSid = $ntAccount.Translate([System.Security.Principal.SecurityIdentifier]).Value
    }
    catch {
        throw "cannot resolve SID for $($script:CoworkerServiceIdentity) — the service account must exist after registration"
    }
    # LiteralPath alone already returns the parent; -Parent is not valid in
    # the LiteralPath parameter set (throws ParameterBindingException on pwsh 7).
    $dbDir = Split-Path -LiteralPath $mainDb
    $acl = Get-Acl -LiteralPath $dbDir
    $inheritedRead = $false
    foreach ($ace in $acl.Access) {
        if ($ace.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value -ne $serviceSid) { continue }
        if ($ace.AccessControlType -ne 'Allow') { continue }
        if (($ace.FileSystemRights -band [System.Security.AccessControl.FileSystemRights]::Read) -ne [System.Security.AccessControl.FileSystemRights]::Read) { continue }
        # Must propagate to files in the directory or recreated -wal/-shm lose coverage.
        if (($ace.InheritanceFlags -band [System.Security.AccessControl.InheritanceFlags]::ObjectInherit) -ne [System.Security.AccessControl.InheritanceFlags]::ObjectInherit) { continue }
        $inheritedRead = $true
        break
    }
    if (-not $inheritedRead) {
        throw "no inherited Read ACE for $($script:CoworkerServiceIdentity) on $dbDir — the service cannot sync; rerun Install or add the ACE manually"
    }
}

# Sync state is not a pass/fail gate — nothing here can prove lane freshness
# without credentials, so it reports informationally and is intentionally
# outside the Gate wrapper (which would print a meaningless PASS).
Write-Host '  INFO  sync state' -ForegroundColor DarkYellow
$dbPath = Join-Path $script:CoworkerConfigRoot 'app.db'
if (Test-Path -LiteralPath $dbPath -PathType Leaf) {
    Write-Host '    coworker db exists — lane freshness is verified in the browser checklist' -ForegroundColor DarkYellow
}
else {
    Write-Host '    coworker db not yet created — first sync pending; verify lanes in the browser checklist' -ForegroundColor DarkYellow
}

Gate 'firewall coverage matches declared scope' {
    if (-not (Test-CoworkerPortCovered)) {
        throw "port $($script:CoworkerPort) is not reachable under the declared scope '$($script:CoworkerAllowedRemoteAddress)' — no effective allow rule covers it (or a block rule overrides one). Re-run Register-CoworkerKeeperService.ps1."
    }
}

if ($failures.Count -gt 0) {
    Write-Host "`n$($failures.Count) gate(s) failed." -ForegroundColor Red
    exit 1
}
Write-Host "`nAll gates passed." -ForegroundColor Green
# Explicit success exit: callers judge by $LASTEXITCODE, which otherwise
# depends on whichever native command happened to run last inside a gate.
exit 0
