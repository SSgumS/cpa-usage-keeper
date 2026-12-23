<#
.SYNOPSIS
    Installs the coworker cpa-usage-keeper instance on Windows.

.DESCRIPTION
    Verifies pinned artifacts (never accepts a hash mismatch), validates every
    input before any mutation, creates the ACL-split directory layout, derives
    the coworker env from the incumbent env through the godotenv-compatible
    transform, registers the WinSW service, and runs the deployment gates.
    Any failure after the service is registered stops and disables it first —
    a half-installed service must never look healthy.

    Requires PowerShell 7+ and elevation. Refuses to overwrite an existing
    install — use Upgrade instead.

.PARAMETER KeeperZipPath
    Optional path to a pre-downloaded release zip. When omitted the script
    downloads the pinned release itself.

.PARAMETER KeeperSha256
    Optional SHA256 override. Almost never needed: the script fetches
    checksums.txt from the release and verifies automatically.

.PARAMETER WinSWPath
    Optional explicit WinSW-x64.exe; always checked against the pinned hash.
    When omitted, the copy beside these scripts (shipped in the release zip's
    coworker-deploy folder) is used if present; otherwise the pinned release is
    downloaded. Every lane verifies the same pinned hash.

.PARAMETER ParserPath
    Optional explicit coworker-deploy-parser.exe. When omitted, the copy beside
    these scripts is used.

.PARAMETER ParserSha256
    Optional SHA256 of the explicit -ParserPath. The bundled parser needs none:
    it is trusted through the release zip's checksum.

.PARAMETER MainSqlitePath
    Absolute path of the incumbent keeper app.db (read-only source). Defaults
    to app.db in the incumbent WORK_DIR from the incumbent .env; the install
    stops and asks for this parameter when that WORK_DIR is not set.

.PARAMETER IncumbentAppRoot
    Incumbent keeper app folder (the one holding .env). Defaults to
    C:\Program Files\CLIProxyAPI\cpa-usage-keeper. Must be a fully qualified
    local path. Recorded for every later script.

.PARAMETER AppRoot
    Coworker app folder. Recommended: a folder named cpa-usage-keeper-coworker that only administrators can
    change (for example under Program Files). Defaults to the recorded folder, or
    C:\Program Files\CLIProxyAPI\cpa-usage-keeper-coworker when no record exists. Any other folder is accepted
    with a warning that names the risk.

.PARAMETER ConfigRoot
    Coworker data folder. Defaults to .cpa-usage-keeper-coworker in the current user's profile. Its leaf should
    be .cpa-usage-keeper-coworker; any other folder is accepted with a warning, and -PurgeData then refuses to
    delete it. Recorded for every later script.

.PARAMETER ManagementKey
    CPA management key (the `secret-key` under `management` in CPA's
    config.yaml; `remote-management` is the legacy path CPA still accepts).
    Credit Manager is a CPA plugin and adds no auth of its own, so the same key
    serves both. Written only into the ACL-protected env file. A SecureString;
    when omitted the script prompts with hidden input, so the key never
    appears on the command line, in history or in logs.

.PARAMETER LoginPassword
    Coworker admin login password. A SecureString; prompted with hidden input
    when omitted.

.PARAMETER ApproveIncumbentDirectoryRead
    Approves the inherited Read ACE on the incumbent database directory. SQLite
    recreates app.db-wal/-shm, so per-file grants cannot last; the directory
    grant exposes every file in it to the service identity. Without this
    switch the install lists the directory's direct files and stops.

.PARAMETER SuppressLocationWarnings
    Set by the guided controller, which has already printed every location WARNING for the folders it
    showed the operator. Direct runs omit it and print each WARNING here, before the install continues.

.PARAMETER PricingModel
    A model name from your Credit Manager pricing list, used by the pre-install
    pricing probe. Defaults to 'low'. Pricing resolves by model only.

.EXAMPLE
    .\Install-CoworkerKeeper.ps1 `
        -MainSqlitePath "$env:USERPROFILE\.cpa-usage-keeper\app.db" `
        -ApproveIncumbentDirectoryRead
    # Prompts for the management key and login password with hidden input.
#>
[CmdletBinding()]
param(
    [string] $KeeperZipPath,
    [string] $KeeperSha256,
    [string] $WinSWPath,
    [string] $ParserPath,
    [string] $ParserSha256,
    [string] $MainSqlitePath,
    [string] $IncumbentAppRoot,
    [string] $AppRoot,
    [string] $ConfigRoot,
    [securestring] $ManagementKey,
    [securestring] $LoginPassword,
    [switch] $ApproveIncumbentDirectoryRead,
    [switch] $SuppressLocationWarnings,
    [string] $CreditManagerBaseUrl = 'http://127.0.0.1:8317',
    [string] $PricingModel = 'low'
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'CoworkerKeeper.Common.ps1')

Assert-Pwsh7
Assert-Administrator
# The dot-source above shares this script's scope and replaced the bound $IncumbentAppRoot
# with the Common value, so the bound values are read from $PSBoundParameters. Unbound
# values keep the record value or the default.
if ($PSBoundParameters.ContainsKey('IncumbentAppRoot')) {
    $script:IncumbentAppRoot = Assert-CoworkerLocationPath -Path $PSBoundParameters['IncumbentAppRoot'] -Label 'IncumbentAppRoot'
}
if ($PSBoundParameters.ContainsKey('AppRoot')) {
    $script:CoworkerAppRoot = Assert-CoworkerAppRootValue -Path $PSBoundParameters['AppRoot'] -Label 'AppRoot'
}
if ($PSBoundParameters.ContainsKey('ConfigRoot')) {
    $script:CoworkerConfigRoot = Assert-CoworkerLocationPath -Path $PSBoundParameters['ConfigRoot'] -Label 'ConfigRoot'
}
Assert-CoworkerLocationsResolved
Assert-CoworkerDriveAvailable -Path $script:CoworkerAppRoot
Assert-CoworkerDriveAvailable -Path $script:CoworkerConfigRoot
if (-not $SuppressLocationWarnings) {
    # The ProfileList is read once per run and shared by every risk that needs it.
    $profileSnapshot = Get-CoworkerProfileListSnapshot
    $locationRisks = @(
        Get-CoworkerIncumbentRisks -Path $script:IncumbentAppRoot
        Get-CoworkerAppRootRisks -Path $script:CoworkerAppRoot -ProfileSnapshot $profileSnapshot
        Get-CoworkerConfigRootRisks -Path $script:CoworkerConfigRoot -ProfileSnapshot $profileSnapshot
        Get-CoworkerProfileListRisk -Location 'ConfigRoot' -Snapshot $profileSnapshot
    )
    foreach ($risk in $locationRisks) { Write-Warning $risk.Message }
}
Enter-CoworkerOperationLock
try {

$promptedManagementKey = -not $PSBoundParameters.ContainsKey('ManagementKey')
$promptedLoginPassword = -not $PSBoundParameters.ContainsKey('LoginPassword')
if ($promptedManagementKey) {
    $ManagementKey = Read-Host 'CPA management key' -AsSecureString
}
if ($promptedLoginPassword) {
    $LoginPassword = Read-Host 'Coworker admin login password' -AsSecureString
}
if (-not $ManagementKey -or $ManagementKey.Length -eq 0) {
    throw 'ManagementKey is required.'
}
if (-not $LoginPassword -or $LoginPassword.Length -eq 0) {
    throw 'LoginPassword is required.'
}
$managementKeyPlain = [System.Net.NetworkCredential]::new('', $ManagementKey).Password
$loginPasswordPlain = [System.Net.NetworkCredential]::new('', $LoginPassword).Password

# ---------------------------------------------------------------------------
# Phase 0 — validate everything before any mutation. A failure here must cost
# the operator nothing.
# ---------------------------------------------------------------------------
Write-Step 'Validating inputs before touching anything'

# A leftover journal means a previous attempt died mid-mutation; its ledger is
# the only record of what to undo. Refuse before touching anything new.
Assert-NoCoworkerJournal

if (Test-Path -LiteralPath (Join-Path $script:CoworkerAppRoot 'cpa-usage-keeper.exe')) {
    throw "Coworker keeper already installed at $script:CoworkerAppRoot. Use Upgrade-CoworkerKeeper.ps1 or Uninstall first."
}
# Probe by exit code: an indeterminate SCM answer (access denied, RPC failure)
# must fail the preflight loudly, never read as "no service" and let the
# install collide with a live registration. PendingDeletion also blocks — a
# service mid-deletion is neither safely absent nor cleanly present.
if ((Test-CoworkerServicePresence) -ne 'Absent') {
    throw "Service $script:CoworkerServiceName already exists (or is mid-deletion). Use Upgrade-CoworkerKeeper.ps1 or uninstall first; if a deletion is in flight, wait for it to complete."
}

$incumbentEnvPath = Join-Path $script:IncumbentAppRoot '.env'
if (-not (Test-Path -LiteralPath $incumbentEnvPath -PathType Leaf)) {
    throw "Incumbent env file not found at $incumbentEnvPath — the coworker env is derived from it. Configure the incumbent keeper first."
}

# Resolve (and, for an explicit -ParserPath, hash-check) the parser BEFORE its
# first execution; a bad -ParserSha256 also fails here, not after the first
# mutation.
Resolve-CoworkerDeployParser -ParserPath $ParserPath -ParserSha256 $ParserSha256 | Out-Null

# Parse the incumbent env up front through the bundled Go parser — an
# unparseable file must fail before any mutation. The helper uses the real
# godotenv library, so what is validated here is exactly what the keeper reads.
$incumbentEntries = Read-DotenvEntries -EnvFilePath $incumbentEnvPath -ParserPath $ParserPath
Assert-DotenvNoCaseCollisions -Parsed ([pscustomobject]@{ Entries = $incumbentEntries }) -Source $incumbentEnvPath

$incumbentWorkDir = ''
$incumbentAppPort = ''
foreach ($key in $incumbentEntries.Keys) {
    if ($key -ieq 'WORK_DIR') { $incumbentWorkDir = [string]$incumbentEntries[$key] }
    elseif ($key -ieq 'APP_PORT') { $incumbentAppPort = [string]$incumbentEntries[$key] }
}
# Every check below uses this one value: '' when WORK_DIR is unusable, so a relative path never resolves against the current folder.
$usableWorkDir = Get-CoworkerUsableWorkDir -Path $incumbentWorkDir

if ($PSBoundParameters.ContainsKey('MainSqlitePath')) {
    Assert-CoworkerLocationPath -Path $MainSqlitePath -Label 'MainSqlitePath' | Out-Null
}

# Without -MainSqlitePath the default is app.db in the incumbent WORK_DIR. A relative WORK_DIR
# is refused here: the shared derivation would resolve it against the current folder.
if (-not $MainSqlitePath) {
    if (-not $incumbentWorkDir.Trim()) {
        throw 'The incumbent .env sets no WORK_DIR, so the Main database default cannot be derived. Pass -MainSqlitePath.'
    }
    if (-not $usableWorkDir) {
        throw 'WORK_DIR in the incumbent .env is not a usable full local path, so the Main database default cannot be derived. Pass -MainSqlitePath.'
    }
    $MainSqlitePath = Get-CoworkerDefaultMainDatabasePath -Entries $incumbentEntries
}
if (-not (Test-Path -LiteralPath $MainSqlitePath -PathType Leaf)) {
    throw "Incumbent keeper database not found at $MainSqlitePath"
}
try {
    $probe = [IO.File]::Open($MainSqlitePath, 'Open', 'Read', 'ReadWrite')
    $probe.Close()
}
catch {
    throw "Incumbent database exists but is not readable: $($_.Exception.Message)"
}
if (-not $SuppressLocationWarnings) {
    foreach ($risk in @(Get-CoworkerMainDatabaseRisks -Path $MainSqlitePath -IncumbentWorkDir $usableWorkDir -ProfileSnapshot $profileSnapshot)) {
        Write-Warning $risk.Message
    }
}
# The keeper itself rejects MAIN_SQLITE_PATH pointing at the coworker's own
# database (internal/config) — a readable survivor of an earlier install would
# otherwise pass preflight and fail only after SCM, ACL, and payload changes.
# Compare canonical paths so aliasing with separators or dots cannot slip by.
# A relative input is refused outright: preflight would resolve it against the
# operator's launch directory while the keeper later resolves the emitted value
# against the coworker config root — the same spelling would name two different
# files, and the canonical self-check above cannot catch what was never resolved.
# "Absolute" must mean what Go's filepath.IsAbs means, not .NET's IsPathRooted:
# .NET accepts '\source\app.db' and 'C:app.db' as rooted while Go treats both as
# relative, so the keeper would resolve them against the coworker config root —
# a different file than this script validated, and possibly its own database.
if (($MainSqlitePath -replace '/', '\') -notmatch '^[A-Za-z]:\\' -and ($MainSqlitePath -replace '/', '\') -notmatch '^\\\\') {
    throw "MainSqlitePath '$MainSqlitePath' must be a fully qualified absolute path (drive letter or UNC) — Go's filepath.IsAbs treats root-relative and drive-relative spellings as relative, and the keeper would resolve them against a different directory than this installer."
}
$canonMain = ([IO.Path]::GetFullPath(($MainSqlitePath -replace '/', '\'))).TrimEnd('\')
$canonSelf = ([IO.Path]::GetFullPath((Join-Path $script:CoworkerConfigRoot 'app.db'))).TrimEnd('\')
if ($canonMain -ieq $canonSelf) {
    throw "MainSqlitePath '$MainSqlitePath' IS the coworker's own database — the keeper refuses that selection. Point at the incumbent keeper's app.db."
}
# The keeper compares file IDENTITIES, not strings: on Windows a hard link,
# an 8.3 short name, or a junction makes two different spellings one file.
# String equality alone would miss those; compare resolved identity whenever
# the target exists.
# The real database file and its folder, through any junction or link: the exclusions and the
# grant below must act on the target, not on the spelling the operator typed.
$mainDatabaseRealPath = Get-CoworkerPhysicalPath $canonMain
$mainDatabaseRealFolder = [IO.Path]::GetDirectoryName($mainDatabaseRealPath)
if (Test-Path -LiteralPath $canonSelf -PathType Leaf) {
    try {
        $mainItem = Get-Item -LiteralPath $canonMain -Force -ErrorAction Stop
        $selfItem = Get-Item -LiteralPath $canonSelf -Force -ErrorAction Stop
        if ((Get-CoworkerPhysicalPath $canonMain) -ieq (Get-CoworkerPhysicalPath $canonSelf)) {
            throw "MainSqlitePath '$MainSqlitePath' resolves to the coworker's own database through a link. Point at the incumbent keeper's app.db."
        }
        # An 8.3 short-name alias has NO LinkType, and Get-Item resolves the
        # alias to the long name — so the resolved FullName comparison is what
        # catches it. Any residual hard-link case the string check misses is
        # re-checked by the keeper itself at startup (os.SameFile), before any
        # sync write happens; the failure there is loud, not silent.
        if ([string]::Equals($mainItem.FullName, $selfItem.FullName, [System.StringComparison]::OrdinalIgnoreCase)) {
            throw "MainSqlitePath '$MainSqlitePath' resolves to the SAME FILE as the coworker database (8.3 alias). Point at the incumbent keeper's app.db."
        }
    }
    catch [System.Management.Automation.ItemNotFoundException] { }
}

# The keeper trims LOGIN_PASSWORD and treats the result as required: a
# whitespace-only password passes this script but kills the service on boot,
# after every mutation. Validate the EFFECTIVE value now.
if (-not $loginPasswordPlain -or $loginPasswordPlain.Trim().Length -eq 0) {
    throw 'LoginPassword is blank or whitespace-only — the keeper trims it and refuses an empty admin password. Supply a real password.'
}
# The pinned keeper also rejects the public example password — and it TRIMS
# the value before comparing (internal/config/config.go), so a space-padded
# spelling of the placeholder is equally invalid. Compare the same way.
if ($loginPasswordPlain.Trim() -ceq 'replace-with-your-login-password') {
    throw 'LoginPassword is the public example value "replace-with-your-login-password" — the keeper trims and rejects it on boot. Supply a real password.'
}

$foreignListener = Get-NetTCPConnection -LocalPort $script:CoworkerPort -State Listen -ErrorAction SilentlyContinue
$portInUse = [bool]$foreignListener
if ($foreignListener) {
    $ownerPid = $foreignListener[0].OwningProcess
    $ownerProc = Get-Process -Id $ownerPid -ErrorAction SilentlyContinue
    Write-Host "  port $($script:CoworkerPort) is already in use by PID $ownerPid ($($ownerProc.ProcessName))" -ForegroundColor DarkYellow
}

Write-Step 'Checking destination paths, port and free space before touching anything'
$mainDatabaseBytes = [long](Get-Item -LiteralPath $MainSqlitePath -ErrorAction Stop).Length
$mainWalBytes = 0L
$mainWalPath = "$MainSqlitePath-wal"
if (Test-Path -LiteralPath $mainWalPath -PathType Leaf) {
    $mainWalBytes = [long](Get-Item -LiteralPath $mainWalPath -ErrorAction Stop).Length
}
$requiredFree = Get-CoworkerRequiredStagingBytes -DatabaseBytes $mainDatabaseBytes -WalBytes $mainWalBytes
$freeBytes = Get-CoworkerAvailableFreeBytes -Path $script:CoworkerConfigRoot
$freeBytesKnown = ($null -ne $freeBytes)
$destination = Test-CoworkerDestination -AppRoot $script:CoworkerAppRoot -ConfigRoot $script:CoworkerConfigRoot `
    -MainSqlitePath $MainSqlitePath -IncumbentAppRoot $script:IncumbentAppRoot -IncumbentWorkDir $usableWorkDir `
    -IncumbentAppPort $incumbentAppPort -CoworkerPort $script:CoworkerPort `
    -PortInUse $portInUse -FreeBytes ([long]$freeBytes) -RequiredBytes $requiredFree -FreeBytesKnown $freeBytesKnown `
    -ExtraIncumbentRoots @($mainDatabaseRealFolder)
if (-not $destination.Ok) {
    $details = (@($destination.Failures) | ForEach-Object { "  - $_" }) -join "`n"
    throw "Destination preflight failed; no directories were created:`n$details"
}
# The location findings above already name every other destination warning; only free space is new here.
if (-not $SuppressLocationWarnings) {
    foreach ($warning in @($destination.Warnings | Where-Object { $_.Key -in @('loc.warn.freeSpace', 'loc.warn.freeSpaceUnknown') })) {
        Write-Warning $warning.Message
    }
}
# A surviving ledger from an earlier install is appended to, never replaced;
# an unreadable one must stop the install before any grant is made.
Read-CoworkerAclLedger | Out-Null

# Directory Read is wider than the three SQLite files, but -wal/-shm are
# recreated by SQLite and per-file ACEs die with them. The broader grant needs
# informed approval: list the direct file names (never contents) and stop
# here, before any mutation, unless the operator approved it.
$incumbentDbDirForApproval = $mainDatabaseRealFolder
$directFiles = @(Get-ChildItem -LiteralPath $incumbentDbDirForApproval -File -Force -ErrorAction Stop | Select-Object -ExpandProperty Name)
$listedFiles = if ($directFiles.Count -gt 0) { $directFiles -join ', ' } else { '(no direct files)' }
Write-Host "  incumbent database directory $incumbentDbDirForApproval holds: $listedFiles" -ForegroundColor DarkYellow
if (-not $ApproveIncumbentDirectoryRead) {
    throw "The coworker needs inherited Read on $incumbentDbDirForApproval, which exposes every file listed above to $($script:CoworkerServiceIdentity). Nothing was changed. Re-run with -ApproveIncumbentDirectoryRead to approve this broader grant."
}

Write-Step 'Checking the firewall rule name and other rules on the port'
Assert-CoworkerFirewallRuleNameAvailable
Write-CoworkerForeignExposureWarning

Write-Step 'Checking effective pricing before installation'
if (-not $PricingModel) {
    $PricingModel = Read-Host 'A model name from your Credit Manager pricing list'
}
try {
    & (Join-Path $PSScriptRoot 'Test-CreditManagerPricingGate.ps1') `
        -Model $PricingModel -BaseUrl $CreditManagerBaseUrl -ManagementKey $ManagementKey
    if ($LASTEXITCODE -ne 0) {
        throw "Pricing pre-flight failed with exit code $LASTEXITCODE. No installation changes were made."
    }
}
finally {
    if ($promptedManagementKey -and $ManagementKey) { $ManagementKey.Dispose() }
}

Write-Step 'Resolving and verifying keeper package'
if (-not $KeeperZipPath) {
    $KeeperZipPath = Save-KeeperReleaseZip
}
else {
    Assert-KeeperZipVerified -ZipPath $KeeperZipPath -ExpectedSha256 $KeeperSha256
}

Write-Step 'Preparing WinSW wrapper'
# Lane order mirrors the parser: explicit -WinSWPath, then the copy beside these
# scripts (the release zip ships it), then the pinned download. Every lane is
# proved against the same pin, and a bundled copy that fails it is fatal rather
# than a silent fall-through to the network. $PSScriptRoot is this script's own
# folder, so the bundle lane does not depend on the install target.
$bundledWinSW = Join-Path $PSScriptRoot $script:WinSWFileName
if (-not $WinSWPath -and -not (Test-Path -LiteralPath $bundledWinSW -PathType Leaf)) {
    $resolvedWinSW = Join-Path $env:TEMP $script:WinSWFileName
    Save-VerifiedDownload -Url $script:WinSWDownloadUrl -Path $resolvedWinSW -Label 'WinSW wrapper' `
        -Verify { Test-FileHash -Path $resolvedWinSW -ExpectedSha256 $script:WinSWSha256 -Label 'WinSW wrapper' } | Out-Null
}
else {
    $resolvedWinSW = if ($WinSWPath) { $WinSWPath } else { $bundledWinSW }
    Test-FileHash -Path $resolvedWinSW -ExpectedSha256 $script:WinSWSha256 -Label 'WinSW wrapper'
}

Write-Step 'Extracting and verifying the keeper binary before touching the system'
# Everything verifiable must be verified in phase 0: a bad zip, a crashing
# binary, or an unrepresentable env value discovered AFTER directories, ACLs,
# or the service entry exist would leave mutations behind for no reason.
$stageDir = Join-Path $env:TEMP ("coworker-keeper-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $stageDir | Out-Null
try {
    Expand-Archive -LiteralPath $KeeperZipPath -DestinationPath $stageDir -Force
    $extractedExe = Get-ChildItem -Path $stageDir -Recurse -Filter 'cpa-usage-keeper.exe' | Select-Object -First 1
    if (-not $extractedExe) {
        Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
        throw 'cpa-usage-keeper.exe missing inside the release zip'
    }
    $versionOutput = (& $extractedExe.FullName --version 2>&1 | Out-String).Trim()
    if ($LASTEXITCODE -ne 0) {
        Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
        throw "Staged binary --version exited $LASTEXITCODE — the verified zip does not prove this host can run it"
    }
    if ($versionOutput -cne $script:KeeperVersion) {
        Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
        throw "Binary --version output '$versionOutput' does not match the pinned $($script:KeeperVersion)"
    }
    # TEMP is user-writable: the publish step re-proves these exact bytes.
    $stagedExeSha256 = (Get-FileHash -LiteralPath $extractedExe.FullName -Algorithm SHA256).Hash
}
catch {
    Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
    throw
}

Write-Step 'Rendering the coworker env in memory before touching the system'
# The incumbent keeper's .env is the canonical format; the coworker env must
# never drift into its own dialect. The Go helper parses it with the real
# godotenv library, applies the overrides and coworker-only keys, and re-emits
# every value in a spelling the same library reparses byte-exactly.
# Rendering happens here because the helper rejects unrepresentable values
# loudly — that rejection must fire before ANY mutation, not after the
# service entry exists.
$overrides = [ordered]@{
    'APP_HOST'                        = '0.0.0.0'
    'APP_PORT'                        = "$($script:CoworkerPort)"
    'WORK_DIR'                        = ($script:CoworkerConfigRoot -replace '\\', '/')
    'TLS_ENABLED'                     = 'false'
    'AUTH_ENABLED'                    = 'true'
    'LOGIN_PASSWORD'                  = $loginPasswordPlain
    'CPA_BASE_URL'                    = $CreditManagerBaseUrl
    'CPA_MANAGEMENT_KEY'              = $managementKeyPlain
    'CPA_REQUEST_LOG_ACCESS_ENABLED'  = 'false'
}
$coworkerOnly = [ordered]@{
    # Emit the exact canonical path that passed preflight — not the original
    # spelling — so what was validated is what the keeper opens.
    'MAIN_SQLITE_PATH'                = ($canonMain -replace '\\', '/')
    'SYNC_INTERVAL'                   = '60s'
    'SYNC_READ_OVERLAP'               = '30m'
    'SYNC_STALE_AFTER'                = '15m'
    'SYNC_REPAIR_LOOKBACK'            = ''
    'CREDIT_MANAGER_BASE_URL'         = $CreditManagerBaseUrl
    'CREDIT_MANAGER_ADMIN_KEY'        = $managementKeyPlain
    'PRICING_STALE_AFTER'             = '180s'
    'COWORKER_REVALIDATE_INTERVAL'    = '60s'
    'CONNECTED_ACCOUNTS_PAGE_SIZE'    = '24'
    'CONNECTED_ACCOUNTS_MAX_PAGES'    = '84'
    'CONNECTED_ACCOUNTS_MAX_ACCOUNTS' = '2000'
}

# Inheritance is intentional (the coworker env is derived from the incumbent's),
# but a crossed auth/proxy/secret setting becomes ACTIVE in a second process
# serving other users. None of these block — they may be exactly what is
# wanted — but each is named so an unexpected one is visible now, not in
# production. Values are never printed.
$overrideKeysForReport = @($overrides.Keys) + @($coworkerOnly.Keys)
# Count only overrides that actually existed in the incumbent file — the rest
# are new keys, not replacements.
$overriddenCountForReport = @($overrideKeysForReport | Where-Object { $incumbentEntries.ContainsKey($_) }).Count
$inheritanceRisks = Get-DotenvInheritanceRisks -Parsed ([pscustomobject]@{ Entries = $incumbentEntries }) -OverriddenKeys $overrideKeysForReport
if ($inheritanceRisks.Count -gt 0) {
    Write-Host ''
    Write-Host "  Inherited env: $($incumbentEntries.Count) keys, $overriddenCountForReport overridden" -ForegroundColor DarkYellow
    foreach ($risk in $inheritanceRisks) {
        Write-Host ("  RISK  inherited {0,-34} {1}" -f $risk.Key, $risk.Category) -ForegroundColor DarkYellow
    }
    Write-Host '  Install continues. Review the coworker .env if any of these are unexpected.' -ForegroundColor DarkYellow
    Write-Host ''
}

# The derive merge and emission happen inside the Go parser: canonical-case
# overrides evict differently cased spellings, values serialize through a
# spelling godotenv itself reparses byte-exactly (proved against the real
# library, not a hand-written grammar), and the whole emitted document is
# reparsed and compared before it is returned. An unrepresentable value
# fails HERE in preflight — before any mutation — with the value unexposed.
$deriveRequest = @{
    overrides    = $overrides
    coworkerOnly = $coworkerOnly
}
$derived = Invoke-CoworkerDeployParser -Command 'dotenv-derive' -File $incumbentEnvPath -Request $deriveRequest -ParserPath $ParserPath
$envText = [string]$derived.text

# ---------------------------------------------------------------------------
# Phase 1 — mutations begin. Every artifact is ownership-tracked at the moment
# of creation: the unwind must never delete anything it cannot prove this
# attempt made.
# ---------------------------------------------------------------------------
$serviceRegistered = $false
$attemptCreatedService = $false
# Every piece of unwind state is initialized BEFORE the first mutation:
# a failure at any later point must find a complete ledger, never a null.
$dbSnapshot = [System.Collections.Generic.List[object]]::new()
$preservedPairs = [System.Collections.Generic.List[object]]::new()
$createdFiles = [System.Collections.Generic.List[string]]::new()
$aclSnapshots = [System.Collections.Generic.List[object]]::new()
# Durable journal BEFORE the first mutation: every in-memory ledger dies with
# the process, so a kill or power loss after the first mutation would leave
# nothing to unwind from. The journal is the crash path's only compensation
# record; it is deleted only on commit or complete unwind.
$recordedIncumbentWorkDir = $usableWorkDir
Assert-CoworkerDeploymentPathsSafe -AppRoot $script:CoworkerAppRoot -ConfigRoot $script:CoworkerConfigRoot `
    -IncumbentAppRoot $script:IncumbentAppRoot -IncumbentWorkDir $recordedIncumbentWorkDir `
    -ExtraIncumbentRoots @($mainDatabaseRealFolder)
$payloadTargets = @(
    (Join-Path $script:CoworkerAppRoot 'cpa-usage-keeper.exe')
    (Get-CoworkerEnvPath)
    (Join-Path $script:CoworkerAppRoot 'winsw.exe')
    (Join-Path $script:CoworkerAppRoot 'coworker-deploy-parser.exe')
    (Join-Path $script:CoworkerAppRoot 'winsw.xml')
) + @($script:CoworkerManagedScriptNames | ForEach-Object { Join-Path $script:CoworkerAppRoot $_ })
Assert-CoworkerPayloadTargetsSafe -Targets $payloadTargets
Assert-CoworkerNoForeignOverwrite -AppRoot $script:CoworkerAppRoot -ConfigRoot $script:CoworkerConfigRoot
# The approved locations are recorded before the journal so every later script and any
# recovery reads the same folders. The record is not reverted if this install unwinds.
Write-CoworkerDeploymentLocations -Locations @{
    AppRoot          = $script:CoworkerAppRoot
    IncumbentAppRoot = $script:IncumbentAppRoot
    IncumbentWorkDir = $recordedIncumbentWorkDir
    MainSqlitePath   = $canonMain
    ConfigRoot       = $script:CoworkerConfigRoot
}
Start-CoworkerJournal -Operation 'install'
try {
    Write-Step 'Creating install roots'
    foreach ($dir in @(
        $script:CoworkerAppRoot,
        $script:CoworkerConfigRoot,
        (Join-Path $script:CoworkerConfigRoot 'logs'),
        (Join-Path $script:CoworkerConfigRoot 'backups')
    )) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    New-CoworkerProtectedDirectory -Path (Join-Path $script:CoworkerAppRoot 'versions') -ReparseCheckStopAt $script:CoworkerAppRoot | Out-Null

    Write-Step 'Creating service entry stopped so the virtual account becomes resolvable'
    # Ordering constraint that shapes this whole script: NT SERVICE\<name> only
    # resolves through the LSA once the SCM entry exists, and every ACL grant
    # below names that account. The service is therefore registered STOPPED
    # before any hardening — files need not exist yet in this phase.
    # Ownership is proven ONLY by Register's own receipt, never pre-claimed:
    # if a foreign service appears in the probe/create race window, Register
    # refuses before creating anything — and a pre-claimed flag here would
    # make the unwind sc.exe delete THAT FOREIGN SERVICE. A failed create
    # means nothing of ours exists; a succeeded create is recorded in txState
    # the moment it happens.
    # The shared transaction state is created HERE, before the first Register
    # call, and passed to BOTH phases — Install is the sole compensation owner
    # and must see every claim Register makes, even ones made before a throw.
    $txState = @{}
    & (Join-Path $PSScriptRoot 'Register-CoworkerKeeperService.ps1') -CreateOnly -TransactionState $txState
    if ($txState['ServiceCreated']) { $attemptCreatedService = $true }
    $serviceRegistered = $true

    Write-Step 'Granting directory access before any secret is written'
    # Additive grants only: nothing is removed or rewritten, so the undo is a
    # proven-delta reversal (see Grant-CoworkerDirectoryAccess), never a whole-
    # DACL replay that could clobber intervening administrator edits.
    Grant-CoworkerDirectoryAccess -Path $script:CoworkerConfigRoot -Rights 'Modify' -AclSnapshots $aclSnapshots
    foreach ($writableDir in @(
        (Join-Path $script:CoworkerConfigRoot 'logs'),
        (Join-Path $script:CoworkerConfigRoot 'backups')
    )) {
        Grant-CoworkerDirectoryAccess -Path $writableDir -Rights 'Modify' -AclSnapshots $aclSnapshots
    }

    Write-Step 'Granting the service identity read and execute on the program root'
    # This must happen BEFORE any payload is copied in. Windows ACL inheritance
    # is applied at file-creation time: adding the grant afterwards would never
    # reach files already inside it, and the virtual account (which is not in
    # BUILTIN\Users) could not execute them. Additive only — the Program Files
    # default ACL keeps the service unable to write or delete anything here.
    Grant-CoworkerDirectoryAccess -Path $script:CoworkerAppRoot -Rights 'ReadAndExecute' -AclSnapshots $aclSnapshots

    # -----------------------------------------------------------------
    # Install-with-rollback primitive. Every payload write goes through one
    # of these two paths so the unwind always knows exactly what to undo:
    #   - replace: target existed. Copy its bytes to a UNIQUE per-attempt
    #     backup (never a fixed name — that would clobber an earlier run's
    #     preserved copy), then overwrite. Unwind restores and drops the backup.
    #   - create:  target absent. Open with CreateNew so a file that appears
    #     between the check and the write makes the write FAIL rather than
    #     silently clobber a foreign file. Unwind deletes it.
    # A target is classified once, before writing, and that classification —
    # not a re-probe — drives both the write and the unwind.
    # -----------------------------------------------------------------
    # ($preservedPairs/$createdFiles are initialized before the first mutation
    #  at the top of the try block — re-creating them here would wipe the ledger.)
    $writePayload = {
        param($targetPath, [scriptblock] $writeAction)
        if (Test-Path -LiteralPath $targetPath -PathType Leaf) {
            $backup = "$targetPath.preserved-$(Get-Date -Format 'yyyyMMdd-HHmmss')-$([guid]::NewGuid().ToString('N').Substring(0,8))"
            # Exclusive create: two concurrent attempts must never share a backup.
            [IO.File]::Copy($targetPath, $backup, $false)
            # Durability barrier BEFORE the original is overwritten: a journal
            # entry claiming a backup exists is worthless if the backup bytes
            # are still only in the OS cache when power fails. Flush the file
            # to disk, then record it.
            $bfs = [IO.File]::Open($backup, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
            try { $bfs.Flush($true) } finally { $bfs.Close() }
            $preservedPairs.Add([pscustomobject]@{ Target = $targetPath; Backup = $backup })
            # Durable compensation record: target, backup, and the restore
            # pairing in one line, so a crash mid-write still says exactly
            # what to copy back.
            Add-CoworkerJournalEntry "payload-replace=$targetPath|backup=$backup"
        }
        else {
            # Exclusive-create the target FIRST: FileMode.CreateNew throws if
            # anything already exists, so a file that appears between the
            # classification check above and this line makes the write FAIL
            # instead of silently clobbering it. Claiming the file before the
            # content write is what makes the CREATE lane real rather than a
            # comment.
            $claimed = [IO.File]::Open($targetPath, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
            $claimed.Close()
            $createdFiles.Add($targetPath)
            Add-CoworkerJournalEntry "payload-create=$targetPath"
        }
        & $writeAction
    }

    Write-Step 'Installing the verified binary'
    $targetExe = Join-Path $script:CoworkerAppRoot 'cpa-usage-keeper.exe'
    # Re-prove the staged bytes at the moment of publish: the phase-0 check is
    # not enough when the staging folder is writable by the operator's account.
    if ((Get-FileHash -LiteralPath $extractedExe.FullName -Algorithm SHA256).Hash -cne $stagedExeSha256) {
        throw 'Staged keeper binary changed after verification — refusing to publish it.'
    }
    & $writePayload $targetExe {
        Copy-Item -LiteralPath $extractedExe.FullName -Destination $targetExe -Force -ErrorAction Stop
        Test-FileHash -Path $targetExe -ExpectedSha256 $stagedExeSha256 -Label 'published keeper binary'
    }
    Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue

    Write-Step 'Writing the pre-rendered coworker env'
    $envPath = Get-CoworkerEnvPath
    Publish-CoworkerEnv -TargetPath $envPath -EnvText $envText `
        -PreservedPairs $preservedPairs -CreatedFiles $createdFiles

    Write-Step 'Granting read access to the incumbent database directory'
    # SQLite deletes -wal/-shm on clean close and recreates them on next open;
    # per-file ACEs die with the file. The grant therefore lands on the parent
    # directory as an inherited read-only ACE. Grant-CoworkerDirectoryAccess is a
    # no-op when the directory already covers the service identity, and otherwise
    # writes its ledger intent before the DACL changes.
    # LiteralPath alone already returns the parent; -Parent is not valid in
    # the LiteralPath parameter set (throws ParameterBindingException on pwsh 7).
    $incumbentDbDir = $mainDatabaseRealFolder
    $serviceSid = (New-Object System.Security.Principal.NTAccount($script:CoworkerServiceIdentity)).Translate([System.Security.Principal.SecurityIdentifier]).Value
    $existingDbFiles = @($mainDatabaseRealPath, "$mainDatabaseRealPath-wal", "$mainDatabaseRealPath-shm") |
        Where-Object { Test-Path -LiteralPath $_ -PathType Leaf }
    # A protected child DACL never receives the directory's inherited ACE. Refuse
    # before granting over the directory if such a file lacks read of its own.
    $childDecisions = @{}
    foreach ($dbFile in $existingDbFiles) {
        $childAcl = Get-Acl -LiteralPath $dbFile
        $childDecisions[$dbFile] = Get-CoworkerChildReadDecision -AreAccessRulesProtected $childAcl.AreAccessRulesProtected `
            -HasReadAccess (Test-CoworkerFileReadGranted -Path $dbFile -Sid $serviceSid)
        if ($childDecisions[$dbFile] -eq 'FailClosed') {
            throw "$dbFile has a protected DACL that grants the service identity no read, and the directory's inherited ACE cannot reach it. Refusing to grant over the directory; the install unwinds."
        }
    }
    Grant-CoworkerDirectoryAccess -Path $incumbentDbDir -Rights 'Read' -Inheritance 'ObjectInherit' -Propagation 'NoPropagateInherit' -AclSnapshots $aclSnapshots
    # Inheritance is not assumed: every child that relies on it must now show read.
    foreach ($dbFile in $existingDbFiles) {
        if ($childDecisions[$dbFile] -eq 'Covered') { continue }
        if (-not (Test-CoworkerFileReadGranted -Path $dbFile -Sid $serviceSid)) {
            throw "Inherited read did not reach $dbFile after the directory grant — refusing to continue; the unwind reverts the directory grant."
        }
    }

    Write-Step 'Deploying WinSW wrapper, deployment parser and scripts'
    $winswTarget = Join-Path $script:CoworkerAppRoot 'winsw.exe'
    & $writePayload $winswTarget { Copy-Item -LiteralPath $resolvedWinSW -Destination $winswTarget -Force -ErrorAction Stop }
    # Keep the parser beside the installed scripts so later administration
    # does not need the extracted bundle.
    $resolvedParser = Resolve-CoworkerDeployParser -ParserPath $ParserPath -ParserSha256 $ParserSha256
    $parserTarget = Join-Path $script:CoworkerAppRoot 'coworker-deploy-parser.exe'
    & $writePayload $parserTarget { Copy-Item -LiteralPath $resolvedParser -Destination $parserTarget -Force -ErrorAction Stop }
    # Fixed nine-name inventory, never a glob: a stray file in the deployment
    # folder must not infiltrate the install — nothing else in the lifecycle
    # (capture, rollback, refresh, uninstall) would know it exists.
    foreach ($name in $script:CoworkerManagedScriptNames) {
        $sourceScript = Join-Path $PSScriptRoot $name
        if (-not (Test-Path -LiteralPath $sourceScript -PathType Leaf)) {
            throw "deployment folder is missing $name — refusing a partial script set."
        }
        $scriptTarget = Join-Path $script:CoworkerAppRoot $name
        & $writePayload $scriptTarget { Copy-Item -LiteralPath $sourceScript -Destination $scriptTarget -Force -ErrorAction Stop }
    }

    Write-Step 'Registering service'
    # winsw.xml is written by Register itself, not here — preserve it BEFORE
    # handing control over, and pass the EXACT write contract that follows from
    # this classification. Register must never re-decide create-vs-replace from
    # a fresh probe: a foreign file arriving mid-install must fail the write,
    # never be silently adopted as a legitimate replacement target.
    $winswXmlPath = Join-Path $script:CoworkerAppRoot 'winsw.xml'
    $xmlWriteMode = 'CreateExclusive'
    if (Test-Path -LiteralPath $winswXmlPath -PathType Leaf) {
        $xmlWriteMode = 'Replace'
        $xmlBackup = "$winswXmlPath.preserved-$(Get-Date -Format 'yyyyMMdd-HHmmss')-$([guid]::NewGuid().ToString('N').Substring(0,8))"
        [IO.File]::Copy($winswXmlPath, $xmlBackup, $false)
        $xfs = [IO.File]::Open($xmlBackup, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
        try { $xfs.Flush($true) } finally { $xfs.Close() }
        $preservedPairs.Add([pscustomobject]@{ Target = $winswXmlPath; Backup = $xmlBackup })
        Add-CoworkerJournalEntry "xml-replace=$winswXmlPath|backup=$xmlBackup"
    }
    else {
        $createdFiles.Add($winswXmlPath)
    }
    # Runtime-state preservation BEFORE first start: the keeper opens and may
    # migrate the database the moment the service starts, and the deployment
    # gates run AFTER that. On a fresh install there is nothing to protect —
    # residue is removed on unwind. On a REINSTALL the pre-existing database
    # belongs to the operator, so its bytes must survive a failed attempt:
    # snapshot app.db + sidecars as one set now, restore the set on failure
    # after verified shutdown. The writer is stopped at this point (the service
    # is only reconfigured/started inside Register), so the copy is consistent.
    $coworkerDb = Join-Path $script:CoworkerConfigRoot 'app.db'
    if (Test-Path -LiteralPath $coworkerDb -PathType Leaf) {
        $coworkerWalPath = "$coworkerDb-wal"
        $coworkerWalBytes = 0L
        if (Test-Path -LiteralPath $coworkerWalPath -PathType Leaf) {
            $coworkerWalBytes = [long](Get-Item -LiteralPath $coworkerWalPath -ErrorAction Stop).Length
        }
        $snapshotBudget = Get-CoworkerRequiredStagingBytes -DatabaseBytes ([long](Get-Item -LiteralPath $coworkerDb -ErrorAction Stop).Length) -WalBytes $coworkerWalBytes
        Assert-CoworkerVolumeBudget -Path $script:CoworkerConfigRoot -RequiredBytes $snapshotBudget
        # Protected, never TEMP: the snapshot is a plaintext copy of the operator's database.
        $snapDir = Join-Path $script:CoworkerConfigRoot ('preinstall-' + [guid]::NewGuid().ToString('N'))
        New-CoworkerProtectedDirectory -Path $snapDir -ReparseCheckStopAt $script:CoworkerConfigRoot | Out-Null
        # Capture completeness is recorded INDEPENDENTLY of what got copied.
        # A failed copy mid-set must not leave a partial list that the unwind
        # reads as a complete inventory — committed frames live only in the
        # pre-existing WAL, and deleting it because it wasn't captured is how
        # transactions die.
        $captureComplete = $false
        try {
            foreach ($ext in @('', '-wal', '-shm')) {
                $live = "$coworkerDb$ext"
                if (Test-Path -LiteralPath $live -PathType Leaf) {
                    $snapFile = Join-Path $snapDir "app.db$ext"
                    Copy-Item -LiteralPath $live -Destination $snapFile -Force -ErrorAction Stop
                    $dbSnapshot.Add([pscustomobject]@{ Live = $live; Snapshot = $snapFile; Existed = $true })
                    # Durable record of where the recovery copy lives: after a
                    # crash the journal is the only thing telling the operator
                    # what to restore FROM, and that directory is in TEMP.
                    # Flush the recovery copy to disk BEFORE recording it: a
                    # journal entry that names a snapshot still sitting in the
                    # OS cache is a promise power loss can break.
                    $sfs = [IO.File]::Open($snapFile, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
                    try { $sfs.Flush($true) } finally { $sfs.Close() }
                    Add-CoworkerJournalEntry "db-snapshot=$snapFile|live=$live"
                }
            }
            Add-CoworkerJournalEntry 'db-snapshot-set=complete'
            $captureComplete = $true
        }
        catch {
            # Incomplete capture is not a warning, it is a stop: first start
            # may migrate or rewrite the pre-existing database, and proceeding
            # without a complete copy means the operator's data has no way back.
            Remove-Item -LiteralPath $snapDir -Recurse -Force -ErrorAction SilentlyContinue
            throw "Could not fully snapshot the pre-existing coworker database ($($_.Exception.Message)) — refusing to start the service against data that cannot be restored. Resolve the copy failure and retry."
        }
        $script:dbSnapshotComplete = $captureComplete
        Write-Host '  pre-existing coworker database snapshotted (will be restored on failure)' -ForegroundColor DarkYellow
    }
    else {
        $script:dbSnapshotComplete = $false
    }

    # -CreateOnly already created the SCM entry within this attempt, so the
    # full registration owns it and may delete it on failure paths inside
    # Register itself.
    # Firewall and XML ownership come from Register's in-process transaction
    # record — the same hashtable opened before -CreateOnly, so claims from
    # BOTH phases survive even if this call throws mid-way. Register records
    # exactly what it claimed at the moment of each claim; inferring creation
    # from a before/after name probe is how foreign resources get deleted.
    # ($txState is deliberately NOT re-initialized here — that would erase the
    # service-creation claim from the first phase.)
    & (Join-Path $PSScriptRoot 'Register-CoworkerKeeperService.ps1') -OwnedByCaller -XmlWriteMode $xmlWriteMode -TransactionState $txState
    $serviceRegistered = $true
    $script:attemptCreatedFirewallRule = ($txState['FwAction'] -eq 'created')
    $script:attemptReconciledFirewall = $null
    if ($txState['FwAction'] -eq 'reconciled') {
        $script:attemptReconciledFirewall = $txState['FwSnapshot']
    }
    # XML creation proof is in-process now: presence of the flag means Register
    # verifiably created the file this invocation.
    $script:xmlCreatedByRegister = [bool]$txState['XmlCreated']

    Write-Step 'Running deployment gates'
    & (Join-Path $PSScriptRoot 'Test-CoworkerKeeperDeployment.ps1') -PricingModel $PricingModel -BeforeCommit
    if ($LASTEXITCODE -ne 0) {
        # Fail closed: a half-installed service is more dangerous than none,
        # because everything "looks successful".
        throw "Deployment gates failed with exit code $LASTEXITCODE — installation is NOT healthy; inspect output above before retrying."
    }

    # Commit is the LAST step and the only point auto-start is enabled: a
    # service that passed every gate is safe to bring up at boot, but doing
    # this anywhere earlier would let a broken install respawn or look alive.
    Write-Step 'Committing service to automatic start'
    & (Join-Path $PSScriptRoot 'Register-CoworkerKeeperService.ps1') -Commit
    # Journal completes BEFORE any retirement of recovery material: once the
    # commit is recorded, a failure below must never reach the unwind catch —
    # it would destroy a committed install whose backups are already gone.
    # Flag first: the gates have passed and the service is committed, so even
    # a journal-write failure (disk full, ACL) must report, not unwind.
    $script:installCommitted = $true
    Complete-CoworkerJournal -Status 'completed'
    # Success retires every preserved backup: the unwind lanes are closed, and
    # env backups in particular hold plaintext PRIOR credentials — leaving them
    # behind would be a secret-bearing artifact nobody tracks. Each removal is
    # verified: a silent failure leaves plaintext on disk with nobody told.
    foreach ($pair in @($preservedPairs)) {
        if (-not $pair) { continue }
        Remove-Item -LiteralPath $pair.Backup -Force -ErrorAction SilentlyContinue
        if (Test-Path -LiteralPath $pair.Backup) {
            Write-Host "WARNING: could not remove preserved backup $($pair.Backup) — it may hold prior credentials; delete it manually." -ForegroundColor Red
        }
    }
    # The pre-install database snapshot in TEMP is a plaintext copy of the
    # operator's database — committed install means it is no longer a recovery
    # input, and TEMP is not a hardened location.
    if (@($dbSnapshot).Count -gt 0 -and @($dbSnapshot)[0].Snapshot) {
        $snapRoot = Split-Path -Path (@($dbSnapshot)[0].Snapshot) -Parent
        Remove-Item -LiteralPath $snapRoot -Recurse -Force -ErrorAction SilentlyContinue
        if (Test-Path -LiteralPath $snapRoot) {
            Write-Host "WARNING: could not remove the pre-install database snapshot at $snapRoot — it is a plaintext database copy under the coworker data folder; delete it manually." -ForegroundColor Red
        }
    }
}
catch {
    # A committed install is never unwound: the journal said 'completed', the
    # gates passed, and a failure in the post-commit cleanup (backup retirement)
    # must report itself, not destroy what was just proven healthy.
    if ($script:installCommitted) {
        Write-Host "Post-commit cleanup failed: $($_.Exception.Message)" -ForegroundColor Red
        Write-Host 'The installation itself completed and passed its gates — clean up the files named above manually.' -ForegroundColor Yellow
        throw
    }
    # Unwind is ownership-driven, never existence-driven: a file or service
    # merely PRESENT is not proof this attempt made it. Phase 0 refused to run
    # over an existing service or installed exe, so the flags below — set at
    # the exact moment each artifact is created — are the only ownership proof.
    # Without them, a failure before any payload write would delete a
    # deliberately preserved .env or an operator's own script.
    Write-Host 'Installation failed — unwinding only artifacts this attempt created.' -ForegroundColor Yellow
    $compensationIncomplete = $false

    # Claims Register made BEFORE throwing live in the shared transaction
    # state, not in the success-path reads above — a mid-Register throw still
    # created the service, winsw.xml, or the firewall rule, and the unwind
    # must see those claims. Re-read them here first; the success path
    # assignment may never have run.
    if ($txState) {
        if ($txState['ServiceCreated']) { $attemptCreatedService = $true }
        $script:attemptCreatedFirewallRule = ($txState['FwAction'] -eq 'created')
        if ($txState['FwAction'] -eq 'reconciled') {
            $script:attemptReconciledFirewall = $txState['FwSnapshot']
        }
        $script:xmlCreatedByRegister = [bool]$txState['XmlCreated']
    }

    # Ownership chain: -CreateOnly succeeded earlier in this attempt, so the
    # full Register ran with -OwnedByCaller and manages deletion on its own
    # failure paths. The one case reaching here with a live attempt-owned
    # service is successful registration followed by a gate failure — that
    # service must die here, or a broken install stays up looking healthy.
    # Presence is probed by exit code, never by error-suppressed nulls:
    # 'Absent' (1060) is the only answer that skips deletion, and an
    # indeterminate probe throws into the compensation-incomplete path rather
    # than being read as absence.
    $svcPresence = $null
    try { $svcPresence = Test-CoworkerServicePresence }
    catch {
        Write-Host "WARNING: service state is indeterminate ($($_.Exception.Message)) — the service may still exist; dependent artifacts are retained." -ForegroundColor Red
        $compensationIncomplete = $true
    }
    if (($serviceRegistered -or $attemptCreatedService) -and $svcPresence -eq 'Present') {
        Write-Host 'Registration completed but a later step failed — removing the attempt-owned service (fail closed).' -ForegroundColor Yellow
        Stop-Service -Name $script:CoworkerServiceName -Force -ErrorAction SilentlyContinue
        $savedPref = $PSNativeCommandUseErrorActionPreference
        $PSNativeCommandUseErrorActionPreference = $false
        # DISABLE FIRST, then delete: if the delete fails, the service must not
        # remain Automatic and respawn the broken install at boot. Both exit
        # codes are checked — sc.exe reports failure through the code, not an
        # exception, so an ignored code means silently keeping a bad service.
        try {
            & sc.exe config $script:CoworkerServiceName start= disabled | Out-Null
            $disableExit = $LASTEXITCODE
        }
        catch {
            Write-Host "WARNING: could not invoke sc.exe config: $($_.Exception.Message)" -ForegroundColor Red
            $disableExit = -1
        }
        if ($disableExit -ne 0) {
            Write-Host "WARNING: sc.exe config start=disabled exited $disableExit — verify the service is not left Automatic." -ForegroundColor Red
            $compensationIncomplete = $true
        }
        try {
            & sc.exe delete $script:CoworkerServiceName | Out-Null
            $deleteExit = $LASTEXITCODE
        }
        catch {
            Write-Host "WARNING: could not invoke sc.exe delete: $($_.Exception.Message)" -ForegroundColor Red
            $compensationIncomplete = $true
            $deleteExit = -1
        }
        finally {
            $PSNativeCommandUseErrorActionPreference = $savedPref
        }
        if ($deleteExit -ne 0) {
            Write-Host "WARNING: service $($script:CoworkerServiceName) could not be removed — delete it in services.msc before retrying." -ForegroundColor Red
            $compensationIncomplete = $true
        }
        else {
            # Delete success means marked-for-deletion at best: proof of absence
            # requires the bounded probe. Indeterminate state never reads as gone.
            try {
                Wait-CoworkerServiceAbsent -TimeoutSeconds 20
            }
            catch {
                Write-Host "WARNING: $($_.Exception.Message) Resolve it in services.msc before retrying." -ForegroundColor Red
                $compensationIncomplete = $true
            }
        }
    }

    # Verified quiescence BEFORE touching files or data: the writer is gone
    # when the SCM probe reports definitive absence, or — for a service this
    # attempt never owned the deletion of — when it is verifiably stopped.
    # An indeterminate probe means the writer may be live; restoration must
    # not proceed on that basis.
    $writerQuiesced = $false
    if ($svcPresence -eq 'Absent') {
        $writerQuiesced = $true
    }
    elseif ($svcPresence -eq 'Present') {
        for ($wait = 0; $wait -lt 15; $wait++) {
            $presenceNow = $null
            try { $presenceNow = Test-CoworkerServicePresence } catch { break }
            if ($presenceNow -eq 'Absent') { $writerQuiesced = $true; break }
            $probe = Get-Service -Name $script:CoworkerServiceName -ErrorAction SilentlyContinue
            if ($probe -and $probe.Status -eq 'Stopped') { $writerQuiesced = $true; break }
            Start-Sleep -Milliseconds 700
        }
    }
    if (-not $writerQuiesced) {
        Write-Host "WARNING: the keeper process may still be writing (no positive proof of shutdown) — database and file restoration must not proceed. Stop it manually and verify before trusting the result." -ForegroundColor Red
        $compensationIncomplete = $true
    }

    # The keeper-written database is NEVER deleted as residue. A snapshot copy
    # that failed partway must not read as "no database existed" and erase the
    # real one — and even on a genuinely fresh install, a failed attempt's db
    # is harmless to keep: sync is idempotent, and an operator inspecting a
    # failed install deserves to see what the keeper actually wrote.
    # Restore the pre-existing coworker database set first. Three invariants:
    #   1. NO restore under a possibly-live writer — a torn restore is worse
    #      than no restore. Without proven quiescence, skip and point at the
    #      snapshot directory instead.
    #   2. The exact SET is restored: sidecars introduced by this attempt's run
    #      that have no counterpart in the snapshot are removed first, or they
    #      replay into the restored main file.
    #   3. The snapshot directory is retained until restoration VERIFIABLY
    #      completed — deleting it after a failed copy destroys the only
    #      recovery copy of the operator's database.
    if (@($dbSnapshot).Count -gt 0) {
        if (-not $script:dbSnapshotComplete) {
            # Partial capture: the list is NOT a complete inventory, so acting
            # on it would delete pre-existing sidecars that were never saved.
            Write-Host "WARNING: the pre-install database snapshot was INCOMPLETE — no database was changed or deleted. Recover from the retained snapshot copy manually." -ForegroundColor Red
            $compensationIncomplete = $true
        }
        elseif (-not $writerQuiesced) {
            Write-Host "WARNING: writer shutdown unproven — NOT restoring the database. The pre-install snapshot is kept intact; restore it manually once the keeper is verifiably stopped." -ForegroundColor Red
            $compensationIncomplete = $true
        }
        else {
            Write-Host '  restoring pre-existing coworker database snapshot.' -ForegroundColor Yellow
            $restoreFailed = $false
            # Remove sidecars this attempt introduced first — they belong to a
            # foreign generation and must never replay into the restored main.
            # A failure here is a restore failure: leaving the file AND deleting
            # the snapshot afterward strands a sidecar with no recovery copy.
            foreach ($ext in @('-wal', '-shm')) {
                $live = "$(Join-Path $script:CoworkerConfigRoot 'app.db')$ext"
                $inSnapshot = @($dbSnapshot) | Where-Object { $_.Live -eq $live }
                if (-not $inSnapshot -and (Test-Path -LiteralPath $live -PathType Leaf)) {
                    try {
                        Remove-Item -LiteralPath $live -Force -ErrorAction Stop
                    }
                    catch {
                        Write-Host "WARNING: could not remove introduced sidecar $live before restoring — aborting the restore and keeping the snapshot. Original bytes are at the retained snapshot copy." -ForegroundColor Red
                        $compensationIncomplete = $true
                        $restoreFailed = $true
                    }
                }
            }
            if ($restoreFailed) {
                Write-Host '  restore aborted — pre-existing database snapshot is retained for manual recovery.' -ForegroundColor Red
            }
            else {
                foreach ($snap in @($dbSnapshot)) {
                    if (-not $snap) { continue }
                    try {
                        Copy-Item -LiteralPath $snap.Snapshot -Destination $snap.Live -Force -ErrorAction Stop
                    }
                    catch {
                        Write-Host "WARNING: could not restore $($snap.Live) from snapshot — the pre-install copy is kept in place; restore manually." -ForegroundColor Red
                        $compensationIncomplete = $true
                        $restoreFailed = $true
                    }
                }
                if (-not $restoreFailed) {
                    $snapRoot = Split-Path -Path (@($dbSnapshot)[0].Snapshot) -Parent
                    Remove-Item -LiteralPath $snapRoot -Recurse -Force -ErrorAction SilentlyContinue
                }
            }
        }
    }

    # Firewall unwind, driven by Register's handoff record:
    #   created     -> delete exactly the rule this attempt created
    #   reconciled  -> restore the pre-reconcile settings Register recorded
    #   none        -> leave everything alone
    $fwName = "$($script:CoworkerServiceName)-TCP$($script:CoworkerPort)"
    if ($script:attemptCreatedFirewallRule) {
        $fwRule = Get-NetFirewallRule -Name $fwName -ErrorAction SilentlyContinue
        if ($fwRule -and (Test-CoworkerFirewallRuleIdentity -Rule $fwRule -Port $script:CoworkerPort)) {
            try {
                $fwRule | Remove-NetFirewallRule -ErrorAction Stop
            }
            catch {
                Write-Host "WARNING: could not remove the firewall rule this attempt created ($fwName) — remove it manually." -ForegroundColor Red
                $compensationIncomplete = $true
            }
        }
    }
    elseif ($script:attemptReconciledFirewall) {
        try {
            $s = $script:attemptReconciledFirewall
            # Restore every recorded field. Forcing RemotePort/LocalAddress to
            # Any would widen a rule that originally restricted them.
            Set-NetFirewallRule -Name $fwName -Direction $s.Direction -Action $s.Action -Enabled $s.Enabled `
                -Profile $s.Profile -Protocol $s.Protocol -LocalPort $s.LocalPort `
                -RemoteAddress $s.RemoteAddress -RemotePort $s.RemotePort -LocalAddress $s.LocalAddress -ErrorAction Stop | Out-Null
            Write-Host '  restored the firewall rule to its pre-reconcile shape.' -ForegroundColor Yellow
        }
        catch {
            Write-Host "WARNING: the firewall rule was reconciled but could not be restored to its original shape — review it in the firewall console." -ForegroundColor Red
            $compensationIncomplete = $true
        }
    }

    # Two disjoint lanes, never mixed — and they run BEFORE ACL restoration,
    # because restoring a permissive original ACL before restoring the file's
    # original bytes would leave the fresh secret bytes exposed under it.
    #   REPLACED targets (existed before this attempt) -> restore their bytes.
    #     A failed restore must NOT fall through to deletion: deleting a target
    #     whose backup failed would destroy both the new file and the old one.
    #   CREATED targets (absent before this attempt) -> delete them.
    # No wildcard sweeps: a '*.ps1' glob would take an operator's own scripts,
    # and the config tree may hold a preserved database from an earlier
    # uninstall. Empty directories are idempotent for the retry.
    # (ACL restoration is a proven-delta undo now — nothing relaxes descriptors
    # wholesale, so no "unsafe to relax" ledger is needed.)
    foreach ($pair in @($preservedPairs)) {
        if (-not $pair) { continue }
        if ($pair.IsEnv) {
            # Env restore goes through the same protected publish: a plain copy
            # would put the old credentials back under the NEW descriptor — or,
            # worse, leave the failed attempt's fresh secret if the copy fails.
            # One finally for the whole stage lifetime, mirroring the publish
            # lane: the restore stage holds the OLD credentials, and NO failure
            # — create, write, or move — may leave it behind untracked.
            $stage = "$($pair.Target).restore-$([guid]::NewGuid().ToString('N').Substring(0,8))"
            try {
                $oldText = [System.Text.UTF8Encoding]::new($false, $true).GetString([IO.File]::ReadAllBytes($pair.Backup))
                if (-not $pair.Sddl) {
                    throw "no recorded prior descriptor for $($pair.Target) — refusing to restore the env file with an unknown ACL"
                }
                $priorSec = [System.Security.AccessControl.FileSecurity]::new()
                $priorSec.SetSecurityDescriptorSddlForm($pair.Sddl)
                $rfs = [System.IO.FileSystemAclExtensions]::Create(
                    [System.IO.FileInfo]::new($stage),
                    [System.IO.FileMode]::CreateNew,
                    [System.IO.FileAccess]::Write,
                    [System.IO.FileShare]::None,
                    4096,
                    [System.IO.FileOptions]::None,
                    $priorSec)
                try {
                    $rbytes = [System.Text.UTF8Encoding]::new($false).GetBytes($oldText)
                    $rfs.Write($rbytes, 0, $rbytes.Length)
                    $rfs.Flush($true)
                }
                finally { $rfs.Close() }
                [IO.File]::Move($stage, $pair.Target, $true)
                Remove-Item -LiteralPath $pair.Backup -Force -ErrorAction SilentlyContinue
            }
            catch {
                Write-Host "WARNING: could not restore $($pair.Target); the original bytes are kept at $($pair.Backup) — restore them manually. Its ACL is left hardened on purpose." -ForegroundColor Red
                $compensationIncomplete = $true
            }
            finally {
                Remove-Item -LiteralPath $stage -Force -ErrorAction SilentlyContinue
            }
            continue
        }
        try {
            Copy-Item -LiteralPath $pair.Backup -Destination $pair.Target -Force -ErrorAction Stop
            Remove-Item -LiteralPath $pair.Backup -Force -ErrorAction SilentlyContinue
        }
        catch {
            Write-Host "WARNING: could not restore $($pair.Target); the original bytes are kept at $($pair.Backup) — copy them back manually before retrying." -ForegroundColor Red
            $compensationIncomplete = $true
        }
    }
    foreach ($leftoverFile in @($createdFiles)) {
        if (-not $leftoverFile) { continue }
        # winsw.xml is special: Register writes it, and only Register's handoff
        # proves this invocation created it. If a foreign file arrived and
        # Register refused (CreateNew failed), this path is NOT attempt-owned
        # and must survive.
        if ($leftoverFile -eq (Join-Path $script:CoworkerAppRoot 'winsw.xml')) {
            if (-not $script:xmlCreatedByRegister) {
                Write-Host '  winsw.xml left in place — no creation proof from Register; may belong to a foreign write.' -ForegroundColor DarkYellow
                continue
            }
        }
        Remove-Item -LiteralPath $leftoverFile -Force -ErrorAction SilentlyContinue
        if (Test-Path -LiteralPath $leftoverFile) {
            Write-Host "WARNING: could not remove $leftoverFile — remove it manually before retrying." -ForegroundColor Red
            $compensationIncomplete = $true
        }
    }
    # Grant undo runs LAST and newest-first. Each snapshot is a proven-delta
    # record from Grant-CoworkerDirectoryAccess; Undo-CoworkerDirectoryGrant
    # reverses only the exact difference and only while the live DACL still
    # matches what this attempt left — intervening edits make it refuse.
    for ($i = @($aclSnapshots).Count - 1; $i -ge 0; $i--) {
        $snap = @($aclSnapshots)[$i]
        if (-not $snap) { continue }
        if (-not (Test-Path -LiteralPath $snap.Path)) { continue }
        try {
            $undone = Undo-CoworkerDirectoryGrant -Snapshot $snap
            if (-not $undone) {
                Write-Host "  directory grant on $($snap.Path) left in place — the live ACL no longer matches this attempt's recorded delta (intervening edits); review manually." -ForegroundColor Yellow
                $compensationIncomplete = $true
            }
            elseif ($snap.LedgerEntryId) {
                # The ledger entry describes a grant that no longer exists; drop it only
                # once the undo verified, so an unverified grant stays reconcilable.
                try {
                    $ledgerNow = Read-CoworkerAclLedger
                    $keptEntries = @(@($ledgerNow.Entries) | Where-Object { [string]$_.Id -ne $snap.LedgerEntryId })
                    Save-CoworkerAclLedger -Entries $keptEntries
                }
                catch {
                    Write-Host "WARNING: could not drop ledger entry $($snap.LedgerEntryId) from $(Get-CoworkerLedgerPath) — remove it manually." -ForegroundColor Red
                    $compensationIncomplete = $true
                }
            }
        }
        catch {
            Write-Host "WARNING: could not undo the directory grant on $($snap.Path) — verify the service identity's access manually." -ForegroundColor Red
            $compensationIncomplete = $true
        }
    }

    # The journal clears ONLY when every compensation verified — a skipped,
    # failed, or indeterminate undo must leave both the record and the recovery
    # artifacts, because clearing it would let a retry start over a machine
    # that is not actually clean.
    $journalPath = Get-CoworkerJournalPath
    if (-not (Test-Path -LiteralPath $journalPath -PathType Leaf)) {
        # already cleared
    }
    elseif ($compensationIncomplete) {
        Write-Host "UNWIND INCOMPLETE — the install journal at $journalPath is RETAINED so the next run refuses to start over a half-recovered machine. Resolve the warnings above, restore what it lists, then delete the journal." -ForegroundColor Red
    }
    else {
        Complete-CoworkerJournal -Status 'unwound'
    }
    throw
}

Write-Host ''
Write-Host 'Coworker keeper installed and verified.' -ForegroundColor Green
Write-Host "  app:    $script:CoworkerAppRoot"
Write-Host "  config: $script:CoworkerConfigRoot"
# Print host:port ONLY — never the env-derived base path, which can contain an
# expanded credential (APP_BASE_PATH=$LOGIN_PASSWORD) that escaping does not
# redact and that would persist in console transcripts.
Write-Host "  health: http://127.0.0.1:$($script:CoworkerPort)/ (see deployed env for any APP_BASE_PATH prefix)"
}
finally {
    Exit-CoworkerOperationLock
}
