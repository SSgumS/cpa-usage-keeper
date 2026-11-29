# Shared constants and helpers for the coworker Keeper Windows deployment.
# Dot-sourced by every script in this folder; never run standalone.

$script:CoworkerAppRoot = 'C:\Program Files\CLIProxyAPI\cpa-usage-keeper-coworker'
$script:IncumbentAppRoot = 'C:\Program Files\CLIProxyAPI\cpa-usage-keeper'
$script:CoworkerConfigRoot = 'C:\Users\saeids\.cpa-usage-keeper-coworker'
$script:CoworkerServiceName = 'CPAUsageKeeperCoworker'
$script:CoworkerPort = 8319
$script:IncumbentKeeperHealthUrl = 'http://127.0.0.1:8318/healthz'
$script:CoworkerHealthUrl = "http://127.0.0.1:$($script:CoworkerPort)/healthz"

# Pinned upstream artifacts. Hashes are verified at every install/upgrade;
# a mismatch stops the deployment before anything is replaced.
$script:KeeperVersion = 'v2.1.3-beta03'
$script:KeeperAssetName = "cpa-usage-keeper_$($script:KeeperVersion)_windows_amd64.zip"
$script:KeeperReleaseDownloadBase = "https://github.com/SSgumS/cpa-usage-keeper/releases/download/$($script:KeeperVersion)"
$script:CreditManagerVersion = 'v1.10.2-beta01'
$script:CreditManagerAssetName = "credit-manager_$($script:CreditManagerVersion.TrimStart('v'))_windows_amd64.zip"
$script:CreditManagerDownloadBase = "https://github.com/SSgumS/credit-manager/releases/download/$($script:CreditManagerVersion)"
$script:WinSWVersion = 'v2.14.0'
$script:WinSWFileName = 'WinSW-x64.exe'
$script:WinSWSha256 = '4ebd9dc3e817f80b2bd8c18f5bfe0d550241c1d08b57bd9694777a6e56a7b24f'
$script:WinSWDownloadUrl = "https://github.com/winsw/winsw/releases/download/$($script:WinSWVersion)/WinSW-x64.exe"

# Firewall remote scope for the coworker inbound rule. 'Any' means the whole
# LAN can reach the service (the rule is Private-profile only, so public
# networks stay closed). Tighten to a subnet like '192.168.1.0/24' or a list
# such as '192.168.20.0/24','192.168.22.0/24' if the LAN should not see it.
$script:CoworkerAllowedRemoteAddress = 'Any'

function Assert-Administrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal]::new($identity)
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'This script must run in an elevated (Administrator) PowerShell session.'
    }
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

function Write-Step {
    param([Parameter(Mandatory)] [string] $Message)
    Write-Host "==> $Message" -ForegroundColor Cyan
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

# Full zero-input path: download the pinned zip into a temp file and verify it.
function Save-KeeperReleaseZip {
    $zipPath = Join-Path $env:TEMP $script:KeeperAssetName
    if (-not (Test-Path -LiteralPath $zipPath)) {
        Invoke-WebRequest -Uri "$($script:KeeperReleaseDownloadBase)/$($script:KeeperAssetName)" -OutFile $zipPath -UseBasicParsing
    }
    Assert-KeeperZipVerified -ZipPath $zipPath
    return $zipPath
}

function Assert-HealthyEndpoint {
    param(
        [Parameter(Mandatory)] [string] $Url,
        [Parameter(Mandatory)] [string] $Label,
        [int] $TimeoutSeconds = 10
    )
    try {
        $response = Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec $TimeoutSeconds -Method Get
    }
    catch {
        throw "$Label is not healthy at $Url : $($_.Exception.Message)"
    }
    if ($response.StatusCode -ne 200) {
        throw "$Label at $Url returned status $($response.StatusCode), expected 200"
    }
}

function Get-CoworkerEnvPath {
    return Join-Path $script:CoworkerConfigRoot '.env'
}

function Read-CoworkerEnv {
    $path = Get-CoworkerEnvPath
    if (-not (Test-Path -LiteralPath $path)) {
        throw "Coworker env file not found at $path — install first."
    }
    $values = @{}
    foreach ($line in Get-Content -LiteralPath $path) {
        $trimmed = $line.Trim()
        if ($trimmed -eq '' -or $trimmed.StartsWith('#')) { continue }
        $separator = $trimmed.IndexOf('=')
        if ($separator -lt 1) { continue }
        $values[$trimmed.Substring(0, $separator)] = $trimmed.Substring($separator + 1)
    }
    return $values
}
