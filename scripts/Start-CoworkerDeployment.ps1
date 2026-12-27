#Requires -Version 7.0
<#
.SYNOPSIS
    Trusted startup for the guided Coworker Keeper deployment. Obtains one Windows amd64
    release ZIP either from the official GitHub release or from local files, verifies it
    against an independent trusted checksum list, stages a private copy in an
    administrator-only folder, validates the package without executing any of its code,
    then dispatches the verified release-only manager in-process.

.DESCRIPTION
    Published as its own asset beside the Windows amd64 ZIP, outside the ZIP. Before running
    it, compare its SHA-256 with its row in the release checksums.txt viewed online on the
    official release page; use Unblock-File only after that check. Run it from an elevated
    PowerShell 7 in a folder outside the installed application and the work data.

    Source modes:
      1  downloads the ZIP and checksums.txt from the official GitHub release, after
         listing the newest seven compatible releases; choose one by number, or type the tag
         of an older one.
      2  uses a local release with no network. Without -PackagePath or -ChecksumPath the launcher
         asks for a location; Enter offers the saved-release folder ProgramData\CoworkerKeeperDeployment\releases,
         and a folder or ZIP can be typed instead. A folder lists its release ZIPs and its <tag> subfolders
         (each with the ZIP and checksums.txt), newest first, one level deep. Links are never listed or followed,
         and tags the GitHub list would not show are hidden. The location is not a script parameter.
         The checksums.txt of a saved release folder is used without a YES question only when that folder passes
         the restricted-folder checks; any other checksum list needs YES or a typed path.
    -ReleaseTag downloads that release directly without the list query. -PackagePath or
    -ChecksumPath selects the local mode directly. -ReleaseTag cannot be combined with
    either of them. Without parameters the launcher asks for the mode; Enter selects 1, the GitHub download.

    Saved packages: a verified GitHub download is saved to ProgramData\CoworkerKeeperDeployment\releases\<tag>\.
    A later GitHub run for the same tag downloads checksums.txt again, checks the saved pair against it and
    reuses the saved ZIP without downloading the ZIP. A saved folder that fails the check is removed and the
    release is downloaded again. Offline runs use local mode: -PackagePath and -ChecksumPath with the two files
    in that folder.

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
    afterwards. SourcePath is the local ZIP, or the saved ZIP for a GitHub download.

    Exit codes: the manager's ExitCode when dispatched; 2 when the manager throws or
    returns a malformed result; 1 when the launcher refuses or stops before dispatch.

.PARAMETER PackagePath
    Local release ZIP (cpa-usage-keeper_<tag>_windows_amd64.zip), or a folder of releases: release ZIPs
    directly inside it and <tag> subfolders with the ZIP and checksums.txt. A folder lists its newest seven
    versions; a number picks one and a tag reaches an older one. The location question is not asked. Selects the local mode. Without this or
    -ChecksumPath the local location defaults to ProgramData\CoworkerKeeperDeployment\releases.

.PARAMETER ChecksumPath
    Trusted checksums.txt for the local ZIP. Selects the local mode.

.PARAMETER ReleaseTag
    Coworker release tag (v2.M.P-coworker-betaNN, NN 01 to 99, v2.2.3-coworker-beta01 or
    newer). Downloads that release from GitHub directly, without listing releases.

.PARAMETER Language
    'en' (English) or 'fa' (Persian). When omitted, the launcher asks at startup; Enter
    selects English.

.EXAMPLE
    pwsh -NoProfile -File .\Start-CoworkerDeployment.ps1

.EXAMPLE
    pwsh -NoProfile -File .\Start-CoworkerDeployment.ps1 -ReleaseTag v2.2.3-coworker-beta01 -Language en

.EXAMPLE
    pwsh -NoProfile -File .\Start-CoworkerDeployment.ps1 -PackagePath C:\Downloads\cpa-usage-keeper_v2.2.3-coworker-beta01_windows_amd64.zip -ChecksumPath C:\Downloads\checksums.txt -Language en
#>
param(
    [string] $PackagePath,
    [string] $ChecksumPath,
    [string] $ReleaseTag,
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
$script:ReleasesFolderName = 'releases'
$script:OwnerMarkerName = 'launcher-owner.json'
$script:ChecksumFileName = 'checksums.txt'
$script:AdministratorsSid = 'S-1-5-32-544'
$script:SystemSid = 'S-1-5-18'

$script:ReleaseRepositoryOwner = 'SSgumS'
$script:ReleaseRepositoryName = 'cpa-usage-keeper'
$script:ReleaseListUrl = "https://api.github.com/repos/$($script:ReleaseRepositoryOwner)/$($script:ReleaseRepositoryName)/releases?per_page=100"
$script:ReleaseDownloadBase = "https://github.com/$($script:ReleaseRepositoryOwner)/$($script:ReleaseRepositoryName)/releases/download"
$script:GitHubAttempts = 3
$script:GitHubApiHeaders = @{ Accept = 'application/vnd.github+json'; 'User-Agent' = 'CoworkerDeploymentLauncher' }
$script:GitHubDownloadHeaders = @{ 'User-Agent' = 'CoworkerDeploymentLauncher' }
# Strict channel: v2.<minor>.<patch>-coworker-beta<NN>, NN 01 to 99. \z rejects a trailing newline.
$script:ReleaseTagPattern = '^v2\.(?<minor>0|[1-9][0-9]{0,5})\.(?<patch>0|[1-9][0-9]{0,5})-coworker-beta(?<beta>0[1-9]|[1-9][0-9])\z'
# Local-mode listings take at most this many rounds of choices, so a run of refusals ends.
$script:LocalChoiceRounds = 3
# A picker numbers only this many of the newest releases; an older one is named by its tag.
$script:ReleaseListLimit = 7
# Minor, patch and beta number of the oldest supported release, v2.2.3-coworker-beta01.
$script:ReleaseFloor = @(2, 3, 1)

# Default network operations. Tests replace them through the internal -ReleaseLister and -AssetDownloader parameters.
$script:DefaultReleaseLister = {
    Invoke-RestMethod -Uri $script:ReleaseListUrl -Headers $script:GitHubApiHeaders -TimeoutSec 30 -ErrorAction Stop
}
$script:DefaultAssetDownloader = {
    param([string] $Url, [string] $Destination)
    $ProgressPreference = 'SilentlyContinue'
    Invoke-WebRequest -Uri $Url -OutFile $Destination -Headers $script:GitHubDownloadHeaders -TimeoutSec 600 -ErrorAction Stop | Out-Null
}

# Keep these strings in step with the operator guidance. English is the default language.
$script:Messages = @{
    en = @{
        SavedReasonCount            = 'the folder must hold exactly {0} and {1}'
        SavedReasonSubfolder        = 'subfolder ''{0}'' is not allowed'
        SavedReasonLink             = 'entry ''{0}'' is a link or junction'
        SavedReasonChecksumDiffers  = '{0} differs from the official checksums.txt'
        SavedReasonNotRestricted    = 'the folder is not restricted to administrators and SYSTEM: {0}'
        SavedReasonUnreadable       = 'a saved file cannot be read: {0}'
        SavedReasonVerifyFailed     = 'it could not be verified: {0}'
        Staging          = 'Staging: creates a private administrator-only folder under ProgramData and copies the ZIP into it. Staging changes nothing on this host beyond that folder; the folder is deleted when the launcher exits. The original ZIP is not modified.'
        ZipPrompt         = 'Enter the full path of the release ZIP (cpa-usage-keeper_<tag>_windows_amd64.zip) from the approved source'
        ZipChoice         = 'Several release ZIPs were found. Enter a number from the list, a release tag, or the full path. Enter = 1 (the newest)'
        ReleaseOlder      = '  {0} older release(s) are not listed. To use one, type its tag, for example {1}.'
        ChecksumPrompt    = 'Enter the full path of the trusted checksums.txt from the approved release source. It is a separate file: sitting next to the ZIP does not make it trusted'
        ChecksumSibling   = 'A checksums.txt was found beside the ZIP: {0}. A file beside the ZIP is not trusted by itself. Type YES only if you obtained this list from the approved release source; press Enter to choose another file'
        NotFound          = 'File not found. Try again, or press Ctrl+C to stop.'
        RefusedReplaceable = "'{0}' is inside an installed application or work-data folder that this deployment replaces. Copy the ZIP and checksums.txt to a folder outside those locations and try again."
        SourcePrompt      = 'Source: 1 = download from the official GitHub release (needs network), 2 = local release folder or ZIP (no network). Enter = 1'
        SourceInvalid     = 'Enter 1 for the GitHub download or 2 for local files. No source was chosen, so nothing was changed.'
        MixedParameters   = '-ReleaseTag cannot be combined with -PackagePath or -ChecksumPath. Choose one source mode.'
        LocationsRecordInvalid = 'The locations record {0} is malformed or incomplete. Restore it, or delete it only if no Coworker Keeper is installed.'
        ReleasePicker     = 'Choose the release by number (newest first) or type its tag, or type q to cancel. Enter = 1 (the newest)'
        ReleaseInvalid    = 'That is not a number from the list or an available release tag. Attempt {0} of 3.'
        ReleaseChoiceExhausted = 'No release was selected after 3 attempts. Nothing was downloaded.'
        ReleaseCancelled  = 'Release selection was cancelled. Nothing was downloaded.'
        ReleaseNone       = 'No compatible coworker release is listed on GitHub. A release needs a non-draft tag v2.M.P-coworker-betaNN (v2.2.3-coworker-beta01 or newer) with both the ZIP and checksums.txt. Use local mode instead: choose 2, or pass -PackagePath and -ChecksumPath with files from the approved release.'
        NetworkFailure    = 'GitHub could not be reached after {0} attempts ({1}). Check the network and run again, or use local mode: choose 2, or pass -PackagePath and -ChecksumPath with files already downloaded from the approved release.'
        ReleaseRefused    = 'GitHub refused the request (HTTP {0}). Wait before trying again, or use local mode with files from the approved release.'
        ReleaseMissing    = 'Release {0}, or its ZIP or checksums.txt asset, was not found on GitHub. Check the tag, or use local mode with files from the approved release.'
        TagMalformed      = 'the tag is not v2.M.P-coworker-betaNN with NN from 01 to 99'
        TagBelowFloor     = 'the tag is older than v2.2.3-coworker-beta01'
        ReleaseIncompatible = 'Tag {0} is not a supported coworker release: {1}.'
        DownloadingAsset  = 'Downloading {0} from the official GitHub release {1}.'
        SavedPackage      = 'Verified package saved in {0}. The next GitHub run reuses this folder after checking it again. For an offline run, choose local mode (2), or pass -PackagePath and -ChecksumPath with the two files in that folder.'
        SavedReused       = 'The saved package for {0} in {1} was reused and verified again against the official checksums.txt; the ZIP was not downloaded.'
        SavedInvalid      = 'The saved package for {0} in {1} cannot be used ({2}); it is removed and the release is downloaded again.'
        SavedNotRemoved   = '{0} cannot be removed ({1}): this run uses the fresh download but cannot save it; delete the folder as administrator.'
        SavedMismatch     = 'A saved package for {0} already exists in {1} and differs from the downloaded pair. Nothing was overwritten and nothing was dispatched.'
        LocalLocationPrompt = 'Folder or ZIP with the release [Enter = {0}]'
        LocalLocationEmpty  = 'No usable release is saved in {0}. Type another folder or a ZIP path.'
        LocalPick           = 'Releases found in {0}, newest first:'
        LocalHidden         = '{0} release(s) hidden: the tag is malformed or older than v2.2.3-coworker-beta01.'
        LocalChoiceExhausted = 'No release was chosen after 3 attempts. Nothing was changed.'
    }
    fa = @{
        SavedReasonCount            = 'پوشه باید دقیقاً {0} و {1} را داشته باشد'
        SavedReasonSubfolder        = 'زیرپوشهٔ ''{0}'' مجاز نیست'
        SavedReasonLink             = 'ورودی ''{0}'' پیوند نمادین یا junction است'
        SavedReasonChecksumDiffers  = '{0} با فهرست رسمی checksums.txt فرق دارد'
        SavedReasonNotRestricted    = 'پوشه محدود به مدیران و SYSTEM نیست: {0}'
        SavedReasonUnreadable       = 'یکی از فایل‌های ذخیره‌شده خوانده نمی‌شود: {0}'
        SavedReasonVerifyFailed     = 'بسته ذخیره‌شده تأیید نشد: {0}'
        Staging           = 'آماده‌سازی: یک پوشه خصوصی فقط برای مدیران زیر ProgramData ساخته و یک کپی از ZIP داخل آن گذاشته می‌شود. این مرحله جز همان پوشه چیزی روی این میزبان تغییر نمی‌دهد؛ پوشه هنگام خروج حذف می‌شود و ZIP اصلی تغییر نمی‌کند.'
        ZipPrompt         = 'مسیر کامل ZIP انتشار (cpa-usage-keeper_<tag>_windows_amd64.zip) را از منبع تأییدشده وارد کنید'
        ZipChoice         = 'چند ZIP انتشار پیدا شد. شماره یکی از فهرست، برچسب نسخه یا مسیر کامل را وارد کنید. Enter = 1 (جدیدترین)'
        ReleaseOlder      = '  {0} نسخهٔ قدیمی‌تر در فهرست نیست. برای استفاده، برچسب آن را تایپ کنید، مثلاً {1}.'
        ChecksumPrompt    = 'مسیر کامل checksums.txt مورد اعتماد را از منبع تأییدشده انتشار وارد کنید. این فایل جداگانه است و نزدیک بودنش به ZIP آن را مورد اعتماد نمی‌کند'
        ChecksumSibling   = 'checksums.txt کنار ZIP پیدا شد: {0}. فایلی که کنار ZIP باشد به‌تنهایی قابل اعتماد نیست. فقط اگر این فهرست را از منبع تأییدشده انتشار گرفته‌اید YES تایپ کنید؛ برای انتخاب فایل دیگر Enter بزنید'
        NotFound          = 'فایل پیدا نشد. دوباره تلاش کنید یا Ctrl+C را بزنید.'
        RefusedReplaceable = "مسیر '{0}' داخل پوشه نصب یا داده‌ای است که این استقرار آن را جایگزین می‌کند. ZIP و checksums.txt را به پوشه‌ای خارج از این مسیرها کپی کنید و دوباره تلاش کنید."
        SourcePrompt      = 'منبع: 1 = دانلود از انتشار رسمی GitHub (نیازمند شبکه)، 2 = پوشه یا ZIP انتشار محلی (بدون شبکه). Enter = 1'
        SourceInvalid     = 'فقط 1 (دانلود از GitHub) یا 2 (فایل‌های محلی) پذیرفته می‌شود. منبعی انتخاب نشد و چیزی تغییر نکرد.'
        MixedParameters   = '-ReleaseTag را نمی‌توان با -PackagePath یا -ChecksumPath ترکیب کرد. فقط یک حالت منبع انتخاب کنید.'
        LocationsRecordInvalid = 'فایل مکان‌های ثبت‌شده {0} ناقص یا نامعتبر است. آن را بازیابی کنید، یا فقط در صورتی حذف کنید که هیچ Coworker Keeper نصب نباشد.'
        ReleasePicker     = 'نسخه را با شماره (جدیدترین اول) یا برچسب آن انتخاب کنید، یا q را برای لغو تایپ کنید. Enter = 1 (جدیدترین)'
        ReleaseInvalid    = 'این ورودی شمارهٔ فهرست یا برچسب یک نسخهٔ موجود نیست. تلاش {0} از 3.'
        ReleaseChoiceExhausted = 'پس از 3 تلاش نسخه‌ای انتخاب نشد. چیزی دانلود نشد.'
        ReleaseCancelled  = 'انتخاب نسخه لغو شد. چیزی دانلود نشد.'
        ReleaseNone       = 'هیچ نسخه سازگار کوورکر در GitHub فهرست نشده است. هر نسخه باید برچسب غیرپیش‌نویس v2.M.P-coworker-betaNN (از v2.2.3-coworker-beta01 یا جدیدتر) داشته باشد و هر دو فایل ZIP و checksums.txt را داشته باشد. به حالت محلی بروید: 2 را انتخاب کنید، یا -PackagePath و -ChecksumPath را با فایل‌های نسخه تأییدشده بدهید.'
        NetworkFailure    = 'پس از {0} تلاش به GitHub دسترسی پیدا نشد ({1}). شبکه را بررسی کنید و دوباره اجرا کنید، یا از حالت محلی استفاده کنید: 2 را انتخاب کنید، یا -PackagePath و -ChecksumPath را با فایل‌هایی بدهید که از انتشار تأییدشده دانلود کرده‌اید.'
        ReleaseRefused    = 'GitHub درخواست را رد کرد (HTTP {0}). کمی صبر کنید، یا از حالت محلی با فایل‌های انتشار تأییدشده استفاده کنید.'
        ReleaseMissing    = 'نسخه {0} یا فایل ZIP یا checksums.txt آن در GitHub پیدا نشد. برچسب نسخه را بررسی کنید، یا از حالت محلی با فایل‌های انتشار تأییدشده استفاده کنید.'
        TagMalformed      = 'برچسب به شکل v2.M.P-coworker-betaNN با NN بین 01 و 99 نیست'
        TagBelowFloor     = 'برچسب قدیمی‌تر از v2.2.3-coworker-beta01 است'
        ReleaseIncompatible = 'برچسب {0} یک نسخه پشتیبانی‌شده کوورکر نیست: {1}.'
        DownloadingAsset  = 'در حال دانلود {0} از انتشار رسمی GitHub با برچسب {1}.'
        SavedPackage      = 'بسته تأییدشده در {0} ذخیره شد. اجرای GitHub بعدی همین پوشه را پس از بررسی دوباره استفاده می‌کند. برای اجرای بدون شبکه، حالت محلی (2) را انتخاب کنید، یا -PackagePath و -ChecksumPath را با دو فایل این پوشه بدهید.'
        SavedReused       = 'بسته ذخیره‌شده {0} در {1} دوباره استفاده و با checksums.txt رسمی دوباره تأیید شد؛ ZIP دانلود نشد.'
        SavedInvalid      = 'بسته ذخیره‌شده {0} در {1} قابل استفاده نیست ({2}). حذف می‌شود و نسخه دوباره دانلود می‌شود.'
        SavedNotRemoved   = '{0} حذف نشد ({1}). این اجرا از دانلود تازه استفاده می‌کند اما نمی‌تواند آن را ذخیره کند؛ پوشه را با دسترسی مدیر حذف کنید.'
        SavedMismatch     = 'بسته ذخیره‌شده‌ای برای {0} از پیش در {1} وجود دارد و با جفت دانلودشده فرق دارد. چیزی بازنویسی نشد و هیچ‌چیز اجرا نشد.'
        LocalLocationPrompt = 'پوشه یا ZIP انتشار را وارد کنید [Enter = {0}]'
        LocalLocationEmpty  = 'هیچ انتشار قابل استفاده‌ای در {0} ذخیره نشده است. مسیر پوشه یا ZIP دیگری را وارد کنید.'
        LocalPick           = 'انتشارهای پیدا شده در {0} (جدیدترین اول):'
        LocalHidden         = '{0} انتشار پنهان شد: برچسب آن نامعتبر است یا قدیمی‌تر از v2.2.3-coworker-beta01 است.'
        LocalChoiceExhausted = 'پس از 3 تلاش انتشاری انتخاب نشد. چیزی تغییر نکرد.'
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
    $answer = ([string] (& $Prompt 'Language / زبان: 1 = English, 2 = فارسی (Enter = English)')).Trim().ToLowerInvariant()
    switch ($answer) {
        '' { return 'en' }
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

function Assert-CoworkerSourceParameters {
    param(
        [string] $PackagePath,
        [string] $ChecksumPath,
        [string] $ReleaseTag
    )
    # Unbound [string] parameters bind as empty strings, so an empty value counts as not supplied.
    if ($ReleaseTag -and ($PackagePath -or $ChecksumPath)) {
        throw "$($script:Messages.en.MixedParameters) / $($script:Messages.fa.MixedParameters)"
    }
}

function Get-CoworkerReplaceableRoots {
    param(
        [string] $ProtectedStateRoot = $(if ($env:ProgramData) { Join-Path $env:ProgramData 'CPAUsageKeeperCoworker' } else { '' })
    )
    # Mirrors the install and work-data roots named in CoworkerKeeper.Common.ps1 without dot-sourcing it.
    $roots = [Collections.Generic.List[string]]::new()
    if ($env:ProgramFiles) { $roots.Add((Join-Path $env:ProgramFiles 'CLIProxyAPI')) }
    if ($env:ProgramData) { $roots.Add((Join-Path $env:ProgramData 'CPAUsageKeeperCoworker')) }
    if ($env:USERPROFILE) { $roots.Add((Join-Path $env:USERPROFILE '.cpa-usage-keeper-coworker')) }
    # The record Install writes names the work-data and incumbent folders of this deployment, whichever
    # Windows login owns them, so a source under another login's work data is refused as well.
    if ($ProtectedStateRoot) {
        $recordPath = Join-Path $ProtectedStateRoot 'deployment-locations.json'
        if ($null -ne (Get-Item -LiteralPath $recordPath -Force -ErrorAction SilentlyContinue)) {
            Assert-CoworkerNoReparsePoint -Path $recordPath
            try {
                $record = [IO.File]::ReadAllText($recordPath) | ConvertFrom-Json
                if ($record.Schema -ne 1) { throw 'unsupported schema' }
                foreach ($field in 'AppRoot', 'ConfigRoot', 'IncumbentAppRoot') {
                    $value = $record.$field
                    if ($value -isnot [string] -or -not [IO.Path]::IsPathRooted($value)) { throw "field $field is not a rooted path" }
                    $roots.Add([IO.Path]::GetFullPath($value))
                }
            }
            catch {
                throw "$(Get-CoworkerMessage -Language 'en' -Key 'LocationsRecordInvalid' -Arguments @($recordPath)) / $(Get-CoworkerMessage -Language 'fa' -Key 'LocationsRecordInvalid' -Arguments @($recordPath))"
            }
        }
    }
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

# Accepts an existing file, or a folder unless -FileOnly. An empty answer returns -DefaultPath when one is given.
function Read-CoworkerLocationPath {
    param(
        [Parameter(Mandatory)] [string] $Question,
        [Parameter(Mandatory)] [scriptblock] $Prompt,
        [Parameter(Mandatory)] [ValidateSet('fa', 'en')] [string] $Language,
        [string[]] $Choices = @(),
        [hashtable] $Names = @{},
        [string] $DefaultPath = '',
        [switch] $FileOnly
    )
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        $answer = ([string] (& $Prompt $Question)).Trim().Trim('"')
        if ($answer.Length -eq 0) {
            if ($DefaultPath) { return [IO.Path]::GetFullPath($DefaultPath) }
            throw 'No path was entered.'
        }
        if ($Choices.Count -gt 0 -and $answer -cmatch '\A[0-9]{1,4}\z') {
            $index = [int] $answer
            if ($index -ge 1 -and $index -le $Choices.Count) { return [IO.Path]::GetFullPath($Choices[$index - 1]) }
        }
        if ($Names.ContainsKey($answer)) { return [IO.Path]::GetFullPath($Names[$answer]) }
        if (Test-Path -LiteralPath $answer -PathType Leaf) { return [IO.Path]::GetFullPath($answer) }
        if (-not $FileOnly -and (Test-Path -LiteralPath $answer -PathType Container)) { return [IO.Path]::GetFullPath($answer) }
        Write-Host (Get-CoworkerMessage -Language $Language -Key 'NotFound') -ForegroundColor Yellow
    }
    if ($FileOnly) { throw 'No existing file was selected after 3 attempts.' }
    throw 'No existing file or folder was selected after 3 attempts.'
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

function Get-CoworkerArchiveName {
    param([Parameter(Mandatory)] [string] $Tag)
    return "$(Get-CoworkerTopDirectoryName -Tag $Tag).zip"
}

function Get-CoworkerReleasesRootPath {
    # Names the saved-release folder without creating it. Only a GitHub run creates it, through New-CoworkerProtectedReleasesRoot.
    param([string] $ProgramDataRoot = $env:ProgramData)
    if ([string]::IsNullOrEmpty($ProgramDataRoot)) { throw 'The ProgramData root is not set.' }
    return [IO.Path]::GetFullPath((Join-Path (Join-Path $ProgramDataRoot $script:DeploymentFolderName) $script:ReleasesFolderName))
}

function New-CoworkerLocalReleaseOption {
    param(
        [Parameter(Mandatory)] [string] $Tag,
        [Parameter(Mandatory)] [string] $ZipPath,
        [Parameter(Mandatory)] [ValidateSet('direct-zip', 'version-folder')] [string] $Origin
    )
    $checksumPath = Join-Path (Split-Path -Parent $ZipPath) $script:ChecksumFileName
    $status = Get-CoworkerReleaseTagStatus -Tag $Tag
    return [pscustomobject]@{
        Tag          = $Tag
        ZipPath      = $ZipPath
        ArchiveName  = Split-Path -Leaf $ZipPath
        ChecksumPath = if (Test-Path -LiteralPath $checksumPath -PathType Leaf) { $checksumPath } else { $null }
        Origin       = $Origin
        Minor        = $status.Minor
        Patch        = $status.Patch
        Beta         = $status.Beta
    }
}

# Lists the releases at a location, newest first. A ZIP file is one release, with no tag filter. A folder holds release ZIPs
# directly and <tag> subfolders one level deep. Links are never listed or followed. Tags the GitHub list would hide are
# counted in Hidden instead of listed. A location that does not exist lists nothing.
function Get-CoworkerLocalReleaseOptions {
    param([Parameter(Mandatory)] [string] $Location)
    $fullLocation = [IO.Path]::GetFullPath($Location)
    if (Test-Path -LiteralPath $fullLocation -PathType Leaf) {
        $tag = Get-CoworkerPackageTag -ArchiveName (Split-Path -Leaf $fullLocation)
        return [pscustomobject]@{ Options = @(New-CoworkerLocalReleaseOption -Tag $tag -ZipPath $fullLocation -Origin 'direct-zip'); Hidden = 0 }
    }
    if (-not (Test-Path -LiteralPath $fullLocation -PathType Container)) {
        return [pscustomobject]@{ Options = @(); Hidden = 0 }
    }
    $options = [Collections.Generic.List[object]]::new()
    $hidden = 0
    foreach ($item in @(Get-ChildItem -LiteralPath $fullLocation -Force)) {
        if ($item.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)) { continue }
        if ($item.PSIsContainer) {
            $status = Get-CoworkerReleaseTagStatus -Tag $item.Name
            if ($status.Status -eq 'Supported') {
                $zipPath = Join-Path $item.FullName (Get-CoworkerArchiveName -Tag $status.Tag)
                $zip = Get-Item -LiteralPath $zipPath -Force -ErrorAction SilentlyContinue
                if ($null -ne $zip -and -not $zip.PSIsContainer -and -not $zip.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)) {
                    $options.Add((New-CoworkerLocalReleaseOption -Tag $status.Tag -ZipPath $zip.FullName -Origin 'version-folder'))
                }
                continue
            }
            $looksLikeRelease = @(Get-ChildItem -LiteralPath $item.FullName -File -Force | Where-Object { $_.Name -match $script:ArchiveNamePattern }).Count -gt 0
            if ($looksLikeRelease) { $hidden++ }
            continue
        }
        if ($item.Name -notmatch $script:ArchiveNamePattern) { continue }
        $tag = $Matches['tag']
        if ((Get-CoworkerReleaseTagStatus -Tag $tag).Status -ne 'Supported') {
            $hidden++
            continue
        }
        $options.Add((New-CoworkerLocalReleaseOption -Tag $tag -ZipPath $item.FullName -Origin 'direct-zip'))
    }
    $sorted = @($options | Sort-Object -Property Minor, Patch, Beta -Descending)
    return [pscustomobject]@{ Options = $sorted; Hidden = $hidden }
}

# Picks one release from a location. One option is taken as it is. Several are listed for a number, and a typed folder or ZIP
# is listed again. At most $script:LocalChoiceRounds rounds run, so repeated refusals end.
function Select-CoworkerLocalRelease {
    param(
        [Parameter(Mandatory)] [string] $Location,
        [Parameter(Mandatory)] [ValidateSet('fa', 'en')] [string] $Language,
        [Parameter(Mandatory)] [scriptblock] $Prompt
    )
    $current = [IO.Path]::GetFullPath($Location)
    for ($round = 1; $round -le $script:LocalChoiceRounds; $round++) {
        $listing = Get-CoworkerLocalReleaseOptions -Location $current
        $options = @($listing.Options)
        if ($listing.Hidden -gt 0) {
            Write-Host (Get-CoworkerMessage -Language $Language -Key 'LocalHidden' -Arguments @($listing.Hidden))
        }
        if ($options.Count -eq 1) { return $options[0] }
        if ($options.Count -eq 0) {
            Write-Host (Get-CoworkerMessage -Language $Language -Key 'LocalLocationEmpty' -Arguments @($current)) -ForegroundColor Yellow
            $current = Read-CoworkerLocationPath -Question (Get-CoworkerMessage -Language $Language -Key 'ZipPrompt') -Prompt $Prompt -Language $Language
            continue
        }
        Write-Host (Get-CoworkerMessage -Language $Language -Key 'LocalPick' -Arguments @($current))
        # The limit counts versions: every saved copy of a listed version is numbered.
        $tags = @($options | ForEach-Object { $_.Tag } | Select-Object -Unique)
        $listedTags = @($tags | Select-Object -First $script:ReleaseListLimit)
        $shown = @($options | Where-Object { $listedTags -ccontains $_.Tag })
        for ($index = 0; $index -lt $shown.Count; $index++) {
            Write-Host "  [$($index + 1)] $($shown[$index].Tag) ($($shown[$index].Origin)) $($shown[$index].ZipPath)"
        }
        if ($tags.Count -gt $listedTags.Count) {
            Write-Host (Get-CoworkerMessage -Language $Language -Key 'ReleaseOlder' -Arguments @(($tags.Count - $listedTags.Count), $tags[$listedTags.Count]))
        }
        # A tag can name both a direct ZIP and a version folder; the one listed first wins.
        $byTag = @{}
        foreach ($option in $options) { if (-not $byTag.ContainsKey($option.Tag)) { $byTag[$option.Tag] = $option.ZipPath } }
        $answer = Read-CoworkerLocationPath -Question (Get-CoworkerMessage -Language $Language -Key 'ZipChoice') -Prompt $Prompt -Language $Language `
            -Choices @($shown | ForEach-Object { $_.ZipPath }) -Names $byTag -DefaultPath $options[0].ZipPath
        $chosen = @($options | Where-Object { $_.ZipPath -ceq $answer })
        if ($chosen.Count -eq 1) { return $chosen[0] }
        $current = $answer
    }
    throw (Get-CoworkerMessage -Language $Language -Key 'LocalChoiceExhausted')
}

# Trusts the checksums.txt beside a ZIP only when the ZIP sits in releases\<tag>, that folder passes the saved-folder checks, and the
# deployment and releases roots pass the restricted-folder check. Any failure returns $null, so the caller falls back to the YES rule.
function Get-CoworkerSavedReleaseChecksum {
    param(
        [Parameter(Mandatory)] [string] $ZipPath,
        [Parameter(Mandatory)] [string] $ArchiveName,
        [Parameter(Mandatory)] [string] $Tag,
        [string] $SavedReleasesRoot
    )
    if ([string]::IsNullOrEmpty($SavedReleasesRoot)) { return $null }
    $releasesRoot = [IO.Path]::GetFullPath($SavedReleasesRoot)
    $folder = Split-Path -Parent $ZipPath
    if (-not [string]::Equals($folder, (Join-Path $releasesRoot $Tag), [StringComparison]::OrdinalIgnoreCase)) { return $null }
    try {
        Assert-CoworkerRestrictedDirectory -Path (Split-Path -Parent $releasesRoot)
        Assert-CoworkerRestrictedDirectory -Path $releasesRoot
    }
    catch {
        return $null
    }
    if (-not (Test-CoworkerSavedReleaseFolder -ReleaseDirectory $folder -ArchiveName $ArchiveName).Valid) { return $null }
    return Join-Path $folder $script:ChecksumFileName
}

function Resolve-CoworkerPackageSelection {
    param(
        [string] $PackagePath,
        [string] $ChecksumPath,
        [Parameter(Mandatory)] [string] $SearchDirectory,
        [Parameter(Mandatory)] [ValidateSet('fa', 'en')] [string] $Language,
        [Parameter(Mandatory)] [scriptblock] $Prompt,
        [string[]] $ReplaceableRoots = @(),
        [switch] $AskLocation,
        [string] $SavedReleasesRoot
    )
    if ([string]::IsNullOrEmpty($PackagePath)) {
        $location = $SearchDirectory
        if ($AskLocation) {
            $location = Read-CoworkerLocationPath -Question (Get-CoworkerMessage -Language $Language -Key 'LocalLocationPrompt' -Arguments @($SearchDirectory)) `
                -Prompt $Prompt -Language $Language -DefaultPath $SearchDirectory
        }
        $release = Select-CoworkerLocalRelease -Location $location -Language $Language -Prompt $Prompt
    }
    elseif (Test-Path -LiteralPath $PackagePath -PathType Container) {
        $release = Select-CoworkerLocalRelease -Location $PackagePath -Language $Language -Prompt $Prompt
    }
    else {
        if (-not (Test-Path -LiteralPath $PackagePath -PathType Leaf)) {
            throw "Package ZIP not found: '$PackagePath'."
        }
        $release = (Get-CoworkerLocalReleaseOptions -Location $PackagePath).Options[0]
    }
    $sourcePath = $release.ZipPath
    $archiveName = $release.ArchiveName
    $tag = $release.Tag
    Assert-CoworkerSourceLocation -Path $sourcePath -ReplaceableRoots $ReplaceableRoots -Language $Language

    $checksumSource = 'explicit'
    if ([string]::IsNullOrEmpty($ChecksumPath)) {
        $savedChecksum = Get-CoworkerSavedReleaseChecksum -ZipPath $sourcePath -ArchiveName $archiveName -Tag $tag -SavedReleasesRoot $SavedReleasesRoot
        if ($savedChecksum) {
            $ChecksumPath = $savedChecksum
            $checksumSource = 'saved-release'
        }
    }
    if ([string]::IsNullOrEmpty($ChecksumPath)) {
        $sibling = Join-Path (Split-Path -Parent $sourcePath) 'checksums.txt'
        $ChecksumPath = $null
        if (Test-Path -LiteralPath $sibling -PathType Leaf) {
            $acknowledgement = ([string] (& $Prompt (Get-CoworkerMessage -Language $Language -Key 'ChecksumSibling' -Arguments @($sibling)))).Trim()
            if ($acknowledgement -ceq 'YES') {
                $ChecksumPath = $sibling
                $checksumSource = 'acknowledged-sibling'
            }
        }
        if (-not $ChecksumPath) {
            $ChecksumPath = Read-CoworkerLocationPath -Question (Get-CoworkerMessage -Language $Language -Key 'ChecksumPrompt') -Prompt $Prompt -Language $Language -FileOnly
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

function Get-CoworkerReleaseTagStatus {
    param([AllowNull()] [string] $Tag)
    $unparsed = [pscustomobject]@{ Tag = $Tag; Status = 'Malformed'; Minor = 0; Patch = 0; Beta = 0 }
    if ([string]::IsNullOrEmpty($Tag) -or $Tag -cnotmatch $script:ReleaseTagPattern) { return $unparsed }
    $minor = [int] $Matches['minor']
    $patch = [int] $Matches['patch']
    $beta = [int] $Matches['beta']
    $status = if ((Compare-CoworkerTuple -Left @($minor, $patch, $beta) -Right $script:ReleaseFloor) -lt 0) { 'BelowFloor' } else { 'Supported' }
    return [pscustomobject]@{ Tag = $Tag; Status = $status; Minor = $minor; Patch = $patch; Beta = $beta }
}

function Compare-CoworkerTuple {
    param(
        [Parameter(Mandatory)] [int[]] $Left,
        [Parameter(Mandatory)] [int[]] $Right
    )
    for ($index = 0; $index -lt $Left.Count; $index++) {
        if ($Left[$index] -lt $Right[$index]) { return -1 }
        if ($Left[$index] -gt $Right[$index]) { return 1 }
    }
    return 0
}

function Get-CoworkerSortedReleaseCandidates {
    param([AllowNull()] [AllowEmptyCollection()] [object[]] $Releases)
    # A release is a candidate only when it is not a draft, its tag is on the supported channel and
    # it lists exactly one ZIP and exactly one checksums.txt. The launcher's own URLs are used, not
    # the browser_download_url values the API returns.
    $candidates = [Collections.Generic.List[object]]::new()
    foreach ($release in @($Releases)) {
        if ($null -eq $release -or $release.draft -eq $true) { continue }
        $status = Get-CoworkerReleaseTagStatus -Tag ([string] $release.tag_name)
        if ($status.Status -ne 'Supported') { continue }
        $assetNames = @(@($release.assets) | ForEach-Object { [string] $_.name })
        if (@($assetNames | Where-Object { $_ -ceq (Get-CoworkerArchiveName -Tag $status.Tag) }).Count -ne 1) { continue }
        if (@($assetNames | Where-Object { $_ -ceq $script:ChecksumFileName }).Count -ne 1) { continue }
        $candidates.Add($status)
    }
    # Numeric comparison, newest first: 2.10.0 sorts above 2.9.0.
    return @($candidates | Sort-Object -Property Minor, Patch, Beta -Descending)
}

function Get-CoworkerHttpStatus {
    param([Parameter(Mandatory)] [Exception] $Exception)
    if ($Exception.Data.Contains('CoworkerHttpStatus')) { return [int] $Exception.Data['CoworkerHttpStatus'] }
    $response = $Exception.Response
    if ($null -ne $response) { return [int] $response.StatusCode }
    return $null
}

function Invoke-CoworkerGitHubOperation {
    param(
        [Parameter(Mandatory)] [scriptblock] $Operation,
        [Parameter(Mandatory)] [ValidateSet('fa', 'en')] [string] $Language,
        [string] $Tag = '',
        [Parameter(Mandatory)] [int] $DelaySeconds
    )
    for ($attempt = 1; $attempt -le $script:GitHubAttempts; $attempt++) {
        try {
            return & $Operation
        }
        catch {
            $failure = $_.Exception
            $status = Get-CoworkerHttpStatus -Exception $failure
            if ($status -eq 404 -and $Tag) {
                throw (Get-CoworkerMessage -Language $Language -Key 'ReleaseMissing' -Arguments @($Tag))
            }
            # Client errors other than 408 are not retried: a refusal or a missing asset does not change on retry.
            if ($null -ne $status -and $status -ne 408 -and $status -lt 500) {
                throw (Get-CoworkerMessage -Language $Language -Key 'ReleaseRefused' -Arguments @($status))
            }
            if ($attempt -lt $script:GitHubAttempts) {
                Start-Sleep -Seconds $DelaySeconds
                continue
            }
            throw (Get-CoworkerMessage -Language $Language -Key 'NetworkFailure' -Arguments @($script:GitHubAttempts, $failure.Message))
        }
    }
}

function Read-CoworkerReleaseChoice {
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Candidates,
        [Parameter(Mandatory)] [scriptblock] $Prompt,
        [Parameter(Mandatory)] [ValidateSet('fa', 'en')] [string] $Language
    )
    $shown = [Math]::Min($Candidates.Count, $script:ReleaseListLimit)
    for ($index = 0; $index -lt $shown; $index++) {
        Write-Host "  [$($index + 1)] $($Candidates[$index].Tag)"
    }
    if ($Candidates.Count -gt $shown) {
        Write-Host (Get-CoworkerMessage -Language $Language -Key 'ReleaseOlder' -Arguments @(($Candidates.Count - $shown), $Candidates[$shown].Tag))
    }
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        $answer = ([string] (& $Prompt (Get-CoworkerMessage -Language $Language -Key 'ReleasePicker'))).Trim()
        if ($answer -ceq 'q' -or $answer -ceq 'Q') { throw (Get-CoworkerMessage -Language $Language -Key 'ReleaseCancelled') }
        if ($answer.Length -eq 0) { return $Candidates[0] }
        if ($answer -cmatch '^[0-9]{1,4}\z') {
            $number = [int] $answer
            if ($number -ge 1 -and $number -le $shown) { return $Candidates[$number - 1] }
        }
        $named = @($Candidates | Where-Object { $_.Tag -ceq $answer })
        if ($named.Count -gt 0) { return $named[0] }
        if ($attempt -lt 3) {
            Write-Host (Get-CoworkerMessage -Language $Language -Key 'ReleaseInvalid' -Arguments @($attempt)) -ForegroundColor Yellow
        }
    }
    throw (Get-CoworkerMessage -Language $Language -Key 'ReleaseChoiceExhausted')
}

function Resolve-CoworkerSourceMode {
    param(
        [string] $PackagePath,
        [string] $ChecksumPath,
        [string] $ReleaseTag,
        [Parameter(Mandatory)] [ValidateSet('fa', 'en')] [string] $Language,
        [Parameter(Mandatory)] [scriptblock] $Prompt
    )
    if ($ReleaseTag) { return 'GitHub' }
    if ($PackagePath -or $ChecksumPath) { return 'Local' }
    $answer = ([string] (& $Prompt (Get-CoworkerMessage -Language $Language -Key 'SourcePrompt'))).Trim()
    switch ($answer) {
        { $_ -ceq '' -or $_ -ceq '1' } { return 'GitHub' }
        '2' { return 'Local' }
        default { throw (Get-CoworkerMessage -Language $Language -Key 'SourceInvalid') }
    }
}

function Resolve-CoworkerGitHubTag {
    param(
        [string] $ReleaseTag,
        [Parameter(Mandatory)] [scriptblock] $ReleaseLister,
        [Parameter(Mandatory)] [scriptblock] $Prompt,
        [Parameter(Mandatory)] [ValidateSet('fa', 'en')] [string] $Language,
        [Parameter(Mandatory)] [int] $RetryDelaySeconds
    )
    if ($ReleaseTag) {
        $status = Get-CoworkerReleaseTagStatus -Tag $ReleaseTag
        if ($status.Status -eq 'Malformed') {
            throw (Get-CoworkerMessage -Language $Language -Key 'ReleaseIncompatible' -Arguments @($ReleaseTag, (Get-CoworkerMessage -Language $Language -Key 'TagMalformed')))
        }
        if ($status.Status -eq 'BelowFloor') {
            throw (Get-CoworkerMessage -Language $Language -Key 'ReleaseIncompatible' -Arguments @($ReleaseTag, (Get-CoworkerMessage -Language $Language -Key 'TagBelowFloor')))
        }
        return $ReleaseTag
    }
    $list = { & $ReleaseLister }.GetNewClosure()
    $received = @(Invoke-CoworkerGitHubOperation -Operation $list -Language $Language -DelaySeconds $RetryDelaySeconds)
    # Invoke-RestMethod hands a JSON array back as one object, so the list can arrive nested one level deep.
    # Flatten it, or the whole list reads as a single release with a joined tag.
    $releases = @(foreach ($item in $received) { foreach ($release in @($item)) { $release } })
    $candidates = @(Get-CoworkerSortedReleaseCandidates -Releases $releases)
    if ($candidates.Count -eq 0) { throw (Get-CoworkerMessage -Language $Language -Key 'ReleaseNone') }
    $choice = Read-CoworkerReleaseChoice -Candidates $candidates -Prompt $Prompt -Language $Language
    return $choice.Tag
}

function Get-CoworkerReleaseAssetUrl {
    param(
        [Parameter(Mandatory)] [string] $Tag,
        [Parameter(Mandatory)] [string] $Name
    )
    # Tag and Name are validated or fixed before this point. No URL is accepted from the operator or from the API.
    return "$($script:ReleaseDownloadBase)/$Tag/$Name"
}

function Save-CoworkerReleaseAsset {
    param(
        [Parameter(Mandatory)] [string] $Tag,
        [Parameter(Mandatory)] [string] $Name,
        [Parameter(Mandatory)] [string] $Destination,
        [Parameter(Mandatory)] [scriptblock] $AssetDownloader,
        [Parameter(Mandatory)] [ValidateSet('fa', 'en')] [string] $Language,
        [Parameter(Mandatory)] [int] $RetryDelaySeconds
    )
    if (Test-Path -LiteralPath $Destination) { throw "Download destination '$Destination' already exists." }
    $url = Get-CoworkerReleaseAssetUrl -Tag $Tag -Name $Name
    Write-Host (Get-CoworkerMessage -Language $Language -Key 'DownloadingAsset' -Arguments @($Name, $Tag))
    $download = { & $AssetDownloader -Url $url -Destination $Destination }.GetNewClosure()
    Invoke-CoworkerGitHubOperation -Operation $download -Language $Language -Tag $Tag -DelaySeconds $RetryDelaySeconds | Out-Null
    if (-not (Test-Path -LiteralPath $Destination -PathType Leaf)) { throw "Download of '$Name' produced no file." }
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

function Invoke-CoworkerVerifiedPackage {
    # The single verification path for both source modes. Nothing is extracted until the checksum row,
    # the ZIP layout and the pins have passed, and nothing is dispatched until the disk evidence passes.
    param(
        [Parameter(Mandatory)] [string] $ZipPath,
        [Parameter(Mandatory)] [string] $ChecksumPath,
        [Parameter(Mandatory)] [string] $ArchiveName,
        [Parameter(Mandatory)] [string] $Tag,
        [Parameter(Mandatory)] [string] $ExtractionRoot
    )
    $sha256 = Assert-CoworkerArchiveChecksum -ArchivePath $ZipPath -ArchiveName $ArchiveName -ChecksumPath $ChecksumPath
    $zipEvidence = Get-CoworkerZipEvidence -ZipPath $ZipPath -Tag $Tag
    Assert-CoworkerDispatchGeneration -Generation $zipEvidence.Generation

    Expand-CoworkerVerifiedArchive -ZipPath $ZipPath -Destination $ExtractionRoot | Out-Null
    $packageRoot = Join-Path $ExtractionRoot (Get-CoworkerTopDirectoryName -Tag $Tag)
    $evidence = Get-CoworkerPackageEvidence -PackageRoot $packageRoot -Tag $Tag
    Assert-CoworkerDispatchGeneration -Generation $evidence.Generation

    return [pscustomobject]@{
        Tag        = $Tag
        Sha256     = $sha256
        Root       = $packageRoot
        BundleDir  = Join-Path $packageRoot 'coworker-deploy'
        Generation = $evidence.Generation
        Inventory  = $evidence.Inventory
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

function New-CoworkerProtectedReleasesRoot {
    # Saved GitHub pairs live here. Only Remove-CoworkerSavedReleaseDirectory deletes a saved folder, and only the one for the tag being replaced.
    param([string] $ProgramDataRoot = $env:ProgramData)
    $anchor = [IO.Path]::GetFullPath($ProgramDataRoot)
    if (-not (Test-Path -LiteralPath $anchor -PathType Container)) { throw "ProgramData root '$anchor' is missing." }
    Assert-CoworkerNoReparsePoint -Path $anchor
    $deploymentRoot = Join-Path $anchor $script:DeploymentFolderName
    $releasesRoot = Join-Path $deploymentRoot $script:ReleasesFolderName
    foreach ($directory in @($deploymentRoot, $releasesRoot)) {
        if (Test-Path -LiteralPath $directory) {
            Assert-CoworkerRestrictedDirectory -Path $directory
        }
        else {
            New-CoworkerRestrictedDirectory -Path $directory
        }
    }
    return [IO.Path]::GetFullPath($releasesRoot)
}

function Assert-CoworkerSavedPairMatches {
    param(
        [Parameter(Mandatory)] [string] $ReleaseDirectory,
        [Parameter(Mandatory)] [string] $ArchiveName,
        [Parameter(Mandatory)] [string] $ZipPath,
        [Parameter(Mandatory)] [string] $ChecksumPath,
        [Parameter(Mandatory)] [string] $Tag,
        [Parameter(Mandatory)] [ValidateSet('fa', 'en')] [string] $Language
    )
    $mismatch = Get-CoworkerMessage -Language $Language -Key 'SavedMismatch' -Arguments @($Tag, $ReleaseDirectory)
    $entries = @(Get-ChildItem -LiteralPath $ReleaseDirectory -Force)
    $expectedNames = @($ArchiveName, $script:ChecksumFileName) | Sort-Object
    $actualNames = @($entries | ForEach-Object { $_.Name }) | Sort-Object
    if (($actualNames -join '|') -cne ($expectedNames -join '|')) { throw $mismatch }
    foreach ($entry in $entries) {
        if ($entry.PSIsContainer) { throw $mismatch }
        Assert-CoworkerNoReparsePoint -Path $entry.FullName
    }
    $savedZip = Join-Path $ReleaseDirectory $ArchiveName
    $savedChecksum = Join-Path $ReleaseDirectory $script:ChecksumFileName
    if ((Get-FileHash -LiteralPath $savedZip -Algorithm SHA256).Hash -cne (Get-FileHash -LiteralPath $ZipPath -Algorithm SHA256).Hash) { throw $mismatch }
    if ((Get-FileHash -LiteralPath $savedChecksum -Algorithm SHA256).Hash -cne (Get-FileHash -LiteralPath $ChecksumPath -Algorithm SHA256).Hash) { throw $mismatch }
}

function Get-CoworkerSanitizedReason {
    param([AllowNull()] [string] $Reason)
    return ([regex]::Replace([string] $Reason, '[\p{Cc}\s]+', ' ')).Trim()
}

# Keyed reasons print the message for the session language. A reason without a key (a raw exception text) prints as it is.
function Get-CoworkerSavedReasonText {
    param(
        [Parameter(Mandatory)] [pscustomobject] $Check,
        [Parameter(Mandatory)] [ValidateSet('fa', 'en')] [string] $Language
    )
    if (-not $Check.PSObject.Properties['ReasonKey']) { return Get-CoworkerSanitizedReason -Reason $Check.Reason }
    $arguments = @($Check.ReasonArguments | ForEach-Object { Get-CoworkerSanitizedReason -Reason ([string]$_) })
    return Get-CoworkerSanitizedReason -Reason (Get-CoworkerMessage -Language $Language -Key $Check.ReasonKey -Arguments $arguments)
}

# Checks only the shape of a saved folder. It never throws for a faulty cache: the reason says what is wrong.
function Test-CoworkerSavedReleaseFolder {
    param(
        [Parameter(Mandatory)] [string] $ReleaseDirectory,
        [Parameter(Mandatory)] [string] $ArchiveName
    )
    try {
        Assert-CoworkerRestrictedDirectory -Path $ReleaseDirectory
    }
    catch {
        return [pscustomobject]@{
            Valid = $false
            Reason = $_.Exception.Message
            ReasonKey = 'SavedReasonNotRestricted'
            ReasonArguments = @($_.Exception.Message)
        }
    }
    try {
        $entries = @(Get-ChildItem -LiteralPath $ReleaseDirectory -Force)
        $names = @($entries | ForEach-Object { $_.Name })
        if ($entries.Count -ne 2 -or $names -cnotcontains $ArchiveName -or $names -cnotcontains $script:ChecksumFileName) {
            return [pscustomobject]@{
                Valid = $false
                Reason = "the folder must hold exactly $ArchiveName and $($script:ChecksumFileName)"
                ReasonKey = 'SavedReasonCount'
                ReasonArguments = @($ArchiveName, $script:ChecksumFileName)
            }
        }
        foreach ($entry in $entries) {
            if ($entry.PSIsContainer) {
                return [pscustomobject]@{
                    Valid = $false
                    Reason = "subfolder '$($entry.Name)' is not allowed"
                    ReasonKey = 'SavedReasonSubfolder'
                    ReasonArguments = @($entry.Name)
                }
            }
            if ($entry.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)) {
                return [pscustomobject]@{
                    Valid = $false
                    Reason = "entry '$($entry.Name)' is a link or junction"
                    ReasonKey = 'SavedReasonLink'
                    ReasonArguments = @($entry.Name)
                }
            }
        }
        return [pscustomobject]@{ Valid = $true; Reason = '' }
    }
    catch {
        return [pscustomobject]@{
            Valid = $false
            Reason = $_.Exception.Message
            ReasonKey = 'SavedReasonUnreadable'
            ReasonArguments = @($_.Exception.Message)
        }
    }
}

# A saved pair is valid when its folder passes Test-CoworkerSavedReleaseFolder and its checksums.txt equals the fresh list.
# Cache faults come back as a reason. A fault in the fresh list is not a cache fault and still throws.
function Test-CoworkerSavedReleasePair {
    param(
        [Parameter(Mandatory)] [string] $ReleaseDirectory,
        [Parameter(Mandatory)] [string] $ArchiveName,
        [Parameter(Mandatory)] [string] $ChecksumPath
    )
    $folder = Test-CoworkerSavedReleaseFolder -ReleaseDirectory $ReleaseDirectory -ArchiveName $ArchiveName
    if (-not $folder.Valid) { return $folder }
    $freshSha256 = (Get-FileHash -LiteralPath $ChecksumPath -Algorithm SHA256).Hash
    try {
        $savedSha256 = (Get-FileHash -LiteralPath (Join-Path $ReleaseDirectory $script:ChecksumFileName) -Algorithm SHA256).Hash
    }
    catch {
        return [pscustomobject]@{
            Valid = $false
            Reason = $_.Exception.Message
            ReasonKey = 'SavedReasonUnreadable'
            ReasonArguments = @($_.Exception.Message)
        }
    }
    if ($savedSha256 -cne $freshSha256) {
        return [pscustomobject]@{
            Valid = $false
            Reason = "$($script:ChecksumFileName) differs from the official checksums.txt"
            ReasonKey = 'SavedReasonChecksumDiffers'
            ReasonArguments = @($script:ChecksumFileName)
        }
    }
    return [pscustomobject]@{ Valid = $true; Reason = '' }
}

# Deletes a real folder and everything in it in one call. .NET removes a reparse point as a link and never enters it,
# so a link swapped in under the tree during the delete keeps its target content.
function Remove-CoworkerSavedReleaseTree {
    param([Parameter(Mandatory)] [string] $Directory)
    [IO.Directory]::Delete($Directory, $true)
}

# Removes only releases\<tag>. A link at that path is removed as a link, and a plain file there is removed as a file.
function Remove-CoworkerSavedReleaseDirectory {
    param(
        [Parameter(Mandatory)] [string] $ReleasesRoot,
        [Parameter(Mandatory)] [string] $Tag
    )
    if ($Tag -cnotmatch $script:ReleaseTagPattern) { throw "Refusing to remove a saved folder for '$Tag': not a release tag." }
    $releaseDirectory = Join-Path $ReleasesRoot $Tag
    $item = Get-Item -LiteralPath $releaseDirectory -Force -ErrorAction SilentlyContinue
    if ($null -eq $item) { return }
    if (-not $item.PSIsContainer -or $item.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)) {
        $item.Delete()
        return
    }
    Remove-CoworkerSavedReleaseTree -Directory $releaseDirectory
}

function Publish-CoworkerReleasePair {
    # Copies the verified pair into a fresh restricted folder, then renames that folder to releases\<tag>.
    # Directory.Move never replaces an existing folder, so a concurrent or earlier save is never clobbered.
    param(
        [Parameter(Mandatory)] [string] $ReleasesRoot,
        [Parameter(Mandatory)] [string] $Tag,
        [Parameter(Mandatory)] [string] $ArchiveName,
        [Parameter(Mandatory)] [string] $ZipPath,
        [Parameter(Mandatory)] [string] $ChecksumPath,
        [Parameter(Mandatory)] [ValidateSet('fa', 'en')] [string] $Language
    )
    $releaseDirectory = Join-Path $ReleasesRoot $Tag
    $incoming = Join-Path $ReleasesRoot ".incoming-$([guid]::NewGuid().ToString('N'))"
    New-CoworkerRestrictedDirectory -Path $incoming
    $createdNew = $false
    try {
        Copy-Item -LiteralPath $ZipPath -Destination (Join-Path $incoming $ArchiveName)
        Copy-Item -LiteralPath $ChecksumPath -Destination (Join-Path $incoming $script:ChecksumFileName)
        try {
            [IO.Directory]::Move($incoming, $releaseDirectory)
            $createdNew = $true
        }
        catch {
            if (-not (Test-Path -LiteralPath $releaseDirectory)) { throw }
        }
    }
    finally {
        if (Test-Path -LiteralPath $incoming) { Remove-Item -LiteralPath $incoming -Recurse -Force }
    }
    Assert-CoworkerRestrictedDirectory -Path $releaseDirectory
    if (-not $createdNew) {
        Assert-CoworkerSavedPairMatches -ReleaseDirectory $releaseDirectory -ArchiveName $ArchiveName -ZipPath $ZipPath -ChecksumPath $ChecksumPath -Tag $Tag -Language $Language
    }
    return [pscustomobject]@{
        Directory   = $releaseDirectory
        ZipPath     = Join-Path $releaseDirectory $ArchiveName
        ChecksumPath = Join-Path $releaseDirectory $script:ChecksumFileName
        CreatedNew  = $createdNew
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
        [string] $ReleaseTag,
        [string] $SearchDirectory,
        [string] $Language,
        [scriptblock] $Prompt = { param([string] $Text) Read-Host $Text },
        [scriptblock] $ReleaseLister = $script:DefaultReleaseLister,
        [scriptblock] $AssetDownloader = $script:DefaultAssetDownloader,
        [int] $RetryDelaySeconds = 3,
        [string] $ProgramDataRoot = $env:ProgramData,
        [string[]] $ReplaceableRoots = (Get-CoworkerReplaceableRoots)
    )
    Assert-CoworkerSourceParameters -PackagePath $PackagePath -ChecksumPath $ChecksumPath -ReleaseTag $ReleaseTag
    Assert-CoworkerWindowsHost
    Assert-CoworkerAdministrator
    Assert-CoworkerInteractiveSession

    $resolvedLanguage = Resolve-CoworkerLanguage -Language $Language -Prompt $Prompt
    Write-Host (Get-CoworkerMessage -Language $resolvedLanguage -Key 'Staging')

    $sourceMode = Resolve-CoworkerSourceMode -PackagePath $PackagePath -ChecksumPath $ChecksumPath -ReleaseTag $ReleaseTag -Language $resolvedLanguage -Prompt $Prompt
    if ($sourceMode -eq 'Local') {
        # The location question is asked only when no source path and no search folder were given. The default is the saved-release folder.
        $askLocation = [string]::IsNullOrEmpty($PackagePath) -and [string]::IsNullOrEmpty($ChecksumPath) -and -not $PSBoundParameters.ContainsKey('SearchDirectory')
        $releasesRoot = Get-CoworkerReleasesRootPath -ProgramDataRoot $ProgramDataRoot
        if ([string]::IsNullOrEmpty($SearchDirectory)) { $SearchDirectory = $releasesRoot }
        $selection = Resolve-CoworkerPackageSelection -PackagePath $PackagePath -ChecksumPath $ChecksumPath -SearchDirectory $SearchDirectory `
            -Language $resolvedLanguage -Prompt $Prompt -ReplaceableRoots $ReplaceableRoots -AskLocation:$askLocation -SavedReleasesRoot $releasesRoot
        $tag = $selection.Tag
        $archiveName = $selection.ArchiveName
        Write-Host "Target release: $tag"
        Write-Host "Package: $($selection.SourcePath)"
        Write-Host "Checksum list: $($selection.ChecksumPath) ($($selection.ChecksumSource))"
    }
    else {
        $tag = Resolve-CoworkerGitHubTag -ReleaseTag $ReleaseTag -ReleaseLister $ReleaseLister -Prompt $Prompt `
            -Language $resolvedLanguage -RetryDelaySeconds $RetryDelaySeconds
        $archiveName = Get-CoworkerArchiveName -Tag $tag
        Write-Host "Target release: $tag"
        Write-Host "Source: official GitHub release $tag"
    }

    $staging = New-CoworkerProtectedStagingDirectory -ProgramDataRoot $ProgramDataRoot
    try {
        if ($sourceMode -eq 'Local') {
            $protectedZip = Join-Path $staging $archiveName
            Copy-Item -LiteralPath $selection.SourcePath -Destination $protectedZip
            $verified = Invoke-CoworkerVerifiedPackage -ZipPath $protectedZip -ChecksumPath $selection.ChecksumPath -ArchiveName $archiveName `
                -Tag $tag -ExtractionRoot (Join-Path $staging 'extracted')
            $sourcePath = $selection.SourcePath
        }
        else {
            $downloadRoot = Join-Path $staging 'download'
            New-Item -ItemType Directory -Path $downloadRoot | Out-Null
            $checksumDownload = Join-Path $downloadRoot $script:ChecksumFileName
            $zipDownload = Join-Path $downloadRoot $archiveName
            Save-CoworkerReleaseAsset -Tag $tag -Name $script:ChecksumFileName -Destination $checksumDownload `
                -AssetDownloader $AssetDownloader -Language $resolvedLanguage -RetryDelaySeconds $RetryDelaySeconds

            # The saved folder is never extracted. A reused ZIP is copied into staging and verified there, so the
            # copy that runs is the copy that was checked. An invalid folder is removed; a folder that cannot be removed is not saved over.
            $releasesRoot = New-CoworkerProtectedReleasesRoot -ProgramDataRoot $ProgramDataRoot
            $savedDirectory = Join-Path $releasesRoot $tag
            $savedStaging = Join-Path $staging 'saved'
            $extractionRoot = Join-Path $staging 'extracted'
            $verified = $null
            $publishPair = $true
            if ($null -ne (Get-Item -LiteralPath $savedDirectory -Force -ErrorAction SilentlyContinue)) {
                $check = Test-CoworkerSavedReleasePair -ReleaseDirectory $savedDirectory -ArchiveName $archiveName -ChecksumPath $checksumDownload
                if ($check.Valid) {
                    $savedCopy = Join-Path $savedStaging $archiveName
                    try {
                        New-Item -ItemType Directory -Path $savedStaging | Out-Null
                        Copy-Item -LiteralPath (Join-Path $savedDirectory $archiveName) -Destination $savedCopy
                        $verified = Invoke-CoworkerVerifiedPackage -ZipPath $savedCopy -ChecksumPath $checksumDownload -ArchiveName $archiveName `
                            -Tag $tag -ExtractionRoot $extractionRoot
                    }
                    catch {
                        $check = [pscustomobject]@{
                            Valid = $false
                            Reason = $_.Exception.Message
                            ReasonKey = 'SavedReasonVerifyFailed'
                            ReasonArguments = @($_.Exception.Message)
                        }
                    }
                }
                if ($null -ne $verified) {
                    $protectedZip = $savedCopy
                    $sourcePath = Join-Path $savedDirectory $archiveName
                    $publishPair = $false
                    Write-Host (Get-CoworkerMessage -Language $resolvedLanguage -Key 'SavedReused' -Arguments @($tag, $savedDirectory))
                }
                else {
                    Write-Host (Get-CoworkerMessage -Language $resolvedLanguage -Key 'SavedInvalid' `
                            -Arguments @($tag, $savedDirectory, (Get-CoworkerSavedReasonText -Check $check -Language $resolvedLanguage)))
                    foreach ($leftover in @($savedStaging, $extractionRoot)) {
                        if (Test-Path -LiteralPath $leftover) { Remove-Item -LiteralPath $leftover -Recurse -Force }
                    }
                    try {
                        Remove-CoworkerSavedReleaseDirectory -ReleasesRoot $releasesRoot -Tag $tag
                    }
                    catch {
                        Write-Host (Get-CoworkerMessage -Language $resolvedLanguage -Key 'SavedNotRemoved' `
                                -Arguments @($savedDirectory, (Get-CoworkerSanitizedReason -Reason $_.Exception.Message)))
                        $publishPair = $false
                    }
                }
            }

            if ($null -eq $verified) {
                Save-CoworkerReleaseAsset -Tag $tag -Name $archiveName -Destination $zipDownload `
                    -AssetDownloader $AssetDownloader -Language $resolvedLanguage -RetryDelaySeconds $RetryDelaySeconds
                $protectedZip = $zipDownload
                $sourcePath = $zipDownload
                $verified = Invoke-CoworkerVerifiedPackage -ZipPath $zipDownload -ChecksumPath $checksumDownload -ArchiveName $archiveName `
                    -Tag $tag -ExtractionRoot $extractionRoot
                if ($publishPair) {
                    $saved = Publish-CoworkerReleasePair -ReleasesRoot $releasesRoot -Tag $tag -ArchiveName $archiveName `
                        -ZipPath $zipDownload -ChecksumPath $checksumDownload -Language $resolvedLanguage
                    try {
                        Assert-CoworkerSavedPairMatches -ReleaseDirectory $saved.Directory -ArchiveName $archiveName `
                            -ZipPath $zipDownload -ChecksumPath $checksumDownload -Tag $tag -Language $resolvedLanguage
                        $savedZipSha256 = (Get-FileHash -LiteralPath $saved.ZipPath -Algorithm SHA256).Hash.ToLowerInvariant()
                        if ($savedZipSha256 -cne $verified.Sha256.ToLowerInvariant()) {
                            throw (Get-CoworkerMessage -Language $resolvedLanguage -Key 'SavedMismatch' -Arguments @($tag, $saved.Directory))
                        }
                    }
                    catch {
                        if ($saved.CreatedNew) { Remove-Item -LiteralPath $saved.Directory -Recurse -Force }
                        throw
                    }
                    Write-Host (Get-CoworkerMessage -Language $resolvedLanguage -Key 'SavedPackage' -Arguments @($saved.Directory))
                    $sourcePath = $saved.ZipPath
                }
            }
        }

        $package = [pscustomobject]@{
            Tag              = $tag
            Sha256           = $verified.Sha256
            SourcePath       = $sourcePath
            ZipPath          = $protectedZip
            StagingDirectory = $staging
            Root             = $verified.Root
            BundleDir        = $verified.BundleDir
            Generation       = $verified.Generation
            Inventory        = $verified.Inventory
            Language         = $resolvedLanguage
        }
        Write-Host "Verified: $tag, SHA-256 $($verified.Sha256), $($verified.Inventory.Count) files, generation $($verified.Generation)."
        Write-Host "Dispatching the verified $($script:ReleaseOnlyManagerName)."
        try {
            return Invoke-CoworkerVerifiedManager -Package $package
        }
        catch {
            Write-Host "The verified manager failed: $($_.Exception.Message) The package at '$sourcePath' is unchanged and remains the recovery package."
            return 2
        }
    }
    finally {
        Remove-CoworkerOwnedStagingDirectory -StagingDirectory $staging -ProgramDataRoot $ProgramDataRoot
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    try {
        $exitCode = Invoke-CoworkerDeploymentLauncher -PackagePath $PackagePath -ChecksumPath $ChecksumPath -ReleaseTag $ReleaseTag -Language $Language
        exit $exitCode
    }
    catch {
        Write-Host "Launcher stopped: $($_.Exception.Message)" -ForegroundColor Red
        exit 1
    }
}
