# Shared constants and helpers for the coworker Keeper Windows deployment.
# Dot-sourced by every script in this folder; never run standalone.

$script:CpaInstallRoot = 'C:\Program Files\CLIProxyAPI'
$script:CoworkerAppRootLeaf = 'cpa-usage-keeper-coworker'
$script:CoworkerDefaultAppRoot = "$($script:CpaInstallRoot)\$($script:CoworkerAppRootLeaf)"
$script:CoworkerAppRoot = $script:CoworkerDefaultAppRoot
$script:CoworkerDefaultIncumbentAppRoot = "$($script:CpaInstallRoot)\cpa-usage-keeper"
$script:IncumbentAppRoot = $script:CoworkerDefaultIncumbentAppRoot
$script:CoworkerDefaultConfigRoot = ''
$coworkerUserProfileFolder = [Environment]::GetFolderPath('UserProfile')
if ($coworkerUserProfileFolder) {
    $script:CoworkerDefaultConfigRoot = Join-Path $coworkerUserProfileFolder '.cpa-usage-keeper-coworker'
}
$script:CoworkerConfigRoot = $script:CoworkerDefaultConfigRoot
$script:IncumbentWorkDir = ''
$script:CoworkerMainSqlitePath = ''
$script:CoworkerLocationsFromRecord = $false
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

function ConvertTo-CoworkerJournalFieldLine {
    param([Parameter(Mandatory)] [string] $Key, $Value)
    if ($Key -notmatch '^[A-Za-z0-9_.-]+$') {
        throw "Journal field key '$Key' is invalid."
    }
    $text = if ($null -eq $Value) { '' } else { [Convert]::ToString($Value, [System.Globalization.CultureInfo]::InvariantCulture) }
    if ($text -match "[`r`n]") {
        throw "Journal field '$Key' value must be a single line."
    }
    return "$Key=$text"
}

function Start-CoworkerJournal {
    param(
        [string] $Operation = 'install',
        [System.Collections.IDictionary] $Fields
    )
    if ($Operation -match "[`r`n]") { throw 'Journal operation must be a single line.' }
    $path = Get-CoworkerJournalPath
    $lines = @(
        "operation=$Operation"
        "started=$(Get-Date -Format 'o')"
        "host=$env:COMPUTERNAME"
        "pid=$PID"
        'status=in-progress'
    )
    if ($Fields) {
        foreach ($key in $Fields.Keys) {
            $lines += ConvertTo-CoworkerJournalFieldLine -Key ([string]$key) -Value $Fields[$key]
        }
    }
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

# Validates new journal lines against the journal already on disk. A record is never
# silently dropped: a missing journal, a closed journal, a status key written by hand,
# a malformed key or a repeated phase marker all fail before anything is written.
# Validates the ordered history of a journal, record by record. A resume-attempt
# number runs 1..N with no gaps. A phase marker may recur only in a later resume
# attempt (an explicit retry), never twice within one attempt. Nothing may follow a
# terminal status. Keys and phase names are plain tokens. Tampered or reordered
# history is refused, never interpreted.
function Test-CoworkerJournalSequence {
    param([AllowEmptyCollection()] [string[]] $Lines = @())
    $attempt = 0
    $phasesThisAttempt = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $terminal = $false
    foreach ($line in $Lines) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        if ($terminal) { throw "Journal has a record after its terminal status: '$line'." }
        if ($line -notmatch '^([A-Za-z0-9_.-]+)=(.*)$') { throw "Journal line '$line' is malformed." }
        $key = $Matches[1]
        $value = $Matches[2]
        if ($key -ceq 'resume-attempt') {
            if ($value -cne [string]($attempt + 1)) {
                throw "Journal resume-attempt '$value' is out of sequence; expected $($attempt + 1)."
            }
            $attempt++
            $phasesThisAttempt.Clear()
        }
        elseif ($key -ceq 'phase') {
            if ($value -notmatch '^[a-z][a-z0-9-]*$') { throw "Journal phase '$value' is malformed." }
            if (-not $phasesThisAttempt.Add($value)) {
                throw "Journal phase '$value' repeats within resume attempt $attempt; a repeated marker is ambiguous."
            }
        }
        elseif ($key -ceq 'status') {
            if ($value -notmatch '^[a-z][a-z-]*$') { throw "Journal status '$value' is malformed." }
            if ($value -cne 'in-progress') { $terminal = $true }
        }
    }
}

# The next resume attempt number is one past the attempts already recorded.
function Get-CoworkerNextResumeAttempt {
    param([AllowEmptyCollection()] [string[]] $Entries = @())
    $count = @($Entries | Where-Object { $_ -cmatch '^resume-attempt=' }).Count
    return ($count + 1)
}

# Validates new journal lines against the journal already on disk. A record is never
# silently dropped: a missing journal, a closed journal, a hand-written status, a
# malformed key or an out-of-sequence marker all fail before anything is written.
function Assert-CoworkerJournalAppend {
    param([Parameter(Mandatory)] [string] $Path, [Parameter(Mandatory)] [string[]] $Lines)
    $existing = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
    $existingLines = @($existing -split "`r?`n" | Where-Object { $_.Trim() -ne '' })
    foreach ($line in $Lines) {
        if ($line -notmatch '^([A-Za-z0-9_.-]+)=') {
            throw "Journal line '$line' is malformed: expected key=value with a plain key."
        }
        if ($Matches[1] -ceq 'status') {
            throw "Journal status is written only by Complete-CoworkerJournal; refusing to append 'status='."
        }
    }
    try {
        Test-CoworkerJournalSequence -Lines @($existingLines + $Lines)
    }
    catch {
        throw "Refusing to append to ${Path}: $($_.Exception.Message)"
    }
}

function Add-CoworkerJournalEntry {
    param(
        [string] $Entry,
        [System.Collections.IDictionary] $Fields
    )
    $path = Get-CoworkerJournalPath
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        throw "Operation journal $path is missing; refusing to record a change without its recovery record."
    }
    $lines = @()
    if ($PSBoundParameters.ContainsKey('Entry')) {
        if ($Entry -match "[`r`n]") { throw 'Journal entry must be a single line.' }
        $lines += $Entry
    }
    if ($Fields) {
        foreach ($key in $Fields.Keys) {
            $lines += ConvertTo-CoworkerJournalFieldLine -Key ([string]$key) -Value $Fields[$key]
        }
    }
    if ($lines.Count -eq 0) { return }
    Assert-CoworkerJournalAppend -Path $path -Lines $lines
    # Append and FLUSH TO DISK: AppendAllText leaves the bytes in the OS cache,
    # so a power loss could leave the journal header but not the recovery data
    # it promises. A crash-safe record must reach the platter before the next
    # destructive mutation runs.
    $bytes = [System.Text.UTF8Encoding]::new($false).GetBytes(($lines -join "`n") + "`n")
    $fs = [IO.File]::Open($path, [IO.FileMode]::Append, [IO.FileAccess]::Write, [IO.FileShare]::Read)
    try {
        $fs.Write($bytes, 0, $bytes.Length)
        $fs.Flush($true)
    }
    finally { $fs.Close() }
}

function Get-CoworkerJournal {
    param([string] $Path)
    if (-not $Path) { $Path = Get-CoworkerJournalPath }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    try {
        $text = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
    }
    catch {
        throw "Journal $Path could not be read: $($_.Exception.Message)"
    }
    if ([string]::IsNullOrWhiteSpace($text)) {
        throw "Journal $Path is empty or malformed."
    }
    $fields = [ordered]@{}
    $entries = [System.Collections.Generic.List[string]]::new()
    $lineNo = 0
    foreach ($raw in ($text -split "`r?`n")) {
        $lineNo++
        if ($raw.Trim() -eq '') { continue }
        $entries.Add($raw)
        $eq = $raw.IndexOf('=')
        if ($eq -le 0) {
            throw "Journal $Path is malformed at line ${lineNo}: expected key=value."
        }
        $key = $raw.Substring(0, $eq)
        $value = $raw.Substring($eq + 1)
        if ($key -notmatch '^[A-Za-z0-9_.-]+$') {
            throw "Journal $Path is malformed at line ${lineNo}: invalid field key."
        }
        $fields[$key] = $value
    }
    try {
        Test-CoworkerJournalSequence -Lines @($entries)
    }
    catch {
        throw "Journal $Path is tampered or out of order: $($_.Exception.Message)"
    }
    if (-not $fields.Contains('operation') -or [string]::IsNullOrWhiteSpace([string]$fields['operation'])) {
        throw "Journal $Path is missing an operation record."
    }
    if (-not $fields.Contains('status') -or [string]::IsNullOrWhiteSpace([string]$fields['status'])) {
        throw "Journal $Path is missing a status record."
    }
    return [pscustomobject]@{
        Path      = $Path
        Operation = [string]$fields['operation']
        Status    = [string]$fields['status']
        Fields    = $fields
        Entries   = @($entries)
        HasJournal = $true
    }
}

# Operation-aware recovery guidance for a surviving journal. Upgrade and
# rollback journals carry a machine-readable plan that Rollback replays; an
# install journal records claimed artifacts that only an operator can resolve.
function Get-CoworkerJournalGuidance {
    param([Parameter(Mandatory)] $Journal)
    switch ($Journal.Operation) {
        { $_ -in @('upgrade', 'rollback') } {
            return "Run Rollback-CoworkerKeeper.ps1 -RecoverInterrupted to finish the interrupted $($Journal.Operation); it consumes and clears the journal."
        }
        'install' {
            return 'Resolve every entry it lists (restore preserved files, remove leftover service/firewall entries, revert recorded ACL changes), then delete the journal.'
        }
        default {
            return "Unknown operation '$($Journal.Operation)': inspect every entry it lists and resolve them manually before deleting the journal."
        }
    }
}

function Assert-NoCoworkerJournal {
    param([string[]] $AllowedOperations)
    $journal = Get-CoworkerJournal
    if (-not $journal) { return $null }
    if ($AllowedOperations -and ($AllowedOperations -contains $journal.Operation)) {
        return $journal
    }
    $operation = if ($journal.Operation) { $journal.Operation } else { 'operation' }
    throw "Incomplete previous $operation detected: $($journal.Path). $(Get-CoworkerJournalGuidance -Journal $journal)"
}

function Complete-CoworkerJournal {
    param([string] $Status = 'completed')
    $path = Get-CoworkerJournalPath
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return }
    $bytes = [System.Text.UTF8Encoding]::new($false).GetBytes("status=$Status`n")
    $fs = [IO.File]::Open($path, [IO.FileMode]::Append, [IO.FileAccess]::Write, [IO.FileShare]::Read)
    try {
        $fs.Write($bytes, 0, $bytes.Length)
        $fs.Flush($true)
    }
    finally { $fs.Close() }
    Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
    # A surviving journal is the crash record — deleting it is only "complete"
    # when it verifiably no longer exists. A silent failure here would leave
    # status=completed behind and falsely accuse every later install.
    if (Test-Path -LiteralPath $path -PathType Leaf) {
        throw "Journal $path could not be removed — delete it manually before the next operation; a leftover status=completed journal blocks retries."
    }
}

# Recovery failure hold. An open journal means the generation is unverified, so the
# service is held: startup disabled first (so a reboot cannot start it), then stopped,
# then both verified. The original start mode and prior state stay in the journal, and
# the journal is never rewritten beyond a hold record. Every failure is reported as
# hold-failed; nothing is swallowed.
function New-CoworkerHoldOps {
    # These blocks run after this function has returned, so they read script scope, never a local here.
    # GetNewClosure is no answer: a closure sees neither the script's functions nor its $script: values.
    return @{
        SetStartMode    = { Set-CoworkerServiceStartMode -ScStartMode 'disabled' }
        StopService     = { Stop-Service -Name $script:CoworkerServiceName -Force -ErrorAction Stop }
        GetServiceState = {
            $svc = Get-CimInstance -ClassName Win32_Service -Filter "Name='$($script:CoworkerServiceName)'" -ErrorAction Stop
            if (-not $svc) { throw "Service $($script:CoworkerServiceName) configuration is unreadable." }
            [pscustomobject]@{ StartMode = [string]$svc.StartMode; State = [string]$svc.State }
        }
    }
}

function Invoke-CoworkerRecoveryHold {
    param([hashtable] $Ops = $null)
    if ($null -eq $Ops) { $Ops = New-CoworkerHoldOps }
    $path = Get-CoworkerJournalPath
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return 'not-required' }
    try {
        $journal = Get-CoworkerJournal -Path $path
        if ([string]$journal.Fields['status'] -cne 'in-progress') { return 'not-required' }
    }
    catch {
        # An unreadable or tampered journal is still an open recovery record: hold.
    }
    $problems = [System.Collections.Generic.List[string]]::new()
    try { & $Ops.SetStartMode 'disabled' }
    catch { $problems.Add("startup type could not be disabled ($($_.Exception.Message))") }
    try { & $Ops.StopService }
    catch { $problems.Add("stop failed ($($_.Exception.Message))") }
    try {
        $observed = & $Ops.GetServiceState
        if ([string]$observed.State -cne 'Stopped') { $problems.Add("service reads '$($observed.State)', not Stopped") }
        if ([string]$observed.StartMode -cne 'Disabled') { $problems.Add("startup reads '$($observed.StartMode)', not Disabled") }
    }
    catch { $problems.Add("state could not be read ($($_.Exception.Message))") }
    $verdict = if ($problems.Count -eq 0) { 'held' } else { 'hold-failed' }
    $record = if ($verdict -eq 'held') { 'hold=verified-disabled-stopped' } else { 'hold=unverified' }
    try { Add-CoworkerJournalEntry -Entry $record }
    catch { Write-Host "WARNING: could not record the hold in the journal ($($_.Exception.Message))." -ForegroundColor Red }
    if ($verdict -eq 'held') {
        Write-Host 'Recovery did not complete. The service is verified stopped and disabled; the journal and recovery point are kept for -RecoverInterrupted.' -ForegroundColor Red
    }
    else {
        Write-Host "WARNING: the hold is NOT verified: $($problems -join '; '). Stop and disable the service manually before anything else." -ForegroundColor Red
    }
    return $verdict
}

# Refuses an operation on a service an operator stopped or disabled on purpose.
# Journal-directed recovery is a separate lane and does not use this check.
function Assert-CoworkerServiceAvailableForOperation {
    param(
        [Parameter(Mandatory)] [string] $StartMode,
        [Parameter(Mandatory)] [string] $State,
        [Parameter(Mandatory)] [string] $Operation
    )
    if ($StartMode -ceq 'Disabled') {
        throw "Service is Disabled, which was left deliberately. Enable it yourself before $Operation; no change was made."
    }
    if ($State -ceq 'Stopped') {
        throw "Service is intentionally stopped. $Operation refuses a stopped service: restore normal operation first; no change was made."
    }
}

# Proves deployment roots are safe BEFORE any mutation: destinations are rooted, physically disjoint from
# each other and from the incumbent roots, and logs and backups sit inside the config root. Links are
# warned about by the location risks, not refused here.
function Assert-CoworkerDeploymentPathsSafe {
    param(
        [Parameter(Mandatory)] [string] $AppRoot,
        [Parameter(Mandatory)] [string] $ConfigRoot,
        [Parameter(Mandatory)] [string] $IncumbentAppRoot,
        # Empty is allowed: an unknown WORK_DIR still leaves the Main database folder to protect (ExtraIncumbentRoots).
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $IncumbentWorkDir,
        [AllowEmptyCollection()] [string[]] $ExtraIncumbentRoots = @()
    )
    $destinations = [ordered]@{
        AppRoot    = $AppRoot
        ConfigRoot = $ConfigRoot
        Versions   = (Join-Path $AppRoot 'versions')
        Logs       = (Join-Path $ConfigRoot 'logs')
        Backups    = (Join-Path $ConfigRoot 'backups')
    }
    foreach ($name in $destinations.Keys) {
        $path = [string]$destinations[$name]
        if (-not [IO.Path]::IsPathRooted($path)) { throw "$name path '$path' is not absolute." }
    }
    if (-not (Test-CoworkerLocationsDisjoint $AppRoot $ConfigRoot)) {
        throw "AppRoot '$AppRoot' and ConfigRoot '$ConfigRoot' overlap."
    }
    if (-not (Test-CoworkerPathWithin $destinations.Logs $ConfigRoot) -or -not (Test-CoworkerPathWithin $destinations.Backups $ConfigRoot)) {
        throw 'logs and backups must be inside the config root.'
    }
    $incumbentRoots = @($IncumbentAppRoot, $IncumbentWorkDir) + @($ExtraIncumbentRoots | Where-Object { $_ })
    foreach ($incumbent in $incumbentRoots) {
        if ([string]::IsNullOrWhiteSpace([string]$incumbent)) { continue }
        foreach ($candidate in @($AppRoot, $ConfigRoot, $destinations.Logs, $destinations.Backups)) {
            if (-not (Test-CoworkerLocationsDisjoint $candidate ([string]$incumbent))) {
                throw "'$candidate' overlaps incumbent root '$incumbent'."
            }
        }
    }
}

# Refuses any existing payload destination that is a symbolic link or junction,
# including a dangling direct file link. Get-Item sees the link itself where
# Test-Path would report it absent, so a redirect cannot hide from the check.
# A folder link is not refused here: writes through it land at its target, which
# the overlap checks compare physically.
function Assert-CoworkerPayloadTargetsSafe {
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]] $Targets
    )
    foreach ($target in $Targets) {
        $existing = Get-Item -LiteralPath $target -Force -ErrorAction SilentlyContinue
        if ($null -eq $existing) { continue }
        if ($existing.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw "Payload destination $target is a symbolic link or junction. Refusing to write through a redirect; no change was made."
        }
    }
}

# Refuses a copy that would exhaust its volume. Required bytes are the caller's
# budget for every copy it makes on that volume at once.
function Assert-CoworkerVolumeBudget {
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [long] $RequiredBytes,
        [long] $AvailableBytes = -1
    )
    if ($AvailableBytes -lt 0) {
        $measured = Get-CoworkerAvailableFreeBytes -Path $Path
        if ($null -eq $measured) { throw "Could not determine free space for $Path. Refusing to copy." }
        $AvailableBytes = [long]$measured
    }
    if ($AvailableBytes -lt $RequiredBytes) {
        throw "Free space on the volume of $Path is $AvailableBytes bytes, below the $RequiredBytes bytes required for this copy. No copy was made."
    }
}

# Machine-wide mutation lock. The outermost operation acquires it; nested calls in the
# same process only increase the depth. The OS releases it when the owning process
# exits, and the journal check that follows acquisition decides whether an abandoned
# operation needs recovery.
$script:CoworkerOperationLockName = 'Global\CPAUsageKeeperCoworkerDeployment'

# Only Administrators and SYSTEM may hold or observe the lock. A lock object that
# already exists with any other access is treated as hostile, not reused.
$script:CoworkerOperationLockAllowedSids = @('S-1-5-32-544', 'S-1-5-18')

function New-CoworkerOperationLockSecurity {
    $security = [System.Security.AccessControl.MutexSecurity]::new()
    $security.SetAccessRuleProtection($true, $false)
    foreach ($sid in $script:CoworkerOperationLockAllowedSids) {
        $rule = [System.Security.AccessControl.MutexAccessRule]::new(
            [System.Security.Principal.SecurityIdentifier]::new($sid),
            [System.Security.AccessControl.MutexRights]::FullControl,
            [System.Security.AccessControl.AccessControlType]::Allow)
        $security.AddAccessRule($rule)
    }
    return $security
}

# Pure check of a lock object's access rules as (Sid, Type) pairs. Every rule must be
# an Allow for an allowed SID, and Administrators must be present.
function Test-CoworkerOperationLockAclShape {
    param([AllowEmptyCollection()] [object[]] $Rules = @())
    $allowed = $script:CoworkerOperationLockAllowedSids
    $sawAdministrators = $false
    foreach ($rule in @($Rules)) {
        if ([string]$rule.Type -cne 'Allow') {
            return [pscustomobject]@{ Ok = $false; Reason = "lock grants a non-Allow rule to $($rule.Sid)" }
        }
        if ($allowed -cnotcontains [string]$rule.Sid) {
            return [pscustomobject]@{ Ok = $false; Reason = "lock is accessible to unexpected principal $($rule.Sid)" }
        }
        if ([string]$rule.Sid -ceq 'S-1-5-32-544') { $sawAdministrators = $true }
    }
    if (-not $sawAdministrators) {
        return [pscustomobject]@{ Ok = $false; Reason = 'lock has no Administrators rule' }
    }
    return [pscustomobject]@{ Ok = $true; Reason = '' }
}

# Acquires the machine-wide lock. Same-process nested calls share one ownership by
# depth; the outermost owner must pair this with Exit-CoworkerOperationLock.
function Enter-CoworkerOperationLock {
    param([string] $Name = $script:CoworkerOperationLockName)
    if ($null -ne $global:CoworkerOperationLock) {
        if ($global:CoworkerOperationLock.Name -cne $Name) {
            throw "Operation lock is already held as '$($global:CoworkerOperationLock.Name)'; refusing a second lock '$Name' in the same process."
        }
        $global:CoworkerOperationLock.Depth++
        return
    }
    $created = $false
    if ($IsWindows) {
        # MutexAcl.Create is the supported constructor that accepts a MutexSecurity.
        $mutex = [System.Threading.MutexAcl]::Create($false, $Name, [ref]$created, (New-CoworkerOperationLockSecurity))
    }
    else {
        $mutex = [System.Threading.Mutex]::new($false, $Name, [ref]$created)
    }
    if (-not $created -and $IsWindows) {
        $existingSecurity = [System.Threading.ThreadingAclExtensions]::GetAccessControl($mutex)
        $rules = @($existingSecurity.GetAccessRules($true, $false, [System.Security.Principal.SecurityIdentifier]) |
            ForEach-Object { [pscustomobject]@{ Sid = [string]$_.IdentityReference.Value; Type = [string]$_.AccessControlType } })
        $shape = Test-CoworkerOperationLockAclShape -Rules $rules
        if (-not $shape.Ok) {
            $mutex.Dispose()
            throw "A pre-existing deployment lock ($Name) is unsafe: $($shape.Reason). Refusing to proceed; remove the unexpected object before retrying. No change was made."
        }
    }
    $acquired = $false
    try {
        $acquired = $mutex.WaitOne(0)
    }
    catch [System.Threading.AbandonedMutexException] {
        # The previous owner exited without releasing. Ownership now belongs to us;
        # the caller's journal check decides whether that operation needs recovery.
        $acquired = $true
    }
    catch {
        $mutex.Dispose()
        throw
    }
    if (-not $acquired) {
        $mutex.Dispose()
        throw "Another Coworker Keeper deployment operation holds the machine-wide lock ($Name). Wait for it to finish, then retry. No change was made."
    }
    $global:CoworkerOperationLock = [pscustomobject]@{ Name = $Name; Mutex = $mutex; Depth = 1 }
}

function Exit-CoworkerOperationLock {
    $lock = $global:CoworkerOperationLock
    if ($null -eq $lock) { return }
    $lock.Depth--
    if ($lock.Depth -gt 0) { return }
    $global:CoworkerOperationLock = $null
    $lock.Mutex.ReleaseMutex()
    $lock.Mutex.Dispose()
}

# Pinned upstream artifacts. Hashes are verified at every install/upgrade;
# a mismatch stops the deployment before anything is replaced.
# Release CI parses the KeeperVersion, WinSWVersion, WinSWFileName and
# WinSWSha256 lines below (release-policy.yml, release-binaries.yml): keep each as
# a single `$script:Name = 'value'` line.
$script:KeeperVersion = 'v2.2.3-coworker-beta14'
$script:KeeperAssetName = "cpa-usage-keeper_$($script:KeeperVersion)_windows_amd64.zip"
$script:KeeperReleaseDownloadBase = "https://github.com/SSgumS/cpa-usage-keeper/releases/download/$($script:KeeperVersion)"
# Credit Manager is an independently released CPA plugin: Keeper pins no plugin
# version. Only the trusted release repository is fixed here; the operator
# supplies a release tag to Update-CreditManagerDll.ps1 when a DLL must be
# downloaded (see Resolve-CreditManagerRelease).
$script:CreditManagerReleaseRepoBase = 'https://github.com/SSgumS/credit-manager/releases/download'
$script:CreditManagerReleaseListUrl = 'https://api.github.com/repos/SSgumS/credit-manager/releases?per_page=100'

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
    if ($status -isnot [string] -or $status -cnotin @('priced', 'disabled', 'denied', 'allowed_zero', 'default_priced', 'unpriced')) {
        return & $fail 'Pricing item has an unknown status.'
    }
    $names = @($item.PSObject.Properties.Name)
    $hasPrice = 'price' -cin $names -and $null -ne $item.price
    if ($status -cin @('disabled', 'denied', 'unpriced')) {
        # Unpriced is a served model with no rate card: it must be allowed. Disabled
        # and denied are refused models: they must not be allowed.
        if ($status -ceq 'unpriced' -and -not $item.allowed) { return & $fail "Pricing status 'unpriced' must be allowed." }
        if ($status -cin @('disabled', 'denied') -and $item.allowed) { return & $fail "Pricing status '$status' must not be allowed." }
        if ($hasPrice) { return & $fail "Pricing status '$status' must not carry a price." }
        if ('tiers' -cin $names -and $null -ne $item.tiers) { return & $fail "Pricing status '$status' must not carry tiers." }
        if ($status -ceq 'denied') {
            $warnings.Add("Model $Model is denied in Credit Manager pricing; requests may be refused, so no usage is guaranteed to be recorded.")
        }
        else {
            $warnings.Add("Model $Model is $status in Credit Manager pricing; the probe is valid but usage will be recorded as unknown cost.")
        }
        return [pscustomobject]@{ Ok = $true; Failure = $null; Warnings = @($warnings) }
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

# Asks the running CPA which plugins it loaded. v8 first (it also reports the loaded artifact hash),
# then v0 for older builds. Failures are sanitized: a server can reflect the bearer token into its
# reason phrase.
function Invoke-CpaPluginListRequest {
    param(
        [Parameter(Mandatory)] [string] $BaseUrl,
        [Parameter(Mandatory)] [string] $BearerToken,
        [string] $PluginId = 'credit-manager',
        [int] $TimeoutSec = 10
    )
    $headers = @{}
    try {
        $headers.Authorization = 'Bearer ' + $BearerToken
        $response = $null
        foreach ($route in @('/v8/management/plugins', '/v0/management/plugins')) {
            try {
                $response = Invoke-WebRequest -Uri ($BaseUrl.TrimEnd('/') + $route) -Headers $headers -UseBasicParsing `
                    -TimeoutSec $TimeoutSec -MaximumRedirection 0
                break
            }
            catch {
                $httpResponse = $_.Exception.Response
                if ($httpResponse -and [int] $httpResponse.StatusCode -eq 404) { continue }
                if ($httpResponse -and [int] $httpResponse.StatusCode -in @(401, 403)) { throw "HTTP $([int] $httpResponse.StatusCode): CPA rejected the management key." }
                throw 'Could not read the plugin list from CPA. Check that CPA is running and the management key is right.'
            }
        }
    }
    finally {
        $headers.Clear()
    }
    if ($null -eq $response) { throw 'CPA does not serve a plugin list.' }
    $content = ConvertFrom-CoworkerWebContent -Content $response.Content -Label 'plugin list'
    try { $document = ConvertFrom-Json -InputObject $content -ErrorAction Stop }
    catch { throw 'CPA returned an invalid plugin list.' }
    $entry = @($document.plugins) | Where-Object { $null -ne $_ -and [string]$_.id -ceq $PluginId } | Select-Object -First 1
    return [pscustomobject]@{
        PluginsDir = [string]$document.plugins_dir
        Path       = $(if ($entry) { [string]$entry.path } else { '' })
        Sha256     = $(if ($entry -and $entry.artifact_sha256) { ([string]$entry.artifact_sha256).ToLowerInvariant() } else { '' })
    }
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
    $content = ConvertFrom-CoworkerWebContent -Content $response.Content -Label 'pricing/effective'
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
# LAN can reach the service (the rule is Domain and Private only, so public
# networks stay closed). Tighten to a single subnet like '192.168.1.0/24' if
# the LAN should not see it. A guided install stores a comma-separated list of
# IPv4 hosts, CIDRs or a-b ranges here (canonical form, see
# ConvertTo-CoworkerNetworkScope). Always a single string: the firewall cmdlets
# receive it split into tokens by Get-CoworkerScopeTokens.
$script:CoworkerAllowedRemoteAddress = 'Any'

# Profiles the coworker inbound rule is written for. Public is never written.
$script:CoworkerFirewallProfiles = @('Domain', 'Private')

# Validates the declared scope once at dot-source time: everything downstream
# (rule creation, matching, probing) assumes a single non-empty string, and a
# malformed one must fail HERE — before any mutation — not inside the firewall
# probe where it would silently read as uncovered or uncoverable.
if ($script:CoworkerAllowedRemoteAddress -isnot [string] -or [string]::IsNullOrWhiteSpace($script:CoworkerAllowedRemoteAddress)) {
    throw 'CoworkerAllowedRemoteAddress must be a single non-empty string — either ''Any'' or a comma-separated list of IPv4 hosts, CIDR blocks or a-b ranges like ''192.168.1.0/24,192.168.22.0/24''.'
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

# Invoke-WebRequest returns .Content as byte[] for non-text content types
# (GitHub serves release assets as application/octet-stream), so every text
# fetch decodes through here instead of casting.
function ConvertFrom-CoworkerWebContent {
    param(
        [AllowNull()] $Content,
        [string] $Label = 'The response'
    )
    if ($Content -is [byte[]]) {
        $text = [Text.Encoding]::UTF8.GetString($Content)
        return $text.TrimStart([char]0xFEFF)
    }
    if ($Content -is [string]) { return $Content }
    throw "$Label returned no text content"
}

function Read-CoworkerWebText {
    param(
        [Parameter(Mandatory)] [string] $Uri,
        [Parameter(Mandatory)] [string] $Label
    )
    $response = Invoke-WebRequest -Uri $Uri -UseBasicParsing
    return ConvertFrom-CoworkerWebContent -Content $response.Content -Label $Label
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
        $checksumsText = Read-CoworkerWebText -Uri "$($script:KeeperReleaseDownloadBase)/checksums.txt" -Label 'checksums.txt'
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

# Derives the incumbent health port from its parsed APP_PORT with the same rules
# Install's preflight applies (case-insensitive key, integer port), and refuses
# anything that would probe the coworker's own port or a non-port value.
function Get-CoworkerIncumbentAppPort {
    param(
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Entries,
        [int] $CoworkerPort = $script:CoworkerPort
    )
    $raw = ''
    foreach ($key in $Entries.Keys) {
        if ([string]::Equals([string]$key, 'APP_PORT', [System.StringComparison]::OrdinalIgnoreCase)) { $raw = [string]$Entries[$key] }
    }
    $port = 0
    $text = $raw.Trim()
    if (-not $text -or -not [int]::TryParse($text, [ref]$port) -or $port -lt 1 -or $port -gt 65535) {
        throw 'Incumbent APP_PORT is missing or not a valid TCP port — cannot locate the incumbent health endpoint.'
    }
    if ($port -eq $CoworkerPort) {
        throw "Incumbent APP_PORT $port equals the coworker port — the incumbent health probe would test the coworker instead."
    }
    return $port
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

# Pure planning for one additive directory grant. The caller passes the live
# explicit ACEs of the service SID (as Get-CoworkerSidAclState reports them) and
# receives either Covered (no mutation) or the exact expected post-state. A
# same-shape explicit ACE is widened in place by .NET, so it is a 'merged' grant
# whose prior mask is recorded for undo; otherwise the grant is 'added'.
function New-CoworkerDirectoryGrantPlan {
    param(
        [AllowEmptyCollection()] [object[]] $BeforeAces = @(),
        [Parameter(Mandatory)] [ValidateSet('Modify', 'ReadAndExecute', 'Read')] [string] $Rights,
        [Parameter(Mandatory)] [System.Security.AccessControl.InheritanceFlags] $Inheritance,
        [System.Security.AccessControl.PropagationFlags] $Propagation = 'None'
    )
    $syncBit = [int][System.Security.AccessControl.FileSystemRights]::Synchronize
    $wantNoSync = [int][System.Security.AccessControl.FileSystemRights]::$Rights -band (-bnot $syncBit)
    $inheritValue = [int]$Inheritance
    $propagationValue = [int]$Propagation
    $before = @($BeforeAces)

    # InheritanceFlags say where an ACE applies; PropagationFlags say whether it
    # applies HERE. An InheritOnly-propagated ACE grants nothing on this object.
    foreach ($rec in $before) {
        if (($rec.Rights -band $wantNoSync) -eq $wantNoSync -and
            ($rec.Inheritance -band $inheritValue) -eq $inheritValue -and
            $rec.Propagation -eq $propagationValue) {
            return [pscustomobject]@{ Covered = $true; Kind = $null; PriorRights = $null; ExpectedRights = $null; ExpectedAces = @() }
        }
    }
    $sameShape = @($before | Where-Object { $_.Inheritance -eq $inheritValue -and $_.Propagation -eq $propagationValue })
    if ($sameShape.Count -gt 1) {
        throw "Ambiguous: $($sameShape.Count) same-shape explicit ACEs exist for the service identity — refusing to grant over them."
    }
    $priorRights = if ($sameShape.Count -eq 1) { [int]$sameShape[0].Rights } else { $null }
    $expectedRights = if ($null -ne $priorRights) { $priorRights -bor $wantNoSync } else { $wantNoSync }
    $kept = @($before | Where-Object { -not ($_.Inheritance -eq $inheritValue -and $_.Propagation -eq $propagationValue) })
    $expectedAces = @($kept + [pscustomobject]@{ Rights = $expectedRights; Inheritance = $inheritValue; Propagation = $propagationValue } |
        Sort-Object Rights, Inheritance, Propagation)
    return [pscustomobject]@{
        Covered       = $false
        Kind          = if ($null -ne $priorRights) { 'merged' } else { 'added' }
        PriorRights   = $priorRights
        ExpectedRights = $expectedRights
        ExpectedAces  = $expectedAces
    }
}

# Adds one additive inheritable grant for the service identity on a directory.
# Ordering is the crash contract: the ledger entry and snapshot are recorded
# before the DACL changes, the post-state is verified against the plan, and a
# mismatch throws so the unwind reconciles it. Covered grants are a no-op.
function Grant-CoworkerDirectoryAccess {
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [ValidateSet('Modify', 'ReadAndExecute', 'Read')] [string] $Rights,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.Generic.List[object]] $AclSnapshots,
        [System.Security.AccessControl.InheritanceFlags] $Inheritance = 'ContainerInherit,ObjectInherit',
        [System.Security.AccessControl.PropagationFlags] $Propagation = 'None'
    )
    # Set-Acl through a junction changes the link's own security descriptor, not its target, so
    # the grant, its ledger entry and its snapshot all name the real folder.
    $Path = Get-CoworkerPhysicalPath -Path $Path
    $sid = (New-Object System.Security.Principal.NTAccount($script:CoworkerServiceIdentity)).Translate([System.Security.Principal.SecurityIdentifier]).Value
    $before = Get-CoworkerSidAclState -Path $Path -Sid $sid
    $plan = New-CoworkerDirectoryGrantPlan -BeforeAces $before -Rights $Rights -Inheritance $Inheritance -Propagation $Propagation
    if ($plan.Covered) {
        Write-Host "  suitable grant for the service identity already present on $Path — no-op" -ForegroundColor DarkYellow
        return
    }
    if ($plan.Kind -eq 'merged') {
        Write-Host "  an existing explicit grant on $Path will be widened — the prior mask is recorded for undo" -ForegroundColor DarkYellow
    }

    # Intent before mutation. An entry whose Set-Acl never landed decides as
    # NoOp against the untouched DACL, so the record is harmless if it dangles.
    $ledgerEntryId = [guid]::NewGuid().ToString('N')
    $ledgerEntry = [pscustomobject][ordered]@{
        Id          = $ledgerEntryId
        Kind        = $plan.Kind
        Path        = $Path
        Sid         = $sid
        ServiceName = $script:CoworkerServiceIdentity
        Rights      = [int]$plan.ExpectedRights
        Inheritance = [int]$Inheritance
        Propagation = [int]$Propagation
        PriorRights = $plan.PriorRights
        RecordedAt  = (Get-Date -Format 'o')
    }
    $ledger = Read-CoworkerAclLedger
    Write-CoworkerAclLedger -Entries (@($ledger.Entries) + @($ledgerEntry))
    $AclSnapshots.Add([pscustomobject]@{
        Path          = $Path
        GrantSid      = $sid
        BeforeAces    = $before
        AfterAces     = $plan.ExpectedAces
        Rights        = $Rights
        LedgerEntryId = $ledgerEntryId
    })
    Add-CoworkerJournalEntry "acl-ledger-intent=$ledgerEntryId|grant-added=$Path|rights=$Rights"

    $acl = Get-Acl -LiteralPath $Path
    $rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
        $script:CoworkerServiceIdentity, $Rights, $Inheritance, $Propagation, 'Allow')
    $acl.AddAccessRule($rule)
    Set-Acl -LiteralPath $Path -AclObject $acl -ErrorAction Stop

    $after = Get-CoworkerSidAclState -Path $Path -Sid $sid
    if (-not (Test-CoworkerAclStateEqual -A $after -B $plan.ExpectedAces)) {
        throw "Directory grant on $Path did not verify: the live DACL for $($script:CoworkerServiceIdentity) differs from the recorded post-state. The unwind will reconcile it against the ledger."
    }
}

# True when the SID holds an effective Allow with the full Read mask on the
# object, explicit or inherited. Used to verify inheritance instead of assuming it.
function Test-CoworkerFileReadGranted {
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [string] $Sid
    )
    $readMask = [int][System.Security.AccessControl.FileSystemRights]::Read
    $acl = Get-Acl -LiteralPath $Path
    foreach ($ace in @($acl.Access)) {
        if ($ace.AccessControlType -ne 'Allow') { continue }
        try {
            $aceSid = $ace.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value
        }
        catch { continue }
        if ($aceSid -ne $Sid) { continue }
        if (([int]$ace.FileSystemRights -band $readMask) -eq $readMask) { return $true }
    }
    return $false
}

# Decides how an existing child file (DB or sidecar) gets read access from a
# parent grant. Covered: it already reads. Inherits: an unprotected DACL should
# pick up the parent's inheritable ACE, which the caller must verify. FailClosed:
# a protected DACL never inherits, so the grant cannot reach it.
function Get-CoworkerChildReadDecision {
    param(
        [bool] $AreAccessRulesProtected,
        [bool] $HasReadAccess
    )
    if ($HasReadAccess) { return 'Covered' }
    if ($AreAccessRulesProtected) { return 'FailClosed' }
    return 'Inherits'
}

# Proves the deployed WinSW definition disables autoRefresh. WinSW otherwise
# rewrites its own service definition on start, which would change the boot
# contract the gates verified.
function Assert-CoworkerWinSwAutoRefreshDisabled {
    param([Parameter(Mandatory)] [string] $XmlPath)
    if (-not (Test-Path -LiteralPath $XmlPath -PathType Leaf)) {
        throw "WinSW definition missing at $XmlPath"
    }
    try {
        $doc = [xml][IO.File]::ReadAllText($XmlPath, [System.Text.Encoding]::UTF8)
    }
    catch {
        throw "WinSW definition at $XmlPath is not well-formed XML"
    }
    $nodes = @($doc.SelectNodes('/service/autoRefresh'))
    if ($nodes.Count -ne 1) {
        throw "WinSW definition must contain exactly one <autoRefresh> directly under <service>; found $($nodes.Count)."
    }
    if ($nodes[0].InnerText -cne 'false') {
        throw "WinSW <autoRefresh> is '$($nodes[0].InnerText)', expected 'false' — WinSW would rewrite its own service definition."
    }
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

function Get-CoworkerActiveInboundRule {
    param([Parameter(Mandatory)] [ValidateSet('Allow', 'Block')] [string] $Action)
    try { return @(Get-NetFirewallRule -PolicyStore ActiveStore -Direction Inbound -Action $Action -Enabled True -ErrorAction Stop) }
    catch {
        # An empty listing surfaces as CmdletizationQuery_NotFound, not an empty array. Only that
        # ID means zero rules; any other failure must propagate so callers fail closed.
        if ($_.FullyQualifiedErrorId -like 'CmdletizationQuery_NotFound*') { return @() }
        throw
    }
}

# One bulk read of every filter, keyed by rule ID. Looking filters up rule by rule takes minutes on a
# machine with hundreds of rules. Build it fresh for each scan. A kind whose bulk read fails is left
# out, and a repeated ID maps to $null, so both are looked up per rule.
function New-CoworkerFirewallFilterIndex {
    $index = @{}
    foreach ($kind in 'Address', 'Port', 'Application', 'Service') {
        try {
            $byId = @{}
            foreach ($filter in @(& "Get-NetFirewall${kind}Filter" -PolicyStore ActiveStore -ErrorAction Stop)) {
                $id = [string]$filter.InstanceID
                $byId[$id] = if ($byId.ContainsKey($id)) { $null } else { $filter }
            }
            $index[$kind] = $byId
        }
        catch { Write-Verbose "bulk $kind filter read failed: $($_.Exception.Message)" }
    }
    return $index
}

function Get-CoworkerFirewallFilter {
    param(
        [Parameter(Mandatory)] $Rule,
        [Parameter(Mandatory)] [ValidateSet('Address', 'Port', 'Application', 'Service')] [string] $Kind,
        [hashtable] $FilterIndex
    )
    $id = [string]$Rule.InstanceID
    if ($id -and $FilterIndex -and $FilterIndex[$Kind] -and $FilterIndex[$Kind][$id]) { return $FilterIndex[$Kind][$id] }
    return $Rule | & "Get-NetFirewall${Kind}Filter" -ErrorAction SilentlyContinue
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
        # No known active profile means coverage cannot be proven. Falling back to
        # Private would let an unknown network read as a trusted one.
        if ($activeProfiles.Count -eq 0) { return $false }

        $allowRules = @(Get-CoworkerActiveInboundRule -Action 'Allow')
        $filterIndex = New-CoworkerFirewallFilterIndex
        foreach ($rule in $allowRules) {
            if (-not (Test-FirewallRuleCoversPort -Rule $rule -Port $Port -RemoteScope $RemoteScope -ActiveProfiles $activeProfiles -FilterIndex $filterIndex)) { continue }
            # A matching allow is void when an enabled inbound Block rule overlaps
            # the same traffic, because block wins over allow. Blocks are tested
            # for OVERLAP, not containment — a block covering any sub-range of the
            # scope kills coverage for that range even when it covers far less
            # than the whole scope. Unparseable block scope counts as overlap:
            # uncertainty about a block must never read as coverage.
            $blocked = $false
            $blockRules = @(Get-CoworkerActiveInboundRule -Action 'Block')
            foreach ($blockRule in $blockRules) {
                if (Test-FirewallRuleOverlapsScope -Rule $blockRule -Port $Port -RemoteScope $RemoteScope -ActiveProfiles $activeProfiles -FilterIndex $filterIndex) {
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
    # Windows may report a subnet in mask form (192.168.1.0/255.255.255.0).
    # Only contiguous masks are subnets; anything else is unparseable.
    if ($t -match '^(\d{1,3}\.){3}\d{1,3}/(\d{1,3}\.){3}\d{1,3}$') {
        $parts = $t -split '/'
        $ip = & $toUint $parts[0]
        $mask = & $toUint $parts[1]
        if ($null -eq $ip -or $null -eq $mask) { return $null }
        $hostBits = 4294967295 - $mask
        if ((([uint64]$hostBits + 1) -band [uint64]$hostBits) -ne 0) { return $null }
        $blockSize = $hostBits + 1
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
        [switch] $ForBlock,
        [hashtable] $FilterIndex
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
    $appFilter = Get-CoworkerFirewallFilter -Rule $Rule -Kind Application -FilterIndex $FilterIndex
    if (-not $appFilter) { return [bool]$ForBlock }
    if ($appFilter.Program -and $appFilter.Program -ne 'Any') {
        $keeperExe = Join-Path $script:CoworkerAppRoot 'cpa-usage-keeper.exe'
        if ($appFilter.Program -ne $keeperExe) { return $false }
    }
    # An app-package or owner-bound rule never matches this service's traffic.
    if (Test-CoworkerFirewallRuleBoundElsewhere -Package ([string]$appFilter.Package) -Owner ([string]$Rule.Owner)) { return $false }
    # Service filter: a rule bound to another service does not cover us. Same
    # uncertainty contract as the program filter: an absent filter object is
    # unknown scope, not unrestricted — not coverage for an allow, a potential
    # match for a block.
    $svcFilter = Get-CoworkerFirewallFilter -Rule $Rule -Kind Service -FilterIndex $FilterIndex
    if (-not $svcFilter) { return [bool]$ForBlock }
    if ($svcFilter.Service -and $svcFilter.Service -ne 'Any' -and $svcFilter.Service -ne $script:CoworkerServiceName) {
        return $false
    }
    # Protocol and local port: TCP or Any, and the port must fall in the set.
    # Unresolvable filters are uncertainty: not coverage for an allow, but a
    # potential match for a block.
    $portFilter = Get-CoworkerFirewallFilter -Rule $Rule -Kind Port -FilterIndex $FilterIndex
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
        [Parameter(Mandatory)] [string[]] $ActiveProfiles,
        [hashtable] $FilterIndex
    )
    try {
        if (-not (Test-FirewallRuleShapeMatches -Rule $Rule -Port $Port -ActiveProfiles $ActiveProfiles -FilterIndex $FilterIndex)) { return $false }
        # The address filter itself must be retrievable — an absent or broken
        # filter object is unknown scope, and unknown scope on an allow is not
        # coverage. Only affirmative evidence counts.
        $addrFilter = Get-CoworkerFirewallFilter -Rule $Rule -Kind Address -FilterIndex $FilterIndex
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
        $scopeRanges = ConvertTo-CoworkerScopeRanges -Scope $RemoteScope
        if ($null -eq $scopeRanges) { return $false }
        $ruleRanges = [System.Collections.Generic.List[object]]::new()
        foreach ($token in $remoteTokens) {
            foreach ($piece in ("$token" -split ',')) {
                $range = ConvertTo-IPv4Range -Token $piece
                if ($null -ne $range) { $ruleRanges.Add($range) }
            }
        }
        $merged = @(Merge-CoworkerIPv4Ranges -Ranges $ruleRanges.ToArray())
        foreach ($scopeRange in $scopeRanges) {
            $inside = $false
            foreach ($range in $merged) {
                if ($scopeRange.Start -ge $range.Start -and $scopeRange.End -le $range.End) { $inside = $true; break }
            }
            if (-not $inside) { return $false }
        }
        return $true
    }
    catch {
        return $false
    }
}

# STRICT "ours and exactly as written" predicate, used for adoption and the
# own-rule snapshot. Register, Upgrade, Uninstall and the exposure exclusion use
# the looser Test-CoworkerFirewallRuleIdentity, so a drifted own rule is still
# repaired and removed as ours; keep those callers on identity, not on this test.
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
    # Ownership is an exact allow on the Private profile or on Domain and Private.
    # A same-name Block rule or one on any other profile is foreign: it must never
    # be read as ours, and never be rewritten into an allow.
    if ("$($Rule.Action)" -ne 'Allow') { return $false }
    if ("$($Rule.Enabled)" -notin @('True', 'true')) { return $false }
    if ((Get-CoworkerFirewallProfileKey -Profile $Rule.Profile) -notin @('private', 'domain,private')) { return $false }
    $portFilter = $Rule | Get-NetFirewallPortFilter -ErrorAction SilentlyContinue
    # TCP by name or by its numeric form — the API returns either, and a
    # numeric 6 must count as TCP here exactly as it does in the coverage test.
    if (-not $portFilter -or "$($portFilter.Protocol)" -notin @('TCP', '6')) { return $false }
    $lp = $portFilter.LocalPort
    if (-not $lp -or "$lp" -eq 'Any') { return $false }
    # Exact port: a range or list that merely includes the port is not this rule.
    $pieces = @((@($lp) -join ',') -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    return ($pieces.Count -eq 1 -and $pieces[0] -ceq "$Port")
}

# Normalises a firewall profile value ("Domain, Private", "Domain Private" or one name) to a
# sorted, lower-case, comma-joined key, so the comparison does not depend on how it is spelled.
function Get-CoworkerFirewallProfileKey {
    param($Profile)
    $names = @("$Profile" -split '[,\s]+' | Where-Object { $_ } | ForEach-Object { $_.ToLowerInvariant() } | Sort-Object -Unique)
    return ($names -join ',')
}

# "Ours even if drifted": exact deployment name, inbound allow, TCP, exactly the
# coworker port. Enabled, profile and addresses may have drifted — those are
# repaired, not refused. A same-named rule that fails this (Block, UDP, another
# port, outbound) is somebody's deliberate edit and is left untouched.
function Test-CoworkerFirewallRuleIdentity {
    param(
        [Parameter(Mandatory)] $Rule,
        [int] $Port = $script:CoworkerPort
    )
    $expectedName = "$($script:CoworkerServiceName)-TCP$Port"
    if (-not [string]::Equals($Rule.Name, $expectedName, [System.StringComparison]::Ordinal)) { return $false }
    if ("$($Rule.Direction)" -ne 'Inbound') { return $false }
    if ("$($Rule.Action)" -ne 'Allow') { return $false }
    $portFilter = $Rule | Get-NetFirewallPortFilter -ErrorAction SilentlyContinue
    if (-not $portFilter -or "$($portFilter.Protocol)" -notin @('TCP', '6')) { return $false }
    $lp = $portFilter.LocalPort
    if (-not $lp -or "$lp" -eq 'Any') { return $false }
    $pieces = @((@($lp) -join ',') -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    return ($pieces.Count -eq 1 -and $pieces[0] -ceq "$Port")
}

# Our rule exactly as the installer writes it: identity plus enabled, Domain and
# Private only, the declared remote scope, and no local-address or remote-port filters.
function Test-CoworkerOwnedFirewallRuleCorrect {
    param(
        [Parameter(Mandatory)] $Rule,
        [int] $Port = $script:CoworkerPort,
        [string] $Scope = $script:CoworkerAllowedRemoteAddress
    )
    if (-not (Test-CoworkerFirewallRuleIdentity -Rule $Rule -Port $Port)) { return $false }
    if ("$($Rule.Enabled)" -notin @('True', 'true')) { return $false }
    if ((Get-CoworkerFirewallProfileKey -Profile $Rule.Profile) -cne 'domain,private') { return $false }
    $addrFilter = $Rule | Get-NetFirewallAddressFilter -ErrorAction SilentlyContinue
    $portFilter = $Rule | Get-NetFirewallPortFilter -ErrorAction SilentlyContinue
    if (-not $addrFilter -or -not $portFilter) { return $false }
    if ($addrFilter.LocalAddress -and (@($addrFilter.LocalAddress) -notcontains 'Any')) { return $false }
    if ($portFilter.RemotePort -and "$($portFilter.RemotePort)" -ne 'Any') { return $false }
    return [bool](Test-CoworkerRemoteAddressSetEqual -Actual @($addrFilter.RemoteAddress) -Expected $Scope)
}

# Decision for the installer's own rule: Create when absent, Keep when already
# correct, Repair when it is ours but drifted, RefuseNamesake when something else
# holds our name.
function Get-CoworkerOwnedFirewallRuleAction {
    param(
        $Rule,
        [int] $Port = $script:CoworkerPort,
        [string] $Scope = $script:CoworkerAllowedRemoteAddress
    )
    if ($null -eq $Rule) { return 'Create' }
    if (-not (Test-CoworkerFirewallRuleIdentity -Rule $Rule -Port $Port)) { return 'RefuseNamesake' }
    if (Test-CoworkerOwnedFirewallRuleCorrect -Rule $Rule -Port $Port -Scope $Scope) { return 'Keep' }
    return 'Repair'
}

# Make the installer's own rule exist exactly as written (Keep, Repair or Create)
# and return the action taken. What this call changed goes into -Ledger so
# Undo-CoworkerOwnedFirewallRuleEnsure can reverse it: a created rule is removed,
# a repaired rule gets every field it had back. -TransactionState also receives
# the same facts for the installer's own compensation. A namesake is refused.
function Invoke-CoworkerOwnedFirewallRuleEnsure {
    param(
        [int] $Port = $script:CoworkerPort,
        [string] $Scope = $script:CoworkerAllowedRemoteAddress,
        [Parameter(Mandatory)] [hashtable] $Ledger,
        [hashtable] $TransactionState
    )
    $ruleName = "$($script:CoworkerServiceName)-TCP$Port"
    $existing = Get-NetFirewallRule -Name $ruleName -ErrorAction SilentlyContinue
    $action = Get-CoworkerOwnedFirewallRuleAction -Rule $existing -Port $Port -Scope $Scope
    switch ($action) {
        'Keep' {
            # Nothing to change. Reachability is reported by the deployment gates, never enforced here,
            # so a network that is not covered cannot stop or undo an install.
        }
        'Repair' {
            # Rewrite in place: remove and recreate would open a zero-coverage window on failure.
            # Every field the rewrite changes is snapshotted first, because restoring only some
            # of them would silently widen a rule that originally restricted the others.
            $snapAddr = $existing | Get-NetFirewallAddressFilter
            $snapPort = $existing | Get-NetFirewallPortFilter
            $Ledger['Snapshot'] = @{
                Direction     = $existing.Direction
                Action        = $existing.Action
                Enabled       = $existing.Enabled
                Profile       = $existing.Profile
                RemoteAddress = @($snapAddr.RemoteAddress)
                LocalAddress  = @($snapAddr.LocalAddress)
                LocalPort     = @($snapPort.LocalPort)
                RemotePort    = @($snapPort.RemotePort)
                Protocol      = $snapPort.Protocol
                RuleName      = $existing.Name
            }
            if ($TransactionState) {
                $TransactionState['FwAction'] = 'reconciled'
                $TransactionState['FwSnapshot'] = $Ledger['Snapshot']
            }
            Write-Host "  Updating the coworker firewall rule to TCP $Port / scope $Scope"
            $existing | Set-NetFirewallRule -Direction Inbound -Action Allow -Enabled True -Profile $script:CoworkerFirewallProfiles `
                -Protocol TCP -LocalPort $Port -RemoteAddress (Get-CoworkerScopeTokens -Scope $Scope) `
                -RemotePort Any -LocalAddress Any -ErrorAction Stop | Out-Null
        }
        'Create' {
            Write-Host "  Creating firewall rule for TCP $Port only"
            $Ledger['CreatedRule'] = New-NetFirewallRule -Name $ruleName -DisplayName 'CPA Usage Keeper Coworker' `
                -Direction Inbound -Protocol TCP -LocalPort $Port -RemoteAddress (Get-CoworkerScopeTokens -Scope $Scope) `
                -Action Allow -Profile $script:CoworkerFirewallProfiles -ErrorAction Stop
            if ($TransactionState) { $TransactionState['FwAction'] = 'created' }
        }
        default {
            throw "A firewall rule named '$ruleName' exists but is not this installer's inbound allow rule for TCP $Port. It was left unchanged. Rename or remove it, then retry."
        }
    }
    return $action
}

# Reverses what Invoke-CoworkerOwnedFirewallRuleEnsure recorded in -Ledger.
function Undo-CoworkerOwnedFirewallRuleEnsure {
    param([Parameter(Mandatory)] [hashtable] $Ledger)
    if ($Ledger['CreatedRule']) {
        try { $Ledger['CreatedRule'] | Remove-NetFirewallRule -ErrorAction SilentlyContinue }
        catch { Write-Host 'WARNING: could not remove the firewall rule created by this invocation — inspect it in the firewall console.' -ForegroundColor Red }
    }
    elseif ($Ledger['Snapshot']) {
        try {
            $snap = $Ledger['Snapshot']
            # Restore exactly what was captured; forcing RemotePort or LocalAddress to Any
            # would widen a rule that originally restricted them.
            Set-NetFirewallRule -Name $snap.RuleName -Direction $snap.Direction -Action $snap.Action -Enabled $snap.Enabled `
                -Profile $snap.Profile -Protocol $snap.Protocol -LocalPort $snap.LocalPort `
                -RemoteAddress $snap.RemoteAddress -RemotePort $snap.RemotePort -LocalAddress $snap.LocalAddress -ErrorAction Stop | Out-Null
            Write-Host '  restored the firewall rule to its pre-reconcile shape.' -ForegroundColor Yellow
        }
        catch {
            Write-Host 'WARNING: the coworker firewall rule was rewritten but could not be restored to its original shape — review it in the firewall console.' -ForegroundColor Red
        }
    }
}

function Assert-CoworkerFirewallRuleNameAvailable {
    param(
        [int] $Port = $script:CoworkerPort,
        [string] $Scope = $script:CoworkerAllowedRemoteAddress
    )
    $ruleName = "$($script:CoworkerServiceName)-TCP$Port"
    $existing = Get-NetFirewallRule -Name $ruleName -ErrorAction SilentlyContinue
    if ((Get-CoworkerOwnedFirewallRuleAction -Rule $existing -Port $Port -Scope $Scope) -eq 'RefuseNamesake') {
        throw "A firewall rule named '$ruleName' exists but is not this installer's inbound allow rule for TCP $Port. It was left unchanged. Rename or remove it, then retry."
    }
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
        [Parameter(Mandatory)] [string[]] $ActiveProfiles,
        [hashtable] $FilterIndex
    )
    try {
        if (-not (Test-FirewallRuleShapeMatches -Rule $Rule -Port $Port -ActiveProfiles $ActiveProfiles -ForBlock -FilterIndex $FilterIndex)) { return $false }
        $addrFilter = Get-CoworkerFirewallFilter -Rule $Rule -Kind Address -FilterIndex $FilterIndex
        # Local-address restriction on a block: uncertain which NIC it bites —
        # uncertainty means potentially blocking.
        if ($addrFilter -and $addrFilter.LocalAddress -and @($addrFilter.LocalAddress) -notcontains 'Any') {
            return $true
        }
        $remoteTokens = if ($addrFilter -and $addrFilter.RemoteAddress) { @($addrFilter.RemoteAddress) } else { @('Any') }
        if ($remoteTokens -contains 'Any') { return $true }
        $scopeRanges = ConvertTo-CoworkerScopeRanges -Scope $RemoteScope
        if ($null -eq $scopeRanges) { return $true }  # unparseable scope — uncertainty means blocked
        foreach ($token in $remoteTokens) {
            foreach ($piece in ("$token" -split ',')) {
                $range = ConvertTo-IPv4Range -Token $piece
                # ANY unparseable token is unresolved scope the block may cover —
                # skipping it and judging only the parseable remainder undercounts
                # the block.
                if ($null -eq $range) { return $true }
                foreach ($scopeRange in $scopeRanges) {
                    if ($scopeRange.Start -le $range.End -and $scopeRange.End -ge $range.Start) { return $true }
                }
            }
        }
        return $false
    }
    catch {
        return $true  # uncertainty about a block must never read as coverage
    }
}


# ---------------------------------------------------------------------------
# Protected files/directories, durable ACL ledger, atomic replace.
# ---------------------------------------------------------------------------

function New-CoworkerProtectedFileSecurity {
    param([switch] $AllowServiceRead)
    $sec = [System.Security.AccessControl.FileSecurity]::new()
    $sec.SetAccessRuleProtection($true, $false)
    foreach ($grant in @(
        @{ Identity = [System.Security.Principal.SecurityIdentifier]::new('S-1-5-18'); Rights = 'FullControl' },
        @{ Identity = [System.Security.Principal.SecurityIdentifier]::new('S-1-5-32-544'); Rights = 'FullControl' }
    )) {
        $rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
            $grant.Identity, $grant.Rights, 'None', 'None', 'Allow')
        $sec.AddAccessRule($rule)
    }
    if ($AllowServiceRead) {
        $rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
            $script:CoworkerServiceIdentity, 'Read', 'None', 'None', 'Allow')
        $sec.AddAccessRule($rule)
    }
    return ,$sec
}

function Write-CoworkerProtectedText {
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Text,
        [switch] $AllowServiceRead
    )
    $parent = Split-Path -Path $Path -Parent
    if (-not $parent -or -not (Test-Path -LiteralPath $parent -PathType Container)) {
        throw "Parent directory for protected file $Path does not exist."
    }
    $stage = "$Path.tmp-$([guid]::NewGuid().ToString('N').Substring(0,8))"
    try {
        $bytes = [System.Text.UTF8Encoding]::new($false).GetBytes($Text)
        if ($IsWindows -or $env:OS -eq 'Windows_NT') {
            $sec = New-CoworkerProtectedFileSecurity -AllowServiceRead:$AllowServiceRead
            $fs = [System.IO.FileSystemAclExtensions]::Create(
                [System.IO.FileInfo]::new($stage),
                [System.IO.FileMode]::CreateNew,
                [System.IO.FileAccess]::Write,
                [System.IO.FileShare]::None,
                4096,
                [System.IO.FileOptions]::None,
                $sec)
            try {
                $fs.Write($bytes, 0, $bytes.Length)
                $fs.Flush($true)
            }
            finally { $fs.Close() }
        }
        else {
            $fs = [IO.File]::Open($stage, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
            try {
                $fs.Write($bytes, 0, $bytes.Length)
                $fs.Flush($true)
            }
            finally { $fs.Close() }
        }
        [IO.File]::Move($stage, $Path, $true)
    }
    finally {
        Remove-Item -LiteralPath $stage -Force -ErrorAction SilentlyContinue
    }
}

# The protected shape this toolset creates: a DACL that does not inherit and grants
# FullControl to SYSTEM and Administrators only, inherited into children. Pure, so
# the decision is testable; the caller supplies the live DACL as records.
function Test-CoworkerProtectedDirectoryShape {
    param(
        [Parameter(Mandatory)] [bool] $AreAccessRulesProtected,
        [AllowEmptyCollection()] [object[]] $Aces = @()
    )
    $expectedSids = @('S-1-5-18', 'S-1-5-32-544')
    $fullControl = [int][System.Security.AccessControl.FileSystemRights]::FullControl
    $expectedInheritance = [int]([System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit)
    $expectedPropagation = [int][System.Security.AccessControl.PropagationFlags]::None
    if (-not $AreAccessRulesProtected) {
        return [pscustomobject]@{ Ok = $false; Reason = 'the DACL inherits from its parent' }
    }
    $granted = @{}
    foreach ($ace in @($Aces)) {
        if ($ace.Type -cne 'Allow') { return [pscustomobject]@{ Ok = $false; Reason = 'it carries a non-Allow entry' } }
        if ($ace.IsInherited) { return [pscustomobject]@{ Ok = $false; Reason = 'it carries an inherited entry' } }
        if ($ace.Sid -cnotin $expectedSids) { return [pscustomobject]@{ Ok = $false; Reason = "it grants $($ace.Sid)" } }
        if ([int]$ace.Rights -ne $fullControl) { return [pscustomobject]@{ Ok = $false; Reason = 'an entry is not FullControl' } }
        if ([int]$ace.Inheritance -ne $expectedInheritance -or [int]$ace.Propagation -ne $expectedPropagation) {
            return [pscustomobject]@{ Ok = $false; Reason = 'an entry has unexpected inheritance' }
        }
        $granted[[string]$ace.Sid] = $true
    }
    foreach ($sid in $expectedSids) {
        if (-not $granted.ContainsKey($sid)) { return [pscustomobject]@{ Ok = $false; Reason = "it does not grant $sid" } }
    }
    return [pscustomobject]@{ Ok = $true; Reason = $null }
}

# Pure decision for re-protecting the state root: the owner-shaped folder an earlier
# plugin update left behind (real folder, inherited DACL, no files directly inside,
# owned by SYSTEM, Administrators or the current user). Anything else is refused.
function Test-CoworkerStateRootRepairable {
    param(
        [Parameter(Mandatory)] [bool] $IsStateRoot,
        [Parameter(Mandatory)] [bool] $IsLinkOrReparse,
        [Parameter(Mandatory)] [bool] $AreAccessRulesProtected,
        [Parameter(Mandatory)] [bool] $HasDirectFiles,
        [string] $OwnerSid = '',
        [string[]] $AllowedOwnerSids = @()
    )
    if (-not $IsStateRoot) { return [pscustomobject]@{ Ok = $false; Reason = 'it is not the state root' } }
    if ($IsLinkOrReparse) { return [pscustomobject]@{ Ok = $false; Reason = 'it is a link or reparse point' } }
    if ($AreAccessRulesProtected) { return [pscustomobject]@{ Ok = $false; Reason = 'its DACL is already explicit' } }
    if ($HasDirectFiles) { return [pscustomobject]@{ Ok = $false; Reason = 'it holds files directly' } }
    if ($OwnerSid -cnotin $AllowedOwnerSids) { return [pscustomobject]@{ Ok = $false; Reason = "its owner $OwnerSid is not an allowed principal" } }
    return [pscustomobject]@{ Ok = $true; Reason = $null }
}

# Re-protects the state root when it is still the owner-shaped folder (see
# Test-CoworkerStateRootRepairable). Prints one line when it acts; any other shape is
# left unchanged for the caller's read-back check to refuse.
function Repair-CoworkerStateRoot {
    param(
        [Parameter(Mandatory)] [string] $Path,
        [string] $StateRoot = $script:CoworkerProtectedStateRoot
    )
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return }
    if ((ConvertTo-CoworkerComparablePath $Path) -cne (ConvertTo-CoworkerComparablePath $StateRoot)) { return }
    $item = Get-Item -LiteralPath $Path -Force
    $acl = Get-Acl -LiteralPath $Path
    $allowedOwners = @('S-1-5-18', 'S-1-5-32-544', [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value)
    $verdict = Test-CoworkerStateRootRepairable `
        -IsStateRoot $true `
        -IsLinkOrReparse ([bool](($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $item.LinkType)) `
        -AreAccessRulesProtected ([bool]$acl.AreAccessRulesProtected) `
        -HasDirectFiles ([bool](Get-ChildItem -LiteralPath $Path -File -Force | Select-Object -First 1)) `
        -OwnerSid $acl.GetOwner([System.Security.Principal.SecurityIdentifier]).Value `
        -AllowedOwnerSids $allowedOwners
    if (-not $verdict.Ok) { return }
    Set-Acl -LiteralPath $Path -AclObject (New-CoworkerProtectedDirectorySecurity) -ErrorAction Stop
    Write-Host "  Repaired the protected state folder permissions to the installer's shape: $Path"
}

# The protected DACL this toolset applies to every directory it creates: no
# inheritance, FullControl for SYSTEM and Administrators only, inherited into
# children. Built before the directory exists, so creation never inherits.
function New-CoworkerProtectedDirectorySecurity {
    $sec = [System.Security.AccessControl.DirectorySecurity]::new()
    $sec.SetAccessRuleProtection($true, $false)
    $inherit = [System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit
    $prop = [System.Security.AccessControl.PropagationFlags]::None
    foreach ($sid in @('S-1-5-18', 'S-1-5-32-544')) {
        $id = [System.Security.Principal.SecurityIdentifier]::new($sid)
        $rule = New-Object System.Security.AccessControl.FileSystemAccessRule($id, 'FullControl', $inherit, $prop, 'Allow')
        $sec.AddAccessRule($rule)
    }
    return ,$sec
}

# Read-back gate for a Windows directory this toolset uses: refuses a link or
# reparse point and any DACL other than the protected shape. Never rewrites an ACL.
function Assert-CoworkerProtectedDirectoryAtPath {
    param([Parameter(Mandatory)] [string] $Path)
    $item = Get-Item -LiteralPath $Path -Force
    if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $item.LinkType) {
        throw "Directory $Path is a link or reparse point; refusing to use it. Review it manually."
    }
    $acl = Get-Acl -LiteralPath $Path
    $aces = @($acl.Access | ForEach-Object {
        $sid = try { $_.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value } catch { [string]$_.IdentityReference }
        [pscustomobject]@{
            Sid         = [string]$sid
            Type        = [string]$_.AccessControlType
            Rights      = [int]$_.FileSystemRights
            Inheritance = [int]$_.InheritanceFlags
            Propagation = [int]$_.PropagationFlags
            IsInherited = [bool]$_.IsInherited
        }
    })
    $shape = Test-CoworkerProtectedDirectoryShape -AreAccessRulesProtected ([bool]$acl.AreAccessRulesProtected) -Aces $aces
    if (-not $shape.Ok) {
        throw "Directory $Path has a different ACL ($($shape.Reason)). Refusing to modify it; review its permissions manually."
    }
}

# A missing directory is created with its protected DACL in the same call
# (FileSystemAclExtensions.Create), so it never exists unprotected. Whether it was
# created here or concurrently, it is read back and verified, never rewritten.
# Split-Path rejects -LiteralPath combined with -Parent in pwsh 7. GetDirectoryName
# is the literal equivalent and returns $null at a root.
function Get-CoworkerParentDirectory {
    param([Parameter(Mandatory)] [string] $Path)
    return [IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($Path))
}

# A refusal that the guided controller can show in the operator's language. Message stays the English
# text that Install and other plain callers print; Key and Arguments travel in Data for the renderer.
function New-CoworkerReasonException {
    param(
        [Parameter(Mandatory)] [string] $Key,
        [Parameter(Mandatory)] [string] $Message,
        [object[]] $Arguments = @()
    )
    $exception = [System.InvalidOperationException]::new($Message)
    $exception.Data['CoworkerReasonKey'] = $Key
    $exception.Data['CoworkerReasonArguments'] = [object[]]$Arguments
    return $exception
}

# Refuses a path whose existing components include a symbolic link or junction, so a
# protected directory is never created or trusted through a redirect.
function Assert-CoworkerNoReparsePointOnPath {
    param([Parameter(Mandatory)] [string] $Path, [string] $StopAt = '')
    $current = [IO.Path]::GetFullPath($Path)
    $stopKey = if ($StopAt) { ConvertTo-CoworkerComparablePath ([IO.Path]::GetFullPath($StopAt)) } else { '' }
    while ($current) {
        if ($stopKey) {
            $currentKey = ConvertTo-CoworkerComparablePath $current
            if ($stopKey -eq $currentKey -or $stopKey.StartsWith($currentKey + '\', [System.StringComparison]::Ordinal)) { break }
        }
        if (Test-Path -LiteralPath $current) {
            $item = Get-Item -LiteralPath $current -Force
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                $message = "Path component $current is a symbolic link or junction. Refusing to use $Path through a redirect."
                throw (New-CoworkerReasonException -Key 'loc.reason.reparsePoint' -Arguments @($current, $Path) -Message $message)
            }
        }
        $current = Get-CoworkerParentDirectory -Path $current
    }
}

# Mirrors internal/coworkersync ensureStagingSpace: a staged database copy needs
# ceil(1.25 x (database + WAL)) bytes on the target volume.
function Get-CoworkerRequiredStagingBytes {
    param([Parameter(Mandatory)] [long] $DatabaseBytes, [long] $WalBytes = 0)
    return [long][math]::Ceiling(([double]($DatabaseBytes + $WalBytes)) * 1.25)
}

# Bytes a recovery-point capture needs: the live binary plus the staging rule for the database and its WAL.
function Get-CoworkerCaptureBudgetBytes {
    param(
        [Parameter(Mandatory)] [string] $ExePath,
        [Parameter(Mandatory)] [string] $DatabasePath
    )
    $exeBytes = [long](Get-Item -LiteralPath $ExePath -ErrorAction Stop).Length
    $databaseBytes = 0L
    $walBytes = 0L
    if (Test-Path -LiteralPath $DatabasePath -PathType Leaf) {
        $databaseBytes = [long](Get-Item -LiteralPath $DatabasePath -ErrorAction Stop).Length
        if (Test-Path -LiteralPath "$DatabasePath-wal" -PathType Leaf) {
            $walBytes = [long](Get-Item -LiteralPath "$DatabasePath-wal" -ErrorAction Stop).Length
        }
    }
    return ($exeBytes + (Get-CoworkerRequiredStagingBytes -DatabaseBytes $databaseBytes -WalBytes $walBytes))
}

# Bytes the archive a rollback takes before it swaps anything needs: plain copies of the live binary,
# parser, scripts and database set.
function Get-CoworkerRollbackArchiveBytes {
    param(
        [Parameter(Mandatory)] [string] $AppRoot,
        [Parameter(Mandatory)] [string] $DatabasePath
    )
    $files = @('cpa-usage-keeper.exe', 'coworker-deploy-parser.exe') + $script:CoworkerManagedScriptNames |
        ForEach-Object { Join-Path $AppRoot $_ }
    $files += @($DatabasePath, "$DatabasePath-wal", "$DatabasePath-shm")
    $bytes = 0L
    foreach ($file in $files) {
        if (Test-Path -LiteralPath $file -PathType Leaf) { $bytes += [long](Get-Item -LiteralPath $file -ErrorAction Stop).Length }
    }
    return $bytes
}

function New-CoworkerProtectedDirectory {
    param([Parameter(Mandatory)] [string] $Path, [string] $ReparseCheckStopAt = '')
    if (Test-Path -LiteralPath $Path -PathType Leaf) {
        throw "Protected directory path $Path is an existing file."
    }
    Assert-CoworkerNoReparsePointOnPath -Path $Path -StopAt $ReparseCheckStopAt
    $onWindows = ($IsWindows -or $env:OS -eq 'Windows_NT')
    if (-not $onWindows) {
        if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
            New-Item -ItemType Directory -Path $Path -ErrorAction Stop | Out-Null
        }
        return $Path
    }
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
        $parent = Get-CoworkerParentDirectory -Path $Path
        if ($parent -and -not (Test-Path -LiteralPath $parent -PathType Container)) {
            New-Item -ItemType Directory -Path $parent -ErrorAction Stop | Out-Null
        }
        $sec = New-CoworkerProtectedDirectorySecurity
        try {
            [System.IO.FileSystemAclExtensions]::Create([System.IO.DirectoryInfo]::new($Path), $sec) | Out-Null
        }
        catch {
            # Only a lost race is tolerated: the directory now exists and is verified
            # below. Any other failure leaves nothing and is re-thrown.
            if (-not (Test-Path -LiteralPath $Path -PathType Container)) { throw }
        }
    }
    else {
        Repair-CoworkerStateRoot -Path $Path
    }
    Assert-CoworkerProtectedDirectoryAtPath -Path $Path
    return $Path
}

function Assert-CoworkerFileNotInUse {
    param([Parameter(Mandatory)] [string] $Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return }
    try {
        $fs = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    }
    catch {
        throw "File $Path is in use or cannot be opened exclusively: $($_.Exception.Message)"
    }
    $fs.Close()
}

function Invoke-CoworkerAtomicFileReplace {
    param(
        [Parameter(Mandatory)] [Alias('Source')] [string] $SourcePath,
        [Parameter(Mandatory)] [Alias('Destination')] [string] $TargetPath,
        [string] $ExpectedSha256,
        [string] $BackupPath
    )
    if (-not (Test-Path -LiteralPath $SourcePath -PathType Leaf)) {
        throw "Atomic replace source not found: $SourcePath"
    }
    $targetDir = Split-Path -Path $TargetPath -Parent
    if (-not $targetDir -or -not (Test-Path -LiteralPath $targetDir -PathType Container)) {
        throw "Atomic replace target directory does not exist: $targetDir"
    }
    $temp = Join-Path $targetDir (".$(Split-Path -Path $TargetPath -Leaf).tmp-$([guid]::NewGuid().ToString('N').Substring(0,8))")
    $sourceFull = [IO.Path]::GetFullPath($SourcePath)
    $targetFull = [IO.Path]::GetFullPath($TargetPath)
    if ($sourceFull -ieq $targetFull) {
        throw 'Atomic replace source and target are the same file.'
    }
    try {
        [IO.File]::Copy($SourcePath, $temp, $false)
        $fs = [IO.File]::Open($temp, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        try { $fs.Flush($true) } finally { $fs.Close() }
        if ($BackupPath) {
            if (Test-Path -LiteralPath $TargetPath -PathType Leaf) {
                $backupDir = Split-Path -Path $BackupPath -Parent
                if (-not $backupDir -or -not (Test-Path -LiteralPath $backupDir -PathType Container)) {
                    throw "Atomic replace backup directory does not exist: $backupDir"
                }
                [IO.File]::Copy($TargetPath, $BackupPath, $false)
                $bfs = [IO.File]::Open($BackupPath, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
                try { $bfs.Flush($true) } finally { $bfs.Close() }
            }
        }
        if ($ExpectedSha256) {
            $actual = (Get-FileHash -LiteralPath $temp -Algorithm SHA256).Hash.ToLowerInvariant()
            if ($actual -cne $ExpectedSha256.ToLowerInvariant()) {
                throw "Atomic replace source SHA256 mismatch: expected $($ExpectedSha256.ToLowerInvariant()), got $actual"
            }
        }
        [IO.File]::Move($temp, $TargetPath, $true)
        if ($ExpectedSha256) {
            $post = (Get-FileHash -LiteralPath $TargetPath -Algorithm SHA256).Hash.ToLowerInvariant()
            if ($post -cne $ExpectedSha256.ToLowerInvariant()) {
                throw "Atomic replace post-move SHA256 mismatch: expected $($ExpectedSha256.ToLowerInvariant()), got $post"
            }
        }
    }
    finally {
        Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue
    }
}

function Get-CoworkerLedgerPath {
    return Join-Path $script:CoworkerAppRoot 'acl-ledger.json'
}

function Read-CoworkerAclLedger {
    param([string] $Path)
    if (-not $Path) { $Path = Get-CoworkerLedgerPath }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return [pscustomobject]@{ Path = $Path; Version = 1; Entries = @(); Exists = $false }
    }
    try {
        $raw = [IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
        $parsed = ConvertFrom-Json -InputObject $raw -ErrorAction Stop
    }
    catch {
        throw "ACL ledger $Path is unreadable or malformed: $($_.Exception.Message)"
    }
    if ($parsed -isnot [pscustomobject] -or $null -eq $parsed.entries -or $parsed.entries -isnot [array]) {
        throw "ACL ledger $Path is malformed: expected a version object with an entries array."
    }
    $version = 1
    if ($parsed.PSObject.Properties.Name -contains 'version' -and $null -ne $parsed.version) {
        $version = [int]$parsed.version
    }
    foreach ($entry in @($parsed.entries)) {
        if ($entry -isnot [pscustomobject]) {
            throw "ACL ledger $Path contains a malformed entry."
        }
    }
    return [pscustomobject]@{ Path = $Path; Version = $version; Entries = @($parsed.entries); Exists = $true }
}

function Write-CoworkerAclLedger {
    param(
        [AllowEmptyCollection()] [object[]] $Entries = @(),
        [string] $Path
    )
    if (-not $Path) { $Path = Get-CoworkerLedgerPath }
    $doc = [ordered]@{ version = 1; entries = @($Entries) }
    $json = ConvertTo-Json -InputObject $doc -Depth 8 -Compress
    Write-CoworkerProtectedText -Path $Path -Text ($json + "`n")
}

# Persists the ledger, or deletes it once no entry remains: an empty ledger
# file would keep the app root alive at uninstall for no recorded change.
function Save-CoworkerAclLedger {
    param(
        [AllowEmptyCollection()] [object[]] $Entries = @(),
        [string] $Path
    )
    if (-not $Path) { $Path = Get-CoworkerLedgerPath }
    if (@($Entries).Count -gt 0) {
        Write-CoworkerAclLedger -Entries $Entries -Path $Path
        return
    }
    if (Test-Path -LiteralPath $Path -PathType Leaf) {
        Remove-Item -LiteralPath $Path -Force -ErrorAction Stop
    }
}

# Reverts one ledger entry on the live DACL, acting only when the decision
# function proves the live ACE is still exactly what the install recorded.
# Returns 'Remove' or 'Restore' (applied and verified), 'NoOp' (already back
# at the pre-install state), 'Report' (ambiguous or unreadable — untouched),
# or 'Failed' (applied but the post-state did not verify).
function Invoke-CoworkerAclLedgerRevert {
    param([Parameter(Mandatory)] $Entry)
    $path = [string]$Entry.Path
    $sid = [string]$Entry.Sid
    if (-not $path -or -not $sid) { return 'Report' }
    # A directory that is gone (removed by uninstall or purge) carries nothing to revert.
    if (-not (Test-Path -LiteralPath $path -PathType Container)) { return 'NoOp' }
    $live = Get-CoworkerSidAclState -Path $path -Sid $sid
    $decision = Get-CoworkerAclLedgerDecision -Entry $Entry -LiveAces $live
    if ($decision -notin @('Remove', 'Restore')) { return $decision }

    $inheritance = [int]$Entry.Inheritance
    $propagation = [int]$Entry.Propagation
    $acl = Get-Acl -LiteralPath $path
    # SID-typed rules: once the service is deleted its virtual account no
    # longer resolves to a name, and an NTAccount-typed lookup would miss it.
    $target = $null
    foreach ($ace in @($acl.GetAccessRules($true, $false, [System.Security.Principal.SecurityIdentifier]))) {
        if ($ace.AccessControlType -ne 'Allow') { continue }
        if ($ace.IdentityReference.Value -ne $sid) { continue }
        if ([int]$ace.InheritanceFlags -ne $inheritance -or [int]$ace.PropagationFlags -ne $propagation) { continue }
        $target = $ace
        break
    }
    if (-not $target) { return 'Report' }
    [void]$acl.RemoveAccessRuleSpecific($target)
    if ($decision -eq 'Restore') {
        $restored = New-Object System.Security.AccessControl.FileSystemAccessRule(
            [System.Security.Principal.SecurityIdentifier]::new($sid),
            [System.Security.AccessControl.FileSystemRights][int]$Entry.PriorRights,
            [System.Security.AccessControl.InheritanceFlags]$inheritance,
            [System.Security.AccessControl.PropagationFlags]$propagation,
            'Allow')
        $acl.AddAccessRule($restored)
    }
    Set-Acl -LiteralPath $path -AclObject $acl -ErrorAction Stop

    $after = @(Get-CoworkerSidAclState -Path $path -Sid $sid | Where-Object {
        [int]$_.Inheritance -eq $inheritance -and [int]$_.Propagation -eq $propagation
    })
    $verified = if ($decision -eq 'Remove') {
        $after.Count -eq 0
    }
    else {
        $after.Count -eq 1 -and [int]$after[0].Rights -eq [int]$Entry.PriorRights
    }
    if (-not $verified) { return 'Failed' }
    return $decision
}

function Get-CoworkerAclLedgerDecision {
    param(
        [Parameter(Mandatory)] $Entry,
        [AllowNull()] [AllowEmptyCollection()] $LiveAces = @()
    )
    $entryRights = [int]$Entry.Rights
    $entryInh = [int]$Entry.Inheritance
    $entryProp = [int]$Entry.Propagation
    $kind = if ($Entry.PSObject.Properties.Name -contains 'Kind' -and $Entry.Kind) { [string]$Entry.Kind } else { if ($null -ne $Entry.PriorRights) { 'merged' } else { 'added' } }
    $sameShape = @(@($LiveAces) | Where-Object {
        $null -ne $_ -and [int]$_.Inheritance -eq $entryInh -and [int]$_.Propagation -eq $entryProp
    })
    if ($kind -eq 'merged') {
        if ($sameShape.Count -ne 1) { return 'Report' }
        $liveRights = [int]$sameShape[0].Rights
        if ($liveRights -eq $entryRights) { return 'Restore' }
        if ($null -ne $Entry.PriorRights -and $liveRights -eq [int]$Entry.PriorRights) { return 'NoOp' }
        return 'Report'
    }
    if ($sameShape.Count -eq 0) { return 'NoOp' }
    if ($sameShape.Count -eq 1 -and [int]$sameShape[0].Rights -eq $entryRights) { return 'Remove' }
    return 'Report'
}

# ---------------------------------------------------------------------------
# Pure comparators / destination preflight / firewall exposure / qfailure.
# ---------------------------------------------------------------------------

function ConvertTo-CoworkerComparablePath {
    param([string] $Path)
    if ($null -eq $Path) { return '' }
    $p = $Path.Trim()
    if (-not $p) { return '' }
    $p = $p -replace '/', '\'
    $prefix = ''
    if ($p.StartsWith('\\')) { $prefix = '\\'; $p = $p.Substring(2) }
    elseif ($p.StartsWith('\')) { $p = $p.TrimStart('\') }
    $p = $p -replace '\\+', '\'
    $p = $p.TrimEnd('\')
    return ($prefix + $p).ToLowerInvariant()
}

function Get-CoworkerParentPath {
    param([string] $Path)
    if ($null -eq $Path) { return '' }
    $p = $Path.Trim() -replace '/', '\'
    $p = $p.TrimEnd('\')
    $idx = $p.LastIndexOf('\')
    if ($idx -le 0) { return '' }
    $parent = $p.Substring(0, $idx)
    if ($parent -match '^[A-Za-z]:$') { return ($parent + '\') }
    return $parent
}

function Test-CoworkerPathWithin {
    param([string] $Child, [string] $Parent)
    $c = ConvertTo-CoworkerComparablePath $Child
    $p = ConvertTo-CoworkerComparablePath $Parent
    if (-not $c -or -not $p) { return $false }
    return $c.StartsWith($p + '\', [System.StringComparison]::Ordinal)
}

function Test-CoworkerPathsDisjoint {
    param([string] $A, [string] $B)
    $ca = ConvertTo-CoworkerComparablePath $A
    $cb = ConvertTo-CoworkerComparablePath $B
    if (-not $ca -or -not $cb) { return $false }
    if ($ca -eq $cb) { return $false }
    if ($ca.StartsWith($cb + '\', [System.StringComparison]::Ordinal)) { return $false }
    if ($cb.StartsWith($ca + '\', [System.StringComparison]::Ordinal)) { return $false }
    return $true
}

# Two folders are disjoint only when they are disjoint as written AND as physically resolved, so a
# junction or symbolic link cannot alias one folder into another. Callers pass non-empty paths.
function Test-CoworkerLocationsDisjoint {
    param([string] $A, [string] $B)
    if (-not (Test-CoworkerPathsDisjoint $A $B)) { return $false }
    return (Test-CoworkerPathsDisjoint (Get-CoworkerPhysicalPath $A) (Get-CoworkerPhysicalPath $B))
}

# Child is inside Parent when that holds as written or as physically resolved. Empty input is never inside.
function Test-CoworkerLocationWithin {
    param([AllowEmptyString()] [string] $Child, [AllowEmptyString()] [string] $Parent)
    if (-not $Child -or -not $Parent) { return $false }
    if (Test-CoworkerPathWithin -Child $Child -Parent $Parent) { return $true }
    return (Test-CoworkerPathWithin -Child (Get-CoworkerPhysicalPath $Child) -Parent (Get-CoworkerPhysicalPath $Parent))
}

# WORK_DIR as the coworker uses it: the canonical full local path when usable, otherwise ''. A relative or
# malformed value is not resolved against the current folder; Get-CoworkerMainDatabaseRisks reports it.
function Get-CoworkerUsableWorkDir {
    param([AllowEmptyString()] [string] $Path)
    $trimmed = ([string]$Path).Trim()
    if (-not $trimmed) { return '' }
    try { return Assert-CoworkerLocationPath -Path $trimmed -Label 'WORK_DIR in the incumbent .env' }
    catch { return '' }
}

# Resolves each existing link component so overlap checks compare where files really land. A reparse
# point with no link target (a cloud placeholder or dedup point) keeps its lexical path, and so does a
# link that cannot be read: the reparse warning reports that case instead.
function Get-CoworkerPhysicalPath {
    param([Parameter(Mandatory)] [string] $Path, [int] $Depth = 0)
    # A path that is not fully qualified is compared as written; resolving it would use the current folder.
    if (-not [IO.Path]::IsPathFullyQualified($Path)) { return $Path }
    $full = [IO.Path]::GetFullPath($Path)
    $root = [IO.Path]::GetPathRoot($full)
    if ($Depth -gt 16 -or -not $root) { return $full }
    $physical = $root
    $segments = $full.Substring($root.Length).Split([char[]]@('\', '/'), [StringSplitOptions]::RemoveEmptyEntries)
    foreach ($segment in $segments) {
        $physical = Resolve-CoworkerLinkTarget -Path ([IO.Path]::Combine($physical, $segment)) -Depth $Depth
    }
    return $physical
}

function Resolve-CoworkerLinkTarget {
    param([Parameter(Mandatory)] [string] $Path, [int] $Depth = 0)
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if ($null -eq $item -or -not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return $Path }
    try { $target = $item.ResolveLinkTarget($true) }
    catch { return $Path }
    if ($null -eq $target) { return $Path }
    return (Get-CoworkerPhysicalPath -Path $target.FullName -Depth ($Depth + 1))
}

# Removes trailing separators from a full path. A drive or POSIX root keeps its separator: D:\ must not become the
# drive-relative D:, which later fails the fully-qualified check.
function Remove-CoworkerTrailingSeparator {
    param([Parameter(Mandatory)] [string] $FullPath)
    if ($FullPath -match '^[A-Za-z]:[\\/]*$') { return ($FullPath.Substring(0, 2) + '\') }
    if ($FullPath -match '^[\\/]+$') { return $FullPath.Substring(0, 1) }
    return $FullPath.TrimEnd('\', '/')
}

# SCM and the process table report the executable through links as the physical file, while the expected
# path is built from the record. Two paths name one executable when their physical locations are equal.
function Test-CoworkerSameExecutable {
    param([AllowEmptyString()] [string] $Actual, [AllowEmptyString()] [string] $Expected)
    if (-not $Actual -or -not $Expected) { return $false }
    return [string]::Equals((Get-CoworkerPhysicalPath -Path $Actual), (Get-CoworkerPhysicalPath -Path $Expected), [StringComparison]::OrdinalIgnoreCase)
}

function Test-CoworkerListenerIsKeeper {
    param([AllowEmptyString()] [string] $ExecutablePath, [Parameter(Mandatory)] [string] $ExpectedExecutable)
    return (Test-CoworkerSameExecutable -Actual $ExecutablePath -Expected $ExpectedExecutable)
}

# The registered service path is the quoted WinSW executable. An exact text match passes, and so does a quoted
# path to the same executable; an unquoted path never passes, because SCM would try a planted prefix first.
function Test-CoworkerServicePathNameMatches {
    param([AllowEmptyString()] [string] $PathName, [Parameter(Mandatory)] [string] $ExpectedPathName)
    if ($PathName -ceq $ExpectedPathName) { return $true }
    $actualMatch = [regex]::Match($PathName, '^"([^"]+)"$')
    $expectedMatch = [regex]::Match($ExpectedPathName, '^"([^"]+)"$')
    if (-not $actualMatch.Success -or -not $expectedMatch.Success) { return $false }
    return (Test-CoworkerSameExecutable -Actual $actualMatch.Groups[1].Value -Expected $expectedMatch.Groups[1].Value)
}

# Non-throwing counterpart of Assert-CoworkerNoReparsePointOnPath: the first link or junction on the path
# (leaf first), or '' when none. The risk report names it; nothing here refuses.
function Get-CoworkerReparseComponent {
    param([Parameter(Mandatory)] [string] $Path)
    $current = [IO.Path]::GetFullPath($Path)
    while ($current) {
        $item = Get-Item -LiteralPath $current -Force -ErrorAction SilentlyContinue
        # A reparse point without a link type (for example a cloud-sync placeholder) is not a link to report.
        if ($null -ne $item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -and $item.LinkType) { return $current }
        $current = Get-CoworkerParentDirectory -Path $current
    }
    return ''
}

# Non-blocking location findings. Each finding carries the message key and arguments the guided
# controller renders in its own language, plus the English message Install prints.
function New-CoworkerLocationRisk {
    param(
        [Parameter(Mandatory)] [string] $Location,
        [Parameter(Mandatory)] [string] $Key,
        [object[]] $Arguments = @(),
        [Parameter(Mandatory)] [string] $Message
    )
    return [pscustomobject]@{ Location = $Location; Key = $Key; Arguments = [object[]]$Arguments; Message = $Message }
}

function Test-CoworkerDestination {
    param(
        [Parameter(Mandatory)] [string] $AppRoot,
        [Parameter(Mandatory)] [string] $ConfigRoot,
        [Parameter(Mandatory)] [string] $MainSqlitePath,
        [Parameter(Mandatory)] [string] $IncumbentAppRoot,
        # Empty is allowed: no WORK_DIR root is checked for overlap; the WORK_DIR warning comes from Get-CoworkerMainDatabaseRisks.
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $IncumbentWorkDir,
        [AllowEmptyString()] [string] $IncumbentAppPort = '',
        [int] $CoworkerPort = $script:CoworkerPort,
        [bool] $PortInUse = $false,
        [long] $FreeBytes = 0,
        [long] $RequiredBytes = 0,
        [bool] $FreeBytesKnown = $true,
        [AllowEmptyCollection()] [string[]] $ExtraIncumbentRoots = @()
    )
    $failures = [System.Collections.Generic.List[string]]::new()
    $warnings = [System.Collections.Generic.List[object]]::new()
    if ([string]::IsNullOrWhiteSpace($AppRoot)) { $failures.Add('AppRoot is empty.') }
    if ([string]::IsNullOrWhiteSpace($ConfigRoot)) { $failures.Add('ConfigRoot is empty.') }
    if ([string]::IsNullOrWhiteSpace($MainSqlitePath)) { $failures.Add('MainSqlitePath is empty.') }
    if (-not (Test-CoworkerLocationsDisjoint $AppRoot $ConfigRoot)) {
        $failures.Add("AppRoot '$AppRoot' and ConfigRoot '$ConfigRoot' overlap.")
    }
    $incumbentRoots = @($IncumbentAppRoot, $IncumbentWorkDir) + @($ExtraIncumbentRoots | Where-Object { $_ })
    foreach ($incumbentRoot in $incumbentRoots) {
        if ([string]::IsNullOrWhiteSpace([string]$incumbentRoot)) { continue }
        foreach ($candidate in @($AppRoot, $ConfigRoot)) {
            if (-not (Test-CoworkerLocationsDisjoint $candidate ([string]$incumbentRoot))) {
                $failures.Add("'$candidate' is not disjoint from incumbent root '$incumbentRoot'.")
            }
        }
    }
    $portText = ([string]$IncumbentAppPort).Trim()
    $incumbentPort = 0
    if (-not $portText -or -not [int]::TryParse($portText, [ref]$incumbentPort) -or $incumbentPort -lt 1 -or $incumbentPort -gt 65535) {
        $failures.Add("Incumbent APP_PORT '$IncumbentAppPort' is missing or not a TCP port (1-65535).")
    }
    elseif ($incumbentPort -eq $CoworkerPort) {
        $failures.Add("Incumbent APP_PORT $incumbentPort equals the coworker port $CoworkerPort.")
    }
    if ($PortInUse) {
        $failures.Add("Coworker port $CoworkerPort is already in use.")
    }
    if (-not $FreeBytesKnown) {
        $warnings.Add((New-CoworkerLocationRisk -Location 'ConfigRoot' -Key 'loc.warn.freeSpaceUnknown' -Message 'Free space could not be measured.'))
    }
    elseif ($RequiredBytes -gt 0 -and $FreeBytes -lt $RequiredBytes) {
        $warnings.Add((New-CoworkerLocationRisk -Location 'ConfigRoot' -Key 'loc.warn.freeSpace' -Arguments @($FreeBytes, $RequiredBytes) `
                    -Message "Free space $FreeBytes bytes is below the $RequiredBytes bytes the coworker needs to stage the Main database; sync will wait until space is freed."))
    }
    $ok = ($failures.Count -eq 0)
    $first = if ($ok) { $null } else { $failures[0] }
    return [pscustomobject]@{ Ok = $ok; Failure = $first; Failures = @($failures); Warnings = @($warnings) }
}

# A firewall rule bound to an app package or to an owning principal admits only
# that app's or owner's traffic, so it can neither expose nor block this
# service. Windows reports an unbound package as an empty string.
function Test-CoworkerFirewallRuleBoundElsewhere {
    param([AllowNull()] [AllowEmptyString()] [string] $Package, [AllowNull()] [AllowEmptyString()] [string] $Owner)
    if (-not [string]::IsNullOrWhiteSpace($Package) -and $Package.Trim() -notin @('Any', '*')) { return $true }
    return (-not [string]::IsNullOrWhiteSpace($Owner))
}

function Test-CoworkerForeignExposure {
    param(
        [AllowEmptyCollection()] [object[]] $Rules = @(),
        [int] $Port = $script:CoworkerPort,
        [string] $OwnedRuleName = "$($script:CoworkerServiceName)-TCP$($script:CoworkerPort)",
        [string] $AllowedRemoteAddress = $script:CoworkerAllowedRemoteAddress,
        [string] $KeeperProgramPath = (Join-Path $script:CoworkerAppRoot 'cpa-usage-keeper.exe'),
        [string] $ServiceName = $script:CoworkerServiceName
    )
    $hits = [System.Collections.Generic.List[object]]::new()
    $allowedRanges = ConvertTo-CoworkerScopeRanges -Scope $AllowedRemoteAddress
    foreach ($rule in @($Rules)) {
        if ($null -eq $rule) { continue }
        $name = [string]$rule.Name
        if ([string]::Equals($name, $OwnedRuleName, [System.StringComparison]::Ordinal)) { continue }
        if ($rule.PSObject.Properties.Name -contains 'Owned' -and $rule.Owned -eq $true) { continue }
        $direction = [string]$rule.Direction
        if ($direction -and -not [string]::Equals($direction, 'Inbound', [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        $action = [string]$rule.Action
        if ($action -and -not [string]::Equals($action, 'Allow', [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        if ($rule.PSObject.Properties.Name -contains 'Enabled' -and $null -ne $rule.Enabled) {
            $enabled = $rule.Enabled
            if ($enabled -is [bool]) { if (-not $enabled) { continue } }
            elseif ([string]$enabled -notin @('True', 'true', '1')) { continue }
        }
        $proto = [string]$rule.Protocol
        if ($proto -and $proto -notmatch '^(?i)(tcp|6|any|0|256)$') { continue }
        # A rule bound to another binary or service admits no traffic to the
        # keeper. An absent or empty filter is unrestricted and stays in scope.
        $program = [string]$rule.Program
        if ($program -and $program -ne 'Any') {
            $expandedProgram = [Environment]::ExpandEnvironmentVariables($program)
            if (-not [string]::Equals($expandedProgram, $KeeperProgramPath, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        }
        $service = [string]$rule.Service
        if ($service -and $service -ne 'Any' -and
            -not [string]::Equals($service, $ServiceName, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        # A rule bound to an app package (Store/UWP) or owned by a principal only
        # applies to that app's or owner's traffic, never to this service.
        if (Test-CoworkerFirewallRuleBoundElsewhere -Package ([string]$rule.Package) -Owner ([string]$rule.Owner)) { continue }

        $localPort = $rule.LocalPort
        if ($null -eq $localPort -or ([string]($localPort) -join '').Trim() -eq '' -or (([string]$localPort).Trim() -match '^(?i)(any|\*)$')) {
            $portMatches = $true
        }
        else {
            $portMatches = $false
            $portUnparseable = $false
            foreach ($token in @($localPort)) {
                foreach ($piece in ("$token" -split ',')) {
                    $pt = $piece.Trim()
                    if (-not $pt) { continue }
                    if ($pt -match '^(\d+)-(\d+)$') {
                        if ($Port -ge [int]$Matches[1] -and $Port -le [int]$Matches[2]) { $portMatches = $true }
                    }
                    elseif ($pt -match '^\d+$') {
                        if ([int]$pt -eq $Port) { $portMatches = $true }
                    }
                    else {
                        $portUnparseable = $true
                    }
                }
            }
            if (-not $portMatches -and $portUnparseable) { $portMatches = $true }
            if (-not $portMatches) { continue }
        }

        $reasons = [System.Collections.Generic.List[string]]::new()
        $profileText = if ($null -ne $rule.Profile) { (@($rule.Profile) | ForEach-Object { "$_" }) -join ',' } else { '' }
        if ([string]::IsNullOrWhiteSpace($profileText)) {
            $reasons.Add('profile is missing or unparseable')
        }
        else {
            foreach ($p in ($profileText -split ',')) {
                $pt = $p.Trim()
                if (-not $pt) { $reasons.Add('profile is empty or unparseable'); break }
                if ($pt -notin $script:CoworkerFirewallProfiles) {
                    $reasons.Add("profile '$pt' is wider than Domain or Private")
                    break
                }
            }
        }
        $remoteVal = $rule.RemoteAddress
        $remoteTokens = @()
        if ($null -ne $remoteVal) { $remoteTokens = @($remoteVal) }
        if ($remoteTokens.Count -eq 0 -or (@($remoteTokens) | ForEach-Object { "$_" }) -join '' -eq '') {
            $reasons.Add('remote scope is missing or unparseable')
        }
        elseif ($null -eq $allowedRanges) {
            $reasons.Add('allowed remote scope is unparseable')
        }
        else {
            foreach ($token in $remoteTokens) {
                foreach ($piece in ("$token" -split ',')) {
                    $pt = $piece.Trim()
                    if (-not $pt) { $reasons.Add('remote scope is empty or unparseable'); break }
                    $range = ConvertTo-IPv4Range -Token $pt
                    if ($null -eq $range) { $reasons.Add("remote scope '$pt' is unparseable"); break }
                    $withinAllowed = $false
                    foreach ($allowedRange in $allowedRanges) {
                        if ($range.Start -ge $allowedRange.Start -and $range.End -le $allowedRange.End) { $withinAllowed = $true; break }
                    }
                    if (-not $withinAllowed) {
                        $reasons.Add("remote scope '$pt' is wider than $AllowedRemoteAddress")
                        break
                    }
                }
                if ($reasons.Count -gt 0) { break }
            }
        }
        if ($reasons.Count -gt 0) {
            $display = [string]$rule.DisplayName
            $hits.Add([pscustomobject]@{ Name = $name; DisplayName = $(if ($display) { $display } else { $name }); Reason = ($reasons -join '; ') })
        }
    }
    return [pscustomobject]@{ Exposed = ($hits.Count -gt 0); Hits = @($hits) }
}

# Builds rule descriptors from the live firewall for the pure evaluator.
# The installer's own rule is excluded by identity (Test-CoworkerFirewallRuleIdentity),
# so a drifted own rule is never reported as foreign; its correctness is judged
# separately by Test-CoworkerOwnedFirewallRuleCorrect. A same-named rule that
# fails the identity check is evaluated like any foreign rule.
function Get-CoworkerForeignExposure {
    param(
        [int] $Port = $script:CoworkerPort,
        [string] $AllowedRemoteAddress = $script:CoworkerAllowedRemoteAddress
    )
    $rules = @(Get-CoworkerActiveInboundRule -Action 'Allow')
    $descriptors = @()
    $filterIndex = New-CoworkerFirewallFilterIndex
    foreach ($rule in $rules) {
        $addrFilter = Get-CoworkerFirewallFilter -Rule $rule -Kind Address -FilterIndex $filterIndex
        $portFilter = Get-CoworkerFirewallFilter -Rule $rule -Kind Port -FilterIndex $filterIndex
        $appFilter = Get-CoworkerFirewallFilter -Rule $rule -Kind Application -FilterIndex $filterIndex
        $svcFilter = Get-CoworkerFirewallFilter -Rule $rule -Kind Service -FilterIndex $filterIndex
        $owned = Test-CoworkerFirewallRuleIdentity -Rule $rule -Port $Port
        $descriptors += [pscustomobject]@{
            Name          = $rule.Name
            Owned         = [bool]$owned
            Direction     = "$($rule.Direction)"
            Action        = "$($rule.Action)"
            Enabled       = $rule.Enabled
            Profile       = "$($rule.Profile)"
            Protocol      = if ($portFilter) { "$($portFilter.Protocol)" } else { '' }
            LocalPort     = if ($portFilter) { @($portFilter.LocalPort) } else { @() }
            RemoteAddress = if ($addrFilter) { @($addrFilter.RemoteAddress) } else { @() }
            Program       = if ($appFilter) { "$($appFilter.Program)" } else { '' }
            Service       = if ($svcFilter) { "$($svcFilter.Service)" } else { '' }
            Package       = if ($appFilter) { "$($appFilter.Package)" } else { '' }
            Owner         = "$($rule.Owner)"
            DisplayName   = "$($rule.DisplayName)"
        }
    }
    # Ownership travels on each descriptor; an empty owned name disables the
    # evaluator's name-only shortcut so a foreign-shaped namesake is evaluated.
    return Test-CoworkerForeignExposure -Rules $descriptors -Port $Port -OwnedRuleName '' -AllowedRemoteAddress $AllowedRemoteAddress
}

# One-line summary of foreign rules that admit the port beyond the declared
# scope: a count plus a few readable names. $null when nothing is wider.
function Format-CoworkerForeignExposureSummary {
    param(
        [Parameter(Mandatory)] $Result,
        [int] $Port = $script:CoworkerPort,
        [string] $AllowedRemoteAddress = $script:CoworkerAllowedRemoteAddress,
        [int] $MaxExamples = 3
    )
    $hits = @($Result.Hits)
    if ($hits.Count -eq 0) { return $null }
    $names = @($hits | Select-Object -First $MaxExamples | ForEach-Object {
        if ($_.PSObject.Properties.Name -contains 'DisplayName' -and $_.DisplayName) { "$($_.DisplayName)" } else { "$($_.Name)" }
    })
    $text = "$($hits.Count) other inbound Allow rule(s) not managed by this installer admit TCP $Port beyond Domain or Private/${AllowedRemoteAddress}: $($names -join ', ')"
    if ($hits.Count -gt $names.Count) { $text += " and $($hits.Count - $names.Count) more" }
    return "$text. They were left unchanged."
}

# Summary line for foreign rules, or $null when there are none. A failed listing
# is reported inside the line itself instead of throwing.
function Get-CoworkerForeignExposureNotice {
    param(
        [int] $Port = $script:CoworkerPort,
        [string] $AllowedRemoteAddress = $script:CoworkerAllowedRemoteAddress
    )
    try {
        $result = Get-CoworkerForeignExposure -Port $Port -AllowedRemoteAddress $AllowedRemoteAddress
        return (Format-CoworkerForeignExposureSummary -Result $result -Port $Port -AllowedRemoteAddress $AllowedRemoteAddress)
    }
    catch {
        return "Could not check other firewall rules for TCP ${Port}: $($_.Exception.Message)"
    }
}

# Other rules are the operator's business: report them, never block on them.
function Write-CoworkerForeignExposureWarning {
    param(
        [int] $Port = $script:CoworkerPort,
        [string] $AllowedRemoteAddress = $script:CoworkerAllowedRemoteAddress
    )
    $notice = Get-CoworkerForeignExposureNotice -Port $Port -AllowedRemoteAddress $AllowedRemoteAddress
    if ($notice) { Write-Warning $notice }
}

function ConvertFrom-ScQFailure {
    param([AllowNull()] [AllowEmptyString()] [string] $Text)
    $fail = { param($Message) [pscustomobject]@{ Ok = $false; Failure = $Message; ResetSeconds = $null; Actions = @(); HasTerminalNone = $false } }
    if ([string]::IsNullOrWhiteSpace($Text)) { return & $fail 'sc.exe qfailure returned no output.' }
    $actions = [System.Collections.Generic.List[object]]::new()
    $resetSeconds = $null
    $actionPattern = '(?i)\b(RESTART|REBOOT|RUN|NONE)\b(?:\s*-+\s*Delay\s*=\s*(\d+)\s*milliseconds\.?)?'
    foreach ($rawLine in ($Text -split "`r?`n")) {
        $line = $rawLine.Trim()
        if (-not $line) { continue }
        # sc.exe prints the label as 'RESET_PERIOD (in seconds)'.
        if ($line -match '(?i)^RESET_PERIOD(?:\s*\([^)]*\))?\s*:\s*(\d+)\s*$') {
            $resetSeconds = [int]$Matches[1]
            continue
        }
        if ($line -match '(?i)^(SERVICE_NAME|TYPE|REBOOT_MESSAGE|COMMAND_LINE)\s*:') { continue }
        $haystack = $line
        if ($line -match '(?i)^FAILURE_ACTIONS\s*:\s*(.*)$') { $haystack = $Matches[1] }
        foreach ($m in [regex]::Matches($haystack, $actionPattern)) {
            $token = $m.Groups[1].Value.ToUpperInvariant()
            $action = switch ($token) {
                'RESTART' { 'Restart' }
                'REBOOT' { 'Reboot' }
                'RUN' { 'Run' }
                default { 'None' }
            }
            $delay = $null
            if ($m.Groups[2].Success) { $delay = [int]$m.Groups[2].Value }
            $actions.Add([pscustomobject]@{ Action = $action; DelayMs = $delay })
        }
    }
    $actionArray = @($actions)
    if ($actionArray.Count -eq 0) { return & $fail 'sc.exe qfailure output contained no failure actions.' }
    $hasTerminalNone = ($actionArray[$actionArray.Count - 1].Action -eq 'None')
    if (-not $hasTerminalNone) {
        return [pscustomobject]@{ Ok = $false; Failure = 'Failure actions lack a terminal none action.'; ResetSeconds = $resetSeconds; Actions = $actionArray; HasTerminalNone = $false }
    }
    for ($i = 0; $i -lt $actionArray.Count - 1; $i++) {
        if ($actionArray[$i].Action -eq 'None') {
            return [pscustomobject]@{ Ok = $false; Failure = 'Failure action none must be terminal.'; ResetSeconds = $resetSeconds; Actions = $actionArray; HasTerminalNone = $true }
        }
    }
    return [pscustomobject]@{ Ok = $true; Failure = $null; ResetSeconds = $resetSeconds; Actions = $actionArray; HasTerminalNone = $true }
}

function Test-CoworkerScFailureShape {
    param(
        [Parameter(Mandatory)] $Parsed,
        [int] $ResetSeconds = 86400,
        [int[]] $RestartDelaysMs = @(10000, 30000)
    )
    if (-not $Parsed -or -not $Parsed.Ok) {
        $msg = if ($Parsed -and $Parsed.Failure) { $Parsed.Failure } else { 'failure actions could not be parsed' }
        return [pscustomobject]@{ Ok = $false; Failure = $msg }
    }
    if ($null -eq $Parsed.ResetSeconds -or [int]$Parsed.ResetSeconds -ne $ResetSeconds) {
        return [pscustomobject]@{ Ok = $false; Failure = "failure reset period is $($Parsed.ResetSeconds), expected $ResetSeconds" }
    }
    $actions = @($Parsed.Actions)
    if ($actions.Count -ne ($RestartDelaysMs.Count + 1)) {
        return [pscustomobject]@{ Ok = $false; Failure = "expected $($RestartDelaysMs.Count) restart actions then none, found $($actions.Count) action(s)" }
    }
    for ($i = 0; $i -lt $RestartDelaysMs.Count; $i++) {
        if ($actions[$i].Action -ne 'Restart' -or $null -eq $actions[$i].DelayMs -or [int]$actions[$i].DelayMs -ne $RestartDelaysMs[$i]) {
            return [pscustomobject]@{ Ok = $false; Failure = "failure action $i is not restart with delay $($RestartDelaysMs[$i])ms" }
        }
    }
    if ($actions[$actions.Count - 1].Action -ne 'None') {
        return [pscustomobject]@{ Ok = $false; Failure = 'failure actions lack a terminal none action' }
    }
    return [pscustomobject]@{ Ok = $true; Failure = $null }
}

# Parses the SCM's stored FailureActions registry value (a serialized
# SERVICE_FAILURE_ACTIONS: reset period, two pointer placeholders, action
# count, action-array offset, then 8-byte {type, delay} SC_ACTION records)
# into the same shape ConvertFrom-ScQFailure returns.
function ConvertFrom-ScFailureActionsBinary {
    param([AllowNull()] [byte[]] $Bytes)
    $fail = { param($Message) [pscustomobject]@{ Ok = $false; Failure = $Message; ResetSeconds = $null; Actions = @(); HasTerminalNone = $false } }
    $headerSize = 20
    if ($null -eq $Bytes -or $Bytes.Length -lt $headerSize) { return & $fail 'FailureActions value is missing or shorter than its header.' }
    $resetSeconds = [BitConverter]::ToUInt32($Bytes, 0)
    $count = [BitConverter]::ToUInt32($Bytes, 12)
    $offset = [BitConverter]::ToUInt32($Bytes, 16)
    if ($count -eq 0 -or $count -gt 64) { return & $fail "FailureActions declares $count action(s)." }
    if ($offset -ne $headerSize) { return & $fail "FailureActions action array offset is $offset, expected $headerSize." }
    if ($Bytes.Length -lt ($headerSize + 8 * $count)) { return & $fail 'FailureActions value is shorter than its declared action array.' }
    $actions = [System.Collections.Generic.List[object]]::new()
    for ($i = 0; $i -lt $count; $i++) {
        $type = [BitConverter]::ToUInt32($Bytes, $headerSize + 8 * $i)
        $delay = [BitConverter]::ToUInt32($Bytes, $headerSize + 8 * $i + 4)
        $action = switch ($type) {
            0 { 'None' }
            1 { 'Restart' }
            2 { 'Reboot' }
            3 { 'Run' }
            default { $null }
        }
        if (-not $action) { return & $fail "FailureActions action $i has unknown type $type." }
        $actions.Add([pscustomobject]@{ Action = $action; DelayMs = [int]$delay })
    }
    $actionArray = @($actions)
    for ($i = 0; $i -lt $actionArray.Count - 1; $i++) {
        if ($actionArray[$i].Action -eq 'None') {
            return [pscustomobject]@{ Ok = $false; Failure = 'Failure action none must be terminal.'; ResetSeconds = [int]$resetSeconds; Actions = $actionArray; HasTerminalNone = $true }
        }
    }
    $hasTerminalNone = ($actionArray[$actionArray.Count - 1].Action -eq 'None')
    if (-not $hasTerminalNone) {
        return [pscustomobject]@{ Ok = $false; Failure = 'Failure actions lack a terminal none action.'; ResetSeconds = [int]$resetSeconds; Actions = $actionArray; HasTerminalNone = $false }
    }
    return [pscustomobject]@{ Ok = $true; Failure = $null; ResetSeconds = [int]$resetSeconds; Actions = $actionArray; HasTerminalNone = $true }
}

# sc.exe qfailure is the primary proof, but it never prints a terminal NONE
# action. When it shows everything except that none, the SCM's stored
# FailureActions value decides: it is accepted only when its non-terminal
# actions and reset period equal what qfailure printed. A stored list without
# a terminal none still fails.
function Get-CoworkerServiceFailureActions {
    param([string] $ServiceName = $script:CoworkerServiceName)
    $saved = $PSNativeCommandUseErrorActionPreference
    $PSNativeCommandUseErrorActionPreference = $false
    try {
        $output = & sc.exe qfailure $ServiceName 2>&1 | Out-String
        $code = $LASTEXITCODE
    }
    catch {
        throw "sc.exe qfailure for $ServiceName could not run: $($_.Exception.Message)"
    }
    finally {
        $PSNativeCommandUseErrorActionPreference = $saved
    }
    if ($code -ne 0) {
        throw "sc.exe qfailure for $ServiceName failed with exit code $code"
    }
    $printed = ConvertFrom-ScQFailure -Text $output
    if ($printed.Ok -or $printed.HasTerminalNone -or @($printed.Actions).Count -eq 0) { return $printed }

    $serviceKey = "HKLM:\SYSTEM\CurrentControlSet\Services\$ServiceName"
    try {
        $bytes = (Get-ItemProperty -LiteralPath $serviceKey -Name 'FailureActions' -ErrorAction Stop).FailureActions
    }
    catch {
        return $printed
    }
    $stored = ConvertFrom-ScFailureActionsBinary -Bytes $bytes
    if (-not $stored.Ok -or $stored.ResetSeconds -ne $printed.ResetSeconds) { return $printed }
    $storedActions = @($stored.Actions)
    $printedActions = @($printed.Actions)
    if ($storedActions.Count -ne $printedActions.Count + 1) { return $printed }
    for ($i = 0; $i -lt $printedActions.Count; $i++) {
        if ($storedActions[$i].Action -ne $printedActions[$i].Action -or $storedActions[$i].DelayMs -ne $printedActions[$i].DelayMs) {
            return $printed
        }
    }
    return $stored
}

function Assert-CoworkerRegisteredService {
    param(
        [Parameter(Mandatory)] [string] $ExpectedPathName,
        [string] $ExpectedStartName = $script:CoworkerServiceIdentity
    )
    $svc = Get-CimInstance -ClassName Win32_Service -Filter "Name='$($script:CoworkerServiceName)'" -ErrorAction SilentlyContinue
    if (-not $svc) {
        throw 'Service was registered but SCM reports it missing — cannot verify registration; refusing to continue.'
    }
    if (-not $svc.PathName) {
        throw 'SCM returned no service binary path — cannot prove the registered WinSW path.'
    }
    if (-not (Test-CoworkerServicePathNameMatches -PathName ([string]$svc.PathName) -ExpectedPathName $ExpectedPathName)) {
        throw "Service PathName is '$($svc.PathName)' but must be the quoted WinSW path '$ExpectedPathName'."
    }
    if (-not $svc.StartName) {
        throw 'SCM returned no service account name — cannot prove the least-privilege identity.'
    }
    if ($svc.StartName -ne $ExpectedStartName) {
        throw "Service runs as '$($svc.StartName)' but must run as '$ExpectedStartName'."
    }
    return $svc
}

function Get-CoworkerAvailableFreeBytes {
    param([Parameter(Mandatory)] [string] $Path)
    $normalized = $Path -replace '/', '\'
    $root = [IO.Path]::GetPathRoot($normalized)
    if (-not $root) { return $null }
    try {
        $drive = [IO.DriveInfo]::new($root)
        return [long]$drive.AvailableFreeSpace
    }
    catch {
        return $null
    }
}

# ---------------------------------------------------------------------------
# Protected deployment state. These files live OUTSIDE the replaceable release
# folder, so an upgrade or rollback of scripts cannot silently widen or reset
# the approved exposure or erase the record of what a guided install created.
# ---------------------------------------------------------------------------
$script:CoworkerProtectedStateRoot = 'C:\ProgramData\CPAUsageKeeperCoworker'
$script:CoworkerNetworkScopePath = "$($script:CoworkerProtectedStateRoot)\network-scope.json"
$script:CoworkerOwnershipReceiptPath = "$($script:CoworkerProtectedStateRoot)\install-receipt.json"
$script:CoworkerDeploymentLocationsPath = "$($script:CoworkerProtectedStateRoot)\deployment-locations.json"
$script:CoworkerOwnerName = 'Manage-CoworkerKeeper'
# Keys the derive step overrides and the coworker-only keys it adds. The
# install script builds its hashtables from these names; a static contract test
# in Test-CoworkerGuidedDeployment.ps1 keeps both lists identical.
$script:CoworkerEnvOverrideKeys = @(
    'APP_HOST', 'APP_PORT', 'WORK_DIR', 'TLS_ENABLED', 'AUTH_ENABLED', 'LOGIN_PASSWORD',
    'CPA_BASE_URL', 'CPA_MANAGEMENT_KEY', 'CPA_REQUEST_LOG_ACCESS_ENABLED'
)
$script:CoworkerEnvOnlyKeys = @(
    'MAIN_SQLITE_PATH', 'SYNC_INTERVAL', 'SYNC_READ_OVERLAP', 'SYNC_STALE_AFTER', 'SYNC_REPAIR_LOOKBACK',
    'CREDIT_MANAGER_BASE_URL', 'CREDIT_MANAGER_ADMIN_KEY', 'PRICING_STALE_AFTER', 'COWORKER_REVALIDATE_INTERVAL',
    'CONNECTED_ACCOUNTS_PAGE_SIZE', 'CONNECTED_ACCOUNTS_MAX_PAGES', 'CONNECTED_ACCOUNTS_MAX_ACCOUNTS'
)

function Get-CoworkerEnvOverriddenKeyNames {
    return @($script:CoworkerEnvOverrideKeys) + @($script:CoworkerEnvOnlyKeys)
}

function ConvertTo-CoworkerIPv4Text {
    param([Parameter(Mandatory)] [double] $Value)
    $n = [uint32]$Value
    return '{0}.{1}.{2}.{3}' -f (($n -shr 24) -band 255), (($n -shr 16) -band 255), (($n -shr 8) -band 255), ($n -band 255)
}

# Approved scope grammar: a comma-separated list of IPv4 hosts, CIDR blocks and
# a-b ranges, plus the keyword 'private' for all RFC1918 space. Every entry must
# lie entirely inside RFC1918; public space, Any and empty input are refused.
# Entries are merged into a sorted set, so the canonical text depends only on
# the address set, never on how the operator spelled it.
$script:CoworkerPrivateScopeKeyword = 'private'
$script:CoworkerPrivateIPv4Blocks = @('10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16')
$script:CoworkerLegacyScopeMaxAddresses = 256

function Merge-CoworkerIPv4Ranges {
    param([AllowEmptyCollection()] [object[]] $Ranges = @())
    $sorted = @($Ranges | Sort-Object -Property @{ Expression = { [double]$_.Start } }, @{ Expression = { [double]$_.End } })
    $merged = [System.Collections.Generic.List[object]]::new()
    foreach ($range in $sorted) {
        if ($merged.Count -gt 0 -and [double]$range.Start -le ([double]$merged[$merged.Count - 1].End + 1)) {
            if ([double]$range.End -gt [double]$merged[$merged.Count - 1].End) {
                $merged[$merged.Count - 1] = @{ Start = [double]$merged[$merged.Count - 1].Start; End = [double]$range.End }
            }
        }
        else {
            $merged.Add(@{ Start = [double]$range.Start; End = [double]$range.End })
        }
    }
    return $merged.ToArray()
}

# Bare address for one host, base/prefix for an aligned power-of-two block,
# otherwise a-b.
function ConvertTo-CoworkerRangeText {
    param([Parameter(Mandatory)] [double] $Start, [Parameter(Mandatory)] [double] $End)
    $size = $End - $Start + 1
    if ($size -eq 1) { return ConvertTo-CoworkerIPv4Text $Start }
    # Exact doubling, not Log: floating-point Log is not exact for every power of two.
    $prefixBits = 32
    $block = [double]1
    while ($block -lt $size) { $block *= 2; $prefixBits-- }
    if ($block -eq $size -and ($Start % $size) -eq 0) {
        return "$(ConvertTo-CoworkerIPv4Text $Start)/$prefixBits"
    }
    return "$(ConvertTo-CoworkerIPv4Text $Start)-$(ConvertTo-CoworkerIPv4Text $End)"
}

function Test-CoworkerRangeIsPrivate {
    param([Parameter(Mandatory)] [double] $Start, [Parameter(Mandatory)] [double] $End)
    foreach ($block in $script:CoworkerPrivateIPv4Blocks) {
        $blockRange = ConvertTo-IPv4Range -Token $block
        if ($Start -ge $blockRange.Start -and $End -le $blockRange.End) { return $true }
    }
    return $false
}

function New-CoworkerNetworkScopeObject {
    param([Parameter(Mandatory)] [object[]] $Ranges)
    $merged = @(Merge-CoworkerIPv4Ranges -Ranges $Ranges)
    $texts = @($merged | ForEach-Object { ConvertTo-CoworkerRangeText -Start $_.Start -End $_.End })
    $count = [double]0
    foreach ($range in $merged) { $count += ($range.End - $range.Start + 1) }
    return [pscustomobject]@{
        Canonical  = ($texts -join ',')
        Tokens     = [string[]]$texts
        Ranges     = $merged
        RangeCount = $merged.Count
        Count      = [long]$count
        First      = ConvertTo-CoworkerIPv4Text $merged[0].Start
        Last       = ConvertTo-CoworkerIPv4Text $merged[$merged.Count - 1].End
        Start      = [double]$merged[0].Start
        End        = [double]$merged[$merged.Count - 1].End
    }
}

# Parses one list entry without the private-space floor. Used by the strict
# parser (which adds the floor) and by legacy-file reads.
function ConvertTo-CoworkerScopeEntry {
    param([Parameter(Mandatory)] [AllowEmptyString()] [string] $Text)
    $trimmed = $Text.Trim()
    if ($trimmed -eq '' -or $trimmed -ieq 'Any' -or $trimmed -eq '*') {
        throw "Scope '$trimmed' is refused: give IPv4 hosts, CIDR blocks or a-b ranges inside private space, or 'private'."
    }
    $range = ConvertTo-IPv4Range -Token $trimmed
    if ($null -eq $range) {
        throw "Scope '$trimmed' is not an IPv4 host, CIDR block, or a-b range."
    }
    return @{ Start = [double]$range.Start; End = [double]$range.End }
}

function ConvertTo-CoworkerNetworkScope {
    param([Parameter(Mandatory)] [AllowEmptyString()] [string] $Text)
    $entries = [System.Collections.Generic.List[object]]::new()
    foreach ($piece in ($Text -split ',')) {
        $trimmed = $piece.Trim()
        if ($trimmed -ieq $script:CoworkerPrivateScopeKeyword) {
            foreach ($block in $script:CoworkerPrivateIPv4Blocks) { $entries.Add((ConvertTo-CoworkerScopeEntry -Text $block)) }
            continue
        }
        $entry = ConvertTo-CoworkerScopeEntry -Text $trimmed
        if (-not (Test-CoworkerRangeIsPrivate -Start $entry.Start -End $entry.End)) {
            throw "Scope entry '$trimmed' is refused: only addresses inside 10.0.0.0/8, 172.16.0.0/12 or 192.168.0.0/16 are allowed."
        }
        $entries.Add($entry)
    }
    return New-CoworkerNetworkScopeObject -Ranges $entries.ToArray()
}

# Evaluator view of a scope string: 'Any' is the whole IPv4 space; a list is its
# merged ranges. No private floor, so foreign rules and legacy state evaluate
# exactly. Returns $null when any piece is unparseable.
function ConvertTo-CoworkerScopeRanges {
    param([Parameter(Mandatory)] [AllowEmptyString()] [string] $Scope)
    if ($Scope.Trim() -eq 'Any') { return , @(@{ Start = [double]0; End = [double]4294967295 }) }
    $ranges = [System.Collections.Generic.List[object]]::new()
    foreach ($piece in ($Scope -split ',')) {
        if (-not $piece.Trim()) { return $null }
        $range = ConvertTo-IPv4Range -Token $piece
        if ($null -eq $range) { return $null }
        $ranges.Add($range)
    }
    return , @(Merge-CoworkerIPv4Ranges -Ranges $ranges.ToArray())
}

# Firewall cmdlets take one address per array element.
function Get-CoworkerScopeTokens {
    param([Parameter(Mandatory)] [string] $Scope)
    if ($Scope.Trim() -eq 'Any') { return [string[]]@('Any') }
    return [string[]]@($Scope -split ',' | ForEach-Object { $_.Trim() })
}

# Compares the live rule's remote tokens to the approved scope as address sets:
# Windows may reorder tokens, report subnets in mask form, or merge ranges.
function Test-CoworkerRemoteAddressSetEqual {
    param(
        [AllowEmptyCollection()] [object[]] $Actual = @(),
        [Parameter(Mandatory)] [string] $Expected
    )
    $liveTokens = @($Actual | Where-Object { $null -ne $_ } | ForEach-Object { "$_" -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if ($liveTokens.Count -eq 0) { return $false }
    if ($Expected.Trim() -eq 'Any') { return ($liveTokens.Count -eq 1 -and $liveTokens[0] -ceq 'Any') }
    if ($liveTokens -contains 'Any') { return $false }
    $expectedRanges = ConvertTo-CoworkerScopeRanges -Scope $Expected
    $liveRanges = ConvertTo-CoworkerScopeRanges -Scope ($liveTokens -join ',')
    if ($null -eq $expectedRanges -or $null -eq $liveRanges) { return $false }
    $expectedText = (@($expectedRanges | ForEach-Object { ConvertTo-CoworkerRangeText -Start $_.Start -End $_.End })) -join ','
    $liveText = (@($liveRanges | ForEach-Object { ConvertTo-CoworkerRangeText -Start $_.Start -End $_.End })) -join ','
    return ($expectedText -ceq $liveText)
}

function Read-CoworkerProtectedNetworkScope {
    param([string] $Path = $script:CoworkerNetworkScopePath)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    if (Test-Path -LiteralPath $Path -PathType Container) {
        throw "Protected network scope path $Path is a directory."
    }
    Assert-CoworkerNoReparsePointOnPath -Path $Path
    try {
        $document = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8) | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        throw "Protected network scope $Path is not valid JSON. Refusing to guess the approved exposure."
    }
    if (($document.Schema -isnot [int] -and $document.Schema -isnot [long]) -or $document.Schema -notin @(1, 2) -or $document.Scope -isnot [string]) {
        throw "Protected network scope $Path has an unsupported shape. Refusing to guess the approved exposure."
    }
    if ($document.Schema -eq 1) {
        # Schema 1 is one entry of at most 256 addresses and may predate the
        # private-space floor; it is read as written so every script still loads.
        if ($document.Scope.Contains(',')) {
            throw "Protected network scope $Path has an unsupported shape. Refusing to guess the approved exposure."
        }
        $entry = ConvertTo-CoworkerScopeEntry -Text $document.Scope
        if (($entry.End - $entry.Start + 1) -gt $script:CoworkerLegacyScopeMaxAddresses) {
            throw "Protected network scope $Path has an unsupported shape. Refusing to guess the approved exposure."
        }
        $parsed = New-CoworkerNetworkScopeObject -Ranges @($entry)
    }
    else {
        $parsed = ConvertTo-CoworkerNetworkScope -Text $document.Scope
    }
    # Schema 1 files written by older releases keep an aligned a-b range as a-b.
    $legacyText = if ($document.Schema -eq 1 -and $document.Scope.Contains('-')) { "$($parsed.First)-$($parsed.Last)" } else { $parsed.Canonical }
    if ($parsed.Canonical -cne $document.Scope -and $legacyText -cne $document.Scope) {
        throw "Protected network scope $Path is not in canonical form. Re-approve the scope."
    }
    return $parsed
}

function Save-CoworkerProtectedNetworkScope {
    param(
        [Parameter(Mandatory)] [pscustomobject] $Scope,
        [string] $Path = $script:CoworkerNetworkScopePath
    )
    $ranges = ConvertTo-CoworkerScopeRanges -Scope $Scope.Canonical
    if ($null -eq $ranges -or $Scope.Canonical.Trim() -eq 'Any') {
        throw "Scope '$($Scope.Canonical)' cannot be saved as an approved network scope."
    }
    $parsed = New-CoworkerNetworkScopeObject -Ranges $ranges
    if ($parsed.Canonical -cne $Scope.Canonical) {
        throw "Scope '$($Scope.Canonical)' is not in canonical form."
    }
    # Single small scopes keep schema 1 so an older release can still read them.
    $schema = if ($parsed.RangeCount -eq 1 -and $parsed.Count -le $script:CoworkerLegacyScopeMaxAddresses) { 1 } else { 2 }
    New-CoworkerProtectedDirectory -Path (Split-Path -Path $Path -Parent) | Out-Null
    $json = [ordered]@{ Schema = $schema; Scope = $parsed.Canonical } | ConvertTo-Json -Compress
    Write-CoworkerProtectedText -Path $Path -Text $json
}

function Read-CoworkerOwnershipReceipt {
    param([string] $Path = $script:CoworkerOwnershipReceiptPath)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    if (Test-Path -LiteralPath $Path -PathType Container) {
        throw "Ownership receipt path $Path is a directory."
    }
    Assert-CoworkerNoReparsePointOnPath -Path $Path
    try {
        $receipt = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8) | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        throw "Ownership receipt $Path is not valid JSON. Do not remove artifacts until it is reconciled."
    }
    if ($receipt.Schema -ne 1 -or $receipt.Owner -cne $script:CoworkerOwnerName) {
        throw "Ownership receipt $Path has an unsupported owner or schema."
    }
    return $receipt
}

function Write-CoworkerOwnershipReceipt {
    param(
        [Parameter(Mandatory)] [hashtable] $Receipt,
        [string] $Path = $script:CoworkerOwnershipReceiptPath
    )
    New-CoworkerProtectedDirectory -Path (Split-Path -Path $Path -Parent) | Out-Null
    $document = [ordered]@{ Schema = 1; Owner = $script:CoworkerOwnerName }
    foreach ($key in $Receipt.Keys) { $document[$key] = $Receipt[$key] }
    Write-CoworkerProtectedText -Path $Path -Text (ConvertTo-Json -InputObject $document -Depth 6)
}

# Path helpers shared by the manager, the installer and the locations record. Moved unchanged
# from the manager so every script dot-sourcing this file gets one definition.
function Test-CoworkerOnWindows {
    return ($IsWindows -or $env:OS -eq 'Windows_NT')
}

# Offline fixtures run on non-Windows hosts. There the path check is only "rooted";
# on Windows the drive-letter or UNC requirement applies exactly as the installer does.
function Assert-CoworkerAbsoluteWindowsPath {
    param([Parameter(Mandatory)] [string] $Path, [Parameter(Mandatory)] [string] $Label)
    if (Test-CoworkerOnWindows) {
        $normalized = $Path -replace '/', '\'
        if ($normalized -notmatch '^[A-Za-z]:\\' -and $normalized -notmatch '^\\\\') {
            $message = "$Label must be a fully qualified path with a drive letter or UNC prefix."
            throw (New-CoworkerReasonException -Key 'loc.reason.pathNotFullyQualified' -Arguments @($Label) -Message $message)
        }
        return (Remove-CoworkerTrailingSeparator -FullPath ([IO.Path]::GetFullPath($normalized)))
    }
    if (-not [IO.Path]::IsPathRooted($Path)) {
        throw (New-CoworkerReasonException -Key 'loc.reason.pathNotAbsolute' -Arguments @($Label) -Message "$Label must be an absolute path.")
    }
    return (Remove-CoworkerTrailingSeparator -FullPath ([IO.Path]::GetFullPath($Path)))
}

function ConvertTo-CoworkerManagerPath {
    param([Parameter(Mandatory)] [string] $Path)
    $platformPath = if (Test-CoworkerOnWindows) { $Path -replace '/', '\' } else { $Path }
    return (Remove-CoworkerTrailingSeparator -FullPath ([IO.Path]::GetFullPath($platformPath)))
}

# The default Main database is app.db in the incumbent WORK_DIR, or '' when that WORK_DIR is not usable.
# A relative or malformed value is never resolved against the current folder.
function Get-CoworkerDefaultMainDatabasePath {
    param([Parameter(Mandatory)] $Entries)
    foreach ($key in $Entries.Keys) {
        if ($key -ieq 'WORK_DIR') {
            $usable = Get-CoworkerUsableWorkDir -Path ([string]$Entries[$key])
            if ($usable) { return (Join-Path $usable 'app.db') }
            return ''
        }
    }
    return ''
}

# Every location the guided install and the record accept is a local drive path. Refused before the
# shared absolute-path check, which accepts any UNC-looking path and stays unchanged for its other
# callers. Device prefixes are reported first; UNC forms (including \\localhost\C$) follow; 8.3
# short-name segments (PROGRA~1) are refused last because the long path names the same folder.
function Assert-CoworkerLocationPath {
    param([Parameter(Mandatory)] [AllowEmptyString()] [string] $Path, [Parameter(Mandatory)] [string] $Label)
    if ([string]::IsNullOrWhiteSpace($Path)) {
        throw (New-CoworkerReasonException -Key 'loc.reason.pathEmpty' -Arguments @($Label) -Message "$Label is empty. Enter a full path.")
    }
    $normalized = $Path -replace '/', '\'
    if ($normalized -match '^\\\\[?.]\\') {
        throw (New-CoworkerReasonException -Key 'loc.reason.pathDevicePrefix' -Arguments @($Label) `
                -Message "$Label must not use a device prefix (\\?\ or \\.\).")
    }
    if ($normalized -match '^\\\\') {
        throw (New-CoworkerReasonException -Key 'loc.reason.pathUnc' -Arguments @($Label) `
                -Message "$Label must not be a UNC path (\\server\share); use a local drive path.")
    }
    if (($normalized -split '\\') | Where-Object { $_ -match '~\d' }) {
        throw (New-CoworkerReasonException -Key 'loc.reason.pathShortName' -Arguments @($Label) `
                -Message "$Label must not contain an 8.3 short-name segment (for example PROGRA~1); use the long path.")
    }
    return Assert-CoworkerAbsoluteWindowsPath -Path $Path -Label $Label
}

# Lists the user-profile folders registered under the Windows ProfileList key. Empty off Windows. Callers wrap the call in @().
function Get-CoworkerProfileListPaths {
    $paths = @()
    $root = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList'
    if (Test-Path -LiteralPath $root) {
        $paths = @(Get-ChildItem -LiteralPath $root -ErrorAction Stop | ForEach-Object {
                $item = Get-ItemProperty -LiteralPath $_.PSPath -ErrorAction SilentlyContinue
                if ($item -and $item.ProfileImagePath) { [string]$item.ProfileImagePath }
            })
    }
    # Emitted one per item, not wrapped in a one-element array: a wrapped array reaches a pipeline as a single space-joined string.
    return $paths
}

# One ProfileList read per run. A failed read is returned as data, so the caller decides where it is reported.
function Get-CoworkerProfileListSnapshot {
    try { return [pscustomobject]@{ Known = $true; Paths = @(Get-CoworkerProfileListPaths); Reason = '' } }
    catch { return [pscustomobject]@{ Known = $false; Paths = @(); Reason = [string]$_.Exception.Message } }
}

# The finding for an unreadable ProfileList. A helper that reads the list alone reports it; a caller that
# shares one snapshot across helpers reports it once itself.
function Get-CoworkerProfileListRisk {
    param([Parameter(Mandatory)] [string] $Location, [Parameter(Mandatory)] [pscustomobject] $Snapshot)
    if ($Snapshot.Known) { return @() }
    return @(New-CoworkerInspectFailedRisk -Location $Location -Thing 'profileList' -Reason $Snapshot.Reason)
}

# ---------------------------------------------------------------------------
# Deployment locations record. The install writes the folders the operator approved
# (incumbent app, Main database, coworker data folder) to a protected file beside the
# network scope. Every script that dot-sources this file then uses those folders. Without a
# record the machine-wide and profile defaults apply.
# ---------------------------------------------------------------------------
$script:CoworkerDeploymentLocationNames = @('AppRoot', 'IncumbentAppRoot', 'IncumbentWorkDir', 'MainSqlitePath', 'ConfigRoot')
$script:CoworkerRecordDeleteRule = 'Delete deployment-locations.json only if no Coworker Keeper is installed; otherwise fix the cause above.'
$script:CoworkerConfigRootLeaf = '.cpa-usage-keeper-coworker'

# Hard checks only: syntax, a full local path, and a folder that is not a file. Owner, ACL, profile,
# name and links are warnings from Get-CoworkerAppRootRisks.
function Assert-CoworkerAppRootValue {
    param([Parameter(Mandatory)] [AllowEmptyString()] [string] $Path, [string] $Label = 'Coworker app folder')
    $canonical = Assert-CoworkerLocationPath -Path $Path -Label $Label
    if ((Test-Path -LiteralPath $canonical) -and -not (Test-Path -LiteralPath $canonical -PathType Container)) {
        throw (New-CoworkerReasonException -Key 'loc.reason.appNotFolder' -Message 'The coworker app folder path exists and is not a folder.')
    }
    return $canonical
}

# The SID of the account running the installer. Its own folders are not a risk to report.
function Get-CoworkerCurrentUserSid {
    return [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
}

# ACL facts for the folders that decide who can replace the service program. The chain starts at the app
# folder (or, when it does not exist yet, its nearest existing ancestor, which the new folder inherits from)
# and runs to the volume root. Windows only; off Windows there are no facts.
function Get-CoworkerAppRootAclFacts {
    param([Parameter(Mandatory)] [string] $Path)
    if (-not (Test-CoworkerOnWindows)) { return @() }
    $current = $Path
    $facts = [System.Collections.Generic.List[object]]::new()
    while ($current) {
        if (Test-Path -LiteralPath $current -PathType Container) {
            $aces = @((Get-Acl -LiteralPath $current).Access | ForEach-Object {
                    $sid = try { $_.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value } catch { [string]$_.IdentityReference }
                    [pscustomobject]@{
                        Sid = [string]$sid; Type = [string]$_.AccessControlType; Rights = [int64][int]$_.FileSystemRights
                        Inheritance = [int]$_.InheritanceFlags; Propagation = [int]$_.PropagationFlags
                    }
                })
            $ownerSid = try { (Get-Acl -LiteralPath $current).GetOwner([System.Security.Principal.SecurityIdentifier]).Value } catch { '' }
            $role = if ($facts.Count -gt 0) { 'Ancestor' } elseif ($current -ceq $Path) { 'Target' } else { 'Parent' }
            $facts.Add([pscustomobject]@{ Path = $current; Role = $role; Owner = [string]$ownerSid; Aces = $aces })
        }
        $next = [IO.Path]::GetDirectoryName($current)
        if ($next -ceq $current) { break }
        $current = $next
    }
    return $facts.ToArray()
}

# Pure decision over the facts. Only Allow rules for principals other than SYSTEM, Administrators,
# TrustedInstaller and CREATOR OWNER count. The target folder may carry no write, delete or permission
# rights for anyone else. The parent that the new folder inherits from may not hand those rights down
# (an inheritable Modify on a drive-root subfolder is the usual case) and may not let others delete or
# re-permission it. Every higher ancestor may not let others delete or re-permission it, because that
# would let them swap the folder chain.
function Test-CoworkerAppRootAclFacts {
    param(
        [AllowEmptyCollection()] [object[]] $Facts = @(),
        [string] $CurrentUserSid = ''
    )
    $trusted = @('S-1-5-18', 'S-1-5-32-544', 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464', 'S-1-3-0')
    if ($CurrentUserSid) { $trusted += $CurrentUserSid }
    $destructive = [int64](0x10000 -bor 0x40 -bor 0x40000 -bor 0x80000)
    $writing = [int64](0x2 -bor 0x4 -bor 0x40000000 -bor 0x10000000)
    foreach ($fact in @($Facts)) {
        # An owner can always re-permission the folder, whatever its DACL says.
        if ([string]$fact.Owner -notin ($trusted | Where-Object { $_ -cne 'S-1-3-0' })) {
            return [pscustomobject]@{ Ok = $false; Path = [string]$fact.Path; Sid = [string]$fact.Owner }
        }
        foreach ($ace in @($fact.Aces)) {
            if ($ace.Type -cne 'Allow' -or $ace.Sid -in $trusted) { continue }
            $rights = [int64]$ace.Rights
            $appliesToSelf = (([int]$ace.Propagation -band 2) -eq 0)
            $flowsToChildren = (([int]$ace.Inheritance -band 3) -ne 0)
            $violation = switch ($fact.Role) {
                'Target' { ($appliesToSelf -or $flowsToChildren) -and ($rights -band ($destructive -bor $writing)) }
                'Parent' { ($appliesToSelf -and ($rights -band $destructive)) -or ($flowsToChildren -and ($rights -band ($destructive -bor $writing))) }
                default { $appliesToSelf -and ($rights -band $destructive) }
            }
            if ($violation) {
                return [pscustomobject]@{ Ok = $false; Path = [string]$fact.Path; Sid = [string]$ace.Sid }
            }
        }
    }
    return [pscustomobject]@{ Ok = $true; Path = ''; Sid = '' }
}

function Test-CoworkerSqliteFileHeader {
    param([Parameter(Mandatory)] [string] $Path)
    $magic = [System.Text.Encoding]::ASCII.GetBytes("SQLite format 3`0")
    $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try {
        $buffer = [byte[]]::new($magic.Length)
        $read = $stream.Read($buffer, 0, $buffer.Length)
        if ($read -ne $magic.Length) { return $false }
        for ($index = 0; $index -lt $magic.Length; $index++) {
            if ($buffer[$index] -ne $magic[$index]) { return $false }
        }
        return $true
    }
    finally {
        $stream.Dispose()
    }
}

# Files the installer places in the app folder. A folder that already holds one of them under a
# non-standard name would be overwritten, so Assert-CoworkerNoForeignOverwrite refuses it.
$script:CoworkerInstallPayloadNames = @(
    'cpa-usage-keeper.exe', '.env', 'winsw.exe', 'coworker-deploy-parser.exe', 'winsw.xml'
) + $script:CoworkerManagedScriptNames

# Folders the coworker creates in its app folder. The foreign-overwrite refusal and the app folder report both read these.
$script:CoworkerAppRootCreatedNames = @('versions', 'pre-rollback-data')
# Rollback keeps a copy of each file or folder it replaces: the live name, this marker, and a stamp.
$script:CoworkerRollbackArchiveMarker = '.rollback-archive-'
$script:CoworkerRollbackArchivedNames = @('cpa-usage-keeper.exe', 'coworker-deploy-parser.exe', 'scripts')
# Every name the coworker may leave in its app folder. Other files there are reported, not refused.
$script:CoworkerAppRootKnownNames = @($script:CoworkerInstallPayloadNames) + $script:CoworkerAppRootCreatedNames + @(
    'acl-ledger.json', 'install-journal.txt', 'plugin-hold-intent.json'
)

# True for a name the coworker owns in its app folder: a known name, or a rollback copy of one of the archived names.
function Test-CoworkerAppRootKnownEntry {
    param([Parameter(Mandatory)] [string] $Name)
    if ($script:CoworkerAppRootKnownNames -ccontains $Name) { return $true }
    $markerAt = $Name.IndexOf($script:CoworkerRollbackArchiveMarker, [StringComparison]::Ordinal)
    if ($markerAt -lt 0) { return $false }
    return ($Name.Substring(0, $markerAt) -cin $script:CoworkerRollbackArchivedNames)
}

# English names of the probes a risk helper can fail to run. An inspection risk carries the key as its
# argument, so the guided controller renders the name in the operator's language (catalog loc.thing.<key>).
$script:CoworkerInspectThingText = @{
    appFolder         = 'the app folder'
    dataFolder        = 'the data folder'
    incumbentFolder   = 'the incumbent folder'
    mainDatabase      = 'the Main database'
    profileList       = 'the Windows ProfileList'
    appOwnerAcl       = 'the app folder owner and ACL'
    appContents       = 'the app folder contents'
    appLinks          = 'the app folder links'
    dataProfile       = 'the data folder profile'
    dataLinks         = 'the data folder links'
    mainLocation      = 'the Main database location'
    mainHeader        = 'the Main database header'
    mainFolder        = 'the Main database folder'
    mainLinks         = 'the Main database links'
    incumbentLinks    = 'the incumbent folder links'
}

# A probe that cannot run is reported, never thrown: the folder is still described and the operator sees
# which check could not be made. Thing is a key of $script:CoworkerInspectThingText; Reason is the underlying error.
function New-CoworkerInspectFailedRisk {
    param(
        [Parameter(Mandatory)] [string] $Location,
        [Parameter(Mandatory)] [string] $Thing,
        [AllowEmptyString()] [string] $Reason
    )
    if (-not $script:CoworkerInspectThingText.ContainsKey($Thing)) { throw "Unknown inspection thing '$Thing'." }
    $why = if ([string]::IsNullOrWhiteSpace($Reason)) { 'unknown error' } else { $Reason.Trim() }
    return New-CoworkerLocationRisk -Location $Location -Key 'loc.warn.inspectFailed' -Arguments @($Thing, $why) `
        -Message "Could not inspect $($script:CoworkerInspectThingText[$Thing]): $why"
}

# A link or junction on the path, or on the file itself, is a warning. Writers (app and data folders) go to its
# target; readers (incumbent folder and .env, Main database) read from it, so the catalog wording differs by key.
# Thing is the inspection key of the probe, used only when the link check itself fails.
function Get-CoworkerLinkRisk {
    param(
        [Parameter(Mandatory)] [string] $Location,
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [string] $Thing,
        [switch] $ReadsTarget
    )
    try {
        $reparse = Get-CoworkerReparseComponent -Path $Path
        if (-not $reparse) { return @() }
        if ($ReadsTarget) {
            return @(New-CoworkerLocationRisk -Location $Location -Key 'loc.warn.reparsePointRead' -Arguments @($reparse) `
                        -Message "$reparse is a symbolic link or junction; the coworker reads its target.")
        }
        return @(New-CoworkerLocationRisk -Location $Location -Key 'loc.warn.reparsePoint' -Arguments @($reparse) `
                    -Message "$reparse is a symbolic link or junction; the coworker files go to its target.")
    }
    catch {
        return @(New-CoworkerInspectFailedRisk -Location $Location -Thing $Thing -Reason $_.Exception.Message)
    }
}

# The coworker app folder holds the service program, so a folder that a standard user can write, delete or
# re-permission is reported. Leaf, profile, owner/ACL chain, links and foreign files are warnings: the
# operator chooses the folder, and nothing here refuses it. Each probe that fails becomes an inspection warning.
function Get-CoworkerAppRootRisks {
    param([Parameter(Mandatory)] [string] $Path, [pscustomobject] $ProfileSnapshot = $null)
    $risks = [System.Collections.Generic.List[object]]::new()
    $leaf = ($Path.TrimEnd('\', '/') -split '[\\/]')[-1]
    if ($leaf -cne $script:CoworkerAppRootLeaf) {
        $risks.Add((New-CoworkerLocationRisk -Location 'AppRoot' -Key 'loc.warn.appRootName' -Arguments @($script:CoworkerAppRootLeaf) `
                    -Message "The coworker app folder is not named $($script:CoworkerAppRootLeaf). Use a folder only the coworker uses: uninstall deletes the coworker files and its versions subfolder there."))
    }
    $profiles = if ($null -ne $ProfileSnapshot) { $ProfileSnapshot } else { Get-CoworkerProfileListSnapshot }
    if ($null -eq $ProfileSnapshot) { $risks.AddRange([object[]]@(Get-CoworkerProfileListRisk -Location 'AppRoot' -Snapshot $profiles)) }
    if (Test-CoworkerOnWindows) {
        try {
            $facts = @(Get-CoworkerAppRootAclFacts -Path $Path)
            $verdict = if ($facts.Count -eq 0) { [pscustomobject]@{ Ok = $false; Path = $Path; Sid = 'unknown' } } else { Test-CoworkerAppRootAclFacts -Facts $facts -CurrentUserSid (Get-CoworkerCurrentUserSid) }
            if (-not $verdict.Ok) {
                $principal = switch ($verdict.Sid) {
                    'S-1-5-32-545' { 'Users' }
                    'S-1-5-11' { 'Authenticated Users' }
                    'S-1-1-0' { 'Everyone' }
                    default { try { ([System.Security.Principal.SecurityIdentifier]::new($verdict.Sid)).Translate([System.Security.Principal.NTAccount]).Value } catch { $verdict.Sid } }
                }
                $risks.Add((New-CoworkerLocationRisk -Location 'AppRoot' -Key 'loc.warn.appRootAcl' -Arguments @($verdict.Path, $principal) `
                            -Message "$($verdict.Path) lets $principal write, delete or change permissions. They could replace the coworker service program and its scripts, gaining the coworker service's access (CPA management key, read access to the Main database) and, if an administrator later runs a script from this folder, administrator rights."))
            }
        }
        catch { $risks.Add((New-CoworkerInspectFailedRisk -Location 'AppRoot' -Thing 'appOwnerAcl' -Reason $_.Exception.Message)) }
    }
    $risks.AddRange([object[]]@(Get-CoworkerLinkRisk -Location 'AppRoot' -Path $Path -Thing 'appLinks'))
    try {
        if (Test-Path -LiteralPath $Path -PathType Container) {
            $foreignEntries = @(Get-ChildItem -LiteralPath $Path -Force | Where-Object { -not (Test-CoworkerAppRootKnownEntry -Name $_.Name) })
            if ($foreignEntries.Count -gt 0) {
                $risks.Add((New-CoworkerLocationRisk -Location 'AppRoot' -Key 'loc.warn.appRootNotEmpty' -Arguments @($Path) `
                            -Message "$Path already holds other files; the coworker installs beside them."))
            }
        }
    }
    catch { $risks.Add((New-CoworkerInspectFailedRisk -Location 'AppRoot' -Thing 'appContents' -Reason $_.Exception.Message)) }
    return $risks.ToArray()
}

function Get-CoworkerConfigRootRisks {
    param([Parameter(Mandatory)] [string] $Path, [pscustomobject] $ProfileSnapshot = $null)
    $risks = [System.Collections.Generic.List[object]]::new()
    $leaf = [IO.Path]::GetFileName($Path.TrimEnd('\', '/'))
    if ($leaf -cne $script:CoworkerConfigRootLeaf) {
        $risks.Add((New-CoworkerLocationRisk -Location 'ConfigRoot' -Key 'loc.warn.configRootName' -Arguments @($script:CoworkerConfigRootLeaf) `
                    -Message "The data folder is not named $($script:CoworkerConfigRootLeaf). Remove with purge will refuse to delete it; delete it yourself if needed."))
    }
    $profiles = if ($null -ne $ProfileSnapshot) { $ProfileSnapshot } else { Get-CoworkerProfileListSnapshot }
    if ($null -eq $ProfileSnapshot) { $risks.AddRange([object[]]@(Get-CoworkerProfileListRisk -Location 'ConfigRoot' -Snapshot $profiles)) }
    $parent = Get-CoworkerParentPath $Path
    if ($Path.TrimEnd('\', '/') -match '^[A-Za-z]:$') {
        $risks.Add((New-CoworkerLocationRisk -Location 'ConfigRoot' -Key 'loc.warn.configRootVolumeRoot' `
                    -Message 'The data folder is a drive root; the coworker service gets Modify on the whole drive.'))
    }
    elseif ((Test-CoworkerOnWindows) -and $profiles.Known -and $parent) {
        try {
            $parentKey = ConvertTo-CoworkerComparablePath $parent
            $profileKeys = @($profiles.Paths | ForEach-Object { ConvertTo-CoworkerComparablePath ([string]$_) })
            if ($parentKey -notin $profileKeys) {
                $risks.Add((New-CoworkerLocationRisk -Location 'ConfigRoot' -Key 'loc.warn.configRootNotProfile' `
                            -Message "The data folder is not directly inside a Windows user profile. The coworker service gets Modify on it; other local users' access to the coworker database, logs and backups depends on that folder's permissions."))
            }
        }
        catch { $risks.Add((New-CoworkerInspectFailedRisk -Location 'ConfigRoot' -Thing 'dataProfile' -Reason $_.Exception.Message)) }
    }
    $risks.AddRange([object[]]@(Get-CoworkerLinkRisk -Location 'ConfigRoot' -Path $Path -Thing 'dataLinks'))
    return $risks.ToArray()
}

# The Main database is read only, so location risks warn; the hard rules (an existing file, not the
# coworker database, not inside the coworker folders) stay in the install and guided checks.
function Get-CoworkerMainDatabaseRisks {
    param([Parameter(Mandatory)] [string] $Path, [AllowEmptyString()] [string] $IncumbentWorkDir = '', [pscustomobject] $ProfileSnapshot = $null)
    $risks = [System.Collections.Generic.List[object]]::new()
    $profiles = if ($null -ne $ProfileSnapshot) { $ProfileSnapshot } else { Get-CoworkerProfileListSnapshot }
    if ($null -eq $ProfileSnapshot) { $risks.AddRange([object[]]@(Get-CoworkerProfileListRisk -Location 'MainDatabase' -Snapshot $profiles)) }
    $workDir = Get-CoworkerUsableWorkDir -Path ([string]$IncumbentWorkDir)
    if (-not $workDir) {
        $risks.Add((New-CoworkerLocationRisk -Location 'MainDatabase' -Key 'loc.warn.workDirUnknown' `
                    -Message 'WORK_DIR in the Main Keeper .env is not set or not a full local path, so the Main database cannot be found automatically; enter its full path.'))
    }
    else {
        try {
            if (-not (Test-CoworkerPathWithin -Child (Get-CoworkerPhysicalPath $Path) -Parent (Get-CoworkerPhysicalPath $workDir))) {
                $risks.Add((New-CoworkerLocationRisk -Location 'MainDatabase' -Key 'loc.warn.mainOutsideWorkDir' `
                            -Message 'The Main database is outside the Main Keeper WORK_DIR; the coworker may read a copy the Main Keeper does not use.'))
            }
        }
        catch { $risks.Add((New-CoworkerInspectFailedRisk -Location 'MainDatabase' -Thing 'mainLocation' -Reason $_.Exception.Message)) }
    }
    $risks.AddRange([object[]]@(Get-CoworkerLinkRisk -Location 'MainDatabase' -Path $Path -Thing 'mainLinks' -ReadsTarget))
    try {
        if ((Test-Path -LiteralPath $Path -PathType Leaf) -and -not (Test-CoworkerSqliteFileHeader -Path $Path)) {
            $risks.Add((New-CoworkerLocationRisk -Location 'MainDatabase' -Key 'loc.warn.mainNotSqlite' `
                        -Message 'The Main database file does not start with the SQLite header; the coworker will not be able to sync from it.'))
        }
    }
    catch { $risks.Add((New-CoworkerInspectFailedRisk -Location 'MainDatabase' -Thing 'mainHeader' -Reason $_.Exception.Message)) }
    try {
        $databaseFolderKey = ConvertTo-CoworkerComparablePath (Split-Path -Parent (Get-CoworkerPhysicalPath $Path))
        $profilePaths = if ($profiles.Known) { @($profiles.Paths) } else { @() }
        $sharedDirectories = @([IO.Path]::GetPathRoot($Path), $env:SystemRoot, $env:ProgramFiles, $env:ProgramData) + $profilePaths
        foreach ($shared in $sharedDirectories) {
            $sharedKey = ConvertTo-CoworkerComparablePath ([string]$shared)
            if ($sharedKey -and $sharedKey -eq $databaseFolderKey) {
                $risks.Add((New-CoworkerLocationRisk -Location 'MainDatabase' -Key 'loc.warn.mainProtectedFolder' `
                            -Message 'The Main database is directly in a shared Windows folder (drive root, user profile, Windows, Program Files or ProgramData); the coworker service gets read access to every file directly in it.'))
                break
            }
        }
    }
    catch { $risks.Add((New-CoworkerInspectFailedRisk -Location 'MainDatabase' -Thing 'mainFolder' -Reason $_.Exception.Message)) }
    return $risks.ToArray()
}

# The folder and its .env are probed through the shared link check. A link on the folder also makes .env
# resolve through it, so that link is reported once, under the folder. A failed probe is reported once too.
function Get-CoworkerIncumbentRisks {
    param([Parameter(Mandatory)] [string] $Path)
    $folderRisks = @(Get-CoworkerLinkRisk -Location 'IncumbentAppRoot' -Path $Path -Thing 'incumbentLinks' -ReadsTarget)
    if ($folderRisks.Key -ccontains 'loc.warn.inspectFailed') { return $folderRisks }
    $envRisks = @(Get-CoworkerLinkRisk -Location 'IncumbentAppRoot' -Path ([IO.Path]::Combine($Path, '.env')) -Thing 'incumbentLinks' -ReadsTarget)
    if ($envRisks.Count -gt 0 -and $folderRisks.Count -gt 0 -and $envRisks[0].Key -ceq 'loc.warn.reparsePointRead' `
            -and $envRisks[0].Arguments[0] -ceq $folderRisks[0].Arguments[0]) {
        $envRisks = @()
    }
    return @($folderRisks) + @($envRisks)
}

# Hard stop for a non-standard folder that already holds files or folders the install would overwrite,
# delete or adopt. A standard-named folder is the coworker's own. The record naming the folder is the
# reinstall-after-uninstall case and passes.
function Assert-CoworkerNoForeignOverwrite {
    param([AllowEmptyString()] [string] $AppRoot, [AllowEmptyString()] [string] $ConfigRoot)
    $record = Read-CoworkerDeploymentLocations
    $recordedAppRoot = if ($null -ne $record) { ConvertTo-CoworkerComparablePath $record.AppRoot } else { '' }
    $recordedConfigRoot = if ($null -ne $record) { ConvertTo-CoworkerComparablePath $record.ConfigRoot } else { '' }

    if ($AppRoot -and [IO.Path]::GetFileName($AppRoot.TrimEnd('\', '/')) -cne $script:CoworkerAppRootLeaf -and
        (Test-Path -LiteralPath $AppRoot -PathType Container) -and
        (ConvertTo-CoworkerComparablePath $AppRoot) -ne $recordedAppRoot) {
        $foreignName = @(
            foreach ($name in $script:CoworkerInstallPayloadNames) {
                if (Test-Path -LiteralPath (Join-Path $AppRoot $name)) { $name }
            }
            foreach ($name in $script:CoworkerAppRootCreatedNames) {
                if (Test-Path -LiteralPath (Join-Path $AppRoot $name) -PathType Container) { $name }
            }
        ) | Select-Object -First 1
        if ($foreignName) {
            throw (New-CoworkerReasonException -Key 'loc.reason.appRootForeignFile' -Arguments @($AppRoot, $foreignName) `
                    -Message "The folder $AppRoot already holds $foreignName, which this installer did not create; installing would overwrite it and uninstall would delete it. Choose an empty folder or move that item.")
        }
    }
    if ($ConfigRoot -and [IO.Path]::GetFileName($ConfigRoot.TrimEnd('\', '/')) -cne $script:CoworkerConfigRootLeaf -and
        (Test-Path -LiteralPath $ConfigRoot -PathType Container) -and
        (ConvertTo-CoworkerComparablePath $ConfigRoot) -ne $recordedConfigRoot) {
        foreach ($name in @('app.db', 'app.db-wal', 'app.db-shm')) {
            if (Test-Path -LiteralPath (Join-Path $ConfigRoot $name)) {
                throw (New-CoworkerReasonException -Key 'loc.reason.configRootForeignDb' -Arguments @($ConfigRoot, $name) `
                        -Message "The folder $ConfigRoot already holds $name, which this installer did not create; the keeper would adopt and migrate it. Choose an empty folder or move that file.")
            }
        }
    }
}

# Hard stop: the folder cannot be created on a drive that is not there.
function Assert-CoworkerDriveAvailable {
    param([Parameter(Mandatory)] [string] $Path)
    $root = [IO.Path]::GetPathRoot([IO.Path]::GetFullPath($Path))
    if ([string]::IsNullOrEmpty($root) -or -not (Test-Path -LiteralPath $root)) {
        throw (New-CoworkerReasonException -Key 'loc.reason.driveMissing' -Arguments @($root) -Message "Drive $root is not available.")
    }
}

# Default app folder for a given Main Keeper folder: a sibling folder named like the app leaf, so a CPA
# installed in a custom place keeps its coworker beside it. Falls back to the machine default when the
# sibling is not a hard-valid folder or draws an app folder warning, so the default stays the safer choice.
function Get-CoworkerDefaultAppRootFor {
    param([AllowEmptyString()] [string] $IncumbentAppRoot)
    if ([string]::IsNullOrWhiteSpace($IncumbentAppRoot)) { return $script:CoworkerDefaultAppRoot }
    $parent = Get-CoworkerParentPath $IncumbentAppRoot
    if (-not $parent) { return $script:CoworkerDefaultAppRoot }
    $candidate = "$($parent.TrimEnd('\'))\$($script:CoworkerAppRootLeaf)"
    try { $canonical = Assert-CoworkerAppRootValue -Path $candidate }
    catch { return $script:CoworkerDefaultAppRoot }
    if (@(Get-CoworkerAppRootRisks -Path $candidate).Count -gt 0) { return $script:CoworkerDefaultAppRoot }
    return $canonical
}

function Assert-CoworkerCanonicalRecordedPath {
    param([AllowEmptyString()] [string] $Value, [string] $Name, [string] $Source)
    $canonical = Assert-CoworkerLocationPath -Path $Value -Label "Deployment locations $Name in $Source"
    if ($canonical -cne $Value) {
        throw "Deployment locations $Source has $Name in a non-canonical form. Refusing to use it."
    }
}

# Shared by Read and Write. The coworker never follows a recorded path into its own roots or
# into another folder it does not own, so every check here fails closed.
function Assert-CoworkerDeploymentLocationValues {
    param(
        [Parameter(Mandatory)] [hashtable] $Locations,
        [Parameter(Mandatory)] [string] $Source
    )
    foreach ($name in $script:CoworkerDeploymentLocationNames) {
        if ($Locations[$name] -isnot [string]) {
            throw "Deployment locations $Source has no text value for $name. Refusing to guess the recorded locations."
        }
    }
    foreach ($name in @('AppRoot', 'IncumbentAppRoot', 'MainSqlitePath', 'ConfigRoot')) {
        Assert-CoworkerCanonicalRecordedPath -Value $Locations[$name] -Name $name -Source $Source
    }
    if ($Locations.IncumbentWorkDir -cne '') {
        Assert-CoworkerCanonicalRecordedPath -Value $Locations.IncumbentWorkDir -Name 'IncumbentWorkDir' -Source $Source
    }
    try { Assert-CoworkerAppRootValue -Path $Locations.AppRoot -Label "Deployment locations AppRoot in $Source" | Out-Null }
    catch {
        throw "Deployment locations $Source names AppRoot '$($Locations.AppRoot)', which cannot be used: $($_.Exception.Message) Refusing to use it. $($script:CoworkerRecordDeleteRule)"
    }
    if (-not (Test-CoworkerLocationsDisjoint -A $Locations.AppRoot -B $script:CoworkerProtectedStateRoot)) {
        throw "Deployment locations $Source has AppRoot '$($Locations.AppRoot)' overlapping the protected state folder. The coworker's own roots must stay apart."
    }
    $mainDatabaseFolder = if ($Locations.MainSqlitePath) { [IO.Path]::GetDirectoryName($Locations.MainSqlitePath) } else { '' }
    foreach ($foreign in @($Locations.IncumbentWorkDir, $mainDatabaseFolder)) {
        if ($foreign -and -not (Test-CoworkerLocationsDisjoint -A $Locations.AppRoot -B $foreign)) {
            throw "Deployment locations $Source has AppRoot '$($Locations.AppRoot)' overlapping '$foreign'. The coworker's own roots must stay apart."
        }
    }
    foreach ($root in @($Locations.ConfigRoot, $Locations.IncumbentAppRoot)) {
        foreach ($ownRoot in @($Locations.AppRoot, $script:CoworkerProtectedStateRoot)) {
            if (-not (Test-CoworkerLocationsDisjoint -A $root -B $ownRoot)) {
                throw "Deployment locations $Source has '$root' overlapping '$ownRoot'. The coworker's own roots must stay apart."
            }
        }
    }
}

# The record is trusted only from a folder that admin/SYSTEM alone can change. Checked before the
# record is read, and only on Windows where the ACL can be inspected.
function Assert-CoworkerDeploymentRecordFolderProtected {
    param([Parameter(Mandatory)] [string] $Path)
    if (-not (Test-CoworkerOnWindows)) { return }
    $folder = Split-Path -Parent $Path
    try { Assert-CoworkerProtectedDirectoryAtPath -Path $folder }
    catch {
        throw "Protected state folder $folder is not admin/SYSTEM-only: $($_.Exception.Message) Fix: restore SYSTEM and Administrators-only permissions on that folder, then re-run; do not edit the record by hand. $($script:CoworkerRecordDeleteRule)"
    }
}

# Returns $null when no record exists. Any record that is present but unusable throws, so the
# loader fails closed rather than falling back to defaults.
function Read-CoworkerDeploymentLocations {
    param([string] $Path = $script:CoworkerDeploymentLocationsPath)
    if (-not (Test-Path -LiteralPath $Path)) {
        if ($null -ne (Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue)) {
            throw "Deployment locations record $Path is a broken link. Refusing to guess the recorded locations. Fix: repair or remove the link so it names a real record, then re-run. $($script:CoworkerRecordDeleteRule)"
        }
        return $null
    }
    if (Test-Path -LiteralPath $Path -PathType Container) {
        throw "Deployment locations record $Path is a directory. Refusing to guess the recorded locations. Fix: remove the directory at that path, then re-run. $($script:CoworkerRecordDeleteRule)"
    }
    Assert-CoworkerDeploymentRecordFolderProtected -Path $Path
    Assert-CoworkerNoReparsePointOnPath -Path $Path
    try {
        $document = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8) | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        throw "Deployment locations record $Path is not valid JSON. Refusing to guess the recorded locations. Fix: repair the JSON in that file, then re-run. $($script:CoworkerRecordDeleteRule)"
    }
    if ($document.Schema -ne 1 -or $document.Owner -cne $script:CoworkerOwnerName) {
        throw "Deployment locations record $Path has an unsupported owner or schema. Refusing to guess the recorded locations. Fix: restore the record written by the Coworker Keeper install, then re-run. $($script:CoworkerRecordDeleteRule)"
    }
    $locations = @{}
    foreach ($name in $script:CoworkerDeploymentLocationNames) { $locations[$name] = $document.$name }
    Assert-CoworkerDeploymentLocationValues -Locations $locations -Source $Path
    return $locations
}

# Validates before anything is created, so a refused write leaves no file or folder behind.
function Write-CoworkerDeploymentLocations {
    param(
        [Parameter(Mandatory)] [hashtable] $Locations,
        [string] $Path = $script:CoworkerDeploymentLocationsPath
    )
    Assert-CoworkerDeploymentLocationValues -Locations $Locations -Source $Path
    New-CoworkerProtectedDirectory -Path (Split-Path -Path $Path -Parent) | Out-Null
    $document = [ordered]@{ Schema = 1; Owner = $script:CoworkerOwnerName }
    foreach ($name in $script:CoworkerDeploymentLocationNames) { $document[$name] = $Locations[$name] }
    Write-CoworkerProtectedText -Path $Path -Text (ConvertTo-Json -InputObject $document -Depth 3)
}

# Without a record, the defaults apply and the WORK_DIR and Main database stay unknown until a
# guided install writes one. With a record, every value in it is authoritative.
function Import-CoworkerDeploymentLocations {
    param([string] $Path = $script:CoworkerDeploymentLocationsPath)
    $record = Read-CoworkerDeploymentLocations -Path $Path
    if ($null -eq $record) {
        $script:CoworkerAppRoot = $script:CoworkerDefaultAppRoot
        $script:IncumbentAppRoot = $script:CoworkerDefaultIncumbentAppRoot
        $script:CoworkerConfigRoot = $script:CoworkerDefaultConfigRoot
        $script:IncumbentWorkDir = ''
        $script:CoworkerMainSqlitePath = ''
        $script:CoworkerLocationsFromRecord = $false
        return
    }
    $script:CoworkerAppRoot = $record.AppRoot
    $script:IncumbentAppRoot = $record.IncumbentAppRoot
    $script:CoworkerConfigRoot = $record.ConfigRoot
    $script:IncumbentWorkDir = $record.IncumbentWorkDir
    $script:CoworkerMainSqlitePath = $record.MainSqlitePath
    $script:CoworkerLocationsFromRecord = $true
}

# Every path the coworker must never purge or treat as a source: the incumbent app folder, its
# WORK_DIR, the folder holding its Main database, and the per-user .cpa-usage-keeper folder.
function Get-CoworkerIncumbentForbiddenRoots {
    $candidates = @($script:IncumbentAppRoot, $script:IncumbentWorkDir)
    if ($script:CoworkerMainSqlitePath) {
        $candidates += [IO.Path]::GetDirectoryName($script:CoworkerMainSqlitePath)
    }
    $userProfileFolder = [Environment]::GetFolderPath('UserProfile')
    if ($userProfileFolder) { $candidates += Join-Path $userProfileFolder '.cpa-usage-keeper' }
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $roots = [System.Collections.Generic.List[string]]::new()
    foreach ($candidate in $candidates) {
        if ([string]::IsNullOrWhiteSpace($candidate)) { continue }
        if ($seen.Add($candidate)) { $roots.Add($candidate) }
    }
    return $roots.ToArray()
}

function Assert-CoworkerLocationsResolved {
    if ([string]::IsNullOrEmpty($script:CoworkerConfigRoot)) {
        throw 'The coworker data folder could not be determined: the user profile is not available.'
    }
}

# Called once at dot-source end — the grammar check needs ConvertTo-IPv4Range,
# which is defined above, so it cannot run earlier in this file.
if ($script:CoworkerAllowedRemoteAddress -ne 'Any') {
    $scopeProbe = ConvertTo-CoworkerScopeRanges -Scope $script:CoworkerAllowedRemoteAddress
    if ($null -eq $scopeProbe) {
        throw "CoworkerAllowedRemoteAddress '$($script:CoworkerAllowedRemoteAddress)' is not a parseable IPv4 address, range, or CIDR list — only 'Any' or comma-separated valid IPv4 spellings are supported."
    }
}

# An approved scope persisted by a guided install overrides the release default
# for every consumer that dot-sources this file: registration, firewall probes,
# deployment gates, upgrade and rollback. Absent file keeps the direct-CLI default.
$persistedScope = Read-CoworkerProtectedNetworkScope
if ($null -ne $persistedScope) {
    $script:CoworkerAllowedRemoteAddress = $persistedScope.Canonical
}

# The approved locations written by a guided install override the defaults for every consumer
# that dot-sources this file. A malformed record throws here, so every script fails closed.
Import-CoworkerDeploymentLocations

# ---------------------------------------------------------------------------
# Removal decisions. Pure functions decide from facts the caller already read, so the
# uninstall script gathers facts and acts only on the result, and tests exercise the rules
# with inert fixtures. Nothing here changes the host.
# ---------------------------------------------------------------------------

# Boundary: the <id> element of the installed winsw.xml, or '' when absent or unreadable.
function Get-CoworkerWinSwIdentifier {
    param([Parameter(Mandatory)] [string] $AppRoot)
    $path = Join-Path $AppRoot 'winsw.xml'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return '' }
    try {
        $document = [xml]([IO.File]::ReadAllText($path, [Text.Encoding]::UTF8))
        return [string]$document.service.id
    }
    catch { return '' }
}

# Boundary: SCM registration facts for the coworker service. Returns $null when SCM holds no
# record. Throws when the record cannot be read, so the caller refuses instead of guessing.
function Get-CoworkerServiceRegistration {
    $service = Get-CimInstance -ClassName Win32_Service -Filter "Name='$($script:CoworkerServiceName)'" -ErrorAction Stop
    if (-not $service) { return $null }
    return [pscustomobject]@{ PathName = [string]$service.PathName; StartName = [string]$service.StartName }
}

# Pure. A direct uninstall may touch the service only with proof that it is this installation's
# service. Presence is the Test-CoworkerServicePresence result, or 'Indeterminate' when that probe
# threw. Registration is the Get-CoworkerServiceRegistration record, or $null when none was read.
# RemovalStep is the step of an unfinished removal for this installation, or '' when there is none.
function Test-CoworkerServiceOwnershipProof {
    param(
        [Parameter(Mandatory)] [ValidateSet('Absent', 'Present', 'PendingDeletion', 'Indeterminate')] [string] $Presence,
        [AllowNull()] $Registration,
        [AllowEmptyString()] [string] $WinSwIdentifier,
        [Parameter(Mandatory)] [string] $ServiceName,
        [Parameter(Mandatory)] [string] $ExpectedPathName,
        [Parameter(Mandatory)] [string] $ExpectedStartName,
        [Parameter(Mandatory)] [bool] $HasInstallReceipt,
        [Parameter(Mandatory)] [bool] $HasRemovalReceipt,
        [AllowEmptyString()] [string] $RemovalStep
    )
    $allowed = { param($reason) [pscustomobject]@{ Allowed = $true; Reason = $reason } }
    $refused = { param($reason) [pscustomobject]@{ Allowed = $false; Reason = $reason } }
    if ($Presence -eq 'Indeterminate') { return & $refused 'the service state could not be read' }
    if ($Presence -eq 'Absent') {
        if ($HasRemovalReceipt -and $RemovalStep -ceq 'started') {
            return & $refused 'the removal has not yet touched the service, so a present proven service is required'
        }
        if ($HasRemovalReceipt -or $HasInstallReceipt) { return & $allowed 'the service is absent and a receipt proves this installation' }
        return & $refused 'the service is absent and no installation or removal receipt proves this installation'
    }
    if ($null -eq $Registration) { return & $refused 'the SCM registration could not be read' }
    if ($WinSwIdentifier -cne $ServiceName) { return & $refused "winsw.xml identifier '$WinSwIdentifier' does not name $ServiceName" }
    if (-not (Test-CoworkerServicePathNameMatches -PathName ([string]$Registration.PathName) -ExpectedPathName $ExpectedPathName)) { return & $refused 'the registered path is not the quoted WinSW path of this installation' }
    if ($Registration.StartName -cne $ExpectedStartName) { return & $refused 'the service runs as a different account than this installation registered' }
    if ($Presence -eq 'PendingDeletion') {
        if (-not $HasRemovalReceipt) { return & $refused 'the service is marked for deletion and no removal receipt proves ownership' }
        if ($RemovalStep -ceq 'started') { return & $refused 'the service is marked for deletion before the removal recorded its service step' }
        return & $allowed 'the service is marked for deletion and the removal receipt proves ownership'
    }
    return & $allowed 'the service is present and proven as this installation'
}

# Pure. A removal keeps the purge mode it started with: a keep never becomes a purge and a purge
# never becomes a keep mid-removal. A receipt without a recorded mode cannot prove the mode.
function Test-CoworkerPurgeModeMatchesReceipt {
    param([AllowNull()] $Receipt, [Parameter(Mandatory)] [bool] $PurgeRequested)
    if ($null -eq $Receipt -or $Receipt.State -cne 'removing') { return $true }
    if ($Receipt.PSObject.Properties.Name -notcontains 'PurgeRequested') { return $false }
    return ([bool]$Receipt.PurgeRequested -eq $PurgeRequested)
}

# Pure. A purge validates the config root before any deletion. A resumed purge whose config root
# is already gone (stage files or purging, or partial) needs no config validation; the remaining
# steps are idempotent and never depend on the .env they delete.
function Test-CoworkerPurgeValidationRequired {
    param(
        [Parameter(Mandatory)] [bool] $PurgeRequested,
        [AllowNull()] $Receipt,
        [Parameter(Mandatory)] [bool] $ConfigRootPresent
    )
    if (-not $PurgeRequested) { return $false }
    if ($null -ne $Receipt -and $Receipt.State -ceq 'removing' -and -not $ConfigRootPresent -and
        $Receipt.Step -in @('files', 'purging', 'partial')) {
        return $false
    }
    return $true
}

# Pure. A deletion target is safe only when its live canonical path is still the validated one
# and it is not a link.
function Test-CoworkerDeletionTargetStable {
    param(
        [Parameter(Mandatory)] [string] $ExpectedCanonical,
        [Parameter(Mandatory)] [string] $ObservedCanonical,
        [Parameter(Mandatory)] [bool] $ObservedIsReparse
    )
    if ($ObservedIsReparse) { return $false }
    return ($ObservedCanonical -ieq $ExpectedCanonical)
}
