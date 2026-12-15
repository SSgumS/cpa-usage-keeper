# Shared constants and helpers for the coworker Keeper Windows deployment.
# Dot-sourced by every script in this folder; never run standalone.

$script:CoworkerAppRoot = 'C:\Program Files\CLIProxyAPI\cpa-usage-keeper-coworker'
$script:IncumbentAppRoot = 'C:\Program Files\CLIProxyAPI\cpa-usage-keeper'
$script:CoworkerConfigRoot = 'C:\Users\saeids\.cpa-usage-keeper-coworker'
# WORK_DIR IS the config root: it holds only the database, logs, backups and
# tmp — never secrets. The .env lives next to the exe in the app root, which
# Program Files' default admin-only-write ACL already protects, so no custom
# config-root lockdown exists to keep in sync.
$script:CoworkerServiceName = 'CPAUsageKeeperCoworker'
# The fixed managed script inventory: every capture, rollback, refresh and
# uninstall decision uses THIS list — never a directory glob, so a stray file
# in either folder can neither infiltrate a recovery point nor be destroyed.
$script:CoworkerManagedScriptNames = @(
    'CoworkerKeeper.Common.ps1', 'Install-CoworkerKeeper.ps1',
    'Register-CoworkerKeeperService.ps1', 'Rollback-CoworkerKeeper.ps1',
    'Test-CoworkerKeeperDeployment.ps1', 'Test-CreditManagerPricingGate.ps1',
    'Uninstall-CoworkerKeeper.ps1', 'Update-CreditManagerDll.ps1',
    'Upgrade-CoworkerKeeper.ps1'
)
$script:CoworkerPort = 8319
# Both keepers derive health URLs from their effective config, not a hardcoded
# root: the coworker inherits APP_BASE_PATH through the env file, and the
# INCUMBENT has its own .env in the same format, which may itself carry a base
# path. A root probe against a base-path incumbent answers 404 on a perfectly
# healthy service and would unwind a valid install.
# Builds a URL path from a cleaned base plus a suffix, escaping each segment.
# Interpolating a raw base into a URI lets characters like '#' or '?' start a
# fragment/query, so '/team#blue' produced path '/team' with fragment
# '#blue/readyz' — a request for a route the keeper never serves.
function Join-UrlPathSegments {
    param([string] $BasePath, [Parameter(Mandatory)] [string] $Suffix)
    $segments = @()
    foreach ($seg in (($BasePath -split '/') + ($Suffix -split '/'))) {
        if ([string]::Equals($seg, '', [System.StringComparison]::Ordinal)) { continue }
        $segments += [System.Uri]::EscapeDataString($seg)
    }
    return ('/' + ($segments -join '/'))
}

function Get-KeeperHealthUrl {
    param([Parameter(Mandatory)] [string] $EnvFilePath, [int] $Port, [string] $ParserPath)
    $base = ''
    if (Test-Path -LiteralPath $EnvFilePath -PathType Leaf) {
        try {
            $entries = Read-DotenvEntries -EnvFilePath $EnvFilePath -ParserPath $ParserPath
            $baseKey = $null
            foreach ($k in $entries.Keys) {
                if ([string]::Equals($k, 'APP_BASE_PATH', [System.StringComparison]::OrdinalIgnoreCase)) { $baseKey = $k; break }
            }
            if ($baseKey) {
                $base = ([string]$entries[$baseKey]).Trim()
                # The keeper REJECTS a nonempty relative base path; silently
                # prefixing '/' would probe a route it refuses to serve.
                if ($base -and -not $base.StartsWith('/')) {
                    # Never print the value: a non-secret-shaped key can hold a
                    # secret via expansion (APP_BASE_PATH=$LOGIN_PASSWORD), and
                    # console output survives in transcripts.
                    Write-Host '  APP_BASE_PATH is not absolute — the keeper rejects it; probing the root instead.' -ForegroundColor DarkYellow
                    $base = ''
                }
                else {
                    $base = ConvertTo-GoCleanPath $base
                    $base = $base.TrimEnd('/')
                }
            }
        }
        catch {
            # Only CONTENT parse failures fall back to a root probe — the env
            # file being garbled is a downstream gate problem. Parser resolution
            # or execution failures indicate a broken deployment tool and must
            # surface as themselves, never as a misleading health failure.
            if ($_.Exception.Message -notmatch 'env-file-parse|env-file-invalid|env-file-unreadable') {
                throw
            }
            $base = ''
        }
    }
    return "http://127.0.0.1:$Port$(Join-UrlPathSegments -BasePath $base -Suffix 'healthz')"
}

# When the inherited config carries APP_BASE_PATH, every health endpoint
# lives under that prefix and a root-level probe 404s on a perfectly healthy
# keeper. Get-CoworkerHealthUrls derives the real ones from the deployed env
# wherever it exists.
$script:CoworkerServiceIdentity = "NT SERVICE\$($script:CoworkerServiceName)"

# ---------------------------------------------------------------------------
# Durable install journal. Every in-memory ownership ledger (files, ACLs,
# firewall handoff) dies with the process — a kill or power loss after a
# mutation leaves no compensation record and the next run cannot tell a
# half-finished attempt from a clean machine. The journal is written BEFORE
# the first mutation, updated as each artifact is claimed, and deleted only
# after the install commits or unwinds completely. Any run that finds one
# refuses to start and points at it: fail-closed recovery, never guessing.
# ---------------------------------------------------------------------------
function Get-CoworkerJournalPath {
    # The journal lives in the admin-controlled app root, not the service-
    # writable WORK_DIR: a service account must never rewrite the only
    # compensation record a crash recovery has.
    return Join-Path $script:CoworkerAppRoot 'install-journal.txt'
}

function Start-CoworkerJournal {
    param([string] $Operation = 'install')
    $path = Get-CoworkerJournalPath
    $lines = @(
        "operation=$Operation"
        "started=$(Get-Date -Format 'o')"
        "host=$env:COMPUTERNAME"
        "pid=$PID"
        'status=in-progress'
    )
    # Ordering: create the directory, then immediately exclusive-create the
    # journal inside it. If the process dies INSIDE this function, the worst
    # durable change is an empty directory, which the journal does not need to
    # describe (removing an empty dir is idempotent and documented). Any
    # mutation that carries operator data happens strictly AFTER a successful
    # journal create, so no data-bearing change can precede its own record.
    New-Item -ItemType Directory -Force -Path $script:CoworkerAppRoot | Out-Null
    # Exclusive create: a journal that already exists belongs to another
    # attempt (or a crash) and must never be silently overwritten.
    $fs = [IO.File]::Open($path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try {
        $bytes = [System.Text.UTF8Encoding]::new($false).GetBytes(($lines -join "`n") + "`n")
        $fs.Write($bytes, 0, $bytes.Length)
        $fs.Flush($true)  # flush to disk, not just the OS cache
    }
    finally { $fs.Close() }
}

function Add-CoworkerJournalEntry {
    param([Parameter(Mandatory)] [string] $Entry)
    $path = Get-CoworkerJournalPath
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return }
    # Append and FLUSH TO DISK: AppendAllText leaves the bytes in the OS cache,
    # so a power loss could leave the journal header but not the recovery data
    # it promises. A crash-safe record must reach the platter before the next
    # destructive mutation runs.
    $bytes = [System.Text.UTF8Encoding]::new($false).GetBytes("$Entry`n")
    $fs = [IO.File]::Open($path, [IO.FileMode]::Append, [IO.FileAccess]::Write, [IO.FileShare]::Read)
    try {
        $fs.Write($bytes, 0, $bytes.Length)
        $fs.Flush($true)
    }
    finally { $fs.Close() }
}

function Assert-NoCoworkerJournal {
    $path = Get-CoworkerJournalPath
    if (Test-Path -LiteralPath $path -PathType Leaf) {
        throw "Incomplete previous install detected: $path. Resolve what it lists (restore preserved files, remove leftover service/firewall entries), then delete the journal before running again."
    }
}

function Complete-CoworkerJournal {
    param([string] $Status = 'completed')
    $path = Get-CoworkerJournalPath
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return }
    [IO.File]::AppendAllText($path, "status=$Status`n", [System.Text.UTF8Encoding]::new($false))
    Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
    # A surviving journal is the crash record — deleting it is only "complete"
    # when it verifiably no longer exists. A silent failure here would leave
    # status=completed behind and falsely accuse every later install.
    if (Test-Path -LiteralPath $path -PathType Leaf) {
        throw "Journal $path could not be removed — delete it manually before the next operation; a leftover status=completed journal blocks retries."
    }
}

# Pinned upstream artifacts. Hashes are verified at every install/upgrade;
# a mismatch stops the deployment before anything is replaced.
# Release CI parses the KeeperVersion, WinSWVersion, WinSWFileName and
# WinSWSha256 lines below (release-policy.yml, release-binaries.yml): keep each as
# a single `$script:Name = 'value'` line.
$script:KeeperVersion = 'v2.2.2-coworker-beta01'
$script:KeeperAssetName = "cpa-usage-keeper_$($script:KeeperVersion)_windows_amd64.zip"
$script:KeeperReleaseDownloadBase = "https://github.com/SSgumS/cpa-usage-keeper/releases/download/$($script:KeeperVersion)"
# Credit Manager is an independently released CPA plugin: Keeper pins no plugin
# version. Only the trusted release repository is fixed here; the operator
# supplies a release tag to Update-CreditManagerDll.ps1 when a DLL must be
# downloaded (see Resolve-CreditManagerRelease).
$script:CreditManagerReleaseRepoBase = 'https://github.com/SSgumS/credit-manager/releases/download'

# Operator-supplied Credit Manager release tag -> trusted asset coordinates.
# Accepts stable and prerelease semver tags with a leading 'v' only; anything
# else (build metadata, path separators, whitespace, leading zeros) is refused
# before it can reach a URL or file name.
function Resolve-CreditManagerRelease {
    param([string] $Version)
    $pattern = '\Av(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[0-9A-Za-z]+(\.[0-9A-Za-z]+)*)?\z'
    if (-not $Version -or $Version -cnotmatch $pattern) {
        throw 'CreditManagerVersion must be a release tag such as v1.10.2 or v1.10.2-beta01 (leading v, semantic version, no build metadata).'
    }
    $assetName = "credit-manager_$($Version.Substring(1))_windows_amd64.zip"
    return [pscustomobject]@{
        Version      = $Version
        AssetName    = $assetName
        DownloadBase = "$($script:CreditManagerReleaseRepoBase)/$Version"
    }
}

# Strictly integer, non-negative JSON number as decoded by ConvertFrom-Json.
# Fractional and exponent forms decode to [double] and are refused, matching
# the Keeper's integer micro-USD decoding.
function Test-CreditManagerMicroUsd {
    param($Value)
    return ($Value -is [int] -or $Value -is [long]) -and $Value -ge 0
}

function Get-CreditManagerPriceFailure {
    param($Price, [string] $Label)
    if ($Price -isnot [pscustomobject]) { return "$Label is not an object." }
    $names = @($Price.PSObject.Properties.Name)
    foreach ($rate in 'input', 'output', 'reasoning', 'cached', 'cache_read', 'cache_creation') {
        # A missing or null rate is unknown, never a free rate.
        if ($rate -cnotin $names) { return "$Label is missing the explicit '$rate' rate." }
        if (-not (Test-CreditManagerMicroUsd $Price.$rate)) { return "$Label '$rate' must be a non-negative integer micro-USD amount." }
    }
    if ('per_image' -cin $names -and -not (Test-CreditManagerMicroUsd $Price.per_image)) {
        return "$Label 'per_image' must be a non-negative integer micro-USD amount."
    }
    if ('billing_mode' -cin $names -and $Price.billing_mode -cnotin @('token', 'per_image')) {
        return "$Label has an unknown billing_mode."
    }
    if ('accounting_mode' -cin $names -and $Price.accounting_mode -cnotin @('input_excludes_cache', 'input_includes_cache')) {
        return "$Label has an unknown accounting_mode."
    }
    return $null
}

# Shared pricing/effective capability validator. $Response is the parsed JSON.
# Without -Model it validates the revision-only envelope (empty request);
# with -Model it validates exactly one usable item for that requested model.
# Additive fields are ignored. Returns Ok/Failure/Warnings; never throws on a
# bad response so callers decide how to report.
function Test-CreditManagerEffectivePricing {
    param($Response, [string] $Model)
    $warnings = [System.Collections.Generic.List[string]]::new()
    $fail = { param($Message) [pscustomobject]@{ Ok = $false; Failure = $Message; Warnings = @($warnings) } }

    if ($Response -isnot [pscustomobject]) { return & $fail 'pricing/effective did not return a JSON object.' }
    if ($Response.revision -isnot [string] -or $Response.revision -cnotmatch '\Asha256:[0-9a-f]{64}\z') {
        return & $fail 'Invalid pricing revision: expected sha256: followed by 64 lowercase hex characters.'
    }
    if ($Response.items -isnot [array]) { return & $fail 'pricing/effective items must be an array.' }
    if (-not $Model) {
        if ($Response.items.Count -ne 0) { return & $fail 'Expected an empty items array for an empty request.' }
        return [pscustomobject]@{ Ok = $true; Failure = $null; Warnings = @($warnings) }
    }
    if ($Response.items.Count -ne 1 -or $Response.items[0] -isnot [pscustomobject]) {
        return & $fail 'Expected exactly one pricing item in the items array.'
    }
    $item = $Response.items[0]
    if ($item.model -isnot [string] -or $item.model -cne $Model) { return & $fail 'Pricing item does not match the requested model.' }
    if ($item.provider -isnot [string] -or $item.provider -cne '') { return & $fail 'Pricing item does not match the requested provider-less pair.' }
    if ($item.allowed -isnot [bool]) { return & $fail "Pricing item 'allowed' must be a boolean." }
    $status = $item.status
    if ($status -isnot [string] -or $status -cnotin @('priced', 'disabled', 'denied', 'allowed_zero', 'default_priced')) {
        return & $fail 'Pricing item has an unknown status.'
    }
    $names = @($item.PSObject.Properties.Name)
    $hasPrice = 'price' -cin $names -and $null -ne $item.price
    if ($status -cin @('disabled', 'denied')) {
        if ($item.allowed) { return & $fail "Pricing status '$status' must not be allowed." }
        if ($hasPrice) { return & $fail "Pricing status '$status' must not carry a price." }
        return & $fail "Model $Model is $status in Credit Manager pricing and is not usable."
    }
    if (-not $item.allowed) { return & $fail "Pricing status '$status' must be allowed." }
    if (-not $hasPrice) { return & $fail "Pricing status '$status' is missing its price." }
    if ($status -ceq 'default_priced' -and $null -ne $item.rule_id) { return & $fail 'default_priced must carry rule_id null.' }
    $priceFailure = Get-CreditManagerPriceFailure -Price $item.price -Label 'price'
    if ($priceFailure) { return & $fail $priceFailure }
    if ('tiers' -cin $names -and $null -ne $item.tiers) {
        if ($item.tiers -isnot [array]) { return & $fail 'tiers must be an array.' }
        foreach ($tier in $item.tiers) {
            if ($tier -isnot [pscustomobject]) { return & $fail 'Each tier must be an object.' }
            $tierFailure = Get-CreditManagerPriceFailure -Price $tier.price -Label 'tier price'
            if ($tierFailure) { return & $fail $tierFailure }
        }
    }
    $allZero = $true
    foreach ($rate in 'input', 'output', 'reasoning', 'cached', 'cache_read', 'cache_creation') {
        if ($item.price.$rate -ne 0) { $allZero = $false }
    }
    if ('per_image' -cin @($item.price.PSObject.Properties.Name) -and $item.price.per_image -ne 0) { $allZero = $false }
    if ($status -ceq 'allowed_zero') {
        if (-not $allZero) { return & $fail 'allowed_zero must carry an all-zero price.' }
        $warnings.Add("Model $Model has no pricing rule and the unknown-model policy allows it at ZERO cost (bootstrap or allow-all). Usage will be recorded as free; add an explicit rule if that is not intended.")
    }
    # A default card with every rate zero is the same policy-allowed zero as
    # allowed_zero: the model has no rule and the policy serves it for free.
    if ($status -ceq 'default_priced' -and $allZero) {
        $warnings.Add("Model $Model has no pricing rule and the unknown-model policy default price is ZERO for every rate. Usage will be recorded as free; set a non-zero default or explicit rules if that is not intended.")
    }
    # A fresh Credit Manager seeds a free match-all rule that serves every model
    # as an ordinary 'priced' item; the rule id is the only distinguishing mark.
    # Intentional free rules carry their own ids and pass without a warning.
    if ($status -ceq 'priced' -and $item.rule_id -ceq 'bootstrap-all-models' -and $allZero) {
        $warnings.Add("Model $Model is served by the seeded bootstrap-all-models rule (free match-all). Every model is priced at ZERO until real pricing rules replace it; usage will be recorded as free.")
    }
    return [pscustomobject]@{ Ok = $true; Failure = $null; Warnings = @($warnings) }
}

# POSTs the pair set to pricing/effective and returns the parsed object. All
# failures are sanitized: a server can reflect the bearer token into its HTTP
# reason phrase, and exception text from Invoke-WebRequest carries it verbatim.
function Invoke-CreditManagerPricingRequest {
    param(
        [Parameter(Mandatory)] [string] $BaseUrl,
        [Parameter(Mandatory)] [string] $BearerToken,
        [string] $Model,
        [int] $TimeoutSec = 30
    )
    $uri = $BaseUrl.TrimEnd('/') + '/v0/management/credit-manager/pricing/effective'
    # Pricing resolves by model only (WinningPricingRule ignores provider),
    # so the pair intentionally omits provider.
    # A typed list, not `if { @(...) }`: an if-expression unwraps a one-element
    # array to a bare object and an empty one to $null, which serializes as
    # "items":{...} / "items":null and is rejected by the endpoint with HTTP 400.
    $items = [System.Collections.Generic.List[object]]::new()
    if ($Model) { $items.Add([ordered]@{ provider = ''; model = $Model }) }
    $body = ConvertTo-Json -InputObject ([ordered]@{ items = $items }) -Compress -Depth 4
    $headers = @{}
    try {
        $headers.Authorization = 'Bearer ' + $BearerToken
        # Redirects are refused: a 307/308 whose target echoes a sha256
        # revision proves nothing about THIS endpoint.
        $response = Invoke-WebRequest -Uri $uri -Method Post -Headers $headers -Body $body `
            -ContentType 'application/json' -UseBasicParsing -TimeoutSec $TimeoutSec -MaximumRedirection 0
    }
    catch {
        $httpResponse = $_.Exception.Response
        if ($httpResponse -and [int] $httpResponse.StatusCode -eq 404) {
            throw 'HTTP 404: pricing/effective was not found. CPA may still be running an old plugin DLL. Check the plugin path and restart CPA with a Credit Manager release that serves pricing/effective.'
        }
        if ($httpResponse) {
            throw "HTTP $([int] $httpResponse.StatusCode) from pricing/effective. Check CPA and the management key."
        }
        throw 'Could not POST to pricing/effective. Check that CPA is reachable and is not redirecting the request.'
    }
    finally {
        $headers.Clear()
    }
    if ($response.StatusCode -ne 200) {
        throw "Expected HTTP 200 from pricing/effective, received $($response.StatusCode)."
    }
    # A response without a text content type surfaces as bytes; decode rather
    # than stringify the byte array.
    $content = if ($response.Content -is [byte[]]) { [Text.Encoding]::UTF8.GetString($response.Content) } else { [string] $response.Content }
    if (-not $content.TrimStart().StartsWith('{')) {
        throw 'pricing/effective did not return a JSON object.'
    }
    # ConvertFrom-Json echoes the malformed fragment in its error; name the
    # failure, never the payload.
    try {
        return ConvertFrom-Json -InputObject $content -ErrorAction Stop
    }
    catch {
        throw 'pricing/effective did not return valid JSON.'
    }
}

# WinSW v3 = self-contained single-file .NET 8; runs on a vanilla Windows x64
# machine with no .NET runtime installed, which is why it is the pinned asset.
# Upstream publishes no checksums for v3 alphas, so this hash was computed from
# the downloaded release asset and is the trust anchor for every install. Release
# CI bundles this exact asset into the Windows zip after re-checking it against
# this pin, so the bundle lane and the download lane prove the same bytes.
$script:WinSWVersion = 'v3.0.0-alpha.11'
$script:WinSWFileName = 'WinSW-x64.exe'
$script:WinSWSha256 = 'a2daa6a33a9c2b791ae31d9092e7935c339d1e03e89bfb747618ce2f4e819e20'
$script:WinSWDownloadUrl = "https://github.com/winsw/winsw/releases/download/$($script:WinSWVersion)/$($script:WinSWFileName)"

# Firewall remote scope for the coworker inbound rule. 'Any' means the whole
# LAN can reach the service (the rule is Private-profile only, so public
# networks stay closed). Tighten to a single subnet like '192.168.1.0/24' if
# the LAN should not see it. A single string only — an array would silently
# break the probe/matching logic, so multi-scope is deliberately unsupported.
$script:CoworkerAllowedRemoteAddress = 'Any'

# Validates the declared scope once at dot-source time: everything downstream
# (rule creation, matching, probing) assumes a single non-empty string, and a
# malformed one must fail HERE — before any mutation — not inside the firewall
# probe where it would silently read as uncovered or uncoverable.
if ($script:CoworkerAllowedRemoteAddress -isnot [string] -or [string]::IsNullOrWhiteSpace($script:CoworkerAllowedRemoteAddress)) {
    throw 'CoworkerAllowedRemoteAddress must be a single non-empty string — either ''Any'' or one subnet/host like ''192.168.1.0/24''. Multi-scope lists are unsupported.'
}
# Grammar validation happens at the END of this file, after ConvertTo-IPv4Range
# is defined — dot-sourcing executes top to bottom, so calling it here would
# fail. See Assert-CoworkerScopeGrammar.

function Assert-Administrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal]::new($identity)
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'This script must run in an elevated (Administrator) PowerShell session.'
    }
}

# Every script in this deployment requires pwsh 7+: the files are UTF-8 without
# BOM and contain non-ASCII characters, which Windows PowerShell 5.1 misdecodes
# (cp1252) into parse errors. Check before any mutation so 5.1 fails fast.
function Assert-Pwsh7 {
    if ($PSVersionTable.PSVersion.Major -lt 7) {
        throw "These scripts require PowerShell 7 or later (pwsh). You are running $($PSVersionTable.PSVersion). Install pwsh and re-run: winget install Microsoft.PowerShell"
    }
}

function Write-Step {
    param([Parameter(Mandatory)] [string] $Message)
    Write-Host "==> $Message" -ForegroundColor Cyan
}

function Test-FileHash {
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [string] $ExpectedSha256,
        [Parameter(Mandatory)] [string] $Label
    )
    if (-not (Test-Path -LiteralPath $Path)) {
        throw "$Label not found at $Path"
    }
    $actual = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actual -ne $ExpectedSha256.ToLowerInvariant()) {
        throw "$Label SHA256 mismatch.`n  expected: $($ExpectedSha256.ToLowerInvariant())`n  actual:   $actual`nRefusing to continue — the artifact may be corrupted or substituted."
    }
}

# Release zips ship next to a checksums.txt covering every asset. Parsing the
# matching row out of it is mechanical work no operator should do by hand.
function Get-ReleaseChecksumRow {
    param(
        [Parameter(Mandatory)] [string] $ChecksumsText,
        [Parameter(Mandatory)] [string] $AssetName
    )
    $pattern = '^([0-9a-fA-F]{64}) [ \*]?' + [regex]::Escape($AssetName) + '\s*$'
    $rows = @($ChecksumsText -split "`r?`n" | Where-Object { $_ -match $pattern })
    if ($rows.Count -ne 1) {
        throw "Expected exactly one checksum row for $AssetName, found $($rows.Count) — the release is incomplete or corrupted."
    }
    return ([regex]::Match($rows[0], $pattern)).Groups[1].Value.ToLowerInvariant()
}

# Downloads checksums.txt once per invocation and verifies the keeper zip
# against it. Used whenever the operator does not paste a hash manually —
# which should be always.
function Assert-KeeperZipVerified {
    param(
        [Parameter(Mandatory)] [string] $ZipPath,
        [string] $ExpectedSha256
    )
    if (-not $ExpectedSha256) {
        Write-Step 'Fetching release checksums'
        $checksumsText = (Invoke-WebRequest -Uri "$($script:KeeperReleaseDownloadBase)/checksums.txt" -UseBasicParsing).Content
        $ExpectedSha256 = Get-ReleaseChecksumRow -ChecksumsText $checksumsText -AssetName $script:KeeperAssetName
    }
    Test-FileHash -Path $ZipPath -ExpectedSha256 $ExpectedSha256 -Label 'Keeper release zip'
}

# Downloads a release artifact into a temp path and verifies it. A cached file
# that fails verification is deleted and fetched once more — a poisoned partial
# download must never wedge the operator behind the same hash error forever.
# $Verify is a scriptblock that throws when the file is bad.
function Save-VerifiedDownload {
    param(
        [Parameter(Mandatory)] [string] $Url,
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [string] $Label,
        [Parameter(Mandatory)] [scriptblock] $Verify
    )
    for ($attempt = 1; $attempt -le 2; $attempt++) {
        if (-not (Test-Path -LiteralPath $Path)) {
            Invoke-WebRequest -Uri $Url -OutFile $Path -UseBasicParsing
        }
        try {
            & $Verify
            return $Path
        }
        catch {
            if ($attempt -eq 2) { throw }
            Write-Host "  cached $Label failed verification — deleting $Path and re-downloading" -ForegroundColor DarkYellow
            Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
        }
    }
}

# Full zero-input path: download the pinned zip into a temp file and verify it.
function Save-KeeperReleaseZip {
    $zipPath = Join-Path $env:TEMP $script:KeeperAssetName
    return Save-VerifiedDownload `
        -Url "$($script:KeeperReleaseDownloadBase)/$($script:KeeperAssetName)" `
        -Path $zipPath -Label 'Keeper release zip' `
        -Verify { Assert-KeeperZipVerified -ZipPath $zipPath }
}

function Assert-HealthyEndpoint {
    param(
        [Parameter(Mandatory)] [string] $Url,
        [Parameter(Mandatory)] [string] $Label,
        [int] $TimeoutSeconds = 10
    )
    # Redirects are refused: a 302 whose target answers 200 is NOT readiness of
    # this endpoint — Invoke-WebRequest follows redirects by default, so without
    # -MaximumRedirection 0 a misconfigured or hijacked endpoint passes.
    try {
        $response = Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec $TimeoutSeconds -Method Get -MaximumRedirection 0
    }
    catch {
        # Sanitized: the exception message embeds the server's HTTP reason
        # phrase, which an untrusted or misconfigured endpoint controls, and
        # the URL (which may carry a base path). Neither belongs in console or
        # log output. Emit the fixed label plus a numeric status or category.
        $httpResponse = $_.Exception.Response
        if ($httpResponse) {
            throw "$Label returned HTTP $([int] $httpResponse.StatusCode), expected 200"
        }
        throw "$Label did not answer (connection refused, timeout, or redirect refused)"
    }
    if ($response.StatusCode -ne 200) {
        throw "$Label returned HTTP $($response.StatusCode), expected 200"
    }
}

# Retries a health endpoint until it answers 200 or the deadline passes.
# Service startup is not instant; a single probe false-fails slow boots.
function Wait-HealthyEndpoint {
    param(
        [Parameter(Mandatory)] [string] $Url,
        [Parameter(Mandatory)] [string] $Label,
        [int] $TimeoutSeconds = 30
    )
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $lastError = $null
    while ((Get-Date) -lt $deadline) {
        try {
            Assert-HealthyEndpoint -Url $Url -Label $Label -TimeoutSeconds 5
            return
        }
        catch {
            $lastError = $_.Exception.Message
            Start-Sleep -Milliseconds 800
        }
    }
    throw "$Label did not become healthy within ${TimeoutSeconds}s: $lastError"
}

function Get-CoworkerEnvPath {
    # Beside the exe, exactly like the incumbent keeper: the service reads its
    # own directory by default (no -env argument), and the parent Program
    # Files directory is admin-only-writable, so the service can read but never
    # rewrite or delete the credentials.
    return Join-Path $script:CoworkerAppRoot '.env'
}

# godotenv v1.5.1's loadFile builds a Go map and applies it with os.Setenv in
# MAP ITERATION ORDER (random). On Windows environment variables are case-
# insensitive, so 'app_port' and 'APP_PORT' are two map keys targeting ONE
# variable — whichever the map yields last wins, nondeterministically. The
# keeper calls godotenv.Overload (internal/config/config.go), so this applies
# to real startups. A file containing such a pair cannot be inherited safely:
# an override can be silently defeated. Fail loudly instead of shipping a
# config whose effective port depends on chance.
function Assert-DotenvNoCaseCollisions {
    param([Parameter(Mandatory)] $Parsed, [string] $Source = 'env file')
    $seen = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($key in $Parsed.Entries.Keys) {
        if ($seen.ContainsKey($key)) {
            $prior = $seen[$key]
            if ($prior -cne $key) {
                throw "$Source defines both '$prior' and '$key'. Windows environment variables are case-insensitive and godotenv applies its map in random order, so the effective value would be nondeterministic. Remove one of them before installing."
            }
            continue
        }
        $seen[$key] = $key
    }
}

# Inheritance risk report. The coworker env is derived by inheriting every
# incumbent key and overriding a fixed set (user decision: full inheritance,
# TZ untouched). That is intentional, but it means an incumbent auth, proxy,
# or secret setting silently becomes active in a second process serving other
# users. Nothing here blocks — the values may be exactly what is wanted — but
# each crossed boundary is named so an unexpected one is visible at install
# time rather than discovered in production. Values are never printed.
function Get-DotenvInheritanceRisks {
    param(
        [Parameter(Mandatory)] $Parsed,
        [string[]] $OverriddenKeys = @()
    )
    $overridden = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($k in @($OverriddenKeys)) { if ($k) { [void]$overridden.Add($k) } }

    $risks = [System.Collections.Generic.List[object]]::new()
    foreach ($key in $Parsed.Entries.Keys) {
        if ($overridden.Contains($key)) { continue }
        $upper = $key.ToUpperInvariant()
        # Secret classification must be tested FIRST: a key can be both
        # auth-shaped and secret-shaped (OIDC_CLIENT_SECRET), and matching the
        # auth branch first would print the value instead of redacting it.
        $category = $null
        if ($upper -match 'PASSWORD|PASSWD|SECRET|TOKEN|CREDENTIAL|PRIVATE_KEY|_KEY$') { $category = 'secret present in the coworker env file' }
        elseif ($upper -match 'OIDC|OAUTH|SSO|^AUTH_|_AUTH$|^LOGIN_') { $category = 'auth setting crosses boundary' }
        elseif ($upper -match 'PROXY|FORWARDED|BASE_PATH|TRUSTED_') { $category = 'proxy/path trust crosses boundary' }
        if (-not $category) { continue }
        # Key name and category only — NEVER the value. Two leaks proved this
        # necessary: an inherited `AUTH_URL=https://h/?p=$PASSWORD` already
        # carries the expanded secret, and `HTTPS_PROXY=http://user:pw@h`
        # embeds a credential. Any preview of a non-secret-shaped key can
        # therefore expose a secret, so no value is printed at all.
        $risks.Add([pscustomobject]@{ Key = $key; Category = $category })
    }
    return $risks
}

# Writes text as UTF-8 without BOM. godotenv v1.5.1 has no BOM handling: BOM
# bytes corrupt the first key and the keeper refuses to start. WinSW's XML
# reader is fine either way, but one writer keeps this uniform.
function Write-Utf8NoBom {
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [string] $Text
    )
    [IO.File]::WriteAllText($Path, $Text, [System.Text.UTF8Encoding]::new($false))
}

# Health endpoints for the DEPLOYED coworker config, not the default layout.
# APP_BASE_PATH is a supported inherited setting: when present, the keeper
# serves every route under that prefix — including /healthz and /readyz — and
# the root paths answer 404. Every probe in every script must use these URLs
# or a healthy keeper reads as broken.
# Port of Go's path.Clean for URL paths: collapses duplicate slashes, resolves
# '.' and '..' lexically (popping where possible, anchoring at root). The
# keeper cleans APP_BASE_PATH this way before serving, so probe URLs must be
# built from the cleaned form — '/team//api/../keeper' must probe
# '/team/keeper/...' or the gate attacks a path the keeper never registered.
function ConvertTo-GoCleanPath {
    param([Parameter(Mandatory)] [AllowEmptyString()] [string] $Path)
    if ($Path -eq '') { return '' }
    $absolute = $Path.StartsWith('/')
    $out = [System.Collections.Generic.List[string]]::new()
    foreach ($seg in ($Path -split '/')) {
        # Ordinal tests only: culture-aware -eq treats a zero-width joiner as
        # equal to '' and to '.', which would DISCARD a legitimate path
        # segment that Go's byte comparison preserves.
        if ([string]::Equals($seg, '', [System.StringComparison]::Ordinal)) { continue }
        if ([string]::Equals($seg, '.', [System.StringComparison]::Ordinal)) { continue }
        if ([string]::Equals($seg, '..', [System.StringComparison]::Ordinal)) {
            if ($out.Count -gt 0 -and -not [string]::Equals($out[$out.Count - 1], '..', [System.StringComparison]::Ordinal)) {
                $out.RemoveAt($out.Count - 1)
            }
            elseif (-not $absolute) {
                $out.Add('..')
            }
            continue
        }
        $out.Add($seg)
    }
    $joined = $out -join '/'
    if ($absolute) { $joined = "/$joined" }
    if ($joined -eq '' -and $absolute) { $joined = '/' }
    return $joined
}

function Get-CoworkerHealthUrls {
    param([string] $ParserPath)
    $base = ''
    $envPath = Get-CoworkerEnvPath
    if (Test-Path -LiteralPath $envPath -PathType Leaf) {
        try {
            $entries = Read-CoworkerEnv -ParserPath $ParserPath
            # Case-insensitive lookup: godotenv keys are case-sensitive in the
            # FILE, but Windows environment variables are not — the keeper
            # reads APP_BASE_PATH from the process env, where any case spelling
            # resolves. A lowercase-only key is therefore effective config.
            $baseKey = $null
            foreach ($k in $entries.Keys) {
                if ([string]::Equals($k, 'APP_BASE_PATH', [System.StringComparison]::OrdinalIgnoreCase)) { $baseKey = $k; break }
            }
            if ($baseKey) {
                $base = [string]$entries[$baseKey]
                $base = $base.Trim()
                # Same contract as the incumbent helper: the keeper rejects a
                # nonempty relative base path — probing it would hit a route it
                # refuses to serve, so treat it as absent.
                if ($base -and -not $base.StartsWith('/')) {
                    $base = ''
                }
                else {
                    $base = ConvertTo-GoCleanPath $base
                    $base = $base.TrimEnd('/')
                }
            }
        }
        catch {
            # Same contract as Get-KeeperHealthUrl: only CONTENT parse failures
            # fall back to root URLs. Parser resolution/hash/exec failures are a
            # tampered or broken deployment tool and must surface as themselves
            # — a rollback lane interpreting them as "unhealthy keeper" would
            # undo a perfectly good deployment.
            if ($_.Exception.Message -notmatch 'env-file-parse|env-file-invalid|env-file-unreadable') {
                throw
            }
            $base = ''
        }
    }
    return @{
        Health  = "http://127.0.0.1:$($script:CoworkerPort)$(Join-UrlPathSegments -BasePath $base -Suffix 'healthz')"
        Readyz  = "http://127.0.0.1:$($script:CoworkerPort)$(Join-UrlPathSegments -BasePath $base -Suffix 'readyz')"
        Base    = $base
    }
}

# Reads a dotenv file through the bundled Go parser and returns the entries as
# an ordinal (case-sensitive) dictionary — the same shape the retired parser
# produced, so consumers need no case handling of their own. Parse failure is
# never a silent empty map: the caller decides what absence means, but a file
# that exists and does not parse is always an error.
function Read-DotenvEntries {
    param(
        [Parameter(Mandatory)] [string] $EnvFilePath,
        [string] $ParserPath
    )
    $result = Invoke-CoworkerDeployParser -Command 'dotenv' -File $EnvFilePath -ParserPath $ParserPath
    $entries = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
    foreach ($e in @($result.entries)) {
        if (-not $entries.ContainsKey([string]$e.key)) {
            $entries[[string]$e.key] = [string]$e.value
        }
    }
    return $entries
}

# Legacy reader used by the deployment gates — thin wrapper so every consumer
# shares exactly one parse path: the bundled Go helper.
function Read-CoworkerEnv {
    param([string] $ParserPath)
    $path = Get-CoworkerEnvPath
    if (-not (Test-Path -LiteralPath $path)) {
        throw "Coworker env file not found at $path — install first."
    }
    return ,(Read-DotenvEntries -EnvFilePath $path -ParserPath $ParserPath)
}

# ---------------------------------------------------------------------------
# Deployment parser boundary.
#
# Every .env, CPA command-line, or CPA config.yaml read goes through the
# coworker-deploy-parser Go helper (cmd/coworker-deploy-parser) — never a
# hand-written PowerShell grammar. One function owns BOTH resolution (where the
# binary comes from) and invocation (how it is run), so no caller can invent its
# own fallback.
#
# Trust model: no digest is hardcoded. Release CI builds the parser and ships it
# in the Windows zip's coworker-deploy\ folder, so it is trusted through that
# zip's row in the release checksums.txt — the same chain
# Assert-KeeperZipVerified applies to the keeper zip. An explicit -ParserPath
# can additionally be hash-checked with -ParserSha256.
#
# Resolution order (no download lane):
#   1. explicit -ParserPath (offline administration)
#   2. the bundle copy beside these scripts — before the installed copy because
#      the folder being run is the authoritative generation, and the INSTALLED
#      parser is the one an upgrade is replacing
#   3. the installed copy in the app root
# scripts/build-coworker-deploy-parser.sh confirms the parser source still builds.
# ---------------------------------------------------------------------------

function Resolve-CoworkerDeployParser {
    param(
        [string] $ParserPath,
        [string] $ParserSha256
    )
    if ($ParserSha256 -and -not $ParserPath) {
        throw '-ParserSha256 verifies an explicit -ParserPath and cannot be used without one.'
    }
    if ($ParserPath) {
        if (-not (Test-Path -LiteralPath $ParserPath -PathType Leaf)) {
            throw "Deployment parser not found at $ParserPath (explicit path)"
        }
        # The native launcher does not use PowerShell's relative path resolution.
        $resolvedPath = Convert-Path -LiteralPath $ParserPath -ErrorAction Stop
        if ($ParserSha256) {
            Test-FileHash -Path $resolvedPath -ExpectedSha256 $ParserSha256 -Label 'coworker-deploy-parser'
        }
        return $resolvedPath
    }

    $searched = @()
    if ($PSScriptRoot) {
        $searched += (Join-Path $PSScriptRoot 'coworker-deploy-parser.exe')
    }
    $searched += (Join-Path $script:CoworkerAppRoot 'coworker-deploy-parser.exe')
    # Running from the install folder makes both paths identical; one probe is
    # enough and the not-found message must not list the same path twice.
    $searched = @($searched | Select-Object -Unique)
    foreach ($candidate in $searched) {
        if (Test-Path -LiteralPath $candidate -PathType Leaf) {
            return $candidate
        }
    }

    $lookedAt = ($searched | ForEach-Object { "  $_" }) -join "`n"
    throw @"
Deployment parser (coworker-deploy-parser.exe) not found. Looked at:
$lookedAt
Fix one of:
  1. Run these scripts from the coworker-deploy\ folder of the Windows release zip (it ships the parser beside the scripts), or
  2. Restore coworker-deploy-parser.exe into the install folder ($($script:CoworkerAppRoot)) from that zip, or
  3. Pass -ParserPath <exe> (Install-CoworkerKeeper.ps1 also accepts -ParserSha256 to hash-check it).
"@
}

# Parser requests may carry secrets, so pass them only on stdin, not
# on the command line or in logs.
function Invoke-CoworkerDeployParser {
    param(
        [Parameter(Mandatory)] [ValidateSet('dotenv', 'dotenv-derive', 'cpa-command', 'yaml-plugins-dir')] [string] $Command,
        [string] $File,
        [object] $Request,
        [string] $ParserPath
    )
    $exe = Resolve-CoworkerDeployParser -ParserPath $ParserPath
    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $exe
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardInputEncoding = [System.Text.UTF8Encoding]::new($false)
    $psi.StandardOutputEncoding = [System.Text.UTF8Encoding]::new($false)
    $psi.StandardErrorEncoding = [System.Text.UTF8Encoding]::new($false)
    $psi.ArgumentList.Add($Command)
    if ($File) {
        $psi.ArgumentList.Add('--file')
        $psi.ArgumentList.Add($File)
    }
    $proc = [System.Diagnostics.Process]::new()
    $proc.StartInfo = $psi
    [void]$proc.Start()
    # Async drains start BEFORE the stdin write: a child that never reads its
    # stdin would otherwise stall the write outside the timeout bound.
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()
    if ($null -ne $Request) {
        $json = if ($Request -is [string]) { $Request } else { $Request | ConvertTo-Json -Compress -Depth 8 }
        # Async write, then a bounded wait: Close() flushes synchronously and
        # would block outside the 30s bound on a child that never reads. The
        # payload is small, so an incomplete write within 5s means a hung
        # child, which the kill path below handles.
        $writeTask = $proc.StandardInput.WriteAsync($json)
        [void]$writeTask.Wait(5000)
    }
    try { $proc.StandardInput.Close() } catch { }
    if (-not $proc.WaitForExit(30000)) {
        try { $proc.Kill() } catch { }
        throw "coworker-deploy-parser $Command did not exit within 30s"
    }
    $out = $outTask.GetAwaiter().GetResult()
    $errText = $errTask.GetAwaiter().GetResult()
    if ($proc.ExitCode -ne 0) {
        # stderr carries only a fixed diagnostic category by design — safe to
        # include; stdout is empty on failure.
        throw "coworker-deploy-parser $Command failed (exit $($proc.ExitCode)): $errText"
    }
    if (-not $out.Trim()) {
        throw "coworker-deploy-parser $Command produced no output"
    }
    try {
        return ($out | ConvertFrom-Json -ErrorAction Stop)
    }
    catch {
        throw "coworker-deploy-parser $Command returned malformed JSON"
    }
}

# ---------------------------------------------------------------------------
# Atomic protected env publish.
#
# The defect this fixes: the old flow wrote secret bytes into a staging file
# and only THEN locked its DACL — the plaintext sat under the inherited
# (possibly permissive) descriptor in between — and published through
# Move-Item -Force, whose PowerShell provider may delete the destination
# first, so a failure mid-move strands either nothing or the wrong bytes.
# Here the staging file never exists without its final DACL: .NET's
# FileSystemAclExtensions.Create applies the security descriptor AT creation,
# before one byte of secret is written. Publish is a single .NET File.Move in
# the same directory (a rename, not a copy), so the target path either shows
# the old bytes or the new protected bytes — never a half-written secret and
# never nothing.
# ---------------------------------------------------------------------------

# Builds the standard env-file security descriptor: SYSTEM and Administrators
# full control, the service identity read-only, nothing inherited.
function New-CoworkerEnvFileSecurity {
    $sec = [System.Security.AccessControl.FileSecurity]::new()
    $sec.SetAccessRuleProtection($true, $false)
    # Well-known SIDs, not localized names: 'NT AUTHORITY\SYSTEM' is
    # 'NT-AUTORITÄT\SYSTEM' on a German Windows and the throw would land
    # mid-install with secrets half-written. SIDs are language-independent.
    foreach ($grant in @(
        @{ Identity = [System.Security.Principal.SecurityIdentifier]::new('S-1-5-18'); Rights = 'FullControl' },
        @{ Identity = [System.Security.Principal.SecurityIdentifier]::new('S-1-5-32-544'); Rights = 'FullControl' },
        @{ Identity = $script:CoworkerServiceIdentity; Rights = 'Read' }
    )) {
        $rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
            $grant.Identity, $grant.Rights, 'None', 'None', 'Allow')
        $sec.AddAccessRule($rule)
    }
    return ,$sec
}

# Publishes rendered env text to TargetPath with no unprotected instant.
# Replacement lane: the old bytes are copied to a unique protected backup
# BEFORE the rename, and the pair is recorded in PreservedPairs so the unwind
# restores them. Create lane: the final path is claimed only by the rename.
function Publish-CoworkerEnv {
    param(
        [Parameter(Mandatory)] [string] $TargetPath,
        [Parameter(Mandatory)] [string] $EnvText,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.Generic.List[object]] $PreservedPairs,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.Generic.List[string]] $CreatedFiles
    )
    $targetExists = Test-Path -LiteralPath $TargetPath -PathType Leaf
    $stage = "$TargetPath.staging-$([guid]::NewGuid().ToString('N').Substring(0,8))"
    # The staging file carries the fresh secret from the moment of creation
    # until the rename consumes it. NO failure lane may leave it behind, and
    # it is invisible to the unwind (not in CreatedFiles/PreservedPairs) —
    # hence one finally covering the whole publish, not just the rename.
    try {
        $sec = New-CoworkerEnvFileSecurity
        # CreateNew + the DACL in one call: the file exists ONLY under its final
        # protection, and a name collision fails rather than clobbering.
        $fs = [System.IO.FileSystemAclExtensions]::Create(
            [System.IO.FileInfo]::new($stage),
            [System.IO.FileMode]::CreateNew,
            [System.IO.FileAccess]::Write,
            [System.IO.FileShare]::None,
            4096,
            [System.IO.FileOptions]::None,
            $sec)
        try {
            $bytes = [System.Text.UTF8Encoding]::new($false).GetBytes($EnvText)
            $fs.Write($bytes, 0, $bytes.Length)
            $fs.Flush($true)  # to disk before the rename — not just the OS cache
        }
        finally { $fs.Close() }
        # Breadcrumb only: the finally below removes the stage on EVERY path,
        # so crash recovery must never be pointed at it as a recovery source.
        Add-CoworkerJournalEntry "env-stage-attempted=$stage"

        if ($targetExists) {
            # Preserve prior bytes into an equally protected file BEFORE
            # touching the live one: the unwind must never re-publish plaintext
            # credentials under a permissive inherited descriptor.
            $backup = "$TargetPath.preserved-$(Get-Date -Format 'yyyyMMdd-HHmmss')-$([guid]::NewGuid().ToString('N').Substring(0,8))"
            $bsec = New-CoworkerEnvFileSecurity
            $bytes = [IO.File]::ReadAllBytes($TargetPath)
            $bfs = [System.IO.FileSystemAclExtensions]::Create(
                [System.IO.FileInfo]::new($backup),
                [System.IO.FileMode]::CreateNew,
                [System.IO.FileAccess]::Write,
                [System.IO.FileShare]::None,
                4096,
                [System.IO.FileOptions]::None,
                $bsec)
            try {
                $bfs.Write($bytes, 0, $bytes.Length)
                $bfs.Flush($true)
            }
            finally { $bfs.Close() }
            # Tracked only once the backup is durable: a Create/Write failure
            # must not leave a ledger record pointing at a truncated copy that
            # the unwind would then present as a valid recovery source.
            $PreservedPairs.Add([pscustomobject]@{ Target = $TargetPath; Backup = $backup; Sddl = $null; IsEnv = $true })
            # The prior DACL travels with the pair: restoration must bring back
            # the operator's descriptor, not the stricter one this attempt
            # invented.
            $priorSddl = (Get-Acl -LiteralPath $TargetPath).Sddl
            # The record exists (created above); attach the descriptor now that
            # it is readable.
            foreach ($tracked in @($PreservedPairs)) {
                if ($tracked -and $tracked.Backup -eq $backup) { $tracked.Sddl = $priorSddl }
            }
            # The prior descriptor is the operator's security posture — crash
            # recovery must restore it, and memory dies with the process.
            Add-CoworkerJournalEntry "env-replace=$TargetPath|backup=$backup|sddl=$priorSddl"
        }

        # One same-directory rename. overwrite=$true is legitimate ONLY in the
        # recorded-replacement lane — every other overwrite would be foreign.
        [IO.File]::Move($stage, $TargetPath, $targetExists)
        if (-not $targetExists) {
            $CreatedFiles.Add($TargetPath)
            Add-CoworkerJournalEntry "env-create=$TargetPath"
        }
    }
    finally {
        # After a successful move the stage no longer exists — this is a no-op.
        Remove-Item -LiteralPath $stage -Force -ErrorAction SilentlyContinue
    }
}

# ---------------------------------------------------------------------------
# Proven-delta directory grants.
#
# .NET's AddAccessRule merges same-SID Allow ACEs that share inheritance flags
# by OR-ing their masks, so "undo what we added" can never be derived from the
# shape of the result — a pre-existing grant may have absorbed the addition.
# These two functions therefore record, per SID, the EXACT explicit Allow ACEs
# before the change and the expected set after it, and undo only when the live
# DACL still matches that expected set exactly. Anything else is ambiguous and
# left alone: removing an ACE merely because it looks like ours is how
# pre-existing operator grants die.
# ---------------------------------------------------------------------------

# Captures the explicit (non-inherited) Allow ACEs of one SID on a path as
# comparable records: rights (with Synchronize masked off, since .NET adds it
# to every ACE it writes), inheritance, propagation.
function Get-CoworkerSidAclState {
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [string] $Sid
    )
    $syncBit = [int][System.Security.AccessControl.FileSystemRights]::Synchronize
    $acl = Get-Acl -LiteralPath $Path
    $records = @()
    foreach ($ace in @($acl.Access)) {
        if ($ace.AccessControlType -ne 'Allow') { continue }
        if ($ace.IsInherited) { continue }
        try {
            $aceSid = $ace.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value
        }
        catch { continue }
        if ($aceSid -ne $Sid) { continue }
        $records += [pscustomobject]@{
            Rights      = ([int]$ace.FileSystemRights -band (-bnot $syncBit))
            Inheritance = [int]$ace.InheritanceFlags
            Propagation = [int]$ace.PropagationFlags
        }
    }
    return ,@($records | Sort-Object Rights, Inheritance, Propagation)
}

# Adds one additive inheritable grant for the service identity on a directory,
# recording the before/expected-after state into the caller's snapshot list.
# If coverage already exists (an ACE that already grants at least the wanted
# rights with the same inheritance), this is a no-op with no mutation record.
function Grant-CoworkerDirectoryAccess {
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [ValidateSet('Modify', 'ReadAndExecute', 'Read')] [string] $Rights,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.Generic.List[object]] $AclSnapshots
    )
    $sid = (New-Object System.Security.Principal.NTAccount($script:CoworkerServiceIdentity)).Translate([System.Security.Principal.SecurityIdentifier]).Value
    $wantRights = [int][System.Security.AccessControl.FileSystemRights]::$Rights
    $syncBit = [int][System.Security.AccessControl.FileSystemRights]::Synchronize
    $inherit = [System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit

    $before = Get-CoworkerSidAclState -Path $Path -Sid $sid
    # Coverage test: an explicit Allow for this SID that already includes every
    # wanted right bit with full container+object inheritance makes this a no-op.
    $covered = $false
    foreach ($rec in $before) {
        # InheritanceFlags say where the ACE applies; PropagationFlags say
        # whether it applies HERE at all. An InheritOnly-propagated ACE covers
        # children but grants nothing on this directory — it must not count.
        if (($rec.Rights -band $wantRights) -eq ($wantRights -band (-bnot $syncBit)) -and
            ($rec.Inheritance -band [int]$inherit) -eq [int]$inherit -and
            $rec.Propagation -eq [int][System.Security.AccessControl.PropagationFlags]::None) {
            $covered = $true
            break
        }
    }
    if ($covered) {
        Write-Host "  suitable grant for the service identity already present on $Path — no-op" -ForegroundColor DarkYellow
        return
    }

    $acl = Get-Acl -LiteralPath $Path
    $rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
        $script:CoworkerServiceIdentity, $Rights, 'ContainerInherit,ObjectInherit', 'None', 'Allow')
    $acl.AddAccessRule($rule)
    Set-Acl -LiteralPath $Path -AclObject $acl

    # Proven-delta record: the undo may run only while the live DACL still
    # shows exactly these before/after states for this SID.
    $after = Get-CoworkerSidAclState -Path $Path -Sid $sid
    $AclSnapshots.Add([pscustomobject]@{
        Path        = $Path
        GrantSid    = $sid
        BeforeAces  = $before
        AfterAces   = $after
        Rights      = $Rights
    })
    Add-CoworkerJournalEntry "grant-added=$Path|rights=$Rights"
}

# Compares two sorted ACE-record sets for exact equality.
function Test-CoworkerAclStateEqual {
    param($A, $B)
    $aa = @($A); $bb = @($B)
    if ($aa.Count -ne $bb.Count) { return $false }
    for ($i = 0; $i -lt $aa.Count; $i++) {
        if ($aa[$i].Rights -ne $bb[$i].Rights -or
            $aa[$i].Inheritance -ne $bb[$i].Inheritance -or
            $aa[$i].Propagation -ne $bb[$i].Propagation) { return $false }
    }
    return $true
}

# Reverses exactly one proven grant delta. Three live states are safe to act
# on: the before-state (someone already undid it — nothing to do) and the
# after-state (undo the exact difference). ANY other state means intervening
# edits we cannot reason about — leave the DACL untouched and report.
# Returns $true when the path needs no further attention, $false on ambiguity.
function Undo-CoworkerDirectoryGrant {
    param(
        [Parameter(Mandatory)] $Snapshot
    )
    $live = Get-CoworkerSidAclState -Path $Snapshot.Path -Sid $Snapshot.GrantSid
    if (Test-CoworkerAclStateEqual -A $live -B $Snapshot.BeforeAces) {
        return $true  # already back at the pre-install state
    }
    if (-not (Test-CoworkerAclStateEqual -A $live -B $Snapshot.AfterAces)) {
        return $false  # intervening edits — ambiguity, leave alone
    }
    # Reverse the exact delta: remove every ACE in After that is not in Before,
    # and restore any Before ACE whose mask was merged (widened) by the grant.
    $syncBit = [int][System.Security.AccessControl.FileSystemRights]::Synchronize
    $acl = Get-Acl -LiteralPath $Snapshot.Path
    # Exact-removal pass: ACEs present in After but absent from Before.
    foreach ($afterAce in @($Snapshot.AfterAces)) {
        $stillInBefore = $false
        foreach ($beforeAce in @($Snapshot.BeforeAces)) {
            if ($beforeAce.Rights -eq $afterAce.Rights -and
                $beforeAce.Inheritance -eq $afterAce.Inheritance -and
                $beforeAce.Propagation -eq $afterAce.Propagation) { $stillInBefore = $true; break }
        }
        if ($stillInBefore) { continue }
        # Find the matching live ACE and remove exactly it.
        foreach ($ace in @($acl.Access)) {
            if ($ace.AccessControlType -ne 'Allow' -or $ace.IsInherited) { continue }
            try {
                $aceSid = $ace.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value
            }
            catch { continue }
            if ($aceSid -ne $Snapshot.GrantSid) { continue }
            $rightsNoSync = [int]$ace.FileSystemRights -band (-bnot $syncBit)
            if ($rightsNoSync -eq $afterAce.Rights -and
                [int]$ace.InheritanceFlags -eq $afterAce.Inheritance -and
                [int]$ace.PropagationFlags -eq $afterAce.Propagation) {
                [void]$acl.RemoveAccessRule($ace)
                break
            }
        }
    }
    # Restore pass: a Before ACE whose mask was widened by merging must come
    # back at its original mask. If the merge target survived removal above,
    # re-add the original shape — .NET re-merges masks on add, so this only
    # runs after the widened ACE was removed.
    foreach ($beforeAce in @($Snapshot.BeforeAces)) {
        $presentExact = $false
        foreach ($afterAce in @($Snapshot.AfterAces)) {
            if ($beforeAce.Rights -eq $afterAce.Rights -and
                $beforeAce.Inheritance -eq $afterAce.Inheritance -and
                $beforeAce.Propagation -eq $afterAce.Propagation) { $presentExact = $true; break }
        }
        if ($presentExact) { continue }
        $inheritFlags = [System.Security.AccessControl.InheritanceFlags]$beforeAce.Inheritance
        $propFlags = [System.Security.AccessControl.PropagationFlags]$beforeAce.Propagation
        $restored = New-Object System.Security.AccessControl.FileSystemAccessRule(
            $script:CoworkerServiceIdentity, [System.Security.AccessControl.FileSystemRights]$beforeAce.Rights, $inheritFlags, $propFlags, 'Allow')
        [void]$acl.AddAccessRule($restored)
    }
    Set-Acl -LiteralPath $Snapshot.Path -AclObject $acl -ErrorAction Stop
    # Verify, never assume: the live state must now equal the before-state.
    $final = Get-CoworkerSidAclState -Path $Snapshot.Path -Sid $Snapshot.GrantSid
    return (Test-CoworkerAclStateEqual -A $final -B $Snapshot.BeforeAces)
}

# ---------------------------------------------------------------------------
# Firewall coverage probe.
#
# Windows firewall semantics that shape this: block rules beat allow rules;
# rules are profile-scoped; port filters hold lists and ranges; a rule with a
# Program filter covers only that binary. The probe is deliberately
# conservative — any parse uncertainty counts as "not covered", because a
# superfluous narrow port rule is harmless while missing coverage silently
# breaks the whole LAN-visible design. Register and Test share this one
# implementation so the writer and the gate can never diverge.
# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# SCM existence probe.
#
# The defect this fixes (#2/#3): cleanup lanes used Get-Service with errors
# suppressed, so "the service does not exist" and "I could not find out" both
# produced $null — and the null either authorized deletion of a live service's
# files or blocked a legitimate retry. The probe answers exactly one question
# with exit codes, never localized text: sc.exe query exit 0 means present,
# exit 1060 means definitively absent, and EVERYTHING else (access denied 5,
# RPC failure 1722, launch failure, any other code) is an error — indeterminate
# must never silently read as absent.
# ---------------------------------------------------------------------------

# Returns 'Present', 'Absent', or 'PendingDeletion' (sc 1072 — a delete is in
# flight and the service may still be running). Any other code throws.
# Translates a CIM StartMode (+ DelayedAutoStart) into the sc.exe start=
# token. One implementation for every lane: Install's commit, Upgrade's
# restore, Rollback's restore and Register's repair each used to carry their
# own copy, and a divergence there silently mis-restores a service's boot
# policy. Returns $null for an unknown mode so callers decide how loudly to
# complain.
function ConvertTo-ScStartMode {
    param([string] $Mode, [bool] $DelayedAuto)
    switch ($Mode) {
        'Auto' { if ($DelayedAuto) { return 'delayed-auto' } else { return 'auto' } }
        'Manual' { return 'demand' }
        'Disabled' { return 'disabled' }
        default { return $null }
    }
}

# Applies an sc.exe start= value. Throws on nonzero exit — callers that need
# best-effort behavior wrap this in their own try/catch.
function Set-CoworkerServiceStartMode {
    param([Parameter(Mandatory)] [string] $ScStartMode)
    $saved = $PSNativeCommandUseErrorActionPreference
    $PSNativeCommandUseErrorActionPreference = $false
    try {
        & sc.exe config $script:CoworkerServiceName start= $ScStartMode | Out-Null
        $code = $LASTEXITCODE
    }
    finally {
        $PSNativeCommandUseErrorActionPreference = $saved
    }
    if ($code -ne 0) {
        throw "sc.exe config start= $ScStartMode failed with exit code $code — set the service startup type manually in services.msc."
    }
}

function Test-CoworkerServicePresence {
    $savedPref = $PSNativeCommandUseErrorActionPreference
    $PSNativeCommandUseErrorActionPreference = $false
    try {
        & sc.exe query $script:CoworkerServiceName | Out-Null
        $code = $LASTEXITCODE
    }
    catch {
        throw "SCM probe for $($script:CoworkerServiceName) could not run: $($_.Exception.Message)"
    }
    finally {
        $PSNativeCommandUseErrorActionPreference = $savedPref
    }
    if ($code -eq 0) { return 'Present' }
    if ($code -eq 1060) { return 'Absent' }
    if ($code -eq 1072) { return 'PendingDeletion' }
    throw "SCM probe for $($script:CoworkerServiceName) returned exit code $code — service state is indeterminate; refusing to treat it as absent."
}

# Bounded wait for definitive absence after a delete. sc.exe marks services
# for deletion while handles remain open — a successful delete call is NOT
# proof the service is gone. Throws on timeout or indeterminate probe.
function Wait-CoworkerServiceAbsent {
    param([int] $TimeoutSeconds = 20)
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        # PendingDeletion (1072) is not absence — the service still exists
        # until the last handle closes — but it IS progress: keep polling.
        if ((Test-CoworkerServicePresence) -eq 'Absent') { return }
        Start-Sleep -Milliseconds 600
    }
    throw "Service $($script:CoworkerServiceName) was not definitively absent within ${TimeoutSeconds}s — it may be marked-for-deletion with open handles or still stopping."
}

# Returns $true when the active firewall state already allows inbound TCP to
# the coworker port from the declared remote scope — whether by a pre-existing
# broad rule or by our own correct rule.
function Test-CoworkerPortCovered {
    param(
        [int] $Port = $script:CoworkerPort,
        [string] $RemoteScope = $script:CoworkerAllowedRemoteAddress
    )
    try {
        # Get-NetConnectionProfile reports 'DomainAuthenticated' while firewall
        # rules name the same profile 'Domain' — map before comparing or every
        # domain-joined host probes as uncovered.
        $activeProfiles = @(Get-NetConnectionProfile -ErrorAction Stop | ForEach-Object {
            if ($_.NetworkCategory -eq 'DomainAuthenticated') { 'Domain' } else { "$($_.NetworkCategory)" }
        })
        if ($activeProfiles.Count -eq 0) { $activeProfiles = @('Private') }

        $allowRules = @(Get-NetFirewallRule -PolicyStore ActiveStore -Direction Inbound -Action Allow -Enabled True -ErrorAction Stop)
        foreach ($rule in $allowRules) {
            if (-not (Test-FirewallRuleCoversPort -Rule $rule -Port $Port -RemoteScope $RemoteScope -ActiveProfiles $activeProfiles)) { continue }
            # A matching allow is void when an enabled inbound Block rule overlaps
            # the same traffic, because block wins over allow. Blocks are tested
            # for OVERLAP, not containment — a block covering any sub-range of the
            # scope kills coverage for that range even when it covers far less
            # than the whole scope. Unparseable block scope counts as overlap:
            # uncertainty about a block must never read as coverage.
            $blocked = $false
            $blockRules = @(Get-NetFirewallRule -PolicyStore ActiveStore -Direction Inbound -Action Block -Enabled True -ErrorAction Stop)
            foreach ($blockRule in $blockRules) {
                if (Test-FirewallRuleOverlapsScope -Rule $blockRule -Port $Port -RemoteScope $RemoteScope -ActiveProfiles $activeProfiles) {
                    $blocked = $true
                    break
                }
            }
            if (-not $blocked) { return $true }
        }
        return $false
    }
    catch {
        # Uncertainty means uncovered: worst case we create a narrow port rule.
        return $false
    }
}

# Parses one firewall address token into an IPv4 [start,end] uint pair.
# Handles single IPs, CIDR, explicit ranges, and Any; returns $null for
# IPv6, LocalSubnet, keywords, or anything else — callers decide conservative
# behavior per direction. Arithmetic uses doubles, exact below 2^32.
function ConvertTo-IPv4Range {
    param([Parameter(Mandatory)] [string] $Token)
    $t = $Token.Trim()
    $toUint = {
        param($ipStr)
        if ($ipStr -notmatch '^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$') { return $null }
        $o = @([int]$Matches[1], [int]$Matches[2], [int]$Matches[3], [int]$Matches[4])
        foreach ($octet in $o) { if ($octet -gt 255) { return $null } }
        return [double]($o[0] * 16777216 + $o[1] * 65536 + $o[2] * 256 + $o[3])
    }
    if ($t -eq 'Any' -or $t -eq '*') {
        return @{ Start = [double]0; End = [double]4294967295 }
    }
    if ($t -match '^(\d{1,3}\.){3}\d{1,3}/(\d{1,2})$') {
        $parts = $t -split '/'
        $ip = & $toUint $parts[0]
        if ($null -eq $ip) { return $null }
        $prefix = [int]$parts[1]
        if ($prefix -gt 32) { return $null }
        $blockSize = [math]::Pow(2, 32 - $prefix)
        $start = $ip - ($ip % $blockSize)
        return @{ Start = $start; End = $start + $blockSize - 1 }
    }
    if ($t -match '^(\d{1,3}\.){3}\d{1,3}-(\d{1,3}\.){3}\d{1,3}$') {
        $ends = $t -split '-'
        $s = & $toUint $ends[0]
        $e = & $toUint $ends[1]
        if ($null -eq $s -or $null -eq $e) { return $null }
        return @{ Start = [math]::Min($s, $e); End = [math]::Max($s, $e) }
    }
    $single = & $toUint $t
    if ($null -ne $single) {
        return @{ Start = $single; End = $single }
    }
    return $null
}

# Shared shape checks for both allow-containment and block-overlap tests:
# profile intersection, program filter, service filter, protocol and local
# port membership. Returns $true when the rule's non-address shape matches
# traffic to $Port on this host. -ForBlock flips unresolved-filter uncertainty
# to "matches": an allow that cannot be proven to cover is not coverage, but a
# block that cannot be proven irrelevant must be treated as blocking.
function Test-FirewallRuleShapeMatches {
    param(
        [Parameter(Mandatory)] $Rule,
        [Parameter(Mandatory)] [int] $Port,
        [Parameter(Mandatory)] [string[]] $ActiveProfiles,
        [switch] $ForBlock
    )
    # Profile: rule must apply to Any or intersect the active set. An empty
    # profile value is missing data, not "does not apply": for an allow it
    # cannot prove coverage, for a block it must count as potentially blocking.
    $ruleProfile = "$($Rule.Profile)"
    if (-not $ruleProfile) { return [bool]$ForBlock }
    if ($ruleProfile -ne 'Any') {
        $intersects = $false
        foreach ($p in $ActiveProfiles) {
            if ($ruleProfile -match [regex]::Escape($p)) { $intersects = $true; break }
        }
        if (-not $intersects) { return $false }
    }
    # Program filter: a rule bound to another binary does not cover us. A
    # System-program rule matches only the System process, never a userland exe.
    # A MISSING filter object is unknown scope, not "unrestricted": for an
    # allow that is not coverage, for a block it is a potential match.
    $appFilter = $Rule | Get-NetFirewallApplicationFilter -ErrorAction SilentlyContinue
    if (-not $appFilter) { return [bool]$ForBlock }
    if ($appFilter.Program -and $appFilter.Program -ne 'Any') {
        $keeperExe = Join-Path $script:CoworkerAppRoot 'cpa-usage-keeper.exe'
        if ($appFilter.Program -ne $keeperExe) { return $false }
    }
    # Service filter: a rule bound to another service does not cover us. Same
    # uncertainty contract as the program filter: an absent filter object is
    # unknown scope, not unrestricted — not coverage for an allow, a potential
    # match for a block.
    $svcFilter = $Rule | Get-NetFirewallServiceFilter -ErrorAction SilentlyContinue
    if (-not $svcFilter) { return [bool]$ForBlock }
    if ($svcFilter.Service -and $svcFilter.Service -ne 'Any' -and $svcFilter.Service -ne $script:CoworkerServiceName) {
        return $false
    }
    # Protocol and local port: TCP or Any, and the port must fall in the set.
    # Unresolvable filters are uncertainty: not coverage for an allow, but a
    # potential match for a block.
    $portFilter = $Rule | Get-NetFirewallPortFilter -ErrorAction SilentlyContinue
    if (-not $portFilter) { return [bool]$ForBlock }
    # The firewall API reports protocols by name AND by number: TCP can arrive
    # as 'TCP' or as 6, and a numeric 6 failing a string comparison would
    # dismiss a TCP block entirely. Normalize before testing; a protocol that
    # is genuinely not TCP nor unrestricted cannot affect this traffic.
    $proto = "$($portFilter.Protocol)"
    if (-not $proto) {
        # No protocol on the filter object at all: unknown, not "does not
        # apply". An allow cannot prove coverage; a block must be treated as
        # potentially blocking.
        return [bool]$ForBlock
    }
    $isTcpOrAny = ($proto -eq 'TCP' -or $proto -eq 'Any' -or $proto -eq '6' -or $proto -eq '0' -or $proto -eq '256')
    if (-not $isTcpOrAny) { return $false }
    $lp = $portFilter.LocalPort
    if ($lp -and "$lp" -ne 'Any') {
        $covered = $false
        $unresolvedToken = $false
        foreach ($token in @($lp)) {
            foreach ($piece in ("$token" -split ',')) {
                $piece = $piece.Trim()
                if ($piece -match '^(\d+)-(\d+)$') {
                    if ($Port -ge [int]$Matches[1] -and $Port -le [int]$Matches[2]) { $covered = $true }
                }
                elseif ($piece -match '^\d+$' -and [int]$piece -eq $Port) { $covered = $true }
                elseif ($piece -and $piece -notmatch '^\d+(-\d+)?$') {
                    # Named port keywords ('RPC', 'RPC-EPMap', ...) cannot be
                    # evaluated here: for a block they are a potential match.
                    $unresolvedToken = $true
                }
            }
        }
        if (-not $covered) {
            if ($unresolvedToken -and $ForBlock) { return $true }
            return $false
        }
    }
    # Remote port: a rule restricted to specific SOURCE ports cannot carry
    # arbitrary client traffic — clients connect from ephemeral ports, so such
    # a rule neither covers nor blocks what matters. That evaluation is itself
    # uncertain (the ephemeral range varies), so for blocks it counts as a
    # potential match rather than a dismissal.
    $rp = $portFilter.RemotePort
    if ($rp -and "$rp" -ne 'Any') { return [bool]$ForBlock }
    return $true
}

function Test-FirewallRuleCoversPort {
    param(
        [Parameter(Mandatory)] $Rule,
        [Parameter(Mandatory)] [int] $Port,
        [Parameter(Mandatory)] [string] $RemoteScope,
        [Parameter(Mandatory)] [string[]] $ActiveProfiles
    )
    try {
        if (-not (Test-FirewallRuleShapeMatches -Rule $Rule -Port $Port -ActiveProfiles $ActiveProfiles)) { return $false }
        # The address filter itself must be retrievable — an absent or broken
        # filter object is unknown scope, and unknown scope on an allow is not
        # coverage. Only affirmative evidence counts.
        $addrFilter = $Rule | Get-NetFirewallAddressFilter -ErrorAction SilentlyContinue
        if (-not $addrFilter) { return $false }
        # Local address: a rule bound to specific local addresses may or may not
        # match whichever NIC traffic arrives on — uncertain, so not coverage.
        if ($addrFilter.LocalAddress -and @($addrFilter.LocalAddress) -notcontains 'Any') {
            return $false
        }
        $remoteTokens = if ($addrFilter.RemoteAddress) { @($addrFilter.RemoteAddress) } else { @('Any') }
        if ($remoteTokens -contains 'Any') { return $true }
        if ($RemoteScope -eq 'Any') { return $false }
        # Containment arithmetic: the declared scope must fit entirely inside at
        # least one rule element. Anything unparseable (IPv6, LocalSubnet,
        # keywords) is not coverage — creating a redundant narrow rule is the
        # harmless failure direction.
        $scopeRange = ConvertTo-IPv4Range -Token $RemoteScope
        if ($null -eq $scopeRange) { return $false }
        foreach ($token in $remoteTokens) {
            $range = ConvertTo-IPv4Range -Token "$token"
            if ($null -eq $range) { continue }
            if ($scopeRange.Start -ge $range.Start -and $scopeRange.End -le $range.End) { return $true }
        }
        return $false
    }
    catch {
        return $false
    }
}

# ONE ownership predicate shared by Register and Uninstall — divergent tests
# mean a rule gets reconciled by one script and abandoned by the other.
# Firewall rules carry no owner field, so ownership is a heuristic: exact
# deployment name + inbound + TCP exactly (never Any-protocol — this toolset
# only writes TCP) + PROVEN port membership (exact or range covering the
# coworker port). A rule whose port cannot be proven is foreign: rewriting or
# deleting someone else's rule is worse than leaving residue.
function Test-CoworkerFirewallRuleOwned {
    param(
        [Parameter(Mandatory)] $Rule,
        [int] $Port = $script:CoworkerPort
    )
    # Name is part of ownership, not a caller-side afterthought: an inbound TCP
    # rule covering the coworker port under a DIFFERENT name is foreign even if
    # every other field matches, and deleting or rewriting it would hit
    # somebody else's policy.
    $expectedName = "$($script:CoworkerServiceName)-TCP$Port"
    # Ordinal: culture-aware -cne/-ceq treat certain characters as equal or
    # ignorable, so a near-match foreign rule could read as ours or a correct
    # one as foreign.
    if (-not [string]::Equals($Rule.Name, $expectedName, [System.StringComparison]::Ordinal)) { return $false }
    if ($Rule.Direction -ne 'Inbound') { return $false }
    $portFilter = $Rule | Get-NetFirewallPortFilter -ErrorAction SilentlyContinue
    # TCP by name or by its numeric form — the API returns either, and a
    # numeric 6 must count as TCP here exactly as it does in the coverage test.
    if (-not $portFilter -or "$($portFilter.Protocol)" -notin @('TCP', '6')) { return $false }
    $lp = $portFilter.LocalPort
    if (-not $lp -or "$lp" -eq 'Any') { return $false }
    foreach ($piece in ((@($lp) -join ',') -split ',')) {
        $piece = $piece.Trim()
        if ($piece -match '^(\d+)-(\d+)$') {
            if ($Port -ge [int]$Matches[1] -and $Port -le [int]$Matches[2]) { return $true }
        }
        elseif ($piece -match '^\d+$' -and [int]$piece -eq $Port) { return $true }
    }
    return $false
}

# Block-rule test: same shape checks, but the question is OVERLAP — a block
# covering any part of the scope voids the matching allow for that part.
# Uncertainty resolves toward "overlap" (blocked): a redundant narrow allow
# rule is harmless, while a missed block ships an unreachable deployment.
function Test-FirewallRuleOverlapsScope {
    param(
        [Parameter(Mandatory)] $Rule,
        [Parameter(Mandatory)] [int] $Port,
        [Parameter(Mandatory)] [string] $RemoteScope,
        [Parameter(Mandatory)] [string[]] $ActiveProfiles
    )
    try {
        if (-not (Test-FirewallRuleShapeMatches -Rule $Rule -Port $Port -ActiveProfiles $ActiveProfiles -ForBlock)) { return $false }
        $addrFilter = $Rule | Get-NetFirewallAddressFilter -ErrorAction SilentlyContinue
        # Local-address restriction on a block: uncertain which NIC it bites —
        # uncertainty means potentially blocking.
        if ($addrFilter -and $addrFilter.LocalAddress -and @($addrFilter.LocalAddress) -notcontains 'Any') {
            return $true
        }
        $remoteTokens = if ($addrFilter -and $addrFilter.RemoteAddress) { @($addrFilter.RemoteAddress) } else { @('Any') }
        if ($remoteTokens -contains 'Any') { return $true }
        $scopeRange = if ($RemoteScope -eq 'Any') { @{ Start = [double]0; End = [double]4294967295 } } else { ConvertTo-IPv4Range -Token $RemoteScope }
        if ($null -eq $scopeRange) { return $true }  # unparseable scope — uncertainty means blocked
        foreach ($token in $remoteTokens) {
            $range = ConvertTo-IPv4Range -Token "$token"
            # ANY unparseable token is unresolved scope the block may cover —
            # skipping it and judging only the parseable remainder undercounts
            # the block.
            if ($null -eq $range) { return $true }
            if ($scopeRange.Start -le $range.End -and $scopeRange.End -ge $range.Start) { return $true }
        }
        return $false
    }
    catch {
        return $true  # uncertainty about a block must never read as coverage
    }
}

# Called once at dot-source end — the grammar check needs ConvertTo-IPv4Range,
# which is defined above, so it cannot run earlier in this file.
if ($script:CoworkerAllowedRemoteAddress -ne 'Any') {
    $scopeProbe = ConvertTo-IPv4Range -Token $script:CoworkerAllowedRemoteAddress
    if ($null -eq $scopeProbe) {
        throw "CoworkerAllowedRemoteAddress '$($script:CoworkerAllowedRemoteAddress)' is not a parseable IPv4 address, range, or CIDR — only 'Any' or a valid IPv4 spelling is supported."
    }
}
