<#
.SYNOPSIS
    Synthetic-fixture tests for Credit Manager release resolution and the shared
    pricing/effective capability validator. No real service, network, or
    filesystem mutation outside the temp directory: HTTP cases run against a
    loopback listener inside this process.

.EXAMPLE
    pwsh -NoProfile -File deploy/coworker/windows/tests/Test-CreditManagerCompatibility.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$windowsDir = Split-Path -Parent $PSScriptRoot
. (Join-Path $windowsDir 'CoworkerKeeper.Common.ps1')
. (Join-Path $PSScriptRoot 'Use-IsolatedCoworkerState.ps1')

$script:failed = 0
$script:passed = 0
function Check {
    param([string] $Name, [scriptblock] $Body)
    try {
        & $Body
        $script:passed++
    }
    catch {
        $script:failed++
        Write-Host "FAIL  $Name - $($_.Exception.Message)" -ForegroundColor Red
    }
}
function Expect {
    param([bool] $Condition, [string] $Message)
    if (-not $Condition) { throw $Message }
}

$revision = 'sha256:' + ('a' * 64)
$zeroRates = [ordered]@{ input = 0; output = 0; reasoning = 0; cached = 0; cache_read = 0; cache_creation = 0 }
$paidRates = [ordered]@{ input = 3000000; output = 15000000; reasoning = 0; cached = 0; cache_read = 300000; cache_creation = 3750000 }

# Copy of an ordered hashtable with fields overridden; `+` would throw on a duplicate key.
function With-Field {
    param($Base, [hashtable] $Set)
    $copy = [ordered]@{}
    foreach ($key in $Base.Keys) { $copy[$key] = $Base[$key] }
    foreach ($key in $Set.Keys) { $copy[$key] = $Set[$key] }
    return $copy
}

function New-Item1 {
    param([string] $Status = 'priced', [bool] $Allowed = $true, $RuleId = 'rule-1', $Price = $paidRates, [hashtable] $Extra = @{})
    $item = [ordered]@{ provider = ''; model = 'gpt-test'; status = $Status; allowed = $Allowed; rule_id = $RuleId }
    if ($null -ne $Price) { $item.price = $Price }
    foreach ($key in $Extra.Keys) { $item[$key] = $Extra[$key] }
    return $item
}

# Round-trips through JSON text so the validator sees exactly what
# ConvertFrom-Json produces for a wire body (including 1.5 and 1e3 as doubles).
function Test-Wire {
    param([string] $Json, [string] $Model = 'gpt-test')
    $parsed = ConvertFrom-Json -InputObject $Json
    return Test-CreditManagerEffectivePricing -Response $parsed -Model $Model
}
function Test-Envelope {
    param($Items, [string] $Revision = $revision)
    $json = [ordered]@{ revision = $Revision; items = @($Items) } | ConvertTo-Json -Depth 8 -Compress
    return Test-Wire -Json $json
}

# --- Release resolution -----------------------------------------------------
foreach ($tag in 'v1.10.2', 'v1.10.2-beta01', 'v2.0.0-rc.1', 'v0.0.1', 'v3.4.5-alpha.2.x') {
    Check "release tag accepted: $tag" {
        $release = Resolve-CreditManagerRelease -Version $tag
        Expect ($release.AssetName -ceq "credit-manager_$($tag.Substring(1))_windows_amd64.zip") "asset name $($release.AssetName)"
        Expect ($release.DownloadBase -ceq "https://github.com/SSgumS/credit-manager/releases/download/$tag") "download base $($release.DownloadBase)"
    }
}
foreach ($tag in '', 'v1', 'v1.2', '1.2.3', 'V1.2.3', 'v01.2.3', 'v1.2.3+build', 'v1.2.3-', 'v1.2.3-beta..1', 'v1.2.3/../x', 'v1.2.3 ', "v1.2.3`n", 'latest', 'v1.2.3?x=1', 'v1.2.3\x') {
    Check "release tag rejected: '$($tag -replace "`n",'\n')'" {
        $threw = $false
        try { Resolve-CreditManagerRelease -Version $tag | Out-Null } catch { $threw = $true }
        Expect $threw 'malformed release tag was accepted'
    }
}
Check 'Common carries no plugin version pin or hardcoded asset name' {
    $common = Get-Content -LiteralPath (Join-Path $windowsDir 'CoworkerKeeper.Common.ps1') -Raw
    Expect ($common -notmatch '\$script:CreditManagerVersion\b') 'plugin version pin still present'
    Expect ($common -notmatch '(?m)^\s*\$script:CreditManager\w*\s*=.*\bv?\d+\.\d+\.\d+') 'hardcoded plugin tag still present'
    Expect ($common -notmatch 'credit-manager_\$\(\$script') 'hardcoded plugin asset name still present'
    Expect ($common -match "(?m)^\`$script:KeeperVersion = '[^']+'\r?$") 'Keeper pin must remain'
    Expect ($common -match "(?m)^\`$script:WinSWSha256 = '[0-9a-f]{64}'\r?$") 'WinSW pin must remain'
}
Check 'Updater demands -CreditManagerVersion before anything else when downloading' {
    $output = & pwsh -NoProfile -File (Join-Path $windowsDir 'Update-CreditManagerDll.ps1') -CreditTargetPath '/nonexistent/credit-manager.dll' 2>&1 | Out-String
    Expect ($LASTEXITCODE -ne 0) 'updater succeeded without a version'
    Expect ($output -match 'explicit -CreditManagerVersion') "unexpected message: $output"
}
Check 'Updater refuses a malformed version before touching anything' {
    $output = & pwsh -NoProfile -File (Join-Path $windowsDir 'Update-CreditManagerDll.ps1') -CreditManagerVersion 'v1.2.3+meta' -CreditTargetPath '/nonexistent/credit-manager.dll' 2>&1 | Out-String
    Expect ($LASTEXITCODE -ne 0) 'updater accepted a malformed version'
    Expect ($output -match 'release tag') "unexpected message: $output"
}
Check 'Restore path does not require a version (only the version gate is exercised)' {
    $source = Get-Content -LiteralPath (Join-Path $windowsDir 'Update-CreditManagerDll.ps1') -Raw
    Expect ($source -match '(?s)if \(-not \$RestoreBackup\) \{\s+if \(-not \$CreditManagerVersion\)') 'version requirement must be limited to the download path'
}

# --- Validator: usable pricing ---------------------------------------------
Check 'alternative paid stable price passes without warnings' {
    $r = Test-Envelope @(New-Item1)
    Expect ($r.Ok -and $r.Warnings.Count -eq 0) "ok=$($r.Ok) $($r.Failure)"
}
Check 'explicit free (priced, all-zero) passes and is not a warning' {
    $r = Test-Envelope @(New-Item1 -Price $zeroRates)
    Expect ($r.Ok -and $r.Warnings.Count -eq 0) "ok=$($r.Ok) $($r.Failure)"
}
Check 'explicit wildcard-style zero rule (priced, rule id, zero) passes' {
    $r = Test-Envelope @(New-Item1 -RuleId 'wildcard-zero' -Price $zeroRates)
    Expect $r.Ok $r.Failure
}
Check 'bootstrap/policy allowed_zero passes WITH a warning' {
    $r = Test-Envelope @(New-Item1 -Status 'allowed_zero' -RuleId $null -Price $zeroRates)
    Expect $r.Ok $r.Failure
    Expect ($r.Warnings.Count -eq 1 -and $r.Warnings[0] -match 'ZERO') 'missing bootstrap warning'
}
Check 'fresh Credit Manager bootstrap-all-models (priced, zero) passes WITH its own warning' {
    $r = Test-Envelope @(New-Item1 -RuleId 'bootstrap-all-models' -Price $zeroRates)
    Expect $r.Ok $r.Failure
    Expect ($r.Warnings.Count -eq 1 -and $r.Warnings[0] -match 'bootstrap-all-models') "warnings: $($r.Warnings -join '|')"
    Expect ($r.Warnings[0] -notmatch 'unknown-model policy') 'bootstrap warning must be distinct from the policy warning'
}
Check 'bootstrap rule id with a non-zero price (operator edited it) does not warn' {
    $r = Test-Envelope @(New-Item1 -RuleId 'bootstrap-all-models' -Price $paidRates)
    Expect ($r.Ok -and $r.Warnings.Count -eq 0) "warnings: $($r.Warnings -join '|')"
}
Check 'per_image dimension: zero accepted, non-zero blocks bootstrap warning, per_image billing mode passes' {
    $price = With-Field $zeroRates @{ per_image = 40000; billing_mode = 'per_image' }
    $r = Test-Envelope @(New-Item1 -RuleId 'bootstrap-all-models' -Price $price)
    Expect ($r.Ok -and $r.Warnings.Count -eq 0) "ok=$($r.Ok) $($r.Failure) warnings: $($r.Warnings -join '|')"
    $zeroImage = With-Field $zeroRates @{ per_image = 0 }
    $z = Test-Envelope @(New-Item1 -Status 'allowed_zero' -RuleId $null -Price $zeroImage)
    Expect ($z.Ok -and $z.Warnings.Count -eq 1) 'allowed_zero with per_image 0 must pass with one warning'
    $bad = With-Field $zeroRates @{ per_image = 5 }
    Expect (-not (Test-Envelope @(New-Item1 -Status 'allowed_zero' -RuleId $null -Price $bad)).Ok) 'allowed_zero with a per_image price accepted'
}
Check 'default_priced with an all-zero default card passes WITH a policy warning' {
    $r = Test-Envelope @(New-Item1 -Status 'default_priced' -RuleId $null -Price $zeroRates)
    Expect $r.Ok $r.Failure
    Expect ($r.Warnings.Count -eq 1 -and $r.Warnings[0] -match 'default price is ZERO') "warnings: $($r.Warnings -join '|')"
}
Check 'default_priced with a per_image default price does not warn as zero' {
    $price = With-Field $zeroRates @{ per_image = 7 }
    $r = Test-Envelope @(New-Item1 -Status 'default_priced' -RuleId $null -Price $price)
    Expect ($r.Ok -and $r.Warnings.Count -eq 0) "warnings: $($r.Warnings -join '|')"
}
Check 'default_priced with rule_id null passes' {
    $r = Test-Envelope @(New-Item1 -Status 'default_priced' -RuleId $null)
    Expect $r.Ok $r.Failure
}
Check 'additive top-level, item, price and tier fields are ignored' {
    $price = With-Field $paidRates @{}; $price.x_new = 'n'; $price.per_image = 0; $price.billing_mode = 'token'; $price.accounting_mode = 'input_includes_cache'
    $tier = [ordered]@{ kind = 'context'; threshold = 200000; x_new = 1; price = $price }
    $json = [ordered]@{ revision = $revision; x_new = @{ a = 1 }; items = @((New-Item1 -Price $price -Extra @{ x_new = 'n'; tiers = @($tier) })) } | ConvertTo-Json -Depth 8 -Compress
    $r = Test-Wire -Json $json
    Expect $r.Ok $r.Failure
}

# --- Validator: well-formed unusable statuses pass with a warning ------------
$denied = [ordered]@{ provider = ''; model = 'gpt-test'; status = 'denied'; allowed = $false; rule_id = $null }
$disabled = [ordered]@{ provider = ''; model = 'gpt-test'; status = 'disabled'; allowed = $false; rule_id = 'rule-1' }
$unpriced = [ordered]@{ provider = ''; model = 'gpt-test'; status = 'unpriced'; allowed = $true; rule_id = $null }
$warnedStatuses = [ordered]@{ 'disabled' = $disabled; 'denied' = $denied; 'unpriced' = $unpriced }
foreach ($statusKey in $warnedStatuses.Keys) {
    Check "accepted with a warning: well-formed $statusKey model" {
        $r = Test-Envelope @($warnedStatuses[$statusKey])
        Expect $r.Ok $r.Failure
        Expect ($r.Warnings.Count -eq 1 -and $r.Warnings[0] -match $statusKey) "warnings: $($r.Warnings -join '|')"
    }
}

# --- Validator: malformed ------------------------------------------------------
$mismatches = [ordered]@{
    'denied but allowed'              = @((With-Field $denied @{ allowed = $true }))
    'disabled carrying a price'       = @((With-Field $disabled @{ price = $paidRates }))
    'unknown status'                  = @(New-Item1 -Status 'mystery')
    'priced but not allowed'          = @(New-Item1 -Allowed $false)
    'priced without price'            = @(New-Item1 -Price $null)
    'allowed_zero with paid price'    = @(New-Item1 -Status 'allowed_zero' -RuleId $null)
    'default_priced with rule id'     = @(New-Item1 -Status 'default_priced' -RuleId 'r')
    'other model returned'            = @((With-Field (New-Item1) @{ model = 'other' }))
    'provider echoed non-empty'       = @((With-Field (New-Item1) @{ provider = 'openai' }))
    'allowed not boolean'             = @((With-Field (New-Item1) @{ allowed = 'true' }))
    'no items'                        = @()
    'two items'                       = @((New-Item1), (New-Item1))
    'missing rate (input only)'       = @(New-Item1 -Price ([ordered]@{ input = 1 }))
    'empty price object'              = @(New-Item1 -Price ([ordered]@{}))
    'null rate'                       = @(New-Item1 -Price ([ordered]@{ input = 1; output = $null; reasoning = 0; cached = 0; cache_read = 0; cache_creation = 0 }))
    'negative rate'                   = @(New-Item1 -Price (With-Field $paidRates @{ input = -1 }))
    'string rate'                     = @(New-Item1 -Price (With-Field $paidRates @{ input = '1' }))
    'unknown billing mode'            = @(New-Item1 -Price (With-Field $paidRates @{ billing_mode = 'per_second' }))
    'unknown accounting mode'         = @(New-Item1 -Price (With-Field $paidRates @{ accounting_mode = 'mystery' }))
    'negative per_image'              = @(New-Item1 -Price (With-Field $paidRates @{ per_image = -1 }))
    'tier with missing rates'         = @(New-Item1 -Extra @{ tiers = @([ordered]@{ kind = 'context'; price = [ordered]@{ input = 1 } }) })
    'tier not an object'              = @(New-Item1 -Extra @{ tiers = @('x') })
}
# The loop variable must not be $name: Check's own -Name parameter shadows it
# (case-insensitively) inside the body, which turned every case into an
# empty-items envelope that was rejected for the wrong reason.
foreach ($mismatchKey in $mismatches.Keys) {
    Check "rejected: $mismatchKey" {
        $r = Test-Envelope $mismatches[$mismatchKey]
        Expect (-not $r.Ok) 'unusable or malformed pricing was accepted'
        Expect ($r.Failure -is [string] -and $r.Failure.Length -gt 0) 'no failure reason'
    }
}
Check 'unpriced requires allowed=true: an unpriced model that is not allowed is rejected' {
    Expect (-not (Test-Envelope @((With-Field $unpriced @{ allowed = $false }))).Ok) 'unpriced but not allowed accepted'
}
Check 'unpriced carrying a price is rejected' {
    Expect (-not (Test-Envelope @((With-Field $unpriced @{ price = $paidRates }))).Ok) 'unpriced with a price accepted'
}
Check 'denied carrying tiers is rejected even without a price' {
    Expect (-not (Test-Envelope @((With-Field $denied @{ tiers = @([ordered]@{ kind = 'context'; threshold = 1; price = $zeroRates }) }))).Ok) 'denied with tiers accepted'
}
Check 'denied with an explicit null price passes and does not promise usage' {
    $r = Test-Envelope @((With-Field $denied @{ price = $null }))
    Expect $r.Ok $r.Failure
    Expect ($r.Warnings.Count -eq 1 -and $r.Warnings[0] -match 'no usage is guaranteed') "warnings: $($r.Warnings -join '|')"
}
Check 'disabled with an explicit null price passes with a warning' {
    $r = Test-Envelope @((With-Field $disabled @{ price = $null }))
    Expect ($r.Ok -and $r.Warnings.Count -eq 1) $r.Failure
}
Check 'rejected: fractional rate (1.5)' {
    $json = '{"revision":"' + $revision + '","items":[{"provider":"","model":"gpt-test","status":"priced","allowed":true,"rule_id":"r","price":{"input":1.5,"output":0,"reasoning":0,"cached":0,"cache_read":0,"cache_creation":0}}]}'
    Expect (-not (Test-Wire -Json $json).Ok) 'fractional micro-USD accepted'
}
Check 'rejected: exponent-form rate (1e3)' {
    $json = '{"revision":"' + $revision + '","items":[{"provider":"","model":"gpt-test","status":"priced","allowed":true,"rule_id":"r","price":{"input":1e3,"output":0,"reasoning":0,"cached":0,"cache_read":0,"cache_creation":0}}]}'
    Expect (-not (Test-Wire -Json $json).Ok) 'exponent-form rate accepted'
}
foreach ($bad in 'sha256:abc', 'sha256:' + ('A' * 64), 'md5:' + ('a' * 64), ('a' * 64), '') {
    Check "rejected revision '$bad'" {
        Expect (-not (Test-Envelope @(New-Item1) -Revision $bad).Ok) 'malformed revision accepted'
    }
}
Check 'rejected: response is not an object / items not an array' {
    Expect (-not (Test-CreditManagerEffectivePricing -Response 'x' -Model 'gpt-test').Ok) 'string accepted'
    Expect (-not (Test-Wire -Json ('{"revision":"' + $revision + '","items":{}}')).Ok) 'object items accepted'
    Expect (-not (Test-Wire -Json ('{"revision":"' + $revision + '"}')).Ok) 'missing items accepted'
}
Check 'capability-only (no model) accepts an empty-items envelope and rejects a populated one' {
    $ok = Test-CreditManagerEffectivePricing -Response (ConvertFrom-Json ('{"revision":"' + $revision + '","items":[],"x_new":1}'))
    Expect $ok.Ok $ok.Failure
    $bad = Test-CreditManagerEffectivePricing -Response (ConvertFrom-Json ('{"revision":"x","items":[]}'))
    Expect (-not $bad.Ok) 'bad revision accepted in capability mode'
}

# --- Gate scripts against a loopback fixture server -------------------------
$state = [hashtable]::Synchronized(@{ Status = 200; Reason = 'OK'; Body = '{}'; LastAuth = $null; LastBody = $null; Stop = $false; ContentType = 'application/json' })
# HttpListener cannot bind port 0, so ask the OS for a free port and retry if another process takes it
# between the probe and Start (suites run concurrently with other test processes).
$listener = $null
$port = 0
for ($attempt = 1; $attempt -le 10 -and $null -eq $listener; $attempt++) {
    $probe = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
    $probe.Start()
    $port = ([System.Net.IPEndPoint]$probe.LocalEndpoint).Port
    $probe.Stop()
    $candidate = [System.Net.HttpListener]::new()
    $candidate.Prefixes.Add("http://127.0.0.1:$port/")
    try { $candidate.Start(); $listener = $candidate } catch { $candidate.Close() }
}
if ($null -eq $listener) { throw 'could not bind a loopback fixture port after 10 attempts' }
$serverShell = [powershell]::Create()
$serverShell.AddScript({
    param($listener, $state)
    while (-not $state.Stop) {
        $async = $listener.GetContextAsync()
        while (-not $async.Wait(200)) { if ($state.Stop) { return } }
        $context = $async.Result
        $reader = [System.IO.StreamReader]::new($context.Request.InputStream)
        $state.LastBody = $reader.ReadToEnd()
        $state.LastAuth = $context.Request.Headers['Authorization']
        $context.Response.StatusCode = $state.Status
        $context.Response.ContentType = $state.ContentType
        $context.Response.StatusDescription = $state.Reason
        $bytes = [Text.Encoding]::UTF8.GetBytes($state.Body)
        $context.Response.OutputStream.Write($bytes, 0, $bytes.Length)
        $context.Response.Close()
    }
}).AddArgument($listener).AddArgument($state) | Out-Null
$serverHandle = $serverShell.BeginInvoke()

$secretKey = 'mgmt-key-SECRET-9f3a'
$secure = ConvertTo-SecureString -String $secretKey -AsPlainText -Force
function Invoke-Gate {
    param([string] $Model = 'gpt-test')
    $global:LASTEXITCODE = $null
    $output = & (Join-Path $windowsDir 'Test-CreditManagerPricingGate.ps1') -Model $Model -BaseUrl "http://127.0.0.1:$port" -ManagementKey $secure *>&1 | Out-String
    return [pscustomobject]@{ Exit = $LASTEXITCODE; Output = $output }
}
function Set-Response {
    param([int] $Status = 200, [string] $Reason = 'OK', [string] $Body)
    $state.Status = $Status; $state.Reason = $Reason; $state.Body = $Body
}
function Wire { param($Items) ([ordered]@{ revision = $revision; items = @($Items) } | ConvertTo-Json -Depth 8 -Compress) }

try {
    Check 'gate: paid model passes, sends bearer and a single provider-less pair' {
        Set-Response -Body (Wire @(New-Item1))
        $g = Invoke-Gate
        Expect ($g.Exit -eq 0 -and $g.Output -match 'PASS') "exit=$($g.Exit) $($g.Output)"
        Expect ($state.LastAuth -ceq "Bearer $secretKey") 'bearer header not sent'
        Expect ($state.LastBody -match '"model":"gpt-test"') 'requested pair not sent'
    }
    Check 'gate: explicit free passes with no warning' {
        Set-Response -Body (Wire @(New-Item1 -Price $zeroRates))
        $g = Invoke-Gate
        Expect ($g.Exit -eq 0 -and $g.Output -notmatch 'WARN') "exit=$($g.Exit) $($g.Output)"
    }
    Check 'gate: bootstrap allowed_zero passes with a warning' {
        Set-Response -Body (Wire @(New-Item1 -Status 'allowed_zero' -RuleId $null -Price $zeroRates))
        $g = Invoke-Gate
        Expect ($g.Exit -eq 0 -and $g.Output -match 'WARN') "exit=$($g.Exit) $($g.Output)"
    }
    Check 'gate: real fresh-CM bootstrap-all-models (priced, zero) warns distinctly and passes' {
        Set-Response -Body (Wire @(New-Item1 -RuleId 'bootstrap-all-models' -Price $zeroRates))
        $g = Invoke-Gate
        Expect ($g.Exit -eq 0 -and $g.Output -match 'WARN' -and $g.Output -match 'bootstrap-all-models') "exit=$($g.Exit) $($g.Output)"
    }
    Check 'gate: default_priced all-zero passes with a warning' {
        Set-Response -Body (Wire @(New-Item1 -Status 'default_priced' -RuleId $null -Price $zeroRates))
        $g = Invoke-Gate
        Expect ($g.Exit -eq 0 -and $g.Output -match 'WARN') "exit=$($g.Exit) $($g.Output)"
    }
    Check 'gate: well-formed disabled model passes with a warning' {
        Set-Response -Body (Wire @($disabled))
        $g = Invoke-Gate
        Expect ($g.Exit -eq 0 -and $g.Output -match 'WARN' -and $g.Output -match 'disabled') "exit=$($g.Exit) $($g.Output)"
    }
    Check 'gate: well-formed denied model passes with a warning' {
        Set-Response -Body (Wire @($denied))
        $g = Invoke-Gate
        Expect ($g.Exit -eq 0 -and $g.Output -match 'WARN' -and $g.Output -match 'denied') "exit=$($g.Exit) $($g.Output)"
    }
    Check 'gate: malformed denied (allowed=true) fails' {
        Set-Response -Body (Wire @((With-Field $denied @{ allowed = $true })))
        Expect ((Invoke-Gate).Exit -eq 1) 'allowed denied model passed'
    }
    Check "gate: installer default model 'low' passes" {
        Set-Response -Body (Wire @((With-Field (New-Item1) @{ model = 'low' })))
        $g = Invoke-Gate -Model 'low'
        Expect ($g.Exit -eq 0 -and $state.LastBody -match '"model":"low"') "exit=$($g.Exit) $($g.Output)"
    }
    Check 'gate: unavailable endpoint (nothing listening) fails without leaking the key' {
        $probe = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        $probe.Start()
        $closedPort = ([System.Net.IPEndPoint]$probe.LocalEndpoint).Port
        $probe.Stop()
        $global:LASTEXITCODE = $null
        $output = & (Join-Path $windowsDir 'Test-CreditManagerPricingGate.ps1') -Model 'gpt-test' -BaseUrl "http://127.0.0.1:$closedPort" -ManagementKey $secure *>&1 | Out-String
        Expect ($LASTEXITCODE -eq 1 -and $output -match 'FAIL') "exit=$LASTEXITCODE $output"
        Expect (-not $output.Contains($secretKey)) 'bearer token leaked into gate output'
    }
    Check 'gate: missing rates fail instead of reading as free' {
        Set-Response -Body (Wire @(New-Item1 -Price ([ordered]@{ input = 1 })))
        Expect ((Invoke-Gate).Exit -eq 1) 'missing rates passed'
    }
    Check 'gate: wrong item count / invalid JSON / HTML fail' {
        Set-Response -Body (Wire @())
        Expect ((Invoke-Gate).Exit -eq 1) 'empty items passed'
        Set-Response -Body '{not json'
        Expect ((Invoke-Gate).Exit -eq 1) 'invalid JSON passed'
        Set-Response -Body '<html>'
        Expect ((Invoke-Gate).Exit -eq 1) 'non-JSON passed'
    }
    Check 'gate: HTTP errors never echo the bearer token from the reason phrase' {
        Set-Response -Status 500 -Reason "boom $secretKey" -Body '{}'
        $g = Invoke-Gate
        Expect ($g.Exit -eq 1) 'HTTP 500 passed'
        Expect (-not $g.Output.Contains($secretKey)) 'bearer token leaked into gate output'
    }
    Check 'gate: 404 names an outdated plugin without version assumptions' {
        Set-Response -Status 404 -Reason 'Not Found' -Body '{}'
        $g = Invoke-Gate
        Expect ($g.Exit -eq 1 -and $g.Output -match 'pricing/effective was not found') $g.Output
        Expect ($g.Output -notmatch 'updated DLL') 'stale pinned-DLL wording'
    }
    Check 'gate: body without a text content type still validates' {
        $state.ContentType = 'application/octet-stream'
        try {
            Set-Response -Body (Wire @(New-Item1))
            Expect ((Invoke-Gate).Exit -eq 0) 'byte-array content rejected'
        }
        finally { $state.ContentType = 'application/json' }
    }
    Check 'gate: wildcard-explicit zero passes; additive fields do not break it' {
        $price = With-Field $zeroRates @{}; $price.x_new = 1
        Set-Response -Body (([ordered]@{ revision = $revision; x_new = 1; items = @((New-Item1 -Price $price -Extra @{ x_new = 1 })) }) | ConvertTo-Json -Depth 8 -Compress)
        Expect ((Invoke-Gate).Exit -eq 0) 'additive fields rejected'
    }

    # Deployment gate shares the helper: exercise its pricing path directly.
    Check 'request body keeps items a JSON array for one model and for none' {
        Set-Response -Body (Wire @(New-Item1))
        Invoke-CreditManagerPricingRequest -BaseUrl "http://127.0.0.1:$port" -BearerToken $secretKey -Model 'gpt-test' | Out-Null
        $one = ConvertFrom-Json -InputObject $state.LastBody -NoEnumerate
        Expect ($one.items -is [array] -and $one.items.Count -eq 1) "one-model body was $($state.LastBody)"
        Expect ($state.LastBody -ceq '{"items":[{"provider":"","model":"gpt-test"}]}') "unexpected body $($state.LastBody)"
        Set-Response -Body (Wire @())
        Invoke-CreditManagerPricingRequest -BaseUrl "http://127.0.0.1:$port" -BearerToken $secretKey | Out-Null
        $none = ConvertFrom-Json -InputObject $state.LastBody -NoEnumerate
        Expect ($none.items -is [array] -and $none.items.Count -eq 0) "empty body was $($state.LastBody)"
        Expect ($state.LastBody -ceq '{"items":[]}') "unexpected body $($state.LastBody)"
    }
    Check 'deployment gate helper: capability-only (no model) uses empty items' {
        Set-Response -Body (Wire @())
        $parsed = Invoke-CreditManagerPricingRequest -BaseUrl "http://127.0.0.1:$port/" -BearerToken $secretKey
        Expect ($state.LastBody -ceq '{"items":[]}') "body was $($state.LastBody)"
        Expect (Test-CreditManagerEffectivePricing -Response $parsed).Ok 'capability-only failed'
    }
    Check 'deployment gate script uses the shared validator, not the weak revision check' {
        $source = Get-Content -LiteralPath (Join-Path $windowsDir 'Test-CoworkerKeeperDeployment.ps1') -Raw
        Expect ($source -match 'Test-CreditManagerEffectivePricing' -and $source -match 'Invoke-CreditManagerPricingRequest') 'shared helpers not used'
        Expect ($source -notmatch "StartsWith\('sha256:'\)") 'weak revision-prefix gate still present'
    }
}
finally {
    $state.Stop = $true
    try { [void]$serverShell.EndInvoke($serverHandle) } catch { }
    $serverShell.Dispose()
    $listener.Close()
    $secure.Dispose()
}

# Web text decoding: GitHub release assets arrive as byte[] (octet-stream).
Check 'web content decoder: bytes with and without BOM decode identically' {
    $plain = [Text.Encoding]::UTF8.GetBytes('abc  file.zip')
    $withBom = [byte[]](@(0xEF, 0xBB, 0xBF) + $plain)
    Expect ((ConvertFrom-CoworkerWebContent -Content $plain) -ceq 'abc  file.zip') 'plain bytes mis-decoded'
    Expect ((ConvertFrom-CoworkerWebContent -Content $withBom) -ceq 'abc  file.zip') 'BOM not stripped'
}
Check 'web content decoder: string passes through, null throws' {
    Expect ((ConvertFrom-CoworkerWebContent -Content 'text') -ceq 'text') 'string changed'
    $threw = $false
    try { ConvertFrom-CoworkerWebContent -Content $null -Label 'checksums.txt' | Out-Null } catch { $threw = $_.Exception.Message -match 'checksums.txt returned no text content' }
    Expect $threw 'null content did not throw the labelled error'
}

# CPA plugin list: v8 first, v0 on 404, entry picked by id, hash lowercased, auth failures named.
function New-FakeHttpFailure {
    param([int] $Status)
    $response = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]$Status)
    return [Microsoft.PowerShell.Commands.HttpResponseException]::new("HTTP $Status", $response)
}
Check 'plugin list: a v8 404 falls back to v0, picks the entry by id and lowercases the loaded hash' {
    $script:pluginListUris = [System.Collections.Generic.List[string]]::new()
    function Invoke-WebRequest {
        [CmdletBinding()]
        param([string] $Uri, [hashtable] $Headers, [switch] $UseBasicParsing, [int] $TimeoutSec, [int] $MaximumRedirection)
        $script:pluginListUris.Add($Uri)
        if ($Uri -like '*/v8/*') { throw (New-FakeHttpFailure -Status 404) }
        $json = '{"plugins_dir":"plugins","plugins":[{"id":"other","path":"x.dll"},{"id":"credit-manager","path":"C:\\p\\credit-manager.dll","artifact_sha256":"' + ('AB' * 32) + '"}]}'
        return [pscustomobject]@{ Content = [Text.Encoding]::UTF8.GetBytes($json) }
    }
    try {
        $listing = Invoke-CpaPluginListRequest -BaseUrl 'http://127.0.0.1:8317' -BearerToken 'token'
        Expect ($script:pluginListUris.Count -eq 2 -and $script:pluginListUris[0] -like '*/v8/management/plugins' -and $script:pluginListUris[1] -like '*/v0/management/plugins') "uris: $($script:pluginListUris -join ', ')"
        Expect ($listing.Path -ceq 'C:\p\credit-manager.dll') "path $($listing.Path)"
        Expect ($listing.Sha256 -ceq ('ab' * 32)) 'hash not lowercased'
        Expect ($listing.PluginsDir -ceq 'plugins') 'plugins dir missing'
    }
    finally { Remove-Item -Path Function:\Invoke-WebRequest -ErrorAction SilentlyContinue }
}
Check 'plugin list: a 401 is reported as a rejected key and never echoes the token' {
    function Invoke-WebRequest {
        [CmdletBinding()]
        param([string] $Uri, [hashtable] $Headers, [switch] $UseBasicParsing, [int] $TimeoutSec, [int] $MaximumRedirection)
        throw (New-FakeHttpFailure -Status 401)
    }
    try {
        $message = ''
        try { Invoke-CpaPluginListRequest -BaseUrl 'http://127.0.0.1:8317' -BearerToken 'secret-token-value' | Out-Null } catch { $message = $_.Exception.Message }
        Expect ($message -match '\AHTTP 401:') "message: $message"
        Expect ($message -notlike '*secret-token-value*') 'the token leaked into the error'
    }
    finally { Remove-Item -Path Function:\Invoke-WebRequest -ErrorAction SilentlyContinue }
}

Write-Host "$($script:passed) passed, $($script:failed) failed"
if ($script:failed -gt 0) { exit 1 }
exit 0
