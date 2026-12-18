<#
.SYNOPSIS
    Trusted startup for the guided Coworker Keeper deployment. Verifies one local
    Windows amd64 release ZIP against an independent trusted checksum list, stages a
    private copy in an administrator-only folder, validates the package without
    executing any of its code, then dispatches the verified release-only manager
    in-process.

.DESCRIPTION
    Provisioned once from an approved checkout or managed software channel and kept
    outside the installed application, the work data and the incoming archive. Its
    version is independent of the package it starts, and it never runs code from the
    ZIP to verify the ZIP.

    Trust: the checksum list must come from the approved release source. A checksums.txt
    beside the ZIP is used only after the operator types YES, or when it is passed with
    -ChecksumPath. The ZIP and checksum list must not sit inside the installed application
    or work-data folders, and no component of their path may be a link or junction.

    Dispatch contract: after every check passes, the launcher calls
        $results = @(& $verifiedManager -VerifiedPackage $package)
    in-process, where $verifiedManager is <package BundleDir>\Manage-CoworkerKeeper.ps1.
    The manager must return exactly one [pscustomobject] with a single ExitCode integer
    in 0..3 on the success stream. Native $LASTEXITCODE values are never consulted.
    The package object has properties Tag, Sha256, SourcePath, ZipPath, StagingDirectory,
    Root, BundleDir, Generation, Inventory and Language ('fa' or 'en'). ZipPath and
    StagingDirectory are valid only while the manager runs; the staging folder is deleted
    afterwards.

    Exit codes: the manager's ExitCode when dispatched; 2 when the manager throws or
    returns a malformed result; 1 when the launcher refuses or stops before dispatch.

.PARAMETER Language
    'fa' (Persian) or 'en' (English). When omitted, the launcher asks at startup; Enter
    selects Persian.

.EXAMPLE
    pwsh -NoProfile -File .\Start-CoworkerDeployment.ps1

.EXAMPLE
    pwsh -NoProfile -File .\Start-CoworkerDeployment.ps1 -PackagePath C:\Downloads\cpa-usage-keeper_v2.2.2-coworker-beta01_windows_amd64.zip -ChecksumPath C:\Downloads\checksums.txt -Language en
#>
param(
    [string] $PackagePath,
    [string] $ChecksumPath,
    [ValidateSet('fa', 'en')] [string] $Language
)

$ErrorActionPreference = 'Stop'

$script:ReleaseOnlyManagerName = 'Manage-CoworkerKeeper.ps1'
$script:InstalledScriptNames = @(
    'CoworkerKeeper.Common.ps1', 'Install-CoworkerKeeper.ps1', 'Register-CoworkerKeeperService.ps1',
    'Rollback-CoworkerKeeper.ps1', 'Test-CoworkerKeeperDeployment.ps1', 'Test-CreditManagerPricingGate.ps1',
    'Uninstall-CoworkerKeeper.ps1', 'Update-CreditManagerDll.ps1', 'Upgrade-CoworkerKeeper.ps1')
$script:RootFileNames = @('cpa-usage-keeper.exe', '.env.example', 'README.md', 'README.zh.md', 'LICENSE')
$script:DocFileNames = @('configuration.md', 'configuration.zh.md', 'development.md', 'development.zh.md',
    'oidc.md', 'oidc.zh.md', 'upgrading.md', 'upgrading.zh.md')
$script:RequiredDirectoryNames = @('coworker-deploy', 'data', 'docs')
$script:ArchiveNamePattern = '^cpa-usage-keeper_(?<tag>v\d+\.\d+\.\d+(?:-[0-9A-Za-z.]+)*)_windows_amd64\.zip$'
$script:DeploymentFolderName = 'CoworkerKeeperDeployment'
$script:StagingFolderName = 'staging'
$script:OwnerMarkerName = 'launcher-owner.json'
$script:AdministratorsSid = 'S-1-5-32-544'
$script:SystemSid = 'S-1-5-18'

# Keep these strings in step with the operator guidance. Persian is the default language.
$script:Messages = @{
    en = @{
        Staging           = 'Staging: creates a private administrator-only folder under ProgramData and copies the ZIP into it. Staging changes nothing on this host beyond that folder; the folder is deleted when the launcher exits. The original ZIP is not modified.'
        ZipPrompt         = 'Enter the full path of the release ZIP (cpa-usage-keeper_<tag>_windows_amd64.zip) from the approved source'
        ZipChoice         = 'Several release ZIPs were found. Enter a number from the list, or the full path'
        ChecksumPrompt    = 'Enter the full path of the trusted checksums.txt from the approved release source. It is a separate file: sitting next to the ZIP does not make it trusted'
        ChecksumSibling   = 'A checksums.txt was found beside the ZIP: {0}. A file beside the ZIP is not trusted by itself. Type YES only if you obtained this list from the approved release source; press Enter to choose another file'
        NotFound          = 'File not found. Try again, or press Ctrl+C to stop.'
        RefusedReplaceable = "'{0}' is inside an installed application or work-data folder that this deployment replaces. Copy the ZIP and checksums.txt to a folder outside those locations and try again."
    }
    fa = @{
        Staging           = 'آماده‌سازی: یک پوشه خصوصی فقط برای مدیران زیر ProgramData ساخته و یک کپی از ZIP داخل آن گذاشته می‌شود. این مرحله جز همان پوشه چیزی روی این میزبان تغییر نمی‌دهد؛ پوشه هنگام خروج حذف می‌شود و ZIP اصلی تغییر نمی‌کند.'
        ZipPrompt         = 'مسیر کامل ZIP انتشار (cpa-usage-keeper_<tag>_windows_amd64.zip) را از منبع تأییدشده وارد کنید'
        ZipChoice         = 'چند ZIP انتشار پیدا شد. شماره یکی از فهرست را وارد کنید یا مسیر کامل را تایپ کنید'
        ChecksumPrompt    = 'مسیر کامل checksums.txt مورد اعتماد را از منبع تأییدشده انتشار وارد کنید. این فایل جداگانه است و نزدیک بودنش به ZIP آن را مورد اعتماد نمی‌کند'
        ChecksumSibling   = 'checksums.txt کنار ZIP پیدا شد: {0}. فایلی که کنار ZIP باشد به‌تنهایی قابل اعتماد نیست. فقط اگر این فهرست را از منبع تأییدشده انتشار گرفته‌اید YES تایپ کنید؛ برای انتخاب فایل دیگر Enter بزنید'
        NotFound          = 'فایل پیدا نشد. دوباره تلاش کنید یا Ctrl+C را بزنید.'
        RefusedReplaceable = "مسیر '{0}' داخل پوشه نصب یا داده‌ای است که این استقرار آن را جایگزین می‌کند. ZIP و checksums.txt را به پوشه‌ای خارج از این مسیرها کپی کنید و دوباره تلاش کنید."
    }
}

function Get-CoworkerMessage {
    param(
        [Parameter(Mandatory)] [ValidateSet('fa', 'en')] [string] $Language,
        [Parameter(Mandatory)] [string] $Key,
        [object[]] $Arguments = @()
    )
    $text = $script:Messages[$Language][$Key]
    if ($null -eq $text) { throw "No '$Language' message for '$Key'." }
    if ($Arguments.Count -eq 0) { return $text }
    return [string]::Format([Globalization.CultureInfo]::InvariantCulture, $text, $Arguments)
}

function Resolve-CoworkerLanguage {
    param(
        [string] $Language,
        [Parameter(Mandatory)] [scriptblock] $Prompt
    )
    if ($Language) {
        if ($Language -cnotin @('fa', 'en')) { throw "Unsupported language '$Language'." }
        return $Language
    }
    $answer = ([string] (& $Prompt 'Language / زبان: 1 = English, 2 = فارسی (Enter = فارسی)')).Trim().ToLowerInvariant()
    switch ($answer) {
        '' { return 'fa' }
        '2' { return 'fa' }
        'fa' { return 'fa' }
        '1' { return 'en' }
        'en' { return 'en' }
        default { throw "Unsupported language answer '$answer'. Enter 1, 2 or press Enter." }
    }
}

function Assert-CoworkerWindowsHost {
    if (-not $IsWindows) { throw 'Start-CoworkerDeployment runs only on Windows.' }
    if ([Runtime.InteropServices.RuntimeInformation]::OSArchitecture -ne [Runtime.InteropServices.Architecture]::X64) {
        throw 'Start-CoworkerDeployment supports Windows amd64 only.'
    }
}

function Assert-CoworkerAdministrator {
    $principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'Administrator rights are required. Reopen PowerShell 7 as administrator and run the launcher again.'
    }
}

function Assert-CoworkerInteractiveSession {
    if (-not [Environment]::UserInteractive -or [Console]::IsInputRedirected) {
        throw 'Guided deployment needs an interactive console. Redirected input is refused.'
    }
}

function Get-CoworkerReplaceableRoots {
    # Mirrors the install and work-data roots named in CoworkerKeeper.Common.ps1 without dot-sourcing it.
    $roots = [Collections.Generic.List[string]]::new()
    if ($env:ProgramFiles) { $roots.Add((Join-Path $env:ProgramFiles 'CLIProxyAPI')) }
    if ($env:ProgramData) { $roots.Add((Join-Path $env:ProgramData 'CPAUsageKeeperCoworker')) }
    if ($env:USERPROFILE) { $roots.Add((Join-Path $env:USERPROFILE '.cpa-usage-keeper-coworker')) }
    # Fixed work-data root from CoworkerKeeper.Common.ps1. It does not depend on the current login,
    # so a source under another Windows user's work data is refused as well.
    $roots.Add('C:\Users\saeids\.cpa-usage-keeper-coworker')
    return $roots.ToArray()
}

function Assert-CoworkerSourceLocation {
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]] $ReplaceableRoots,
        [Parameter(Mandatory)] [ValidateSet('fa', 'en')] [string] $Language
    )
    $fullPath = [IO.Path]::GetFullPath($Path)
    Assert-CoworkerNoReparsePoint -Path $fullPath
    foreach ($root in $ReplaceableRoots) {
        $rootPrefix = [IO.Path]::GetFullPath($root).TrimEnd([IO.Path]::DirectorySeparatorChar) + [IO.Path]::DirectorySeparatorChar
        if ($fullPath.StartsWith($rootPrefix, [StringComparison]::OrdinalIgnoreCase)) {
            throw (Get-CoworkerMessage -Language $Language -Key 'RefusedReplaceable' -Arguments @($fullPath))
        }
    }
}

function Read-CoworkerFilePath {
    param(
        [Parameter(Mandatory)] [string] $Question,
        [Parameter(Mandatory)] [scriptblock] $Prompt,
        [Parameter(Mandatory)] [ValidateSet('fa', 'en')] [string] $Language,
        [string[]] $Choices = @()
    )
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        $answer = ([string] (& $Prompt $Question)).Trim().Trim('"')
        if ($answer.Length -eq 0) { throw 'No path was entered.' }
        if ($Choices.Count -gt 0 -and $answer -match '^\d+$') {
            $index = [int] $answer
            if ($index -ge 1 -and $index -le $Choices.Count) { return [IO.Path]::GetFullPath($Choices[$index - 1]) }
        }
        if (Test-Path -LiteralPath $answer -PathType Leaf) { return [IO.Path]::GetFullPath($answer) }
        Write-Host (Get-CoworkerMessage -Language $Language -Key 'NotFound') -ForegroundColor Yellow
    }
    throw 'No existing file was selected after 3 attempts.'
}

function Get-CoworkerPackageTag {
    param([Parameter(Mandatory)] [string] $ArchiveName)
    if ($ArchiveName -notmatch $script:ArchiveNamePattern) {
        throw "'$ArchiveName' is not a Windows amd64 Coworker Keeper release ZIP name."
    }
    return $Matches['tag']
}

function Get-CoworkerTopDirectoryName {
    param([Parameter(Mandatory)] [string] $Tag)
    return "cpa-usage-keeper_${Tag}_windows_amd64"
}

function Resolve-CoworkerPackageSelection {
    param(
        [string] $PackagePath,
        [string] $ChecksumPath,
        [Parameter(Mandatory)] [string] $SearchDirectory,
        [Parameter(Mandatory)] [ValidateSet('fa', 'en')] [string] $Language,
        [Parameter(Mandatory)] [scriptblock] $Prompt,
        [string[]] $ReplaceableRoots = @()
    )
    if ([string]::IsNullOrEmpty($PackagePath)) {
        $candidates = @(Get-ChildItem -LiteralPath $SearchDirectory -File -Filter 'cpa-usage-keeper_*_windows_amd64.zip' | Sort-Object Name)
        if ($candidates.Count -eq 1) {
            $PackagePath = $candidates[0].FullName
        }
        else {
            $candidatePaths = @($candidates | ForEach-Object { $_.FullName })
            $question = if ($candidates.Count -eq 0) { Get-CoworkerMessage -Language $Language -Key 'ZipPrompt' } else { Get-CoworkerMessage -Language $Language -Key 'ZipChoice' }
            for ($index = 0; $index -lt $candidatePaths.Count; $index++) { Write-Host "  [$($index + 1)] $($candidatePaths[$index])" }
            $PackagePath = Read-CoworkerFilePath -Question $question -Prompt $Prompt -Language $Language -Choices $candidatePaths
        }
    }
    if (-not (Test-Path -LiteralPath $PackagePath -PathType Leaf)) {
        throw "Package ZIP not found: '$PackagePath'."
    }
    $sourcePath = [IO.Path]::GetFullPath($PackagePath)
    $archiveName = Split-Path -Leaf $sourcePath
    $tag = Get-CoworkerPackageTag -ArchiveName $archiveName
    Assert-CoworkerSourceLocation -Path $sourcePath -ReplaceableRoots $ReplaceableRoots -Language $Language

    $checksumSource = 'explicit'
    if ([string]::IsNullOrEmpty($ChecksumPath)) {
        $sibling = Join-Path (Split-Path -Parent $sourcePath) 'checksums.txt'
        $ChecksumPath = $null
        if (Test-Path -LiteralPath $sibling -PathType Leaf) {
            $acknowledgement = ([string] (& $Prompt (Get-CoworkerMessage -Language $Language -Key 'ChecksumSibling' -Arguments @($sibling)))).Trim()
            if ($acknowledgement -eq 'YES') {
                $ChecksumPath = $sibling
                $checksumSource = 'acknowledged-sibling'
            }
        }
        if (-not $ChecksumPath) {
            $ChecksumPath = Read-CoworkerFilePath -Question (Get-CoworkerMessage -Language $Language -Key 'ChecksumPrompt') -Prompt $Prompt -Language $Language
            $checksumSource = 'operator-selected'
        }
    }
    if (-not (Test-Path -LiteralPath $ChecksumPath -PathType Leaf)) {
        throw "Trusted checksum list not found: '$ChecksumPath'. Pass -ChecksumPath."
    }
    $checksumFullPath = [IO.Path]::GetFullPath($ChecksumPath)
    Assert-CoworkerSourceLocation -Path $checksumFullPath -ReplaceableRoots $ReplaceableRoots -Language $Language
    return [pscustomobject]@{
        SourcePath     = $sourcePath
        ArchiveName    = $archiveName
        ChecksumPath   = $checksumFullPath
        ChecksumSource = $checksumSource
        Tag            = $tag
    }
}

function Get-CoworkerChecksumRow {
    param(
        [Parameter(Mandatory)] [string] $ChecksumPath,
        [Parameter(Mandatory)] [string] $ArchiveName
    )
    $rows = [Collections.Generic.List[object]]::new()
    $lineNumber = 0
    foreach ($line in [IO.File]::ReadAllLines($ChecksumPath)) {
        $lineNumber++
        if ($line.Trim().Length -eq 0) { continue }
        if ($line -notmatch '^(?<sha>[0-9A-Fa-f]{64}) [ *](?<name>.+)$') {
            throw "Malformed checksum line $lineNumber in '$ChecksumPath'."
        }
        $rows.Add([pscustomobject]@{ Sha256 = $Matches['sha'].ToLowerInvariant(); FileName = $Matches['name'] })
    }
    $matching = @($rows | Where-Object { $_.FileName -ceq $ArchiveName })
    if ($matching.Count -ne 1) {
        throw "Expected exactly one checksum row for '$ArchiveName' in '$ChecksumPath', found $($matching.Count)."
    }
    return $matching[0]
}

function Assert-CoworkerArchiveChecksum {
    param(
        [Parameter(Mandatory)] [string] $ArchivePath,
        [Parameter(Mandatory)] [string] $ArchiveName,
        [Parameter(Mandatory)] [string] $ChecksumPath
    )
    $row = Get-CoworkerChecksumRow -ChecksumPath $ChecksumPath -ArchiveName $ArchiveName
    $actual = (Get-FileHash -LiteralPath $ArchivePath -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actual -cne $row.Sha256) {
        throw "SHA-256 mismatch for '$ArchiveName': trusted list has $($row.Sha256), file has $actual."
    }
    return $actual
}

function ConvertTo-CoworkerPackagePath {
    param([Parameter(Mandatory)] [AllowEmptyString()] [string] $EntryName)
    $normalized = $EntryName.Replace('\', '/')
    $isDirectory = $normalized.EndsWith('/')
    $path = $normalized.TrimEnd('/')
    $unsafe = $path.Length -eq 0 -or $path.StartsWith('/') -or $path.Contains(':') -or $path -match '[<>"|?*\x00-\x1f]'
    if (-not $unsafe) {
        foreach ($segment in $path.Split('/')) {
            if ($segment.Length -eq 0 -or $segment -eq '.' -or $segment -eq '..') {
                $unsafe = $true
                break
            }
        }
    }
    if ($unsafe) { throw "Unsafe package entry '$EntryName' refused." }
    return [pscustomobject]@{ Path = $path; IsDirectory = $isDirectory }
}

function Get-CoworkerPackagePins {
    param([Parameter(Mandatory)] [AllowEmptyString()] [string[]] $CommonLines)
    $pins = [ordered]@{}
    foreach ($name in @('KeeperVersion', 'WinSWFileName', 'WinSWSha256')) {
        $pattern = '^\$script:' + $name + " = '([^']+)'\s*$"
        $found = [Collections.Generic.List[string]]::new()
        foreach ($line in $CommonLines) {
            if ($line -match $pattern) { $found.Add($Matches[1]) }
        }
        if ($found.Count -ne 1) {
            throw "Expected exactly one $name pin in CoworkerKeeper.Common.ps1, found $($found.Count)."
        }
        $pins[$name] = $found[0]
    }
    return [pscustomobject]$pins
}

function Assert-CoworkerPackageVersion {
    param([Parameter(Mandatory)] [pscustomobject] $Pins, [Parameter(Mandatory)] [string] $Tag)
    if ($Pins.KeeperVersion -cne $Tag) {
        throw "Package KeeperVersion pin '$($Pins.KeeperVersion)' does not match release tag '$Tag'."
    }
}

function Assert-CoworkerPackageLayout {
    param(
        [AllowEmptyCollection()] [string[]] $RelativeFiles,
        [AllowEmptyCollection()] [string[]] $RelativeDirectories,
        [Parameter(Mandatory)] [string] $WinSWFileName
    )
    $bundleNames = @($script:InstalledScriptNames) + @('README.md', 'coworker-deploy-parser.exe', $WinSWFileName, 'WinSW-LICENSE.txt')
    $legacy = @($script:RootFileNames) +
        @($script:DocFileNames | ForEach-Object { "docs/$_" }) +
        @($bundleNames | ForEach-Object { "coworker-deploy/$_" })
    $current = @($legacy) + "coworker-deploy/$($script:ReleaseOnlyManagerName)"

    $actualSet = [Collections.Generic.HashSet[string]]::new([string[]] $RelativeFiles, [StringComparer]::Ordinal)
    $currentSet = [Collections.Generic.HashSet[string]]::new([string[]] $current, [StringComparer]::Ordinal)
    $legacySet = [Collections.Generic.HashSet[string]]::new([string[]] $legacy, [StringComparer]::Ordinal)
    if ($actualSet.SetEquals($currentSet)) {
        $generation = 'Current14'
    }
    elseif ($actualSet.SetEquals($legacySet)) {
        $generation = 'Legacy13'
    }
    else {
        $reference = if ($actualSet.Contains("coworker-deploy/$($script:ReleaseOnlyManagerName)")) { $current } else { $legacy }
        $referenceSet = [Collections.Generic.HashSet[string]]::new([string[]] $reference, [StringComparer]::Ordinal)
        $unexpected = @($RelativeFiles | Where-Object { -not $referenceSet.Contains($_) })
        $missing = @($reference | Where-Object { -not $actualSet.Contains($_) })
        if ($unexpected.Count -gt 0) { throw "Unexpected package file(s): $($unexpected -join ', ')." }
        throw "Missing package file(s): $($missing -join ', ')."
    }

    $directorySet = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($directory in $RelativeDirectories) { [void] $directorySet.Add($directory) }
    foreach ($file in $RelativeFiles) {
        $parts = $file.Split('/')
        for ($index = 1; $index -lt $parts.Count; $index++) {
            [void] $directorySet.Add(($parts[0..($index - 1)] -join '/'))
        }
    }
    foreach ($required in $script:RequiredDirectoryNames) {
        if (-not $directorySet.Contains($required)) { throw "Missing package directory '$required'." }
    }
    $unexpectedDirectories = @($directorySet | Where-Object { $_ -notin $script:RequiredDirectoryNames })
    if ($unexpectedDirectories.Count -gt 0) {
        throw "Unexpected package directory(ies): $($unexpectedDirectories -join ', ')."
    }
    return $generation
}

function Get-CoworkerZipEvidence {
    param([Parameter(Mandatory)] [string] $ZipPath, [Parameter(Mandatory)] [string] $Tag)
    $top = Get-CoworkerTopDirectoryName -Tag $Tag
    $archive = [IO.Compression.ZipFile]::OpenRead($ZipPath)
    try {
        $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        $entriesByPath = @{}
        $files = [Collections.Generic.List[string]]::new()
        $directories = [Collections.Generic.List[string]]::new()
        foreach ($entry in $archive.Entries) {
            $parsed = ConvertTo-CoworkerPackagePath -EntryName $entry.FullName
            if (-not $seen.Add($parsed.Path)) { throw "Duplicate package entry '$($entry.FullName)' refused." }
            $segments = $parsed.Path.Split('/')
            if ($segments[0] -cne $top) { throw "Package entry '$($entry.FullName)' is outside '$top' and refused." }
            if ($segments.Count -eq 1) {
                if (-not $parsed.IsDirectory) { throw "Package entry '$($entry.FullName)' must be the top directory." }
                continue
            }
            $relative = $parsed.Path.Substring($top.Length + 1)
            $entriesByPath[$relative] = $entry
            if ($parsed.IsDirectory) { $directories.Add($relative) } else { $files.Add($relative) }
        }

        $commonKey = 'coworker-deploy/CoworkerKeeper.Common.ps1'
        if (-not $entriesByPath.ContainsKey($commonKey)) {
            throw "Missing package file '$commonKey'."
        }
        $reader = [IO.StreamReader]::new($entriesByPath[$commonKey].Open())
        try { $commonLines = @($reader.ReadToEnd() -split "\r?\n") } finally { $reader.Dispose() }

        $pins = Get-CoworkerPackagePins -CommonLines $commonLines
        $generation = Assert-CoworkerPackageLayout -RelativeFiles $files.ToArray() -RelativeDirectories $directories.ToArray() -WinSWFileName $pins.WinSWFileName
        Assert-CoworkerPackageVersion -Pins $pins -Tag $Tag
        return [pscustomobject]@{
            Tag         = $Tag
            Generation  = $generation
            Pins        = $pins
            Files       = $files.ToArray()
            Directories = $directories.ToArray()
        }
    }
    finally {
        $archive.Dispose()
    }
}

function Expand-CoworkerVerifiedArchive {
    param([Parameter(Mandatory)] [string] $ZipPath, [Parameter(Mandatory)] [string] $Destination)
    if (Test-Path -LiteralPath $Destination) { throw "Extraction destination '$Destination' already exists." }
    New-Item -ItemType Directory -Path $Destination | Out-Null
    $destinationFull = [IO.Path]::GetFullPath($Destination)
    $destinationRoot = $destinationFull.TrimEnd([IO.Path]::DirectorySeparatorChar) + [IO.Path]::DirectorySeparatorChar
    $archive = [IO.Compression.ZipFile]::OpenRead($ZipPath)
    try {
        foreach ($entry in $archive.Entries) {
            $parsed = ConvertTo-CoworkerPackagePath -EntryName $entry.FullName
            $native = $parsed.Path.Replace('/', [IO.Path]::DirectorySeparatorChar)
            $target = [IO.Path]::GetFullPath((Join-Path $destinationRoot $native))
            if (-not $target.StartsWith($destinationRoot, [StringComparison]::OrdinalIgnoreCase)) {
                throw "Package entry '$($entry.FullName)' escapes the staging folder."
            }
            if ($parsed.IsDirectory) {
                New-Item -ItemType Directory -Path $target -Force | Out-Null
                continue
            }
            New-Item -ItemType Directory -Path (Split-Path -Parent $target) -Force | Out-Null
            [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $target, $false)
        }
    }
    finally {
        $archive.Dispose()
    }
    return $destinationFull
}

function Assert-CoworkerNoReparsePoint {
    param([Parameter(Mandatory)] [string] $Path)
    $current = [IO.Path]::GetFullPath($Path)
    while ($current) {
        if (Test-Path -LiteralPath $current) {
            $item = Get-Item -LiteralPath $current -Force
            if ($item.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)) {
                throw "'$current' is a link or junction; the launcher refuses it."
            }
        }
        $parent = Split-Path -Parent $current
        if ([string]::IsNullOrEmpty($parent) -or $parent -eq $current) { break }
        $current = $parent
    }
}

function Get-CoworkerPackageEvidence {
    param([Parameter(Mandatory)] [string] $PackageRoot, [Parameter(Mandatory)] [string] $Tag)
    $rootFull = [IO.Path]::GetFullPath($PackageRoot).TrimEnd([IO.Path]::DirectorySeparatorChar)
    $files = [Collections.Generic.List[string]]::new()
    $directories = [Collections.Generic.List[string]]::new()
    foreach ($item in @(Get-ChildItem -LiteralPath $rootFull -Recurse -Force)) {
        if ($item.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)) {
            throw "Package item '$($item.FullName)' is a reparse point (link or junction) and is refused."
        }
        $relative = $item.FullName.Substring($rootFull.Length + 1).Replace([IO.Path]::DirectorySeparatorChar, '/')
        if ($item.PSIsContainer) { $directories.Add($relative) } else { $files.Add($relative) }
    }

    $commonPath = Join-Path (Join-Path $rootFull 'coworker-deploy') 'CoworkerKeeper.Common.ps1'
    if (-not (Test-Path -LiteralPath $commonPath -PathType Leaf)) {
        throw "Missing package file 'coworker-deploy/CoworkerKeeper.Common.ps1'."
    }
    $pins = Get-CoworkerPackagePins -CommonLines @([IO.File]::ReadAllText($commonPath) -split "\r?\n")
    $generation = Assert-CoworkerPackageLayout -RelativeFiles $files.ToArray() -RelativeDirectories $directories.ToArray() -WinSWFileName $pins.WinSWFileName
    Assert-CoworkerPackageVersion -Pins $pins -Tag $Tag

    $winswPath = Join-Path (Join-Path $rootFull 'coworker-deploy') $pins.WinSWFileName
    $winswActual = (Get-FileHash -LiteralPath $winswPath -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($winswActual -cne $pins.WinSWSha256.ToLowerInvariant()) {
        throw "WinSW SHA-256 mismatch for '$($pins.WinSWFileName)': pin $($pins.WinSWSha256), file $winswActual."
    }

    $inventory = [Collections.Generic.List[object]]::new()
    foreach ($relative in $files) {
        $path = Join-Path $rootFull $relative.Replace('/', [IO.Path]::DirectorySeparatorChar)
        $inventory.Add([pscustomobject]@{
                RelativePath = $relative
                Sha256       = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
                Length       = (Get-Item -LiteralPath $path -Force).Length
            })
    }
    return [pscustomobject]@{
        Tag        = $Tag
        Generation = $generation
        Pins       = $pins
        Root       = $rootFull
        Inventory  = $inventory.ToArray()
    }
}

function Assert-CoworkerDispatchGeneration {
    param([Parameter(Mandatory)] [string] $Generation)
    if ($Generation -ne 'Current14') {
        throw "Package generation '$Generation' has no release-only manager and cannot be dispatched. Use a trusted package that contains $($script:ReleaseOnlyManagerName)."
    }
}

function Get-CoworkerStagingRoot {
    param([Parameter(Mandatory)] [string] $ProgramDataRoot)
    return [IO.Path]::GetFullPath((Join-Path (Join-Path $ProgramDataRoot $script:DeploymentFolderName) $script:StagingFolderName))
}

function New-CoworkerRestrictedDirectory {
    param([Parameter(Mandatory)] [string] $Path)
    # ACLs are Windows-only. The launcher refuses non-Windows hosts before any staging, so the plain branch exists only for offline synthetic tests.
    if (-not $IsWindows) {
        New-Item -ItemType Directory -Path $Path | Out-Null
        return
    }
    $security = [Security.AccessControl.DirectorySecurity]::new()
    $security.SetAccessRuleProtection($true, $false)
    $inheritance = [Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [Security.AccessControl.InheritanceFlags]::ObjectInherit
    foreach ($sid in @($script:AdministratorsSid, $script:SystemSid)) {
        $rule = [Security.AccessControl.FileSystemAccessRule]::new(
            [Security.Principal.SecurityIdentifier]::new($sid),
            [Security.AccessControl.FileSystemRights]::FullControl,
            $inheritance,
            [Security.AccessControl.PropagationFlags]::None,
            [Security.AccessControl.AccessControlType]::Allow)
        $security.AddAccessRule($rule)
    }
    # The directory is created with its protected DACL in one call, so no window exists where it inherits broader rights.
    [IO.FileSystemAclExtensions]::Create([IO.DirectoryInfo]::new($Path), $security)
}

function Assert-CoworkerRestrictedDirectory {
    param([Parameter(Mandatory)] [string] $Path)
    Assert-CoworkerNoReparsePoint -Path $Path
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
        throw "Folder '$Path' is missing or is not a folder."
    }
    if (-not $IsWindows) { return }
    $acl = Get-Acl -LiteralPath $Path
    $owner = $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value
    if ($owner -notin @($script:AdministratorsSid, $script:SystemSid)) {
        throw "Folder '$Path' is owned by '$owner'; expected Administrators or SYSTEM."
    }
    if (-not $acl.AreAccessRulesProtected) { throw "Folder '$Path' still inherits permissions." }
    $granted = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($rule in @($acl.Access)) {
        $sid = $rule.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value
        if ($rule.AccessControlType -ne 'Allow' -or $sid -notin @($script:AdministratorsSid, $script:SystemSid)) {
            throw "Folder '$Path' grants access to '$($rule.IdentityReference)'."
        }
        [void] $granted.Add($sid)
    }
    if (-not $granted.Contains($script:AdministratorsSid) -or -not $granted.Contains($script:SystemSid)) {
        throw "Folder '$Path' does not grant both Administrators and SYSTEM."
    }
}

function Write-CoworkerStagingMarker {
    param([Parameter(Mandatory)] [string] $Path, [Parameter(Mandatory)] [string] $Id)
    $marker = [ordered]@{
        Owner   = 'Start-CoworkerDeployment'
        Id      = $Id
        Created = (Get-Date).ToUniversalTime().ToString('o')
    }
    [IO.File]::WriteAllText((Join-Path $Path $script:OwnerMarkerName), ($marker | ConvertTo-Json))
}

function Remove-CoworkerFailedStaging {
    param([AllowEmptyCollection()] [string[]] $CreatedPaths, [AllowNull()] [string] $LeafPath)
    # Reverse creation order; only directories this call created are touched. Parents are removed only when empty.
    for ($index = @($CreatedPaths).Count - 1; $index -ge 0; $index--) {
        $path = $CreatedPaths[$index]
        if ($path -ceq $LeafPath) {
            Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction SilentlyContinue
        }
        else {
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }
    }
}

function New-CoworkerProtectedStagingDirectory {
    param([string] $ProgramDataRoot = $env:ProgramData)
    $anchor = [IO.Path]::GetFullPath($ProgramDataRoot)
    if (-not (Test-Path -LiteralPath $anchor -PathType Container)) { throw "ProgramData root '$anchor' is missing." }
    Assert-CoworkerNoReparsePoint -Path $anchor
    $deploymentRoot = Join-Path $anchor $script:DeploymentFolderName
    $stagingRoot = Get-CoworkerStagingRoot -ProgramDataRoot $anchor

    $createdPaths = [Collections.Generic.List[string]]::new()
    $leafPath = $null
    try {
        foreach ($directory in @($deploymentRoot, $stagingRoot)) {
            if (Test-Path -LiteralPath $directory) {
                Assert-CoworkerRestrictedDirectory -Path $directory
            }
            else {
                New-CoworkerRestrictedDirectory -Path $directory
                $createdPaths.Add($directory)
            }
        }
        $leafPath = Join-Path $stagingRoot ([guid]::NewGuid().ToString('N'))
        New-CoworkerRestrictedDirectory -Path $leafPath
        $createdPaths.Add($leafPath)
        Assert-CoworkerRestrictedDirectory -Path $leafPath
        Write-CoworkerStagingMarker -Path $leafPath -Id (Split-Path -Leaf $leafPath)
        return $leafPath
    }
    catch {
        Remove-CoworkerFailedStaging -CreatedPaths $createdPaths.ToArray() -LeafPath $leafPath
        throw
    }
}

function Remove-CoworkerOwnedStagingDirectory {
    param(
        [Parameter(Mandatory)] [string] $StagingDirectory,
        [string] $ProgramDataRoot = $env:ProgramData
    )
    $path = [IO.Path]::GetFullPath($StagingDirectory)
    $stagingRoot = (Get-CoworkerStagingRoot -ProgramDataRoot $ProgramDataRoot).TrimEnd([IO.Path]::DirectorySeparatorChar)
    if ((Split-Path -Parent $path).TrimEnd([IO.Path]::DirectorySeparatorChar) -ine $stagingRoot) {
        throw "Refusing to remove '$path': it is not directly inside the staging folder."
    }
    $markerPath = Join-Path $path $script:OwnerMarkerName
    if (-not (Test-Path -LiteralPath $markerPath -PathType Leaf)) {
        throw "Refusing to remove '$path': no launcher ownership marker."
    }
    $marker = [IO.File]::ReadAllText($markerPath) | ConvertFrom-Json
    if ($marker.Owner -cne 'Start-CoworkerDeployment' -or $marker.Id -cne (Split-Path -Leaf $path)) {
        throw "Refusing to remove '$path': ownership marker does not match."
    }
    Remove-Item -LiteralPath $path -Recurse -Force
}

function Invoke-CoworkerVerifiedManager {
    param([Parameter(Mandatory)] [pscustomobject] $Package)
    $verifiedManager = Join-Path $Package.BundleDir $script:ReleaseOnlyManagerName
    if (-not (Test-Path -LiteralPath $verifiedManager -PathType Leaf)) {
        throw "Verified manager '$($script:ReleaseOnlyManagerName)' is missing from '$($Package.BundleDir)'."
    }
    $results = @(& $verifiedManager -VerifiedPackage $Package)
    if ($results.Count -ne 1) {
        throw "Manager returned $($results.Count) objects; expected exactly one result object."
    }
    $result = $results[0]
    if ($result -isnot [pscustomobject]) { throw 'Manager result is not a pscustomobject with ExitCode.' }
    $properties = @($result.PSObject.Properties.Name)
    if ($properties.Count -ne 1 -or $properties[0] -cne 'ExitCode') {
        throw "Manager result has unexpected properties: $($properties -join ', ')."
    }
    if ($result.ExitCode -isnot [int]) { throw 'Manager ExitCode is not an integer.' }
    if ($result.ExitCode -lt 0 -or $result.ExitCode -gt 3) {
        throw "Manager ExitCode $($result.ExitCode) is outside 0..3."
    }
    return [int] $result.ExitCode
}

function Invoke-CoworkerDeploymentLauncher {
    param(
        [string] $PackagePath,
        [string] $ChecksumPath,
        [string] $SearchDirectory = (Get-Location).Path,
        [string] $Language,
        [scriptblock] $Prompt = { param([string] $Text) Read-Host $Text },
        [string[]] $ReplaceableRoots = (Get-CoworkerReplaceableRoots)
    )
    Assert-CoworkerWindowsHost
    Assert-CoworkerAdministrator
    Assert-CoworkerInteractiveSession

    $resolvedLanguage = Resolve-CoworkerLanguage -Language $Language -Prompt $Prompt
    Write-Host (Get-CoworkerMessage -Language $resolvedLanguage -Key 'Staging')

    $selection = Resolve-CoworkerPackageSelection -PackagePath $PackagePath -ChecksumPath $ChecksumPath -SearchDirectory $SearchDirectory `
        -Language $resolvedLanguage -Prompt $Prompt -ReplaceableRoots $ReplaceableRoots
    Write-Host "Target release: $($selection.Tag)"
    Write-Host "Package: $($selection.SourcePath)"
    Write-Host "Checksum list: $($selection.ChecksumPath) ($($selection.ChecksumSource))"

    $staging = New-CoworkerProtectedStagingDirectory
    try {
        $protectedZip = Join-Path $staging $selection.ArchiveName
        Copy-Item -LiteralPath $selection.SourcePath -Destination $protectedZip
        $sha256 = Assert-CoworkerArchiveChecksum -ArchivePath $protectedZip -ArchiveName $selection.ArchiveName -ChecksumPath $selection.ChecksumPath
        $zipEvidence = Get-CoworkerZipEvidence -ZipPath $protectedZip -Tag $selection.Tag
        Assert-CoworkerDispatchGeneration -Generation $zipEvidence.Generation

        $extractRoot = Join-Path $staging 'extracted'
        Expand-CoworkerVerifiedArchive -ZipPath $protectedZip -Destination $extractRoot | Out-Null
        $packageRoot = Join-Path $extractRoot (Get-CoworkerTopDirectoryName -Tag $selection.Tag)
        $evidence = Get-CoworkerPackageEvidence -PackageRoot $packageRoot -Tag $selection.Tag
        Assert-CoworkerDispatchGeneration -Generation $evidence.Generation

        $package = [pscustomobject]@{
            Tag              = $selection.Tag
            Sha256           = $sha256
            SourcePath       = $selection.SourcePath
            ZipPath          = $protectedZip
            StagingDirectory = $staging
            Root             = $packageRoot
            BundleDir        = Join-Path $packageRoot 'coworker-deploy'
            Generation       = $evidence.Generation
            Inventory        = $evidence.Inventory
            Language         = $resolvedLanguage
        }
        Write-Host "Verified: $($selection.Tag), SHA-256 $sha256, $($evidence.Inventory.Count) files, generation $($evidence.Generation)."
        Write-Host "Dispatching the verified $($script:ReleaseOnlyManagerName)."
        try {
            return Invoke-CoworkerVerifiedManager -Package $package
        }
        catch {
            Write-Host "The verified manager failed: $($_.Exception.Message) The original ZIP at '$($selection.SourcePath)' is unchanged and remains the recovery package."
            return 2
        }
    }
    finally {
        Remove-CoworkerOwnedStagingDirectory -StagingDirectory $staging
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    try {
        $exitCode = Invoke-CoworkerDeploymentLauncher -PackagePath $PackagePath -ChecksumPath $ChecksumPath -Language $Language
        exit $exitCode
    }
    catch {
        Write-Host "Launcher stopped: $($_.Exception.Message)" -ForegroundColor Red
        exit 1
    }
}
