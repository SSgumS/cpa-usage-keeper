<#
.SYNOPSIS
    Runs the coworker keeper deployment gates.

.DESCRIPTION
    Non-mutating verification: service identity and quoted WinSW PathName
    proven from SCM, failure actions restart/restart/none, listener owned by
    the actual keeper binary (not any process squatting the port), bounded
    health/readiness waits, exact version match, health of BOTH keepers, the
    credit-manager effective-pricing contract, ACL ledger consistency, honest
    sync state, firewall coverage computed by the same probe Register uses,
    and the coworker's own firewall rule present, Domain and Private only and in
    scope (other rules and an uncovered port only warn). Exits
    nonzero when any gate fails.

.PARAMETER PricingModel
    Optional model name for the pricing gate. Without it the gate proves the
    pricing/effective capability only (revision envelope, empty items).

.PARAMETER ExpectedVersion
    Version string the binary must report exactly. Defaults to the pin in
    CoworkerKeeper.Common.ps1; Upgrade passes the staged version explicitly so
    a genuine version jump is not mistaken for a pin mismatch.

.PARAMETER UpgradeStartedUtc
    Passed by Upgrade after the swap, with the time just before the new binary was started.
    Health and readiness then wait 180 seconds, the checks the new binary cannot influence
    (Main health, pricing, database read access, ACL ledger) only warn, and every table the
    keeper copies from Main must be copied again after this time.
#>
[CmdletBinding()]
param(
    [string] $ExpectedVersion,
    # Optional: also prove this model gets a well-formed pricing answer
    # (explicit free passes; denied/disabled/unpriced and bootstrap
    # allowed-zero pass with a warning; malformed answers fail).
    [ValidatePattern('\A[a-zA-Z0-9][a-zA-Z0-9_.:/@+-]{0,255}\z')]
    [string] $PricingModel,
    [string] $ParserPath,
    # Install runs these gates before Register -Commit sets the SCM failure
    # actions; Commit verifies them itself, so the gate here would only fail.
    [switch] $BeforeCommit,
    [datetime] $UpgradeStartedUtc
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'CoworkerKeeper.Common.ps1')

Assert-Pwsh7
Assert-CoworkerLocationsResolved

if (-not $ExpectedVersion) {
    $ExpectedVersion = $script:KeeperVersion
}

$upgrading = $PSBoundParameters.ContainsKey('UpgradeStartedUtc')

$failures = @()
function Gate {
    # -Outside marks a check of something the new binary cannot influence: after an upgrade swap,
    # undoing the upgrade would not repair it.
    param([string] $Name, [scriptblock] $Check, [switch] $Outside)
    $script:gateWarning = $null
    try {
        & $Check
        if ($script:gateWarning) {
            Write-Host "  WARN  $Name — $($script:gateWarning)" -ForegroundColor Yellow
        }
        else {
            Write-Host "  PASS  $Name" -ForegroundColor Green
        }
    }
    catch {
        if ($Outside -and $upgrading) {
            Write-Host "  WARN  $Name — $($_.Exception.Message)" -ForegroundColor Yellow
        }
        else {
            Write-Host "  FAIL  $Name — $($_.Exception.Message)" -ForegroundColor Red
            $script:failures += $Name
        }
    }
}

function Wait-CoworkerEndpoint {
    param([string] $Url, [string] $Label)
    # A newly swapped binary may migrate its database before it answers.
    if ($upgrading) {
        $slowStartSeconds = 180
        Wait-HealthyEndpoint -Url $Url -Label $Label -TimeoutSeconds $slowStartSeconds
    }
    else {
        Wait-HealthyEndpoint -Url $Url -Label $Label -TimeoutSeconds 30
    }
}

Write-Host "Coworker keeper deployment gates (port $($script:CoworkerPort))" -ForegroundColor Cyan

Gate 'service exists, running, identity proven from SCM' {
    # Exit-code probe: an unreadable service is not an absent one, and this
    # gate failing triggers a rollback of a possibly healthy deployment.
    if ((Test-CoworkerServicePresence) -ne 'Present') { throw 'service not installed (or state indeterminate)' }
    $service = Get-Service -Name $script:CoworkerServiceName -ErrorAction Stop
    if ($service.Status -ne 'Running') { throw "status is $($service.Status)" }
    # PathName must be the quoted WinSW path: an unquoted path under
    # 'Program Files' lets SCM launch a planted 'C:\Program.exe' instead.
    $winswExe = Join-Path $script:CoworkerAppRoot 'winsw.exe'
    Assert-CoworkerRegisteredService -ExpectedPathName "`"$winswExe`"" | Out-Null
}

if ($BeforeCommit) {
    Write-Host '  INFO  SCM failure actions are configured and verified by Register -Commit' -ForegroundColor DarkYellow
}
else {
    # Advisory: a recovery-action mismatch warns and never fails the gates, so a healthy install is not undone.
    $actionsProblem = $null
    try {
        $shape = Test-CoworkerScFailureShape -Parsed (Get-CoworkerServiceFailureActions) -ResetSeconds 86400 -RestartDelaysMs @(10000, 30000)
        if (-not $shape.Ok) { $actionsProblem = $shape.Failure }
    }
    catch {
        $actionsProblem = $_.Exception.Message
    }
    if ($actionsProblem) {
        Write-Host "WARN  SCM failure actions not confirmed: $actionsProblem — re-run Register-CoworkerKeeperService.ps1 -Commit" -ForegroundColor Yellow
    }
    else {
        Write-Host '  PASS  SCM failure actions are restart 10s, restart 30s, then none' -ForegroundColor Green
    }
}

# Health and readiness go first: a keeper that is still starting has no listener yet.
Gate 'coworker health endpoint answers 200' {
    Wait-CoworkerEndpoint -Url (Get-CoworkerHealthUrls -ParserPath $ParserPath).Health -Label 'coworker keeper'
}

Gate 'coworker readiness endpoint answers 200' {
    Wait-CoworkerEndpoint -Url (Get-CoworkerHealthUrls -ParserPath $ParserPath).Readyz -Label 'coworker keeper readiness'
}

Gate "port $($script:CoworkerPort) listener owned by keeper binary" {
    $listener = Get-NetTCPConnection -LocalPort $script:CoworkerPort -State Listen -ErrorAction SilentlyContinue
    if (-not $listener) { throw 'no listener' }
    $ownerPid = $listener[0].OwningProcess
    $ownerProc = Get-CimInstance -ClassName Win32_Process -Filter "ProcessId=$ownerPid" -ErrorAction SilentlyContinue
    if (-not $ownerProc -or -not $ownerProc.ExecutablePath) { throw "listener owner PID $ownerPid has no readable executable path — cannot prove it is the keeper" }
    $expectedExe = (Join-Path $script:CoworkerAppRoot 'cpa-usage-keeper.exe')
    if (-not (Test-CoworkerListenerIsKeeper -ExecutablePath $ownerProc.ExecutablePath -ExpectedExecutable $expectedExe)) {
        throw "port is owned by '$($ownerProc.ExecutablePath)' (PID $ownerPid), not the coworker keeper at '$expectedExe' — a foreign process is squatting the port"
    }
}

Gate 'binary reports exact expected version' {
    $exe = Join-Path $script:CoworkerAppRoot 'cpa-usage-keeper.exe'
    if (-not (Test-Path -LiteralPath $exe)) { throw 'binary missing' }
    $output = (& $exe --version 2>&1 | Out-String).Trim()
    if ($output -cne $ExpectedVersion) { throw "version is '$output', expected exactly '$ExpectedVersion'" }
}

Gate 'incumbent keeper health endpoint answers 200' -Outside {
    # The incumbent's own .env may carry APP_BASE_PATH — derive its health URL
    # from that config rather than assuming a root-level endpoint.
    # The port comes from the incumbent's validated APP_PORT, as Install's preflight reads it.
    $incumbentEnv = Join-Path $script:IncumbentAppRoot '.env'
    $incumbentEntries = Read-DotenvEntries -EnvFilePath $incumbentEnv -ParserPath $ParserPath
    Assert-DotenvNoCaseCollisions -Parsed ([pscustomobject]@{ Entries = $incumbentEntries }) -Source $incumbentEnv
    $incumbentPort = Get-CoworkerIncumbentAppPort -Entries $incumbentEntries
    Assert-HealthyEndpoint -Url (Get-KeeperHealthUrl -EnvFilePath $incumbentEnv -Port $incumbentPort -ParserPath $ParserPath) -Label 'incumbent keeper'
}

Gate 'deployed WinSW definition has autoRefresh=false' {
    Assert-CoworkerWinSwAutoRefreshDisabled -XmlPath (Join-Path $script:CoworkerAppRoot 'winsw.xml')
}

Gate 'credit-manager pricing/effective contract live' -Outside {
    $env = Read-CoworkerEnv -ParserPath $ParserPath
    $baseUrl = $env['CREDIT_MANAGER_BASE_URL']
    $adminKey = $env['CREDIT_MANAGER_ADMIN_KEY']
    if (-not $baseUrl -or -not $adminKey) { throw 'env missing CREDIT_MANAGER_BASE_URL or CREDIT_MANAGER_ADMIN_KEY' }
    # The shared helper refuses redirects and sanitizes every failure: a server
    # can reflect the bearer token into its HTTP reason phrase.
    $model = if ($PricingModel) { $PricingModel } else { $null }
    $parsed = Invoke-CreditManagerPricingRequest -BaseUrl $baseUrl -BearerToken $adminKey -Model $model -TimeoutSec 15
    $verdict = Test-CreditManagerEffectivePricing -Response $parsed -Model $model
    if (-not $verdict.Ok) { throw $verdict.Failure }
    foreach ($warning in $verdict.Warnings) {
        Write-Host "  WARN  $warning" -ForegroundColor Yellow
    }
}

Gate 'service identity has inherited read ACE on incumbent database directory' -Outside {
    # Opening the db as the elevated operator proves nothing: Administrators
    # have full control regardless. What must be verified is the ACE itself.
    $env = Read-CoworkerEnv -ParserPath $ParserPath
    $mainDb = $env['MAIN_SQLITE_PATH']
    if (-not $mainDb) { throw 'env missing MAIN_SQLITE_PATH' }
    $mainDb = Get-CoworkerPhysicalPath $mainDb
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
        # NoPropagateInherit: direct child files only, never subfolders or their contents.
        if (($ace.PropagationFlags -band [System.Security.AccessControl.PropagationFlags]::NoPropagateInherit) -ne [System.Security.AccessControl.PropagationFlags]::NoPropagateInherit) { continue }
        $inheritedRead = $true
        break
    }
    if (-not $inheritedRead) {
        throw "no inherited Read ACE for $($script:CoworkerServiceIdentity) on $dbDir — the service cannot sync; rerun Install or add the ACE manually"
    }
}

Gate 'service identity can read every existing incumbent database file' -Outside {
    # The directory ACE is necessary but not sufficient: each DB, -wal and -shm
    # that exists must itself grant read, explicitly or inherited.
    $env = Read-CoworkerEnv -ParserPath $ParserPath
    $mainDb = $env['MAIN_SQLITE_PATH']
    if (-not $mainDb) { throw 'env missing MAIN_SQLITE_PATH' }
    $mainDb = Get-CoworkerPhysicalPath $mainDb
    $serviceSid = (New-Object System.Security.Principal.NTAccount($script:CoworkerServiceIdentity)).Translate([System.Security.Principal.SecurityIdentifier]).Value
    $existing = @($mainDb, "$mainDb-wal", "$mainDb-shm") | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf }
    foreach ($dbFile in $existing) {
        if (-not (Test-CoworkerFileReadGranted -Path $dbFile -Sid $serviceSid)) {
            throw "$dbFile does not grant read to $($script:CoworkerServiceIdentity) — the service cannot sync from it."
        }
    }
}

Gate 'ACL ledger consistent with the live incumbent directory ACE' -Outside {
    # No ledger entry means the grant predated the install (install was a
    # no-op) and uninstall leaves it alone. Every recorded entry must still
    # match the live DACL exactly, or uninstall could not revert it.
    $ledger = Read-CoworkerAclLedger
    foreach ($entry in @($ledger.Entries)) {
        $entryPath = [string]$entry.Path
        if (-not $entryPath -or -not $entry.Sid) { throw "ledger $($ledger.Path) has an entry without Path or Sid" }
        if (-not (Test-Path -LiteralPath $entryPath -PathType Container)) { throw "ledger entry path $entryPath no longer exists" }
        $live = Get-CoworkerSidAclState -Path $entryPath -Sid ([string]$entry.Sid)
        $decision = Get-CoworkerAclLedgerDecision -Entry $entry -LiveAces $live
        if ($decision -notin @('Remove', 'Restore')) {
            throw "ledger entry for $entryPath no longer matches the live ACE (decision: $decision) — reconcile the DACL or the ledger manually"
        }
    }
}

# After an upgrade the keeper's own admin status proves the mirror: it is the only place that
# reports each copied table. Nothing from the .env, the session or a response body is printed.
if ($upgrading) {
    Gate 'mirror copies every table from the main keeper' {
        $env = Read-CoworkerEnv -ParserPath $ParserPath
        $password = ''
        foreach ($key in $env.Keys) {
            if ([string]::Equals([string]$key, 'LOGIN_PASSWORD', [System.StringComparison]::OrdinalIgnoreCase)) { $password = ([string]$env[$key]).Trim() }
        }
        $apiRoot = "http://127.0.0.1:$($script:CoworkerPort)$((Get-CoworkerHealthUrls -ParserPath $ParserPath).Base)/api/v1"
        try {
            # The keeper refuses a POST without the request-intent header. Bytes keep a non-ASCII password UTF-8.
            Invoke-WebRequest -Uri "$apiRoot/auth/login" -Method Post -ContentType 'application/json; charset=utf-8' `
                -Headers @{ 'X-CPA-Usage-Keeper-Request' = 'fetch' } -Body ([Text.Encoding]::UTF8.GetBytes((@{ password = $password } | ConvertTo-Json -Compress))) `
                -SessionVariable session -UseBasicParsing -TimeoutSec 15 -MaximumRedirection 0 | Out-Null
        }
        catch {
            throw 'the keeper refused the admin login with the installed LOGIN_PASSWORD'
        }
        $startedUtc = $UpgradeStartedUtc.ToUniversalTime()
        # Table name to the sync attempts during which it was seen failed.
        $failedAttempts = @{}
        $answered = $false
        $notCopied = @()
        $waitFrom = Get-Date
        $deadline = $waitFrom.AddSeconds(180)
        # The keeper waits after each round ends, so slow rounds can need longer to confirm a failure.
        $confirmDeadline = $waitFrom.AddSeconds(600)
        while ($true) {
            $sync = $null
            try {
                $status = Invoke-RestMethod -Uri "$apiRoot/status" -WebSession $session -TimeoutSec 15 -MaximumRedirection 0
                $answered = $true
                $sync = $status.coworker_sync
            }
            catch { $status = $null }
            if ($status -and -not $sync) { throw 'the admin status has no coworker_sync section' }
            if ($sync) {
                $tables = @($sync.tables)
                $copied = 0
                $notCopied = @()
                foreach ($table in $tables) {
                    if ($table.state -ceq 'fresh' -and $table.last_success_at -and ([datetime]$table.last_success_at).ToUniversalTime() -gt $startedUtc) {
                        $copied++
                        $failedAttempts.Remove($table.name)
                        continue
                    }
                    $errorText = if ($table.error_class) { ": $($table.error_class)" } else { '' }
                    $notCopied += "$($table.name) ($($table.state)$errorText)"
                    if ($table.state -ceq 'failed' -and $table.error_class -cnotin @('source_unavailable', 'source_io', 'staging')) {
                        if (-not $failedAttempts.ContainsKey($table.name)) { $failedAttempts[$table.name] = [System.Collections.Generic.HashSet[string]]::new() }
                        $null = $failedAttempts[$table.name].Add(('{0:o}' -f $sync.last_attempt_at))
                        # A round sets its attempt time before it reaches the table, so the next attempt can
                        # still show the previous round's result. Three attempts prove two failed rounds.
                        if ($failedAttempts[$table.name].Count -ge 3) {
                            throw "table $($table.name) failed to copy in two sync rounds: $($table.error_class)"
                        }
                    }
                    else {
                        $failedAttempts.Remove($table.name)
                    }
                }
                if ($tables.Count -gt 0 -and $copied -eq $tables.Count) { return }
            }
            $now = Get-Date
            if ($now -ge $confirmDeadline -or ($now -ge $deadline -and $failedAttempts.Count -eq 0)) { break }
            Start-Sleep -Seconds 5
        }
        if (-not $answered) { throw 'the admin status never answered, so no coworker_sync section was read' }
        $waited = [int]((Get-Date) - $waitFrom).TotalSeconds
        $names = if ($notCopied.Count -gt 0) { $notCopied -join ', ' } else { 'no table was reported' }
        $script:gateWarning = "not copied within $waited s: $names; check that the main keeper is running, then the sync status in the browser"
    }
}

# Outside an upgrade, sync state is not a pass/fail gate: a first copy can take long, so it
# reports informationally, outside the Gate wrapper (which would print a meaningless PASS).
Write-Host '  INFO  sync state' -ForegroundColor DarkYellow
$dbPath = Join-Path $script:CoworkerConfigRoot 'app.db'
if (Test-Path -LiteralPath $dbPath -PathType Leaf) {
    Write-Host '    coworker db exists — lane freshness is verified in the browser checklist' -ForegroundColor DarkYellow
}
else {
    Write-Host '    coworker db not yet created — first sync pending; verify lanes in the browser checklist' -ForegroundColor DarkYellow
}

# Coverage is advisory: a Public network or a block rule can leave the port unreachable without
# the keeper being broken, so it warns rather than failing the gates.
if (Test-CoworkerPortCovered) {
    Write-Host '  PASS  firewall coverage matches declared scope' -ForegroundColor Green
}
else {
    Write-Host "WARN  port $($script:CoworkerPort) is not reachable under the declared scope '$($script:CoworkerAllowedRemoteAddress)'. Windows blocks coworkers on a Public network: set that network to Private, or check for a block rule." -ForegroundColor Yellow
}

Gate 'the coworker firewall rule is present, enabled, Domain and Private only, and scoped to the declared scope' {
    $ownRuleName = "$($script:CoworkerServiceName)-TCP$($script:CoworkerPort)"
    $ownRule = Get-NetFirewallRule -Name $ownRuleName -ErrorAction SilentlyContinue
    if (-not $ownRule) {
        throw "firewall rule $ownRuleName is missing. Re-run Register-CoworkerKeeperService.ps1."
    }
    # Without a saved scope nothing says which addresses the operator wants, so a rule of this
    # install is accepted as it is, even when narrowed by hand.
    if ($null -eq (Read-CoworkerProtectedNetworkScope) -and (Test-CoworkerFirewallRuleIdentity -Rule $ownRule -Port $script:CoworkerPort)) {
        if (-not (Test-CoworkerOwnedFirewallRuleCorrect -Rule $ownRule)) {
            $script:gateWarning = "no network scope is saved, so firewall rule $ownRuleName was left as it is; it differs from the default rule"
        }
        return
    }
    if (-not (Test-CoworkerOwnedFirewallRuleCorrect -Rule $ownRule)) {
        throw "firewall rule $ownRuleName is not an enabled Domain and Private allow for TCP $($script:CoworkerPort) scoped to '$($script:CoworkerAllowedRemoteAddress)'. Re-run Register-CoworkerKeeperService.ps1."
    }
}

# Other rules are the operator's business: reported, never a failed gate.
$foreignNotice = Get-CoworkerForeignExposureNotice
if ($foreignNotice) { Write-Host "WARN  $foreignNotice" -ForegroundColor Yellow }

if ($failures.Count -gt 0) {
    Write-Host "`n$($failures.Count) gate(s) failed." -ForegroundColor Red
    exit 1
}
Write-Host "`nAll gates passed." -ForegroundColor Green
# Explicit success exit: callers judge by $LASTEXITCODE, which otherwise
# depends on whichever native command happened to run last inside a gate.
exit 0
