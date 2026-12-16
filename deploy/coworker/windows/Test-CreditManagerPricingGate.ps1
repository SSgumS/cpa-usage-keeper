<#
.SYNOPSIS
    Checks the effective pricing contract for one model.

.DESCRIPTION
    Prompts for the CPA management key unless the caller supplies a SecureString.
    Sends the key only as a bearer header and does not print the response body.
    Validation is the shared Test-CreditManagerEffectivePricing capability
    check: requested pair, revision, coherent status/allowed/price, explicit
    integer micro-USD rates (a missing rate is never treated as free). A
    well-formed denied, disabled or unpriced answer passes with a warning
    (usage is recorded as unknown cost); explicit free pricing passes, and
    bootstrap/policy-allowed zero pricing passes with a warning. Malformed
    answers and an unreachable or failing endpoint fail. Exits 1 on failure
    and 0 on success.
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

    $token = [System.Net.NetworkCredential]::new('', $ManagementKey).Password
    $pricing = Invoke-CreditManagerPricingRequest -BaseUrl $parsedBase.AbsoluteUri -BearerToken $token -Model $Model
    $verdict = Test-CreditManagerEffectivePricing -Response $pricing -Model $Model
    if (-not $verdict.Ok) { throw $verdict.Failure }
    foreach ($warning in $verdict.Warnings) {
        Write-Host "  WARN  $warning" -ForegroundColor Yellow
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
