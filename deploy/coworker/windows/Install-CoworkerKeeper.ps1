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
    Optional pre-downloaded WinSW-x64.exe. When omitted the script downloads
    the pinned release and verifies its pinned hash.

.PARAMETER MainSqlitePath
    Absolute path of the incumbent keeper app.db (read-only source). Defaults
    to the standard incumbent location; override only for custom layouts.

.PARAMETER ManagementKey
    CPA management key (the `secret-key` under `management` in CPA's
    config.yaml; `remote-management` is the legacy path CPA still accepts).
    Credit Manager is a CPA plugin and adds no auth of its own, so the same key
    serves both. Written only into the ACL-protected env file.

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

Assert-Pwsh7
Assert-Administrator

if (-not $MainSqlitePath) {
    $MainSqlitePath = 'C:\Users\saeids\.cpa-usage-keeper\app.db'
}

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
if (Get-Service -Name $script:CoworkerServiceName -ErrorAction SilentlyContinue) {
    throw "Service $script:CoworkerServiceName already exists. Use Upgrade-CoworkerKeeper.ps1 or uninstall first."
}

$incumbentEnvPath = Join-Path $script:IncumbentAppRoot '.env'
if (-not (Test-Path -LiteralPath $incumbentEnvPath -PathType Leaf)) {
    throw "Incumbent env file not found at $incumbentEnvPath — the coworker env is derived from it. Configure the incumbent keeper first."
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
$canonSelf = ([IO.Path]::GetFullPath((Join-Path $script:CoworkerDataRoot 'app.db'))).TrimEnd('\')
if ($canonMain -ieq $canonSelf) {
    throw "MainSqlitePath '$MainSqlitePath' IS the coworker's own database — the keeper refuses that selection. Point at the incumbent keeper's app.db."
}
# The keeper compares file IDENTITIES, not strings: on Windows a hard link,
# an 8.3 short name, or a junction makes two different spellings one file.
# String equality alone would miss those; compare resolved identity whenever
# the target exists.
if (Test-Path -LiteralPath $canonSelf -PathType Leaf) {
    try {
        $mainItem = Get-Item -LiteralPath $canonMain -Force -ErrorAction Stop
        $selfItem = Get-Item -LiteralPath $canonSelf -Force -ErrorAction Stop
        if ($mainItem.LinkType -or ($mainItem.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw "MainSqlitePath '$MainSqlitePath' is a link or reparse point — refusing to sync from an indirection that may resolve to the coworker database."
        }
    }
    catch [System.Management.Automation.ItemNotFoundException] { }
}

# The keeper trims LOGIN_PASSWORD and treats the result as required: a
# whitespace-only password passes this script but kills the service on boot,
# after every mutation. Validate the EFFECTIVE value now.
if (-not $LoginPassword -or $LoginPassword.Trim().Length -eq 0) {
    throw 'LoginPassword is blank or whitespace-only — the keeper trims it and refuses an empty admin password. Supply a real password.'
}
# The pinned keeper also rejects the public example password — and it TRIMS
# the value before comparing (internal/config/config.go), so a space-padded
# spelling of the placeholder is equally invalid. Compare the same way.
if ($LoginPassword.Trim() -ceq 'replace-with-your-login-password') {
    throw 'LoginPassword is the public example value "replace-with-your-login-password" — the keeper trims and rejects it on boot. Supply a real password.'
}

# Parse the incumbent env up front — an unparseable file must fail before any
# mutation, and the parse result is reused by the transform below.
# Strict bytes-level read: BOM bytes must reach the parser (godotenv rejects
# them as key garbage — silently stripping them would accept a file the keeper
# itself refuses), and invalid UTF-8 must throw rather than degrade into
# replacement characters that corrupt secrets.
$incumbentParsed = Read-DotenvText -Text ([System.Text.UTF8Encoding]::new($false, $true).GetString([IO.File]::ReadAllBytes($incumbentEnvPath)))
Assert-DotenvNoCaseCollisions -Parsed $incumbentParsed -Source $incumbentEnvPath

$foreignListener = Get-NetTCPConnection -LocalPort $script:CoworkerPort -State Listen -ErrorAction SilentlyContinue
if ($foreignListener) {
    $ownerPid = $foreignListener[0].OwningProcess
    $ownerProc = Get-Process -Id $ownerPid -ErrorAction SilentlyContinue
    throw "Port $($script:CoworkerPort) is already in use by PID $ownerPid ($($ownerProc.ProcessName)). Free the port or change CoworkerPort in CoworkerKeeper.Common.ps1 before installing."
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
    $resolvedWinSW = Join-Path $env:TEMP $script:WinSWFileName
}
if ($WinSWPath) {
    Test-FileHash -Path $resolvedWinSW -ExpectedSha256 $script:WinSWSha256 -Label 'WinSW wrapper'
}
else {
    Save-VerifiedDownload -Url $script:WinSWDownloadUrl -Path $resolvedWinSW -Label 'WinSW wrapper' `
        -Verify { Test-FileHash -Path $resolvedWinSW -ExpectedSha256 $script:WinSWSha256 -Label 'WinSW wrapper' } | Out-Null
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
}
catch {
    Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
    throw
}

Write-Step 'Rendering the coworker env in memory before touching the system'
# The incumbent keeper's .env is the canonical format; the coworker env must
# never drift into its own dialect. The file is parsed with godotenv
# semantics, comments and blank lines carry over verbatim, entry lines are
# re-emitted in canonical KEY=value form (duplicate keys collapse to the
# godotenv-correct last-wins value), the coworker overrides are applied to
# the parsed map, and coworker-only keys are appended in one marked block.
# Rendering happens here because ConvertTo-DotenvValue rejects unrepresentable
# values loudly — that rejection must fire before ANY mutation, not after the
# service entry exists.
$overrides = [ordered]@{
    'APP_HOST'                        = '0.0.0.0'
    'APP_PORT'                        = "$($script:CoworkerPort)"
    'WORK_DIR'                        = ($script:CoworkerDataRoot -replace '\\', '/')
    'TLS_ENABLED'                     = 'false'
    'AUTH_ENABLED'                    = 'true'
    'LOGIN_PASSWORD'                  = $LoginPassword
    'CPA_BASE_URL'                    = $CreditManagerBaseUrl
    'CPA_MANAGEMENT_KEY'              = $ManagementKey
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
    'CREDIT_MANAGER_ADMIN_KEY'        = $ManagementKey
    'PRICING_STALE_AFTER'             = '180s'
    'COWORKER_REVALIDATE_INTERVAL'    = '60s'
    'CONNECTED_ACCOUNTS_PAGE_SIZE'    = '24'
    'CONNECTED_ACCOUNTS_MAX_PAGES'    = '84'
    'CONNECTED_ACCOUNTS_MAX_ACCOUNTS' = '2000'
}

$entries = $incumbentParsed.Entries

# Inheritance is intentional (the coworker env is derived from the incumbent's),
# but a crossed auth/proxy/secret setting becomes ACTIVE in a second process
# serving other users. None of these block — they may be exactly what is
# wanted — but each is named so an unexpected one is visible now, not in
# production. Values are never printed.
$overrideKeysForReport = @($overrides.Keys) + @($coworkerOnly.Keys)
# Count only overrides that actually existed in the incumbent file — the rest
# are new keys, not replacements.
$overriddenCountForReport = @($overrideKeysForReport | Where-Object { $incumbentParsed.Entries.Contains($_) }).Count
$inheritanceRisks = Get-DotenvInheritanceRisks -Parsed $incumbentParsed -OverriddenKeys $overrideKeysForReport
if ($inheritanceRisks.Count -gt 0) {
    Write-Host ''
    Write-Host "  Inherited env: $($incumbentParsed.Entries.Count) keys, $overriddenCountForReport overridden" -ForegroundColor DarkYellow
    foreach ($risk in $inheritanceRisks) {
        Write-Host ("  RISK  inherited {0,-34} {1}" -f $risk.Key, $risk.Category) -ForegroundColor DarkYellow
    }
    Write-Host '  Install continues. Review the coworker .env if any of these are unexpected.' -ForegroundColor DarkYellow
    Write-Host ''
}

# Applying overrides must REPLACE any case-variant spelling, not add a second
# key beside it. An incumbent holding 'app_port' would otherwise keep it
# while 'APP_PORT' is added — and on Windows those are the same variable,
# resolved nondeterministically by godotenv.Overload's random map order. The
# same reasoning covers every fixed key, so each canonical key evicts its
# case-insensitive twins first.
$canonicalKeys = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
foreach ($key in $overrides.Keys) { [void]$canonicalKeys.Add($key) }
foreach ($key in $coworkerOnly.Keys) { [void]$canonicalKeys.Add($key) }
# Spellings evicted in favour of a canonical key. The emission pass must skip
# these entirely: their value is gone from $entries, and marking them emitted
# would prevent the canonical key from being written at all.
$evictedKeys = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
foreach ($existing in @($entries.Keys)) {
    if ($canonicalKeys.Contains($existing)) { continue }
    foreach ($canonical in $canonicalKeys) {
        if ([string]::Equals($existing, $canonical, [System.StringComparison]::OrdinalIgnoreCase)) {
            $entries.Remove($existing)
            [void]$evictedKeys.Add($existing)
            break
        }
    }
}
foreach ($key in $overrides.Keys) {
    $entries[$key] = $overrides[$key]
}
foreach ($key in $coworkerOnly.Keys) {
    $entries[$key] = $coworkerOnly[$key]
}

# Validate the FINAL rendered map, not just the input: the eviction above is
# supposed to make collisions impossible, but a bug there must fail here in
# memory rather than produce an env the keeper resolves at random.
Assert-DotenvNoCaseCollisions -Parsed ([pscustomobject]@{ Entries = $entries }) -Source 'rendered coworker env'

# Emission is concatenation, not line-joining: gap items already carry
# their original newlines verbatim, and each canonical entry supplies its
# own. Keys are tracked ordinally — godotenv keys are case-sensitive, so a
# case-insensitive emitted-set would silently drop a distinct lowercase key.
$envOut = [System.Text.StringBuilder]::new()
$emittedKeys = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
foreach ($item in $incumbentParsed.Lines) {
    if ($item.Kind -eq 'entry') {
        # An evicted case-variant spelling is dropped here; its canonical key
        # is written by the appended block with the override value.
        if ($evictedKeys.Contains($item.Key)) { continue }
        # First occurrence position emits the final (last-wins) value;
        # later duplicates of the same key are dropped — same result
        # godotenv would compute, but visible in the file.
        if ($emittedKeys.Contains($item.Key)) { continue }
        [void]$emittedKeys.Add($item.Key)
        [void]$envOut.Append("$((Format-DotenvKeyForEmission $item.Key))=$(ConvertTo-DotenvValue $entries[$item.Key])`n")
    }
    else {
        [void]$envOut.Append($item.Raw)
    }
}
$appended = [System.Collections.Generic.List[string]]::new()
foreach ($key in $entries.Keys) {
    if (-not $emittedKeys.Contains($key)) {
        $appended.Add("$((Format-DotenvKeyForEmission $key))=$(ConvertTo-DotenvValue $entries[$key])")
    }
}
if ($appended.Count -gt 0) {
    if ($envOut.Length -gt 0 -and -not $envOut.ToString().EndsWith("`n")) {
        [void]$envOut.Append("`n")
    }
    [void]$envOut.Append("`n# =============================================================================`n")
    [void]$envOut.Append("# Coworker-specific settings — appended by Install-CoworkerKeeper.ps1`n")
    [void]$envOut.Append("# =============================================================================`n")
    foreach ($a in $appended) { [void]$envOut.Append("$a`n") }
}
$envText = $envOut.ToString()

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
Start-CoworkerJournal -Operation 'install'
try {
    Write-Step 'Creating install roots'
    foreach ($dir in @(
        $script:CoworkerAppRoot,
        $script:CoworkerConfigRoot,
        $script:CoworkerDataRoot,
        (Join-Path $script:CoworkerConfigRoot 'logs'),
        (Join-Path $script:CoworkerConfigRoot 'backups'),
        (Join-Path $script:CoworkerConfigRoot 'tmp'),
        (Join-Path $script:CoworkerAppRoot 'versions')
    )) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }

    Write-Step 'Creating service entry stopped so the virtual account becomes resolvable'
    # Ordering constraint that shapes this whole script: NT SERVICE\<name> only
    # resolves through the LSA once the SCM entry exists, and every ACL grant
    # below names that account. The service is therefore registered STOPPED
    # before any hardening — files need not exist yet in this phase.
    # Phase 0 proved no service with this name existed, so anything present
    # after this point originates here — mark ownership BEFORE the call because
    # a partial registration still belongs to this attempt.
    $attemptCreatedService = $true
    # The shared transaction state is created HERE, before the first Register
    # call, and passed to BOTH phases — Install is the sole compensation owner
    # and must see every claim Register makes, even ones made before a throw.
    $txState = @{}
    & (Join-Path $PSScriptRoot 'Register-CoworkerKeeperService.ps1') -CreateOnly -TransactionState $txState
    if ($txState['ServiceCreated']) { $attemptCreatedService = $true }
    $serviceRegistered = $true

    Write-Step 'Hardening directory ACLs before any secret is written'
    # Snapshot the original ACL of every path BEFORE touching it. Set-Acl is
    # itself a mutation: a failure after one of these calls must restore the
    # original security descriptor, not leave the hardened one half-applied
    # and call it success. Entries are (path, securityDescriptorSddl) pairs in
    # application order; the unwind restores in reverse.
    $captureAcl = {
        param($path)
        if (Test-Path -LiteralPath $path) {
            $sddl = (Get-Acl -LiteralPath $path).Sddl
            $aclSnapshots.Add([pscustomobject]@{
                Path = $path
                Sddl = $sddl
            })
            # Durable copy of the compensation data: if the process dies before
            # the ACL is changed, the next run gets this refusal anyway; if it
            # dies AFTER, this line is the only record of the original SDDL.
            Add-CoworkerJournalEntry "acl-snapshot=$path|$sddl"
        }
    }
    # Layout: the config ROOT is read+execute-only for the service identity so
    # the .env inside it can never be rewritten or deleted by the service.
    # WORK_DIR points at data\ (service-writable) because SQLite creates the
    # -wal/-shm sidecars next to app.db. logs/backups/tmp are writable too.
    foreach ($writableDir in @(
        $script:CoworkerDataRoot,
        (Join-Path $script:CoworkerConfigRoot 'logs'),
        (Join-Path $script:CoworkerConfigRoot 'backups'),
        (Join-Path $script:CoworkerConfigRoot 'tmp')
    )) {
        & $captureAcl $writableDir
    }
    & $captureAcl $script:CoworkerConfigRoot
    & $captureAcl $script:CoworkerAppRoot

    foreach ($writableDir in @(
        $script:CoworkerDataRoot,
        (Join-Path $script:CoworkerConfigRoot 'logs'),
        (Join-Path $script:CoworkerConfigRoot 'backups'),
        (Join-Path $script:CoworkerConfigRoot 'tmp')
    )) {
        $wacl = Get-Acl -LiteralPath $writableDir
        $wacl.SetAccessRuleProtection($true, $false)
        $wacl.Access | ForEach-Object { $wacl.RemoveAccessRule($_) | Out-Null }
        foreach ($grant in @(
            @{ Identity = 'NT AUTHORITY\SYSTEM'; Rights = 'FullControl' },
            @{ Identity = 'BUILTIN\Administrators'; Rights = 'FullControl' },
            @{ Identity = $script:CoworkerServiceIdentity; Rights = 'Modify' }
        )) {
            $wrule = New-Object System.Security.AccessControl.FileSystemAccessRule(
                $grant.Identity, $grant.Rights, 'ContainerInherit,ObjectInherit', 'None', 'Allow')
            $wacl.AddAccessRule($wrule)
        }
        Set-Acl -LiteralPath $writableDir -AclObject $wacl
    }
    $rootAcl = Get-Acl -LiteralPath $script:CoworkerConfigRoot
    $rootAcl.SetAccessRuleProtection($true, $false)
    $rootAcl.Access | ForEach-Object { $rootAcl.RemoveAccessRule($_) | Out-Null }
    foreach ($grant in @(
        @{ Identity = 'NT AUTHORITY\SYSTEM'; Rights = 'FullControl' },
        @{ Identity = 'BUILTIN\Administrators'; Rights = 'FullControl' },
        @{ Identity = $script:CoworkerServiceIdentity; Rights = 'ReadAndExecute' }
    )) {
        $rrule = New-Object System.Security.AccessControl.FileSystemAccessRule(
            $grant.Identity, $grant.Rights, 'ContainerInherit,ObjectInherit', 'None', 'Allow')
        $rootAcl.AddAccessRule($rrule)
    }
    Set-Acl -LiteralPath $script:CoworkerConfigRoot -AclObject $rootAcl

    Write-Step 'Granting the service identity read and execute on the program root'
    # This must happen BEFORE any payload is copied in. Windows ACL inheritance
    # is applied at file-creation time: hardening the directory afterwards would
    # never reach files already inside it, and the virtual account (which is not
    # in BUILTIN\Users) could not execute them.
    $appAcl = Get-Acl -LiteralPath $script:CoworkerAppRoot
    $appAcl.SetAccessRuleProtection($true, $false)
    $appAcl.Access | ForEach-Object { $appAcl.RemoveAccessRule($_) | Out-Null }
    foreach ($grant in @(
        @{ Identity = 'NT AUTHORITY\SYSTEM'; Rights = 'FullControl' },
        @{ Identity = 'BUILTIN\Administrators'; Rights = 'FullControl' },
        @{ Identity = $script:CoworkerServiceIdentity; Rights = 'ReadAndExecute' }
    )) {
        $arule = New-Object System.Security.AccessControl.FileSystemAccessRule(
            $grant.Identity, $grant.Rights, 'ContainerInherit,ObjectInherit', 'None', 'Allow')
        $appAcl.AddAccessRule($arule)
    }
    Set-Acl -LiteralPath $script:CoworkerAppRoot -AclObject $appAcl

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
    & $writePayload $targetExe { Copy-Item -LiteralPath $extractedExe.FullName -Destination $targetExe -Force -ErrorAction Stop }
    Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue

    Write-Step 'Writing the pre-rendered coworker env'
    $envPath = Get-CoworkerEnvPath
    # Fresh secrets must NEVER exist under the old file's ACL, even briefly.
    # Write to a staging file first, lock THAT down, then publish by rename —
    # so at no instant do plaintext new credentials sit under a permissive
    # descriptor a previous install (or an operator) left behind.
    $envStage = "$envPath.staging-$([guid]::NewGuid().ToString('N').Substring(0,8))"
    Write-Utf8NoBom -Path $envStage -Text $envText
    $stageAcl = Get-Acl -LiteralPath $envStage
    $stageAcl.SetAccessRuleProtection($true, $false)
    $stageAcl.Access | ForEach-Object { $stageAcl.RemoveAccessRule($_) | Out-Null }
    foreach ($grant in @(
        @{ Identity = 'NT AUTHORITY\SYSTEM'; Rights = 'FullControl' },
        @{ Identity = 'BUILTIN\Administrators'; Rights = 'FullControl' },
        @{ Identity = $script:CoworkerServiceIdentity; Rights = 'Read' }
    )) {
        $erule = New-Object System.Security.AccessControl.FileSystemAccessRule(
            $grant.Identity, $grant.Rights, 'None', 'None', 'Allow')
        $stageAcl.AddAccessRule($erule)
    }
    Set-Acl -LiteralPath $envStage -AclObject $stageAcl
    # Publish: preserve the old bytes first (so unwind can restore them), then
    # rename the locked-down staging file over the live path. The rename is
    # same-volume and atomic — the live path never holds unprotected secrets.
    & $writePayload $envPath { Move-Item -LiteralPath $envStage -Destination $envPath -Force -ErrorAction Stop }
    Remove-Item -LiteralPath $envStage -Force -ErrorAction SilentlyContinue

    Write-Step 'Granting read access to the incumbent database directory'
    # SQLite deletes -wal/-shm on clean close and recreates them on next open;
    # per-file ACEs die with the file. The grant therefore lands on the parent
    # directory as an inherited read-only ACE — additive, never a write, never
    # touching existing entries.
    # LiteralPath alone already returns the parent; -Parent is not valid in
    # the LiteralPath parameter set (throws ParameterBindingException on pwsh 7).
    $incumbentDbDir = Split-Path -LiteralPath $MainSqlitePath
    # Provenance-driven grant, not blind add-and-snapshot. Two rules:
    #   RETRY: if a suitable inheritable read grant for the service identity
    #     already exists, this is a no-op — .NET ACE merging would otherwise
    #     create nothing distinguishable, and an undo that can't tell merged
    #     from added is exactly the irreversibility the architect flagged.
    #   UNDO: only an ACE this attempt verifiably added is ever removed, by
    #     exact identity+mask+inheritance match — never a whole-DACL replay,
    #     which would clobber intervening administrator edits.
    $serviceSid = (New-Object System.Security.Principal.NTAccount($script:CoworkerServiceIdentity)).Translate([System.Security.Principal.SecurityIdentifier]).Value
    $dirAcl = Get-Acl -LiteralPath $incumbentDbDir
    # Bitwise, not "-band nonzero": an ACE granting only a fragment of Read
    # (e.g. attributes but not data) must NOT count as a suitable grant, or
    # the retry would skip adding the one ACE the service actually needs.
    $readMask = [int][System.Security.AccessControl.FileSystemRights]::Read
    $alreadyGranted = $false
    # Any same-SID Allow ACE on this dir that is NOT a full-Read grant is a
    # merge hazard: .NET's AddAccessRule OR-s the masks of same-SID same-flags
    # Allow ACEs, so adding Read would mutate the EXISTING ACE into the exact
    # shape our undo deletes. Record its original mask so undo can put it back.
    $mergeHazardAce = $null
    foreach ($ace in $dirAcl.Access) {
        if ($ace.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value -ne $serviceSid) { continue }
        if ($ace.AccessControlType -ne 'Allow') { continue }
        if (([int]$ace.FileSystemRights -band $readMask) -eq $readMask -and
            ($ace.InheritanceFlags -band [System.Security.AccessControl.InheritanceFlags]::ObjectInherit)) {
            $alreadyGranted = $true
            break
        }
        # Same SID + same inheritance flags as the ACE we would add = mergeable.
        if ($ace.InheritanceFlags -eq [System.Security.AccessControl.InheritanceFlags]::ObjectInherit -and
            $ace.PropagationFlags -eq [System.Security.AccessControl.PropagationFlags]::None -and
            -not $mergeHazardAce) {
            $mergeHazardAce = $ace
        }
    }
    if ($alreadyGranted) {
        Write-Host '  suitable inherited read grant already present — no-op' -ForegroundColor DarkYellow
        $script:incumbentAceAddedByAttempt = $false
    }
    else {
        # The incumbent directory is deliberately NOT in the generic snapshot
        # list: the unwind's replay loop restores whole DACLs, and replaying
        # this directory's would discard administrator edits made between
        # install and rollback. Compensation here is only ever the targeted
        # restoration of the one ACE this attempt touched.
        $script:incumbentAcePriorMask = $null
        if ($mergeHazardAce) {
            # Remember the pre-merge mask so undo restores the operator's grant
            # instead of deleting an ACE that predated this install.
            $script:incumbentAcePriorMask = [int]$mergeHazardAce.FileSystemRights
            Add-CoworkerJournalEntry "incumbent-ace-merge=$incumbentDbDir|priormask=$($script:incumbentAcePriorMask)"
            Write-Host '  an existing grant will be merged with the read ACE — the original mask is recorded for undo' -ForegroundColor DarkYellow
        }
        $inheritRule = New-Object System.Security.AccessControl.FileSystemAccessRule(
            $script:CoworkerServiceIdentity, 'Read', 'ObjectInherit', 'None', 'Allow')
        $dirAcl.AddAccessRule($inheritRule)
        Set-Acl -LiteralPath $incumbentDbDir -AclObject $dirAcl
        $script:incumbentAceAddedByAttempt = $true
        Add-CoworkerJournalEntry "incumbent-ace-added=$incumbentDbDir"
    }

    Write-Step 'Deploying WinSW wrapper and scripts'
    $winswTarget = Join-Path $script:CoworkerAppRoot 'winsw.exe'
    & $writePayload $winswTarget { Copy-Item -LiteralPath $resolvedWinSW -Destination $winswTarget -Force -ErrorAction Stop }
    foreach ($script in (Get-ChildItem -LiteralPath $PSScriptRoot -Filter '*.ps1')) {
        $scriptTarget = Join-Path $script:CoworkerAppRoot $script.Name
        & $writePayload $scriptTarget { Copy-Item -LiteralPath $script.FullName -Destination $scriptTarget -Force -ErrorAction Stop }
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
    $coworkerDb = Join-Path $script:CoworkerDataRoot 'app.db'
    if (Test-Path -LiteralPath $coworkerDb -PathType Leaf) {
        $snapDir = Join-Path $env:TEMP ("coworker-preinstall-" + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Force -Path $snapDir | Out-Null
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
    & (Join-Path $script:CoworkerAppRoot 'Register-CoworkerKeeperService.ps1') -OwnedByCaller -XmlWriteMode $xmlWriteMode -TransactionState $txState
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
    & (Join-Path $script:CoworkerAppRoot 'Test-CoworkerKeeperDeployment.ps1')
    if ($LASTEXITCODE -ne 0) {
        # Fail closed: a half-installed service is more dangerous than none,
        # because everything "looks successful".
        throw "Deployment gates failed with exit code $LASTEXITCODE — installation is NOT healthy; inspect output above before retrying."
    }

    # Commit is the LAST step and the only point auto-start is enabled: a
    # service that passed every gate is safe to bring up at boot, but doing
    # this anywhere earlier would let a broken install respawn or look alive.
    Write-Step 'Committing service to automatic start'
    & (Join-Path $script:CoworkerAppRoot 'Register-CoworkerKeeperService.ps1') -Commit
    Complete-CoworkerJournal -Status 'completed'
}
catch {
    # Unwind is ownership-driven, never existence-driven: a file or service
    # merely PRESENT is not proof this attempt made it. Phase 0 refused to run
    # over an existing service or installed exe, so the flags below — set at
    # the exact moment each artifact is created — are the only ownership proof.
    # Without them, a failure before any payload write would delete a
    # deliberately preserved .env or an operator's own script.
    Write-Host 'Installation failed — unwinding only artifacts this attempt created.' -ForegroundColor Yellow
    $compensationIncomplete = $false

    # Ownership chain: -CreateOnly succeeded earlier in this attempt, so the
    # full Register ran with -OwnedByCaller and manages deletion on its own
    # failure paths. The one case reaching here with a live attempt-owned
    # service is successful registration followed by a gate failure — that
    # service must die here, or a broken install stays up looking healthy.
    if ($serviceRegistered -and (Get-Service -Name $script:CoworkerServiceName -ErrorAction SilentlyContinue)) {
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
        if ($deleteExit -ne 0 -or (Get-Service -Name $script:CoworkerServiceName -ErrorAction SilentlyContinue)) {
            Write-Host "WARNING: service $($script:CoworkerServiceName) could not be removed — delete it in services.msc before retrying." -ForegroundColor Red
            $compensationIncomplete = $true
        }
    }

    # Verified quiescence BEFORE touching files or data: 'sc delete' returning
    # success can mean *marked for deletion* while the keeper process is still
    # writing. Restoring a database under a live writer is how snapshots get
    # torn. SCM must report the service gone or stopped before anything below.
    # Positive evidence only: SilentlyContinue-swallowed SCM failures return
    # nothing, and nothing must never read as proof the writer is gone. A probe
    # that errors is indeterminate, and indeterminate means the writer may be
    # live — restoration must not proceed on that basis.
    # Positive evidence only, and a MISSING service must count as definitively
    # gone: Get-Service with -ErrorAction Stop throws for a missing service,
    # which would make the normal successful-delete path read as indeterminate
    # and skip the restore entirely. ErrorVariable separates "not found" from
    # a genuine lookup failure; only the latter is indeterminate.
    $writerQuiesced = $false
    for ($wait = 0; $wait -lt 15; $wait++) {
        $svcErr = $null
        $probe = Get-Service -Name $script:CoworkerServiceName -ErrorAction SilentlyContinue -ErrorVariable svcErr
        if ($svcErr -and @($svcErr).Count -gt 0) {
            break  # genuine lookup failure — indeterminate, never proof
        }
        if (-not $probe) { $writerQuiesced = $true; break }  # definitively gone
        if ($probe.Status -eq 'Stopped') { $writerQuiesced = $true; break }
        Start-Sleep -Milliseconds 700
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
                $live = "$(Join-Path $script:CoworkerDataRoot 'app.db')$ext"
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
        if ($fwRule -and (Test-CoworkerFirewallRuleOwned -Rule $fwRule -Port $script:CoworkerPort)) {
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

    # Incumbent-db grant: removed by EXACT ACE match, never whole-DACL replay.
    # Replaying the snapshot would also discard administrator edits made
    # between install and rollback; removing just the ACE this attempt added
    # leaves everything else alone.
    if ($script:incumbentAceAddedByAttempt) {
        try {
            $incumbentDir = Split-Path -LiteralPath $MainSqlitePath
            $svcSid = (New-Object System.Security.Principal.NTAccount($script:CoworkerServiceIdentity)).Translate([System.Security.Principal.SecurityIdentifier]).Value
            $acl = Get-Acl -LiteralPath $incumbentDir
            $readMaskU = [int][System.Security.AccessControl.FileSystemRights]::Read
            $syncBit = [int][System.Security.AccessControl.FileSystemRights]::Synchronize
            $removed = $false
            foreach ($ace in @($acl.Access)) {
                # Compare rights with Synchronize masked off: .NET adds that bit
                # to every Allow ACE it writes, so a bare-Read test never matches
                # the ACE this attempt actually created.
                $rightsNoSync = [int]$ace.FileSystemRights -band (-bnot $syncBit)
                if ($ace.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value -ne $svcSid) { continue }
                if ($ace.AccessControlType -ne 'Allow') { continue }
                if ($ace.InheritanceFlags -ne [System.Security.AccessControl.InheritanceFlags]::ObjectInherit) { continue }
                if ($ace.PropagationFlags -ne [System.Security.AccessControl.PropagationFlags]::None) { continue }
                if ($script:incumbentAcePriorMask -ne $null) {
                    # This ACE was MERGED with a pre-existing grant. Restore the
                    # operator's original mask rather than deleting the ACE,
                    # which would strip rights that predated this install.
                    $restored = New-Object System.Security.AccessControl.FileSystemAccessRule(
                        $script:CoworkerServiceIdentity, $script:incumbentAcePriorMask, 'ObjectInherit', 'None', 'Allow')
                    if ($acl.RemoveAccessRule($ace)) { [void]$acl.AddAccessRule($restored); $removed = $true }
                }
                elseif ($rightsNoSync -eq ($readMaskU -band (-bnot $syncBit))) {
                    if ($acl.RemoveAccessRule($ace)) { $removed = $true }
                }
            }
            if ($removed) {
                Set-Acl -LiteralPath $incumbentDir -AclObject $acl -ErrorAction Stop
                Write-Host '  removed the inherited read grant this attempt added.' -ForegroundColor Yellow
            }
        }
        catch {
            Write-Host "WARNING: could not remove the inherited read grant this attempt added to the incumbent DB directory — remove it manually before retrying." -ForegroundColor Red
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
    # Paths whose ORIGINAL BYTES failed to come back. Their ACL must then stay
    # restrictive: restoring a permissive descriptor over file content that is
    # still the fresh secret would expose new credentials to whoever the old
    # ACL allowed. Tracked separately from general compensation failure.
    $unsafeToRelaxAcl = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($pair in @($preservedPairs)) {
        if (-not $pair) { continue }
        try {
            Copy-Item -LiteralPath $pair.Backup -Destination $pair.Target -Force -ErrorAction Stop
            Remove-Item -LiteralPath $pair.Backup -Force -ErrorAction SilentlyContinue
        }
        catch {
            Write-Host "WARNING: could not restore $($pair.Target); the original bytes are kept at $($pair.Backup) — copy them back manually before retrying. Its ACL is left hardened on purpose." -ForegroundColor Red
            $compensationIncomplete = $true
            [void]$unsafeToRelaxAcl.Add($pair.Target)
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
    # ACL restore runs LAST and newest-first: file bytes are already back in
    # place, so restoring the original (possibly more permissive) descriptor
    # never exposes fresh secret bytes under it. Each snapshot predates the
    # mutations that followed it, so reversing unwinds nested effects.
    for ($i = @($aclSnapshots).Count - 1; $i -ge 0; $i--) {
        $snap = @($aclSnapshots)[$i]
        if (-not $snap) { continue }
        # Never relax the ACL on a file whose original bytes did not come back:
        # doing so would expose whatever it currently holds (the fresh secret).
        if ($unsafeToRelaxAcl.Contains($snap.Path)) {
            Write-Host "  kept the hardened ACL on $($snap.Path) because its original bytes are not yet restored — restore them first, then set the ACL from: $($snap.Sddl)" -ForegroundColor Yellow
            $compensationIncomplete = $true
            continue
        }
        try {
            if (Test-Path -LiteralPath $snap.Path) {
                $acl = Get-Acl -LiteralPath $snap.Path
                $acl.SetSecurityDescriptorSddlForm($snap.Sddl)
                Set-Acl -LiteralPath $snap.Path -AclObject $acl -ErrorAction Stop
            }
        }
        catch {
            Write-Host "WARNING: could not restore the original ACL on $($snap.Path) — it now carries this attempt's hardening. Restore it manually from: $($snap.Sddl)" -ForegroundColor Red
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
