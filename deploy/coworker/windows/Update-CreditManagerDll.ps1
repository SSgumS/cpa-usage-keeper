<#
.SYNOPSIS
    Swaps the credit-manager plugin DLL inside CPA with the pinned release.

.DESCRIPTION
    Downloads the pinned credit-manager release zip and checksums.txt itself,
    verifies the zip hash automatically, extracts the DLL, backs up the
    current one into a .backup folder beside the target, and swaps. No manual
    hash handling.

    The target path is derived, never guessed: the script inspects how CPA is
    actually installed and resolves the active plugins directory. CPA must be
    stopped BEFORE running this script and started AFTER; the script refuses
    to overwrite a DLL that is in use. After CPA restarts, pass the pricing
    probe — that probe is the ground-truth verification, because a wrong
    target would still show the old plugin.

.PARAMETER CreditTargetPath
    Explicit path of the live credit-manager.dll. Use for custom layouts or to
    break an ambiguity the derivation cannot resolve. When omitted, the script
    derives the active path itself.

.PARAMETER BackupName
    With -RestoreBackup: which file inside the .backup folder to restore.
    Defaults to the newest backup.

.PARAMETER RestoreBackup
    Restores the DLL from the .backup folder instead of downloading a release.

.EXAMPLE
    .\Update-CreditManagerDll.ps1
#>
[CmdletBinding()]
param(
    [string] $CreditTargetPath,
    [string] $BackupName,
    [switch] $RestoreBackup,
    [switch] $CreateTarget
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'CoworkerKeeper.Common.ps1')

Assert-Pwsh7
Assert-Administrator

# ---------------------------------------------------------------------------
# Derivation. CPA resolves a relative plugins.dir against its process working
# directory, which is not discoverable from outside (Win32_Process has no CWD
# field). So the derivation works from candidates: every plausible CPA install
# root is checked — read its config.yaml plugins.dir, resolve it, look for an
# existing credit-manager.dll. Exactly one hit wins; zero or several is a hard
# error demanding -CreditTargetPath. The post-restart pricing probe is the
# ground truth: a wrong target still loads the old DLL and fails the probe.
# ---------------------------------------------------------------------------
# Resolves the home directory of the account CPA runs as, because CPA expands
# a leading '~' in plugins.dir against os.UserHomeDir() of ITS process user —
# never the operator running this script. Returns $null when the account or
# profile cannot be established; callers must treat that as an underivable
# candidate rather than guess.
# CPA process/service identification. The released executable is
# cli-proxy-api.exe — a bare 'cpa' substring matches cpa-usage-keeper.exe
# instead, which is exactly the wrong process to learn anything from.
# Identification is by executable name only, never by service display name.
function Test-CpaExecutable {
    param([string] $NameOrPath)
    if (-not $NameOrPath) { return $false }
    $leaf = [IO.Path]::GetFileName(($NameOrPath -replace '"', ''))
    # Exact leaf only: the released binary is cli-proxy-api.exe. Loose aliases
    # match unrelated processes — including cpa-usage-keeper.exe — which is
    # exactly the wrong thing to learn a plugin tree from. The extension is
    # required: an extensionless 'cli-proxy-api' is not the released binary.
    return ($leaf -ceq 'cli-proxy-api.exe')
}

# Home for a SPECIFIC account name. Callers resolve the account belonging to
# the candidate they are evaluating — never "the first CPA process found",
# which can hand process A's profile to process B's config.
function Get-AccountHomeByName {
    param([string] $AccountName)
    if (-not $AccountName) { return $null }
    $accountName = $AccountName
    # Well-known virtual accounts have fixed profiles that never need lookup.
    switch -Regex ($accountName) {
        '^(?i)NT AUTHORITY\\LocalSystem$'  { return 'C:\Windows\System32\config\systemprofile' }
        '^(?i)NT AUTHORITY\\NetworkService$' { return 'C:\Windows\ServiceProfiles\NetworkService' }
        '^(?i)NT AUTHORITY\\LocalService$'   { return 'C:\Windows\ServiceProfiles\LocalService' }
    }
    try {
        $sid = (New-Object System.Security.Principal.NTAccount($accountName)).Translate([System.Security.Principal.SecurityIdentifier]).Value
        $profile = Get-ItemProperty -LiteralPath "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\$sid" -ErrorAction Stop
        if ($profile.ProfileImagePath) { return $profile.ProfileImagePath }
    }
    catch { }
    return $null
}

function Get-PluginsDirFromConfig {
    param(
        [Parameter(Mandatory)] [string] $ConfigPath,
        [Parameter(Mandatory)] [string] $CandidateRoot,
        # Account the candidate's CPA process runs as. Required only for
        # home-relative plugins.dir; without it such a candidate is skipped
        # rather than resolved against the wrong profile.
        [string] $AccountName
    )
    if (-not (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) { return $null }
    $lines = Get-Content -LiteralPath $ConfigPath
    $inPlugins = $false
    foreach ($line in $lines) {
        # Flow style: `plugins: {dir: "/live/plugins"}` — valid YAML the block
        # scanner below would never see, silently falling back to the default
        # tree. Parse it before the block form.
        if ($line -match '^plugins:\s*\{(.*)\}\s*(#.*)?$') {
            $flow = $Matches[1]
            if ($flow -match '(^|,)\s*dir\s*:\s*(.+?)\s*(,|$)') {
                $rawFlow = $Matches[2].Trim()
                if ($rawFlow.StartsWith('"') -and $rawFlow.Length -ge 2) { $rawFlow = $rawFlow.Substring(1, $rawFlow.Length - 2) }
                elseif ($rawFlow.StartsWith("'") -and $rawFlow.Length -ge 2) { $rawFlow = $rawFlow.Substring(1, $rawFlow.Length - 2) }
                return (Resolve-DerivedPluginsDir -Dir $rawFlow -CandidateRoot $CandidateRoot -AccountName $AccountName)
            }
            # Flow map WITHOUT dir: CPA uses its default; still better than
            # guessing from a different line.
            return (Join-Path $CandidateRoot 'plugins')
        }
        # The plugins: header may itself carry an inline comment — stripping it
        # must not drop the whole block into the default plugin tree.
        if ($line -match '^plugins:\s*(#.*)?$') { $inPlugins = $true; continue }
        if ($inPlugins -and $line -match '^\S') { $inPlugins = $false }
        if ($inPlugins -and $line -match '^\s+dir:\s*(.+?)\s*$') {
            # YAML scalar semantics, not a quote-trimming regex. Double-quoted
            # scalars process escape sequences; single-quoted scalars escape a
            # quote by DOUBLING it ('O''Brien'), never with a backslash; bare
            # values end at a whitespace-lead comment. Reading any of these
            # wrong silently selects the wrong plugin tree.
            $raw = $Matches[1].Trim()
            $dir = $null
            if ($raw.StartsWith('"')) {
                $close = $raw.IndexOf('"', 1)
                if ($close -gt 0) { $dir = $raw.Substring(1, $close - 1) }
            }
            elseif ($raw.StartsWith("'")) {
                # Scan for the closing single quote, honoring '' as an escaped
                # literal quote — first-close scanning truncates O'Brien at the
                # first apostrophe.
                $sb = [System.Text.StringBuilder]::new()
                $i = 1
                $closed = $false
                while ($i -lt $raw.Length) {
                    if ($raw[$i] -eq "'") {
                        if (($i + 1) -lt $raw.Length -and $raw[$i + 1] -eq "'") {
                            [void]$sb.Append("'")
                            $i += 2
                            continue
                        }
                        $closed = $true
                        break
                    }
                    [void]$sb.Append($raw[$i])
                    $i++
                }
                if ($closed) { $dir = $sb.ToString() }
            }
            else {
                $dir = ($raw -replace '\s+#.*$', '').Trim()
            }
            if (-not $dir) { continue }
            return (Resolve-DerivedPluginsDir -Dir $dir -CandidateRoot $CandidateRoot -AccountName $AccountName)
        }
    }
    # No explicit dir: CPA defaults to 'plugins' relative to the working
    # directory, approximated here by the candidate root.
    return (Join-Path $CandidateRoot 'plugins')
}

# Shared resolution for one plugins.dir spelling — used by both the block and
# flow YAML forms so they can never diverge.
function Resolve-DerivedPluginsDir {
    param(
        [Parameter(Mandatory)] [string] $Dir,
        [Parameter(Mandatory)] [string] $CandidateRoot,
        [string] $AccountName
    )
    if ($Dir.StartsWith('~')) {
        # CPA (internal/config/plugin_path.go) resolves a leading '~' against
        # os.UserHomeDir() of the CPA process user — NOT the install root and
        # NOT the operator's profile. Underivable means skip the candidate
        # rather than point at the wrong tree.
        $cpaHome = Get-AccountHomeByName -AccountName $AccountName
        if (-not $cpaHome) {
            Write-Host "  plugins.dir is home-relative but the CPA account home cannot be established — skipping this candidate; pass -CreditTargetPath" -ForegroundColor DarkYellow
            return $null
        }
        return (Join-Path $cpaHome $Dir.Substring(1).TrimStart('/', '\'))
    }
    if ([IO.Path]::IsPathRooted($Dir)) { return $Dir }
    return (Join-Path $CandidateRoot $Dir)
}

function Resolve-CreditTargetPath {
    if ($CreditTargetPath) {
        return $CreditTargetPath
    }
    Write-Step 'Deriving active credit-manager DLL path'
    $candidateRoots = [System.Collections.Generic.List[string]]::new()

    # CPA honors `--config <path>` on its command line and otherwise reads
    # config.yaml from its process working directory — neither is guaranteed to
    # be the exe directory. So track (configPath, root) pairs: an explicit
    # --config flag wins for that service/process, the exe-dir config.yaml is
    # the fallback approximation. A DLL beside the exe in a tree CPA does not
    # load is exactly the failure this is built to avoid.
    $configCandidates = [System.Collections.Generic.List[object]]::new()
    # Account travels with the candidate: a home-relative plugins.dir must
    # resolve against the profile of the process that OWNS this config, not
    # whichever CPA process happened to be enumerated first.
    $addCandidate = {
        param($configPath, $root, $account)
        $configCandidates.Add([pscustomobject]@{ ConfigPath = $configPath; Root = $root; Account = $account })
    }
    # Go's flag package semantics, not regex scanning: flags may use one or two
    # dashes, both `-config x` and `-config=x` forms, the LAST assignment wins,
    # and parsing stops at the first non-flag argument or a bare `--`. Tokens
    # are split on unquoted whitespace, honoring double quotes Windows-style.
    $parseConfigFlag = {
        param($commandLine)
        if (-not $commandLine) { return $null }
        $tokens = [System.Collections.Generic.List[string]]::new()
        $cur = [System.Text.StringBuilder]::new()
        $inQ = $false
        foreach ($ch in $commandLine.ToCharArray()) {
            if ($ch -eq '"') { $inQ = -not $inQ; [void]$cur.Append($ch); continue }
            if (($ch -eq ' ' -or $ch -eq "`t") -and -not $inQ) {
                if ($cur.Length -gt 0) { $tokens.Add($cur.ToString()); [void]$cur.Clear() }
                continue
            }
            [void]$cur.Append($ch)
        }
        if ($cur.Length -gt 0) { $tokens.Add($cur.ToString()) }
        $result = $null
        # Skip argv[0] (program path) exactly as Go's flag.Parse starts at
        # os.Args[1] — otherwise the exe path reads as the first non-flag arg
        # and terminates parsing before any flag is seen.
        $i = 1
        while ($i -lt $tokens.Count) {
            $tok = $tokens[$i]
            # A WHOLE-element quote is Windows quoting, not part of the flag:
            # `"--config=C:/cfg dir/live.yaml"` is one argv element whose value
            # contains a space. Strip the outer quotes before anything else,
            # or the leading '"' makes the token read as a non-flag argument.
            if ($tok.Length -ge 2 -and $tok[0] -eq '"' -and $tok[$tok.Length - 1] -eq '"') {
                $tok = $tok.Substring(1, $tok.Length - 2)
            }
            # Go's flag package stops at a bare '-' or '--' and at the first
            # non-flag argument.
            if ($tok -eq '-' -or $tok -eq '--') { break }
            if (-not $tok.StartsWith('-')) { break }
            # At most two dashes: '---config' is bad flag syntax that Go
            # rejects outright, so it must not be silently accepted.
            $dashes = 0
            while ($dashes -lt $tok.Length -and $tok[$dashes] -eq '-') { $dashes++ }
            if ($dashes -gt 2 -or $dashes -eq $tok.Length) { break }
            $stripped = $tok.Substring($dashes)
            if ($stripped -ceq 'config') {
                if (($i + 1) -lt $tokens.Count) { $result = $tokens[$i + 1].Trim('"'); $i += 2; continue }
                break
            }
            if ($stripped.StartsWith('config=')) {
                $result = $stripped.Substring(7).Trim('"'); $i++; continue
            }
            # Go's flag package, exact: BOOLEAN flags never consume the next
            # token (`--no-browser false` makes 'false' positional and STOPS
            # parsing); non-boolean flags consume it UNCONDITIONALLY — even a
            # dash-leading token (`--password --config x` makes '--config' the
            # password VALUE, not a config flag). Unknown flags make Go exit
            # with 'not defined', so the process cannot be running with them —
            # treat them as underivable rather than guess at a later config.
            $cpaBooleanFlags = @(
                'codex-login', 'codex-device-login', 'claude-login', 'no-browser',
                'antigravity-login', 'kimi-login', 'kimi-ai-login', 'xai-login',
                'copilot-login', 'devin-login', 'meta-login', 'discover', 'discover-json',
                'home-disable-cluster-discovery', 'tui', 'standalone', 'local-model'
            )
            $cpaValueFlags = @(
                'config', 'oauth-callback-port', 'login-proxy', 'discover-timeout',
                'discover-service-type', 'discover-include', 'discover-exclude',
                'vertex-import', 'vertex-import-prefix', 'siwc-bind', 'password',
                'home-jwt', 'management-base-url'
            )
            $flagName = ($stripped -split '=')[0]
            $hasInlineValue = $stripped.Contains('=')
            if ($cpaBooleanFlags -contains $flagName) {
                $i++; continue  # boolean: never consumes a separate token
            }
            if ($hasInlineValue) { $i++; continue }  # -flag=value is self-contained
            if ($cpaValueFlags -contains $flagName) {
                # Unconditional consumption: the next argv element is the value
                # no matter what it starts with. Skip both.
                if (($i + 1) -lt $tokens.Count) { $i += 2; continue }
                break
            }
            # Unknown flag: Go would refuse to start with it — this process
            # cannot be running CPA as invoked, so derivation is impossible.
            return $null
        }
        return $result
    }
    # The config flag decides WHERE the yaml is read. It does NOT change the
    # root for a relative plugins.dir: CPA (internal/config/plugin_path.go)
    # leaves relative paths relative — they resolve against the process working
    # directory at runtime, approximated by the exe directory regardless of
    # where the config file lives.
    $addFromCommander = {
        param($commandLine, $exeDir, $account)
        if (-not $exeDir) { return }
        $cfg = & $parseConfigFlag $commandLine
        if ($cfg) {
            if ([IO.Path]::IsPathRooted($cfg)) {
                & $addCandidate $cfg $exeDir $account
            }
            # A relative --config resolves against the unknowable process working
            # directory — the config file cannot be located reliably, so this
            # source contributes nothing rather than guessing wrong.
        }
        else {
            & $addCandidate (Join-Path $exeDir 'config.yaml') $exeDir $account
        }
    }

    # Source 1: CPA registered as a service — exe dir plus any --config flag.
    foreach ($svc in @(Get-CimInstance -ClassName Win32_Service -ErrorAction SilentlyContinue)) {
        if ($svc.PathName -match '^"([^"]+\.exe)"' -or $svc.PathName -match '^(\S+\.exe)') {
            $svcExe = $Matches[1]
            if (-not (Test-CpaExecutable $svcExe)) { continue }
            & $addFromCommander $svc.PathName (Split-Path -Path $svcExe -Parent) $svc.StartName
        }
    }
    # Source 2: running CPA process — exe dir plus any --config flag, with the
    # account that process actually runs as.
    foreach ($proc in @(Get-CimInstance -ClassName Win32_Process -ErrorAction SilentlyContinue | Where-Object { Test-CpaExecutable $_.Name })) {
        if ($proc.ExecutablePath) {
            $procOwner = $null
            $ownerInfo = Invoke-CimMethod -InputObject $proc -MethodName GetOwner -ErrorAction SilentlyContinue
            if ($ownerInfo -and $ownerInfo.User) {
                $procOwner = if ($ownerInfo.Domain) { "$($ownerInfo.Domain)\$($ownerInfo.User)" } else { $ownerInfo.User }
            }
            & $addFromCommander $proc.CommandLine (Split-Path -Path $proc.ExecutablePath -Parent) $procOwner
        }
    }
    # Source 3: standard install layout.
    & $addCandidate 'C:\Program Files\CLIProxyAPI\config.yaml' 'C:\Program Files\CLIProxyAPI' $null

    $hits = [System.Collections.Generic.List[string]]::new()
    $seen = @{}
    foreach ($candidate in $configCandidates) {
        # Deduplicate including account: two processes sharing one exe+config
        # but running as DIFFERENT users resolve a home-relative plugins.dir
        # into different trees — collapsing them would silently pick one.
        $key = "$($candidate.ConfigPath)|$($candidate.Root)|$($candidate.Account)"
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        $pluginsDir = Get-PluginsDirFromConfig -ConfigPath $candidate.ConfigPath -CandidateRoot $candidate.Root -AccountName $candidate.Account
        if (-not $pluginsDir) { continue }
        $dll = Join-Path $pluginsDir 'windows\amd64\credit-manager.dll'
        if (Test-Path -LiteralPath $dll -PathType Leaf) {
            Write-Host "  candidate hit: $dll (from config $($candidate.ConfigPath))"
            $hits.Add($dll)
        }
    }
    $unique = @($hits | Select-Object -Unique)
    if ($unique.Count -eq 1) {
        return $unique[0]
    }
    if ($unique.Count -eq 0) {
        throw "No credit-manager.dll found in any candidate CPA plugin tree. Pass -CreditTargetPath explicitly — for a first-time plugin install, provide the full target path of the DLL inside the active plugin directory."
    }
    throw "Ambiguous credit-manager.dll location — found $($unique.Count) candidates:`n$($unique -join "`n")`nPass -CreditTargetPath explicitly to pick one."
}

if (-not $CreditTargetPath) {
    $CreditTargetPath = Resolve-CreditTargetPath
}
if (-not (Test-Path -LiteralPath $CreditTargetPath -PathType Leaf) -and -not $RestoreBackup) {
    if ($CreateTarget) {
        # LiteralPath alone already returns the parent; -Parent is not valid
        # in the LiteralPath parameter set (throws on pwsh 7).
        $newDir = Split-Path -LiteralPath $CreditTargetPath
        if (-not (Test-Path -LiteralPath $newDir -PathType Container)) {
            throw "Directory $newDir does not exist either. Create the plugin directory (or pass the correct active path) — refusing to invent a tree CPA will not load."
        }
        Write-Host "  $CreditTargetPath does not exist — creating it (first-time plugin install)" -ForegroundColor DarkYellow
    }
    else {
        throw "Target $CreditTargetPath does not exist. Refusing to write into a tree CPA may not even load — pass the correct active path, or add -CreateTarget for a first-time plugin install."
    }
}
Write-Host "  target: $CreditTargetPath"

$targetDir = Split-Path -LiteralPath $CreditTargetPath
$backupDir = Join-Path $targetDir '.backup'

if ($RestoreBackup) {
    if (-not (Test-Path -LiteralPath $backupDir -PathType Container)) {
        throw "No .backup folder at $backupDir — nothing to restore."
    }
    if ($BackupName) {
        $backupFile = Join-Path $backupDir $BackupName
        if (-not (Test-Path -LiteralPath $backupFile -PathType Leaf)) {
            throw "Backup $BackupName not found in $backupDir. Available: $((Get-ChildItem -LiteralPath $backupDir -Filter 'credit-manager-*.dll' | ForEach-Object Name) -join ', ')"
        }
    }
    else {
        # Newest by WRITE TIME, not filename: two backups in the same second
        # collide on the timestamp portion and the newer one gets a random
        # suffix — which sorts BEFORE the plain name and would restore the
        # older DLL under the "newest" promise.
        $latest = Get-ChildItem -LiteralPath $backupDir -Filter 'credit-manager-*.dll' |
            Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1
        if (-not $latest) { throw "No credit-manager backups in $backupDir." }
        $backupFile = $latest.FullName
    }
    Write-Step "Restoring Credit Manager DLL from $backupFile"
    Copy-Item -LiteralPath $backupFile -Destination $CreditTargetPath -Force -ErrorAction Stop
    Write-Host 'Credit Manager DLL restored. Start CPA and pass the pricing gate before running Coworker — the probe is the proof the right DLL is live.' -ForegroundColor Green
    return
}

Write-Step "Downloading credit-manager $($script:CreditManagerVersion) release"
$zipPath = Join-Path $env:TEMP $script:CreditManagerAssetName

Write-Step 'Fetching release checksums and verifying zip'
$checksumsText = (Invoke-WebRequest -Uri "$($script:CreditManagerDownloadBase)/checksums.txt" -UseBasicParsing).Content
$expected = Get-ReleaseChecksumRow -ChecksumsText $checksumsText -AssetName $script:CreditManagerAssetName
Save-VerifiedDownload -Url "$($script:CreditManagerDownloadBase)/$($script:CreditManagerAssetName)" `
    -Path $zipPath -Label 'Credit Manager release zip' `
    -Verify { Test-FileHash -Path $zipPath -ExpectedSha256 $expected -Label 'Credit Manager release zip' } | Out-Null

Write-Step 'Extracting DLL'
$stageDir = Join-Path $env:TEMP ('cm-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $stageDir | Out-Null
try {
    Expand-Archive -LiteralPath $zipPath -DestinationPath $stageDir -Force
    $candidate = Get-ChildItem -Path $stageDir -Recurse -Filter 'credit-manager.dll' | Select-Object -First 1
    if (-not $candidate) { throw 'credit-manager.dll missing inside the release zip' }

    # No-op detection: identical bytes means there is nothing to swap, and no
    # backup should be burned on a no-op.
    $candidateHash = (Get-FileHash -LiteralPath $candidate.FullName -Algorithm SHA256).Hash
    if (Test-Path -LiteralPath $CreditTargetPath -PathType Leaf) {
        $targetHash = (Get-FileHash -LiteralPath $CreditTargetPath -Algorithm SHA256).Hash
        if ($candidateHash -eq $targetHash) {
            Write-Host 'Target DLL is already byte-identical to the pinned release — nothing to do.' -ForegroundColor Green
            return
        }

        Write-Step "Backing up current DLL into $backupDir"
        New-Item -ItemType Directory -Force -Path $backupDir | Out-Null
        # Exclusive create: Test-Path-then-copy has a race where two invocations
        # pick the same absent name and one silently overwrites the other's
        # backup. [IO.File]::Copy with overwrite=false fails instead, and the
        # collision path then earns a unique suffix.
        $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
        $backupFile = Join-Path $backupDir "credit-manager-$stamp.dll"
        try {
            [IO.File]::Copy($CreditTargetPath, $backupFile, $false)
        }
        catch [System.IO.IOException] {
            $backupFile = Join-Path $backupDir ("credit-manager-$stamp-" + [guid]::NewGuid().ToString('N').Substring(0, 6) + '.dll')
            [IO.File]::Copy($CreditTargetPath, $backupFile, $false)
        }
    }
    else {
        # First-time install: there is no previous DLL to preserve.
        $backupFile = '(none — first install)'
    }

    Write-Step "Swapping DLL at $CreditTargetPath"
    Copy-Item -LiteralPath $candidate.FullName -Destination $CreditTargetPath -Force -ErrorAction Stop
}
finally {
    Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host 'Credit Manager DLL updated.' -ForegroundColor Green
Write-Host "  target: $CreditTargetPath"
Write-Host "  backup: $backupFile"
Write-Host 'Next: start CPA and pass the pricing/effective gate. The probe is the ground truth — a wrong target would still serve the old plugin.'
