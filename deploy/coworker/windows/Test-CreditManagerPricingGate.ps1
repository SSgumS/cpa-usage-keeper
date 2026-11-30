<#
.SYNOPSIS
    Checks the effective pricing contract for one model.

.DESCRIPTION
    Prompts for the CPA management key unless the caller supplies a SecureString.
    Sends the key only as a bearer header and does not print the response body.
    Exits 1 on failure and 0 on success.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidatePattern('\A[a-zA-Z0-9][a-zA-Z0-9_.:/@+-]{0,255}\z')]
    [string] $Model,
    # String, not [uri]: a typed binding echoes the offending value in its own
    # conversion error before any sanitization runs, and a credential-bearing
    # URL would land in the console. Parse inside the sanitized boundary.
    [string] $BaseUrl = 'http://127.0.0.1:8317',
    [securestring] $ManagementKey
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'CoworkerKeeper.Common.ps1')

Assert-Pwsh7

$promptedForKey = -not $PSBoundParameters.ContainsKey('ManagementKey')
$headers = @{}
try {
    $parsedBase = $null
    try {
        $parsedBase = [uri]$BaseUrl
    }
    catch {
        throw 'BaseUrl is not a valid URL.'
    }
    if (-not $parsedBase.IsAbsoluteUri -or $parsedBase.Scheme -notin @('http', 'https') -or
        $parsedBase.UserInfo -or $parsedBase.Query -or $parsedBase.Fragment) {
        throw 'BaseUrl must be an absolute HTTP(S) URL without credentials, a query, or a fragment.'
    }
    Write-Step "Checking Credit Manager effective pricing for model $Model"
    if ($promptedForKey) {
        $ManagementKey = Read-Host 'CPA management key' -AsSecureString
    }
    if (-not $ManagementKey -or $ManagementKey.Length -eq 0) {
        throw 'A management key is required.'
    }

    # Build from the PARSED uri, not the parameter: assigning a [uri] back into
    # the [string]-typed $BaseUrl coerces it straight back to a string, and
    # .AbsoluteUri on that is null — every probe died before its first request.
    $uri = $parsedBase.AbsoluteUri.TrimEnd('/') + '/v0/management/credit-manager/pricing/effective'
    # Pricing resolves by model only (WinningPricingRule ignores provider),
    # so the pair intentionally omits provider.
    $body = @{ items = @(@{ provider = ''; model = $Model }) } | ConvertTo-Json -Compress
    try {
        $headers.Authorization = 'Bearer ' + [System.Net.NetworkCredential]::new('', $ManagementKey).Password
        $response = Invoke-WebRequest -Uri $uri -Method Post -Headers $headers -Body $body `
            -ContentType 'application/json' -UseBasicParsing -TimeoutSec 30 -MaximumRedirection 0
    }
    catch {
        $httpResponse = $_.Exception.Response
        if ($httpResponse -and [int] $httpResponse.StatusCode -eq 404) {
            throw 'HTTP 404: pricing/effective was not found. CPA may still be running the old DLL. Check the plugin path and restart CPA with the updated DLL.'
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
    if (-not ([string] $response.Content).TrimStart().StartsWith('{')) {
        throw 'pricing/effective did not return a JSON object.'
    }
    try {
        $pricing = ConvertFrom-Json -InputObject $response.Content
    }
    catch {
        throw 'pricing/effective did not return valid JSON.'
    }
    if ($pricing.revision -isnot [string] -or $pricing.revision -cnotmatch '\Asha256:[0-9a-f]{64}\z') {
        throw 'Invalid pricing revision: expected sha256: followed by 64 lowercase hex characters.'
    }
    if ($pricing.items -isnot [array] -or $pricing.items.Count -ne 1 -or $pricing.items[0] -isnot [pscustomobject]) {
        throw 'Expected exactly one pricing item in the items array.'
    }
    Write-Host "  PASS  pricing/effective ($($pricing.revision))" -ForegroundColor Green
}
catch {
    Write-Host "  FAIL  pricing/effective - $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
finally {
    if ($promptedForKey -and $ManagementKey) {
        $ManagementKey.Dispose()
    }
}
exit 0
