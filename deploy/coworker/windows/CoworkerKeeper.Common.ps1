# Shared constants and helpers for the coworker Keeper Windows deployment.
# Dot-sourced by every script in this folder; never run standalone.

$script:CoworkerAppRoot = 'C:\Program Files\CLIProxyAPI\cpa-usage-keeper-coworker'
$script:IncumbentAppRoot = 'C:\Program Files\CLIProxyAPI\cpa-usage-keeper'
$script:CoworkerConfigRoot = 'C:\Users\saeids\.cpa-usage-keeper-coworker'
# The keeper database lives in WORK_DIR, which is <config root>\data — the
# config root itself stays read-only for the service account so the env file
# inside it cannot be rewritten or deleted by the service. See the ACL layout
# in Install-CoworkerKeeper.ps1.
$script:CoworkerDataRoot = "$($script:CoworkerConfigRoot)\data"
$script:CoworkerServiceName = 'CPAUsageKeeperCoworker'
$script:CoworkerPort = 8319
$script:IncumbentKeeperHealthUrl = 'http://127.0.0.1:8318/healthz'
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
    param([Parameter(Mandatory)] [string] $EnvFilePath, [int] $Port)
    $base = ''
    if (Test-Path -LiteralPath $EnvFilePath -PathType Leaf) {
        try {
            $parsed = Read-DotenvText -Text ([System.Text.UTF8Encoding]::new($false, $true).GetString([IO.File]::ReadAllBytes($EnvFilePath)))
            $baseKey = $null
            foreach ($k in $parsed.Entries.Keys) {
                if ([string]::Equals($k, 'APP_BASE_PATH', [System.StringComparison]::OrdinalIgnoreCase)) { $baseKey = $k; break }
            }
            if ($baseKey) {
                $base = ([string]$parsed.Entries[$baseKey]).Trim()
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
            $base = ''
        }
    }
    return "http://127.0.0.1:$Port$(Join-UrlPathSegments -BasePath $base -Suffix 'healthz')"
}

# CoworkerHealthUrl is only the pre-env default: when the inherited config
# carries APP_BASE_PATH, every health endpoint lives under that prefix and a
# root-level probe 404s on a perfectly healthy keeper. Get-CoworkerHealthUrls
# derives the real ones from the deployed env wherever it exists.
$script:CoworkerHealthUrl = "http://127.0.0.1:$($script:CoworkerPort)/healthz"
$script:CoworkerServiceIdentity = "NT SERVICE\$($script:CoworkerServiceName)"
# Handoff file Register writes to prove exactly what firewall action it took
# (created / reconciled / none) — the caller must never infer it from a probe.
# Computed lazily: $env:TEMP is a Windows assumption and can be unset when the
# shared core is dot-sourced off-host (the test harnesses), and evaluating it
# eagerly here would break every consumer.
$script:CoworkerFwHandoffPath = Join-Path ([System.IO.Path]::GetTempPath()) 'coworker-firewall-handoff.txt'
# Proof-written by Register only AFTER winsw.xml is exclusively created — its
# presence is the ownership fact Install uses before deleting the XML on
# unwind, so a foreign file that appeared mid-install is never removed.
$script:CoworkerXmlHandoffPath = Join-Path ([System.IO.Path]::GetTempPath()) 'coworker-xml-created-handoff.txt'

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
    return Join-Path $script:CoworkerConfigRoot 'install-journal.txt'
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
    New-Item -ItemType Directory -Force -Path $script:CoworkerConfigRoot | Out-Null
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
}

# Pinned upstream artifacts. Hashes are verified at every install/upgrade;
# a mismatch stops the deployment before anything is replaced.
$script:KeeperVersion = 'v2.1.3-beta03'
$script:KeeperAssetName = "cpa-usage-keeper_$($script:KeeperVersion)_windows_amd64.zip"
$script:KeeperReleaseDownloadBase = "https://github.com/SSgumS/cpa-usage-keeper/releases/download/$($script:KeeperVersion)"
$script:CreditManagerVersion = 'v1.10.2-beta01'
$script:CreditManagerAssetName = "credit-manager_$($script:CreditManagerVersion.TrimStart('v'))_windows_amd64.zip"
$script:CreditManagerDownloadBase = "https://github.com/SSgumS/credit-manager/releases/download/$($script:CreditManagerVersion)"

# WinSW v3 = self-contained single-file .NET 8; runs on a vanilla Windows x64
# machine with no .NET runtime installed, which is why it is the pinned asset.
# Upstream publishes no checksums for v3 alphas, so this hash was computed from
# the downloaded release asset and is the trust anchor for every install.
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
    return Join-Path $script:CoworkerConfigRoot '.env'
}

# ---------------------------------------------------------------------------
# godotenv-compatible parsing/writing.
#
# The keeper reads its env with godotenv v1.5.1, whose real grammar is wider
# than the naive KEY=value split: `export ` prefix, whitespace around the
# separator, `:` as an alternative separator, dotted/lowercase keys, single
# and double quotes with different escaping, inline comments on unquoted
# values only when preceded by whitespace, and $VAR/${VAR} expansion from
# keys parsed earlier in the same file, last duplicate wins. Anything the
# scripts write that does not match this grammar either corrupts credentials
# (password containing ` #` or `$`) or silently loses overrides. These helpers
# implement exactly that grammar so transform output round-trips.
# ---------------------------------------------------------------------------

# Byte-faithful port of godotenv v1.5.1's stream parser (parser.go). The
# previous line-based implementation diverged in ways that corrupt real files:
# keys are case-SENSITIVE in godotenv (Go maps) but PowerShell hashtables
# collapse them; quoted values may span newlines; the expansion regex eats
# unmatched braces and parens; the quote trim strips ALL leading/trailing
# quote bytes regardless of escaping. Parsing on the UTF-8 bytes is safe
# because every structural character in the grammar is ASCII and multi-byte
# UTF-8 sequences never contain ASCII bytes.
#
# Returns: Entries = ordinal-casesensitive ordered map key -> value (last
# duplicate wins, same as godotenv), Lines = ordered list of statements:
# { Kind = 'entry', Key, Value } interleaved with { Kind = 'gap', Raw } —
# gaps are the verbatim whitespace/comment text between statements so the
# merge can round-trip trivia. Anything godotenv would reject throws here too.
function Read-DotenvText {
    param([Parameter(Mandatory)] [AllowEmptyString()] [string] $Text)
    # godotenv normalizes CRLF globally before parsing — even inside quotes.
    $normalized = $Text -replace "`r`n", "`n"
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($normalized)
    $n = $bytes.Length

    # godotenv's custom isSpace byte set: \t \v \f \r space 0x85 0xA0 — notably
    # WITHOUT line feed. unicode.IsSpace (used for statement-start skipping)
    # adds LF. Int comparisons throughout — never byte-cast a wide char.
    $isSpaceNoLF = { param($i) $i -eq 9 -or $i -eq 11 -or $i -eq 12 -or $i -eq 13 -or $i -eq 32 -or $i -eq 0x85 -or $i -eq 0xA0 }
    $isSpaceByte = { param($i) $i -eq 10 -or (& $isSpaceNoLF $i) }
    $decode = { param($b, $s, $len) [System.Text.Encoding]::UTF8.GetString($b, $s, $len) }
    # Trim custom-isSpace chars off both ends of a decoded string, matching
    # godotenv's TrimFunc exactly — .NET's Trim() would also eat Unicode
    # spaces godotenv keeps.
    $trimCustom = { param($s)
        $a = 0
        $z = $s.Length - 1
        while ($a -le $z -and (& $isSpaceNoLF ([int][char]$s[$a]))) { $a++ }
        while ($z -ge $a -and (& $isSpaceNoLF ([int][char]$s[$z]))) { $z-- }
        if ($z -lt $a) { return '' }
        return $s.Substring($a, $z - $a + 1)
    }

    # Length of the whitespace sequence at a byte position per unicode.IsSpace
    # (Go's statement-boundary whitespace test), or 0 when the bytes there are
    # not whitespace. Single-byte cases use the byte table; multibyte UTF-8
    # sequences are decoded and checked against the Unicode White Space
    # category, because a leading U+00A0/U+2000/... must skip exactly like Go.
    # .NET char.IsWhiteSpace covers the same table as Go's unicode.IsSpace.
    $unicodeSpaceLen = { param($upos)
        if ($upos -ge $n) { return 0 }
        $b0 = $bytes[$upos]
        if ($b0 -lt 0x80) {
            if ((& $isSpaceByte $b0)) { return 1 }
            return 0
        }
        $len = 0
        if (($b0 -band 0xE0) -eq 0xC0) { $len = 2 }
        elseif (($b0 -band 0xF0) -eq 0xE0) { $len = 3 }
        elseif (($b0 -band 0xF8) -eq 0xF0) { $len = 4 }
        else { return 0 }
        if (($upos + $len) -gt $n) { return 0 }
        $ch = [System.Text.Encoding]::UTF8.GetString($bytes, $upos, $len)[0]
        if ([char]::IsWhiteSpace($ch)) { return $len }
        return 0
    }

    # Decoded rune at a byte position: @{ Len = byte length; Code = code point }.
    # godotenv's isSpace is a RUNE predicate used through bytes.TrimLeftFunc /
    # IndexFunc, which decode UTF-8 — so U+00A0 (bytes C2 A0) trims as space
    # there while a byte-wise test sees 0xC2 and does not. Every whitespace
    # boundary must therefore compare code points, not bytes.
    $runeAt = { param($rpos)
        $b0 = $bytes[$rpos]
        $len = 1
        if (($b0 -band 0xE0) -eq 0xC0) { $len = 2 }
        elseif (($b0 -band 0xF0) -eq 0xE0) { $len = 3 }
        elseif (($b0 -band 0xF8) -eq 0xF0) { $len = 4 }
        if (($rpos + $len) -gt $n) { $len = 1 }
        $code = if ($len -eq 1) { [int]$b0 } else { [int][char]([System.Text.Encoding]::UTF8.GetString($bytes, $rpos, $len)[0]) }
        return @{ Len = $len; Code = $code }
    }
    # godotenv's custom isSpace rune set: \t \v \f \r space 0x85 0xA0.
    $isSpaceRune = { param($code) $code -eq 9 -or $code -eq 11 -or $code -eq 12 -or $code -eq 13 -or $code -eq 32 -or $code -eq 0x85 -or $code -eq 0xA0 }
    # Byte position of the first non-(custom isSpace) rune at or after a pos.
    $skipSpaceRunes = { param($spos)
        while ($spos -lt $n) {
            $r = & $runeAt $spos
            if (-not (& $isSpaceRune $r.Code)) { break }
            $spos += $r.Len
        }
        return $spos
    }

    $result = [ordered]@{
        Entries = [System.Collections.Specialized.OrderedDictionary]::new([System.StringComparer]::Ordinal)
        Lines   = [System.Collections.Generic.List[object]]::new()
    }

    $pos = 0
    while ($true) {
        # --- getStatementStart: skip unicode whitespace; skip comment lines ---
        $start = $pos
        while ($true) {
            while ($start -lt $n) {
                $ulen = (& $unicodeSpaceLen $start)
                if ($ulen -eq 0) { break }
                $start += $ulen
            }
            if ($start -ge $n) { $start = -1; break }
            if ($bytes[$start] -ne 0x23) { break }  # '#'
            $nl = $start
            while ($nl -lt $n -and $bytes[$nl] -ne 10) { $nl++ }
            if ($nl -ge $n) { $start = -1; break }
            $start = $nl + 1
        }
        if ($start -lt 0) {
            if ($pos -lt $n) {
                $result.Lines.Add([pscustomobject]@{ Kind = 'gap'; Raw = (& $decode $bytes $pos ($n - $pos)) })
            }
            break
        }
        if ($start -gt $pos) {
            $result.Lines.Add([pscustomobject]@{ Kind = 'gap'; Raw = (& $decode $bytes $pos ($start - $pos)) })
        }

        # --- locateKeyName ---
        # rune-wise space skipping: godotenv uses bytes.TrimLeftFunc(src, isSpace),
        # which decodes UTF-8 code points before testing.
        $p = & $skipSpaceRunes $start
        # strip lowercase 'export' exactly, only when followed by a space RUNE
        if (($p + 6) -le $n -and (& $decode $bytes $p 6) -ceq 'export') {
            if (($p + 6) -lt $n) {
                $rAfter = & $runeAt ($p + 6)
                if (& $isSpaceRune $rAfter.Code) {
                    $p += 6
                    $p = & $skipSpaceRunes $p
                }
            }
        }
        # godotenv errors "zero length string" when nothing remains after the
        # export/space trimming — a file ending in a bare 'export ' statement
        # is invalid there, not an empty-key entry.
        if ($p -ge $n) { throw 'zero length string' }
        $keyEnd = -1
        $sepEnd = -1
        $i = $p
        while ($i -lt $n) {
            $b = $bytes[$i]
            if ((& $isSpaceNoLF $b)) { $i++; continue }
            if ($b -eq 0x3D -or $b -eq 0x3A) {  # '=' ':'
                $keyEnd = $i
                $sepEnd = $i + 1
                break
            }
            if ($b -eq 0x5F) { $i++; continue }  # '_'
            $ch = [char]$b
            if ([char]::IsLetter($ch) -or [char]::IsNumber($ch) -or $b -eq 0x2E) { $i++; continue }
            # No source fragment: the surrounding text may be a credential.
            throw "unexpected character '$([char]$b)' at byte offset $i in a variable name"
        }
        if ($keyEnd -ge 0) {
            $key = (& $decode $bytes $p ($keyEnd - $p))
            # godotenv trims trailing unicode whitespace off the key only.
            $key = $key.TrimEnd()
        }
        else {
            # No separator before EOF: godotenv yields the pathological empty
            # key with the whole rest as its value. Bug-for-bug faithful.
            $key = ''
            $sepEnd = $p
        }
        $vp = if ($keyEnd -ge 0) { $sepEnd } else { $p }
        # Rune-wise: bytes.TrimLeftFunc(src[offset:], isSpace) after the separator.
        $vp = & $skipSpaceRunes $vp

        # --- extractVarValue ---
        $value = ''
        $restPos = $vp
        if ($vp -lt $n -and ($bytes[$vp] -eq 0x27 -or $bytes[$vp] -eq 0x22)) {  # '\'' '"'
            $quote = $bytes[$vp]
            $end = -1
            for ($j = $vp + 1; $j -lt $n; $j++) {
                if ($bytes[$j] -eq $quote -and $bytes[$j - 1] -ne 0x5C) { $end = $j; break }
            }
            if ($end -lt 0) {
                # No source fragment, no key name: an unterminated quoted value
                # is precisely the case where the quoted text is a password.
                throw "unterminated quoted value starting at byte offset $vp"
            }
            # godotenv trims ALL leading/trailing quote bytes from the raw
            # segment — escape-agnostic. A content-final escaped quote is eaten
            # by this trim, which is why the writer must reject such values.
            $lo = $vp
            $hi = $end - 1
            while ($lo -le $hi -and $bytes[$lo] -eq $quote) { $lo++ }
            while ($hi -ge $lo -and $bytes[$hi] -eq $quote) { $hi-- }
            $inner = if ($hi -ge $lo) { (& $decode $bytes $lo ($hi - $lo + 1)) } else { '' }
            if ($quote -eq 0x22) {
                $inner = Expand-DotenvEscapes -Value $inner
                $value = Expand-DotenvValue -Value $inner -Entries $result.Entries
            }
            else {
                $value = $inner
            }
            $restPos = $end + 1
        }
        else {
            # Unquoted: to end of line, then strip the LAST whitespace-preceded
            # hash scanning backward — 'foo # comment # more' keeps 'foo # comment'.
            $eol = $vp
            while ($eol -lt $n -and $bytes[$eol] -ne 10 -and $bytes[$eol] -ne 13) { $eol++ }
            $line = if ($eol -gt $vp) { (& $decode $bytes $vp ($eol - $vp)) } else { '' }
            $endOfVar = $line.Length
            if ($endOfVar -gt 0) {
                for ($k = $endOfVar - 1; $k -gt 0; $k--) {
                    if ($line[$k] -eq '#') {
                        if ((& $isSpaceNoLF ([int][char]$line[$k - 1]))) { $endOfVar = $k; break }
                    }
                }
            }
            $v = (& $trimCustom $line.Substring(0, $endOfVar))
            $value = Expand-DotenvValue -Value $v -Entries $result.Entries
            $restPos = $eol
        }

        $result.Entries[$key] = $value
        $result.Lines.Add([pscustomobject]@{ Kind = 'entry'; Key = $key; Value = $value })
        $pos = $restPos
    }
    return $result
}

# Mirrors godotenv's expandEscapes exactly, in its exact order. Pass 1 scans
# NON-OVERLAPPING backslash pairs left to right (regex `\\.`) and translates
# only lowercase \n and \r — comparisons must be case-SENSITIVE (-ceq) because
# PowerShell -eq ignores case and would turn `\N` into a newline godotenv
# never produces. Pass 2 (regex `\\([^$])`) strips the backslash before any
# non-$ character in what remains — `\$` keeps its backslash so
# expandVariables can still recognize it as an escaped dollar.
function Expand-DotenvEscapes {
    param([Parameter(Mandatory)] [AllowEmptyString()] [string] $Value)
    $pass1 = [regex]::Replace($Value, '\\(.)', {
        param($m)
        $c = $m.Groups[1].Value
        if ($c -ceq 'n') { return "`n" }
        if ($c -ceq 'r') { return "`r" }
        return $m.Value
    })
    return $pass1 -replace '\\([^$])', '$1'
}

# Faithful port of godotenv's expandVariables, regex included:
#   (\\)?(\$)(\()?\{?([A-Z0-9_]+)?\}?
# Consequences that look wrong but are correct: the brace and its close are
# both optional, so '${A' expands and '$A}' eats the brace; the '(\()?' group
# means '$(A)' EXPANDS (the upstream dead-code check never inhibits it); a
# backslash-escaped match drops only the backslash and stays literal; unknown
# keys expand to empty; lowercase/dotted names are outside the charset and
# stay literal. Keys are compared ordinally — godotenv maps are case-sensitive.
function Expand-DotenvValue {
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Value,
        [Parameter(Mandatory)] $Entries
    )
    return [regex]::Replace($Value, '(\\)?(\$)(\()?\{?([A-Z0-9_]+)?\}?', {
        param($m)
        if ($m.Groups[1].Success -and $m.Groups[1].Value -eq '\') {
            return $m.Value.Substring(1)
        }
        $name = $m.Groups[4].Value
        if ($name.Length -gt 0) {
            if ($Entries.Contains($name)) { return [string]$Entries[$name] }
            return ''
        }
        return $m.Value
    })
}

# Emits a key in a form godotenv reads back as that same key. A key whose own
# text begins with 'export' followed by whitespace would be re-stripped by
# locateKeyName on reparse — 'export LABEL=v' reads back as key 'LABEL', a
# silent rename of a valid inherited key. Prepending another 'export ' makes
# the parser strip exactly one prefix and keep the real name.
# True when a key begins with 'export' followed by one of godotenv's custom
# isSpace bytes (tab, vtab, formfeed, CR, space, 0x85, 0xA0) — the exact
# condition under which locateKeyName would strip the prefix on reparse.
function Test-DotenvExportPrefix {
    param([Parameter(Mandatory)] [AllowEmptyString()] [string] $Key)
    if ($Key.Length -le 6) { return $false }
    if (-not $Key.StartsWith('export', [System.StringComparison]::Ordinal)) { return $false }
    $c = [int][char]$Key[6]
    return ($c -eq 9 -or $c -eq 11 -or $c -eq 12 -or $c -eq 13 -or $c -eq 32 -or $c -eq 0x85 -or $c -eq 0xA0)
}

function Format-DotenvKeyForEmission {
    param([Parameter(Mandatory)] [AllowEmptyString()] [string] $Key)
    if (Test-DotenvExportPrefix -Key $Key) { return "export $Key" }
    return $Key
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

# Serializes one value so godotenv reads back exactly the same string.
# Single quotes are fully literal in godotenv and cannot contain a quote
# character, so values with a single quote fall back to double-quoted with
# the correct escapes; plain safe values stay bare for readability.
function ConvertTo-DotenvValue {
    param([Parameter(Mandatory)] [AllowEmptyString()] [string] $Value)
    # Ordinal everywhere: PowerShell's culture-aware comparisons treat zero-width
    # characters (U+200D, U+FEFF) as empty — a nonzero-length secret must never
    # collapse into '' or falsely match a suffix check.
    if ($Value.Length -eq 0) { return "''" }
    # Bare-first, proven by round-trip: godotenv unquoted values keep interior
    # whitespace (only the ends are trimmed), so `C:\Program Files\` is a
    # perfectly valid bare value even though it contains spaces. Quoting when
    # bare would do is not wrong, but REFUSING a valid bare value outright is.
    # The proof is ordinal re-parse through the same grammar the keeper reads.
    # Only newlines are excluded up front: an unquoted '#' is only a comment
    # when preceded by whitespace, and the round-trip below proves whether a
    # given spelling survives. Skipping '#' here would refuse `abc#def\` that
    # both Go and this reader parse to identical bytes.
    if (-not ($Value.Contains("`n") -or $Value.Contains("`r"))) {
        # A failed bare PARSE is a failed candidate, not a writer failure —
        # a value beginning with a quote character can be unparseable bare yet
        # perfectly representable in quotes. Fall through instead of throwing.
        try {
            $reparsed = Read-DotenvText -Text "K=$Value"
            if ([string]::Equals([string]$reparsed.Entries['K'], $Value, [System.StringComparison]::Ordinal)) {
                return $Value
            }
        }
        catch {
            # bare candidate unparseable — fall through to quoted serialization
        }
    }
    # godotenv's quote-terminator scan treats ANY quote preceded by a backslash
    # as escaped — it does not understand that \\ is an escaped backslash. A
    # value ending in '\' therefore makes godotenv skip the closing quote and
    # corrupt every following line of the env file. There is no serialization
    # that survives this; reject loudly instead of corrupting the file.
    if ($Value.EndsWith('\', [System.StringComparison]::Ordinal)) {
        throw "Cannot serialize env value ending in a backslash: godotenv would misparse the closing quote. Change the value (e.g. remove the trailing backslash)."
    }
    # Single quotes are the preferred path when the value contains no single
    # quote AND no carriage return: content is fully literal and godotenv's
    # stream parser carries a bare LF inside quotes fine. A CR is different —
    # godotenv normalizes every CRLF pair to LF before parsing, so a literal
    # CRLF inside single quotes silently becomes LF and the value changes
    # bytes on reparse. Such values take the double-quoted path, where \r is
    # escaped to two ASCII bytes and survives normalization untouched.
    if (-not $Value.Contains("'") -and -not $Value.Contains("`r")) {
        return "'" + $Value + "'"
    }
    # A value ending in a double quote is NOT automatically unrepresentable:
    # godotenv trims trailing quote bytes off the raw segment, but if the final
    # escaped quote is followed by an expansion that yields nothing, the trim
    # stops on the expansion text and the quote survives. Emit that form and
    # PROVE it by re-parsing — so a key that happens to define the pad name
    # cannot silently corrupt the value.
    if ($Value.EndsWith('"', [System.StringComparison]::Ordinal)) {
        $escapedQ = $Value -replace '\\', '\\' -replace '\$', '\$'
        $escapedQ = $escapedQ -replace '"', '\"' -replace "`n", '\n' -replace "`r", '\r'
        $pad = '__COWORKER_EMPTY_PAD__'
        $candidate = '"' + $escapedQ + '${' + $pad + '}"'
        try {
            $rp = Read-DotenvText -Text "K=$candidate"
            if ([string]::Equals([string]$rp.Entries['K'], $Value, [System.StringComparison]::Ordinal)) {
                return $candidate
            }
        }
        catch {
            # fall through to the loud rejection below
        }
        throw "Cannot serialize env value ending in a double quote: no byte-exact spelling survived re-parsing (the pad key may be defined in this env). Change the value."
    }
    # Escape order matters: backslashes first, then the rest, or the escapes
    # themselves get re-escaped. $ must be neutralized inside double quotes or
    # godotenv expands it. Literal newlines are escaped here because the
    # double-quoted form is the fallback — single quotes carry them raw.
    $escaped = $Value -replace '\\', '\\' -replace '\$', '\$'
    $escaped = $escaped -replace '"', '\"' -replace "`n", '\n' -replace "`r", '\r'
    return '"' + $escaped + '"'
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
    $base = ''
    $envPath = Get-CoworkerEnvPath
    if (Test-Path -LiteralPath $envPath -PathType Leaf) {
        try {
            $entries = Read-CoworkerEnv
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
            # Unparseable env: fall back to root URLs — the deployment gate
            # will surface the real problem downstream.
            $base = ''
        }
    }
    return @{
        Health  = "http://127.0.0.1:$($script:CoworkerPort)$(Join-UrlPathSegments -BasePath $base -Suffix 'healthz')"
        Readyz  = "http://127.0.0.1:$($script:CoworkerPort)$(Join-UrlPathSegments -BasePath $base -Suffix 'readyz')"
        Base    = $base
    }
}

# Legacy reader used by the deployment gates; replaced by Read-DotenvText but
# kept as a thin wrapper so every consumer shares exactly one grammar.
function Read-CoworkerEnv {
    $path = Get-CoworkerEnvPath
    if (-not (Test-Path -LiteralPath $path)) {
        throw "Coworker env file not found at $path — install first."
    }
    # Strict bytes-level read, same policy as the installer: ReadAllText strips
    # a UTF-8 BOM and substitutes U+FFFD for malformed sequences, so a file
    # godotenv REJECTS would be silently accepted here and the gate would
    # validate a different value than the keeper reads.
    $parsed = Read-DotenvText -Text ([System.Text.UTF8Encoding]::new($false, $true).GetString([IO.File]::ReadAllBytes($path)))
    # godotenv keys are case-sensitive; a plain @{} hashtable would collapse
    # case-distinct keys, so consumers get the ordinal dictionary itself.
    return $parsed.Entries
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
