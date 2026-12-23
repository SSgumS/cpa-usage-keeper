<#
.SYNOPSIS
    Removes the coworker keeper service; keeps configuration and data.

.DESCRIPTION
    Stops and removes only the named service and its firewall rule. The env
    file, database, logs, and backups are preserved by default so a reinstall
    keeps the sync state. -PurgeData additionally deletes the config root —
    that requires -ConfirmPurge because it is irreversible. Every purge guard
    runs BEFORE anything is removed: if the target cannot be proven safe,
    the service, firewall rule, and program tree are left fully intact.
    Program files are always removed; the incumbent keeper is never touched.
    Refuses while an operation journal exists and never deletes it. Grants
    recorded in acl-ledger.json are reverted only while the live ACE still
    matches the record; ambiguous entries are reported, kept in the ledger,
    and keep the app root in place.

.PARAMETER PurgeData
    Also delete the coworker config/data directory.

.PARAMETER ConfirmPurge
    Explicit acknowledgement for -PurgeData.
#>
[CmdletBinding()]
param(
    [switch] $PurgeData,
    [switch] $ConfirmPurge,
    [string] $ParserPath
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'CoworkerKeeper.Common.ps1')

Assert-Pwsh7
Assert-Administrator
Assert-CoworkerLocationsResolved
Enter-CoworkerOperationLock
try {

if ($PurgeData -and -not $ConfirmPurge) {
    throw '-PurgeData deletes the coworker database, logs, and backups irreversibly. Re-run with -ConfirmPurge to proceed.'
}

# An operation journal is the only record of an unfinished install, upgrade
# or rollback. Removing the service or files under it would destroy what its
# recovery needs, so uninstall refuses and never deletes the journal itself.
$journalPath = Get-CoworkerJournalPath
if (Test-Path -LiteralPath $journalPath) {
    try {
        $journal = Get-CoworkerJournal -Path $journalPath
    }
    catch {
        throw "Refusing to uninstall: an unreadable operation journal exists at $journalPath ($($_.Exception.Message)). Inspect and resolve it manually; uninstall never deletes it. Nothing was removed."
    }
    Write-Host "Unfinished $($journal.Operation) journal at $($journal.Path):" -ForegroundColor Red
    foreach ($line in @($journal.Entries)) {
        Write-Host "    $line"
    }
    throw "Refusing to uninstall while the $($journal.Operation) journal exists. $(Get-CoworkerJournalGuidance -Journal $journal) Uninstall never deletes the journal. Nothing was removed."
}

# The ACL ledger is read before anything is removed: an unreadable ledger
# means the recorded grants cannot be reverted safely, so stop intact.
$aclLedger = Read-CoworkerAclLedger

# Progress lives in the ownership receipt. An unresolved install receipt is never removed here,
# and a removal receipt resumes only for the same service and roots it recorded.
$priorReceipt = Read-CoworkerOwnershipReceipt
if ($null -ne $priorReceipt -and $priorReceipt.State -ceq 'intent') {
    throw "Refusing to uninstall: an unresolved install receipt exists at $script:CoworkerOwnershipReceiptPath. Nothing was removed."
}
$hasRemovalReceipt = ($null -ne $priorReceipt -and $priorReceipt.State -ceq 'removing')
$hasInstallReceipt = ($null -ne $priorReceipt -and $priorReceipt.Operation -ceq 'install' -and
    @('completed', 'verification-pending') -contains [string]$priorReceipt.State -and
    $priorReceipt.ServiceName -ceq $script:CoworkerServiceName -and $priorReceipt.AppRoot -ceq $script:CoworkerAppRoot -and
    $priorReceipt.ConfigRoot -ceq $script:CoworkerConfigRoot)
if ($hasRemovalReceipt -and ($priorReceipt.ServiceName -cne $script:CoworkerServiceName -or
        $priorReceipt.AppRoot -cne $script:CoworkerAppRoot -or $priorReceipt.ConfigRoot -cne $script:CoworkerConfigRoot)) {
    throw "Refusing to uninstall: the removal receipt at $script:CoworkerOwnershipReceiptPath belongs to a different installation. Nothing was removed."
}
# The purge mode is part of the removal's identity: it cannot be upgraded or downgraded mid-removal.
if (-not (Test-CoworkerPurgeModeMatchesReceipt -Receipt $priorReceipt -PurgeRequested ([bool]$PurgeData))) {
    throw "Refusing to uninstall: the removal in progress started with PurgeRequested=$($priorReceipt.PurgeRequested); this run asks for PurgeRequested=$([bool]$PurgeData). Nothing was removed."
}
# Service ownership is proven before the first receipt write or any change to the service,
# firewall rule, ACL grant or file. An indeterminate, foreign or unproven service stops here.
$presence = try { Test-CoworkerServicePresence } catch { 'Indeterminate' }
$registration = $null
if ($presence -in @('Present', 'PendingDeletion')) {
    try { $registration = Get-CoworkerServiceRegistration } catch { $registration = $null }
}
$ownership = Test-CoworkerServiceOwnershipProof -Presence $presence -Registration $registration `
    -WinSwIdentifier (Get-CoworkerWinSwIdentifier -AppRoot $script:CoworkerAppRoot) `
    -ServiceName $script:CoworkerServiceName -ExpectedPathName ('"' + (Join-Path $script:CoworkerAppRoot 'winsw.exe') + '"') `
    -ExpectedStartName $script:CoworkerServiceIdentity -HasInstallReceipt $hasInstallReceipt -HasRemovalReceipt $hasRemovalReceipt `
    -RemovalStep $(if ($hasRemovalReceipt) { [string]$priorReceipt.Step } else { '' })
if (-not $ownership.Allowed) {
    throw "Refusing to uninstall: $($ownership.Reason). Nothing was removed."
}
$removalStartedUtc = [DateTime]::UtcNow.ToString('o')
function Assert-CoworkerDeletionTarget {
    param([Parameter(Mandatory)] [string] $Path, [Parameter(Mandatory)] [string] $ExpectedCanonical)
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    $observed = ([IO.Path]::GetFullPath($item.FullName)).TrimEnd('\')
    $isReparse = [bool]($item.Attributes -band [IO.FileAttributes]::ReparsePoint)
    if (-not (Test-CoworkerDeletionTargetStable -ExpectedCanonical $ExpectedCanonical -ObservedCanonical $observed -ObservedIsReparse $isReparse)) {
        throw "Refusing to delete '$Path': it changed since it was validated, or it is a link. Nothing further was deleted."
    }
}
function Write-UninstallReceipt {
    param([Parameter(Mandatory)] [string] $State, [Parameter(Mandatory)] [string] $Step)
    Write-CoworkerOwnershipReceipt -Receipt @{
        State          = $State
        Operation      = 'removal'
        Step           = $Step
        ServiceName    = $script:CoworkerServiceName
        AppRoot        = $script:CoworkerAppRoot
        ConfigRoot     = $script:CoworkerConfigRoot
        Port           = $script:CoworkerPort
        PurgeRequested = [bool]$PurgeData
        StartedUtc     = $removalStartedUtc
        UpdatedUtc     = [DateTime]::UtcNow.ToString('o')
    } | Out-Null
}
$firewallState = 'Absent'

# ---------------------------------------------------------------------------
# Purge validation — runs BEFORE any removal. If anything here throws, the
# service, firewall rule, and program tree are all still in place, so nothing
# is half-removed in order to discover the purge is unsafe.
# ---------------------------------------------------------------------------
$canon = { param($p)
    if (-not $p) { return $null }
    return ([IO.Path]::GetFullPath(($p -replace '/', '\'))).TrimEnd('\')
}

if (Test-CoworkerPurgeValidationRequired -PurgeRequested ([bool]$PurgeData) -Receipt $priorReceipt `
        -ConfigRootPresent (Test-Path -LiteralPath $script:CoworkerConfigRoot)) {
    Write-Step 'Validating the purge target before touching anything'
    # The purge target must be exactly the coworker config root — never a drive
    # root, a user profile, a parent of other data, an alias, or anything that
    # overlaps the incumbent installation. Compare canonical resolved paths,
    # not the configured string.
    $resolved = (Resolve-Path -LiteralPath $script:CoworkerConfigRoot -ErrorAction SilentlyContinue).Path
    if (-not $resolved) {
        throw "Config root $($script:CoworkerConfigRoot) does not exist — nothing to purge."
    }
    $canonicalTarget = & $canon $resolved
    $canonicalConfigured = & $canon $script:CoworkerConfigRoot
    if ($canonicalTarget -ne $canonicalConfigured) {
        throw "Refusing to purge: configured root '$canonicalConfigured' resolves to '$canonicalTarget' — a reparse point or alias. Investigate before deleting anything."
    }
    # The config root is only deleted recursively when it carries the standard
    # leaf, so a general folder such as Documents can never be purged.
    if ([IO.Path]::GetFileName($canonicalTarget) -cne $script:CoworkerConfigRootLeaf) {
        throw "Refusing to purge: '$canonicalTarget' is not named $($script:CoworkerConfigRootLeaf), so it may hold other data. No files were deleted. Delete the coworker files in it yourself."
    }
    # Namespace identity: a local path and a UNC share can name the SAME
    # directory with no reparse point anywhere, and lexical comparison cannot
    # see it. Prove both sides use the same namespace, or refuse — a confirmed
    # purge must never delete the incumbent database through an alias.
    $targetIsUnc = $canonicalTarget.StartsWith('\\')
    $item = Get-Item -LiteralPath $resolved -Force
    # LinkType is only populated for tags PowerShell recognizes by name; any
    # other reparse point leaves it null. The ReparsePoint FILE ATTRIBUTE is
    # the authoritative signal, so check both.
    $isReparse = { param($it) ($it.LinkType) -or (($it.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) }
    if (& $isReparse $item) {
        throw "Refusing to purge: '$resolved' is a reparse point (link type: $(if ($item.LinkType) { $item.LinkType } else { 'unnamed' })) — deleting through it could hit the target."
    }
    # Resolve-Path does not reveal an ANCESTOR reparse point: on Windows a
    # junction higher up can redirect the delete target even though the leaf
    # is an ordinary directory. Walk the chain and refuse on any reparse point.
    $probe = $item
    while ($probe -and $probe.Parent -and $probe.Parent.FullName -ne $probe.FullName) {
        if (& $isReparse $probe.Parent) {
            throw "Refusing to purge: ancestor '$($probe.Parent.FullName)' is a reparse point — deletion would traverse a link."
        }
        $probe = $probe.Parent
    }
    # Two protected classes with different rules. System locations (drive root,
    # profile, Windows) only reject exact match or target-is-parent — the
    # coworker root legitimately lives INSIDE the user profile, so an
    # inside-check there would make purge impossible. Incumbent paths also
    # reject target-inside, because nesting coworker data inside the incumbent
    # tree and purging it would hit incumbent files.
    $systemForbidden = @(
        "$env:SystemDrive\",
        [Environment]::GetFolderPath('UserProfile'),
        [Environment]::GetFolderPath('Windows')
    )
    foreach ($bad in $systemForbidden) {
        $badCanonical = & $canon $bad
        if (-not $badCanonical) { continue }
        if ($canonicalTarget -eq $badCanonical) {
            throw "Refusing to purge: '$canonicalTarget' is a protected system location."
        }
        if ($badCanonical.StartsWith("$canonicalTarget\", [StringComparison]::OrdinalIgnoreCase)) {
            throw "Refusing to purge: '$canonicalTarget' is a parent of the protected system location '$badCanonical'."
        }
    }
    # The incumbent locations list must include the ACTUAL database directory —
    # read back from the coworker env, which is where the install recorded it.
    # When the env is missing or unparseable the real incumbent location is
    # unknowable, and guessing defaults while a custom path exists is how
    # incumbent data dies: refuse the purge instead of falling back.
    $incumbentForbidden = @(Get-CoworkerIncumbentForbiddenRoots)
    $envPath = Get-CoworkerEnvPath
    if (-not (Test-Path -LiteralPath $envPath -PathType Leaf)) {
        throw "Refusing to purge: coworker env not found at $envPath — the actual incumbent database location cannot be established. Restore the env file or remove the directory manually."
    }
    try {
        # Parsed by the Go deployment helper — the same godotenv the keeper uses,
        # so what this guard validates is what the keeper resolved.
        $envEntries = Read-DotenvEntries -EnvFilePath $envPath -ParserPath $ParserPath
    }
    catch {
        throw "Refusing to purge: coworker env at $envPath is unparseable ($($_.Exception.Message)) — the actual incumbent database location cannot be established. No files were deleted."
    }
    Assert-DotenvNoCaseCollisions -Parsed ([pscustomobject]@{ Entries = $envEntries }) -Source $envPath
    # Keeper trims the value before use (internal/config) — a whitespace-only
    # value is effectively absent, and a padded real value must resolve the
    # same here as there.
    $mainDb = ([string]$envEntries['MAIN_SQLITE_PATH']).Trim()
    if (-not $mainDb) {
        throw "Refusing to purge: coworker env carries no MAIN_SQLITE_PATH — the actual incumbent database location cannot be established. No files were deleted."
    }
    # Keeper resolves a RELATIVE main-db path against the directory containing
    # the .env (internal/config), never against the caller's working directory.
    # "Relative" must mean what Go's filepath.IsAbs means, NOT .NET's
    # IsPathRooted: .NET calls '\source\app.db' and 'C:app.db' rooted, while Go
    # calls both relative and joins them onto the env directory. Using the .NET
    # predicate here would canonicalize against the current drive and let a
    # database inside the purge tree pass the guard.
    $mainDbWin = $mainDb -replace '/', '\'
    # Exotic NT volume prefixes ('\\?\', '\\.\', device paths) are absolute to
    # BOTH Go and .NET but mean different trees to each — and the reparse walk
    # below cannot safely traverse them. Refusing beats guessing.
    if ($mainDbWin -match '^\\\\[?.]') {
        throw "Refusing to purge: MAIN_SQLITE_PATH uses a device/extended path prefix the guard cannot verify. Resolve it to a plain path in the coworker env, or remove the directory manually."
    }
    $isGoAbs = ($mainDbWin -match '^[A-Za-z]:\\' -or $mainDbWin -match '^\\\\')
    if (-not $isGoAbs) {
        $mainDbWin = Join-Path (Split-Path -Path $envPath) $mainDbWin
    }
    # Namespace identity: an SMB share can expose a directory inside the purge
    # root through a UNC path with NO reparse point anywhere, so lexical
    # comparison sees two disjoint paths while they name one directory. If the
    # protected path and the deletion target use different namespaces, the
    # disjointness cannot be proven — refuse rather than risk incumbent data.
    $mainDbIsUnc = $mainDbWin.StartsWith('\\')
    if ($mainDbIsUnc -ne $targetIsUnc) {
        throw "Refusing to purge: the incumbent database path and the purge target use different namespaces (UNC vs local drive) — they cannot be proven disjoint, and a share alias could resolve one into the other. Purge refused; remove the coworker directory manually after verifying the paths."
    }
    # Lexical canonicalization is not enough on the PROTECTED side either: an
    # incumbent path under a junction elsewhere can point INTO the purge tree
    # while comparing disjoint as strings. Walk the incumbent database
    # directory's ancestors exactly like the deletion target's — any reparse
    # point means the physical destination cannot be proven, so refuse.
    $mainDbCanonical = & $canon $mainDbWin
    $mainDbDirCanonical = & $canon (Split-Path -Path $mainDbWin)
    # Walk from the FILE, not its parent: a symlinked database can have an
    # ordinary parent outside the purge tree while the file itself resolves
    # inside it. Checking only the parent would approve deleting incumbent data.
    if ($mainDbCanonical -and (Test-Path -LiteralPath $mainDbCanonical)) {
        # Walk the chain from the FILE using .Directory, not .Parent — FileInfo
        # has no .Parent property, so a Parent-based loop silently never runs
        # and the reparse check is decorative. Every hop including the file
        # itself gets the attribute test.
        # Fail closed on ANY indeterminate lookup: a PermissionDenied here means
        # the physical location cannot be proven, and a lexically disjoint
        # incumbent path can still resolve into the purge tree through an
        # unreadable junction. Refusing is the only safe answer.
        $chainPath = $mainDbCanonical
        while ($chainPath) {
            $chainItem = $null
            try {
                $chainItem = Get-Item -LiteralPath $chainPath -Force -ErrorAction Stop
            }
            catch {
                throw "Refusing to purge: cannot inspect '$chainPath' in the incumbent database path ($($_.Exception.Message)) — its physical location cannot be proven. No files were deleted."
            }
            if (& $isReparse $chainItem) {
                throw "Refusing to purge: '$($chainItem.FullName)' in the incumbent database path is a reparse point — its physical location cannot be proven, so the purge target cannot be proven disjoint from it. No files were deleted."
            }
            $parent = if ($chainItem.PSIsContainer) { $chainItem.Parent } else { $chainItem.Directory }
            if (-not $parent -or $parent.FullName -eq $chainItem.FullName) { break }
            $chainPath = $parent.FullName
        }
    }
    elseif ($mainDbDirCanonical -and (Test-Path -LiteralPath $mainDbDirCanonical)) {
        $dirProbePath = $mainDbDirCanonical
        while ($dirProbePath) {
            $dirProbe = $null
            try {
                $dirProbe = Get-Item -LiteralPath $dirProbePath -Force -ErrorAction Stop
            }
            catch {
                throw "Refusing to purge: cannot inspect '$dirProbePath' in the incumbent database directory path ($($_.Exception.Message)) — its physical location cannot be proven. No files were deleted."
            }
            if (& $isReparse $dirProbe) {
                throw "Refusing to purge: '$($dirProbe.FullName)' in the incumbent database directory path is a reparse point — its physical location cannot be proven. No files were deleted."
            }
            if (-not $dirProbe.Parent -or $dirProbe.Parent.FullName -eq $dirProbe.FullName) { break }
            $dirProbePath = $dirProbe.Parent.FullName
        }
    }
    if ($mainDbDirCanonical) { $incumbentForbidden += $mainDbDirCanonical }
    if ($mainDbCanonical) { $incumbentForbidden += $mainDbCanonical }
    foreach ($bad in $incumbentForbidden) {
        $badCanonical = & $canon $bad
        if (-not $badCanonical) { continue }
        if ($canonicalTarget -eq $badCanonical) {
            throw "Refusing to purge: '$canonicalTarget' IS an incumbent keeper location."
        }
        if ($badCanonical.StartsWith("$canonicalTarget\", [StringComparison]::OrdinalIgnoreCase)) {
            throw "Refusing to purge: '$canonicalTarget' is a parent of the incumbent location '$badCanonical'."
        }
        if ($canonicalTarget.StartsWith("$badCanonical\", [StringComparison]::OrdinalIgnoreCase)) {
            throw "Refusing to purge: '$canonicalTarget' is inside the incumbent location '$badCanonical' — purging it would hit incumbent data."
        }
    }
}

if (-not $hasRemovalReceipt) { Write-UninstallReceipt -State 'removing' -Step 'started' }
Write-Step 'Removing service'
# Fail closed on an indeterminate lookup: "cannot read the service state" is
# NOT "no service exists". Only definitive absence (1060) permits cleanup of
# the files and firewall rules a live service might still be using. The presence
# above was proven by Test-CoworkerServiceOwnershipProof.
if ($presence -eq 'PendingDeletion') {
    # A deletion is already in flight — its handles may still be open and the
    # keeper process may still be writing. Wait for definitive absence; only
    # then is file cleanup safe. Timeout throws inside Wait-.
    Write-Host '  service is already being deleted — waiting for definitive absence before touching files' -ForegroundColor DarkYellow
    Wait-CoworkerServiceAbsent -TimeoutSeconds 30
    $presence = 'Absent'
}
if ($presence -eq 'Present') {
    Stop-Service -Name $script:CoworkerServiceName -Force -ErrorAction SilentlyContinue
    # Stop proof by exit-code probe, not error-suppressed nulls: only a
    # definitive absence or a verified Stopped clears the writer. The delete
    # + bounded absence wait below is the final authority regardless.
    $stopWait = (Get-Date).AddSeconds(20)
    while ((Get-Date) -lt $stopWait) {
        $probePresence = $null
        try { $probePresence = Test-CoworkerServicePresence } catch { $probePresence = $null }
        if ($probePresence -eq 'Absent') { break }
        if ($probePresence -eq 'Present') {
            $probe = Get-Service -Name $script:CoworkerServiceName -ErrorAction SilentlyContinue
            if ($probe -and $probe.Status -eq 'Stopped') { break }
        }
        Start-Sleep -Milliseconds 600
    }
    # Guard the native call exactly like Register: a nonzero exit must not skip
    # the verification below, and a launch error must not abort the uninstall.
    $savedNativePref = $PSNativeCommandUseErrorActionPreference
    $PSNativeCommandUseErrorActionPreference = $false
    try {
        & sc.exe delete $script:CoworkerServiceName | Out-Null
        $deleteExit = $LASTEXITCODE
    }
    catch {
        Write-Host "WARNING: could not invoke sc.exe delete: $($_.Exception.Message)" -ForegroundColor Red
        $deleteExit = -1
    }
    finally {
        $PSNativeCommandUseErrorActionPreference = $savedNativePref
    }
    if ($deleteExit -ne 0) {
        throw "sc.exe delete exited $deleteExit for $script:CoworkerServiceName — refusing to remove files while the service may still exist."
    }
    # A successful delete can still mean marked-for-deletion; absence must be
    # proven, and an indeterminate probe aborts BEFORE any destructive step.
    Wait-CoworkerServiceAbsent -TimeoutSeconds 20
}

Write-UninstallReceipt -State 'removing' -Step 'service'
Write-Step 'Removing firewall rule'
# Only delete a rule that is ours by identity (name, inbound allow, TCP, exactly
# our port) — even if it drifted — so a foreign same-named rule survives.
$ruleName = "$($script:CoworkerServiceName)-TCP$($script:CoworkerPort)"
$rule = Get-NetFirewallRule -Name $ruleName -ErrorAction SilentlyContinue
if ($rule) {
    $owned = Test-CoworkerFirewallRuleIdentity -Rule $rule -Port $script:CoworkerPort
    if ($owned) {
        # Stop-on-error plus proof of absence: a swallowed removal would leave
        # a stale inbound Allow for a port nothing should answer on anymore.
        $rule | Remove-NetFirewallRule -ErrorAction Stop
        $firewallState = 'Removed'
        # Structural absence proof: ask PowerShell to ERROR on a missing rule
        # and classify the error. ErrorRecord.FullyQualifiedErrorId is the
        # field that carries the Cmdletization not-found id — the exception's
        # own copy is always empty, so matching on the exception was wrong.
        try {
            $stillThere = Get-NetFirewallRule -Name $ruleName -ErrorAction Stop
        }
        catch {
            $fqid = [string]$_.FullyQualifiedErrorId
            $isNotFound = ($fqid -match 'CmdletizationQuery_NotFound|NoMatching|NotFound') -or
                          ($_.Exception -is [System.Management.Automation.ItemNotFoundException])
            if ($isNotFound) { $stillThere = $null }
            else {
                throw "Firewall rule $ruleName was removed but the verification lookup failed ($($_.Exception.Message)) — confirm its absence in the firewall console before deleting files."
            }
        }
        if ($stillThere) {
            throw "Firewall rule $ruleName still exists after removal — resolve it in the firewall console before deleting files."
        }
    }
    else {
        Write-Host "  rule $ruleName exists but its shape is foreign — leaving it untouched" -ForegroundColor DarkYellow
        $firewallState = 'Foreign'
    }
}

Write-UninstallReceipt -State 'removing' -Step 'firewall'
Write-Step 'Reverting recorded ACL grants'
# Only a live ACE that still matches its ledger entry is reverted; anything an
# administrator changed since install is reported and left untouched. The
# service is gone by now, so no running keeper loses access mid-read.
$unresolvedEntries = [System.Collections.Generic.List[object]]::new()
foreach ($entry in @($aclLedger.Entries)) {
    $entryPath = [string]$entry.Path
    try {
        $outcome = Invoke-CoworkerAclLedgerRevert -Entry $entry
    }
    catch {
        $outcome = 'Failed'
        Write-Host "  could not revert the grant on ${entryPath}: $($_.Exception.Message)" -ForegroundColor Red
    }
    switch ($outcome) {
        'Remove' { Write-Host "  removed the recorded read grant on $entryPath" -ForegroundColor Green }
        'Restore' { Write-Host "  restored the prior grant mask on $entryPath" -ForegroundColor Green }
        'NoOp' { Write-Host "  recorded grant on $entryPath is already gone — nothing to revert" -ForegroundColor DarkYellow }
        default {
            Write-Host "  AMBIGUOUS: the live ACE on $entryPath no longer matches the ledger (or could not be verified) — left untouched; review it manually" -ForegroundColor Yellow
            $unresolvedEntries.Add($entry)
        }
    }
}
if ($aclLedger.Exists) {
    Save-CoworkerAclLedger -Entries @($unresolvedEntries) -Path $aclLedger.Path
}
if ($unresolvedEntries.Count -gt 0) {
    Write-Host "  $($unresolvedEntries.Count) ledger entr$(if ($unresolvedEntries.Count -eq 1) { 'y' } else { 'ies' }) kept in $($aclLedger.Path) with the app root" -ForegroundColor Yellow
}

Write-UninstallReceipt -State 'removing' -Step 'acl'
Write-Step 'Removing program files'
# The .env now lives in the app root, so the root is NEVER recursively deleted:
# unknown content (or another attempt's files) must not go with it, and on an
# ordinary uninstall the credentials survive for a later reinstall. Only the
# managed payload — the fixed inventory this toolset installs — is removed.
# Shared inventory, single source of truth: capture, rollback, refresh and
# this removal all speak the same nine names — drift cannot strand residue.
$managedFiles = @(
    'cpa-usage-keeper.exe',
    'winsw.exe',
    'winsw.xml',
    'coworker-deploy-parser.exe'
) + @($script:CoworkerManagedScriptNames)
# Earlier betas saved an operator-typed Credit Manager DLL path here; it is never read now.
$legacyDeclaration = Join-Path $script:CoworkerAppRoot 'credit-manager-active-path.txt'
if (Test-Path -LiteralPath $legacyDeclaration -PathType Leaf) { Remove-Item -LiteralPath $legacyDeclaration -Force }
foreach ($name in $managedFiles) {
    $target = Join-Path $script:CoworkerAppRoot $name
    if (Test-Path -LiteralPath $target -PathType Leaf) {
        Remove-Item -LiteralPath $target -Force -ErrorAction Stop
    }
}
# Recovery points belong to the managed installation — they are useless (and
# version-mismatched) once the service is gone.
$versionsDir = Join-Path $script:CoworkerAppRoot 'versions'
if (Test-Path -LiteralPath $versionsDir) {
    Assert-CoworkerDeletionTarget -Path $versionsDir -ExpectedCanonical (([IO.Path]::GetFullPath($versionsDir)).TrimEnd('\'))
    Remove-Item -LiteralPath $versionsDir -Recurse -Force -ErrorAction Stop
}

Write-UninstallReceipt -State 'removing' -Step 'files'
if ($PurgeData) {
    # The purging stage is persisted before the first deletion, so an interrupted purge resumes
    # here. Config root goes first, then .env, then the app root only when it is empty.
    Write-UninstallReceipt -State 'removing' -Step 'purging'
    Write-Host 'Purging coworker config, credentials and data (irreversible).' -ForegroundColor Yellow
    if (Test-Path -LiteralPath $script:CoworkerConfigRoot) {
        Assert-CoworkerDeletionTarget -Path $script:CoworkerConfigRoot `
            -ExpectedCanonical (([IO.Path]::GetFullPath($script:CoworkerConfigRoot)).TrimEnd('\'))
        Remove-Item -LiteralPath $script:CoworkerConfigRoot -Recurse -Force -ErrorAction Stop
    }
    # Rollback archives coworker database copies here; PURGE promises to delete coworker data.
    $preRollbackData = Join-Path $script:CoworkerAppRoot 'pre-rollback-data'
    if (Test-Path -LiteralPath $preRollbackData) {
        Assert-CoworkerDeletionTarget -Path $preRollbackData -ExpectedCanonical (([IO.Path]::GetFullPath($preRollbackData)).TrimEnd('\'))
        Remove-Item -LiteralPath $preRollbackData -Recurse -Force -ErrorAction Stop
    }
    $envFile = Get-CoworkerEnvPath
    if (Test-Path -LiteralPath $envFile -PathType Leaf) {
        Assert-CoworkerDeletionTarget -Path $envFile -ExpectedCanonical (([IO.Path]::GetFullPath($envFile)).TrimEnd('\'))
        Remove-Item -LiteralPath $envFile -Force -ErrorAction Stop
    }
    # The app root itself goes only when it is empty — never recursively. An
    # unresolved ACL ledger keeps it alive on purpose.
    if (Test-Path -LiteralPath $script:CoworkerAppRoot) {
        $remaining = @(Get-ChildItem -LiteralPath $script:CoworkerAppRoot -Force -ErrorAction SilentlyContinue)
        if ($remaining.Count -eq 0) {
            Remove-Item -LiteralPath $script:CoworkerAppRoot -Force -ErrorAction SilentlyContinue
        }
        else {
            Write-Host "  app root $($script:CoworkerAppRoot) still holds unmanaged files or the ACL ledger — leaving it in place" -ForegroundColor DarkYellow
        }
    }
}
else {
    Write-Host "Credentials preserved at $(Get-CoworkerEnvPath); configuration and data at $($script:CoworkerConfigRoot)" -ForegroundColor Green
}

# Outcome facts are read back from the disk. An absent keeper executable is not proof that the
# app folder is gone, so the folder and its remaining entries are reported as found.
$serviceFinal = Test-CoworkerServicePresence
$managedRemaining = @($managedFiles | Where-Object { Test-Path -LiteralPath (Join-Path $script:CoworkerAppRoot $_) -PathType Leaf })
$versionsState = if (Test-Path -LiteralPath $versionsDir) { 'Retained' } else { 'Removed' }
$configRootState = 'Absent'
if (Test-Path -LiteralPath $script:CoworkerConfigRoot) { $configRootState = 'Retained' }
elseif ($PurgeData) { $configRootState = 'Purged' }
$appRootRemaining = @()
if (Test-Path -LiteralPath $script:CoworkerAppRoot) {
    $appRootRemaining = @(Get-ChildItem -LiteralPath $script:CoworkerAppRoot -Force | Sort-Object Name | ForEach-Object { [string]$_.Name })
}
$envFinal = Get-CoworkerEnvPath
$purgeSatisfied = (-not $PurgeData) -or ($configRootState -eq 'Purged')
$removed = ($serviceFinal -eq 'Absent') -and ($managedRemaining.Count -eq 0) -and $purgeSatisfied -and
    ($unresolvedEntries.Count -eq 0)
$outcome = [pscustomobject]@{
    Schema                = 1
    Outcome               = $(if ($removed) { 'Removed' } else { 'Partial' })
    ServiceState          = [string]$serviceFinal
    FirewallState         = $firewallState
    AclUnresolved         = @($unresolvedEntries | ForEach-Object { [string]$_.Path })
    ManagedFilesRemaining = $managedRemaining
    VersionsState         = $versionsState
    CredentialsPath       = $envFinal
    CredentialsRetained   = [bool](Test-Path -LiteralPath $envFinal -PathType Leaf)
    ConfigRootState       = $configRootState
    AppRootState          = $(if ($appRootRemaining.Count -gt 0 -or (Test-Path -LiteralPath $script:CoworkerAppRoot)) { 'Retained' } else { 'Absent' })
    AppRootRemaining      = $appRootRemaining
    PluginFilesRemaining  = @($appRootRemaining | Where-Object { $_ -like 'credit-manager*' })
    PurgeRequested        = [bool]$PurgeData
}
if ($removed) { Write-UninstallReceipt -State 'removed' -Step 'complete' }
else { Write-UninstallReceipt -State 'removing' -Step 'partial' }
Write-Host "Removal outcome: $($outcome.Outcome)" -ForegroundColor $(if ($removed) { 'Green' } else { 'Yellow' })
$outcome
}
finally {
    Exit-CoworkerOperationLock
}
