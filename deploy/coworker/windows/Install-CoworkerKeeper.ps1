<#
.SYNOPSIS
    Installs the coworker cpa-usage-keeper instance on Windows.

.DESCRIPTION
    Verifies pinned artifacts (never accepts a hash mismatch), creates the
    program and config roots, writes the coworker env file, registers the
    WinSW service, and runs the deployment gates. Idempotent for fresh
    machines; refuses to overwrite an existing install — use Upgrade instead.

.PARAMETER KeeperZipPath
    Optional path to a pre-downloaded release zip. When omitted the script
    downloads the pinned release itself.

.PARAMETER KeeperSha256
    Optional SHA256 override. Almost never needed: the script fetches
    checksums.txt from the release and verifies automatically.

.PARAMETER WinSWPath
    Optional pre-downloaded WinSW-x64.exe. When omitted the script downloads
    the pinned release and verifies its pinned hash.

.PARAMETER MainSqlitePath
    Absolute path of the incumbent keeper app.db (read-only source). Defaults
    to the standard incumbent location; override only for custom layouts.

.PARAMETER ManagementKey
    CPA management key (the `secret-key` under `remote-management` in CPA's
    config.yaml). Credit Manager is a CPA plugin and adds no auth of its own,
    so the same key serves both. Written only into the ACL-protected env file.

.PARAMETER LoginPassword
    Coworker admin login password.

.PARAMETER PricingModel
    A model name from your Credit Manager pricing list, used by the pre-install
    pricing probe. Defaults to 'low'. Pricing resolves by model only.

.EXAMPLE
    .\Install-CoworkerKeeper.ps1 `
        -MainSqlitePath 'C:\Users\saeids\.cpa-usage-keeper\app.db' `
        -ManagementKey '<cpa-management-key>' -LoginPassword '<password>'
#>
[CmdletBinding()]
param(
    [string] $KeeperZipPath,
    [string] $KeeperSha256,
    [string] $WinSWPath,
    [string] $MainSqlitePath,
    [Parameter(Mandatory)] [string] $ManagementKey,
    [Parameter(Mandatory)] [string] $LoginPassword,
    [string] $CreditManagerBaseUrl = 'http://127.0.0.1:8317',
    [string] $PricingModel = 'low'
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'CoworkerKeeper.Common.ps1')

Assert-Administrator

if (-not $MainSqlitePath) {
    $MainSqlitePath = 'C:\Users\saeids\.cpa-usage-keeper\app.db'
}

if (Test-Path -LiteralPath (Join-Path $script:CoworkerAppRoot 'cpa-usage-keeper.exe')) {
    throw "Coworker keeper already installed at $script:CoworkerAppRoot. Use Upgrade-CoworkerKeeper.ps1 or Uninstall first."
}
if (Get-Service -Name $script:CoworkerServiceName -ErrorAction SilentlyContinue) {
    throw "Service $script:CoworkerServiceName already exists. Use Upgrade-CoworkerKeeper.ps1 or uninstall first."
}

Write-Step 'Checking effective pricing before installation'
if (-not $PricingModel) {
    $PricingModel = Read-Host 'A model name from your Credit Manager pricing list'
}
$pricingKey = ConvertTo-SecureString -String $ManagementKey -AsPlainText -Force
try {
    & (Join-Path $PSScriptRoot 'Test-CreditManagerPricingGate.ps1') `
        -Model $PricingModel -BaseUrl $CreditManagerBaseUrl -ManagementKey $pricingKey
    if ($LASTEXITCODE -ne 0) {
        throw "Pricing pre-flight failed with exit code $LASTEXITCODE. No installation changes were made."
    }
}
finally {
    $pricingKey.Dispose()
}

Write-Step 'Resolving and verifying keeper package'
if (-not $KeeperZipPath) {
    $KeeperZipPath = Save-KeeperReleaseZip
}
else {
    Assert-KeeperZipVerified -ZipPath $KeeperZipPath -ExpectedSha256 $KeeperSha256
}

Write-Step 'Preparing WinSW wrapper'
$resolvedWinSW = $WinSWPath
if (-not $resolvedWinSW) {
    $resolvedWinSW = Join-Path $env:TEMP 'WinSW-x64.exe'
    if (-not (Test-Path -LiteralPath $resolvedWinSW)) {
        Invoke-WebRequest -Uri $script:WinSWDownloadUrl -OutFile $resolvedWinSW -UseBasicParsing
    }
}
Test-FileHash -Path $resolvedWinSW -ExpectedSha256 $script:WinSWSha256 -Label 'WinSW wrapper'

Write-Step 'Verifying incumbent source database exists and is readable'
if (-not (Test-Path -LiteralPath $MainSqlitePath)) {
    throw "Incumbent keeper database not found at $MainSqlitePath"
}

Write-Step 'Creating install roots'
foreach ($dir in @(
    $script:CoworkerAppRoot,
    $script:CoworkerConfigRoot,
    (Join-Path $script:CoworkerConfigRoot 'logs'),
    (Join-Path $script:CoworkerConfigRoot 'backups'),
    (Join-Path $script:CoworkerConfigRoot 'tmp'),
    (Join-Path $script:CoworkerAppRoot 'versions')
)) {
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
}

Write-Step 'Extracting keeper binary'
$stageDir = Join-Path $env:TEMP ("coworker-keeper-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $stageDir | Out-Null
try {
    Expand-Archive -LiteralPath $KeeperZipPath -DestinationPath $stageDir -Force
    $extractedExe = Get-ChildItem -Path $stageDir -Recurse -Filter 'cpa-usage-keeper.exe' | Select-Object -First 1
    if (-not $extractedExe) {
        throw 'cpa-usage-keeper.exe missing inside the release zip'
    }
    $targetExe = Join-Path $script:CoworkerAppRoot 'cpa-usage-keeper.exe'
    Copy-Item -LiteralPath $extractedExe.FullName -Destination $targetExe -Force
}
finally {
    Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Step 'Verifying binary version matches the pinned release'
$versionOutput = & (Join-Path $script:CoworkerAppRoot 'cpa-usage-keeper.exe') --version 2>&1 | Out-String
if ($versionOutput -notmatch [regex]::Escape($script:KeeperVersion)) {
    throw "Binary --version output does not contain $($script:KeeperVersion): $versionOutput"
}

Write-Step 'Deriving coworker env from the incumbent env file'
# The incumbent keeper's .env is the canonical format; the coworker env must
# never drift into its own dialect. Lines, comments, and ordering carry over
# untouched — only the keys that must differ for a coworker are overridden,
# and coworker-only keys are appended in one clearly marked section.
$incumbentEnvPath = Join-Path (Split-Path -Parent $MainSqlitePath) '.env'
if (-not (Test-Path -LiteralPath $incumbentEnvPath)) {
    throw "Incumbent env file not found at $incumbentEnvPath — the coworker env is derived from it. Configure the incumbent keeper first."
}

$overrides = [ordered]@{
    'APP_HOST'                        = '0.0.0.0'
    'APP_PORT'                        = "$($script:CoworkerPort)"
    'WORK_DIR'                        = ($script:CoworkerConfigRoot -replace '\\', '/')
    'TLS_ENABLED'                     = 'false'
    'AUTH_ENABLED'                    = 'true'
    'LOGIN_PASSWORD'                  = $LoginPassword
    'CPA_BASE_URL'                    = $CreditManagerBaseUrl
    'CPA_MANAGEMENT_KEY'              = $ManagementKey
    'CPA_REQUEST_LOG_ACCESS_ENABLED'  = 'false'
}

$appliedKeys = @{}
$envLines = [System.Collections.Generic.List[string]]::new()
foreach ($line in Get-Content -LiteralPath $incumbentEnvPath) {
    if ($line -match '^([A-Z][A-Z0-9_]*)=') {
        $key = $Matches[1]
        if ($overrides.Contains($key)) {
            $appliedKeys[$key] = $true
            $envLines.Add("$key=$($overrides[$key])")
            continue
        }
    }
    $envLines.Add($line)
}

$coworkerOnly = [ordered]@{
    'MAIN_SQLITE_PATH'                = ($MainSqlitePath -replace '\\', '/')
    'SYNC_INTERVAL'                   = '60s'
    'SYNC_READ_OVERLAP'               = '30m'
    'SYNC_STALE_AFTER'                = '15m'
    'SYNC_REPAIR_LOOKBACK'            = ''
    'CREDIT_MANAGER_BASE_URL'         = $CreditManagerBaseUrl
    'CREDIT_MANAGER_ADMIN_KEY'        = $ManagementKey
    'PRICING_STALE_AFTER'             = '180s'
    'COWORKER_REVALIDATE_INTERVAL'    = '60s'
    'CONNECTED_ACCOUNTS_PAGE_SIZE'    = '24'
    'CONNECTED_ACCOUNTS_MAX_PAGES'    = '84'
    'CONNECTED_ACCOUNTS_MAX_ACCOUNTS' = '2000'
}
# Overrides the incumbent file never carried still must land in the env.
foreach ($key in $overrides.Keys) {
    if (-not $appliedKeys.ContainsKey($key) -and -not $coworkerOnly.Contains($key)) {
        $coworkerOnly[$key] = $overrides[$key]
    }
}

$envLines.Add('')
$envLines.Add('# =============================================================================')
$envLines.Add('# Coworker 专有配置 / Coworker-specific settings — appended by Install-CoworkerKeeper.ps1')
$envLines.Add('# =============================================================================')
foreach ($key in $coworkerOnly.Keys) {
    $envLines.Add("$key=$($coworkerOnly[$key])")
}

$envPath = Get-CoworkerEnvPath
Set-Content -LiteralPath $envPath -Value $envLines -Encoding UTF8

# Only the service account and administrators may read the env file or data.
$serviceIdentity = "NT SERVICE\$($script:CoworkerServiceName)"
foreach ($protectedPath in @($envPath, $script:CoworkerConfigRoot)) {
    $acl = Get-Acl -LiteralPath $protectedPath
    $acl.SetAccessRuleProtection($true, $false)
    $acl.Access | ForEach-Object { $acl.RemoveAccessRule($_) | Out-Null }
    foreach ($identity in @('NT AUTHORITY\SYSTEM', 'BUILTIN\Administrators', $serviceIdentity)) {
        $rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
            $identity, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')
        $acl.AddAccessRule($rule)
    }
    Set-Acl -LiteralPath $protectedPath -AclObject $acl
}

Write-Step 'Granting service account read access to incumbent database sidecars'
# 只读授权：给服务虚拟账户读取 incumbent app.db 及其 WAL/SHM 伴生文件的权限，
# 这是 coworker 唯一需要的 incumbent 访问，绝不授予写权限。授权是 additive 的，
# 不修改既有 ACL 项、不触碰文件内容。
foreach ($sidecar in @($MainSqlitePath, "$MainSqlitePath-wal", "$MainSqlitePath-shm")) {
    if (Test-Path -LiteralPath $sidecar) {
        $sidecarAcl = Get-Acl -LiteralPath $sidecar
        $readRule = New-Object System.Security.AccessControl.FileSystemAccessRule(
            $serviceIdentity, 'Read', 'None', 'None', 'Allow')
        $sidecarAcl.AddAccessRule($readRule)
        Set-Acl -LiteralPath $sidecar -AclObject $sidecarAcl
    }
}

Write-Step 'Deploying WinSW wrapper and scripts'
Copy-Item -LiteralPath $resolvedWinSW -Destination (Join-Path $script:CoworkerAppRoot 'winsw.exe') -Force
foreach ($script in (Get-ChildItem -LiteralPath $PSScriptRoot -Filter '*.ps1')) {
    Copy-Item -LiteralPath $script.FullName -Destination (Join-Path $script:CoworkerAppRoot $script.Name) -Force
}

Write-Step 'Registering service'
& (Join-Path $script:CoworkerAppRoot 'Register-CoworkerKeeperService.ps1')

Write-Step 'Running deployment gates'
& (Join-Path $script:CoworkerAppRoot 'Test-CoworkerKeeperDeployment.ps1')
if ($LASTEXITCODE -ne 0) {
    # 安装到此必须 fail closed：半装好的服务比没有服务更危险，
    # 因为一切都会"看起来成功"。服务已存在但保持停止/异常状态时，
    # 运维必须看到非零退出而不是绿色完成信息。
    throw "Deployment gates failed with exit code $LASTEXITCODE — installation is NOT healthy; inspect output above before retrying."
}

Write-Host ''
Write-Host 'Coworker keeper installed and verified.' -ForegroundColor Green
Write-Host "  app:    $script:CoworkerAppRoot"
Write-Host "  config: $script:CoworkerConfigRoot"
Write-Host "  health: $script:CoworkerHealthUrl"
