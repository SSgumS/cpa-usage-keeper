<#
.SYNOPSIS
    Offline tests for the trusted ZIP startup path in scripts/Start-CoworkerDeployment.ps1:
    checksum row selection, archive entry safety, exact coworker-deploy inventory
    (legacy 13-file and current 14-file generations), disk evidence with the WinSW
    pin check, safe expansion, restricted staging with ownership markers and owned
    cleanup, source refusal under replaceable roots, bilingual selection prompts with
    explicit checksum acknowledgement, and in-process dispatch that consumes exactly one
    ExitCode result object (native $LASTEXITCODE contamination included). Synthetic files
    only; nothing runs a packaged script. With -PackageZipPath and -PackageChecksumPath,
    the same evidence checks run against a real packaged ZIP plus tampered copies
    (release smoke step).

.EXAMPLE
    pwsh -NoProfile -File deploy/coworker/windows/tests/Test-CoworkerDeploymentPackage.ps1

.EXAMPLE
    pwsh -NoProfile -File deploy/coworker/windows/tests/Test-CoworkerDeploymentPackage.ps1 -PackageZipPath dist/cpa-usage-keeper_v2.2.2-coworker-beta01_windows_amd64.zip -PackageChecksumPath dist/checksums.txt
#>
[CmdletBinding()]
param(
    [string] $PackageZipPath,
    [string] $PackageChecksumPath
)

$ErrorActionPreference = 'Stop'
$launcherPath = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..\..\scripts\Start-CoworkerDeployment.ps1'))
. $launcherPath

$script:passed = 0
$script:failed = 0
function Check {
    param([string] $Name, [scriptblock] $Body)
    try {
        & $Body
        $script:passed++
    }
    catch {
        $script:failed++
        Write-Host "FAIL  $Name - $($_.Exception.Message)" -ForegroundColor Red
    }
}
function Expect {
    param([bool] $Condition, [string] $Message)
    if (-not $Condition) { throw $Message }
}
function Expect-Refusal {
    param([scriptblock] $Body, [string] $Pattern)
    $refusal = $null
    try { & $Body } catch { $refusal = $_.Exception.Message }
    if ($null -eq $refusal) { throw "Expected a refusal matching '$Pattern'." }
    if ($refusal -notmatch $Pattern) { throw "Refusal '$refusal' does not match '$Pattern'." }
}

# Scripted operator answers. An unscripted prompt fails the check instead of hanging.
$script:promptAnswers = [Collections.Generic.Queue[string]]::new()
$script:promptQuestions = [Collections.Generic.List[string]]::new()
$scriptedPrompt = {
    param([string] $Text)
    $script:promptQuestions.Add($Text)
    if ($script:promptAnswers.Count -eq 0) { throw "unexpected prompt: $Text" }
    return $script:promptAnswers.Dequeue()
}
function Set-PromptAnswers {
    param([string[]] $Answers)
    $script:promptAnswers.Clear()
    $script:promptQuestions.Clear()
    foreach ($answer in $Answers) { $script:promptAnswers.Enqueue($answer) }
}

$tag = 'v2.2.2-coworker-beta01'
$top = "cpa-usage-keeper_${tag}_windows_amd64"
$zipName = "$top.zip"
$winswContent = 'synthetic WinSW binary'
$winswSha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($winswContent))).ToLowerInvariant()
$commonContent = (@(
        '# synthetic pins'
        "`$script:KeeperVersion = '$tag'"
        "`$script:WinSWVersion = 'v3.0.0-alpha.11'"
        "`$script:WinSWFileName = 'WinSW-x64.exe'"
        "`$script:WinSWSha256 = '$winswSha256'"
    ) -join "`n") + "`n"
$installedScripts = @(
    'CoworkerKeeper.Common.ps1', 'Install-CoworkerKeeper.ps1', 'Register-CoworkerKeeperService.ps1',
    'Rollback-CoworkerKeeper.ps1', 'Test-CoworkerKeeperDeployment.ps1', 'Test-CreditManagerPricingGate.ps1',
    'Uninstall-CoworkerKeeper.ps1', 'Update-CreditManagerDll.ps1', 'Upgrade-CoworkerKeeper.ps1')
$docNames = @('configuration.md', 'configuration.zh.md', 'development.md', 'development.zh.md',
    'oidc.md', 'oidc.zh.md', 'upgrading.md', 'upgrading.zh.md')

function New-EntryRecord {
    param([string] $Name, [string] $Content)
    return [pscustomobject]@{ Name = $Name; Content = $Content }
}

function New-SyntheticPackageEntries {
    param([string] $CommonContent = $commonContent, [switch] $Legacy)
    $entries = [Collections.Generic.List[object]]::new()
    $entries.Add((New-EntryRecord -Name 'cpa-usage-keeper.exe' -Content 'synthetic keeper binary'))
    $entries.Add((New-EntryRecord -Name '.env.example' -Content 'SYNTHETIC=1'))
    $entries.Add((New-EntryRecord -Name 'README.md' -Content 'synthetic readme'))
    $entries.Add((New-EntryRecord -Name 'README.zh.md' -Content 'synthetic readme zh'))
    $entries.Add((New-EntryRecord -Name 'LICENSE' -Content 'synthetic license'))
    $entries.Add((New-EntryRecord -Name 'data/' -Content $null))
    $entries.Add((New-EntryRecord -Name 'docs/' -Content $null))
    foreach ($docName in $docNames) {
        $entries.Add((New-EntryRecord -Name "docs/$docName" -Content "synthetic $docName"))
    }
    $entries.Add((New-EntryRecord -Name 'coworker-deploy/' -Content $null))
    foreach ($scriptName in $installedScripts) {
        $content = if ($scriptName -eq 'CoworkerKeeper.Common.ps1') { $CommonContent } else { "synthetic $scriptName" }
        $entries.Add((New-EntryRecord -Name "coworker-deploy/$scriptName" -Content $content))
    }
    $entries.Add((New-EntryRecord -Name 'coworker-deploy/README.md' -Content 'synthetic bundle readme'))
    $entries.Add((New-EntryRecord -Name 'coworker-deploy/coworker-deploy-parser.exe' -Content 'synthetic parser'))
    $entries.Add((New-EntryRecord -Name 'coworker-deploy/WinSW-x64.exe' -Content $winswContent))
    $entries.Add((New-EntryRecord -Name 'coworker-deploy/WinSW-LICENSE.txt' -Content 'synthetic winsw license'))
    if (-not $Legacy) {
        $entries.Add((New-EntryRecord -Name 'coworker-deploy/Manage-CoworkerKeeper.ps1' -Content 'synthetic manager'))
    }
    return $entries.ToArray()
}

function ConvertTo-ZipEntries {
    param([object[]] $Entries, [string] $Top = $top)
    $prefixed = [Collections.Generic.List[object]]::new()
    $prefixed.Add((New-EntryRecord -Name "$Top/" -Content $null))
    foreach ($entry in $Entries) {
        $prefixed.Add((New-EntryRecord -Name "$Top/$($entry.Name)" -Content $entry.Content))
    }
    return $prefixed.ToArray()
}

function New-SyntheticZipFile {
    param([string] $Name, [object[]] $Entries)
    $zipPath = Join-Path $workRoot $Name
    $archive = [IO.Compression.ZipFile]::Open($zipPath, [IO.Compression.ZipArchiveMode]::Create)
    try {
        foreach ($entry in $Entries) {
            $created = $archive.CreateEntry($entry.Name)
            if ($null -ne $entry.Content) {
                $stream = $created.Open()
                try {
                    $bytes = [Text.Encoding]::UTF8.GetBytes([string] $entry.Content)
                    $stream.Write($bytes, 0, $bytes.Length)
                }
                finally { $stream.Dispose() }
            }
        }
    }
    finally { $archive.Dispose() }
    return $zipPath
}

function Write-SyntheticPackageTree {
    param([object[]] $Entries, [string] $PackageRoot)
    foreach ($entry in $Entries) {
        $relative = $entry.Name.TrimEnd('/').Replace('/', [IO.Path]::DirectorySeparatorChar)
        $target = Join-Path $PackageRoot $relative
        if ($entry.Name.EndsWith('/')) {
            New-Item -ItemType Directory -Path $target -Force | Out-Null
            continue
        }
        New-Item -ItemType Directory -Path (Split-Path -Parent $target) -Force | Out-Null
        [IO.File]::WriteAllText($target, [string] $entry.Content)
    }
}

function Write-ChecksumFile {
    param([string] $Path, [string[]] $Lines, [string] $LineEnding = "`n")
    [IO.File]::WriteAllText($Path, (($Lines -join $LineEnding) + $LineEnding))
}

# Writes Manage-CoworkerKeeper.ps1 with the given body into a fresh bundle and returns its package object.
function New-PlaceholderPackage {
    param([string] $Name, [string] $Body)
    $bundleDir = Join-Path (Join-Path (Join-Path $workRoot 'placeholders') $Name) 'coworker-deploy'
    New-Item -ItemType Directory -Path $bundleDir -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $bundleDir 'Manage-CoworkerKeeper.ps1') -Value $Body
    return [pscustomobject]@{
        Tag = $tag; Sha256 = ('a' * 64); SourcePath = ''; ZipPath = ''; StagingDirectory = ''
        Root = (Split-Path -Parent $bundleDir); BundleDir = $bundleDir; Generation = 'Current14'; Inventory = @(); Language = 'en'
    }
}

# Builds a folder with the given ZIP names (empty files) and checksum rows.
function New-SelectionFolder {
    param([string] $Name, [string[]] $ZipNames, [string[]] $ChecksumRows)
    $folder = Join-Path $workRoot $Name
    New-Item -ItemType Directory -Path $folder | Out-Null
    foreach ($zip in $ZipNames) { [IO.File]::WriteAllText((Join-Path $folder $zip), 'x') }
    if ($ChecksumRows.Count -gt 0) { Write-ChecksumFile -Path (Join-Path $folder 'checksums.txt') -Lines $ChecksumRows }
    return $folder
}

$workRoot = Join-Path ([IO.Path]::GetTempPath()) "coworker-deploy-package-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
New-Item -ItemType Directory -Path $workRoot | Out-Null

try {
    $currentEntries = ConvertTo-ZipEntries -Entries (New-SyntheticPackageEntries)
    $legacyEntries = ConvertTo-ZipEntries -Entries (New-SyntheticPackageEntries -Legacy)

    # --- Checksum rows ---------------------------------------------------------
    $checksumPath = Join-Path $workRoot 'checksums.txt'
    Check 'checksum: one matching row is selected and lowercased' {
        Write-ChecksumFile -Path $checksumPath -Lines @("$('AB' * 32)  other.tar.gz", "$('CD' * 32)  $zipName")
        $row = Get-CoworkerChecksumRow -ChecksumPath $checksumPath -ArchiveName $zipName
        Expect ($row.Sha256 -ceq ('cd' * 32)) 'row hash not lowercased'
    }
    Check 'checksum: binary-mode marker and CRLF line endings are accepted' {
        Write-ChecksumFile -Path $checksumPath -Lines @("$('ef' * 32) *$zipName") -LineEnding "`r`n"
        Expect ((Get-CoworkerChecksumRow -ChecksumPath $checksumPath -ArchiveName $zipName).Sha256 -ceq ('ef' * 32)) 'binary marker row not read'
    }
    Check 'checksum: duplicate rows for the archive are refused' {
        Write-ChecksumFile -Path $checksumPath -Lines @("$('aa' * 32)  $zipName", "$('bb' * 32)  $zipName")
        Expect-Refusal -Body { Get-CoworkerChecksumRow -ChecksumPath $checksumPath -ArchiveName $zipName } -Pattern 'exactly one checksum row.*found 2'
    }
    Check 'checksum: missing row is refused' {
        Write-ChecksumFile -Path $checksumPath -Lines @("$('aa' * 32)  other.zip")
        Expect-Refusal -Body { Get-CoworkerChecksumRow -ChecksumPath $checksumPath -ArchiveName $zipName } -Pattern 'found 0'
    }
    Check 'checksum: a name that only contains the archive name is not matched' {
        Write-ChecksumFile -Path $checksumPath -Lines @("$('aa' * 32)  prefix-$zipName")
        Expect-Refusal -Body { Get-CoworkerChecksumRow -ChecksumPath $checksumPath -ArchiveName $zipName } -Pattern 'found 0'
    }
    Check 'checksum: malformed line is refused' {
        Write-ChecksumFile -Path $checksumPath -Lines @("not-a-hash  $zipName")
        Expect-Refusal -Body { Get-CoworkerChecksumRow -ChecksumPath $checksumPath -ArchiveName $zipName } -Pattern 'Malformed checksum line 1'
    }
    Check 'archive checksum: matching bytes pass and tampered bytes are refused' {
        $archivePath = Join-Path $workRoot 'checksum-subject.zip'
        [IO.File]::WriteAllText($archivePath, 'synthetic archive bytes')
        $actual = (Get-FileHash -LiteralPath $archivePath -Algorithm SHA256).Hash.ToLowerInvariant()
        Write-ChecksumFile -Path $checksumPath -Lines @("$actual  $zipName")
        Expect ((Assert-CoworkerArchiveChecksum -ArchivePath $archivePath -ArchiveName $zipName -ChecksumPath $checksumPath) -ceq $actual) 'matching archive not accepted'
        Write-ChecksumFile -Path $checksumPath -Lines @("$('00' * 32)  $zipName")
        Expect-Refusal -Body { Assert-CoworkerArchiveChecksum -ArchivePath $archivePath -ArchiveName $zipName -ChecksumPath $checksumPath } -Pattern 'SHA-256 mismatch'
    }

    # --- Entry path safety -----------------------------------------------------
    Check 'entry path: backslash separators normalize to forward slashes' {
        $parsed = ConvertTo-CoworkerPackagePath -EntryName 'top\coworker-deploy\x.ps1'
        Expect ($parsed.Path -ceq 'top/coworker-deploy/x.ps1' -and -not $parsed.IsDirectory) "normalized to '$($parsed.Path)'"
        Expect ((ConvertTo-CoworkerPackagePath -EntryName 'top/data/').IsDirectory) 'trailing slash must mark a directory'
    }
    Check 'entry path: traversal, rooted, drive, empty, dot and reserved-character names are refused' {
        foreach ($unsafe in @('top/../evil.ps1', '../evil.ps1', '/abs.ps1', '\abs.ps1', 'C:\evil.ps1', 'top/a:b', 'top//a', 'top/./a', '', '/', 'top/bad*name')) {
            Expect-Refusal -Body { ConvertTo-CoworkerPackagePath -EntryName $unsafe } -Pattern 'Unsafe package entry'
        }
    }

    # --- ZIP evidence (pre-extraction) -----------------------------------------
    Check 'zip evidence: current 14-file package is Current14 with 27 files' {
        $zip = New-SyntheticZipFile -Name 'current.zip' -Entries $currentEntries
        $evidence = Get-CoworkerZipEvidence -ZipPath $zip -Tag $tag
        Expect ($evidence.Generation -eq 'Current14') "generation $($evidence.Generation)"
        Expect ($evidence.Files.Count -eq 27) "file count $($evidence.Files.Count)"
        Expect ($evidence.Pins.WinSWFileName -ceq 'WinSW-x64.exe') 'WinSW pin not read from the archive'
    }
    Check 'zip evidence: legacy 13-file package is Legacy13 with 26 files' {
        $zip = New-SyntheticZipFile -Name 'legacy.zip' -Entries $legacyEntries
        $evidence = Get-CoworkerZipEvidence -ZipPath $zip -Tag $tag
        Expect ($evidence.Generation -eq 'Legacy13') "generation $($evidence.Generation)"
        Expect ($evidence.Files.Count -eq 26) "file count $($evidence.Files.Count)"
    }
    Check 'zip evidence: backslash-separated entry names are accepted' {
        $backslashEntries = @($currentEntries | ForEach-Object { New-EntryRecord -Name $_.Name.Replace('/', '\') -Content $_.Content })
        $zip = New-SyntheticZipFile -Name 'backslash.zip' -Entries $backslashEntries
        Expect ((Get-CoworkerZipEvidence -ZipPath $zip -Tag $tag).Generation -eq 'Current14') 'backslash entries refused'
    }
    Check 'zip evidence: duplicate entries and case-only duplicates are refused' {
        $zip = New-SyntheticZipFile -Name 'dup.zip' -Entries ($currentEntries + (New-EntryRecord -Name "$top/cpa-usage-keeper.exe" -Content 'again'))
        Expect-Refusal -Body { Get-CoworkerZipEvidence -ZipPath $zip -Tag $tag } -Pattern 'Duplicate package entry'
        $zip = New-SyntheticZipFile -Name 'casedup.zip' -Entries ($currentEntries + (New-EntryRecord -Name "$top/readme.md" -Content 'lower'))
        Expect-Refusal -Body { Get-CoworkerZipEvidence -ZipPath $zip -Tag $tag } -Pattern 'Duplicate package entry'
    }
    Check 'zip evidence: traversal entry and entry outside the top folder are refused' {
        $zip = New-SyntheticZipFile -Name 'traversal.zip' -Entries ($currentEntries + (New-EntryRecord -Name "$top/../escape.ps1" -Content 'x'))
        Expect-Refusal -Body { Get-CoworkerZipEvidence -ZipPath $zip -Tag $tag } -Pattern 'Unsafe package entry'
        $zip = New-SyntheticZipFile -Name 'outside.zip' -Entries ($currentEntries + (New-EntryRecord -Name 'other/readme.md' -Content 'x'))
        Expect-Refusal -Body { Get-CoworkerZipEvidence -ZipPath $zip -Tag $tag } -Pattern 'outside'
    }
    Check 'zip evidence: unexpected extra file is refused' {
        $zip = New-SyntheticZipFile -Name 'extra.zip' -Entries ($currentEntries + (New-EntryRecord -Name "$top/coworker-deploy/extra.ps1" -Content 'x'))
        Expect-Refusal -Body { Get-CoworkerZipEvidence -ZipPath $zip -Tag $tag } -Pattern 'Unexpected package file.*extra.ps1'
    }
    Check 'zip evidence: missing .env.example is refused' {
        $entries = @($currentEntries | Where-Object { $_.Name -ne "$top/.env.example" })
        $zip = New-SyntheticZipFile -Name 'no-env.zip' -Entries $entries
        Expect-Refusal -Body { Get-CoworkerZipEvidence -ZipPath $zip -Tag $tag } -Pattern 'Missing package file.*\.env\.example'
    }
    Check 'zip evidence: missing WinSW binary is refused' {
        $entries = @($currentEntries | Where-Object { $_.Name -ne "$top/coworker-deploy/WinSW-x64.exe" })
        $zip = New-SyntheticZipFile -Name 'no-winsw.zip' -Entries $entries
        Expect-Refusal -Body { Get-CoworkerZipEvidence -ZipPath $zip -Tag $tag } -Pattern 'Missing package file.*WinSW-x64\.exe'
    }
    Check 'zip evidence: a missing installed script name is refused' {
        $entries = @($currentEntries | Where-Object { $_.Name -ne "$top/coworker-deploy/Upgrade-CoworkerKeeper.ps1" })
        $zip = New-SyntheticZipFile -Name 'no-upgrade.zip' -Entries $entries
        Expect-Refusal -Body { Get-CoworkerZipEvidence -ZipPath $zip -Tag $tag } -Pattern 'Missing package file.*Upgrade-CoworkerKeeper\.ps1'
    }
    Check 'zip evidence: missing data directory is refused' {
        $entries = @($currentEntries | Where-Object { $_.Name -ne "$top/data/" })
        $zip = New-SyntheticZipFile -Name 'no-data.zip' -Entries $entries
        Expect-Refusal -Body { Get-CoworkerZipEvidence -ZipPath $zip -Tag $tag } -Pattern "Missing package directory 'data'"
    }
    Check 'zip evidence: a file inside data is refused' {
        $zip = New-SyntheticZipFile -Name 'data-file.zip' -Entries ($currentEntries + (New-EntryRecord -Name "$top/data/state.db" -Content 'x'))
        Expect-Refusal -Body { Get-CoworkerZipEvidence -ZipPath $zip -Tag $tag } -Pattern 'Unexpected package file.*state\.db'
    }
    Check 'zip evidence: an extra docs file is refused' {
        $zip = New-SyntheticZipFile -Name 'extra-doc.zip' -Entries ($currentEntries + (New-EntryRecord -Name "$top/docs/notes.md" -Content 'x'))
        Expect-Refusal -Body { Get-CoworkerZipEvidence -ZipPath $zip -Tag $tag } -Pattern 'Unexpected package file.*notes\.md'
    }
    Check 'zip evidence: wrong top folder is refused' {
        $entries = @($currentEntries | ForEach-Object { New-EntryRecord -Name ($_.Name -replace '^cpa-usage-keeper_', 'other_') -Content $_.Content })
        $zip = New-SyntheticZipFile -Name 'wrong-top.zip' -Entries $entries
        Expect-Refusal -Body { Get-CoworkerZipEvidence -ZipPath $zip -Tag $tag } -Pattern 'outside'
    }
    Check 'zip evidence: KeeperVersion pin that differs from the tag is refused' {
        $wrongPin = New-SyntheticPackageEntries -CommonContent ($commonContent -replace [regex]::Escape($tag), 'v2.2.1-coworker-beta01')
        $zip = New-SyntheticZipFile -Name 'pin-mismatch.zip' -Entries (ConvertTo-ZipEntries -Entries $wrongPin)
        Expect-Refusal -Body { Get-CoworkerZipEvidence -ZipPath $zip -Tag $tag } -Pattern 'KeeperVersion pin'
    }
    Check 'zip evidence: duplicated KeeperVersion pin is refused' {
        $doubled = New-SyntheticPackageEntries -CommonContent ($commonContent + "`$script:KeeperVersion = '$tag'`n")
        $zip = New-SyntheticZipFile -Name 'pin-dup.zip' -Entries (ConvertTo-ZipEntries -Entries $doubled)
        Expect-Refusal -Body { Get-CoworkerZipEvidence -ZipPath $zip -Tag $tag } -Pattern 'Expected exactly one KeeperVersion pin in CoworkerKeeper\.Common\.ps1, found 2'
    }

    # --- Safe expansion and disk evidence (post-extraction) --------------------
    $extractRoot = Join-Path $workRoot 'extract-current'
    Check 'expansion: verified current archive extracts exactly the listed files' {
        $zip = New-SyntheticZipFile -Name 'expand-current.zip' -Entries $currentEntries
        Expand-CoworkerVerifiedArchive -ZipPath $zip -Destination $extractRoot | Out-Null
        $manager = Join-Path (Join-Path (Join-Path $extractRoot $top) 'coworker-deploy') 'Manage-CoworkerKeeper.ps1'
        Expect (Test-Path -LiteralPath $manager -PathType Leaf) 'manager not extracted'
    }
    Check 'expansion: destination that already exists is refused' {
        $zip = New-SyntheticZipFile -Name 'expand-again.zip' -Entries $currentEntries
        Expect-Refusal -Body { Expand-CoworkerVerifiedArchive -ZipPath $zip -Destination $extractRoot } -Pattern 'already exists'
    }
    Check 'disk evidence: extracted current package is Current14 with hashed inventory' {
        $evidence = Get-CoworkerPackageEvidence -PackageRoot (Join-Path $extractRoot $top) -Tag $tag
        Expect ($evidence.Generation -eq 'Current14') "generation $($evidence.Generation)"
        Expect ($evidence.Inventory.Count -eq 27) "inventory count $($evidence.Inventory.Count)"
        foreach ($item in $evidence.Inventory) {
            Expect ($item.Sha256 -match '^[0-9a-f]{64}$') "bad hash for $($item.RelativePath)"
        }
    }
    Check 'disk evidence: legacy 13-file source package is Legacy13' {
        $legacyRoot = Join-Path $workRoot 'source-legacy'
        Write-SyntheticPackageTree -Entries (New-SyntheticPackageEntries -Legacy) -PackageRoot (Join-Path $legacyRoot $top)
        $evidence = Get-CoworkerPackageEvidence -PackageRoot (Join-Path $legacyRoot $top) -Tag $tag
        Expect ($evidence.Generation -eq 'Legacy13') "generation $($evidence.Generation)"
        Expect ($evidence.Inventory.Count -eq 26) "inventory count $($evidence.Inventory.Count)"
    }
    Check 'disk evidence: WinSW bytes that differ from the pin are refused' {
        $tamperedRoot = Join-Path $workRoot 'source-tampered'
        Write-SyntheticPackageTree -Entries (New-SyntheticPackageEntries) -PackageRoot (Join-Path $tamperedRoot $top)
        [IO.File]::WriteAllText((Join-Path (Join-Path (Join-Path $tamperedRoot $top) 'coworker-deploy') 'WinSW-x64.exe'), 'swapped binary')
        Expect-Refusal -Body { Get-CoworkerPackageEvidence -PackageRoot (Join-Path $tamperedRoot $top) -Tag $tag } -Pattern 'WinSW SHA-256 mismatch'
    }
    Check 'disk evidence: an extra file on disk is refused' {
        $strayRoot = Join-Path $workRoot 'source-stray'
        Write-SyntheticPackageTree -Entries (New-SyntheticPackageEntries) -PackageRoot (Join-Path $strayRoot $top)
        [IO.File]::WriteAllText((Join-Path (Join-Path (Join-Path $strayRoot $top) 'coworker-deploy') 'stray.ps1'), 'x')
        Expect-Refusal -Body { Get-CoworkerPackageEvidence -PackageRoot (Join-Path $strayRoot $top) -Tag $tag } -Pattern 'Unexpected package file.*stray\.ps1'
    }
    Check 'generation gate: Legacy13 is refused for dispatch and Current14 passes' {
        Expect-Refusal -Body { Assert-CoworkerDispatchGeneration -Generation 'Legacy13' } -Pattern 'no release-only manager'
        Assert-CoworkerDispatchGeneration -Generation 'Current14'
    }

    # --- In-process dispatch: exactly one ExitCode result object ---------------
    Check 'dispatch: manager receives -VerifiedPackage and its ExitCode object is consumed' {
        $dispatchRoot = Join-Path $workRoot 'dispatch'
        Expand-CoworkerVerifiedArchive -ZipPath (New-SyntheticZipFile -Name 'dispatch.zip' -Entries $currentEntries) -Destination $dispatchRoot | Out-Null
        $packageRoot = Join-Path $dispatchRoot $top
        $bundleDir = Join-Path $packageRoot 'coworker-deploy'
        $placeholder = @'
param([pscustomobject] $VerifiedPackage)
[IO.File]::WriteAllText($env:COWORKER_TEST_DISPATCH_RECORD, "$($VerifiedPackage.Tag)|$($VerifiedPackage.Generation)|$($VerifiedPackage.BundleDir)|$($VerifiedPackage.Language)")
[pscustomobject]@{ ExitCode = [int] 3 }
'@
        Set-Content -LiteralPath (Join-Path $bundleDir 'Manage-CoworkerKeeper.ps1') -Value $placeholder
        $recordPath = Join-Path $dispatchRoot 'record.txt'
        $env:COWORKER_TEST_DISPATCH_RECORD = $recordPath
        try {
            $package = [pscustomobject]@{
                Tag = $tag; Sha256 = ('a' * 64); SourcePath = ''; ZipPath = ''; StagingDirectory = ''
                Root = $packageRoot; BundleDir = $bundleDir; Generation = 'Current14'; Inventory = @(); Language = 'fa'
            }
            $exitCode = Invoke-CoworkerVerifiedManager -Package $package
            Expect ($exitCode -eq 3) "exit code was $exitCode"
            Expect ((Get-Content -LiteralPath $recordPath -Raw) -ceq "$tag|Current14|$bundleDir|fa") 'manager did not receive the package object'
        }
        finally {
            Remove-Item -Path Env:COWORKER_TEST_DISPATCH_RECORD -ErrorAction SilentlyContinue
        }
    }
    Check 'dispatch: a prior native failure cannot change the manager result' {
        $global:LASTEXITCODE = 7
        $package = New-PlaceholderPackage -Name 'prior-native' -Body @'
[pscustomobject]@{ ExitCode = [int] 3 }
'@
        Expect ((Invoke-CoworkerVerifiedManager -Package $package) -eq 3) 'stale LASTEXITCODE 7 changed the result'
    }
    Check 'dispatch: a native failure inside the manager is ignored in favour of the ExitCode object' {
        $package = New-PlaceholderPackage -Name 'inner-native' -Body @'
& pwsh -NoProfile -Command 'exit 4'
[pscustomobject]@{ ExitCode = [int] 0 }
'@
        Expect ((Invoke-CoworkerVerifiedManager -Package $package) -eq 0) 'native exit 4 leaked into the result'
        Expect ($global:LASTEXITCODE -eq 4) 'native failure did not run; the contamination case is not exercised'
    }
    Check 'dispatch: result shape violations are refused' {
        $cases = @(
            @{ Name = 'no-output'; Body = ''; Pattern = 'returned 0 objects' }
            @{ Name = 'two-objects'; Body = "[pscustomobject]@{ ExitCode = [int] 0 }`n[pscustomobject]@{ ExitCode = [int] 0 }"; Pattern = 'returned 2 objects' }
            @{ Name = 'plain-int'; Body = '[int] 3'; Pattern = 'not a pscustomobject' }
            @{ Name = 'string-code'; Body = "[pscustomobject]@{ ExitCode = '3' }"; Pattern = 'not an integer' }
            @{ Name = 'long-code'; Body = "[pscustomobject]@{ ExitCode = [long] 3 }"; Pattern = 'not an integer' }
            @{ Name = 'out-of-range'; Body = "[pscustomobject]@{ ExitCode = [int] 9 }"; Pattern = 'outside 0\.\.3' }
            @{ Name = 'extra-property'; Body = "[pscustomobject]@{ ExitCode = [int] 0; Note = 'x' }"; Pattern = 'unexpected properties' }
            @{ Name = 'wrong-property'; Body = "[pscustomobject]@{ Code = [int] 0 }"; Pattern = 'unexpected properties' }
        )
        foreach ($case in $cases) {
            $package = New-PlaceholderPackage -Name "shape-$($case.Name)" -Body $case.Body
            Expect-Refusal -Body { Invoke-CoworkerVerifiedManager -Package $package } -Pattern $case.Pattern
        }
    }
    Check 'dispatch: missing release-only manager is refused before any call' {
        $emptyBundle = Join-Path $workRoot 'empty-bundle'
        New-Item -ItemType Directory -Path $emptyBundle | Out-Null
        $package = [pscustomobject]@{ Tag = $tag; BundleDir = $emptyBundle; Generation = 'Legacy13' }
        Expect-Refusal -Body { Invoke-CoworkerVerifiedManager -Package $package } -Pattern 'Manage-CoworkerKeeper\.ps1.*missing'
    }

    # --- Language and bilingual guidance ---------------------------------------
    Check 'language: explicit value is used without prompting; invalid value is refused' {
        Set-PromptAnswers @()
        Expect ((Resolve-CoworkerLanguage -Language 'en' -Prompt $scriptedPrompt) -ceq 'en') 'explicit en not kept'
        Expect ($script:promptQuestions.Count -eq 0) 'explicit language still prompted'
        Expect-Refusal -Body { Resolve-CoworkerLanguage -Language 'de' -Prompt $scriptedPrompt } -Pattern 'Unsupported language'
    }
    Check 'language: Enter and 2 select Persian; 1 selects English; other answers are refused' {
        Set-PromptAnswers @('', '2', '1', 'fa', 'en')
        Expect ((Resolve-CoworkerLanguage -Prompt $scriptedPrompt) -ceq 'fa') 'Enter did not default to fa'
        Expect ((Resolve-CoworkerLanguage -Prompt $scriptedPrompt) -ceq 'fa') '2 did not select fa'
        Expect ((Resolve-CoworkerLanguage -Prompt $scriptedPrompt) -ceq 'en') '1 did not select en'
        Expect ((Resolve-CoworkerLanguage -Prompt $scriptedPrompt) -ceq 'fa') 'fa answer not accepted'
        Expect ((Resolve-CoworkerLanguage -Prompt $scriptedPrompt) -ceq 'en') 'en answer not accepted'
        Set-PromptAnswers @('3')
        Expect-Refusal -Body { Resolve-CoworkerLanguage -Prompt $scriptedPrompt } -Pattern 'Unsupported language answer'
    }
    Check 'language: Persian and English message sets have the same keys and Persian text uses Persian script' {
        $englishKeys = @($script:Messages['en'].Keys | Sort-Object)
        $persianKeys = @($script:Messages['fa'].Keys | Sort-Object)
        Expect (($englishKeys -join ',') -ceq ($persianKeys -join ',')) 'message keys differ between languages'
        foreach ($key in $persianKeys) {
            Expect ([regex]::IsMatch($script:Messages['fa'][$key], '[\u0600-\u06FF]')) "Persian message '$key' has no Persian script"
        }
        $formatted = Get-CoworkerMessage -Language 'en' -Key 'ChecksumSibling' -Arguments @('C:\Downloads\checksums.txt')
        Expect ($formatted.Contains('C:\Downloads\checksums.txt')) 'sibling path not formatted into the message'
        Expect ((Get-CoworkerMessage -Language 'fa' -Key 'ChecksumSibling' -Arguments @('x')).Contains('YES')) 'Persian acknowledgement must still name YES'
    }

    # --- Source refusal under replaceable roots --------------------------------
    $replaceableRoot = Join-Path $workRoot 'replaceable\CLIProxyAPI'
    New-Item -ItemType Directory -Path $replaceableRoot -Force | Out-Null
    Check 'source refusal: a ZIP inside an installed or work-data root is refused and the original is untouched' {
        $insideZip = Join-Path $replaceableRoot $zipName
        [IO.File]::WriteAllText($insideZip, 'original bytes')
        Write-ChecksumFile -Path (Join-Path $workRoot 'refusal-checksums.txt') -Lines @("$('aa' * 32)  $zipName")
        Expect-Refusal -Body {
            Resolve-CoworkerPackageSelection -PackagePath $insideZip -ChecksumPath (Join-Path $workRoot 'refusal-checksums.txt') `
                -SearchDirectory $workRoot -Language 'en' -Prompt $scriptedPrompt -ReplaceableRoots @($replaceableRoot)
        } -Pattern 'installed application or work-data folder'
        Expect ([IO.File]::ReadAllText($insideZip) -ceq 'original bytes') 'original ZIP was modified'
    }
    Check 'source refusal: a checksum list inside a replaceable root is refused even when the ZIP is outside' {
        $outsideZip = Join-Path $workRoot $zipName
        [IO.File]::WriteAllText($outsideZip, 'x')
        $insideChecksum = Join-Path $replaceableRoot 'checksums.txt'
        Write-ChecksumFile -Path $insideChecksum -Lines @("$('aa' * 32)  $zipName")
        Expect-Refusal -Body {
            Resolve-CoworkerPackageSelection -PackagePath $outsideZip -ChecksumPath $insideChecksum `
                -SearchDirectory $workRoot -Language 'en' -Prompt $scriptedPrompt -ReplaceableRoots @($replaceableRoot)
        } -Pattern 'installed application or work-data folder'
    }
    Check 'source refusal: a ZIP reached through a link is refused' {
        $targetFolder = Join-Path $workRoot 'link-target'
        New-Item -ItemType Directory -Path $targetFolder | Out-Null
        $realZip = Join-Path $targetFolder $zipName
        [IO.File]::WriteAllText($realZip, 'x')
        $linkFolder = Join-Path $workRoot 'link-folder'
        New-Item -ItemType SymbolicLink -Path $linkFolder -Target $targetFolder | Out-Null
        Write-ChecksumFile -Path (Join-Path $targetFolder 'checksums.txt') -Lines @("$('aa' * 32)  $zipName")
        Expect-Refusal -Body {
            Resolve-CoworkerPackageSelection -PackagePath (Join-Path $linkFolder $zipName) -ChecksumPath (Join-Path $targetFolder 'checksums.txt') `
                -SearchDirectory $workRoot -Language 'en' -Prompt $scriptedPrompt
        } -Pattern 'link or junction'
    }
    Check 'source refusal: the fixed work-data root is refused for any Windows login' {
        $fixedWorkData = 'C:\Users\saeids\.cpa-usage-keeper-coworker'
        $roots = @(Get-CoworkerReplaceableRoots)
        Expect ($roots -contains $fixedWorkData) 'fixed work-data root is not in the replaceable list'
        $otherLoginZip = $fixedWorkData + [IO.Path]::DirectorySeparatorChar + $zipName
        Expect-Refusal -Body {
            Assert-CoworkerSourceLocation -Path $otherLoginZip -ReplaceableRoots $roots -Language 'en'
        } -Pattern 'installed application or work-data folder'
    }
    Check 'source refusal: sources outside every root are accepted when no root applies' {
        Write-ChecksumFile -Path (Join-Path $workRoot 'ok-checksums.txt') -Lines @("$('aa' * 32)  $zipName")
        Set-PromptAnswers @()
        $selection = Resolve-CoworkerPackageSelection -PackagePath (Join-Path $workRoot $zipName) -ChecksumPath (Join-Path $workRoot 'ok-checksums.txt') `
            -SearchDirectory $workRoot -Language 'en' -Prompt $scriptedPrompt -ReplaceableRoots @($replaceableRoot)
        Expect ($selection.ChecksumSource -ceq 'explicit') 'explicit checksum source not recorded'
        Expect ($script:promptQuestions.Count -eq 0) 'explicit paths must not prompt'
    }

    # --- Package selection and prompts -----------------------------------------
    Check 'selection: one package and a sibling checksum list are used only after YES' {
        $folder = New-SelectionFolder -Name 'selection-yes' -ZipNames @($zipName) -ChecksumRows @("$('aa' * 32)  $zipName")
        Set-PromptAnswers @('YES')
        $selection = Resolve-CoworkerPackageSelection -SearchDirectory $folder -Language 'en' -Prompt $scriptedPrompt
        Expect ($selection.Tag -ceq $tag -and $selection.ArchiveName -ceq $zipName) 'selection did not resolve tag and name'
        Expect ($selection.ChecksumSource -ceq 'acknowledged-sibling') "checksum source was $($selection.ChecksumSource)"
        Expect ($script:promptQuestions.Count -eq 1) 'expected exactly one acknowledgement prompt'
    }
    Check 'selection: a sibling checksum list is not trusted without acknowledgement' {
        $folder = New-SelectionFolder -Name 'selection-no-ack' -ZipNames @($zipName) -ChecksumRows @("$('aa' * 32)  $zipName")
        $otherChecksum = Join-Path $workRoot 'operator-checksums.txt'
        Write-ChecksumFile -Path $otherChecksum -Lines @("$('bb' * 32)  $zipName")
        Set-PromptAnswers @('', $otherChecksum)
        $selection = Resolve-CoworkerPackageSelection -SearchDirectory $folder -Language 'en' -Prompt $scriptedPrompt
        Expect ($selection.ChecksumPath -ceq $otherChecksum) 'sibling list was used without acknowledgement'
        Expect ($selection.ChecksumSource -ceq 'operator-selected') "checksum source was $($selection.ChecksumSource)"
        Expect ($script:promptQuestions.Count -eq 2) 'expected acknowledgement and checksum prompts'
    }
    Check 'selection: an explicit checksum list is used without prompting' {
        $folder = New-SelectionFolder -Name 'selection-explicit' -ZipNames @($zipName) -ChecksumRows @("$('aa' * 32)  $zipName")
        Set-PromptAnswers @()
        $selection = Resolve-CoworkerPackageSelection -PackagePath (Join-Path $folder $zipName) -ChecksumPath (Join-Path $folder 'checksums.txt') `
            -SearchDirectory $folder -Language 'en' -Prompt $scriptedPrompt
        Expect ($selection.ChecksumSource -ceq 'explicit') 'explicit checksum not recorded'
        Expect ($script:promptQuestions.Count -eq 0) 'explicit selection prompted'
    }
    Check 'selection: several packages are chosen by number and the chosen package keeps its own checksum row' {
        $folder = New-SelectionFolder -Name 'selection-several' `
            -ZipNames @($zipName, 'cpa-usage-keeper_v2.2.2-coworker-beta02_windows_amd64.zip') `
            -ChecksumRows @("$('aa' * 32)  $zipName", "$('cc' * 32)  cpa-usage-keeper_v2.2.2-coworker-beta02_windows_amd64.zip")
        Set-PromptAnswers @('2', 'YES')
        $selection = Resolve-CoworkerPackageSelection -SearchDirectory $folder -Language 'fa' -Prompt $scriptedPrompt
        Expect ($selection.ArchiveName -ceq 'cpa-usage-keeper_v2.2.2-coworker-beta02_windows_amd64.zip') "chose $($selection.ArchiveName)"
        Expect ($script:promptQuestions[0] -match '[\u0600-\u06FF]') 'Persian selection guidance not shown'
    }
    Check 'selection: an empty folder lists no numbered choices before asking for a path' {
        $folder = New-SelectionFolder -Name 'selection-no-zip' -ZipNames @() -ChecksumRows @()
        Set-PromptAnswers @('')
        $printed = & {
            try { Resolve-CoworkerPackageSelection -SearchDirectory $folder -Language 'en' -Prompt $scriptedPrompt } catch { }
        } *>&1 | ForEach-Object { [string]$_ }
        Expect (-not (@($printed) -match '^\s*\[\d+\]')) "numbered choices printed with no ZIP: $($printed -join ' | ')"
    }
    Check 'selection: an empty answer is refused and three invalid paths stop the prompt' {
        $folder = New-SelectionFolder -Name 'selection-empty' -ZipNames @() -ChecksumRows @()
        Set-PromptAnswers @('')
        Expect-Refusal -Body { Resolve-CoworkerPackageSelection -SearchDirectory $folder -Language 'en' -Prompt $scriptedPrompt } -Pattern 'No path was entered'
        Set-PromptAnswers @('nope-1', 'nope-2', 'nope-3')
        Expect-Refusal -Body { Resolve-CoworkerPackageSelection -SearchDirectory $folder -Language 'en' -Prompt $scriptedPrompt } -Pattern 'after 3 attempts'
    }
    Check 'selection: ARM64 and malformed release names are refused' {
        Expect-Refusal -Body { Get-CoworkerPackageTag -ArchiveName "cpa-usage-keeper_${tag}_windows_arm64.zip" } -Pattern 'not a Windows amd64'
        Expect-Refusal -Body { Get-CoworkerPackageTag -ArchiveName "cpa-usage-keeper_2.2.2_windows_amd64.zip" } -Pattern 'not a Windows amd64'
    }

    # --- Restricted staging, ownership and owned cleanup -----------------------
    Check 'staging: fresh folder is created under the ProgramData root with an ownership marker and removed only when owned' {
        $programDataRoot = Join-Path $workRoot 'programdata-sim'
        New-Item -ItemType Directory -Path $programDataRoot | Out-Null
        $staging = New-CoworkerProtectedStagingDirectory -ProgramDataRoot $programDataRoot
        $stagingRoot = Get-CoworkerStagingRoot -ProgramDataRoot $programDataRoot
        Expect ((Split-Path -Parent $staging) -ceq $stagingRoot) 'staging folder is not directly inside the staging root'
        Expect (Test-Path -LiteralPath (Join-Path $staging 'launcher-owner.json') -PathType Leaf) 'owner marker missing'
        $unowned = Join-Path $stagingRoot 'unowned'
        New-Item -ItemType Directory -Path $unowned | Out-Null
        Expect-Refusal -Body { Remove-CoworkerOwnedStagingDirectory -StagingDirectory $unowned -ProgramDataRoot $programDataRoot } -Pattern 'no launcher ownership marker'
        Expect-Refusal -Body { Remove-CoworkerOwnedStagingDirectory -StagingDirectory (Join-Path $workRoot 'elsewhere') -ProgramDataRoot $programDataRoot } -Pattern 'not directly inside'
        Remove-CoworkerOwnedStagingDirectory -StagingDirectory $staging -ProgramDataRoot $programDataRoot
        Expect (-not (Test-Path -LiteralPath $staging)) 'owned staging folder was not removed'
        Expect (Test-Path -LiteralPath $unowned) 'unowned folder was removed'
    }
    Check 'staging: a link at the deployment root is refused and nothing is created behind it' {
        $programDataRoot = Join-Path $workRoot 'programdata-link'
        New-Item -ItemType Directory -Path $programDataRoot | Out-Null
        $redirectTarget = Join-Path $workRoot 'redirect-target'
        New-Item -ItemType Directory -Path $redirectTarget | Out-Null
        New-Item -ItemType SymbolicLink -Path (Join-Path $programDataRoot 'CoworkerKeeperDeployment') -Target $redirectTarget | Out-Null
        Expect-Refusal -Body { New-CoworkerProtectedStagingDirectory -ProgramDataRoot $programDataRoot } -Pattern 'link or junction'
        Expect (-not (Test-Path -LiteralPath (Join-Path $redirectTarget 'staging'))) 'staging was created behind the link'
    }
    Check 'staging: a failure after creation removes only the directories this call created' {
        $programDataRoot = Join-Path $workRoot 'programdata-failure'
        New-Item -ItemType Directory -Path $programDataRoot | Out-Null
        $preExisting = Join-Path $programDataRoot 'CoworkerKeeperDeployment'
        New-Item -ItemType Directory -Path $preExisting | Out-Null
        [IO.File]::WriteAllText((Join-Path $preExisting 'keep.txt'), 'operator data')
        $savedMarkerWriter = ${function:Write-CoworkerStagingMarker}
        Set-Item -Path function:Write-CoworkerStagingMarker -Value { param([string] $Path, [string] $Id) throw 'injected marker failure' }
        try {
            Expect-Refusal -Body { New-CoworkerProtectedStagingDirectory -ProgramDataRoot $programDataRoot } -Pattern 'injected marker failure'
        }
        finally {
            Set-Item -Path function:Write-CoworkerStagingMarker -Value $savedMarkerWriter
        }
        Expect (Test-Path -LiteralPath (Join-Path $preExisting 'keep.txt') -PathType Leaf) 'pre-existing folder contents were removed'
        Expect (-not (Test-Path -LiteralPath (Join-Path $preExisting 'staging'))) 'staging folder created by the failed call was left behind'
    }
    Check 'staging on Windows: folders are created restricted to Administrators and SYSTEM' -Body {
        if (-not $IsWindows) { return }
        $programDataRoot = Join-Path $workRoot 'acl-sim'
        New-Item -ItemType Directory -Path $programDataRoot | Out-Null
        $staging = New-CoworkerProtectedStagingDirectory -ProgramDataRoot $programDataRoot
        try {
            foreach ($path in @($staging, (Split-Path -Parent $staging), (Split-Path -Parent (Split-Path -Parent $staging)))) {
                $acl = Get-Acl -LiteralPath $path
                Expect $acl.AreAccessRulesProtected "inheritance not disabled on $path"
                $sids = @($acl.Access | ForEach-Object { $_.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value } | Sort-Object)
                Expect (($sids -join ',') -ceq 'S-1-5-18,S-1-5-32-544') "unexpected grants on ${path}: $($sids -join ',')"
            }
        }
        finally {
            Remove-CoworkerOwnedStagingDirectory -StagingDirectory $staging -ProgramDataRoot $programDataRoot
        }
    }
    Check 'disk evidence on Windows: a junction inside the package is refused' -Body {
        if (-not $IsWindows) { return }
        $junctionRoot = Join-Path $workRoot 'junction-package'
        Write-SyntheticPackageTree -Entries (New-SyntheticPackageEntries) -PackageRoot (Join-Path $junctionRoot $top)
        New-Item -ItemType Junction -Path (Join-Path (Join-Path $junctionRoot $top) 'docs\link') -Target $workRoot | Out-Null
        Expect-Refusal -Body { Get-CoworkerPackageEvidence -PackageRoot (Join-Path $junctionRoot $top) -Tag $tag } -Pattern 'reparse point'
    }

    # --- Packaged ZIP smoke (release workflow only) ----------------------------
    if ($PackageZipPath) {
        $smokeZip = [IO.Path]::GetFullPath($PackageZipPath)
        $smokeChecksum = [IO.Path]::GetFullPath($PackageChecksumPath)
        $smokeName = Split-Path -Leaf $smokeZip
        $smokeTag = Get-CoworkerPackageTag -ArchiveName $smokeName
        $smokeTop = "cpa-usage-keeper_${smokeTag}_windows_amd64"
        Check 'packaged smoke: real ZIP matches its checksum row' {
            $sha = Assert-CoworkerArchiveChecksum -ArchivePath $smokeZip -ArchiveName $smokeName -ChecksumPath $smokeChecksum
            Expect ($sha.Length -eq 64) 'no SHA-256 computed'
        }
        Check 'packaged smoke: real ZIP has the exact current 14-file layout' {
            $evidence = Get-CoworkerZipEvidence -ZipPath $smokeZip -Tag $smokeTag
            Expect ($evidence.Generation -eq 'Current14') "generation $($evidence.Generation)"
        }
        Check 'packaged smoke: real ZIP expands to a matching disk inventory' {
            $smokeRoot = Join-Path $workRoot 'smoke-extract'
            Expand-CoworkerVerifiedArchive -ZipPath $smokeZip -Destination $smokeRoot | Out-Null
            $evidence = Get-CoworkerPackageEvidence -PackageRoot (Join-Path $smokeRoot $smokeTop) -Tag $smokeTag
            Expect ($evidence.Generation -eq 'Current14') "generation $($evidence.Generation)"
        }
        Check 'packaged smoke: tampered copy with an extra file is refused' {
            $tampered = Join-Path $workRoot 'smoke-extra.zip'
            Copy-Item -LiteralPath $smokeZip -Destination $tampered
            $archive = [IO.Compression.ZipFile]::Open($tampered, [IO.Compression.ZipArchiveMode]::Update)
            try { $archive.CreateEntry("$smokeTop/coworker-deploy/extra.ps1") | Out-Null } finally { $archive.Dispose() }
            Expect-Refusal -Body { Get-CoworkerZipEvidence -ZipPath $tampered -Tag $smokeTag } -Pattern 'Unexpected package file'
        }
        Check 'packaged smoke: tampered copy fails the original checksum row' {
            $tampered = Join-Path $workRoot 'smoke-checksum.zip'
            Copy-Item -LiteralPath $smokeZip -Destination $tampered
            $archive = [IO.Compression.ZipFile]::Open($tampered, [IO.Compression.ZipArchiveMode]::Update)
            try { $archive.CreateEntry("$smokeTop/coworker-deploy/extra.ps1") | Out-Null } finally { $archive.Dispose() }
            Expect-Refusal -Body { Assert-CoworkerArchiveChecksum -ArchivePath $tampered -ArchiveName $smokeName -ChecksumPath $smokeChecksum } -Pattern 'SHA-256 mismatch'
        }
    }
}
finally {
    Remove-Item -LiteralPath $workRoot -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -Path 'Env:COWORKER_TEST_DISPATCH_RECORD' -ErrorAction SilentlyContinue
    $global:LASTEXITCODE = 0
}

Write-Host "$($script:passed) passed, $($script:failed) failed"
if ($script:failed -gt 0) { exit 1 }
exit 0
