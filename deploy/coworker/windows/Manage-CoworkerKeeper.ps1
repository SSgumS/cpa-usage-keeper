<#
.SYNOPSIS
    Guided controller for the Coworker Keeper Windows deployment. Runs only from the
    release package that Start-CoworkerDeployment.ps1 verified.

.DESCRIPTION
    Menu loop until Exit: the controller shows status from read-only inspection and the menu,
    runs the operation chosen, prints a refreshed status, and shows the menu again. The loop
    ends at Exit, at `c` on the main menu, after three consecutive invalid entries, or on a
    package or lock integrity stop. Each operation runs under its own lock and checks. Writes
    follow a separate typed review. The review records a fingerprint of the approved
    values and the host facts they rest on (SCM state, ACL fingerprints, retained data).
    Network changes are not fingerprinted. The fingerprint is recomputed under the shared operation
    lock before anything is written, and any drift stops the operation.

    Installed files are trusted only after the controller proves them against the verified
    package inventory and the SCM service record. Nothing installed is executed before that.

    Language comes from the verified package (fa or en, en by default). Nested tool output
    is captured, sanitized and never printed raw.

    Return value: exactly one [pscustomobject] with ExitCode on the success stream. The code is
    the most severe result among the operations that ran, ranked 2 > 3 > 1 > 0, and 0 when none
    ran. A session stop (unreadable locations record, failed package check, or a lock still held
    after an operation) returns at least 1, and 2 for a leaked lock.
      0  completed, or canceled before any deployment change
      1  refused before any deployment change (including approval drift)
      2  failed after a change started; the printed state says what to check next
      3  installed or checked, but verification did not pass

.PARAMETER VerifiedPackage
    Package evidence built by Start-CoworkerDeployment.ps1: Tag, Sha256, SourcePath,
    ZipPath, StagingDirectory, Root, BundleDir, Generation, Inventory and an optional
    Language ('fa' or 'en').

.EXAMPLE
    pwsh -NoProfile -File .\Start-CoworkerDeployment.ps1
#>
[CmdletBinding()]
param(
    [pscustomobject] $VerifiedPackage
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'CoworkerKeeper.Common.ps1')

$script:ManagerReleaseOnlyName = 'Manage-CoworkerKeeper.ps1'
$script:ManagerInstalledScriptNames = @(
    'CoworkerKeeper.Common.ps1', 'Install-CoworkerKeeper.ps1', 'Register-CoworkerKeeperService.ps1',
    'Rollback-CoworkerKeeper.ps1', 'Test-CoworkerKeeperDeployment.ps1', 'Test-CreditManagerPricingGate.ps1',
    'Uninstall-CoworkerKeeper.ps1', 'Update-CreditManagerDll.ps1', 'Upgrade-CoworkerKeeper.ps1'
)
$script:ManagerRequiredBundleBinaries = @('coworker-deploy-parser.exe', 'WinSW-x64.exe')
$script:ManagerKeeperBinaryName = 'cpa-usage-keeper.exe'
$script:ManagerInstalledWinSwName = 'winsw.exe'
# Journal phases that restore no files from a recovery point. Every other phase, including one this
# controller does not recognise, must prove its recorded recovery point before any recovery write.
$script:ManagerNonRestoringPhases = @(
    '', 'journal-started', 'service-disabled', 'writer-stopped', 'recovery-captured',
    'scripts-refreshed', 'rollback-readyz-passed', 'rollback-compensation-started',
    'rollback-compensation-verified', 'rollback-compensation-ready'
)
$script:ManagerCreditManagerBaseUrl = 'http://127.0.0.1:8317'
$script:ManagerPricingModelPattern = '\A[a-zA-Z0-9][a-zA-Z0-9_.:/@+-]{0,255}\z'
$script:ManagerLoginPlaceholder = 'replace-with-your-login-password'
$script:ManagerMaxPromptAttempts = 3
$script:ManagerMaxScopeAttempts = 5
$script:ManagerSupportedLanguages = @('fa', 'en')
$script:ManagerUninstallScriptName = 'Uninstall-CoworkerKeeper.ps1'
# Release pairs whose upgrade and rollback passed the offline suite. Empty in this build:
# no pair is tested, so upgrade, rollback and journal-directed recovery stay disabled.
$script:ManagerTestedReleasePairs = @()
$script:CoworkerActiveLanguage = 'en'

# ---------------------------------------------------------------------------
# Bilingual text. Every user-facing line goes through Get-CoworkerText or
# Write-CoworkerText. Missing Persian text falls back to English; an unknown key
# is a programming error and throws. Typed tokens (yes, c, INSTALL, ADOPT) are
# ASCII in both languages so the same words work everywhere.
# ---------------------------------------------------------------------------

$script:CoworkerTextCatalog = @{
    'lang.unsupported' = @{ fa = 'زبان {0} پشتیبانی نمی‌شود؛ از fa یا en استفاده کنید.'; en = 'Language {0} is not supported; use fa or en.' }
    'pkg.launcherOnly' = @{ fa = 'این کنترلر فقط از Start-CoworkerDeployment.ps1 و با بستهٔ تأییدشده اجرا می‌شود.'; en = 'Manage-CoworkerKeeper.ps1 runs only from Start-CoworkerDeployment.ps1 with a verified package.' }
    'manager.stopped'  = @{ fa = 'کنترلر متوقف شد: {0}'; en = 'Manager stopped: {0}' }
    'status.heading'   = @{ fa = 'وضعیت'; en = 'Status' }
    'status.refreshed' = @{ fa = 'وضعیت پس از عملیات'; en = 'Refreshed status' }
    'status.state'     = @{ fa = 'وضعیت کلی: {0}'; en = 'State: {0}' }
    'status.service'   = @{ fa = '  سرویس: {0}{1}'; en = '  Service: {0}{1}' }
    'status.running'   = @{ fa = ' (در حال اجرا)'; en = ' (running)' }
    'status.trust'     = @{ fa = '  اعتماد به فایل‌های نصب‌شده: {0}'; en = '  Installed files trust: {0}' }
    'status.app'       = @{ fa = '  پوشهٔ برنامه: {0}'; en = '  App folder: {0}' }
    'status.appPresent' = @{ fa = 'فایل اجرایی keeper موجود است'; en = 'keeper executable present' }
    'status.appAbsent'  = @{ fa = 'فایل اجرایی keeper موجود نیست'; en = 'no keeper executable' }
    'status.journal'   = @{ fa = '  دفترچهٔ عملیات: {0}'; en = '  Operation journal: {0}' }
    'status.receipt'   = @{ fa = '  رسید نصب: {0}'; en = '  Install receipt: {0}' }
    'status.scope'     = @{ fa = '  محدودهٔ شبکهٔ تأییدشده: {0}{1}'; en = '  Approved network scope: {0}{1}' }
    'status.retained'  = @{ fa = '  داده‌های باقی‌مانده در پوشهٔ داده: {0}'; en = '  Retained data in the data folder: {0}' }
    'status.none'      = @{ fa = 'ندارد'; en = 'none' }
    'status.next'      = @{ fa = '  اقدام بعدی امن: {0}'; en = '  Next safe action: {0}' }
    'state.CleanInstall'   = @{ fa = 'نصب تازه'; en = 'Clean install' }
    'state.RetainedData'   = @{ fa = 'داده یا تنظیمات باقی‌مانده'; en = 'Retained data present' }
    'state.Running'        = @{ fa = 'در حال اجرا (هویت تأییدشده)'; en = 'Running (identity verified)' }
    'state.Stopped'        = @{ fa = 'متوقف (هویت تأییدشده)'; en = 'Stopped (identity verified)' }
    'state.Interrupted'    = @{ fa = 'عملیات ناتمام'; en = 'Interrupted operation' }
    'state.Mixed'          = @{ fa = 'وضعیت مخلوط یا ناسازگار'; en = 'Mixed or inconsistent' }
    'state.Unknown'        = @{ fa = 'نامشخص'; en = 'Unknown' }
    'trust.state.Trusted'      = @{ fa = 'تأییدشده'; en = 'verified' }
    'trust.state.Untrusted'    = @{ fa = 'تأیید نشده'; en = 'not verified' }
    'trust.state.NotApplicable' = @{ fa = 'قابل اعمال نیست'; en = 'not applicable' }
    'trust.state.Unavailable'  = @{ fa = 'قابل خواندن نیست'; en = 'unavailable' }
    'trust.ok'           = @{ fa = 'فایل‌های نصب‌شده و هویت SCM با بستهٔ تأییدشده مطابقت دارند'; en = 'installed files and SCM identity match the verified package' }
    'trust.noService'    = @{ fa = 'سرویس SCM ثبت نشده است'; en = 'SCM service is not registered' }
    'trust.notInstalled' = @{ fa = 'فایل‌های برنامه نصب نشده‌اند'; en = 'application files are not installed' }
    'trust.unavailable'  = @{ fa = 'هویت سرویس قابل خواندن نیست'; en = 'service identity could not be read' }
    'trust.pathName'     = @{ fa = 'مسیر سرویس SCM همان winsw.exe نصب‌شده در پوشهٔ برنامه نیست'; en = 'SCM service path does not name the installed winsw.exe in the app folder' }
    'trust.startName'    = @{ fa = 'هویت اجرای سرویس با هویت تعیین‌شدهٔ Coworker برابر نیست'; en = 'SCM service identity differs from the required Coworker identity' }
    'trust.winswHash'    = @{ fa = 'winsw.exe نصب‌شده با نسخهٔ سنجاق‌شده و بستهٔ تأییدشده برابر نیست'; en = 'installed winsw.exe does not match the pinned and packaged WinSW' }
    'trust.keeperHash'   = @{ fa = 'cpa-usage-keeper.exe نصب‌شده با فهرست بستهٔ تأییدشده برابر نیست'; en = 'installed cpa-usage-keeper.exe does not match the verified package inventory' }
    'next.CleanInstall'    = @{ fa = 'نصب راهنمایی‌شده را شروع کنید. تا تأیید بررسی چیزی تغییر نمی‌کند.'; en = 'Start the guided install. Nothing changes until you approve a review.' }
    'next.RetainedData'    = @{ fa = 'داده‌های باقی‌مانده فقط با پذیرش صریح و بازسازی تنظیمات نصب می‌شوند.'; en = 'Retained data is adopted only with explicit adoption and settings regeneration consent.' }
    'next.Running'         = @{ fa = 'برای بررسی وضعیت زنده verify را اجرا کنید. این کار چیزی را تغییر نمی‌دهد.'; en = 'Run verify to check live state. This changes nothing.' }
    'next.Stopped'         = @{ fa = 'سرویس را با مدیر سرویس عادی شروع کنید، سپس verify کنید. نصب و ارتقا تا زمان توقف پیشنهاد نمی‌شود.'; en = 'Start the keeper through its normal service manager, then verify. Install and upgrade are not offered while it is stopped.' }
    'next.Interrupted'     = @{ fa = 'عملیات قبلی تمام نشده است. نصب یا ارتقا نکنید و ابتدا با ابزار بازیابی وضعیت را مشخص کنید.'; en = 'An earlier operation did not finish. Do not install or upgrade; reconcile it with the recovery tool first.' }
    'next.Mixed'           = @{ fa = 'سرویس، پوشهٔ برنامه یا رسید با یک نصب کامل نمی‌خوانند. پیش از هر تغییر، بررسی دستی کنید.'; en = 'The service, app folder or receipt do not describe one complete install. Diagnose manually before any change.' }
    'next.Unknown'         = @{ fa = 'وضعیت نامشخص است؛ تا روشن شدن فقط بررسی‌های فقط‌خواندنی مجاز است.'; en = 'State is unknown; only read-only checks are allowed until it is clear.' }
    'menu.status'     = @{ fa = 'نمایش وضعیت (فقط خواندنی)'; en = 'Show status (read-only)' }
    'menu.install'    = @{ fa = 'نصب Coworker Keeper (راهنمایی‌شده)'; en = 'Install Coworker Keeper (guided)' }
    'menu.installRetained' = @{ fa = 'نصب با پذیرش داده‌های باقی‌مانده و بازسازی تنظیمات'; en = 'Install with retained-data adoption and settings regeneration' }
    'menu.verify'     = @{ fa = 'بررسی keeper نصب‌شده (فقط خواندنی)'; en = 'Verify installed keeper (read-only checks)' }
    'menu.pricing'    = @{ fa = 'بررسی قیمت Credit Manager (فقط خواندنی)'; en = 'Check Credit Manager pricing (read-only probe)' }
    'menu.plugin'     = @{ fa = 'نگه‌داری افزونهٔ Credit Manager (نصب یا به‌روزرسانی، بازگردانی، رفع تلاش ناتمام)'; en = 'Credit Manager plugin maintenance (install or update, restore, resolve interrupted attempt)' }
    'menu.adopt'      = @{ fa = 'پذیرش محدودهٔ شبکهٔ موجود'; en = 'Adopt the existing network scope' }
    'menu.exit'       = @{ fa = 'خروج'; en = 'Exit' }
    'menu.choose'     = @{ fa = 'شماره اقدام را وارد کنید'; en = 'Choose an action number' }
    'menu.invalid'    = @{ fa = 'شمارهٔ معتبر از فهرست را وارد کنید.'; en = 'Enter a number from the list.' }
    'menu.unavailable' = @{ fa = 'در دسترس نیست: {0}'; en = 'Not available: {0}' }
    'menu.notApplicable' = @{ fa = 'در وضعیت {0} قابل انجام نیست.'; en = 'Not applicable in state {0}.' }
    'menu.attemptsEnded' = @{ fa = 'شماره‌ای معتبر وارد نشد. هیچ عملیاتی اجرا نشد.'; en = 'No valid number was entered. No operation ran.' }
    'prompt.approve'   = @{ fa = 'برای تأیید «yes» و برای لغو «c» را تایپ کنید'; en = "Type 'yes' to approve, or 'c' to cancel" }
    'prompt.approveInvalid' = @{ fa = 'فقط «yes» تأیید است؛ برای لغو «c» را وارد کنید.'; en = "Type exactly 'yes' to approve, or 'c' to cancel." }
    'prompt.valueRequired' = @{ fa = 'مقدار لازم است؛ دوباره وارد کنید.'; en = 'A value is required. Enter it again.' }
    'prompt.secretMismatch' = @{ fa = 'دو مقدار وارد‌شده یکسان نیستند؛ دوباره وارد کنید.'; en = 'The two entries do not match; enter them again.' }
    'prompt.noValue'   = @{ fa = 'مقدار لازم وارد نشد؛ عملیات لغو شد.'; en = 'No value was entered for a required prompt; the operation was canceled.' }
    'prompt.noSecret'  = @{ fa = 'برای یک مقدار لازم، مقدار معتبری وارد نشد.'; en = 'No valid value was entered for a required secret.' }
    'prompt.noApproval' = @{ fa = 'تأیید داده نشد.'; en = 'Approval was not given.' }
    'prompt.canceled'  = @{ fa = 'توسط اپراتور لغو شد.'; en = 'Canceled by the operator.' }
    'op.canceled'      = @{ fa = 'لغو شد. هیچ تغییری روی این سیستم انجام نشد.'; en = 'Canceled. No deployment changes were made.' }
    'op.refusedState'  = @{ fa = 'نصب در وضعیت {0} انجام نمی‌شود. هیچ تغییری داده نشد.'; en = 'Install is refused in state {0}. Nothing was changed.' }
    'guided.why'      = @{ fa = 'پیش‌نمایش نصب: فهرست زیر کارهایی است که پس از تأیید شما انجام می‌شود. تاکنون هیچ تغییری انجام نشده است. هدف: دسترسی جدا برای همکاران بدون مصرف صف Main Keeper.'; en = 'Install preview: the list below is what this install will do once you approve it. Nothing has been changed so far. Purpose: give coworkers separate access without using the Main Keeper queue.' }
    'guided.keep'     = @{ fa = '  بدون تغییر  Main Keeper و CPA همچنان اجرا می‌شوند و افزونه‌ای جایگزین نمی‌شود.'; en = '  Stays as is  Main Keeper and CPA keep running; no plugin is replaced.' }
    'guided.create'   = @{ fa = '  ساخته می‌شود  سرویس جدید {0}؛ پوشهٔ برنامهٔ جدید همکار {1} (جدا از پوشهٔ کیپر اصلی بالا)؛ تنظیمات محافظت‌شده و پوشهٔ داده {2}.'; en = '  Will create  new service {0}; new coworker app folder {1} (separate from the Main Keeper folder above); protected settings and data folder {2}.' }
    'guided.grant'    = @{ fa = '  دسترسی می‌دهد  فقط خواندن (Read) روی پوشهٔ دیتابیس Main برای سرویس Coworker و تغییر (Modify) روی پوشه‌های خودش.'; en = '  Will grant  the coworker service Read on the Main database folder and Modify on its own folders.' }
    'guided.open'     = @{ fa = '  باز می‌شود  پورت TCP {0} فقط روی پروفایل‌های Domain و Private و فقط برای محدودهٔ شبکه‌ای که در مرحلهٔ بعد تأیید می‌کنید؛ HTTP بدون رمزنگاری است.'; en = '  Will open  TCP port {0} on the Domain and Private profiles only, limited to the network scope you approve in the next step; HTTP is unencrypted.' }
    'guided.not'      = @{ fa = '  انجام نمی‌شود  دانلود از اینترنت، توقف یا شروع CPA، و قانون فایروال با محدودهٔ Any.'; en = '  Will not do  download from the internet, stop or start CPA, or add any Any-scope firewall rule.' }
    'guided.nothingYet' = @{ fa = 'این پیش‌نمایش است. تا تأیید نهایی با تایپ کلمه، هیچ تغییری انجام نمی‌شود.'; en = 'This is a preview only. Nothing changes until the final typed confirmation.' }
    'guided.continue'  = @{ fa = 'ادامه و بررسی نصب؟'; en = 'Continue to review the install?' }
    'guided.retained'  = @{ fa = 'داده‌های باقی‌مانده در پوشهٔ داده: {0}. نصب این داده‌ها را می‌پذیرد و تنظیمات (env و فایل‌های محافظت‌شده) را از نو می‌سازد.'; en = 'Retained data in the data folder: {0}. The install adopts this data and regenerates settings (env and protected files).' }
    'guided.retainedQ' = @{ fa = 'داده‌های باقی‌مانده را بپذیرم و تنظیمات را بازسازی کنم؟'; en = 'Adopt the retained data and regenerate settings?' }
    'guided.envSummary' = @{ fa = 'تنظیمات keeper اصلی: {0} کلید وراثتی، {1} کلید جایگزین می‌شود. مقدارها هرگز نمایش داده نمی‌شوند.'; en = 'Incumbent env: {0} inherited key(s), {1} replaced. Values are never shown.' }
    'guided.risk'      = @{ fa = '  ریسک  کلید وراثتی {0,-34} {1}'; en = '  RISK    inherited {0,-34} {1}' }
    'guided.mainRefused' = @{ fa = 'رد شد: {0}'; en = 'Refused: {0}' }
    'loc.labelIncumbent' = @{ fa = 'پوشهٔ کیپر اصلی'; en = 'Main Keeper folder (incumbent)' }
    'loc.labelMainDb'  = @{ fa = 'پایگاه داده اصلی (app.db)'; en = 'Main database (app.db)' }
    'loc.labelAppRoot' = @{ fa = 'پوشهٔ برنامهٔ همکار'; en = 'Coworker app folder' }
    'loc.appRootPrompt' = @{ fa = 'مسیر پوشهٔ برنامهٔ همکار (بهتر است نامش cpa-usage-keeper-coworker و در پوشه‌ای باشد که فقط مدیران تغییر می‌دهند، مانند Program Files)'; en = 'Coworker app folder (recommended: named cpa-usage-keeper-coworker, in a folder only administrators can change, such as Program Files)' }
    'loc.fixAppRoot'  = @{ fa = 'برای رفع: مسیر کامل محلی را وارد کنید که فایل نباشد، با پوشهٔ کیپر اصلی، WORK_DIR آن، پوشهٔ پایگاه داده اصلی یا C:\ProgramData\CPAUsageKeeperCoworker هم‌پوشانی نداشته باشد، فایل‌های نصب‌کننده (برنامه، WinSW، اسکریپت‌ها یا app.db) را که بازنویسی می‌شوند در خود نداشته باشد و روی درایوی باشد که در دسترس است.'; en = 'To fix: enter a full local path that is not a file; does not overlap the Main Keeper folder, its WORK_DIR, the Main database folder or C:\ProgramData\CPAUsageKeeperCoworker; does not already hold installer files (the program, WinSW, scripts or app.db) that would be overwritten; and is on a drive that is available.' }
    'loc.reason.appOverlapsIncumbent' = @{ fa = 'پوشهٔ برنامهٔ همکار با پوشهٔ کیپر اصلی یا WORK_DIR آن هم‌پوشانی دارد.'; en = 'The coworker app folder overlaps the Main Keeper folder or its WORK_DIR.' }
    'loc.reason.appOverlapsProtected' = @{ fa = 'پوشهٔ برنامهٔ همکار با پوشهٔ وضعیت محافظت‌شده هم‌پوشانی دارد.'; en = 'The coworker app folder overlaps the protected state folder.' }
    'loc.reason.appNotFolder' = @{ fa = 'مسیر پوشهٔ برنامهٔ همکار وجود دارد ولی پوشه نیست.'; en = 'The coworker app folder path exists and is not a folder.' }
    'loc.labelConfigRoot' = @{ fa = 'پوشهٔ داده‌های همکار'; en = 'Coworker data folder' }
    'loc.none'         = @{ fa = '(هیچ)'; en = '(none)' }
    'loc.sourceRecord' = @{ fa = 'ثبت‌شده'; en = 'saved record' }
    'loc.sourceDefault' = @{ fa = 'پیش‌فرض'; en = 'default' }
    'loc.sourceEntered' = @{ fa = 'واردشده'; en = 'entered' }
    'loc.heading'      = @{ fa = 'پوشه‌هایی که برای این نصب انتخاب شد:'; en = 'Folders chosen for this install:' }
    'loc.summary'      = @{ fa = '{0}) {1}: {2} ({3})'; en = '{0}) {1}: {2} ({3})' }
    'loc.confirmNote'  = @{ fa = 'هر پوشه را بررسی کنید. پوشه‌های «پیش‌فرض» یا «ثبت‌شده» پرسیده نشدند؛ اکنون می‌توانید هر کدام را تغییر دهید.'; en = 'Check each folder. Folders marked default or saved record were not asked about; change any of them now.' }
    'loc.confirmPrompt' = @{ fa = 'برای استفاده از این پوشه‌ها «yes»، برای تغییر یک پوشه شمارهٔ آن (1 تا {0}) و برای لغو «c» را تایپ کنید'; en = "Type 'yes' to use these folders, a number from 1 to {0} to change that folder, or 'c' to cancel" }
    'loc.confirmInvalid' = @{ fa = 'فقط «yes»، شمارهٔ یک پوشه از 1 تا {0}، یا «c» برای لغو پذیرفته می‌شود.'; en = "Type exactly 'yes', a folder number from 1 to {0}, or 'c' to cancel." }
    'loc.defaultInvalid' = @{ fa = '{0}: نمی‌توان {1} را استفاده کرد. دلیل: {2}'; en = '{0}: cannot use {1}. Reason: {2}' }
    'loc.incumbentPrompt' = @{ fa = 'مسیر پوشهٔ کیپر اصلی (پوشه‌ای که .env دارد)'; en = 'Incumbent keeper folder (the folder that holds .env)' }
    'loc.mainDbPrompt' = @{ fa = 'مسیر کامل app.db کیپر اصلی (داخل WORK_DIR)'; en = 'Full path of the incumbent app.db (inside WORK_DIR)' }
    'loc.configRootPrompt' = @{ fa = 'مسیر پوشهٔ داده‌های همکار (بهتر است مستقیماً داخل پوشهٔ کاربر شما باشد و نامش .cpa-usage-keeper-coworker باشد)'; en = 'Coworker data folder (recommended: .cpa-usage-keeper-coworker directly inside your user profile)' }
    'loc.refused'      = @{ fa = 'رد شد: {0}'; en = 'Refused: {0}' }
    'loc.gaveUp'       = @{ fa = '{0}: مسیر معتبری وارد نشد. مسیرهای بررسی‌شده: {1}. {2}'; en = '{0}: no valid path was entered. Paths checked: {1}. {2}' }
    'loc.fixIncumbent' = @{ fa = 'برای رفع: پوشه‌ای را انتخاب کنید که .env کیپر اصلی را دارد، روی همین ماشین است و بیرون از پوشه‌های همکار قرار دارد.'; en = 'To fix: choose the folder that holds the incumbent .env, on this machine, outside the coworker folders.' }
    'loc.fixMainDb'    = @{ fa = 'برای رفع: مسیر کامل app.db کیپر اصلی را وارد کنید: فایل موجود، نه پایگاه داده خود همکار و نه داخل پوشه‌های همکار.'; en = "To fix: enter the full path of the Main Keeper app.db: an existing file, not the coworker's own database and not inside the coworker folders." }
    'loc.fixConfigRoot' = @{ fa = 'برای رفع: مسیر کامل محلی را وارد کنید که فایل نباشد، با پوشهٔ برنامهٔ همکار، پوشهٔ کیپر اصلی، WORK_DIR آن، پوشهٔ پایگاه داده اصلی یا پوشهٔ وضعیت محافظت‌شده هم‌پوشانی نداشته باشد، app.db ای را که همکار نساخته در خود نداشته باشد و روی درایوی باشد که در دسترس است.'; en = 'To fix: enter a full local path that is not a file; does not overlap the coworker app folder, the Main Keeper folder, its WORK_DIR, the Main database folder or the protected state folder; does not already hold an app.db the coworker did not create; and is on a drive that is available.' }
    'loc.reason.pathEmpty' = @{ fa = '{0} خالی است. مسیر کامل وارد کنید.'; en = '{0} is empty. Enter a full path.' }
    'loc.reason.pathDevicePrefix' = @{ fa = '{0} نباید پیشوند دستگاه (\\?\ یا \\.\) داشته باشد.'; en = '{0} must not use a device prefix (\\?\ or \\.\).' }
    'loc.reason.pathUnc' = @{ fa = '{0} نباید مسیر UNC (\\server\share) باشد؛ از مسیر محلی درایو استفاده کنید.'; en = '{0} must not be a UNC path (\\server\share); use a local drive path.' }
    'loc.reason.pathShortName' = @{ fa = '{0} نباید بخش نام کوتاه 8.3 (مانند PROGRA~1) داشته باشد؛ نام کامل مسیر را وارد کنید.'; en = '{0} must not contain an 8.3 short-name segment (for example PROGRA~1); use the long path.' }
    'loc.reason.pathNotFullyQualified' = @{ fa = '{0} باید مسیر کامل با حرف درایو یا پیشوند UNC باشد.'; en = '{0} must be a fully qualified path with a drive letter or UNC prefix.' }
    'loc.reason.pathNotAbsolute' = @{ fa = '{0} باید مسیر مطلق باشد.'; en = '{0} must be an absolute path.' }
    'loc.reason.reparsePoint' = @{ fa = 'بخش {0} از این مسیر پیوند نمادین یا junction است. از {1} از طریق تغییرمسیر استفاده نمی‌شود.'; en = 'Path component {0} is a symbolic link or junction. Refusing to use {1} through a redirect.' }
    'loc.reason.incumbentNotFound' = @{ fa = 'پوشهٔ برنامهٔ کیپر اصلی در {0} پیدا نشد.'; en = 'Incumbent app folder not found at {0}.' }
    'loc.reason.incumbentNoEnv' = @{ fa = 'پوشهٔ برنامهٔ کیپر اصلی {0} فایل .env ندارد.'; en = 'Incumbent app folder {0} has no .env file.' }
    'loc.reason.incumbentOverlapsAppRoot' = @{ fa = 'پوشهٔ برنامهٔ کیپر اصلی با پوشهٔ برنامهٔ همکار هم‌پوشانی دارد.'; en = 'Incumbent app folder overlaps the coworker app folder.' }
    'loc.reason.incumbentOverlapsConfigRoot' = @{ fa = 'پوشهٔ برنامهٔ کیپر اصلی با پوشهٔ داده‌های همکار هم‌پوشانی دارد.'; en = 'Incumbent app folder overlaps the coworker data folder.' }
    'loc.reason.incumbentOverlapsProtected' = @{ fa = 'پوشهٔ برنامهٔ کیپر اصلی با پوشهٔ وضعیت محافظت‌شده هم‌پوشانی دارد.'; en = 'Incumbent app folder overlaps the protected state folder.' }
    'loc.reason.mainSameAsOwn' = @{ fa = 'مسیر پایگاه داده اصلی به خود پایگاه داده همکار اشاره می‌کند. app.db کیپر اصلی را انتخاب کنید.'; en = 'The Main database path points at the coworker database itself. Choose the incumbent keeper app.db.' }
    'loc.reason.mainNotFound' = @{ fa = 'پایگاه داده اصلی در {0} پیدا نشد.'; en = 'Main database not found at {0}.' }
    'loc.reason.mainInsideOwn' = @{ fa = 'پایگاه داده اصلی نباید داخل پوشه‌های خود همکار باشد.'; en = 'The Main database must not be inside the coworker''s own folders.' }
    'loc.reason.configRootNotFolder' = @{ fa = 'مسیر پوشهٔ داده‌های همکار وجود دارد اما پوشه نیست.'; en = 'The coworker data folder path exists and is not a folder.' }
    'loc.reason.configOverlapsAppRoot' = @{ fa = 'پوشهٔ داده‌های همکار با پوشهٔ برنامهٔ همکار هم‌پوشانی دارد.'; en = 'The coworker data folder overlaps the coworker app folder.' }
    'loc.reason.configOverlapsIncumbentApp' = @{ fa = 'پوشهٔ داده‌های همکار با پوشهٔ برنامهٔ کیپر اصلی هم‌پوشانی دارد.'; en = 'The coworker data folder overlaps the incumbent app folder.' }
    'loc.reason.configOverlapsWorkDir' = @{ fa = 'پوشهٔ داده‌های همکار با WORK_DIR کیپر اصلی هم‌پوشانی دارد.'; en = 'The coworker data folder overlaps the incumbent WORK_DIR.' }
    'loc.reason.configOverlapsProtected' = @{ fa = 'پوشهٔ داده‌های همکار با پوشهٔ وضعیت محافظت‌شده هم‌پوشانی دارد.'; en = 'The coworker data folder overlaps the protected state folder.' }
    'loc.warn.appRootName' = @{ fa = 'نام پوشهٔ برنامهٔ همکار {0} نیست. فقط همکار از این پوشه استفاده کند: حذف برنامه، فایل‌های همکار و زیرپوشهٔ versions آن را پاک می‌کند.'; en = 'The coworker app folder is not named {0}. Use a folder only the coworker uses: uninstall deletes the coworker files and its versions subfolder there.' }
    'loc.warn.appRootAcl' = @{ fa = 'پوشهٔ {0} به {1} اجازهٔ نوشتن، حذف یا تغییر دسترسی می‌دهد. آن‌ها می‌توانند برنامهٔ سرویس همکار و اسکریپت‌هایش را جایگزین کنند، به دسترسی سرویس (کلید مدیریت CPA و خواندن پایگاه داده اصلی) برسند و اگر مدیری بعداً اسکریپتی از این پوشه اجرا کند، حقوق مدیر بگیرند.'; en = 'The folder {0} lets {1} write, delete or change permissions. They could replace the coworker service program and its scripts, gaining the coworker service''s access (CPA management key, read access to the Main database) and, if an administrator later runs a script from this folder, administrator rights.' }
    'loc.warn.appRootNotEmpty' = @{ fa = 'پوشهٔ {0} از قبل فایل‌های دیگری دارد؛ همکار کنار آن‌ها نصب می‌شود.'; en = 'The folder {0} already holds other files; the coworker installs beside them.' }
    'loc.warn.configRootName' = @{ fa = 'نام پوشهٔ داده‌ها {0} نیست. حذف با purge آن را پاک نمی‌کند؛ در صورت نیاز خودتان پاکش کنید.'; en = 'The data folder is not named {0}. Remove with purge will refuse to delete it; delete it yourself if needed.' }
    'loc.warn.configRootNotProfile' = @{ fa = 'پوشهٔ داده‌ها مستقیماً داخل پروفایل کاربر ویندوز نیست. سرویس همکار دسترسی Modify به آن می‌گیرد؛ دسترسی سایر کاربران محلی به پایگاه داده، لاگ‌ها و پشتیبان‌های همکار به مجوزهای این پوشه بستگی دارد.'; en = 'The data folder is not directly inside a Windows user profile. The coworker service gets Modify on it; other local users'' access to the coworker database, logs and backups depends on that folder''s permissions.' }
    'loc.warn.configRootVolumeRoot' = @{ fa = 'پوشهٔ داده‌ها خود ریشهٔ درایو است؛ سرویس همکار دسترسی Modify به کل درایو می‌گیرد.'; en = 'The data folder is a drive root; the coworker service gets Modify on the whole drive.' }
    'loc.warn.workDirUnknown' = @{ fa = 'WORK_DIR در .env کیپر اصلی تنظیم نشده یا مسیر کامل محلی نیست، پس پایگاه داده اصلی خودکار پیدا نمی‌شود؛ مسیر کامل آن را وارد کنید.'; en = 'WORK_DIR in the Main Keeper .env is not set or not a full local path, so the Main database cannot be found automatically; enter its full path.' }
    'loc.warn.mainNotSqlite' = @{ fa = 'فایل پایگاه داده اصلی با هدر SQLite شروع نمی‌شود؛ همکار نمی‌تواند از آن همگام‌سازی کند.'; en = 'The Main database file does not start with the SQLite header; the coworker will not be able to sync from it.' }
    'loc.warn.mainOutsideWorkDir' = @{ fa = 'پایگاه داده اصلی بیرون از WORK_DIR کیپر اصلی است؛ همکار ممکن است از نسخه‌ای بخواند که کیپر اصلی استفاده نمی‌کند.'; en = 'The Main database is outside the Main Keeper WORK_DIR; the coworker may read a copy the Main Keeper does not use.' }
    'loc.warn.mainProtectedFolder' = @{ fa = 'پایگاه داده اصلی مستقیماً داخل یک پوشهٔ مشترک ویندوز است (ریشهٔ درایو، پروفایل کاربر، Windows، Program Files یا ProgramData)؛ سرویس همکار دسترسی خواندن به همهٔ فایل‌های مستقیم آن پوشه می‌گیرد.'; en = 'The Main database is directly in a shared Windows folder (drive root, user profile, Windows, Program Files or ProgramData); the coworker service gets read access to every file directly in it.' }
    'loc.warn.reparsePoint' = @{ fa = '{0} یک پیوند نمادین یا junction است؛ فایل‌های همکار به مقصد آن می‌روند.'; en = '{0} is a symbolic link or junction; the coworker files go to its target.' }
    'loc.warn.reparsePointRead' = @{ fa = '{0} یک پیوند نمادین یا junction است؛ همکار از مقصد آن می‌خواند.'; en = '{0} is a symbolic link or junction; the coworker reads its target.' }
    'loc.warn.pluginFolderMissing' = @{ fa = 'پوشهٔ {0} وجود ندارد و ساخته خواهد شد. CPA فقط DLL را از plugins.dir خود بارگذاری می‌کند.'; en = 'Folder {0} does not exist; it will be created. CPA loads the DLL only from its plugins.dir.' }
    'loc.warn.pluginVersionedFile' = @{ fa = 'CPA همچنان فایل نسخه‌دار {0} را در {1} به‌جای credit-manager.dll بارگذاری می‌کند؛ این جایگزینی تغییری در آنچه CPA بارگذاری می‌کند نمی‌دهد.'; en = 'CPA will keep loading the versioned file {0} in {1} over credit-manager.dll — this swap will not change what CPA loads.' }
    'loc.warn.pluginShadowed' = @{ fa = 'CPA همچنان {0} را پیش از {1} بارگذاری می‌کند؛ این جایگزینی تغییری در آنچه CPA بارگذاری می‌کند نمی‌دهد.'; en = 'CPA will keep loading {0} before {1} — this swap will not change what CPA loads.' }
    'loc.warn.freeSpace' = @{ fa = 'فضای آزاد {0} بایت کمتر از {1} بایتی است که برای کپی‌های پایگاه داده اصلی لازم است (همگام‌سازی و نسخهٔ پشتیبان نصب)؛ همگام‌سازی تا آزاد شدن فضا صبر می‌کند.'; en = 'Free space {0} bytes is below the {1} bytes needed for Main database copies (sync staging and the install backup); sync will wait until space is freed.' }
    'loc.warn.freeSpaceUnknown' = @{ fa = 'فضای آزاد پوشه اندازه‌گیری نشد.'; en = 'Free space could not be measured.' }
    'loc.warn.inspectFailed' = @{ fa = 'بررسی {0} ممکن نشد: {1}'; en = 'Could not inspect {0}: {1}' }
    'loc.thing.appFolder'         = @{ fa = 'پوشهٔ برنامهٔ همکار'; en = 'the app folder' }
    'loc.thing.dataFolder'        = @{ fa = 'پوشهٔ داده‌های همکار'; en = 'the data folder' }
    'loc.thing.incumbentFolder'   = @{ fa = 'پوشهٔ کیپر اصلی'; en = 'the incumbent folder' }
    'loc.thing.mainDatabase'      = @{ fa = 'پایگاه داده اصلی'; en = 'the Main database' }
    'loc.thing.profileList'       = @{ fa = 'فهرست ProfileList ویندوز'; en = 'the Windows ProfileList' }
    'loc.thing.appOwnerAcl'       = @{ fa = 'مالک و ACL پوشهٔ برنامهٔ همکار'; en = 'the app folder owner and ACL' }
    'loc.thing.appContents'       = @{ fa = 'محتوای پوشهٔ برنامهٔ همکار'; en = 'the app folder contents' }
    'loc.thing.appLinks'          = @{ fa = 'پیوندهای پوشهٔ برنامهٔ همکار'; en = 'the app folder links' }
    'loc.thing.dataProfile'       = @{ fa = 'پروفایل کاربری پوشهٔ داده‌های همکار'; en = 'the data folder profile' }
    'loc.thing.dataLinks'         = @{ fa = 'پیوندهای پوشهٔ داده‌های همکار'; en = 'the data folder links' }
    'loc.thing.mainLocation'      = @{ fa = 'مکان پایگاه داده اصلی'; en = 'the Main database location' }
    'loc.thing.mainHeader'        = @{ fa = 'سرآیند پایگاه داده اصلی'; en = 'the Main database header' }
    'loc.thing.mainFolder'        = @{ fa = 'پوشهٔ پایگاه داده اصلی'; en = 'the Main database folder' }
    'loc.thing.mainLinks'         = @{ fa = 'پیوندهای پایگاه داده اصلی'; en = 'the Main database links' }
    'loc.thing.incumbentLinks'    = @{ fa = 'پیوندهای پوشهٔ کیپر اصلی'; en = 'the incumbent folder links' }
    'loc.warning' = @{ fa = '  هشدار: {0}'; en = '  WARNING: {0}' }
    'loc.reason.appRootForeignFile' = @{ fa = 'پوشهٔ {0} از قبل {1} را دارد که این نصب‌کننده نساخته است؛ نصب آن را بازنویسی و حذف آن را پاک می‌کند. پوشهٔ خالی انتخاب کنید یا آن مورد را جابه‌جا کنید.'; en = 'The folder {0} already holds {1}, which this installer did not create; installing would overwrite it and uninstall would delete it. Choose an empty folder or move that item.' }
    'loc.reason.configRootForeignDb' = @{ fa = 'پوشهٔ {0} از قبل {1} را دارد که این نصب‌کننده نساخته است؛ کیپر آن را اتخاذ و مهاجرت می‌دهد. پوشهٔ خالی انتخاب کنید یا آن فایل را جابه‌جا کنید.'; en = 'The folder {0} already holds {1}, which this installer did not create; the keeper would adopt and migrate it. Choose an empty folder or move that file.' }
    'loc.reason.driveMissing' = @{ fa = 'درایو {0} در دسترس نیست.'; en = 'Drive {0} is not available.' }
    'loc.reason.appOverlapsMainFolder' = @{ fa = 'پوشهٔ برنامهٔ همکار با پوشهٔ پایگاه داده اصلی هم‌پوشانی دارد.'; en = 'The coworker app folder overlaps the Main database folder.' }
    'loc.reason.configOverlapsMainFolder' = @{ fa = 'پوشهٔ داده‌های همکار با پوشهٔ پایگاه داده اصلی هم‌پوشانی دارد.'; en = 'The coworker data folder overlaps the Main database folder.' }
    'loc.reasonLabel.incumbent' = @{ fa = 'پوشهٔ برنامهٔ کیپر اصلی'; en = 'Incumbent app folder' }
    'loc.reasonLabel.workDir' = @{ fa = 'WORK_DIR کیپر اصلی'; en = 'Incumbent WORK_DIR' }
    'loc.reasonLabel.mainDb' = @{ fa = 'مسیر پایگاه داده اصلی'; en = 'Main database path' }
    'loc.reasonLabel.configRoot' = @{ fa = 'پوشهٔ داده‌های همکار'; en = 'Coworker data folder' }
    'guided.readText'  = @{ fa = 'Read به کل پوشه {0} داده می‌شود و همهٔ فایل‌های مستقیم آن را برای سرویس Coworker نمایان می‌کند: {1}'; en = 'Read is granted on the whole folder {0}; every direct file in it becomes visible to the coworker service: {1}' }
    'guided.noFiles'   = @{ fa = '(فایل مستقیمی وجود ندارد)'; en = '(no direct files)' }
    'guided.readQ'     = @{ fa = 'Read را روی همهٔ فایل‌های بالا تأیید می‌کنید؟'; en = 'Approve Read on all direct files listed above?' }
    'guided.readChanged' = @{ fa = 'فهرست یا ACL پوشهٔ دیتابیس Main بعد از نمایش و تأیید تغییر کرده است. هیچ تغییری داده نشد. نصب را دوباره برای بررسی وضعیت فعلی اجرا کنید.'; en = 'The Main database folder listing or ACL changed after it was shown and approved. Nothing was changed. Run the guided install again to review the current state.' }
    'guided.inheritQ'  = @{ fa = 'تنظیمات وراثتی، از جمله ریسک‌های بالا، را تأیید می‌کنید؟'; en = 'Approve inherited settings, including any listed RISK lines?' }
    'guided.scopePrompt' = @{ fa = 'منابع IPv4 مجاز، جداشده با کاما: میزبان، CIDR یا بازهٔ a-b داخل فضای خصوصی (10.0.0.0/8، 172.16.0.0/12، 192.168.0.0/16)، یا private برای همهٔ آدرس‌های خصوصی'; en = 'Allowed IPv4 sources, comma-separated: hosts, CIDRs or a-b ranges inside private space (10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16), or private for all private addresses' }
    'guided.scopeOk'   = @{ fa = 'محدودهٔ {0}: {1} بازه، {2} آدرس، همه داخل فضای آدرس خصوصی.'; en = 'Scope {0}: {1} range(s), {2} address(es), all inside private address space.' }
    'guided.scopeNone' = @{ fa = 'محدودهٔ قابل‌قبولی وارد نشد.'; en = 'No acceptable network scope was entered.' }
    'guided.scopeQ'    = @{ fa = 'TCP {0} روی پروفایل‌های Domain و Private با محدودهٔ {1} و HTTP بدون رمزنگاری را تأیید می‌کنید؟'; en = 'Approve TCP {0} on the Domain and Private profiles, scope {1}, unencrypted HTTP?' }
    'guided.exposureWarn' = @{ fa = 'هشدار: قوانین فایروال دیگر تغییر داده نشدند. {0}'; en = 'Warning: other firewall rules were not changed. {0}' }
    'guided.windowQ' = @{ fa = 'آیا الان زمان مناسبی برای نصب است؟ CPA و Main Keeper در حال اجرا می‌مانند و لازم نیست آن‌ها را متوقف کنید.'; en = 'Is now a good time to install? CPA and Main Keeper keep running; you do not need to stop them.' }
    'guided.backup' = @{ fa = '  کپی می‌شود  پایگاه داده اصلی (حدود {0} مگابایت) پیش از هر تغییر دیگر در {1} ذخیره می‌شود و Main Keeper همچنان اجرا می‌ماند. این نسخه سابقهٔ مصرف شما را دارد، فقط Administrators و SYSTEM می‌توانند آن را بخوانند، و نصب یا حذف آن را پاک نمی‌کند.'; en = '  Will copy  the Main database (about {0} MB) into {1} before any other change; Main Keeper keeps running. The copy holds your usage history, only Administrators and SYSTEM can read it, and neither install nor removal deletes it.' }
    'backup.started' = @{ fa = 'در حال کپی و بررسی پایگاه داده اصلی. برای پایگاه بزرگ ممکن است چند دقیقه طول بکشد.'; en = 'Copying and checking the Main database. This can take several minutes for a large database.' }
    'backup.saved' = @{ fa = 'نسخهٔ پشتیبان پایگاه داده اصلی ذخیره و بررسی شد: {0} ({1} مگابایت). تا وقتی خودتان پاکش نکنید می‌ماند.'; en = 'Main database backup saved and checked: {0} ({1} MB). It is kept until you delete it.' }
    'backup.failed' = @{ fa = 'پشتیبان‌گیری از پایگاه داده اصلی ناموفق بود: {0}'; en = 'Main database backup failed: {0}' }
    'backup.empty' = @{ fa = 'پشتیبان‌گیری از پایگاه داده اصلی ناموفق بود: فایل نسخه {0} وجود ندارد یا خالی است.'; en = 'Main database backup failed: the copy file {0} is missing or empty.' }
    'backup.noSpace' = @{ fa = 'وجود {1} مگابایت فضای خالی در درایو {0} برای کپی پایگاه داده اصلی تأیید نشد. هیچ نسخه‌ای ساخته نشد.'; en = 'Could not confirm {1} MB of free space on the drive of {0} for the Main database copy. No copy was made.' }
    'secret.keyNote'   = @{ fa = 'کلید مدیریت CPA یک‌بار و پنهان پرسیده می‌شود و فقط به‌عنوان Bearer استفاده می‌شود.'; en = 'The CPA management key is requested once, hidden, and sent only as a bearer header.' }
    'secret.keyPrompt' = @{ fa = 'کلید مدیریت CPA (پنهان)'; en = 'CPA management key (hidden)' }
    'secret.loginPrompt' = @{ fa = 'رمز ورود مدیر Coworker (پنهان)'; en = 'Coworker admin login password (hidden)' }
    'secret.loginConfirm' = @{ fa = 'تکرار رمز ورود مدیر (پنهان)'; en = 'Repeat the login password (hidden)' }
    'secret.loginInvalid' = @{ fa = 'رمز ورود خالی است یا مقدار نمونهٔ عمومی است. هیچ تغییری داده نشد.'; en = 'The login password is blank or the public example value. Nothing was changed.' }
    'pricing.modelPrompt' = @{ fa = 'نام مدل از فهرست قیمت Credit Manager [low]'; en = 'Pricing model name from your Credit Manager list [low]' }
    'pricing.modelInvalid' = @{ fa = 'نام مدل نویسه‌های غیرمجاز دارد.'; en = 'Pricing model name contains unsupported characters.' }
    'pricing.pass'     = @{ fa = '  تأیید  pricing/effective ({0})'; en = '  PASS  pricing/effective ({0})' }
    'pricing.fail'     = @{ fa = '  خطا  pricing/effective - {0}'; en = '  FAIL  pricing/effective - {0}' }
    'pricing.warn'     = @{ fa = '  هشدار  {0}'; en = '  WARN  {0}' }
    'pricing.blocked'  = @{ fa = 'بررسی قیمت ناموفق بود. هیچ تغییری داده نشد.'; en = 'Pricing check failed. Nothing was changed.' }
    'review.heading'   = @{ fa = 'اثرانگشت بررسی: {0}'; en = 'Review fingerprint: {0}' }
    'review.summary'   = @{ fa = 'بسته {0}، محدوده {1} ({2} بازه، {3} آدرس)، مدل {4}.'; en = 'Package {0}, scope {1} ({2} range(s), {3} address(es)), model {4}.' }
    'review.db'        = @{ fa = 'app.db اصلی: {0}؛ پس از INSTALL ابتدا در این مسیر کپی می‌شود: {1}.'; en = 'Main database {0}; after INSTALL it is first copied to {1}.' }
    'review.installQ'  = @{ fa = 'برای تغییر این سیستم INSTALL را تایپ کنید، یا برای لغو «c»'; en = "Type INSTALL to change this host now, or 'c' to cancel" }
    'review.installBad' = @{ fa = 'تأیید نهایی «INSTALL» نبود.'; en = "Final confirmation was not 'INSTALL'." }
    'drift.values'     = @{ fa = 'میزبان یا مقدارهای تأییدشده بعد از بررسی تغییر کرده‌اند. هیچ تغییری داده نشد. نصب را دوباره برای بررسی وضعیت فعلی اجرا کنید.'; en = 'The host or the approved values changed after review. Nothing was changed. Run the guided install again to review the current state.' }
    'install.refused'  = @{ fa = 'نصب رد شد: {0} هیچ تغییری داده نشد.'; en = 'Install refused: {0} Nothing was changed.' }
    'install.stoppedPre' = @{ fa = 'نصب پیش از هر تغییری متوقف شد: {0}'; en = 'Install stopped before any change: {0}' }
    'install.failed'   = @{ fa = 'اسکریپت نصب متوقف شد: {0}. اسکریپت نصب بازگردانی خودش را اجرا کرده است. وضعیت را ببینید؛ تلاش خودکار انجام نمی‌شود.'; en = 'Install script stopped: {0}. The install script ran its own unwind. Check status; nothing is retried automatically.' }
    'install.failedAfter' = @{ fa = 'بعد از شروع تغییر عملیات متوقف شد: {0}. وضعیت را ببینید؛ بازیابی تا روشن شدن وضعیت دستی است.'; en = 'Stopped after the change started: {0}. Check status; recovery is manual until the state is reconciled.' }
    'install.completed' = @{ fa = 'نصب کامل شد و بررسی‌های خودکار گذشتند. تأییدهای خارجی هنوز در انتظار هستند.'; en = 'Install completed and automated checks passed. External acceptance checks remain pending.' }
    'install.verifyPending' = @{ fa = 'نصب انجام شد اما تأیید کامل نشد. خطای FAIL را برطرف کنید و verify را اجرا کنید؛ keeper آماده اعلام نمی‌شود.'; en = 'Installed, but verification did not pass. Fix the FAIL line and run verify; the keeper is not declared ready.' }
    'verify.untrusted' = @{ fa = 'فایل‌های نصب‌شده یا هویت سرویس با بستهٔ تأییدشده برابر نیست؛ هیچ فایل نصب‌شده‌ای اجرا نشد. دلیل: {0}'; en = 'Installed files or service identity do not match the verified package; no installed file was executed. Reason: {0}' }
    'verify.trustOk'   = @{ fa = '  تأیید  هویت نصب‌شده: {0}'; en = '  PASS  installed identity: {0}' }
    'verify.ready'     = @{ fa = '  تأیید  پاسخ readiness دریافت شد'; en = '  PASS  readiness endpoint answered' }
    'verify.notReady'  = @{ fa = '  خطا  readiness - {0}'; en = '  FAIL  readiness - {0}' }
    'verify.gatePass'  = @{ fa = '  تأیید  بررسی‌های deployment ({0} خط)'; en = '  PASS  deployment gates ({0} line(s) of output summarized)' }
    'verify.gateFail'  = @{ fa = '  خطا  بررسی‌های deployment - {0}'; en = '  FAIL  deployment gates - {0}' }
    'verify.exposurePass' = @{ fa = '  تأیید  قانون فایروال کارمند فقط در محدودهٔ {0} است'; en = '  PASS  coworker firewall rule limited to scope {0}' }
    'verify.exposureFail' = @{ fa = '  خطا  قانون فایروال کارمند وجود ندارد یا گسترده‌تر از محدودهٔ تأییدشده است'; en = '  FAIL  coworker firewall rule is missing or wider than the approved scope' }
    'verify.automatedOk' = @{ fa = 'بررسی‌های خودکار گذشتند.'; en = 'Automated checks passed.' }
    'verify.automatedNo' = @{ fa = 'برخی بررسی‌های خودکار نگذشتند. خطوط FAIL را ببینید؛ keeper آماده اعلام نمی‌شود.'; en = 'Automated checks did not all pass. Read the FAIL lines; the keeper is not declared ready.' }
    'pending.header'   = @{ fa = 'در انتظار: این ابزار این موارد را تأیید نمی‌کند:'; en = 'PENDING: this tool does not verify these external checks:' }
    'pending.items'    = @{ fa = 'دسترسی از میزبان دیگر درون شبکه؛ رد شدن از بیرون شبکه؛ جداسازی حساب در دو مرورگر؛ بازبینی پنهان‌سازی اطلاعات؛ ابطال اعتبار؛ همگام‌سازی واقعی و شواهد هزینه'; en = 'inside-network reachability from another host; outside-network refusal; two-browser account isolation; secret redaction review; credential revocation; actual sync and cost evidence' }
    'adopt.summary'    = @{ fa = 'قانون فایروال موجود فقط {0} را برای پروفایل Private (یا Domain و Private) باز می‌کند: {1} بازه، {2} آدرس. با تأیید، همین محدوده ثبت می‌شود؛ هیچ قانون فایروالی تغییر نمی‌کند.'; en = 'The existing owned firewall rule allows {0} on the Private profile (or Domain and Private): {1} range(s), {2} address(es). Adopting records this scope as approved; no firewall rule changes.' }
    'adopt.question'   = @{ fa = 'این محدوده ثبت شود؟'; en = 'Adopt this scope?' }
    'adopt.done'       = @{ fa = 'محدودهٔ {0} ثبت شد.'; en = 'Adopted network scope {0}.' }
    'adopt.changed'    = @{ fa = 'قانون یا محدودهٔ موجود بعد از بررسی تغییر کرد. هیچ تغییری داده نشد.'; en = 'The rule or scope changed after review. Nothing was changed.' }
    'adopt.reason'     = @{ fa = 'پذیرش ممکن نیست: {0}'; en = 'Adoption is not possible: {0}' }
    'adopt.noRule'     = @{ fa = 'قانون فایروال مالک این نصب وجود ندارد.'; en = 'The owned firewall rule does not exist.' }
    'adopt.notOwned'   = @{ fa = 'قانون هم‌نام مالک این نصب نیست (Allow، Inbound، TCP، پورت دقیق و پروفایل Private یا Domain و Private لازم است).'; en = 'The same-name rule is not owned by this install (needs exact Allow, Inbound, TCP, port and the Private or Domain and Private profile).' }
    'adopt.notCovered' = @{ fa = 'سیاست مؤثر فایروال این محدوده را برای پورت تأیید نمی‌کند (ممکن است Block یا قاعدهٔ دیگری در کار باشد).'; en = 'Effective firewall policy does not cover this scope on the port (a Block or other rule may apply).' }
    'guided.fingerprintNote' = @{ fa = 'اثرانگشت شامل وضعیت SCM، ACL پوشه‌ها و داده‌های باقی‌مانده است.'; en = 'The fingerprint covers SCM state, folder ACLs and retained data.' }
    'session.stopped'  = @{ fa = 'جلسه بسته شد.'; en = 'Session closed.' }
    'session.attemptsEnded' = @{ fa = 'پس از ۳ تلاش شمارهٔ معتبری وارد نشد. جلسه بسته شد.'; en = 'No valid number after 3 attempts. The session is closed.' }
    'session.lockHeld' = @{ fa = 'قفل عملیات هنوز نگه داشته شده است. جلسه متوقف می‌شود و عملیات دیگری اجرا نمی‌شود.'; en = 'An operation lock is still held. The session stops and runs no other operation.' }
    'op.failed'        = @{ fa = 'عملیات با خطا متوقف شد: {0}. بازگشت به منو.'; en = 'The operation stopped with an error: {0}. Back to the menu.' }
    'menu.remove'      = @{ fa = 'حذف Coworker Keeper (با تأیید جداگانه)'; en = 'Remove Coworker Keeper (separate confirmations)' }
    'menu.upgrade'     = @{ fa = 'ارتقای Coworker Keeper'; en = 'Upgrade Coworker Keeper' }
    'menu.rollback'    = @{ fa = 'بازگردانی به نسخهٔ قبلی'; en = 'Roll back to a previous release' }
    'menu.recover'     = @{ fa = 'بازیابی عملیات ناتمام (طبق دفترچهٔ عملیات)'; en = 'Recover an interrupted operation (journal-directed)' }
    'maint.noTestedPair' = @{ fa = 'هیچ جفت نسخهٔ آزمون‌شده‌ای ثبت نشده است؛ این عملیات خودکار انجام نمی‌شود.'; en = 'No tested release pair is recorded; this operation is not performed automatically.' }
    'maint.refused'    = @{ fa = 'رد شد: {0} هیچ تغییری داده نشد.'; en = 'Refused: {0} Nothing was changed.' }
    'maint.failed'     = @{ fa = 'بعد از شروع تغییر متوقف شد: {0}. وضعیت و دفترچه را ببینید؛ تلاش خودکار انجام نمی‌شود.'; en = 'Stopped after the change started: {0}. Check status and the journal; nothing is retried automatically.' }
    'maint.changed'    = @{ fa = 'وضعیت یا مقدارهای تأییدشده پس از بررسی تغییر کرده‌اند. هیچ تغییری داده نشد.'; en = 'The state or approved values changed after review. Nothing was changed.' }
    'maint.fingerprint' = @{ fa = 'اثرانگشت: {0}'; en = 'Fingerprint: {0}' }
    'maint.interrupted' = @{ fa = 'یک عملیات ناتمام وجود دارد؛ ابتدا بازیابی را اجرا کنید.'; en = 'An interrupted operation exists; run recovery first.' }
    'maint.alreadyCurrent' = @{ fa = 'این نصب با بستهٔ جاری برابر است؛ ارتقا لازم نیست.'; en = 'The install already matches this package; no upgrade is needed.' }
    'maint.untestedPair' = @{ fa = 'این جفت نسخه آزمون‌شده نیست؛ هیچ تغییری داده نمی‌شود.'; en = 'This release pair has not passed the tests; nothing will be changed.' }
    'maint.notNewer'   = @{ fa = 'نسخهٔ مقصد باید از نسخهٔ نصب‌شده جدیدتر باشد؛ ارتقای هم‌نسخه یا کاهش نسخه انجام نمی‌شود.'; en = 'The target must be newer than the installed release; same-version or downgrade is not performed.' }
    'maint.sourceNotInstalled' = @{ fa = 'فایل‌های نصب‌شده با ZIP منبع تأییدشده برابر نیستند: {0}'; en = 'Installed files do not match the approved source ZIP: {0}' }
    'maint.stopped'    = @{ fa = 'سرویس متوقف است؛ ابتدا آن را از مدیر سرویس عادی شروع کنید.'; en = 'The service is stopped; start it through the normal service manager first.' }
    'maint.zipPrompt'  = @{ fa = 'مسیر کامل ZIP منبع تأییدشده'; en = 'Full path to the approved source ZIP' }
    'maint.checksumPrompt' = @{ fa = 'مسیر کامل فهرست checksum تأییدشده'; en = 'Full path to the trusted checksum list' }
    'maint.sourceTagPrompt' = @{ fa = 'نسخهٔ منبع از میان [{0}]'; en = 'Source release, one of [{0}]' }
    'maint.sourceTagInvalid' = @{ fa = 'نسخهٔ منبع در فهرست جفت‌های آزمون‌شده نیست.'; en = 'The source release is not in the tested pair list.' }
    'maint.sourceNoKeeper' = @{ fa = 'فایل cpa-usage-keeper.exe در ZIP منبع پیدا نشد.'; en = 'cpa-usage-keeper.exe is missing from the source ZIP.' }
    'maint.tagUnsupported' = @{ fa = 'برچسب نسخهٔ {0} پشتیبانی نمی‌شود؛ فقط vMAJOR.MINOR.PATCH یا vMAJOR.MINOR.PATCH-coworker-betaNN مجاز است.'; en = 'Release tag {0} is not supported; only vMAJOR.MINOR.PATCH or vMAJOR.MINOR.PATCH-coworker-betaNN is allowed.' }
    'maint.channelUnsafe' = @{ fa = 'گام از نسخهٔ پایدار به نسخهٔ بتا مجاز نیست.'; en = 'A step from a stable release to a beta release is refused.' }
    'maint.notOlder' = @{ fa = 'نسخهٔ بازگردانده‌شده باید از نسخهٔ جاری قدیمی‌تر باشد.'; en = 'The restored release must be older than the current release.' }
    'maint.pricingBlocked' = @{ fa = 'بررسی قیمت‌گذاری مدل انتخابی ناموفق بود؛ ارتقا پیش از توقف سرویس متوقف شد.'; en = 'The pricing check for the selected model failed; the upgrade stopped before the service was stopped.' }
    'maint.pricingChanged' = @{ fa = 'نتیجهٔ بررسی قیمت‌گذاری پیش از تغییر عوض شد؛ هیچ تغییری انجام نشد.'; en = 'The pricing result changed before the change; no change was made.' }
    'maint.inventoryIncomplete' = @{ fa = 'فهرست بستهٔ منبع کامل نیست؛ فایل {0} در آن نیست.'; en = 'The source inventory is incomplete; {0} is not listed.' }
    'maint.inventoryMismatch' = @{ fa = 'فایل‌های نصب‌شده با بستهٔ تأییدشده برابر نیستند: {0}'; en = 'Installed files do not match the verified package: {0}' }
    'maint.recoveryNoProvenance' = @{ fa = 'نقطهٔ بازیابی پوشهٔ scripts-backup ندارد؛ بازگردانی رد شد.'; en = 'The recovery point has no scripts-backup folder; restore is refused.' }
    'maint.recoveryTampered' = @{ fa = 'فایل‌های نقطهٔ بازیابی با ZIP منبع برابر نیستند: {0}'; en = 'Recovery point files do not match the source ZIP: {0}' }
    'maint.untestedKeepData' = @{ fa = 'این جفت برای نگه‌داشتن داده آزمون نشده و نقطهٔ بازیابی نسخهٔ پایگاه داده ندارد؛ بازگردانی انجام نمی‌شود.'; en = 'This pair is not tested for keep-data and the recovery point has no database snapshot; the reversal is blocked.' }
    'maint.held'       = @{ fa = 'سرویس متوقف و غیرفعال نگه داشته شد و شروع نشد.'; en = 'The service is held stopped and disabled; it was not started.' }
    'maint.holdFailed' = @{ fa = 'نگه‌داشتن سرویس تأیید نشد: {0}. سرویس را دستی متوقف و غیرفعال کنید.'; en = 'Holding the service could not be verified: {0}. Stop and disable the service by hand.' }
    'maint.downtimeQ'  = @{ fa = 'سرویس Coworker هنگام ارتقا متوقف می‌شود. این وقفه را می‌پذیرید؟'; en = 'The Coworker service stops during the upgrade. Accept this downtime?' }
    'maint.reversalQ'  = @{ fa = 'اگر بررسی‌های بعد از ارتقا نگذرد، نسخهٔ منبع از نقطهٔ بازیابی برگردانده می‌شود؛ با بازیابی پایگاه داده، تغییرات بعد از آن نقطه از دست می‌رود. این بازگردانی را می‌پذیرید؟'; en = 'If post-upgrade checks fail, the source release is restored from its recovery point; restoring the database loses changes made after that snapshot. Accept this reversal?' }
    'maint.upgradeQ'   = @{ fa = 'برای ارتقا «UPGRADE» را تایپ کنید، یا «c» برای لغو'; en = "Type 'UPGRADE' to upgrade, or 'c' to cancel" }
    'maint.upgradeDone' = @{ fa = 'ارتقا انجام شد و بررسی‌های خودکار گذشتند. تأییدهای خارجی هنوز در انتظار هستند.'; en = 'Upgrade completed and automated checks passed. External acceptance checks remain pending.' }
    'maint.upgradeVerifyFailed' = @{ fa = 'ارتقا نصب شد اما بررسی‌ها نگذشتند؛ بازگردانی تأییدشده آغاز می‌شود.'; en = 'The upgrade is installed but checks did not pass; the approved reversal starts now.' }
    'maint.reversed'   = @{ fa = 'نسخهٔ منبع بازگردانده شد و بررسی‌هایش گذشت؛ ارتقا برگشت داده شد.'; en = 'The source release was restored and its checks passed; the upgrade was reversed.' }
    'maint.reversalFailed' = @{ fa = 'بازگردانی کامل نشد یا بررسی‌هایش نگذشت. وضعیت را ببینید؛ تلاش خودکار دیگری انجام نمی‌شود.'; en = 'Reversal did not complete or its checks failed. Check status; nothing is retried automatically.' }
    'maint.noDatabaseSnapshot' = @{ fa = 'نقطهٔ بازیابی نسخهٔ پایگاه داده ندارد؛ بازگردانی پایگاه داده انجام نمی‌شود. از KEEP استفاده کنید.'; en = 'The recovery point holds no database snapshot, so the database cannot be restored. Use KEEP.' }
    'maint.noRecoveryPoint' = @{ fa = 'نقطهٔ بازیابی‌ای که با این نسخه و هش کیپر برابر باشد پیدا نشد.'; en = 'No recovery point matches this release and keeper hash.' }
    'maint.startModeUnknown' = @{ fa = 'نوع شروع سرویس قابل خواندن نیست؛ بازگردانی انجام نمی‌شود.'; en = 'The service start mode cannot be read; restore is not performed.' }
    'maint.dataChoiceQ' = @{ fa = 'برای نگه‌داشتن داده‌های فعلی «KEEP»، برای بازگردانی نسخهٔ پایگاه داده «RESTORE» را تایپ کنید'; en = "Type 'KEEP' to keep current data, or 'RESTORE' to restore the database snapshot" }
    'maint.dataChoiceInvalid' = @{ fa = 'فقط «KEEP» یا «RESTORE» معتبر است.'; en = "Only 'KEEP' or 'RESTORE' is valid." }
    'maint.dataLossQ'  = @{ fa = 'این جفت فقط با بازگردانی نسخهٔ پایگاه داده آزمون شده است؛ تغییرات بعد از نسخه از دست می‌رود. می‌پذیرید؟'; en = 'This pair is tested only with a database snapshot restore; changes after the snapshot are lost. Accept?' }
    'maint.rollbackDowntimeQ' = @{ fa = 'سرویس Coworker در بازگردانی متوقف و دوباره شروع می‌شود. می‌پذیرید؟'; en = 'The Coworker service stops and restarts during rollback. Accept?' }
    'maint.rollbackQ'  = @{ fa = 'برای بازگردانی «ROLLBACK» را تایپ کنید، یا «c» برای لغو'; en = "Type 'ROLLBACK' to roll back, or 'c' to cancel" }
    'maint.rollbackDone' = @{ fa = 'بازگردانی انجام شد و بررسی‌های نسخهٔ بازگردانده گذشتند. تأییدهای خارجی هنوز در انتظار هستند.'; en = 'Rollback completed and checks for the restored release passed. External acceptance checks remain pending.' }
    'maint.rollbackVerifyFailed' = @{ fa = 'بازگردانی انجام شد اما بررسی‌ها نگذشتند. keeper آماده اعلام نمی‌شود.'; en = 'Rollback ran but checks did not pass. The keeper is not declared ready.' }
    'maint.noJournal'  = @{ fa = 'دفترچهٔ عملیات ناتمامی پیدا نشد.'; en = 'No interrupted operation journal was found.' }
    'maint.journalNoPoint' = @{ fa = 'دفترچه مرحله‌ای را ثبت کرده که فایل‌ها را از نقطهٔ بازیابی برمی‌گرداند، اما نقطه‌ای ثبت نکرده است. هیچ تغییری داده نشد.'; en = 'The journal records a stage that restores from a recovery point but names none. Nothing was changed.' }
    'maint.pointNotJournal' = @{ fa = 'نقطهٔ بازیابی‌ای که دفترچه مشخص کرده ناقص است یا بیرون از پوشهٔ versions قرار دارد. نقطهٔ جایگزین استفاده نمی‌شود و هیچ تغییری داده نشد.'; en = 'The recovery point named by the journal is missing, incomplete or outside the versions folder. No substitute is used. Nothing was changed.' }
    'maint.reversalJournal' = @{ fa = 'بعد از بررسی ناموفق ارتقا هنوز دفترچه‌ای باقی است؛ بازگردانی شروع نمی‌شود و سرویس متوقف و غیرفعال نگه داشته می‌شود.'; en = 'A journal is still present after the failed upgrade check, so the reversal is not started. The service is held stopped and disabled.' }
    'maint.recoverPoint' = @{ fa = 'نقطهٔ بازیابی: نسخهٔ {0}، کیپر {1}. این نقطه پیش از این تأیید با ZIP منبع تأییدشده مقایسه شده است.'; en = 'Recovery point: version {0}, keeper {1}. It was compared with the approved source ZIP before this confirmation.' }
    'maint.recoverNotProven' = @{ fa = 'فایل‌های نصب‌شده نه با بستهٔ جاری و نه با ZIP منبع تأییدشده برابر هستند: {0}'; en = 'Installed files match neither this package nor the approved source ZIP: {0}' }
    'maint.recoverJournal' = @{ fa = 'دفترچه: عملیات {0}، وضعیت {1}، اثبات هویت: {2}. بازیابی فقط طبق همین دفترچه انجام می‌شود.'; en = 'Journal: operation {0}, status {1}, identity proof: {2}. Recovery follows this journal only.' }
    'maint.proofSame'  = @{ fa = 'همان نسخهٔ بستهٔ جاری'; en = 'same release as this package' }
    'maint.proofSource' = @{ fa = 'ZIP منبع تأییدشده'; en = 'approved source ZIP' }
    'maint.recoverQ'   = @{ fa = 'برای بازیابی «RECOVER» را تایپ کنید، یا «c» برای لغو'; en = "Type 'RECOVER' to recover, or 'c' to cancel" }
    'recover.pending'  = @{ fa = 'بازیابی آفلاین از دفترچه انجام شد. بررسی زنده هنوز در انتظار است: سرویس را با مدیر عادی شروع کنید، سپس verify را اجرا کنید.'; en = 'Recovered offline from the journal. Live verification is pending: start the service through its normal manager, then run verify.' }
    'remove.journalPending' = @{ fa = 'یک عملیات ناتمام وجود دارد؛ پیش از حذف آن را مشخص کنید.'; en = 'An interrupted operation exists; resolve it before removal.' }
    'remove.summary'   = @{ fa = 'حذف سرویس {0}، قانون فایروال مالک این نصب، پوشهٔ برنامه و نسخه‌های بازیابی. Main Keeper و CPA دست‌نخورده می‌مانند.'; en = 'Removes service {0}, the firewall rule this install owns, the app folder and its recovery versions. Main Keeper and CPA are left running.' }
    'remove.keepsData' = @{ fa = 'تنظیمات و داده‌های کاری در پوشهٔ داده نگه داشته می‌شوند.'; en = 'Settings and work data in the data folder are kept.' }
    'remove.purgeWarn' = @{ fa = 'حذف دائمی تنظیمات و داده‌ها برگشت‌پذیر نیست.'; en = 'Purging settings and work data permanently cannot be undone.' }
    'remove.purgePrompt' = @{ fa = 'برای حذف دائمی تنظیمات و داده‌ها «PURGE» را تایپ کنید؛ هر چیز دیگر یعنی نگه‌داشتن داده‌ها.'; en = "Type 'PURGE' to also delete settings and work data permanently; anything else keeps them." }
    'remove.removeQ'   = @{ fa = 'برای حذف این نصب «REMOVE» را تایپ کنید، یا «c» برای لغو'; en = "Type 'REMOVE' to remove this install, or 'c' to cancel" }
    'remove.changed'   = @{ fa = 'وضعیت یا مقدارهای تأییدشده بعد از بررسی تغییر کرده‌اند. هیچ تغییری داده نشد.'; en = 'The state or approved values changed after review. Nothing was changed.' }
    'remove.refused'   = @{ fa = 'حذف رد شد: {0} هیچ تغییری داده نشد.'; en = 'Removal refused: {0} Nothing was changed.' }
    'remove.failed'    = @{ fa = 'حذف بعد از شروع تغییر متوقف شد: {0}. وضعیت را ببینید؛ تلاش خودکار انجام نمی‌شود.'; en = 'Removal stopped after the change started: {0}. Check status; nothing is retried automatically.' }
    'remove.locationUnsafe' = @{ fa = 'بستهٔ تأییدشده داخل پوشهٔ برنامه یا داده است؛ حذف فقط از بیرون این پوشه‌ها اجرا می‌شود.'; en = 'The verified package sits inside the app or data folder; removal runs only from outside them.' }
    'remove.scriptMissing' = @{ fa = 'اسکریپت حذف در بستهٔ تأییدشده پیدا نشد: {0}'; en = 'Removal script is missing from the verified package: {0}' }
    'remove.fingerprint' = @{ fa = 'اثرانگشت حذف: {0}'; en = 'Removal fingerprint: {0}' }
    'remove.checkService' = @{ fa = 'سرویس Coworker حذف شده است'; en = 'Coworker service is removed' }
    'remove.checkApp'  = @{ fa = 'پوشهٔ برنامه و فایل keeper حذف شده‌اند'; en = 'app folder and keeper executable are removed' }
    'remove.checkListener' = @{ fa = 'شنونده‌ای روی پورت {0} باقی نمانده است'; en = 'no listener remains on port {0}' }
    'remove.checkPurged' = @{ fa = 'پوشهٔ داده پاک شده است'; en = 'data folder is purged' }
    'remove.checkKept' = @{ fa = 'پوشهٔ داده نگه داشته شده است'; en = 'data folder is kept' }
    'remove.checkPass' = @{ fa = '  تأیید  {0}'; en = '  PASS  {0}' }
    'remove.checkFail' = @{ fa = '  خطا  {0}'; en = '  FAIL  {0}' }
    'remove.pending'   = @{ fa = 'در انتظار: این ابزار بارگذاری افزونهٔ Credit Manager، کلاینت‌های بیرونی و ورود دستی را بررسی نمی‌کند.'; en = 'PENDING: this tool does not verify Credit Manager plugin loading, external clients or a manual sign-in.' }
    'remove.purgeMismatch' = @{ fa = 'حذف ناتمام با حالت PurgeRequested={0} شروع شده و نمی‌توان حالت آن را تغییر داد. هیچ تغییری انجام نشد.'; en = 'The removal in progress started with PurgeRequested={0}; its purge mode cannot change. Nothing was changed.' }
    'remove.unprovenResume' =@{ fa = 'حذف ناتمام فقط وقتی ادامه می‌یابد که رسید و سرویس مالکیت همین نصب را ثابت کنند.'; en = 'An interrupted removal resumes only when its receipt and service prove ownership of this installation.' }
    'remove.checkOutcome' = @{ fa = 'حذف نتیجهٔ کامل گزارش کرد'; en = 'Removal reported a complete outcome' }
    'remove.checkAcl'  = @{ fa = 'هیچ دسترسی ACL حل‌نشده‌ای باقی نمانده'; en = 'No unresolved ACL grants remain' }
    'remove.checkMain' = @{ fa = 'سلامت Main Keeper: {0}'; en = 'Main Keeper health: {0}' }
    'remove.noOutcome' = @{ fa = 'مرحلهٔ حذف نتیجهٔ ساختاری برنگرداند؛ حذف تأیید نشده است.'; en = 'The uninstall step returned no structured outcome; removal is not verified.' }
    'remove.reportAcl' = @{ fa = 'دسترسی‌های ACL حل‌نشده: {0} ({1}). در دفترچه نگه داشته شده‌اند و برای بررسی دستی گزارش می‌شوند.'; en = 'ACL grants unresolved: {0} ({1}). They stay in the ledger for manual review.' }
    'remove.reportAclNone' = @{ fa = 'دسترسی‌های ACL: همهٔ دسترسی‌های ثبت‌شده برگشت خوردند یا از قبل نبودند.'; en = 'ACL grants: every recorded grant was reverted or was already gone.' }
    'remove.reportCredentials' = @{ fa = 'اعتبارنامه‌ها: {0} ({1})'; en = 'Credentials: {0} ({1})' }
    'remove.reportPlugin' = @{ fa = 'فایل‌های افزونهٔ Credit Manager در پوشهٔ برنامه: {0}'; en = 'Credit Manager plugin files left in the app root: {0}' }
    'remove.reportVersions' = @{ fa = 'آرشیوهای بازیابی (پوشهٔ versions): {0}'; en = 'Recovery archives (versions folder): {0}' }
    'remove.reportAppRoot' = @{ fa = 'پوشهٔ برنامه: {0}؛ موارد باقی‌مانده: {1}. نبودن فایل اجرایی به معنای حذف شدن پوشه نیست.'; en = 'App root: {0}; remaining entries: {1}. An absent keeper executable does not mean the folder is gone.' }
    'remove.reportConfig' = @{ fa = 'پوشهٔ تنظیمات و داده: {0}'; en = 'Settings and data folder: {0}' }
    'remove.done'      = @{ fa = 'حذف کامل شد و بررسی‌های خودکار گذشتند.'; en = 'Removal completed and automated checks passed.' }
    'remove.notDone'   = @{ fa = 'حذف کامل نشد: خطوط FAIL را ببینید و وضعیت را بررسی کنید.'; en = 'Removal is incomplete: read the FAIL lines and check status.' }
    'prompt.typedInvalid' = @{ fa = 'فقط «{0}» تأیید است؛ برای لغو «c» را وارد کنید.'; en = "Type exactly '{0}' to approve, or 'c' to cancel." }
    'plugin.menu.title' = @{ fa = 'نگه‌داری افزونهٔ Credit Manager: یک عملیات را انتخاب کنید'; en = 'Credit Manager plugin maintenance: choose one operation' }
    'plugin.sub.update'  = @{ fa = 'نصب یا به‌روزرسانی افزونه با برچسب نسخه (آماده‌سازی، توقف دستی CPA، جایگزینی، شروع دستی CPA)'; en = 'Install or update the plugin to a release tag (stage, manual CPA stop, swap, manual CPA start)' }
    'plugin.sub.restore' = @{ fa = 'بازگردانی نسخهٔ پشتیبان ثبت‌شده در دفتر'; en = 'Restore a backup recorded in the ledger' }
    'plugin.sub.resolve' = @{ fa = 'رفع تلاش ناتمام جایگزینی'; en = 'Resolve an interrupted swap attempt' }
    'plugin.sub.back'    = @{ fa = 'بازگشت به منوی اصلی'; en = 'Back to the main menu' }
    'plugin.label.why'     = @{ fa = 'چرا لازم است'; en = 'Why' }
    'plugin.label.what'    = @{ fa = 'چه تغییر می‌کند'; en = 'What changes' }
    'plugin.label.stay'    = @{ fa = 'چه تغییر نمی‌کند'; en = 'What does not change' }
    'plugin.label.check'   = @{ fa = 'موفقیت چگونه بررسی می‌شود'; en = 'How success is checked' }
    'plugin.label.recover' = @{ fa = 'بازیابی'; en = 'Recovery' }
    'plugin.downtime.stay'  = @{ fa = 'تنظیمات CPA، کلید مدیریت، داده‌های Coworker و افزونه‌های دیگر دست‌نخورده می‌مانند؛ فقط همین فایل DLL عوض می‌شود.'; en = 'CPA settings, the management key, Coworker data and other plugins stay untouched; only this DLL file changes.' }
    'plugin.downtime.check' = @{ fa = 'پس از شروع دستی CPA، سلامت و pricing/effective بررسی می‌شود. Coworker فقط در صورت گذشتن بررسی‌ها و اگر نگه داشته شده بود، دوباره شروع می‌شود.'; en = 'After CPA is started by hand, health and pricing/effective are checked. Coworker resumes only if the checks pass and it was held.' }
    'plugin.update.why'     = @{ fa = 'CPA باید برچسب درخواستی Credit Manager را بارگذاری کند.'; en = 'CPA must load the requested Credit Manager release.' }
    'plugin.update.what'    = @{ fa = 'DLL فعال با فایل تأییدشدهٔ آن برچسب جایگزین می‌شود؛ نسخهٔ قبلی در پوشهٔ .backup می‌ماند و در دفتر ثبت می‌شود.'; en = 'The live DLL is replaced by the verified file of that tag; the previous DLL stays in .backup and is recorded in the ledger.' }
    'plugin.update.recover' = @{ fa = 'نسخهٔ قبلی را می‌توان با گزینهٔ بازگردانی از دفتر برگرداند؛ فقط نسخه‌های ثبت‌شده در دفتر پذیرفته می‌شوند.'; en = 'The previous copy can be restored with the ledger restore option; only backups recorded in the ledger are accepted.' }
    'plugin.create.why'     = @{ fa = 'فایل DLL افزونه هنوز در مسیر فعال CPA وجود ندارد.'; en = 'The plugin DLL does not exist at the active path yet.' }
    'plugin.create.what'    = @{ fa = 'یک credit-manager.dll جدید در مسیر تعیین‌شده نوشته می‌شود؛ هیچ فایل موجودی جایگزین نمی‌شود.'; en = 'A new credit-manager.dll is written at the named path; no existing file is replaced.' }
    'plugin.create.recover' = @{ fa = 'اگر بررسی‌ها نگذرد، فایل جدید دست‌نخورده می‌ماند؛ حذف فایل فقط با اقدام دستی اپراتور انجام می‌شود.'; en = 'If the checks fail, the new file is left as it is; removing it is a manual operator action.' }
    'plugin.restore.why'     = @{ fa = 'یک نسخهٔ قبلی DLL باید برگردانده شود.'; en = 'A previous DLL copy must be restored.' }
    'plugin.restore.what'    = @{ fa = 'DLL فعال با نسخهٔ پشتیبان انتخاب‌شده جایگزین می‌شود؛ فقط نسخه‌ای پذیرفته می‌شود که بایت‌های آن با هش ثبت‌شده در دفتر برابر باشد.'; en = 'The live DLL is replaced by the chosen backup, accepted only when its bytes match the hash recorded in the ledger.' }
    'plugin.restore.recover' = @{ fa = 'DLL فعلی در این عملیات کپی نمی‌شود؛ نسخه‌های ثبت‌شده در دفتر در .backup باقی می‌مانند.'; en = 'The current DLL is not copied by this restore; ledger-recorded backups remain in .backup.' }
    'plugin.resolve.why'     = @{ fa = 'تلاش جایگزینی که کامل نشده، رکورد را با DLL زنده ناهماهنگ می‌کند.'; en = 'An interrupted swap attempt leaves the record out of step with the live DLL.' }
    'plugin.resolve.what'    = @{ fa = 'اگر DLL زنده با نسخهٔ هدف برابر باشد، رکورد جایگزینی نوشته می‌شود؛ اگر با نسخهٔ قبلی برابر باشد، فقط تلاش پاک می‌شود. DLL هرگز تغییر نمی‌کند.'; en = 'If the live DLL matches the attempted candidate, the swap record is written; if it matches the original, only the attempt is cleared. The DLL is never changed.' }
    'plugin.resolve.recover' = @{ fa = 'اگر DLL زنده با هیچ‌کدام برابر نباشد، هیچ فایلی تغییر نمی‌کند و تلاش برای بررسی دستی نگه داشته می‌شود.'; en = 'If the live DLL matches neither, no file changes and the attempt is kept for manual review.' }
    'plugin.keyPurpose'     = @{ fa = 'کلید مدیریت یک بار پرسیده می‌شود: برای پرسیدن مسیر DLL از CPA و برای بررسی قیمت‌گذاری.'; en = 'The management key is asked once: to ask CPA where the DLL is, and for the pricing check.' }
    'plugin.resolving'      = @{ fa = 'در حال یافتن credit-manager.dll که CPA بارگذاری می‌کند...'; en = 'Finding the credit-manager.dll that CPA loads...' }
    'plugin.targetLine'     = @{ fa = '  DLL هدف: {0} ({1})'; en = '  Target DLL: {0} ({1})' }
    'plugin.source.cpaVerified' = @{ fa = 'گزارش CPA، هش بارگذاری‌شده تأیید شد'; en = 'reported by CPA, loaded hash matches' }
    'plugin.source.cpa'         = @{ fa = 'گزارش CPA'; en = 'reported by CPA' }
    'plugin.source.config'      = @{ fa = 'استخراج از سرویس، فرایند یا config.yaml'; en = 'derived from the CPA service, process or config.yaml' }
    'plugin.source.operator'    = @{ fa = 'ورودی دستی فقط برای همین اجرا؛ ذخیره نمی‌شود'; en = 'entered for this run only; not saved' }
    'plugin.loadedMismatch'     = @{ fa = 'هشدار: هش فایل روی دیسک با هش DLL بارگذاری‌شدهٔ CPA برابر نیست؛ احتمالاً CPA هنوز نسخهٔ قبلی را در حافظه دارد.'; en = 'Warning: the file on disk differs from the DLL CPA reports as loaded; CPA probably still runs the previous build.' }
    'plugin.cpaUnreachable'     = @{ fa = 'پاسخ CPA دریافت نشد ({0}); مسیر از پیکربندی یافته می‌شود.'; en = 'CPA did not answer ({0}); falling back to the CPA configuration.' }
    'plugin.notFound'           = @{ fa = 'credit-manager.dll در هیچ پوشهٔ افزونهٔ CPA پیدا نشد.'; en = 'No credit-manager.dll was found in any CPA plugin folder.' }
    'plugin.ambiguous'          = @{ fa = 'چند مسیر ممکن پیدا شد:'; en = 'Several possible locations were found:' }
    'plugin.pathPrompt'         = @{ fa = 'مسیر کامل credit-manager.dll (فقط برای همین اجرا، ذخیره نمی‌شود) یا شمارهٔ فهرست'; en = 'Full path of credit-manager.dll (for this run only, not saved), or a number from the list' }
    'plugin.keyRejected'        = @{ fa = 'CPA کلید مدیریت را نپذیرفت. هیچ تغییری داده نشد؛ کلید را بررسی و دوباره اجرا کنید.'; en = 'CPA rejected the management key. Nothing was changed; check the key and run again.' }
    'plugin.deriveFailed'       = @{ fa = 'خواندن پیکربندی CPA ممکن نشد: {0}'; en = 'Could not read the CPA configuration: {0}' }
    'plugin.legacyDeclarationKept' = @{ fa = 'پاک‌کردن فایل قدیمی مسیر DLL ممکن نشد ({0}); تغییر DLL انجام شده است.'; en = 'The old saved DLL path file could not be removed ({0}); the DLL change itself was applied.' }
    'plugin.tagInvalid'         = @{ fa = 'برچسب نسخه نامعتبر است: {0}'; en = 'Invalid release tag: {0}' }
    'plugin.legacyDeclarationRemoved' = @{ fa = 'فایل قدیمی اعلام مسیر DLL پاک شد؛ مسیر اکنون در هر اجرا یافته می‌شود.'; en = 'The old saved-DLL-path file was removed; the path is now resolved on every run.' }
    'plugin.tagPrompt'      = @{ fa = 'برچسب نسخهٔ Credit Manager (مثلاً v1.10.2)'; en = 'Credit Manager release tag (for example v1.10.2)' }
    'plugin.coworkerUntrusted' = @{ fa = 'Coworker نصب‌شده با بستهٔ تأییدشده برابر نیست و نمی‌توان آن را امن نگه داشت. هیچ تغییری داده نشد.'; en = 'The installed Coworker does not match the verified package, so it cannot be held safely. Nothing was changed.' }
    'plugin.candidateLine'  = @{ fa = '  نسخهٔ آماده‌شده (sha256): {0}'; en = '  Staged candidate (sha256): {0}' }
    'plugin.liveLine'       = @{ fa = '  DLL فعال (sha256): {0}'; en = '  Live DLL (sha256): {0}' }
    'plugin.noChange'       = @{ fa = 'DLL فعال از نظر بایت‌ها با نسخهٔ درخواستی برابر است. هیچ پشتیبانی گرفته، متوقف، نگه‌داشته یا نوشته نشد.'; en = 'The live DLL is byte-identical to the requested build. Nothing was backed up, stopped, held or written.' }
    'plugin.updateQ'        = @{ fa = 'برای ادامه «UPDATE» را تایپ کنید، یا «c» برای لغو'; en = "Type 'UPDATE' to continue, or 'c' to cancel" }
    'plugin.restoreQ'       = @{ fa = 'برای بازگردانی «RESTORE» را تایپ کنید، یا «c» برای لغو'; en = "Type 'RESTORE' to restore, or 'c' to cancel" }
    'plugin.resolveQ'       = @{ fa = 'برای رفع تلاش «RESOLVE» را تایپ کنید، یا «c» برای لغو'; en = "Type 'RESOLVE' to resolve, or 'c' to cancel" }
    'plugin.restoreNone'    = @{ fa = 'هیچ نسخهٔ پشتیبان ثبت‌شده‌ای در دفتر نیست؛ بازگردانی انجام نمی‌شود.'; en = 'The ledger records no backups; nothing is restored.' }
    'plugin.restoreList'    = @{ fa = 'نسخه‌های ثبت‌شده در دفتر:'; en = 'Backups recorded in the ledger:' }
    'plugin.restorePrompt'  = @{ fa = 'نام دقیق نسخهٔ پشتیبان را از فهرست وارد کنید'; en = 'Enter the exact backup name from the list' }
    'plugin.backupTampered' = @{ fa = 'فایل نسخهٔ پشتیبان با هش ثبت‌شده در دفتر برابر نیست؛ بازگردانی انجام نمی‌شود.'; en = 'The backup file does not match its hash recorded in the ledger; nothing is restored.' }
    'plugin.restoreNotLedger' = @{ fa = 'این نام در دفتر ثبت نشده است؛ بازگردانی انجام نمی‌شود.'; en = 'This name is not recorded in the ledger; nothing is restored.' }
    'plugin.holdNote'       = @{ fa = 'Coworker تأییدشده و در حال اجراست؛ برای مدت تغییر متوقف و شروع خودکارش غیرفعال می‌شود و فقط پس از بررسی موفق دوباره شروع می‌شود.'; en = 'The verified running Coworker is stopped and its start type disabled for this change. It starts again only after a passing check.' }
    'plugin.holdNone'       = @{ fa = 'Coworker در حال اجرا نیست یا نصب نشده است؛ نیازی به نگه‌داشتن نیست.'; en = 'Coworker is not running or not installed; no hold is needed.' }
    'plugin.stopPrompt'     = @{ fa = 'CPA را کامل و دستی متوقف کنید. این ابزار CPA را هرگز متوقف یا شروع نمی‌کند.'; en = 'Stop CPA completely by hand. This tool never stops or starts CPA.' }
    'plugin.stoppedQ'       = @{ fa = 'پس از توقف کامل CPA «STOPPED» را تایپ کنید، یا «c» برای لغو'; en = "Type 'STOPPED' after CPA is fully stopped, or 'c' to cancel" }
    'plugin.startPrompt'    = @{ fa = 'CPA را دستی شروع کنید.'; en = 'Start CPA by hand.' }
    'plugin.startedQ'       = @{ fa = 'پس از اجرای CPA «STARTED» را تایپ کنید؛ «c» یعنی بررسی انجام نمی‌شود و Coworker نگه داشته می‌ماند'; en = "Type 'STARTED' once CPA is running; 'c' skips the check and leaves Coworker held" }
    'plugin.holdFailed'     = @{ fa = 'نگه‌داشتن Coworker تأیید نشد. DLL تغییر نکرد. وضعیت سرویس Coworker را بررسی کنید.'; en = 'Holding Coworker could not be verified. The DLL was not changed. Check the Coworker service state.' }
    'plugin.done'           = @{ fa = 'تغییر انجام شد. پشتیبان: {0}'; en = 'Change applied. Backup: {0}' }
    'plugin.failedAfter'    = @{ fa = 'بعد از شروع تغییر متوقف شد: {0}. وضعیت و رکورد جایگزینی را بررسی کنید؛ اگر Coworker نگه داشته شده، همچنان متوقف است.'; en = 'Stopped after the change started: {0}. Check status and the swap record; if Coworker was held it stays held.' }
    'plugin.heldUnverified' = @{ fa = 'تغییر انجام شده اما بررسی پس از شروع CPA انجام نشد؛ اگر Coworker نگه داشته شده، همچنان نگه داشته است.'; en = 'The change is in place but CPA was not verified after start; Coworker stays held if it was held.' }
    'plugin.heldPricing'    = @{ fa = 'بررسی pricing/effective ناموفق بود؛ Coworker شروع نمی‌شود. CPA را اصلاح و بررسی را دوباره اجرا کنید.'; en = 'The pricing/effective check failed; Coworker is not started. Fix CPA and run the check again.' }
    'plugin.reheld'         = @{ fa = 'Coworker دوباره متوقف و نوع شروعش غیرفعال و تأیید شد؛ هیچ شروعی انجام نمی‌شود.'; en = 'Coworker was re-held: stopped and start type disabled, verified. It is not started.' }
    'plugin.reholdFailed'   = @{ fa = 'نگه‌داشتن دوبارهٔ Coworker تأیید نشد. سرویس را دستی متوقف و غیرفعال کنید. نوع شروع پیش از تغییر: {0}'; en = 'Re-holding Coworker could not be verified. Stop and disable the service by hand. Start type before the change: {0}' }
    'plugin.resumed'        = @{ fa = 'Coworker پس از گذشتن بررسی‌ها دوباره شروع شد.'; en = 'Coworker started again after the checks passed.' }
    'plugin.resumeFailed'   = @{ fa = 'شروع دوبارهٔ Coworker پس از بررسی موفق ناتمام ماند: {0}'; en = 'Starting Coworker again after the passing check did not complete: {0}' }
    'plugin.sub.recover-hold'   = @{ fa = 'ادامهٔ Coworker نگه‌داشته‌شده پس از وقفه (بازیابی نگه‌داشت)'; en = 'Resume a held Coworker after an interruption (hold recovery)' }
    'plugin.recover-hold.why'   = @{ fa = 'Coworker هنوز نگه داشته شده و یک عملیات افزونه آن را باز گذاشته است.'; en = 'Coworker is still held by an open plugin operation.' }
    'plugin.recover-hold.what'  = @{ fa = 'پیش از هر تغییر، بسته، سرویس، مسیر و فایل DLL زنده دوباره بررسی می‌شوند. اگر نگه‌داشت کامل نشده، با تایپ HOLD کامل می‌شود. سپس CPA دستی شروع می‌شود، قیمت‌گذاری باید بگذرد و Coworker با نوع شروع ثبت‌شده اجرا می‌شود؛ اگر Coworker از پیش در حال اجرا باشد، فقط تأیید می‌شود.'; en = 'Before any change, package, service, path and live DLL are proven again. An incomplete hold is completed after typed HOLD. Then CPA is started by hand, pricing must pass, and Coworker starts with its recorded start type; a Coworker already running is verified in place.' }
    'plugin.recover-hold.recover' = @{ fa = 'اگر یکی از بررسی‌ها نگذرد، Coworker دوباره نگه داشته می‌شود و ثبت باز می‌ماند تا تلاش بعدی. هیچ‌گاه سرویسی که پیش از عملیات متوقف بوده شروع نمی‌شود.'; en = 'If a check fails, Coworker is held again and the record stays open for another attempt. A Coworker that was stopped before the operation is never started.' }
    'plugin.completeHoldQ'      = @{ fa = 'برای کامل‌کردن و تأیید نگه‌داشت «HOLD» را تایپ کنید، یا «c» برای لغو'; en = "Type 'HOLD' to complete and verify the hold, or 'c' to cancel" }
    'plugin.holdLiveDrift'      = @{ fa = 'DLL زنده نه با نسخهٔ اصلی و نه با نسخهٔ کاندید ثبت‌شده برابر است؛ هیچ شروعی انجام نشد.'; en = 'The live DLL is neither the original nor the candidate the record names; nothing was started.' }
    'plugin.recoverOriginal'    = @{ fa = 'DLL زنده هنوز نسخهٔ اصلی است و تغییر اعمال نشده است؛ Coworker با همین DLL ادامه می‌یابد.'; en = 'The live DLL is still the original; the change was not applied, and Coworker resumes with this DLL.' }
    'plugin.resumeWarnRunning'  = @{ fa = 'هشدار: Coworker هم‌اکنون در حال اجراست. اگر این عملیات پیش از تأیید شدن لغو یا ناموفق شود، Coworker دوباره متوقف و غیرفعال نگه داشته می‌شود.'; en = 'Warning: Coworker is running now. If this operation is canceled or fails before it is verified, Coworker will be stopped and disabled again.' }
    'plugin.notProvenHeld'      = @{ fa = 'نگه‌داشتن Coworker تأیید نشده است. سرویس را دستی بررسی کنید، آن را متوقف و غیرفعال کنید. ثبت باز می‌ماند.'; en = 'Holding Coworker is not proven. Check the service by hand, stop it and disable it; the record stays open.' }
    'plugin.recoverQ'           = @{ fa = 'برای ادامه «RESUME» را تایپ کنید، یا «c» برای لغو'; en = "Type 'RESUME' to continue, or 'c' to cancel" }
    'plugin.noHoldIntent'       = @{ fa = 'هیچ نگه‌داشت بازنشده‌ای ثبت نشده است.'; en = 'No unresolved hold is recorded.' }
    'plugin.holdIntentInvalid'  = @{ fa = 'ثبت نگه‌داشت Coworker خراب یا ناسازگار است؛ Coworker شروع نشد. ثبت را فقط پس از بررسی دستی حذف کنید.'; en = 'The Coworker hold record is damaged or incompatible; Coworker was not started. Remove the record only after a manual check.' }
    'plugin.holdIntentExists'   = @{ fa = 'یک ثبت نگه‌داشت باز از قبل وجود دارد؛ ابتدا آن را بازیابی کنید.'; en = 'An open hold record already exists; recover it first.' }
    'plugin.holdIntentChanged'  = @{ fa = 'ثبت نگه‌داشت بین بازبینی و قفل تغییر کرد؛ Coworker شروع نشد.'; en = 'The hold record changed after review; Coworker was not started.' }
    'plugin.holdIntentNotCleared' = @{ fa = 'ثبت نگه‌داشت پس از بررسی موفق پاک نشد؛ Coworker دوباره نگه داشته شد.'; en = 'The hold record could not be cleared after a passing check; Coworker was held again.' }
    'plugin.holdIntentKept'     = @{ fa = 'ثبت نگه‌داشت باز می‌ماند تا از منوی افزونه بازیابی شود.'; en = 'The hold record stays open; recover it from the plugin menu.' }
    'plugin.holdStale'          = @{ fa = 'ثبت نگه‌داشت با برچسب Keeper یا سرویس نمی‌خواند؛ Coworker شروع نشد.'; en = 'The hold record does not match the Keeper tag or service; Coworker was not started.' }
    'plugin.holdStateChanged'   = @{ fa = 'Coworker مطابق ثبت، متوقف و غیرفعال نیست؛ هیچ شروعی انجام نشد.'; en = 'Coworker is not stopped and disabled as recorded; nothing was started.' }
    'plugin.holdUnresolved'     = @{ fa = 'یک نگه‌داشت افزونه باز است. ابتدا آن را از منوی افزونه بازیابی کنید.'; en = 'A plugin hold is still open. Recover it from the plugin menu first.' }
    'plugin.recoverAttempt'     = @{ fa = 'یک تلاش ناتمام جایگزینی DLL باز است؛ ابتدا آن را رفع کنید.'; en = 'An interrupted DLL swap attempt is open; resolve it first.' }
    'plugin.notHeld'        = @{ fa = 'Coworker نگه‌داشته نشده بود؛ چیزی شروع نشد.'; en = 'Coworker was not held; nothing was started.' }
    'plugin.noAttempt'      = @{ fa = 'تلاش ناتمامی وجود ندارد.'; en = 'No interrupted attempt exists.' }
    'plugin.attemptPath'    = @{ fa = 'تلاش ناتمام به مسیر دیگری اشاره دارد؛ هیچ تغییری داده نشد.'; en = 'The interrupted attempt names a different path; nothing was changed.' }
    'plugin.attemptUnknown' = @{ fa = 'DLL زنده نه با نسخهٔ هدف و نه با نسخهٔ قبلی برابر است؛ تلاش نگه داشته شد و هیچ تغییری داده نشد.'; en = 'The live DLL matches neither the attempted candidate nor the original; the attempt is kept and nothing was changed.' }
    'plugin.attemptFinalize' = @{ fa = 'وضعیت: DLL به نسخهٔ هدف رسیده است؛ رکورد نوشته و تلاش پاک می‌شود.'; en = 'State: the DLL reached the attempted candidate; the record is written and the attempt cleared.' }
    'plugin.attemptDiscard' = @{ fa = 'وضعیت: DLL همان نسخهٔ قبلی است؛ فقط تلاش پاک می‌شود.'; en = 'State: the DLL is still the original; only the attempt is cleared.' }
    'plugin.attemptNotRemoved' = @{ fa = 'فایل تلاش ناتمام حذف نشد؛ آن را دستی بررسی کنید.'; en = 'The interrupted-attempt file could not be removed; check it by hand.' }
    'plugin.resolved'       = @{ fa = 'تلاش ناتمام رفع شد.'; en = 'The interrupted attempt was resolved.' }
    'text.lineCount'   = @{ fa = '{0} خط خروجی ابزار داخلی خلاصه شد.'; en = '{0} line(s) of nested tool output summarized.' }
    'text.processFail' = @{ fa = 'خروجی ابزار داخلی خطا داشت (خلاصه، پاک‌شده): {0}'; en = 'Nested tool reported a failure (summarized, sanitized): {0}' }
}

function Get-CoworkerText {
    param(
        [Parameter(Mandatory)] [string] $Key,
        [object[]] $Arguments = @(),
        [string] $Language = $script:CoworkerActiveLanguage
    )
    if (-not $script:CoworkerTextCatalog.ContainsKey($Key)) { throw "Unknown message key '$Key'." }
    $entry = $script:CoworkerTextCatalog[$Key]
    $template = if ($Language -ceq 'fa' -and $entry.ContainsKey('fa') -and $entry['fa']) { [string]$entry['fa'] } else { [string]$entry['en'] }
    if (-not $template) { throw "Message '$Key' has no English text." }
    if (@($Arguments).Count -eq 0) { return $template }
    return [string]::Format([Globalization.CultureInfo]::InvariantCulture, $template, [object[]]$Arguments)
}

function Write-CoworkerText {
    param(
        [Parameter(Mandatory)] [string] $Key,
        [object[]] $Arguments = @(),
        [string] $Color = ''
    )
    $text = Get-CoworkerText -Key $Key -Arguments $Arguments
    if ($Color) { Write-Host $text -ForegroundColor $Color } else { Write-Host $text }
}

# Keyed refusals (New-CoworkerReasonException) print the catalog text for the session language. A label
# argument is swapped for its own catalog text, so an English label never appears in a Persian session.
# Any other error prints its message unchanged.
$script:CoworkerReasonLabelKeys = @{
    'Incumbent app folder' = 'loc.reasonLabel.incumbent'
    'Incumbent WORK_DIR'   = 'loc.reasonLabel.workDir'
    'Main database path'   = 'loc.reasonLabel.mainDb'
    'Coworker data folder' = 'loc.reasonLabel.configRoot'
}

function Get-CoworkerReasonText {
    param(
        [Parameter(Mandatory)] [AllowNull()] [Exception] $Exception,
        [string] $Language = $script:CoworkerActiveLanguage
    )
    if (-not $Exception.Data.Contains('CoworkerReasonKey')) { return [string]$Exception.Message }
    $arguments = @(foreach ($argument in @($Exception.Data['CoworkerReasonArguments'])) {
            $labelKey = $script:CoworkerReasonLabelKeys[[string]$argument]
            if ($labelKey) { Get-CoworkerText -Key $labelKey -Language $Language } else { $argument }
        })
    return Get-CoworkerText -Key ([string]$Exception.Data['CoworkerReasonKey']) -Arguments $arguments -Language $Language
}

function Resolve-CoworkerLanguage {
    param([AllowNull()] [pscustomobject] $Package)
    $value = 'en'
    if ($null -ne $Package -and $null -ne $Package.PSObject.Properties['Language']) { $value = [string]$Package.Language }
    if ($value -cnotin $script:ManagerSupportedLanguages) {
        throw (Get-CoworkerText -Key 'lang.unsupported' -Arguments @($value) -Language 'en')
    }
    return $value
}

# ---------------------------------------------------------------------------
# Input boundary. Every prompt goes through these helpers, so tests answer them
# deterministically and cancel is handled in one place.
# ---------------------------------------------------------------------------

function Read-CoworkerLine {
    param([Parameter(Mandatory)] [string] $Prompt)
    $value = [string](Read-Host -Prompt $Prompt)
    $trimmed = $value.Trim()
    if ($trimmed -cin @('c', 'C', 'cancel')) {
        throw [System.OperationCanceledException]::new((Get-CoworkerText -Key 'prompt.canceled'))
    }
    return $trimmed
}

function Read-CoworkerSecret {
    param([Parameter(Mandatory)] [string] $Prompt)
    for ($attempt = 1; $attempt -le $script:ManagerMaxPromptAttempts; $attempt++) {
        $secret = Read-Host -Prompt $Prompt -AsSecureString
        if ($null -ne $secret -and $secret.Length -gt 0) { return $secret }
        Write-CoworkerText -Key 'prompt.valueRequired' -Color 'Yellow'
    }
    throw [System.OperationCanceledException]::new((Get-CoworkerText -Key 'prompt.noSecret'))
}

function Convert-CoworkerSecureToPlain {
    param([Parameter(Mandatory)] [securestring] $Secure)
    return [System.Net.NetworkCredential]::new('', $Secure).Password
}

function Test-CoworkerSecureStringEqual {
    param([Parameter(Mandatory)] [securestring] $Left, [Parameter(Mandatory)] [securestring] $Right)
    $leftPlain = Convert-CoworkerSecureToPlain -Secure $Left
    $rightPlain = Convert-CoworkerSecureToPlain -Secure $Right
    return [string]::Equals($leftPlain, $rightPlain, [System.StringComparison]::Ordinal)
}

# Typed secret confirmation: the second entry must match the first before any use.
function Read-CoworkerConfirmedSecret {
    param(
        [Parameter(Mandatory)] [string] $Prompt,
        [Parameter(Mandatory)] [string] $ConfirmPrompt
    )
    for ($attempt = 1; $attempt -le $script:ManagerMaxPromptAttempts; $attempt++) {
        $first = Read-CoworkerSecret -Prompt $Prompt
        $second = Read-CoworkerSecret -Prompt $ConfirmPrompt
        if (Test-CoworkerSecureStringEqual -Left $first -Right $second) { return $first }
        Write-CoworkerText -Key 'prompt.secretMismatch' -Color 'Yellow'
    }
    throw [System.OperationCanceledException]::new((Get-CoworkerText -Key 'prompt.noSecret'))
}

# Approvals are typed words, never Enter. Anything else re-asks a bounded number of
# times, then stops as canceled, so an ambiguous answer never counts as consent.
function Read-CoworkerApproval {
    param([Parameter(Mandatory)] [string] $Question)
    for ($attempt = 1; $attempt -le $script:ManagerMaxPromptAttempts; $attempt++) {
        $answer = Read-CoworkerLine -Prompt ("$Question " + (Get-CoworkerText -Key 'prompt.approve'))
        if ($answer -ceq 'yes') { return }
        Write-CoworkerText -Key 'prompt.approveInvalid' -Color 'Yellow'
    }
    throw [System.OperationCanceledException]::new((Get-CoworkerText -Key 'prompt.noApproval'))
}

function Assert-CoworkerInteractiveConsole {
    if ([Console]::IsInputRedirected) {
        throw 'Guided mode needs an interactive console. Redirected input is refused, so no answer can be replayed into a deployment.'
    }
}

# ---------------------------------------------------------------------------
# Output hygiene. Nested tool output is captured and sanitized; secrets are redacted
# by value and by KEY=VALUE shape before anything is displayed or returned.
# ---------------------------------------------------------------------------

function Get-CoworkerSanitizedText {
    param(
        [AllowNull()] [string] $Text,
        [AllowEmptyCollection()] [string[]] $Secrets = @()
    )
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    $clean = $Text
    foreach ($secret in @($Secrets | Where-Object { $_ })) { $clean = $clean.Replace($secret, '[redacted]') }
    $clean = [regex]::Replace($clean, '(?i)([A-Za-z_]*(?:SECRET|PASSWORD|PASSWD|TOKEN|CREDENTIAL|KEY)[A-Za-z_]*)\s*[=:]\s*\S+', '$1=[redacted]')
    return [regex]::Replace($clean, '[\x00-\x08\x0B-\x1F\x7F]', '?')
}

function Get-CoworkerFailureSummary {
    param(
        [Parameter(Mandatory)] [System.Management.Automation.ErrorRecord] $ErrorRecord,
        [AllowEmptyCollection()] [string[]] $Secrets = @()
    )
    return Get-CoworkerSanitizedText -Text $ErrorRecord.Exception.Message -Secrets $Secrets
}

function Test-CoworkerFileMatchesHash {
    param([string] $Path, [string] $ExpectedSha256)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
    $actual = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
    return ($actual -ceq $ExpectedSha256)
}

function Get-CoworkerTextSha256 {
    param([Parameter(Mandatory)] [string] $Text)
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
    return [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
}

# ---------------------------------------------------------------------------
# Trust. The controller runs only bundled code proven against the verified inventory,
# and it treats the installed application as trusted only after the file hashes and
# the SCM service record match that same trusted generation.
# ---------------------------------------------------------------------------

function Assert-CoworkerVerifiedPackage {
    param([AllowNull()] [pscustomobject] $Package)
    if ($null -eq $Package) { throw (Get-CoworkerText -Key 'pkg.launcherOnly' -Language 'en') }
    foreach ($property in @('Tag', 'Sha256', 'SourcePath', 'ZipPath', 'StagingDirectory', 'Root', 'BundleDir', 'Generation', 'Inventory')) {
        if ($null -eq $Package.PSObject.Properties[$property]) { throw "Verified package is missing '$property'." }
    }
    if ($Package.Generation -cne 'Current14') { throw "Verified package generation '$($Package.Generation)' is not Current14." }
    if ([string]$Package.Tag -cnotmatch '\Av\d+\.\d+\.\d+[0-9A-Za-z.\-]*\z') { throw 'Verified package tag is malformed.' }
    if ([string]$Package.Sha256 -cnotmatch '\A[0-9a-f]{64}\z') { throw 'Verified package SHA-256 is malformed.' }
    if (-not (Test-CoworkerPathWithin -Child $Package.ZipPath -Parent $Package.StagingDirectory)) {
        throw 'Verified ZIP is outside its staging directory.'
    }
    if (-not (Test-CoworkerPathWithin -Child $Package.Root -Parent $Package.StagingDirectory)) {
        throw 'Verified package root is outside its staging directory.'
    }
    if (-not (Test-CoworkerPathWithin -Child $Package.BundleDir -Parent $Package.Root)) {
        throw 'Bundle directory is outside the verified package root.'
    }
    Assert-CoworkerNoReparsePointOnPath -Path $Package.BundleDir
    if (-not (Test-Path -LiteralPath $Package.BundleDir -PathType Container)) {
        throw "Bundle directory '$($Package.BundleDir)' is missing."
    }

    $inventory = @{}
    foreach ($item in @($Package.Inventory)) {
        $relative = [string]$item.RelativePath
        if ($relative.Length -eq 0 -or $relative.Contains('\') -or $relative.StartsWith('/')) {
            throw 'Verified inventory contains a malformed relative path.'
        }
        if ([string]$item.Sha256 -cnotmatch '\A[0-9a-f]{64}\z') { throw "Verified inventory hash for '$relative' is malformed." }
        if ($inventory.ContainsKey($relative)) { throw "Verified inventory lists '$relative' twice." }
        $inventory[$relative] = [string]$item.Sha256
    }

    $bundleNames = @($script:ManagerInstalledScriptNames) + @($script:ManagerReleaseOnlyName) + @($script:ManagerRequiredBundleBinaries)
    foreach ($name in $bundleNames) {
        $relative = "coworker-deploy/$name"
        if (-not $inventory.ContainsKey($relative)) { throw "Verified inventory does not list '$relative'." }
        if (-not (Test-CoworkerFileMatchesHash -Path (Join-Path $Package.BundleDir $name) -ExpectedSha256 $inventory[$relative])) {
            throw "Bundled '$name' does not match the verified inventory. Refusing to run it."
        }
    }
    if (-not $inventory.ContainsKey($script:ManagerKeeperBinaryName)) {
        throw "Verified inventory does not list '$($script:ManagerKeeperBinaryName)'."
    }
    $stagedKeeper = Join-Path $Package.Root $script:ManagerKeeperBinaryName
    if (-not (Test-CoworkerFileMatchesHash -Path $stagedKeeper -ExpectedSha256 $inventory[$script:ManagerKeeperBinaryName])) {
        throw "Staged '$($script:ManagerKeeperBinaryName)' does not match the verified inventory."
    }
}

# Maintenance hook: the single proof that a package is a trusted generation. Callers
# receive the hashes it proved; they never re-derive trust from the file system.
function Get-CoworkerTrustedGeneration {
    param([AllowNull()] [pscustomobject] $Package)
    Assert-CoworkerVerifiedPackage -Package $Package | Out-Null
    $hashes = @{}
    foreach ($item in @($Package.Inventory)) { $hashes[[string]$item.RelativePath] = [string]$item.Sha256 }
    return [pscustomobject]@{
        Tag           = [string]$Package.Tag
        PackageSha256 = [string]$Package.Sha256
        Generation    = [string]$Package.Generation
        BundleDir     = [string]$Package.BundleDir
        Root          = [string]$Package.Root
        ZipPath       = [string]$Package.ZipPath
        KeeperSha256  = $hashes[$script:ManagerKeeperBinaryName]
        WinSwSha256   = $hashes['coworker-deploy/WinSW-x64.exe']
        Hashes        = $hashes
    }
}

# Boundary: installed identity facts. Reads only; never executes anything installed.
function Get-CoworkerInstalledKeeperIdentity {
    param([Parameter(Mandatory)] [pscustomobject] $Layout)
    $service = Get-CimInstance -ClassName Win32_Service -Filter "Name='$($Layout.ServiceName)'" -ErrorAction SilentlyContinue
    $winswPath = Join-Path $Layout.AppRoot $script:ManagerInstalledWinSwName
    $keeperPath = Join-Path $Layout.AppRoot $script:ManagerKeeperBinaryName
    return [pscustomobject]@{
        ServiceFound = [bool]$service
        PathName     = if ($service) { [string]$service.PathName } else { '' }
        StartName    = if ($service) { [string]$service.StartName } else { '' }
        WinSwPath    = $winswPath
        WinSwSha256  = if (Test-Path -LiteralPath $winswPath -PathType Leaf) { (Get-FileHash -LiteralPath $winswPath -Algorithm SHA256).Hash.ToLowerInvariant() } else { '' }
        KeeperSha256 = if (Test-Path -LiteralPath $keeperPath -PathType Leaf) { (Get-FileHash -LiteralPath $keeperPath -Algorithm SHA256).Hash.ToLowerInvariant() } else { '' }
    }
}

# Pure: decides trust from an identity record and a trusted generation. The returned
# reason is a catalog key, so callers localize it.
function Test-CoworkerInstalledKeeperTrust {
    param(
        [Parameter(Mandatory)] [pscustomobject] $Identity,
        [Parameter(Mandatory)] [pscustomobject] $Generation,
        [Parameter(Mandatory)] [pscustomobject] $Layout
    )
    $fail = { param($Key) [pscustomobject]@{ Trusted = $false; ReasonKey = $Key } }
    if (-not $Identity.ServiceFound) { return & $fail 'trust.noService' }
    $expectedPath = '"' + (Join-Path $Layout.AppRoot $script:ManagerInstalledWinSwName) + '"'
    if (-not (Test-CoworkerServicePathNameMatches -PathName ([string]$Identity.PathName) -ExpectedPathName $expectedPath)) {
        return & $fail 'trust.pathName'
    }
    if (-not [string]::Equals([string]$Identity.StartName, $script:CoworkerServiceIdentity, [System.StringComparison]::OrdinalIgnoreCase)) {
        return & $fail 'trust.startName'
    }
    if ([string]::IsNullOrEmpty($Identity.WinSwSha256) -or $Identity.WinSwSha256 -cne $script:WinSWSha256 -or
        $Identity.WinSwSha256 -cne $Generation.WinSwSha256) {
        return & $fail 'trust.winswHash'
    }
    if ([string]::IsNullOrEmpty($Identity.KeeperSha256) -or $Identity.KeeperSha256 -cne $Generation.KeeperSha256) {
        return & $fail 'trust.keeperHash'
    }
    return [pscustomobject]@{ Trusted = $true; ReasonKey = 'trust.ok' }
}

# ---------------------------------------------------------------------------
# Layout and read-only inspection. Nothing here creates a file, directory, rule,
# service or lock.
# ---------------------------------------------------------------------------

function Get-CoworkerDefaultLayout {
    return [pscustomobject]@{
        AppRoot          = $script:CoworkerAppRoot
        ConfigRoot       = $script:CoworkerConfigRoot
        IncumbentAppRoot = $script:IncumbentAppRoot
        IncumbentEnvPath = (Join-Path $script:IncumbentAppRoot '.env')
        ServiceName      = $script:CoworkerServiceName
        FirewallRuleName = "$($script:CoworkerServiceName)-TCP$($script:CoworkerPort)"
        Port             = $script:CoworkerPort
    }
}

function Get-CoworkerServiceRunState {
    param([Parameter(Mandatory)] [string] $ServiceName)
    $service = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
    if ($null -eq $service) { return 'Unknown' }
    return [string]$service.Status
}

function Get-CoworkerRetainedDataNames {
    param([Parameter(Mandatory)] [string] $ConfigRoot)
    if (-not (Test-Path -LiteralPath $ConfigRoot -PathType Container)) { return @() }
    return @(Get-ChildItem -LiteralPath $ConfigRoot -Force -ErrorAction Stop | Sort-Object Name | ForEach-Object { [string]$_.Name })
}

# Boundary: the owned firewall rule as the real ownership predicate sees it.
function Get-CoworkerOwnedFirewallSnapshot {
    param([Parameter(Mandatory)] [pscustomobject] $Layout)
    $rules = @(Get-NetFirewallRule -Name $Layout.FirewallRuleName -ErrorAction SilentlyContinue)
    if ($rules.Count -eq 0) { return $null }
    if ($rules.Count -gt 1) { throw 'more than one firewall rule uses the coworker rule name' }
    $rule = $rules[0]
    $portFilter = $rule | Get-NetFirewallPortFilter -ErrorAction SilentlyContinue
    $addressFilter = $rule | Get-NetFirewallAddressFilter -ErrorAction SilentlyContinue
    return [pscustomobject]@{
        Owned         = [bool](Test-CoworkerFirewallRuleOwned -Rule $rule -Port $Layout.Port)
        Direction     = [string]$rule.Direction
        Action        = [string]$rule.Action
        Enabled       = [string]$rule.Enabled
        Profile       = [string]$rule.Profile
        Protocol      = if ($portFilter) { [string]$portFilter.Protocol } else { '' }
        LocalPort     = if ($portFilter) { @($portFilter.LocalPort) } else { @() }
        RemoteAddress = if ($addressFilter) { @($addressFilter.RemoteAddress) } else { @() }
    }
}

# Pure: an existing install may only adopt the owned rule's scope when the real
# ownership predicate holds, the effective policy covers exactly that scope on the
# port, nothing wider is exposed, and every remote token lies inside RFC1918
# (the strict scope parser).
function Get-CoworkerAdoptionCandidate {
    param(
        [AllowNull()] [pscustomobject] $Snapshot,
        [bool] $PortCovered = $false
    )
    $refuse = { param($Key) [pscustomobject]@{ Ok = $false; Scope = $null; ReasonKey = $Key } }
    if ($null -eq $Snapshot) { return & $refuse 'adopt.noRule' }
    if (-not $Snapshot.Owned) { return & $refuse 'adopt.notOwned' }
    $tokens = @($Snapshot.RemoteAddress | ForEach-Object { "$_" })
    try {
        $scope = ConvertTo-CoworkerNetworkScope -Text ($tokens -join ',')
    }
    catch {
        return [pscustomobject]@{ Ok = $false; Scope = $null; ReasonKey = ''; Reason = $_.Exception.Message }
    }
    if (-not $PortCovered) { return & $refuse 'adopt.notCovered' }
    return [pscustomobject]@{ Ok = $true; Scope = $scope; ReasonKey = '' }
}

# Boundary: effective policy for one candidate scope. Other rules on the port are not our concern.
function Get-CoworkerAdoptionEvidence {
    param([Parameter(Mandatory)] [pscustomobject] $Layout, [Parameter(Mandatory)] [string] $ScopeCanonical)
    $covered = [bool](Test-CoworkerPortCovered -Port $Layout.Port -RemoteScope $ScopeCanonical)
    return [pscustomobject]@{ PortCovered = $covered }
}

function Get-CoworkerAdoptionCandidateForLayout {
    param([Parameter(Mandatory)] [pscustomobject] $Layout)
    $snapshot = Get-CoworkerOwnedFirewallSnapshot -Layout $Layout
    if ($null -eq $snapshot -or -not $snapshot.Owned) {
        return Get-CoworkerAdoptionCandidate -Snapshot $snapshot
    }
    $tokens = @($snapshot.RemoteAddress | ForEach-Object { "$_" })
    try { $scope = ConvertTo-CoworkerNetworkScope -Text ($tokens -join ',') }
    catch { return [pscustomobject]@{ Ok = $false; Scope = $null; ReasonKey = ''; Reason = $_.Exception.Message } }
    $evidence = Get-CoworkerAdoptionEvidence -Layout $Layout -ScopeCanonical $scope.Canonical
    return Get-CoworkerAdoptionCandidate -Snapshot $snapshot `
        -PortCovered $evidence.PortCovered
}

function Get-CoworkerManagerStatus {
    param(
        [Parameter(Mandatory)] [pscustomobject] $Layout,
        [pscustomobject] $Generation
    )

    $presence = try { [string](Test-CoworkerServicePresence) } catch { 'Indeterminate' }
    $serviceState = if ($presence -in @('Absent', 'Present')) { $presence } else { 'Indeterminate' }
    $serviceRunning = $false
    if ($serviceState -eq 'Present') {
        $serviceRunning = ((Get-CoworkerServiceRunState -ServiceName $Layout.ServiceName) -eq 'Running')
    }

    $journalState = 'None'
    $journalOperation = ''
    try {
        $journal = Get-CoworkerJournal
        if ($null -ne $journal) {
            $journalState = 'Present'
            $journalOperation = [string]$journal.Operation
        }
    }
    catch { $journalState = 'Unreadable' }

    $receiptState = 'None'
    $receipt = $null
    try {
        $receipt = Read-CoworkerOwnershipReceipt
        if ($null -ne $receipt) { $receiptState = [string]$receipt.State }
    }
    catch { $receiptState = 'Invalid' }

    $scopeState = 'Missing'
    $scopeCanonical = ''
    try {
        $scope = Read-CoworkerProtectedNetworkScope
        if ($null -ne $scope) {
            $scopeState = 'Persisted'
            $scopeCanonical = $scope.Canonical
        }
    }
    catch { $scopeState = 'Invalid' }

    $appInstalled = [bool](Test-Path -LiteralPath (Join-Path $Layout.AppRoot $script:ManagerKeeperBinaryName) -PathType Leaf)
    $retainedNames = @(Get-CoworkerRetainedDataNames -ConfigRoot $Layout.ConfigRoot)

    $trustState = 'NotApplicable'
    $trustReasonKey = 'trust.notInstalled'
    if ($serviceState -eq 'Present' -or $appInstalled) {
        if ($null -eq $Generation) {
            $trustState = 'Unavailable'
            $trustReasonKey = 'trust.unavailable'
        }
        else {
            try {
                $identity = Get-CoworkerInstalledKeeperIdentity -Layout $Layout
                $trust = Test-CoworkerInstalledKeeperTrust -Identity $identity -Generation $Generation -Layout $Layout
                $trustState = if ($trust.Trusted) { 'Trusted' } else { 'Untrusted' }
                $trustReasonKey = $trust.ReasonKey
            }
            catch {
                $trustState = 'Unavailable'
                $trustReasonKey = 'trust.unavailable'
            }
        }
    }
    elseif ($serviceState -eq 'Absent') {
        $trustReasonKey = 'trust.noService'
    }

    $removalOwnership = Get-CoworkerRemovalOwnership -Layout $Layout -Receipt $receipt -ServiceState $serviceState -TrustState $trustState

    $status = [pscustomobject]@{
        ServiceState        = $serviceState
        ServiceRunning      = $serviceRunning
        AppInstalled        = $appInstalled
        JournalState        = $journalState
        JournalOperation    = $journalOperation
        ReceiptState        = $receiptState
        ReceiptPurgeRequested = [bool]($null -ne $receipt -and $receipt.State -ceq 'removing' -and $receipt.PurgeRequested -eq $true)
        RemovalOwnership    = $removalOwnership
        ScopeState          = $scopeState
        ScopeCanonical      = $scopeCanonical
        RetainedNames       = $retainedNames
        TrustState          = $trustState
        TrustReasonKey      = $trustReasonKey
        AdoptionCandidate   = $null
    }
    $status | Add-Member -NotePropertyName State -NotePropertyValue (Get-CoworkerManagerState -Status $status) -Force

    if ($status.ServiceState -eq 'Present' -and $status.ScopeState -eq 'Missing') {
        try {
            $status.AdoptionCandidate = Get-CoworkerAdoptionCandidateForLayout -Layout $Layout
        }
        catch {
            $status.AdoptionCandidate = [pscustomobject]@{ Ok = $false; Scope = $null; ReasonKey = ''; Reason = "Live firewall state could not be read: $($_.Exception.Message)" }
        }
    }
    return $status
}

# A removal receipt is ownership evidence, not an install. Once a verified removal writes
# 'removed', the receipt no longer describes the host and must not make a reinstall Mixed.
# Ownership of an interrupted removal is proven only when the receipt names this layout's own
# service and roots, and the live service is absent or trusted as this keeper.
function Get-CoworkerRemovalOwnership {
    param(
        [Parameter(Mandatory)] [pscustomobject] $Layout,
        [AllowNull()] $Receipt,
        [Parameter(Mandatory)] [string] $ServiceState,
        [Parameter(Mandatory)] [string] $TrustState
    )
    if ($null -eq $Receipt -or $Receipt.State -cne 'removing' -or $Receipt.Operation -cne 'removal') { return 'NotApplicable' }
    if ($Receipt.ServiceName -cne $Layout.ServiceName -or $Receipt.AppRoot -cne $Layout.AppRoot -or $Receipt.ConfigRoot -cne $Layout.ConfigRoot) {
        return 'Foreign'
    }
    # An absent service proves ownership only after the removal has passed its service step.
    if ($ServiceState -eq 'Absent') {
        if ($Receipt.Step -ceq 'started') { return 'Unproven' }
        return 'Proven'
    }
    if ($ServiceState -eq 'Present' -and $TrustState -eq 'Trusted') { return 'Proven' }
    return 'Unproven'
}

function Get-CoworkerManagerState {
    param([Parameter(Mandatory)] [pscustomobject] $Status)
    if ($Status.ServiceState -eq 'Indeterminate' -or $Status.JournalState -eq 'Unreadable' -or
        $Status.ReceiptState -eq 'Invalid' -or $Status.ScopeState -eq 'Invalid' -or $Status.TrustState -eq 'Unavailable') {
        return 'Unknown'
    }
    if ($Status.JournalState -eq 'Present' -or $Status.ReceiptState -in @('intent', 'removing')) { return 'Interrupted' }
    $serviceHere = ($Status.ServiceState -eq 'Present')
    if (-not $serviceHere -and -not $Status.AppInstalled -and $Status.ReceiptState -in @('None', 'removed')) {
        if (@($Status.RetainedNames).Count -gt 0) { return 'RetainedData' }
        return 'CleanInstall'
    }
    if ($serviceHere -and $Status.AppInstalled -and $Status.TrustState -eq 'Trusted') {
        if ($Status.ServiceRunning) { return 'Running' }
        return 'Stopped'
    }
    return 'Mixed'
}

function Write-CoworkerStatus {
    param([Parameter(Mandatory)] [pscustomobject] $Status)
    $state = [string]$Status.State
    $serviceRunningText = if ($Status.ServiceRunning) { Get-CoworkerText -Key 'status.running' } else { '' }
    $scopeText = if ($Status.ScopeCanonical) { " $($Status.ScopeCanonical)" } else { '' }
    $retained = if (@($Status.RetainedNames).Count -gt 0) { (@($Status.RetainedNames) -join ', ') } else { Get-CoworkerText -Key 'status.none' }
    Write-Host ''
    Write-Host (Get-CoworkerText -Key 'status.state' -Arguments @(Get-CoworkerText -Key "state.$state")) -ForegroundColor Cyan
    Write-Host (Get-CoworkerText -Key 'status.service' -Arguments @($Status.ServiceState, $serviceRunningText))
    Write-Host (Get-CoworkerText -Key 'status.trust' -Arguments @((Get-CoworkerText -Key "trust.state.$($Status.TrustState)") + ': ' + (Get-CoworkerText -Key $Status.TrustReasonKey)))
    $appText = if ($Status.AppInstalled) { Get-CoworkerText -Key 'status.appPresent' } else { Get-CoworkerText -Key 'status.appAbsent' }
    Write-Host (Get-CoworkerText -Key 'status.app' -Arguments @($appText))
    Write-Host (Get-CoworkerText -Key 'status.journal' -Arguments @($Status.JournalState))
    Write-Host (Get-CoworkerText -Key 'status.receipt' -Arguments @($Status.ReceiptState))
    Write-Host (Get-CoworkerText -Key 'status.scope' -Arguments @($Status.ScopeState, $scopeText))
    Write-Host (Get-CoworkerText -Key 'status.retained' -Arguments @($retained))
    $nextKey = if ($script:CoworkerTextCatalog.ContainsKey("next.$state")) { "next.$state" } else { 'next.Unknown' }
    Write-Host (Get-CoworkerText -Key 'status.next' -Arguments @(Get-CoworkerText -Key $nextKey))
    Write-Host ''
}

# ---------------------------------------------------------------------------
# Menu. Each action is enabled or disabled from the same status object, with the
# reason shown. Maintenance hooks register through Register-CoworkerMenuExtension.
# ---------------------------------------------------------------------------

$script:CoworkerMenuExtensions = [System.Collections.Generic.List[object]]::new()

function Register-CoworkerMenuExtension {
    param(
        [Parameter(Mandatory)] [string] $Id,
        [Parameter(Mandatory)] [string] $Label,
        [Parameter(Mandatory)] [scriptblock] $IsAvailable,
        [Parameter(Mandatory)] [scriptblock] $Invoke
    )
    if ($script:CoworkerMenuExtensions | Where-Object { $_.Id -ceq $Id }) {
        throw "Menu extension '$Id' is already registered."
    }
    $script:CoworkerMenuExtensions.Add([pscustomobject]@{ Id = $Id; Label = $Label; IsAvailable = $IsAvailable; Invoke = $Invoke })
}

function Get-CoworkerMenuActions {
    param(
        [Parameter(Mandatory)] [pscustomobject] $Status,
        [AllowEmptyString()] [string] $CurrentTag = ''
    )
    $actions = [System.Collections.Generic.List[object]]::new()
    $actions.Add([pscustomobject]@{ Id = 'status'; Label = (Get-CoworkerText -Key 'menu.status'); Enabled = $true; Reason = '' })

    $installable = ($Status.State -in @('CleanInstall', 'RetainedData'))
    $installReason = ''
    if (-not $installable) { $installReason = Get-CoworkerText -Key 'menu.notApplicable' -Arguments @($Status.State) }
    $installKey = if ($Status.State -eq 'RetainedData') { 'menu.installRetained' } else { 'menu.install' }
    $actions.Add([pscustomobject]@{ Id = 'install'; Label = (Get-CoworkerText -Key $installKey); Enabled = ($installReason -eq ''); Reason = $installReason })

    $verifyEnabled = ($Status.State -in @('Running', 'Stopped'))
    $verifyReason = if ($verifyEnabled) { '' } else { Get-CoworkerText -Key 'menu.notApplicable' -Arguments @($Status.State) }
    $actions.Add([pscustomobject]@{ Id = 'verify'; Label = (Get-CoworkerText -Key 'menu.verify'); Enabled = $verifyEnabled; Reason = $verifyReason })

    $actions.Add([pscustomobject]@{ Id = 'pricing'; Label = (Get-CoworkerText -Key 'menu.pricing'); Enabled = $true; Reason = '' })
    $actions.Add([pscustomobject]@{ Id = 'plugin'; Label = (Get-CoworkerText -Key 'menu.plugin'); Enabled = $true; Reason = '' })

    $adoptable = ($Status.ServiceState -eq 'Present' -and $Status.ScopeState -eq 'Missing' -and $null -ne $Status.AdoptionCandidate -and $Status.AdoptionCandidate.Ok)
    $adoptReason = ''
    if (-not $adoptable) {
        if ($Status.ScopeState -ne 'Missing') { $adoptReason = Get-CoworkerText -Key 'menu.notApplicable' -Arguments @($Status.State) }
        elseif ($Status.ServiceState -ne 'Present') { $adoptReason = Get-CoworkerText -Key 'menu.notApplicable' -Arguments @($Status.State) }
        elseif ($null -ne $Status.AdoptionCandidate) {
            $adoptReason = if ($Status.AdoptionCandidate.ReasonKey) { Get-CoworkerText -Key $Status.AdoptionCandidate.ReasonKey } else { [string]$Status.AdoptionCandidate.Reason }
        }
        else { $adoptReason = Get-CoworkerText -Key 'adopt.noRule' }
    }
    $actions.Add([pscustomobject]@{ Id = 'adopt'; Label = (Get-CoworkerText -Key 'menu.adopt'); Enabled = $adoptable; Reason = $adoptReason })

    $removal = Get-CoworkerRemovalAvailability -Status $Status
    $actions.Add([pscustomobject]@{ Id = 'remove'; Label = (Get-CoworkerText -Key 'menu.remove'); Enabled = $removal.Enabled; Reason = $removal.Reason })
    foreach ($maintenance in @(
            @{ Id = 'upgrade'; Key = 'menu.upgrade' },
            @{ Id = 'rollback'; Key = 'menu.rollback' },
            @{ Id = 'recover'; Key = 'menu.recover' }
        )) {
        $availability = Get-CoworkerMaintenanceAvailability -Status $Status -Action $maintenance.Id -CurrentTag $CurrentTag
        $actions.Add([pscustomobject]@{ Id = $maintenance.Id; Label = (Get-CoworkerText -Key $maintenance.Key); Enabled = $availability.Enabled; Reason = $availability.Reason })
    }

    foreach ($extension in $script:CoworkerMenuExtensions) {
        $available = [bool](& $extension.IsAvailable $Status)
        $actions.Add([pscustomobject]@{ Id = "extension:$($extension.Id)"; Label = $extension.Label; Enabled = $available; Reason = if ($available) { '' } else { Get-CoworkerText -Key 'menu.notApplicable' -Arguments @($Status.State) } })
    }
    $actions.Add([pscustomobject]@{ Id = 'exit'; Label = (Get-CoworkerText -Key 'menu.exit'); Enabled = $true; Reason = '' })
    return $actions.ToArray()
}

function Write-CoworkerMenu {
    param([Parameter(Mandatory)] [object[]] $Actions)
    for ($index = 0; $index -lt $Actions.Count; $index++) {
        $action = $Actions[$index]
        $line = "  [{0}] {1}" -f $index, $action.Label
        if ($action.Enabled) { Write-Host $line }
        else { Write-Host "$line  -- $($action.Reason)" -ForegroundColor DarkGray }
    }
}

# ---------------------------------------------------------------------------
# Network scope prompt: comma-separated hosts, CIDRs or a-b ranges, or the
# keyword private, every entry inside RFC1918 space. The merged canonical scope,
# range count and address count are shown before approval.
# ---------------------------------------------------------------------------

function Read-CoworkerNetworkScope {
    for ($attempt = 1; $attempt -le $script:ManagerMaxScopeAttempts; $attempt++) {
        $text = Read-CoworkerLine -Prompt (Get-CoworkerText -Key 'guided.scopePrompt')
        try {
            $scope = ConvertTo-CoworkerNetworkScope -Text $text
            Write-Host (Get-CoworkerText -Key 'guided.scopeOk' -Arguments @($scope.Canonical, $scope.RangeCount, $scope.Count))
            return $scope
        }
        catch {
            Write-CoworkerText -Key 'guided.mainRefused' -Arguments @($_.Exception.Message) -Color 'Yellow'
        }
    }
    throw [System.OperationCanceledException]::new((Get-CoworkerText -Key 'guided.scopeNone'))
}

# ---------------------------------------------------------------------------
# Main database checks. Only the SQLite header and file identity are read.
# ---------------------------------------------------------------------------

function Assert-CoworkerMainDatabaseChoice {
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [pscustomobject] $Layout
    )
    $canonical = Assert-CoworkerAbsoluteWindowsPath -Path $Path -Label 'Main database path'
    $ownDatabase = ConvertTo-CoworkerManagerPath -Path (Join-Path $Layout.ConfigRoot 'app.db')
    if ($canonical -ieq $ownDatabase -or (Get-CoworkerPhysicalPath $canonical) -ieq (Get-CoworkerPhysicalPath $ownDatabase)) {
        throw (New-CoworkerReasonException -Key 'loc.reason.mainSameAsOwn' `
                -Message 'The Main database path points at the coworker database itself. Choose the incumbent keeper app.db.')
    }
    if (-not (Test-Path -LiteralPath $canonical -PathType Leaf)) {
        throw (New-CoworkerReasonException -Key 'loc.reason.mainNotFound' -Arguments @($canonical) -Message "Main database not found at $canonical.")
    }
    return $canonical
}

# ---------------------------------------------------------------------------
# Main database backup. The keeper binary copies the database online and checks the copy; the controller
# chooses the protected folder, checks the free space, and stops the install when the copy is not whole.
# ---------------------------------------------------------------------------

# Read only: sizes of the Main database and its WAL. The -shm file is not copied, so it is not counted.
function Get-CoworkerMainDatabaseFootprint {
    param([Parameter(Mandatory)] [string] $DatabasePath)
    $walPath = "$DatabasePath-wal"
    return [pscustomobject]@{
        DatabaseBytes = [long](Get-Item -LiteralPath $DatabasePath -Force).Length
        WalBytes      = if (Test-Path -LiteralPath $walPath -PathType Leaf) { [long](Get-Item -LiteralPath $walPath -Force).Length } else { 0L }
    }
}

# Free space one Main database copy needs: the staging rule the keeper's sync uses.
function Get-CoworkerMainCopyBudgetBytes {
    param([Parameter(Mandatory)] [string] $DatabasePath)
    $footprint = Get-CoworkerMainDatabaseFootprint -DatabasePath $DatabasePath
    return Get-CoworkerRequiredStagingBytes -DatabaseBytes $footprint.DatabaseBytes -WalBytes $footprint.WalBytes
}

function Test-CoworkerSameDriveRoot {
    param([Parameter(Mandatory)] [string] $Left, [Parameter(Mandatory)] [string] $Right)
    return [string]::Equals([IO.Path]::GetPathRoot($Left), [IO.Path]::GetPathRoot($Right), [StringComparison]::OrdinalIgnoreCase)
}

# The protected folder that holds the installer's copies. Calling this creates nothing.
function Get-CoworkerMainBackupFolder {
    return (Join-Path $script:CoworkerProtectedStateRoot 'main-database-backup')
}

# Boundary: the only call that runs the keeper's backup command. Both streams are captured; a non-zero
# exit stops the install with the sanitized output.
function Invoke-CoworkerKeeperBackupCommand {
    param(
        [Parameter(Mandatory)] [string] $KeeperPath,
        [Parameter(Mandatory)] [string] $SourcePath,
        [Parameter(Mandatory)] [string] $DestinationPath
    )
    $output = & $KeeperPath '--backup-database' $SourcePath '--backup-output' $DestinationPath *>&1
    $exitCode = $LASTEXITCODE
    if ($exitCode -ne 0) {
        $summary = Get-CoworkerSanitizedText -Text (@($output | ForEach-Object { [string]$_ }) -join ' ')
        throw (Get-CoworkerText -Key 'backup.failed' -Arguments @($summary))
    }
}

# Removes partial copies named `<FileName>.partial*` (the copy and its SQLite journal) from the folder.
function Remove-CoworkerBackupPartialFiles {
    param([Parameter(Mandatory)] [string] $Folder, [string] $FileName = '*')
    Get-ChildItem -LiteralPath $Folder -Filter "$FileName.partial*" -File -Force -ErrorAction SilentlyContinue | Remove-Item -Force
}

# Copies the Main database into the protected folder and checks the result before reporting success.
# Runs under the operation lock, after the drift check and before any change; a throw stops the install.
# The shared volume check reports in English only; the operator reads this refusal in the session language.
function Assert-CoworkerMainBackupSpace {
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [string] $DatabasePath
    )
    $required = Get-CoworkerMainCopyBudgetBytes -DatabasePath $DatabasePath
    try { Assert-CoworkerVolumeBudget -Path $Path -RequiredBytes $required }
    catch { throw (Get-CoworkerText -Key 'backup.noSpace' -Arguments @($Path, [math]::Ceiling($required / 1MB))) }
}

function Invoke-CoworkerMainBackup {
    param(
        [Parameter(Mandatory)] [pscustomobject] $Generation,
        [Parameter(Mandatory)] [string] $MainDatabasePath,
        [Parameter(Mandatory)] [string] $BackupPath
    )
    New-CoworkerProtectedDirectory -Path $script:CoworkerProtectedStateRoot | Out-Null
    $folder = Get-CoworkerMainBackupFolder
    New-CoworkerProtectedDirectory -Path $folder | Out-Null
    # The lock proves no other copy is running, so any partial file here was abandoned.
    Remove-CoworkerBackupPartialFiles -Folder $folder
    Assert-CoworkerMainBackupSpace -Path $folder -DatabasePath $MainDatabasePath
    Write-CoworkerText -Key 'backup.started' -Color 'Cyan'
    try {
        Invoke-CoworkerKeeperBackupCommand -KeeperPath (Join-Path $Generation.Root $script:ManagerKeeperBinaryName) `
            -SourcePath $MainDatabasePath -DestinationPath $BackupPath
        $copy = Get-Item -LiteralPath $BackupPath -Force -ErrorAction SilentlyContinue
        if ($null -eq $copy -or $copy.Length -le 0) {
            throw (Get-CoworkerText -Key 'backup.empty' -Arguments @($BackupPath))
        }
        Write-CoworkerText -Key 'backup.saved' -Arguments @($BackupPath, [math]::Round($copy.Length / 1MB)) -Color 'Green'
    }
    finally {
        Remove-CoworkerBackupPartialFiles -Folder $folder -FileName (Split-Path -Leaf $BackupPath)
    }
}

# ---------------------------------------------------------------------------
# Inspection of the incumbent keeper for the install review. Values are used for
# derivation and the risk key list only; no value is ever printed.
# ---------------------------------------------------------------------------

function Get-CoworkerBundledParserPath {
    param([Parameter(Mandatory)] [pscustomobject] $Generation)
    return (Join-Path $Generation.BundleDir 'coworker-deploy-parser.exe')
}

function Get-CoworkerInstallInspection {
    param(
        [Parameter(Mandatory)] [pscustomobject] $Layout,
        [Parameter(Mandatory)] [string] $ParserPath
    )
    if (-not (Test-Path -LiteralPath $Layout.IncumbentEnvPath -PathType Leaf)) {
        throw "Incumbent env file not found at $($Layout.IncumbentEnvPath). Configure the incumbent keeper first."
    }
    $entries = Read-DotenvEntries -EnvFilePath $Layout.IncumbentEnvPath -ParserPath $ParserPath
    Assert-DotenvNoCaseCollisions -Parsed ([pscustomobject]@{ Entries = $entries }) -Source $Layout.IncumbentEnvPath

    $overrideKeys = Get-CoworkerEnvOverriddenKeyNames
    $overriddenCount = @($overrideKeys | Where-Object { $entries.ContainsKey($_) }).Count
    $risks = @(Get-DotenvInheritanceRisks -Parsed ([pscustomobject]@{ Entries = $entries }) -OverriddenKeys $overrideKeys |
        ForEach-Object { [pscustomobject]@{ Key = [string]$_.Key; Category = [string]$_.Category } } |
        Sort-Object Key)

    $incumbentWorkDir = ''
    $incumbentAppPort = ''
    foreach ($key in $entries.Keys) {
        if ($key -ieq 'WORK_DIR') { $incumbentWorkDir = Get-CoworkerUsableWorkDir -Path ([string]$entries[$key]) }
        elseif ($key -ieq 'APP_PORT') { $incumbentAppPort = ([string]$entries[$key]).Trim() }
    }

    return [pscustomobject]@{
        EnvSha256          = (Get-FileHash -LiteralPath $Layout.IncumbentEnvPath -Algorithm SHA256).Hash.ToLowerInvariant()
        InheritedKeyCount  = [int]($entries.Count - $overriddenCount)
        OverriddenKeyCount = [int]$overriddenCount
        Risks              = $risks
        DefaultDatabasePath = (Get-CoworkerDefaultMainDatabasePath -Entries $entries)
        IncumbentWorkDir   = $incumbentWorkDir
        IncumbentAppPort   = $incumbentAppPort
    }
}

function Add-CoworkerReceiptFields {
    param(
        [Parameter(Mandatory)] [hashtable] $Receipt,
        [Parameter(Mandatory)] [hashtable] $Fields
    )
    $merged = @{}
    foreach ($key in $Receipt.Keys) { $merged[$key] = $Receipt[$key] }
    foreach ($key in $Fields.Keys) { $merged[$key] = $Fields[$key] }
    return $merged
}

function Get-CoworkerDatabaseDirectoryNames {
    param([Parameter(Mandatory)] [string] $DatabasePath)
    $directory = Split-Path -Path $DatabasePath -Parent
    return @(Get-ChildItem -LiteralPath $directory -File -Force -ErrorAction Stop | Sort-Object Name | ForEach-Object { [string]$_.Name })
}

# Location validators for the guided install. Each returns the canonical value or throws with
# the rule it broke. Messages never print a value read from the incumbent .env.
function Assert-CoworkerIncumbentFolderChoice {
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Path,
        [Parameter(Mandatory)] [pscustomobject] $Layout,
        [Parameter(Mandatory)] [string] $ParserPath
    )
    $canonical = Assert-CoworkerLocationPath -Path $Path -Label 'Incumbent app folder'
    if (-not (Test-Path -LiteralPath $canonical -PathType Container)) {
        throw (New-CoworkerReasonException -Key 'loc.reason.incumbentNotFound' -Arguments @($canonical) -Message "Incumbent app folder not found at $canonical.")
    }
    $envPath = Join-Path $canonical '.env'
    if (-not (Test-Path -LiteralPath $envPath -PathType Leaf)) {
        throw (New-CoworkerReasonException -Key 'loc.reason.incumbentNoEnv' -Arguments @($canonical) -Message "Incumbent app folder $canonical has no .env file.")
    }

    $ownFolders = @(
        @{ Key = 'loc.reason.incumbentOverlapsAppRoot'; Path = $Layout.AppRoot; Message = 'Incumbent app folder overlaps the coworker app folder.' }
        @{ Key = 'loc.reason.incumbentOverlapsConfigRoot'; Path = $Layout.ConfigRoot; Message = 'Incumbent app folder overlaps the coworker data folder.' }
        @{ Key = 'loc.reason.incumbentOverlapsProtected'; Path = $script:CoworkerProtectedStateRoot; Message = 'Incumbent app folder overlaps the protected state folder.' }
    )
    foreach ($folder in $ownFolders) {
        if ($folder.Path -and -not (Test-CoworkerLocationsDisjoint -A $canonical -B $folder.Path)) {
            throw (New-CoworkerReasonException -Key $folder.Key -Message $folder.Message)
        }
    }

    $incumbentLayout = $Layout | Select-Object *
    $incumbentLayout.IncumbentAppRoot = $canonical
    $incumbentLayout.IncumbentEnvPath = $envPath
    $inspection = Get-CoworkerInstallInspection -Layout $incumbentLayout -ParserPath $ParserPath
    return [pscustomobject]@{ Path = $canonical; Inspection = $inspection }
}

function Assert-CoworkerMainDatabaseLocation {
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Path,
        [Parameter(Mandatory)] [pscustomobject] $Layout
    )
    Assert-CoworkerLocationPath -Path $Path -Label 'Main database path' | Out-Null
    $canonical = Assert-CoworkerMainDatabaseChoice -Path $Path -Layout $Layout
    foreach ($ownRoot in @($Layout.AppRoot, $Layout.ConfigRoot, $script:CoworkerProtectedStateRoot)) {
        if (Test-CoworkerLocationWithin -Child $canonical -Parent $ownRoot) {
            throw (New-CoworkerReasonException -Key 'loc.reason.mainInsideOwn' `
                    -Message 'The Main database must not be inside the coworker''s own folders.')
        }
    }
    # The Main database folder is checked against the coworker folders in both directions: a coworker folder
    # inside it is an overlap, as the choice validators for those folders report.
    $mainFolder = [IO.Path]::GetDirectoryName($canonical)
    $folderOverlaps = @(
        @{ Path = $Layout.AppRoot; Key = 'loc.reason.appOverlapsMainFolder'; Message = 'The coworker app folder overlaps the Main database folder.' }
        @{ Path = $Layout.ConfigRoot; Key = 'loc.reason.configOverlapsMainFolder'; Message = 'The coworker data folder overlaps the Main database folder.' }
    )
    foreach ($folder in $folderOverlaps) {
        if ($folder.Path -and -not (Test-CoworkerLocationsDisjoint -A $folder.Path -B $mainFolder)) {
            throw (New-CoworkerReasonException -Key $folder.Key -Message $folder.Message)
        }
    }
    return $canonical
}

function Assert-CoworkerAppRootChoice {
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Path,
        [Parameter(Mandatory)] [pscustomobject] $Layout,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $IncumbentWorkDir,
        [AllowEmptyString()] [string] $MainDatabasePath = ''
    )
    $canonical = Assert-CoworkerAppRootValue -Path $Path
    Assert-CoworkerDriveAvailable -Path $canonical
    $workDir = Get-CoworkerUsableWorkDir -Path $IncumbentWorkDir
    foreach ($incumbentRoot in @($Layout.IncumbentAppRoot, $workDir)) {
        if ($incumbentRoot -and -not (Test-CoworkerLocationsDisjoint -A $canonical -B $incumbentRoot)) {
            throw (New-CoworkerReasonException -Key 'loc.reason.appOverlapsIncumbent' -Message 'The coworker app folder overlaps the Main Keeper folder or its WORK_DIR.')
        }
    }
    if ($MainDatabasePath) {
        $mainFolder = [IO.Path]::GetDirectoryName($MainDatabasePath)
        if ($mainFolder -and -not (Test-CoworkerLocationsDisjoint -A $canonical -B $mainFolder)) {
            throw (New-CoworkerReasonException -Key 'loc.reason.appOverlapsMainFolder' -Message 'The coworker app folder overlaps the Main database folder.')
        }
    }
    if (-not (Test-CoworkerLocationsDisjoint -A $canonical -B $script:CoworkerProtectedStateRoot)) {
        throw (New-CoworkerReasonException -Key 'loc.reason.appOverlapsProtected' -Message 'The coworker app folder overlaps the protected state folder.')
    }
    Assert-CoworkerNoForeignOverwrite -AppRoot $canonical -ConfigRoot ''
    return $canonical
}

function Assert-CoworkerConfigRootChoice {
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Path,
        [Parameter(Mandatory)] [pscustomobject] $Layout,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $IncumbentWorkDir,
        [AllowEmptyString()] [string] $MainDatabasePath = ''
    )
    $canonical = Assert-CoworkerLocationPath -Path $Path -Label 'Coworker data folder'
    Assert-CoworkerDriveAvailable -Path $canonical
    if ((Test-Path -LiteralPath $canonical) -and -not (Test-Path -LiteralPath $canonical -PathType Container)) {
        throw (New-CoworkerReasonException -Key 'loc.reason.configRootNotFolder' -Message 'The coworker data folder path exists and is not a folder.')
    }

    $workDir = Get-CoworkerUsableWorkDir -Path $IncumbentWorkDir
    $ownFolders = @(
        @{ Key = 'loc.reason.configOverlapsAppRoot'; Path = $Layout.AppRoot; Message = 'The coworker data folder overlaps the coworker app folder.' }
        @{ Key = 'loc.reason.configOverlapsIncumbentApp'; Path = $Layout.IncumbentAppRoot; Message = 'The coworker data folder overlaps the incumbent app folder.' }
        @{ Key = 'loc.reason.configOverlapsWorkDir'; Path = $workDir; Message = 'The coworker data folder overlaps the incumbent WORK_DIR.' }
        @{ Key = 'loc.reason.configOverlapsProtected'; Path = $script:CoworkerProtectedStateRoot; Message = 'The coworker data folder overlaps the protected state folder.' }
    )
    if ($MainDatabasePath) {
        $mainFolder = [IO.Path]::GetDirectoryName($MainDatabasePath)
        if ($mainFolder -and -not (Test-CoworkerLocationsDisjoint -A $canonical -B $mainFolder)) {
            throw (New-CoworkerReasonException -Key 'loc.reason.configOverlapsMainFolder' -Message 'The coworker data folder overlaps the Main database folder.')
        }
    }
    foreach ($folder in $ownFolders) {
        if ($folder.Path -and -not (Test-CoworkerLocationsDisjoint -A $canonical -B $folder.Path)) {
            throw (New-CoworkerReasonException -Key $folder.Key -Message $folder.Message)
        }
    }
    Assert-CoworkerNoForeignOverwrite -AppRoot '' -ConfigRoot $canonical
    return $canonical
}

# Re-runs the four location validators on the resolved layout. The snapshot calls it at review and
# under the lock, so a change to the incumbent folder, the Main database or the coworker folders
# since the answer refuses before any write.
function Assert-CoworkerInstallLocations {
    param(
        [Parameter(Mandatory)] [pscustomobject] $Layout,
        [Parameter(Mandatory)] [string] $MainDatabasePath,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $IncumbentWorkDir,
        [Parameter(Mandatory)] [string] $ParserPath
    )
    Assert-CoworkerIncumbentFolderChoice -Path $Layout.IncumbentAppRoot -Layout $Layout -ParserPath $ParserPath | Out-Null
    Assert-CoworkerAppRootChoice -Path $Layout.AppRoot -Layout $Layout -IncumbentWorkDir $IncumbentWorkDir -MainDatabasePath $MainDatabasePath | Out-Null
    Assert-CoworkerMainDatabaseLocation -Path $MainDatabasePath -Layout $Layout | Out-Null
    Assert-CoworkerConfigRootChoice -Path $Layout.ConfigRoot -Layout $Layout -IncumbentWorkDir $IncumbentWorkDir -MainDatabasePath $MainDatabasePath | Out-Null
}

function Test-CoworkerPortListener {
    param([int] $Port)
    return [bool](Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue)
}

function Assert-CoworkerInstallDestination {
    param(
        [Parameter(Mandatory)] [pscustomobject] $Layout,
        [Parameter(Mandatory)] [string] $MainDatabasePath,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $IncumbentWorkDir,
        [Parameter(Mandatory)] [string] $IncumbentAppPort,
        [switch] $ShowWarnings
    )
    $copyBudget = Get-CoworkerMainCopyBudgetBytes -DatabasePath $MainDatabasePath
    # The install backup lands on the state root; on the same volume it spends the same free space as sync staging.
    $requiredBytes = if (Test-CoworkerSameDriveRoot -Left $Layout.ConfigRoot -Right $script:CoworkerProtectedStateRoot) { $copyBudget * 2 } else { $copyBudget }
    $freeBytes = Get-CoworkerAvailableFreeBytes -Path $Layout.ConfigRoot
    $freeBytesKnown = ($null -ne $freeBytes)
    $portInUse = [bool](Test-CoworkerPortListener -Port $Layout.Port)

    $destination = Test-CoworkerDestination -AppRoot $Layout.AppRoot -ConfigRoot $Layout.ConfigRoot `
        -MainSqlitePath $MainDatabasePath -IncumbentAppRoot $Layout.IncumbentAppRoot -IncumbentWorkDir $IncumbentWorkDir `
        -IncumbentAppPort $IncumbentAppPort -CoworkerPort $Layout.Port `
        -PortInUse $portInUse -FreeBytes ([long]$freeBytes) -RequiredBytes $requiredBytes -FreeBytesKnown $freeBytesKnown `
        -ExtraIncumbentRoots @([IO.Path]::GetDirectoryName($MainDatabasePath))
    if (-not $destination.Ok) {
        $details = (@($destination.Failures) | ForEach-Object { "  - $_" }) -join "`n"
        throw "Destination preflight failed; nothing was created:`n$details"
    }
    if ($ShowWarnings) {
        foreach ($warning in @($destination.Warnings | Where-Object { $_.Key -in @('loc.warn.freeSpace', 'loc.warn.freeSpaceUnknown') })) {
            Write-CoworkerText -Key 'loc.warning' -Arguments @(Get-CoworkerSanitizedText -Text (Get-CoworkerLocationWarningText -Warning $warning)) -Color 'Yellow'
        }
    }
}

# Boundary: one ACL fingerprint (SDDL hash) for a path, or 'Absent'.
function Get-CoworkerPathAclFingerprint {
    param([Parameter(Mandatory)] [string] $Path)
    if (-not (Test-Path -LiteralPath $Path)) { return 'Absent' }
    $sddl = [string](Get-Acl -LiteralPath $Path).Sddl
    return Get-CoworkerTextSha256 -Text $sddl
}

# Folder facts behind the Read approval: the direct file names and the folder ACL. One definition is
# used for the approval, the final review and the check under the lock.
function Get-CoworkerMainFolderFact {
    param([Parameter(Mandatory)] [string] $DatabasePath)
    $directory = Split-Path -Path $DatabasePath -Parent
    return [pscustomobject]@{
        Directory = $directory
        Names     = @(Get-CoworkerDatabaseDirectoryNames -DatabasePath $DatabasePath)
        Acl       = Get-CoworkerPathAclFingerprint -Path $directory
    }
}

# Exact comparison: the listing and ACL the operator approved must equal what the host holds now.
function Assert-CoworkerMainFolderUnchanged {
    param([Parameter(Mandatory)] [pscustomobject] $Approved, [Parameter(Mandatory)] [pscustomobject] $Current)
    $approvedNames = @($Approved.Names) -join "`n"
    $currentNames = @($Current.Names) -join "`n"
    if ($Approved.Directory -cne $Current.Directory -or $approvedNames -cne $currentNames -or $Approved.Acl -cne $Current.Acl) {
        throw (Get-CoworkerText -Key 'guided.readChanged')
    }
}

# Non-secret facts the approval rests on. Recomputed under the lock; any difference
# from the reviewed fingerprint means the approval is stale.
function Get-CoworkerInstallSnapshot {
    param(
        [Parameter(Mandatory)] [pscustomobject] $Layout,
        [Parameter(Mandatory)] [pscustomobject] $Generation,
        [Parameter(Mandatory)] [pscustomobject] $Status,
        [Parameter(Mandatory)] [pscustomobject] $Inspection,
        [Parameter(Mandatory)] [string] $MainDatabasePath,
        [Parameter(Mandatory)] [pscustomobject] $MainFolderApproved,
        [Parameter(Mandatory)] [string] $ScopeCanonical,
        [Parameter(Mandatory)] [string] $PricingModel
    )
    # The resolved locations must still validate; a change since the answer refuses here.
    Assert-CoworkerInstallLocations -Layout $Layout -MainDatabasePath $MainDatabasePath `
        -IncumbentWorkDir $Inspection.IncumbentWorkDir -ParserPath (Get-CoworkerBundledParserPath -Generation $Generation)
    # The folder listing and ACL shown at the Read approval must still hold; a change refuses here.
    $mainFolderNow = Get-CoworkerMainFolderFact -DatabasePath $MainDatabasePath
    Assert-CoworkerMainFolderUnchanged -Approved $MainFolderApproved -Current $mainFolderNow
    return [ordered]@{
        PackageTag              = $Generation.Tag
        PackageSha256           = $Generation.PackageSha256
        IncumbentAppRoot        = $Layout.IncumbentAppRoot
        IncumbentAppRootPhysical = Get-CoworkerPhysicalPath -Path $Layout.IncumbentAppRoot
        IncumbentEnvPath        = $Layout.IncumbentEnvPath
        IncumbentWorkDir        = $Inspection.IncumbentWorkDir
        State                   = $Status.State
        ServiceState            = $Status.ServiceState
        TrustState              = $Status.TrustState
        AppInstalled            = [bool]$Status.AppInstalled
        JournalState            = $Status.JournalState
        ReceiptState            = $Status.ReceiptState
        RetainedNames           = @($Status.RetainedNames)
        IncumbentEnvSha256      = $Inspection.EnvSha256
        InheritedKeyCount       = $Inspection.InheritedKeyCount
        InheritedRiskKeys       = @($Inspection.Risks | ForEach-Object { "$($_.Key)|$($_.Category)" })
        MainDatabasePath        = $MainDatabasePath
        MainDatabaseFolderNames = @($mainFolderNow.Names)
        MainDatabaseFolderAcl   = $mainFolderNow.Acl
        NetworkScope            = $ScopeCanonical
        PricingModel            = $PricingModel
        Port                    = $Layout.Port
        AppRoot                 = $Layout.AppRoot
        ConfigRoot              = $Layout.ConfigRoot
    }
}

function Get-CoworkerSnapshotFingerprint {
    param([Parameter(Mandatory)] $Snapshot)
    return Get-CoworkerTextSha256 -Text (ConvertTo-Json -InputObject $Snapshot -Depth 8 -Compress)
}

# ---------------------------------------------------------------------------
# Pricing probe. The management key is used only as a bearer header and is released
# as soon as the request returns. A structurally valid answer passes with the shared
# validator's warnings; a transport or shape failure blocks.
# ---------------------------------------------------------------------------

function Invoke-CoworkerPricingProbe {
    param(
        [Parameter(Mandatory)] [string] $BaseUrl,
        [Parameter(Mandatory)] [string] $Model,
        [Parameter(Mandatory)] [securestring] $ManagementKey
    )
    if ($Model -cnotmatch $script:ManagerPricingModelPattern) {
        return [pscustomobject]@{ Ok = $false; Failure = (Get-CoworkerText -Key 'pricing.modelInvalid'); Warnings = @(); Revision = '' }
    }
    $token = Convert-CoworkerSecureToPlain -Secure $ManagementKey
    try {
        $response = Invoke-CreditManagerPricingRequest -BaseUrl $BaseUrl -BearerToken $token -Model $Model
    }
    catch {
        return [pscustomobject]@{ Ok = $false; Failure = $_.Exception.Message; Warnings = @(); Revision = '' }
    }
    finally {
        $token = $null
    }
    $verdict = Test-CreditManagerEffectivePricing -Response $response -Model $Model
    return [pscustomobject]@{
        Ok       = [bool]$verdict.Ok
        Failure  = [string]$verdict.Failure
        Warnings = @($verdict.Warnings)
        Revision = if ($verdict.Ok) { [string]$response.revision } else { '' }
    }
}

function Write-CoworkerPricingVerdict {
    param([Parameter(Mandatory)] [pscustomobject] $Verdict)
    if (-not $Verdict.Ok) {
        Write-CoworkerText -Key 'pricing.fail' -Arguments @((Get-CoworkerSanitizedText -Text $Verdict.Failure)) -Color 'Red'
        return
    }
    foreach ($warning in $Verdict.Warnings) { Write-CoworkerText -Key 'pricing.warn' -Arguments @($warning) -Color 'Yellow' }
    Write-CoworkerText -Key 'pricing.pass' -Arguments @($Verdict.Revision) -Color 'Green'
}

function Read-CoworkerPricingModel {
    $model = Read-CoworkerLine -Prompt (Get-CoworkerText -Key 'pricing.modelPrompt')
    if ($model -eq '') { $model = 'low' }
    if ($model -cnotmatch $script:ManagerPricingModelPattern) {
        throw (Get-CoworkerText -Key 'pricing.modelInvalid')
    }
    return $model
}

# ---------------------------------------------------------------------------
# Nested tool boundaries. Output is captured and sanitized; the controller prints a
# count and sanitized failures, never raw tool output.
# ---------------------------------------------------------------------------

# Runs the packaged installer with bound arguments. The installer's own failure is
# rethrown with a sanitized message; its captured output is never displayed.
function Invoke-CoworkerInstallScript {
    param(
        [Parameter(Mandatory)] [string] $ScriptPath,
        [Parameter(Mandatory)] [hashtable] $Arguments,
        [AllowEmptyCollection()] [string[]] $Secrets = @()
    )
    $captured = [System.Collections.Generic.List[string]]::new()
    try {
        & $ScriptPath @Arguments *>&1 | ForEach-Object { $captured.Add((Get-CoworkerSanitizedText -Text ([string]$_) -Secrets $Secrets)) }
    }
    catch {
        $message = Get-CoworkerSanitizedText -Text $_.Exception.Message -Secrets $Secrets
        throw "install script failed: $message"
    }
    return , $captured.ToArray()
}

# Runs the packaged deployment gate from the verified bundle. Returns the exit code and
# sanitized output lines; output is summarized by the caller.
function Invoke-CoworkerKeeperGate {
    param(
        [Parameter(Mandatory)] [string] $BundleDir,
        [Parameter(Mandatory)] [string] $Model
    )
    $global:LASTEXITCODE = 0
    $captured = [System.Collections.Generic.List[string]]::new()
    try {
        & (Join-Path $BundleDir 'Test-CoworkerKeeperDeployment.ps1') -PricingModel $Model *>&1 | ForEach-Object { $captured.Add((Get-CoworkerSanitizedText -Text ([string]$_))) }
    }
    catch {
        $captured.Add((Get-CoworkerSanitizedText -Text $_.Exception.Message))
        $global:LASTEXITCODE = 1
    }
    return [pscustomobject]@{ ExitCode = [int]$global:LASTEXITCODE; Output = $captured.ToArray() }
}

function Write-CoworkerGateSummary {
    param([Parameter(Mandatory)] [pscustomobject] $Gate)
    $passLines = @($Gate.Output | Where-Object { $_ -cmatch '\A\s*PASS\s' }).Count
    $warnLines = @($Gate.Output | Where-Object { $_ -cmatch '\A\s*WARN\s' })
    $failLines = @($Gate.Output | Where-Object { $_ -cmatch '\A\s*FAIL\s' })
    foreach ($warning in $warnLines) { Write-Host "  $warning" -ForegroundColor Yellow }
    foreach ($failure in $failLines) { Write-Host "  $failure" -ForegroundColor Red }
    if ($Gate.ExitCode -eq 0) {
        Write-CoworkerText -Key 'verify.gatePass' -Arguments @($passLines) -Color 'Green'
    }
    else {
        Write-CoworkerText -Key 'verify.gateFail' -Arguments @($Gate.ExitCode) -Color 'Red'
    }
}

# ---------------------------------------------------------------------------
# Post-change verification. Trust is proven first. Only then does readiness wait,
# the bundled gate run, and exposure check. External checks are always listed pending.
# ---------------------------------------------------------------------------

function Invoke-CoworkerVerificationRun {
    param(
        [Parameter(Mandatory)] [pscustomobject] $Package,
        [Parameter(Mandatory)] [pscustomobject] $Generation,
        [Parameter(Mandatory)] [pscustomobject] $Layout,
        [Parameter(Mandatory)] [string] $Model,
        [int] $ReadinessTimeoutSeconds = 90,
        # Runs the gate and parser from this verified bundle when the checked generation differs
        # (a restored release): its own scripts and parser never run.
        [pscustomobject] $GateGeneration = $null
    )
    $runtimeGeneration = if ($null -ne $GateGeneration) { $GateGeneration } else { $Generation }
    $identity = Get-CoworkerInstalledKeeperIdentity -Layout $Layout
    $trust = Test-CoworkerInstalledKeeperTrust -Identity $identity -Generation $Generation -Layout $Layout
    if (-not $trust.Trusted) {
        Write-CoworkerText -Key 'verify.untrusted' -Arguments @((Get-CoworkerText -Key $trust.ReasonKey)) -Color 'Red'
        return [pscustomobject]@{ Passed = $false; Trusted = $false; ReadinessPassed = $false; GatePassed = $false; ExposureClear = $false }
    }
    Write-CoworkerText -Key 'verify.trustOk' -Arguments @((Get-CoworkerText -Key $trust.ReasonKey)) -Color 'Green'

    $readinessPassed = $true
    try {
        $urls = Get-CoworkerHealthUrls -ParserPath (Get-CoworkerBundledParserPath -Generation $runtimeGeneration)
        Wait-HealthyEndpoint -Url $urls.Readyz -Label 'Coworker readiness' -TimeoutSeconds $ReadinessTimeoutSeconds | Out-Null
        Write-CoworkerText -Key 'verify.ready' -Color 'Green'
    }
    catch {
        $readinessPassed = $false
        Write-CoworkerText -Key 'verify.notReady' -Arguments @((Get-CoworkerSanitizedText -Text $_.Exception.Message)) -Color 'Red'
    }

    $gate = Invoke-CoworkerKeeperGate -BundleDir $runtimeGeneration.BundleDir -Model $Model
    Write-CoworkerGateSummary -Gate $gate
    $gatePassed = ($gate.ExitCode -eq 0)

    $exposureClear = $false
    try {
        $approved = Read-CoworkerProtectedNetworkScope
        if ($null -eq $approved) { throw 'no approved network scope is persisted' }
        $ownRule = Get-NetFirewallRule -Name $Layout.FirewallRuleName -ErrorAction SilentlyContinue
        $exposureClear = [bool]($ownRule -and (Test-CoworkerOwnedFirewallRuleCorrect -Rule $ownRule -Port $Layout.Port -Scope $approved.Canonical))
        $foreignSummary = Get-CoworkerForeignExposureNotice -Port $Layout.Port -AllowedRemoteAddress $approved.Canonical
        if ($foreignSummary) { Write-CoworkerText -Key 'guided.exposureWarn' -Arguments @($foreignSummary) -Color 'Yellow' }
        if ($exposureClear) { Write-CoworkerText -Key 'verify.exposurePass' -Arguments @($approved.Canonical) -Color 'Green' }
        else { Write-CoworkerText -Key 'verify.exposureFail' -Color 'Red' }
    }
    catch {
        Write-CoworkerText -Key 'verify.exposureFail' -Color 'Red'
    }

    $passed = $readinessPassed -and $gatePassed -and $exposureClear
    if ($passed) { Write-CoworkerText -Key 'verify.automatedOk' -Color 'Green' }
    else { Write-CoworkerText -Key 'verify.automatedNo' -Color 'Red' }
    Write-CoworkerText -Key 'pending.header' -Color 'Yellow'
    Write-Host "  - $(Get-CoworkerText -Key 'pending.items')" -ForegroundColor Yellow
    return [pscustomobject]@{ Passed = $passed; Trusted = $true; ReadinessPassed = $readinessPassed; GatePassed = $gatePassed; ExposureClear = $exposureClear }
}

# ---------------------------------------------------------------------------
# Operations. Each returns one ExitCode. Cancel before any change returns 0.
# ---------------------------------------------------------------------------

function Invoke-CoworkerPricingOperation {
    try {
        $model = Read-CoworkerPricingModel
        Write-CoworkerText -Key 'secret.keyNote'
        $key = Read-CoworkerSecret -Prompt (Get-CoworkerText -Key 'secret.keyPrompt')
        $verdict = Invoke-CoworkerPricingProbe -BaseUrl $script:ManagerCreditManagerBaseUrl -Model $model -ManagementKey $key
        Write-CoworkerPricingVerdict -Verdict $verdict
        if ($verdict.Ok) { return 0 }
        return 3
    }
    catch [System.OperationCanceledException] {
        Write-CoworkerText -Key 'op.canceled' -Color 'Yellow'
        return 0
    }
}

function Invoke-CoworkerVerifyOperation {
    param([Parameter(Mandatory)] [pscustomobject] $Package, [Parameter(Mandatory)] [pscustomobject] $Generation, [Parameter(Mandatory)] [pscustomobject] $Layout)
    try {
        $model = Read-CoworkerPricingModel
    }
    catch [System.OperationCanceledException] {
        Write-CoworkerText -Key 'op.canceled' -Color 'Yellow'
        return 0
    }
    Enter-CoworkerOperationLock
    try {
        $result = Invoke-CoworkerVerificationRun -Package $Package -Generation $Generation -Layout $Layout -Model $model -ReadinessTimeoutSeconds 30
    }
    finally {
        Exit-CoworkerOperationLock
    }
    if ($result.Passed) { return 0 }
    return 3
}

function Invoke-CoworkerScopeAdoptionOperation {
    param(
        [Parameter(Mandatory)] [pscustomobject] $Layout,
        [Parameter(Mandatory)] [pscustomobject] $Candidate
    )
    $scope = $Candidate.Scope
    Write-Host (Get-CoworkerText -Key 'adopt.summary' -Arguments @($scope.Canonical, $scope.RangeCount, $scope.Count))
    try {
        Read-CoworkerApproval -Question (Get-CoworkerText -Key 'adopt.question')
    }
    catch [System.OperationCanceledException] {
        Write-CoworkerText -Key 'op.canceled' -Color 'Yellow'
        return 0
    }
    Enter-CoworkerOperationLock
    try {
        $fresh = Get-CoworkerAdoptionCandidateForLayout -Layout $Layout
        if (-not $fresh.Ok -or $fresh.Scope.Canonical -cne $scope.Canonical) {
            Write-CoworkerText -Key 'adopt.changed' -Color 'Red'
            return 1
        }
        Save-CoworkerProtectedNetworkScope -Scope $scope | Out-Null
    }
    finally {
        Exit-CoworkerOperationLock
    }
    Write-CoworkerText -Key 'adopt.done' -Arguments @($scope.Canonical) -Color 'Green'
    return 0
}

# ---------------------------------------------------------------------------
# Maintenance gate. Upgrade and rollback need a tested release pair that names the other
# release; an untested or missing pair blocks them before any prompt. Journal-directed
# recovery needs no pair when the installed files match this package (same generation).
# ---------------------------------------------------------------------------

function Get-CoworkerMaintenanceAvailability {
    param(
        [Parameter(Mandatory)] [pscustomobject] $Status,
        [Parameter(Mandatory)] [ValidateSet('upgrade', 'rollback', 'recover')] [string] $Action,
        [AllowEmptyString()] [string] $CurrentTag = ''
    )
    $stateReason = Get-CoworkerText -Key 'menu.notApplicable' -Arguments @($Status.State)
    if ($Action -eq 'recover') {
        if ($Status.JournalState -eq 'Present') { return [pscustomobject]@{ Enabled = $true; Reason = '' } }
        return [pscustomobject]@{ Enabled = $false; Reason = $stateReason }
    }
    if ($Status.JournalState -ne 'None') {
        return [pscustomobject]@{ Enabled = $false; Reason = (Get-CoworkerText -Key 'maint.interrupted') }
    }
    if ($Action -eq 'upgrade') {
        if (-not ($Status.ServiceState -eq 'Present' -and $Status.AppInstalled -and $Status.ServiceRunning)) {
            return [pscustomobject]@{ Enabled = $false; Reason = $stateReason }
        }
        if ($Status.TrustState -eq 'Trusted') {
            return [pscustomobject]@{ Enabled = $false; Reason = (Get-CoworkerText -Key 'maint.alreadyCurrent') }
        }
    }
    elseif ($Status.State -ne 'Running') {
        return [pscustomobject]@{ Enabled = $false; Reason = $stateReason }
    }
    if (@(Get-CoworkerPairsForTarget -Tag $CurrentTag).Count -eq 0) {
        return [pscustomobject]@{ Enabled = $false; Reason = (Get-CoworkerText -Key 'maint.noTestedPair') }
    }
    return [pscustomobject]@{ Enabled = $true; Reason = '' }
}

# ---------------------------------------------------------------------------
# Removal. Runs the packaged Uninstall script from outside the app and config folders.
# Offered only when the install is proven by the trusted identity and no journal is
# pending. A scope conflict does not block removal. Settings and data are kept unless
# PURGE is typed; the purge has its own typed step before the final REMOVE.
# ---------------------------------------------------------------------------

function Get-CoworkerRemovalAvailability {
    param([Parameter(Mandatory)] [pscustomobject] $Status)
    if ($Status.JournalState -eq 'Present') {
        return [pscustomobject]@{ Enabled = $false; Reason = (Get-CoworkerText -Key 'remove.journalPending') }
    }
    if ($Status.ReceiptState -eq 'removing') {
        if ($Status.JournalState -eq 'None' -and $Status.RemovalOwnership -eq 'Proven') {
            return [pscustomobject]@{ Enabled = $true; Reason = '' }
        }
        return [pscustomobject]@{ Enabled = $false; Reason = (Get-CoworkerText -Key 'remove.unprovenResume') }
    }
    $proven = ($Status.JournalState -eq 'None') -and ($Status.ServiceState -eq 'Present') -and $Status.AppInstalled -and
        ($Status.TrustState -eq 'Trusted') -and ($Status.ReceiptState -notin @('intent', 'Invalid'))
    if ($proven) { return [pscustomobject]@{ Enabled = $true; Reason = '' } }
    return [pscustomobject]@{ Enabled = $false; Reason = (Get-CoworkerText -Key 'menu.notApplicable' -Arguments @($Status.State)) }
}

# Covers only the facts the approval rests on. Scope state is deliberately excluded.
function Get-CoworkerRemovalFingerprint {
    param(
        [Parameter(Mandatory)] [pscustomobject] $Status,
        [Parameter(Mandatory)] [bool] $PurgeRequested
    )
    $facts = @(
        $Status.ServiceState, $Status.ServiceRunning, $Status.AppInstalled, $Status.TrustState,
        $Status.JournalState, $Status.ReceiptState, $Status.RemovalOwnership, (@($Status.RetainedNames) -join ','), $PurgeRequested
    ) -join '|'
    return Get-CoworkerTextSha256 -Text $facts
}

function Assert-CoworkerRemovalScriptLocation {
    param(
        [Parameter(Mandatory)] [pscustomobject] $Layout,
        [Parameter(Mandatory)] [string] $BundleDir
    )
    $bundle = ConvertTo-CoworkerComparablePath $BundleDir
    foreach ($protectedRoot in @($Layout.AppRoot, $Layout.ConfigRoot)) {
        if ($bundle -eq (ConvertTo-CoworkerComparablePath $protectedRoot) -or (Test-CoworkerPathWithin -Child $BundleDir -Parent $protectedRoot)) {
            throw (Get-CoworkerText -Key 'remove.locationUnsafe')
        }
    }
}

# Runs the packaged uninstall script. Its structured outcome is the only success evidence;
# messages are sanitized and returned for display. Zero or several outcomes are unverified.
function Invoke-CoworkerUninstallScript {
    param(
        [Parameter(Mandatory)] [string] $ScriptPath,
        [Parameter(Mandatory)] [hashtable] $Arguments
    )
    $lines = [System.Collections.Generic.List[string]]::new()
    $outcomes = [System.Collections.Generic.List[object]]::new()
    & $ScriptPath @Arguments *>&1 | ForEach-Object {
        $names = @($_.PSObject.Properties.Name)
        if ($_ -is [pscustomobject] -and $names -contains 'Schema' -and $names -contains 'Outcome') { $outcomes.Add($_) }
        else { $lines.Add((Get-CoworkerSanitizedText -Text ([string]$_))) }
    }
    $outcome = if ($outcomes.Count -eq 1) { $outcomes[0] } else { $null }
    return [pscustomobject]@{ Outcome = $outcome; Lines = $lines.ToArray() }
}

function Write-CoworkerRemovalReport {
    param([Parameter(Mandatory)] [pscustomobject] $Outcome)
    $unresolved = @($Outcome.AclUnresolved)
    if ($unresolved.Count -gt 0) {
        Write-CoworkerText -Key 'remove.reportAcl' -Arguments @($unresolved.Count, ($unresolved -join ', ')) -Color 'Yellow'
    }
    else { Write-CoworkerText -Key 'remove.reportAclNone' -Color 'Green' }
    $credentialsState = if ($Outcome.CredentialsRetained) { 'Retained' } else { 'Absent' }
    Write-CoworkerText -Key 'remove.reportCredentials' -Arguments @($credentialsState, [string]$Outcome.CredentialsPath)
    $pluginFiles = @($Outcome.PluginFilesRemaining)
    $pluginText = '-'
    if ($pluginFiles.Count -gt 0) { $pluginText = $pluginFiles -join ', ' }
    Write-CoworkerText -Key 'remove.reportPlugin' -Arguments @($pluginText)
    Write-CoworkerText -Key 'remove.reportVersions' -Arguments @([string]$Outcome.VersionsState)
    $remaining = @($Outcome.AppRootRemaining)
    $remainingText = '-'
    if ($remaining.Count -gt 0) { $remainingText = $remaining -join ', ' }
    Write-CoworkerText -Key 'remove.reportAppRoot' -Arguments @([string]$Outcome.AppRootState, $remainingText)
    Write-CoworkerText -Key 'remove.reportConfig' -Arguments @([string]$Outcome.ConfigRootState)
}

# Main Keeper health is derived from the incumbent env the way the keeper serves it. Anything that
# cannot be derived or probed is unverifiable, and unverifiable is never reported as healthy.
function Get-CoworkerMainHealthUrl {
    param([Parameter(Mandatory)] $Entries)
    $port = ''
    $base = ''
    foreach ($key in $Entries.Keys) {
        if ($key -ieq 'APP_PORT') { $port = ([string]$Entries[$key]).Trim() }
        elseif ($key -ieq 'APP_BASE_PATH') { $base = ([string]$Entries[$key]).Trim() }
    }
    if ($port -notmatch '^\d{1,5}$' -or [int]$port -lt 1 -or [int]$port -gt 65535) {
        throw 'Main APP_PORT is missing or invalid, so Main health cannot be derived.'
    }
    if ($base -and -not $base.StartsWith('/')) {
        throw 'Main APP_BASE_PATH is relative, so Main health cannot be derived.'
    }
    $cleanBase = ''
    if ($base) { $cleanBase = (ConvertTo-GoCleanPath $base).TrimEnd('/') }
    return "http://127.0.0.1:$([int]$port)" + (Join-UrlPathSegments -BasePath $cleanBase -Suffix 'healthz')
}

function Invoke-CoworkerMainHealthProbe {
    param([Parameter(Mandatory)] [string] $Url)
    try {
        return [int](Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 5 -MaximumRedirection 0).StatusCode
    }
    catch {
        $response = $_.Exception.Response
        if ($null -ne $response) { return [int]$response.StatusCode }
        throw
    }
}

function Get-CoworkerMainHealthCheck {
    param(
        [Parameter(Mandatory)] [pscustomobject] $Layout,
        [Parameter(Mandatory)] [pscustomobject] $Generation
    )
    try {
        $entries = Read-DotenvEntries -EnvFilePath $Layout.IncumbentEnvPath -ParserPath (Get-CoworkerBundledParserPath -Generation $Generation)
        $url = Get-CoworkerMainHealthUrl -Entries $entries
        $statusCode = Invoke-CoworkerMainHealthProbe -Url $url
    }
    catch {
        return [pscustomobject]@{ Ok = $false; Detail = (Get-CoworkerSanitizedText -Text $_.Exception.Message) }
    }
    return [pscustomobject]@{ Ok = ($statusCode -eq 200); Detail = "HTTP $statusCode" }
}

function Read-CoworkerTypedWord {
    param(
        [Parameter(Mandatory)] [string] $Word,
        [Parameter(Mandatory)] [string] $Question
    )
    for ($attempt = 1; $attempt -le $script:ManagerMaxPromptAttempts; $attempt++) {
        $answer = Read-CoworkerLine -Prompt $Question
        if ($answer -ceq $Word) { return }
        Write-CoworkerText -Key 'prompt.typedInvalid' -Arguments @($Word) -Color 'Yellow'
    }
    throw [System.OperationCanceledException]::new((Get-CoworkerText -Key 'prompt.noApproval'))
}

function Invoke-CoworkerRemovalOperation {
    param(
        [Parameter(Mandatory)] [pscustomobject] $Generation,
        [Parameter(Mandatory)] [pscustomobject] $Layout
    )
    $scriptPath = Join-Path $Generation.BundleDir $script:ManagerUninstallScriptName
    try {
        Assert-CoworkerRemovalScriptLocation -Layout $Layout -BundleDir $Generation.BundleDir
        if (-not (Test-Path -LiteralPath $scriptPath -PathType Leaf)) {
            throw (Get-CoworkerText -Key 'remove.scriptMissing' -Arguments @($scriptPath))
        }
        $reviewed = Get-CoworkerManagerStatus -Layout $Layout -Generation $Generation
        $availability = Get-CoworkerRemovalAvailability -Status $reviewed
        if (-not $availability.Enabled) { throw $availability.Reason }
    }
    catch {
        Write-CoworkerText -Key 'remove.refused' -Arguments @((Get-CoworkerSanitizedText -Text $_.Exception.Message)) -Color 'Red'
        return 1
    }

    try {
        Write-Host (Get-CoworkerText -Key 'remove.summary' -Arguments @($Layout.ServiceName))
        Write-CoworkerText -Key 'remove.keepsData'
        Write-CoworkerText -Key 'remove.purgeWarn' -Color 'Yellow'
        $purgeAnswer = Read-CoworkerLine -Prompt (Get-CoworkerText -Key 'remove.purgePrompt')
        $purgeRequested = ($purgeAnswer -ceq 'PURGE')
        Read-CoworkerTypedWord -Word 'REMOVE' -Question (Get-CoworkerText -Key 'remove.removeQ')
    }
    catch [System.OperationCanceledException] {
        Write-CoworkerText -Key 'op.canceled' -Color 'Yellow'
        return 0
    }
    # A removal in progress keeps the purge mode it started with, in both directions.
    if ($reviewed.ReceiptState -eq 'removing' -and [bool]$reviewed.ReceiptPurgeRequested -ne $purgeRequested) {
        Write-CoworkerText -Key 'remove.purgeMismatch' -Arguments @([string][bool]$reviewed.ReceiptPurgeRequested) -Color 'Red'
        return 1
    }

    $reviewedFingerprint = Get-CoworkerRemovalFingerprint -Status $reviewed -PurgeRequested $purgeRequested
    Write-CoworkerText -Key 'remove.fingerprint' -Arguments @($reviewedFingerprint.Substring(0, 16))

    Enter-CoworkerOperationLock
    try {
        $fresh = Get-CoworkerManagerStatus -Layout $Layout -Generation $Generation
        $freshFingerprint = Get-CoworkerRemovalFingerprint -Status $fresh -PurgeRequested $purgeRequested
        if ($freshFingerprint -cne $reviewedFingerprint -or -not (Get-CoworkerRemovalAvailability -Status $fresh).Enabled) {
            Write-CoworkerText -Key 'remove.changed' -Color 'Red'
            return 1
        }

        $arguments = @{ ParserPath = (Get-CoworkerBundledParserPath -Generation $Generation) }
        if ($purgeRequested) {
            $arguments['PurgeData'] = $true
            $arguments['ConfirmPurge'] = $true
        }
        try {
            $uninstallRun = Invoke-CoworkerUninstallScript -ScriptPath $scriptPath -Arguments $arguments
        }
        catch {
            $message = Get-CoworkerSanitizedText -Text $_.Exception.Message
            $afterFailure = Get-CoworkerManagerStatus -Layout $Layout -Generation $Generation
            if ((Get-CoworkerRemovalFingerprint -Status $afterFailure -PurgeRequested $purgeRequested) -ceq $reviewedFingerprint) {
                Write-CoworkerText -Key 'remove.refused' -Arguments @($message) -Color 'Red'
                return 1
            }
            Write-CoworkerText -Key 'remove.failed' -Arguments @($message) -Color 'Red'
            return 2
        }
    }
    finally {
        Exit-CoworkerOperationLock
    }

    foreach ($line in @($uninstallRun.Lines)) { Write-Host "  $line" }
    $outcome = $uninstallRun.Outcome
    $after = Get-CoworkerManagerStatus -Layout $Layout -Generation $Generation
    $mainHealth = Get-CoworkerMainHealthCheck -Layout $Layout -Generation $Generation
    $checks = [System.Collections.Generic.List[object]]::new()
    $checks.Add([pscustomobject]@{ Label = (Get-CoworkerText -Key 'remove.checkOutcome'); Passed = ($null -ne $outcome -and $outcome.Outcome -ceq 'Removed') })
    $checks.Add([pscustomobject]@{ Label = (Get-CoworkerText -Key 'remove.checkService'); Passed = ($after.ServiceState -eq 'Absent') })
    $checks.Add([pscustomobject]@{ Label = (Get-CoworkerText -Key 'remove.checkApp'); Passed = (-not $after.AppInstalled) })
    $checks.Add([pscustomobject]@{ Label = (Get-CoworkerText -Key 'remove.checkListener' -Arguments @($Layout.Port)); Passed = (-not (Test-CoworkerPortListener -Port $Layout.Port)) })
    $checks.Add([pscustomobject]@{ Label = (Get-CoworkerText -Key 'remove.checkAcl'); Passed = ($null -ne $outcome -and @($outcome.AclUnresolved).Count -eq 0) })
    $dataPresent = Test-Path -LiteralPath $Layout.ConfigRoot -PathType Container
    if ($purgeRequested) {
        $checks.Add([pscustomobject]@{ Label = (Get-CoworkerText -Key 'remove.checkPurged'); Passed = (-not $dataPresent) })
    }
    else {
        $checks.Add([pscustomobject]@{ Label = (Get-CoworkerText -Key 'remove.checkKept'); Passed = $dataPresent })
    }
    $checks.Add([pscustomobject]@{ Label = (Get-CoworkerText -Key 'remove.checkMain' -Arguments @($mainHealth.Detail)); Passed = [bool]$mainHealth.Ok })

    if ($null -eq $outcome) { Write-CoworkerText -Key 'remove.noOutcome' -Color 'Red' }
    else { Write-CoworkerRemovalReport -Outcome $outcome }

    $allPassed = $true
    foreach ($check in $checks) {
        if ($check.Passed) { Write-CoworkerText -Key 'remove.checkPass' -Arguments @($check.Label) -Color 'Green' }
        else {
            $allPassed = $false
            Write-CoworkerText -Key 'remove.checkFail' -Arguments @($check.Label) -Color 'Red'
        }
    }
    Write-CoworkerText -Key 'remove.pending' -Color 'Yellow'
    if ($allPassed) {
        Write-CoworkerText -Key 'remove.done' -Color 'Green'
        return 0
    }
    Write-CoworkerText -Key 'remove.notDone' -Color 'Red'
    return 2
}

# ---------------------------------------------------------------------------
# Release pairs and source proof. A pair names a source and a target release whose
# upgrade and reverse rollback passed the offline suite. The live list is empty; tests set
# $script:ManagerTestedReleasePairs to synthetic pairs. A release other than the verified
# package is proven by its own ZIP, a trusted checksum row and the launcher's checks, and its
# complete file inventory must match the installed files under the operation lock. Nothing
# inside any ZIP or installed folder runs here: only hashes and parser-free file reads.
# ---------------------------------------------------------------------------

$script:ManagerReleaseTagPattern = '\Av(?<major>0|[1-9]\d*)\.(?<minor>0|[1-9]\d*)\.(?<patch>0|[1-9]\d*)(?:-coworker-beta(?<beta>\d{2}))?\z'
$script:ManagerRequiredInventoryKeys = @(
    'cpa-usage-keeper.exe', 'coworker-deploy/coworker-deploy-parser.exe', 'coworker-deploy/WinSW-x64.exe'
) + @($script:CoworkerManagedScriptNames | ForEach-Object { "coworker-deploy/$_" })

# Release tags are compared by numeric core and beta number, never by text. Supported forms:
# vMAJOR.MINOR.PATCH and vMAJOR.MINOR.PATCH-coworker-betaNN (two digits). Anything else is refused.
function ConvertTo-CoworkerReleaseTagOrder {
    param([Parameter(Mandatory)] [string] $Tag)
    if ($Tag -cnotmatch $script:ManagerReleaseTagPattern) {
        throw (Get-CoworkerText -Key 'maint.tagUnsupported' -Arguments @($Tag))
    }
    $isBeta = [string]$Matches['beta'] -ne ''
    return [pscustomobject]@{
        Core   = [version]::new([int]$Matches['major'], [int]$Matches['minor'], [int]$Matches['patch'])
        IsBeta = $isBeta
        Beta   = if ($isBeta) { [int]$Matches['beta'] } else { 0 }
    }
}

function Compare-CoworkerReleaseTag {
    param([Parameter(Mandatory)] [string] $Left, [Parameter(Mandatory)] [string] $Right)
    $leftOrder = ConvertTo-CoworkerReleaseTagOrder -Tag $Left
    $rightOrder = ConvertTo-CoworkerReleaseTagOrder -Tag $Right
    if ($leftOrder.Core -ne $rightOrder.Core) { return [Math]::Sign($leftOrder.Core.CompareTo($rightOrder.Core)) }
    if ($leftOrder.IsBeta -and $rightOrder.IsBeta) { return [Math]::Sign($leftOrder.Beta - $rightOrder.Beta) }
    if ($leftOrder.IsBeta) { return -1 }
    if ($rightOrder.IsBeta) { return 1 }
    return 0
}

# A step may never enter a prerelease from a stable release. A stable release may follow a beta.
function Test-CoworkerReleaseChannelStep {
    param([Parameter(Mandatory)] [string] $Earlier, [Parameter(Mandatory)] [string] $Later)
    $earlierOrder = ConvertTo-CoworkerReleaseTagOrder -Tag $Earlier
    $laterOrder = ConvertTo-CoworkerReleaseTagOrder -Tag $Later
    return -not ((-not $earlierOrder.IsBeta) -and $laterOrder.IsBeta)
}

function Get-CoworkerPairsForTarget {
    param([AllowEmptyString()] [string] $Tag = '')
    if ([string]::IsNullOrEmpty($Tag)) { return @() }
    return @($script:ManagerTestedReleasePairs | Where-Object { $_.TargetTag -ceq $Tag })
}

function Find-CoworkerTestedPair {
    param(
        [Parameter(Mandatory)] [string] $SourceTag,
        [Parameter(Mandatory)] [string] $SourceKeeperSha256,
        [Parameter(Mandatory)] [string] $TargetTag
    )
    return (@($script:ManagerTestedReleasePairs | Where-Object {
                $_.SourceTag -ceq $SourceTag -and $_.SourceKeeperSha256 -ceq $SourceKeeperSha256 -and $_.TargetTag -ceq $TargetTag
            }) | Select-Object -First 1)
}

# Recovery may name either end of a pair: the journal's other release can be the source or the target.
function Find-CoworkerTestedPairEitherWay {
    param(
        [Parameter(Mandatory)] [string] $CurrentTag,
        [Parameter(Mandatory)] [string] $CurrentKeeperSha256,
        [Parameter(Mandatory)] [string] $OtherTag,
        [Parameter(Mandatory)] [string] $OtherKeeperSha256
    )
    $forward = Find-CoworkerTestedPair -SourceTag $OtherTag -SourceKeeperSha256 $OtherKeeperSha256 -TargetTag $CurrentTag
    if ($null -ne $forward) { return $forward }
    return (Find-CoworkerTestedPair -SourceTag $CurrentTag -SourceKeeperSha256 $CurrentKeeperSha256 -TargetTag $OtherTag)
}

function Get-CoworkerMaintenanceStagingRoot {
    New-CoworkerProtectedDirectory -Path $script:CoworkerProtectedStateRoot | Out-Null
    $root = Join-Path $script:CoworkerProtectedStateRoot 'maintenance-staging'
    New-Item -ItemType Directory -Path $root -Force | Out-Null
    return $root
}

# Boundary: the launcher's checks decide whether a ZIP is the approved release. The checksum
# row is required first, then the layout and pins, then extraction into a fresh folder.
function Get-CoworkerSourceRelease {
    param(
        [Parameter(Mandatory)] [string] $ZipPath,
        [Parameter(Mandatory)] [string] $ChecksumPath,
        [Parameter(Mandatory)] [string] $Tag,
        [Parameter(Mandatory)] [string] $StagingRoot
    )
    $sha256 = Assert-CoworkerArchiveChecksum -ArchivePath $ZipPath -ArchiveName (Split-Path -Leaf $ZipPath) -ChecksumPath $ChecksumPath
    Get-CoworkerZipEvidence -ZipPath $ZipPath -Tag $Tag | Out-Null
    $stagingDirectory = Join-Path $StagingRoot ([guid]::NewGuid().ToString('N'))
    try {
        Expand-CoworkerVerifiedArchive -ZipPath $ZipPath -Destination $stagingDirectory | Out-Null
        $packageRoot = Join-Path $stagingDirectory (Get-CoworkerTopDirectoryName -Tag $Tag)
        $evidence = Get-CoworkerPackageEvidence -PackageRoot $packageRoot -Tag $Tag
    }
    catch {
        Remove-Item -LiteralPath $stagingDirectory -Recurse -Force -ErrorAction SilentlyContinue
        throw
    }
    $keeper = @($evidence.Inventory | Where-Object { $_.RelativePath -ceq $script:ManagerKeeperBinaryName })
    if ($keeper.Count -ne 1) { throw (Get-CoworkerText -Key 'maint.sourceNoKeeper') }
    return [pscustomobject]@{
        Tag              = $Tag
        Sha256           = $sha256
        ZipPath          = $ZipPath
        StagingDirectory = $stagingDirectory
        Root             = $packageRoot
        BundleDir        = (Join-Path $packageRoot 'coworker-deploy')
        Generation       = [string]$evidence.Generation
        KeeperSha256     = [string]$keeper[0].Sha256
        WinSwSha256      = [string]$evidence.Pins.WinSWSha256
        Inventory        = $evidence.Inventory
    }
}

function Remove-CoworkerSourceRelease {
    param([AllowNull()] [pscustomobject] $Release)
    if ($null -ne $Release -and (Test-Path -LiteralPath $Release.StagingDirectory)) {
        Remove-Item -LiteralPath $Release.StagingDirectory -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Read-CoworkerSourceRelease {
    param(
        [Parameter(Mandatory)] [string] $Tag,
        [Parameter(Mandatory)] [string] $StagingRoot
    )
    $zipPath = Read-CoworkerRequiredLine -Prompt (Get-CoworkerText -Key 'maint.zipPrompt')
    $checksumPath = Read-CoworkerRequiredLine -Prompt (Get-CoworkerText -Key 'maint.checksumPrompt')
    return (Get-CoworkerSourceRelease -ZipPath $zipPath -ChecksumPath $checksumPath -Tag $Tag -StagingRoot $StagingRoot)
}

function Read-CoworkerCandidateTag {
    param([Parameter(Mandatory)] [string[]] $AllowedTags)
    $tag = Read-CoworkerLine -Prompt (Get-CoworkerText -Key 'maint.sourceTagPrompt' -Arguments @($AllowedTags -join ', '))
    if ($AllowedTags -cnotcontains $tag) { throw (Get-CoworkerText -Key 'maint.sourceTagInvalid') }
    return $tag
}

# ---------------------------------------------------------------------------
# Installed-file inventory. The nine scripts, the parser, the keeper and WinSW are compared
# against the verified archive, not only the keeper and WinSW hashes, and never by tag text.
# ---------------------------------------------------------------------------

function Get-CoworkerRequiredInventoryKeys { return $script:ManagerRequiredInventoryKeys }

# Boundary: SHA-256 of one file, or $null when it is absent. Files are only read, never run.
function Get-CoworkerFileSha256OrNull {
    param([Parameter(Mandatory)] [string] $Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

# Boundary: installed files keyed by package-relative path. The keeper, parser and scripts sit flat
# in the app folder; WinSW is installed as winsw.exe.
function Get-CoworkerInstalledFileHashes {
    param([Parameter(Mandatory)] [pscustomobject] $Layout)
    $paths = @{
        'cpa-usage-keeper.exe'                         = (Join-Path $Layout.AppRoot $script:ManagerKeeperBinaryName)
        'coworker-deploy/coworker-deploy-parser.exe'   = (Join-Path $Layout.AppRoot 'coworker-deploy-parser.exe')
        'coworker-deploy/WinSW-x64.exe'                = (Join-Path $Layout.AppRoot $script:ManagerInstalledWinSwName)
    }
    foreach ($name in $script:CoworkerManagedScriptNames) { $paths["coworker-deploy/$name"] = (Join-Path $Layout.AppRoot $name) }
    $hashes = @{}
    foreach ($key in $paths.Keys) {
        $sha = Get-CoworkerFileSha256OrNull -Path $paths[$key]
        if ($null -ne $sha) { $hashes[$key] = $sha }
    }
    return $hashes
}

# Pure: required keys whose actual hash differs from the archive, or that are missing on either side.
# An archive that lacks a required entry is incomplete and throws rather than passing.
function Get-CoworkerInventoryMismatches {
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Inventory,
        [Parameter(Mandatory)] [hashtable] $Actual,
        [string[]] $Keys = @()
    )
    if ($Keys.Count -eq 0) { $Keys = @(Get-CoworkerRequiredInventoryKeys) }
    $expected = @{}
    foreach ($item in $Inventory) { $expected[[string]$item.RelativePath] = [string]$item.Sha256 }
    $mismatches = [System.Collections.Generic.List[string]]::new()
    foreach ($key in $Keys) {
        if (-not $expected.ContainsKey($key)) { throw (Get-CoworkerText -Key 'maint.inventoryIncomplete' -Arguments @($key)) }
        if (-not $Actual.ContainsKey($key) -or [string]$Actual[$key] -cne $expected[$key]) { $mismatches.Add($key) }
    }
    return $mismatches.ToArray()
}

function Test-CoworkerInstalledMatches {
    param([Parameter(Mandatory)] [pscustomobject] $Layout, [Parameter(Mandatory)] [pscustomobject] $Verified)
    return ((Get-CoworkerInventoryMismatches -Inventory $Verified.Inventory -Actual (Get-CoworkerInstalledFileHashes -Layout $Layout)).Count -eq 0)
}

function Assert-CoworkerInstalledInventory {
    param([Parameter(Mandatory)] [pscustomobject] $Layout, [Parameter(Mandatory)] [pscustomobject] $Verified)
    $mismatches = @(Get-CoworkerInventoryMismatches -Inventory $Verified.Inventory -Actual (Get-CoworkerInstalledFileHashes -Layout $Layout))
    if ($mismatches.Count -gt 0) { throw (Get-CoworkerText -Key 'maint.inventoryMismatch' -Arguments @($mismatches -join ', ')) }
}

# Digest of the installed required set, so any change under the lock changes the approval.
function Get-CoworkerInstalledDigest {
    param([Parameter(Mandatory)] [pscustomobject] $Layout)
    $actual = Get-CoworkerInstalledFileHashes -Layout $Layout
    $lines = @(Get-CoworkerRequiredInventoryKeys | Sort-Object | ForEach-Object { "$_=$([string]$actual[$_])" })
    return Get-CoworkerTextSha256 -Text ($lines -join "`n")
}

# A recovery point's keeper, parser and script copies must match the archive before anything is restored
# from it. WinSW is not part of a recovery point, so it is excluded here.
function Assert-CoworkerRecoveryPointProvenance {
    param([Parameter(Mandatory)] [pscustomobject] $Point, [Parameter(Mandatory)] [pscustomobject] $Release)
    $scriptsBackup = Join-Path $Point.Path 'scripts-backup'
    if (-not (Test-Path -LiteralPath $scriptsBackup -PathType Container)) { throw (Get-CoworkerText -Key 'maint.recoveryNoProvenance') }
    $actual = @{}
    $keeperSha = Get-CoworkerFileSha256OrNull -Path (Join-Path $Point.Path $script:ManagerKeeperBinaryName)
    $parserSha = Get-CoworkerFileSha256OrNull -Path (Join-Path $Point.Path 'coworker-deploy-parser.exe')
    if ($null -ne $keeperSha) { $actual['cpa-usage-keeper.exe'] = $keeperSha }
    if ($null -ne $parserSha) { $actual['coworker-deploy/coworker-deploy-parser.exe'] = $parserSha }
    foreach ($name in $script:CoworkerManagedScriptNames) {
        $sha = Get-CoworkerFileSha256OrNull -Path (Join-Path $scriptsBackup $name)
        if ($null -ne $sha) { $actual["coworker-deploy/$name"] = $sha }
    }
    $pointKeys = @(Get-CoworkerRequiredInventoryKeys | Where-Object { $_ -cne 'coworker-deploy/WinSW-x64.exe' })
    $mismatches = @(Get-CoworkerInventoryMismatches -Inventory $Release.Inventory -Actual $actual -Keys $pointKeys)
    if ($mismatches.Count -gt 0) { throw (Get-CoworkerText -Key 'maint.recoveryTampered' -Arguments @($mismatches -join ', ')) }
}

# Boundary: recovery points under versions\. Each is listed by version.txt, binary hash and whether
# it carries a database snapshot. The Rollback script validates the full manifest before it restores.
function Get-CoworkerRecoveryPoints {
    param([Parameter(Mandatory)] [pscustomobject] $Layout)
    $versionsRoot = Join-Path $Layout.AppRoot 'versions'
    if (-not (Test-Path -LiteralPath $versionsRoot -PathType Container)) { return @() }
    $points = [System.Collections.Generic.List[object]]::new()
    foreach ($directory in @(Get-ChildItem -LiteralPath $versionsRoot -Directory -Force | Sort-Object Name -Descending)) {
        if ($directory.Name.StartsWith('.capturing-', [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        $versionFile = Join-Path $directory.FullName 'version.txt'
        $keeperFile = Join-Path $directory.FullName $script:ManagerKeeperBinaryName
        if (-not ((Test-Path -LiteralPath $versionFile -PathType Leaf) -and (Test-Path -LiteralPath $keeperFile -PathType Leaf))) { continue }
        $points.Add([pscustomobject]@{
                Path                = $directory.FullName
                Version             = ([IO.File]::ReadAllText($versionFile)).Trim()
                KeeperSha256        = (Get-FileHash -LiteralPath $keeperFile -Algorithm SHA256).Hash.ToLowerInvariant()
                HasDatabaseSnapshot = (Test-Path -LiteralPath (Join-Path $directory.FullName 'app.db.backup') -PathType Leaf)
            })
    }
    return $points.ToArray()
}

function Find-CoworkerRecoveryPoint {
    param(
        [Parameter(Mandatory)] [pscustomobject] $Layout,
        [Parameter(Mandatory)] [string] $Version,
        [Parameter(Mandatory)] [string] $KeeperSha256
    )
    return (Get-CoworkerRecoveryPoints -Layout $Layout | Where-Object { $_.Version -ceq $Version -and $_.KeeperSha256 -ceq $KeeperSha256 } | Select-Object -First 1)
}

# Boundary: the service start mode the SCM reports. A restore keeps exactly this mode.
function Get-CoworkerServiceStartFacts {
    param([Parameter(Mandatory)] [string] $ServiceName)
    $service = Get-CimInstance -ClassName Win32_Service -Filter "Name='$ServiceName'" -ErrorAction SilentlyContinue
    if ($null -eq $service) { return $null }
    return [pscustomobject]@{ StartMode = [string]$service.StartMode; DelayedAutoStart = [bool]$service.DelayedAutoStart }
}

# One write under the nested operation lock. The reviewed fingerprint is recomputed first and any
# drift stops before the first write. After a throw, the write counts as refused only when the
# fingerprint still matches and no journal was left; otherwise a change may have started.
function Invoke-CoworkerLockedWrite {
    param(
        [Parameter(Mandatory)] [scriptblock] $Fingerprint,
        [Parameter(Mandatory)] [string] $ReviewedFingerprint,
        [Parameter(Mandatory)] [scriptblock] $Write
    )
    Enter-CoworkerOperationLock
    try {
        if ((& $Fingerprint) -cne $ReviewedFingerprint) {
            Write-CoworkerText -Key 'maint.changed' -Color 'Red'
            return 1
        }
        try {
            & $Write | Out-Null
        }
        catch {
            $message = Get-CoworkerSanitizedText -Text $_.Exception.Message
            $journalAbsent = $null -eq (Get-CoworkerJournal)
            if ($journalAbsent -and (& $Fingerprint) -ceq $ReviewedFingerprint) {
                Write-CoworkerText -Key 'maint.refused' -Arguments @($message) -Color 'Red'
                return 1
            }
            Write-CoworkerText -Key 'maint.failed' -Arguments @($message) -Color 'Red'
            return 2
        }
        return 0
    }
    finally {
        Exit-CoworkerOperationLock
    }
}

# A standalone restore. The verified rollback script captures the live start mode and starts its own
# journal; prior start-mode overrides are reserved for journal-inherited and recovery runs.
function Invoke-CoworkerRestoreScript {
    param(
        [Parameter(Mandatory)] [pscustomobject] $CurrentGeneration,
        [Parameter(Mandatory)] [pscustomobject] $RecoveryPoint,
        [Parameter(Mandatory)] [bool] $RestoreDatabase
    )
    $arguments = @{
        RecoveryDir = [string]$RecoveryPoint.Path
        ParserPath  = (Get-CoworkerBundledParserPath -Generation $CurrentGeneration)
    }
    if ($RestoreDatabase) { $arguments['RestoreDatabase'] = $true }
    Invoke-CoworkerInstallScript -ScriptPath (Join-Path $CurrentGeneration.BundleDir 'Rollback-CoworkerKeeper.ps1') -Arguments $arguments | Out-Null
}

# A restored release passes only when the gate and readiness pass from the current verified bundle
# AND the restored installed files match its archive. The restored release's own scripts never run.
function Test-CoworkerRestoredRelease {
    param(
        [Parameter(Mandatory)] [pscustomobject] $Layout,
        [Parameter(Mandatory)] [pscustomobject] $CurrentGeneration,
        [Parameter(Mandatory)] [pscustomobject] $Release,
        [Parameter(Mandatory)] [string] $Model
    )
    $verdict = Invoke-CoworkerVerificationRun -Package $Release -Generation $Release -GateGeneration $CurrentGeneration -Layout $Layout -Model $Model -ReadinessTimeoutSeconds 90
    if (-not $verdict.Passed) { return $false }
    return (Test-CoworkerInstalledMatches -Layout $Layout -Verified $Release)
}

# Holds the service stopped and disabled, without a journal, after a failed reversal or restore whose
# schema or files cannot be trusted. Each step is read back; nothing is started.
function Invoke-CoworkerServiceHold {
    param([hashtable] $Ops = $null)
    if ($null -eq $Ops) { $Ops = New-CoworkerHoldOps }
    $problems = [System.Collections.Generic.List[string]]::new()
    try { & $Ops.SetStartMode 'disabled' }
    catch { $problems.Add("startup type not disabled ($($_.Exception.Message))") }
    try { & $Ops.StopService }
    catch { $problems.Add("stop failed ($($_.Exception.Message))") }
    try {
        $observed = & $Ops.GetServiceState
        if ([string]$observed.State -cne 'Stopped') { $problems.Add("service reads '$($observed.State)'") }
        if ([string]$observed.StartMode -cne 'Disabled') { $problems.Add("startup reads '$($observed.StartMode)'") }
    }
    catch { $problems.Add("state unreadable ($($_.Exception.Message))") }
    if ($problems.Count -eq 0) {
        Write-CoworkerText -Key 'maint.held' -Color 'Yellow'
        return 'held'
    }
    Write-CoworkerText -Key 'maint.holdFailed' -Arguments @((Get-CoworkerSanitizedText -Text ($problems -join '; '))) -Color 'Red'
    return 'hold-failed'
}

# Any failed reversal leaves an unverified or incompatible generation: it is held, never started.
function Stop-CoworkerAfterFailedReversal {
    Write-CoworkerText -Key 'maint.reversalFailed' -Color 'Red'
    Invoke-CoworkerServiceHold | Out-Null
    return 2
}

function Get-CoworkerUpgradeFingerprint {
    param(
        [Parameter(Mandatory)] [string] $SourceTag,
        [Parameter(Mandatory)] [string] $SourceKeeperSha256,
        [Parameter(Mandatory)] [pscustomobject] $Package,
        [Parameter(Mandatory)] [string] $Model,
        [Parameter(Mandatory)] [pscustomobject] $Pair,
        [Parameter(Mandatory)] [string] $InstalledTrustState,
        [Parameter(Mandatory)] [string] $InventoryDigest,
        [Parameter(Mandatory)] [string] $PricingRevision
    )
    return Get-CoworkerTextSha256 -Text (@('upgrade', $SourceTag, $SourceKeeperSha256, $Package.Tag, $Package.Sha256, $Model,
            [string]$Pair.KeepDataTested, $InstalledTrustState, $InventoryDigest, $PricingRevision) -join '|')
}

function Invoke-CoworkerUpgradePricingCheck {
    param([Parameter(Mandatory)] [string] $Model, [Parameter(Mandatory)] [securestring] $ManagementKey)
    $verdict = Invoke-CoworkerPricingProbe -BaseUrl $script:ManagerCreditManagerBaseUrl -Model $Model -ManagementKey $ManagementKey
    Write-CoworkerPricingVerdict -Verdict $verdict
    return $verdict
}

# Reverses a failed upgrade from its recovery point. A pair not tested for keep-data needs the
# snapshot and its restore; otherwise the reversal is blocked and the service is held. Every failed
# path holds the service stopped and disabled.
function Invoke-CoworkerReversal {
    param(
        [Parameter(Mandatory)] [pscustomobject] $Layout,
        [Parameter(Mandatory)] [pscustomobject] $CurrentGeneration,
        [Parameter(Mandatory)] [pscustomobject] $Release,
        [Parameter(Mandatory)] [pscustomobject] $Pair,
        [Parameter(Mandatory)] [string] $Model
    )
    # The reversal is a standalone rollback that runs only when the upgrade left no journal. Any journal
    # means the state is unproven, so the reversal does not start and the service is held.
    if ($null -ne (Get-CoworkerJournal)) {
        Write-CoworkerText -Key 'maint.reversalJournal' -Color 'Red'
        return (Stop-CoworkerAfterFailedReversal)
    }
    $point = Find-CoworkerRecoveryPoint -Layout $Layout -Version $Release.Tag -KeeperSha256 $Release.KeeperSha256
    if ($null -eq $point) {
        Write-CoworkerText -Key 'maint.noRecoveryPoint' -Color 'Red'
        return (Stop-CoworkerAfterFailedReversal)
    }
    $restoreDatabase = -not [bool]$Pair.KeepDataTested
    if ($restoreDatabase -and -not $point.HasDatabaseSnapshot) {
        Write-CoworkerText -Key 'maint.untestedKeepData' -Color 'Red'
        return (Stop-CoworkerAfterFailedReversal)
    }
    try {
        Assert-CoworkerRecoveryPointProvenance -Point $point -Release $Release
    }
    catch {
        Write-CoworkerText -Key 'maint.refused' -Arguments @((Get-CoworkerSanitizedText -Text $_.Exception.Message)) -Color 'Red'
        return (Stop-CoworkerAfterFailedReversal)
    }
    $fingerprintNow = {
        $live = Find-CoworkerRecoveryPoint -Layout $Layout -Version $Release.Tag -KeeperSha256 $Release.KeeperSha256
        $livePath = if ($null -eq $live) { '' } else { [string]$live.Path }
        Get-CoworkerTextSha256 -Text (@('reverse', $livePath, [string]$restoreDatabase, (Get-CoworkerInstalledDigest -Layout $Layout)) -join '|')
    }
    $reviewed = & $fingerprintNow
    $code = Invoke-CoworkerLockedWrite -Fingerprint $fingerprintNow -ReviewedFingerprint $reviewed -Write {
        Invoke-CoworkerRestoreScript -CurrentGeneration $CurrentGeneration -RecoveryPoint $point -RestoreDatabase $restoreDatabase
    }
    if ($code -ne 0) { return (Stop-CoworkerAfterFailedReversal) }
    if (Test-CoworkerRestoredRelease -Layout $Layout -CurrentGeneration $CurrentGeneration -Release $Release -Model $Model) {
        Write-CoworkerText -Key 'maint.reversed' -Color 'Yellow'
        return 3
    }
    return (Stop-CoworkerAfterFailedReversal)
}

function Invoke-CoworkerUpgradeOperation {
    param(
        [Parameter(Mandatory)] [pscustomobject] $Package,
        [Parameter(Mandatory)] [pscustomobject] $Generation,
        [Parameter(Mandatory)] [pscustomobject] $Layout
    )
    $status = Get-CoworkerManagerStatus -Layout $Layout -Generation $Generation
    $availability = Get-CoworkerMaintenanceAvailability -Status $status -Action 'upgrade' -CurrentTag $Package.Tag
    if (-not $availability.Enabled) {
        Write-CoworkerText -Key 'maint.refused' -Arguments @($availability.Reason) -Color 'Red'
        return 1
    }
    $stagingRoot = Get-CoworkerMaintenanceStagingRoot
    $release = $null
    $key = $null
    try {
        $sourceTag = Read-CoworkerCandidateTag -AllowedTags @(Get-CoworkerPairsForTarget -Tag $Package.Tag | ForEach-Object { $_.SourceTag })
        $release = Read-CoworkerSourceRelease -Tag $sourceTag -StagingRoot $stagingRoot
        $pair = Find-CoworkerTestedPair -SourceTag $sourceTag -SourceKeeperSha256 $release.KeeperSha256 -TargetTag $Package.Tag
        if ($null -eq $pair) { throw (Get-CoworkerText -Key 'maint.untestedPair') }
        if ((Compare-CoworkerReleaseTag -Left $sourceTag -Right $Package.Tag) -ge 0) { throw (Get-CoworkerText -Key 'maint.notNewer') }
        if (-not (Test-CoworkerReleaseChannelStep -Earlier $sourceTag -Later $Package.Tag)) { throw (Get-CoworkerText -Key 'maint.channelUnsafe') }
        Assert-CoworkerInstalledInventory -Layout $Layout -Verified $release
        $installed = Get-CoworkerManagerStatus -Layout $Layout -Generation $release
        if ($installed.TrustState -ne 'Trusted') {
            throw (Get-CoworkerText -Key 'maint.sourceNotInstalled' -Arguments @((Get-CoworkerText -Key $installed.TrustReasonKey)))
        }
        if (-not $installed.ServiceRunning) { throw (Get-CoworkerText -Key 'maint.stopped') }

        $model = Read-CoworkerPricingModel
        $key = Read-CoworkerSecret -Prompt (Get-CoworkerText -Key 'secret.keyPrompt')
        $probe = Invoke-CoworkerUpgradePricingCheck -Model $model -ManagementKey $key
        if (-not $probe.Ok) { throw (Get-CoworkerText -Key 'maint.pricingBlocked') }

        Read-CoworkerApproval -Question (Get-CoworkerText -Key 'maint.downtimeQ')
        Read-CoworkerApproval -Question (Get-CoworkerText -Key 'maint.reversalQ')
        $fingerprintNow = {
            $liveInstalled = Get-CoworkerManagerStatus -Layout $Layout -Generation $release
            Get-CoworkerUpgradeFingerprint -SourceTag $sourceTag -SourceKeeperSha256 $release.KeeperSha256 -Package $Package -Model $model -Pair $pair `
                -InstalledTrustState $liveInstalled.TrustState -InventoryDigest (Get-CoworkerInstalledDigest -Layout $Layout) -PricingRevision $probe.Revision
        }
        $reviewed = & $fingerprintNow
        Write-CoworkerText -Key 'maint.fingerprint' -Arguments @($reviewed.Substring(0, 16))
        Read-CoworkerTypedWord -Word 'UPGRADE' -Question (Get-CoworkerText -Key 'maint.upgradeQ')

        $code = Invoke-CoworkerLockedWrite -Fingerprint $fingerprintNow -ReviewedFingerprint $reviewed -Write {
            $again = Invoke-CoworkerUpgradePricingCheck -Model $model -ManagementKey $key
            if (-not $again.Ok) { throw (Get-CoworkerText -Key 'maint.pricingBlocked') }
            if ($again.Revision -cne $probe.Revision) { throw (Get-CoworkerText -Key 'maint.pricingChanged') }
            $upgradeArguments = @{ ParserPath = (Get-CoworkerBundledParserPath -Generation $Generation); PricingModel = $model }
            $upgradeArguments['KeeperZipPath'] = $Package.ZipPath
            $upgradeArguments['KeeperSha256'] = $Package.Sha256
            Invoke-CoworkerInstallScript -ScriptPath (Join-Path $Generation.BundleDir 'Upgrade-CoworkerKeeper.ps1') -Arguments $upgradeArguments | Out-Null
        }
        if ($code -ne 0) { return $code }

        $verdict = Invoke-CoworkerVerificationRun -Package $Package -Generation $Generation -Layout $Layout -Model $model -ReadinessTimeoutSeconds 90
        if ($verdict.Passed -and (Test-CoworkerInstalledMatches -Layout $Layout -Verified $Package)) {
            Write-CoworkerText -Key 'maint.upgradeDone' -Color 'Green'
            return 0
        }
        Write-CoworkerText -Key 'maint.upgradeVerifyFailed' -Color 'Red'
        return (Invoke-CoworkerReversal -Layout $Layout -CurrentGeneration $Generation -Release $release -Pair $pair -Model $model)
    }
    catch [System.OperationCanceledException] {
        Write-CoworkerText -Key 'op.canceled' -Color 'Yellow'
        return 0
    }
    catch {
        Write-CoworkerText -Key 'maint.refused' -Arguments @((Get-CoworkerSanitizedText -Text $_.Exception.Message)) -Color 'Red'
        return 1
    }
    finally {
        if ($null -ne $key) { $key.Dispose() }
        Remove-CoworkerSourceRelease -Release $release
    }
}

function Get-CoworkerRollbackFingerprint {
    param(
        [Parameter(Mandatory)] [string] $SourceTag,
        [Parameter(Mandatory)] [string] $SourceKeeperSha256,
        [Parameter(Mandatory)] [string] $RecoveryPath,
        [Parameter(Mandatory)] [bool] $RestoreDatabase,
        [Parameter(Mandatory)] [string] $Model,
        [Parameter(Mandatory)] [pscustomobject] $Package,
        [Parameter(Mandatory)] [string] $CurrentTrustState,
        [Parameter(Mandatory)] [string] $InventoryDigest
    )
    return Get-CoworkerTextSha256 -Text (@('rollback', $SourceTag, $SourceKeeperSha256, $RecoveryPath, [string]$RestoreDatabase,
            $Model, $Package.Sha256, $CurrentTrustState, $InventoryDigest) -join '|')
}

function Invoke-CoworkerRollbackOperation {
    param(
        [Parameter(Mandatory)] [pscustomobject] $Package,
        [Parameter(Mandatory)] [pscustomobject] $Generation,
        [Parameter(Mandatory)] [pscustomobject] $Layout
    )
    $status = Get-CoworkerManagerStatus -Layout $Layout -Generation $Generation
    $availability = Get-CoworkerMaintenanceAvailability -Status $status -Action 'rollback' -CurrentTag $Package.Tag
    if (-not $availability.Enabled) {
        Write-CoworkerText -Key 'maint.refused' -Arguments @($availability.Reason) -Color 'Red'
        return 1
    }
    $stagingRoot = Get-CoworkerMaintenanceStagingRoot
    $release = $null
    try {
        $sourceTag = Read-CoworkerCandidateTag -AllowedTags @(Get-CoworkerPairsForTarget -Tag $Package.Tag | ForEach-Object { $_.SourceTag })
        $release = Read-CoworkerSourceRelease -Tag $sourceTag -StagingRoot $stagingRoot
        $pair = Find-CoworkerTestedPair -SourceTag $sourceTag -SourceKeeperSha256 $release.KeeperSha256 -TargetTag $Package.Tag
        if ($null -eq $pair) { throw (Get-CoworkerText -Key 'maint.untestedPair') }
        if ((Compare-CoworkerReleaseTag -Left $sourceTag -Right $Package.Tag) -ge 0) { throw (Get-CoworkerText -Key 'maint.notOlder') }
        if (-not (Test-CoworkerReleaseChannelStep -Earlier $sourceTag -Later $Package.Tag)) { throw (Get-CoworkerText -Key 'maint.channelUnsafe') }
        $point = Find-CoworkerRecoveryPoint -Layout $Layout -Version $sourceTag -KeeperSha256 $release.KeeperSha256
        if ($null -eq $point) { throw (Get-CoworkerText -Key 'maint.noRecoveryPoint') }
        if (-not $pair.KeepDataTested -and -not $point.HasDatabaseSnapshot) { throw (Get-CoworkerText -Key 'maint.untestedKeepData') }
        Assert-CoworkerRecoveryPointProvenance -Point $point -Release $release
        Assert-CoworkerInstalledInventory -Layout $Layout -Verified $Package

        $restoreDatabase = $true
        if ($pair.KeepDataTested) {
            $choice = Read-CoworkerLine -Prompt (Get-CoworkerText -Key 'maint.dataChoiceQ')
            if ($choice -ceq 'KEEP') { $restoreDatabase = $false }
            elseif ($choice -cne 'RESTORE') { throw (Get-CoworkerText -Key 'maint.dataChoiceInvalid') }
            elseif (-not $point.HasDatabaseSnapshot) { throw (Get-CoworkerText -Key 'maint.noDatabaseSnapshot') }
        }
        if ($restoreDatabase) { Read-CoworkerApproval -Question (Get-CoworkerText -Key 'maint.dataLossQ') }
        $model = Read-CoworkerPricingModel
        Read-CoworkerApproval -Question (Get-CoworkerText -Key 'maint.rollbackDowntimeQ')
        $fingerprintNow = {
            $liveStatus = Get-CoworkerManagerStatus -Layout $Layout -Generation $Generation
            Get-CoworkerRollbackFingerprint -SourceTag $sourceTag -SourceKeeperSha256 $release.KeeperSha256 -RecoveryPath $point.Path `
                -RestoreDatabase $restoreDatabase -Model $model -Package $Package -CurrentTrustState $liveStatus.TrustState `
                -InventoryDigest (Get-CoworkerInstalledDigest -Layout $Layout)
        }
        $reviewed = & $fingerprintNow
        Write-CoworkerText -Key 'maint.fingerprint' -Arguments @($reviewed.Substring(0, 16))
        Read-CoworkerTypedWord -Word 'ROLLBACK' -Question (Get-CoworkerText -Key 'maint.rollbackQ')

        $code = Invoke-CoworkerLockedWrite -Fingerprint $fingerprintNow -ReviewedFingerprint $reviewed -Write {
            Invoke-CoworkerRestoreScript -CurrentGeneration $Generation -RecoveryPoint $point -RestoreDatabase $restoreDatabase
        }
        if ($code -eq 2) { Invoke-CoworkerServiceHold | Out-Null }
        if ($code -ne 0) { return $code }
        if (Test-CoworkerRestoredRelease -Layout $Layout -CurrentGeneration $Generation -Release $release -Model $model) {
            Write-CoworkerText -Key 'maint.rollbackDone' -Color 'Green'
            return 0
        }
        Write-CoworkerText -Key 'maint.rollbackVerifyFailed' -Color 'Red'
        Invoke-CoworkerServiceHold | Out-Null
        return 3
    }
    catch [System.OperationCanceledException] {
        Write-CoworkerText -Key 'op.canceled' -Color 'Yellow'
        return 0
    }
    catch {
        Write-CoworkerText -Key 'maint.refused' -Arguments @((Get-CoworkerSanitizedText -Text $_.Exception.Message)) -Color 'Red'
        return 1
    }
    finally {
        Remove-CoworkerSourceRelease -Release $release
    }
}

# Recovery state the approval rests on: the journal's operation and status, the trust and installed
# digest of the files, and (when a source ZIP was used) the same for that release.
function Get-CoworkerRecoveryFingerprint {
    param(
        [Parameter(Mandatory)] [pscustomobject] $Layout,
        [Parameter(Mandatory)] [pscustomobject] $Generation,
        [AllowNull()] [pscustomobject] $Release
    )
    $journal = Get-CoworkerJournal
    $journalPart = if ($null -eq $journal) { 'none' } else {
        (@([string]$journal.Operation, [string]$journal.Fields['status'], [string]$journal.Fields['phase'], [string]$journal.Fields['recovery_dir']) -join '/')
    }
    $currentTrust = (Get-CoworkerManagerStatus -Layout $Layout -Generation $Generation).TrustState
    $releaseTrust = ''
    $releaseKeeper = ''
    if ($null -ne $Release) {
        $releaseTrust = (Get-CoworkerManagerStatus -Layout $Layout -Generation $Release).TrustState
        $releaseKeeper = $Release.KeeperSha256
    }
    return Get-CoworkerTextSha256 -Text (@('recover', $journalPart, $currentTrust, $releaseTrust, $releaseKeeper, $Generation.KeeperSha256, (Get-CoworkerInstalledDigest -Layout $Layout)) -join '|')
}

# The recovery point the journal names, located by its exact path and never by version or hash lookup.
# Returns $null for a stage that restores no files from a point; every other stage needs its recorded
# point, which must be a complete point directly under the versions folder.
function Get-CoworkerJournalRecoveryPoint {
    param(
        [AllowNull()] [pscustomobject] $Journal,
        [Parameter(Mandatory)] [pscustomobject] $Layout
    )
    if ($null -eq $Journal) { throw (Get-CoworkerText -Key 'maint.noJournal') }
    $phase = [string]$Journal.Fields['phase']
    if ($script:ManagerNonRestoringPhases -ccontains $phase) { return $null }
    $recordedDirectory = [string]$Journal.Fields['recovery_dir']
    if ([string]::IsNullOrWhiteSpace($recordedDirectory)) { throw (Get-CoworkerText -Key 'maint.journalNoPoint') }
    $recordedFull = [IO.Path]::GetFullPath($recordedDirectory)
    $versionsRoot = [IO.Path]::GetFullPath((Join-Path $Layout.AppRoot 'versions'))
    $point = @(Get-CoworkerRecoveryPoints -Layout $Layout | Where-Object { [IO.Path]::GetFullPath($_.Path) -ieq $recordedFull }) |
        Select-Object -First 1
    if ($null -eq $point -or [IO.Path]::GetFullPath((Split-Path -Path $point.Path -Parent)) -ine $versionsRoot) {
        throw (Get-CoworkerText -Key 'maint.pointNotJournal')
    }
    return $point
}

function Invoke-CoworkerRecoveryOperation {
    param(
        [Parameter(Mandatory)] [pscustomobject] $Package,
        [Parameter(Mandatory)] [pscustomobject] $Generation,
        [Parameter(Mandatory)] [pscustomobject] $Layout
    )
    $release = $null
    $ownedPointRelease = $null
    try {
        $journal = Get-CoworkerJournal
        if ($null -eq $journal) { throw (Get-CoworkerText -Key 'maint.noJournal') }
        $status = Get-CoworkerManagerStatus -Layout $Layout -Generation $Generation
        if ($status.TrustState -eq 'Trusted') {
            Assert-CoworkerInstalledInventory -Layout $Layout -Verified $Package
            $proofKey = 'maint.proofSame'
        }
        else {
            $otherTags = @($script:ManagerTestedReleasePairs | Where-Object { $_.TargetTag -ceq $Package.Tag -or $_.SourceTag -ceq $Package.Tag } |
                    ForEach-Object { if ($_.TargetTag -ceq $Package.Tag) { $_.SourceTag } else { $_.TargetTag } } | Select-Object -Unique)
            if ($otherTags.Count -eq 0) { throw (Get-CoworkerText -Key 'maint.noTestedPair') }
            $otherTag = Read-CoworkerCandidateTag -AllowedTags @($otherTags)
            $release = Read-CoworkerSourceRelease -Tag $otherTag -StagingRoot (Get-CoworkerMaintenanceStagingRoot)
            $pair = Find-CoworkerTestedPairEitherWay -CurrentTag $Package.Tag -CurrentKeeperSha256 $Generation.KeeperSha256 -OtherTag $otherTag -OtherKeeperSha256 $release.KeeperSha256
            if ($null -eq $pair) { throw (Get-CoworkerText -Key 'maint.untestedPair') }
            $installed = Get-CoworkerManagerStatus -Layout $Layout -Generation $release
            if ($installed.TrustState -ne 'Trusted') {
                throw (Get-CoworkerText -Key 'maint.recoverNotProven' -Arguments @((Get-CoworkerText -Key $installed.TrustReasonKey)))
            }
            Assert-CoworkerInstalledInventory -Layout $Layout -Verified $release
            $proofKey = 'maint.proofSource'
        }
        Write-CoworkerText -Key 'maint.recoverJournal' -Arguments @([string]$journal.Operation, [string]$journal.Fields['status'], (Get-CoworkerText -Key $proofKey))

        $point = Get-CoworkerJournalRecoveryPoint -Journal $journal -Layout $Layout
        $pointRelease = $null
        if ($null -ne $point) {
            if ($point.Version -ceq $Package.Tag) { $pointRelease = $Package }
            elseif ($null -ne $release -and $point.Version -ceq $release.Tag) { $pointRelease = $release }
            else {
                $ownedPointRelease = Read-CoworkerSourceRelease -Tag $point.Version -StagingRoot (Get-CoworkerMaintenanceStagingRoot)
                $pointRelease = $ownedPointRelease
            }
        }
        # Proves the journal-selected point against its authenticated archive, and the fingerprint covers the
        # journal stage. It runs before the confirmation and again under the lock before any write. The point
        # is proven only for stages that restore from it; a point substituted for the recorded one is refused.
        $proveAndFingerprint = {
            $liveJournal = Get-CoworkerJournal
            $livePoint = Get-CoworkerJournalRecoveryPoint -Journal $liveJournal -Layout $Layout
            if (($null -eq $point) -ne ($null -eq $livePoint)) { throw (Get-CoworkerText -Key 'maint.changed') }
            if ($null -ne $livePoint) {
                if ($livePoint.Path -ine $point.Path) { throw (Get-CoworkerText -Key 'maint.changed') }
                Assert-CoworkerRecoveryPointProvenance -Point $livePoint -Release $pointRelease
            }
            Get-CoworkerRecoveryFingerprint -Layout $Layout -Generation $Generation -Release $release
        }
        & $proveAndFingerprint | Out-Null
        if ($null -ne $point) {
            Write-CoworkerText -Key 'maint.recoverPoint' -Arguments @([string]$point.Version, ([string]$point.KeeperSha256).Substring(0, 16))
        }
        Read-CoworkerTypedWord -Word 'RECOVER' -Question (Get-CoworkerText -Key 'maint.recoverQ')

        $reviewed = & $proveAndFingerprint
        $code = Invoke-CoworkerLockedWrite -Fingerprint $proveAndFingerprint -ReviewedFingerprint $reviewed -Write {
            Invoke-CoworkerInstallScript -ScriptPath (Join-Path $Generation.BundleDir 'Rollback-CoworkerKeeper.ps1') -Arguments @{
                RecoverInterrupted = $true
                ParserPath         = (Get-CoworkerBundledParserPath -Generation $Generation)
            } | Out-Null
        }
        if ($code -eq 0) { Write-CoworkerText -Key 'recover.pending' -Color 'Yellow' }
        return $code
    }
    catch [System.OperationCanceledException] {
        Write-CoworkerText -Key 'op.canceled' -Color 'Yellow'
        return 0
    }
    catch {
        Write-CoworkerText -Key 'maint.refused' -Arguments @((Get-CoworkerSanitizedText -Text $_.Exception.Message)) -Color 'Red'
        return 1
    }
    finally {
        Remove-CoworkerSourceRelease -Release $release
        Remove-CoworkerSourceRelease -Release $ownedPointRelease
    }
}

function Write-CoworkerReceiptSafe {
    param([Parameter(Mandatory)] [hashtable] $Receipt)
    Write-CoworkerOwnershipReceipt -Receipt $Receipt | Out-Null
}

function Restore-CoworkerPreviousScope {
    param([AllowNull()] [pscustomobject] $Previous)
    if ($null -ne $Previous) {
        Save-CoworkerProtectedNetworkScope -Scope $Previous | Out-Null
        return
    }
    if (Test-Path -LiteralPath $script:CoworkerNetworkScopePath -PathType Leaf) {
        Remove-Item -LiteralPath $script:CoworkerNetworkScopePath -Force
    }
}

# Prompt keys of each location, by the Id that the summary rows and the confirmation use.
$script:CoworkerLocationKeys = @{
    incumbent  = @{ Label = 'loc.labelIncumbent'; Prompt = 'loc.incumbentPrompt'; Fix = 'loc.fixIncumbent' }
    mainDb     = @{ Label = 'loc.labelMainDb'; Prompt = 'loc.mainDbPrompt'; Fix = 'loc.fixMainDb' }
    configRoot = @{ Label = 'loc.labelConfigRoot'; Prompt = 'loc.configRootPrompt'; Fix = 'loc.fixConfigRoot' }
    appRoot    = @{ Label = 'loc.labelAppRoot'; Prompt = 'loc.appRootPrompt'; Fix = 'loc.fixAppRoot' }
}

# One location, resolved in order. A valid candidate is accepted without a prompt; otherwise its reason is
# printed and Read-CoworkerLocationAnswer asks for it. The default candidate is derived from the incumbent
# .env WORK_DIR, so it is printed only after Get-CoworkerSanitizedText (secret-shaped text is redacted and
# control characters are replaced); validator reasons and checked paths take the same route.
function Resolve-CoworkerLocationValue {
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Candidate,
        [Parameter(Mandatory)] [ValidateSet('record', 'default', 'entered')] [string] $CandidateSource,
        [Parameter(Mandatory)] [string] $LabelKey,
        [Parameter(Mandatory)] [string] $PromptKey,
        [Parameter(Mandatory)] [string] $FixKey,
        [Parameter(Mandatory)] [scriptblock] $Validate
    )
    try {
        return [pscustomobject]@{ Value = (& $Validate $Candidate); Source = $CandidateSource }
    }
    catch {
        $shown = if ($Candidate) { Get-CoworkerSanitizedText -Text $Candidate } else { Get-CoworkerText -Key 'loc.none' }
        Write-CoworkerText -Key 'loc.defaultInvalid' -Arguments @((Get-CoworkerText -Key $LabelKey), $shown, (Get-CoworkerSanitizedText -Text (Get-CoworkerReasonText -Exception $_.Exception))) -Color 'Yellow'
    }
    return Read-CoworkerLocationAnswer -LabelKey $LabelKey -PromptKey $PromptKey -FixKey $FixKey -Validate $Validate -AlreadyChecked @($Candidate)
}

# Asks for one location up to $script:ManagerMaxPromptAttempts times; a refusal prints its sanitized reason.
# Running out of attempts prints every checked path (AlreadyChecked first) with the fix, then cancels.
function Read-CoworkerLocationAnswer {
    param(
        [Parameter(Mandatory)] [string] $LabelKey,
        [Parameter(Mandatory)] [string] $PromptKey,
        [Parameter(Mandatory)] [string] $FixKey,
        [Parameter(Mandatory)] [scriptblock] $Validate,
        [string[]] $AlreadyChecked = @()
    )
    $checked = [System.Collections.Generic.List[string]]::new()
    foreach ($previous in $AlreadyChecked) { $checked.Add($previous) }
    for ($attempt = 1; $attempt -le $script:ManagerMaxPromptAttempts; $attempt++) {
        $answer = Read-CoworkerLine -Prompt (Get-CoworkerText -Key $PromptKey)
        $checked.Add($answer)
        try {
            return [pscustomobject]@{ Value = (& $Validate $answer); Source = 'entered' }
        }
        catch {
            Write-CoworkerText -Key 'loc.refused' -Arguments @((Get-CoworkerSanitizedText -Text (Get-CoworkerReasonText -Exception $_.Exception))) -Color 'Yellow'
        }
    }
    $label = Get-CoworkerText -Key $LabelKey
    $paths = @($checked | Where-Object { $_ })
    $pathText = if ($paths.Count) { Get-CoworkerSanitizedText -Text ($paths -join ', ') } else { Get-CoworkerText -Key 'loc.none' }
    Write-CoworkerText -Key 'loc.gaveUp' -Arguments @($label, $pathText, (Get-CoworkerText -Key $FixKey)) -Color 'Red'
    throw [System.OperationCanceledException]::new($label)
}

# Summary rows in the fixed order that numbers them at the confirmation: incumbent folder, Main database,
# data folder, app folder. Sources holds the raw record/default/entered value of each location by Id.
function New-CoworkerLocationSummary {
    param(
        [Parameter(Mandatory)] [pscustomobject] $Layout,
        [Parameter(Mandatory)] [string] $MainDatabase,
        [Parameter(Mandatory)] [hashtable] $Sources
    )
    $sourceKeys = @{ record = 'loc.sourceRecord'; default = 'loc.sourceDefault'; entered = 'loc.sourceEntered' }
    $paths = [ordered]@{
        incumbent  = [string]$Layout.IncumbentAppRoot
        mainDb     = $MainDatabase
        configRoot = [string]$Layout.ConfigRoot
        appRoot    = [string]$Layout.AppRoot
    }
    return @(foreach ($id in $paths.Keys) {
            [pscustomobject]@{
                Id     = $id
                Label  = (Get-CoworkerText -Key $script:CoworkerLocationKeys[$id].Label)
                Path   = $paths[$id]
                Source = (Get-CoworkerText -Key $sourceKeys[$Sources[$id]])
            }
        })
}

# Resolves the incumbent folder, then the coworker app folder, then the Main database inside its WORK_DIR,
# then the coworker data folder. Each validator sees the layout as resolved so far. Returns the resolved
# layout, the Main database, the incumbent inspection and WORK_DIR, the source of each location, and the
# summary rows that Confirm-CoworkerInstallLocations numbers.
function Resolve-CoworkerInstallLocations {
    param(
        [Parameter(Mandatory)] [pscustomobject] $Layout,
        [Parameter(Mandatory)] [pscustomobject] $Generation
    )
    $parserPath = Get-CoworkerBundledParserPath -Generation $Generation
    $recordedSource = if ($script:CoworkerLocationsFromRecord) { 'record' } else { 'default' }
    $resolved = $Layout | Select-Object *

    $incumbent = Resolve-CoworkerLocationValue -Candidate ([string]$resolved.IncumbentAppRoot) -CandidateSource $recordedSource `
        -LabelKey 'loc.labelIncumbent' -PromptKey 'loc.incumbentPrompt' -FixKey 'loc.fixIncumbent' `
        -Validate { param($Path) Assert-CoworkerIncumbentFolderChoice -Path $Path -Layout $resolved -ParserPath $parserPath }
    $resolved.IncumbentAppRoot = $incumbent.Value.Path
    $resolved.IncumbentEnvPath = Join-Path $incumbent.Value.Path '.env'
    $inspection = $incumbent.Value.Inspection

    # A recorded app folder, or one the caller already placed in the layout, wins; otherwise the default sits
    # beside the Main Keeper folder, or in Program Files when that sibling is not a valid app folder or draws an app folder warning.
    $layoutHoldsChoice = $script:CoworkerLocationsFromRecord -or -not [string]::Equals([string]$resolved.AppRoot, $script:CoworkerDefaultAppRoot, [StringComparison]::OrdinalIgnoreCase)
    $appCandidate = if ($layoutHoldsChoice) { [string]$resolved.AppRoot } else { Get-CoworkerDefaultAppRootFor -IncumbentAppRoot $incumbent.Value.Path }
    $appSource = if ($script:CoworkerLocationsFromRecord) { 'record' } elseif ($layoutHoldsChoice) { 'entered' } else { 'default' }
    # The Main database candidate is known before the app folder is asked, so the app folder is checked against it.
    $hasRecordedMainDatabase = $script:CoworkerLocationsFromRecord -and [bool]$script:CoworkerMainSqlitePath
    $mainCandidate = if ($hasRecordedMainDatabase) { [string]$script:CoworkerMainSqlitePath } else { [string]$inspection.DefaultDatabasePath }
    $mainSource = if ($hasRecordedMainDatabase) { 'record' } else { 'default' }
    $appRoot = Resolve-CoworkerLocationValue -Candidate $appCandidate -CandidateSource $appSource `
        -LabelKey 'loc.labelAppRoot' -PromptKey 'loc.appRootPrompt' -FixKey 'loc.fixAppRoot' `
        -Validate { param($Path) Assert-CoworkerAppRootChoice -Path $Path -Layout $resolved -IncumbentWorkDir $inspection.IncumbentWorkDir -MainDatabasePath $mainCandidate }
    $resolved.AppRoot = $appRoot.Value

    $mainDatabase = Resolve-CoworkerLocationValue -Candidate $mainCandidate -CandidateSource $mainSource `
        -LabelKey 'loc.labelMainDb' -PromptKey 'loc.mainDbPrompt' -FixKey 'loc.fixMainDb' `
        -Validate { param($Path) Assert-CoworkerMainDatabaseLocation -Path $Path -Layout $resolved }

    $configRoot = Resolve-CoworkerLocationValue -Candidate ([string]$resolved.ConfigRoot) -CandidateSource $recordedSource `
        -LabelKey 'loc.labelConfigRoot' -PromptKey 'loc.configRootPrompt' -FixKey 'loc.fixConfigRoot' `
        -Validate { param($Path) Assert-CoworkerConfigRootChoice -Path $Path -Layout $resolved -IncumbentWorkDir $inspection.IncumbentWorkDir -MainDatabasePath ([string]$mainDatabase.Value) }
    $resolved.ConfigRoot = $configRoot.Value

    $sources = @{ incumbent = $incumbent.Source; mainDb = $mainDatabase.Source; configRoot = $configRoot.Source; appRoot = $appRoot.Source }
    return [pscustomobject]@{
        Layout           = $resolved
        MainDatabase     = [string]$mainDatabase.Value
        IncumbentWorkDir = [string]$inspection.IncumbentWorkDir
        Inspection       = $inspection
        Sources          = $sources
        Summary          = (New-CoworkerLocationSummary -Layout $resolved -MainDatabase ([string]$mainDatabase.Value) -Sources $sources)
    }
}

# Non-blocking findings for the four resolved folders, each tagged with the summary row it belongs to.
# The Main database folder also carries the WORK_DIR finding, because WORK_DIR is what it is checked against.
# A location probe that throws becomes a row warning, so the summary still prints and nothing is refused.
function Invoke-CoworkerLocationProbe {
    param(
        [Parameter(Mandatory)] [string] $Location,
        [Parameter(Mandatory)] [string] $Thing,
        [Parameter(Mandatory)] [scriptblock] $Probe
    )
    try { return @(& $Probe) }
    catch { return @(New-CoworkerInspectFailedRisk -Location $Location -Thing $Thing -Reason $_.Exception.Message) }
}

function Get-CoworkerLocationWarnings {
    param([Parameter(Mandatory)] [pscustomobject] $Locations)
    $rowIdByLocation = @{ IncumbentAppRoot = 'incumbent'; MainDatabase = 'mainDb'; ConfigRoot = 'configRoot'; AppRoot = 'appRoot' }
    $layout = $Locations.Layout
    # The ProfileList is read once for this summary and shared by every row that needs it.
    $profileSnapshot = Get-CoworkerProfileListSnapshot
    $risks = [System.Collections.Generic.List[object]]::new()
    $risks.AddRange([object[]]@(Get-CoworkerProfileListRisk -Location 'ConfigRoot' -Snapshot $profileSnapshot))
    if ($layout.IncumbentAppRoot) {
        $risks.AddRange([object[]]@(Invoke-CoworkerLocationProbe -Location 'IncumbentAppRoot' -Thing 'incumbentFolder' `
                    -Probe { Get-CoworkerIncumbentRisks -Path ([string]$layout.IncumbentAppRoot) }))
    }
    if ($layout.AppRoot) {
        $risks.AddRange([object[]]@(Invoke-CoworkerLocationProbe -Location 'AppRoot' -Thing 'appFolder' `
                    -Probe { Get-CoworkerAppRootRisks -Path ([string]$layout.AppRoot) -ProfileSnapshot $profileSnapshot }))
    }
    if ($layout.ConfigRoot) {
        $risks.AddRange([object[]]@(Invoke-CoworkerLocationProbe -Location 'ConfigRoot' -Thing 'dataFolder' `
                    -Probe { Get-CoworkerConfigRootRisks -Path ([string]$layout.ConfigRoot) -ProfileSnapshot $profileSnapshot }))
    }
    if ($Locations.MainDatabase) {
        $risks.AddRange([object[]]@(Invoke-CoworkerLocationProbe -Location 'MainDatabase' -Thing 'mainDatabase' `
                    -Probe { Get-CoworkerMainDatabaseRisks -Path ([string]$Locations.MainDatabase) -IncumbentWorkDir ([string]$Locations.IncumbentWorkDir) -ProfileSnapshot $profileSnapshot }))
    }
    return @(foreach ($risk in $risks) {
            [pscustomobject]@{ Id = $rowIdByLocation[$risk.Location]; Key = $risk.Key; Arguments = $risk.Arguments; Message = $risk.Message }
        })
}

# Renders one location finding. An inspection row names its probe through the catalog, so the name follows the
# operator's language; every other finding renders from its own key and arguments.
function Get-CoworkerLocationWarningText {
    param([Parameter(Mandatory)] [pscustomobject] $Warning, [string] $Language = $script:CoworkerActiveLanguage)
    $arguments = @($Warning.Arguments)
    if ($Warning.Key -ceq 'loc.warn.inspectFailed') {
        $arguments[0] = Get-CoworkerText -Key ('loc.thing.' + [string]$arguments[0]) -Language $Language
    }
    return Get-CoworkerText -Key $Warning.Key -Arguments $arguments -Language $Language
}

function Write-CoworkerLocationSummary {
    param(
        [Parameter(Mandatory)] [object[]] $Summary,
        [object[]] $Warnings = @()
    )
    Write-CoworkerText -Key 'loc.heading'
    for ($index = 0; $index -lt $Summary.Count; $index++) {
        $row = $Summary[$index]
        Write-CoworkerText -Key 'loc.summary' -Arguments @(($index + 1), $row.Label, (Get-CoworkerSanitizedText -Text $row.Path), $row.Source)
        foreach ($warning in @($Warnings | Where-Object { $_.Id -ceq $row.Id })) {
            Write-CoworkerText -Key 'loc.warning' -Arguments @(Get-CoworkerSanitizedText -Text (Get-CoworkerLocationWarningText -Warning $warning)) -Color 'Yellow'
        }
    }
    Write-CoworkerText -Key 'loc.confirmNote'
}

# What a new incumbent folder does to the folders that depend on it. A default app folder or Main database is
# derived again for the new incumbent, so no folder keeps a default label it no longer has. A record or entered
# app folder must still fit, or the incumbent is refused and asked again. A record or entered Main database is
# kept while it fits the new WORK_DIR, otherwise the new default replaces it. A new default that does not fit
# is not a refusal: the caller shows it with its reason and asks for it. When every folder fits, the
# four-folder check runs here as well, so its refusal also asks for the incumbent again.
function Get-CoworkerIncumbentChange {
    param(
        [Parameter(Mandatory)] [pscustomobject] $Locations,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Path,
        [Parameter(Mandatory)] [string] $ParserPath
    )
    $appSource = [string]$Locations.Sources['appRoot']
    # A default app folder is derived again from the new incumbent below, so the old one must not refuse it;
    # the new default is checked against the incumbent there and by the four-folder check.
    $choiceLayout = $Locations.Layout | Select-Object *
    if ($appSource -ceq 'default') { $choiceLayout.AppRoot = '' }
    $choice = Assert-CoworkerIncumbentFolderChoice -Path $Path -Layout $choiceLayout -ParserPath $ParserPath
    $layout = $Locations.Layout | Select-Object *
    $layout.IncumbentAppRoot = $choice.Path
    $layout.IncumbentEnvPath = Join-Path $choice.Path '.env'
    $workDir = [string]$choice.Inspection.IncumbentWorkDir

    $appFits = $true
    if ($appSource -ceq 'default') {
        $appCandidate = [string](Get-CoworkerDefaultAppRootFor -IncumbentAppRoot $choice.Path)
        try { $appCandidate = Assert-CoworkerAppRootChoice -Path $appCandidate -Layout $layout -IncumbentWorkDir $workDir }
        catch { $appFits = $false }
    }
    else {
        $appCandidate = Assert-CoworkerAppRootChoice -Path ([string]$Locations.Layout.AppRoot) -Layout $layout -IncumbentWorkDir $workDir
    }
    # A default app folder that does not fit is left out of the overlap checks; it is asked for afterwards.
    $layout.AppRoot = if ($appFits) { $appCandidate } else { '' }
    Assert-CoworkerConfigRootChoice -Path ([string]$layout.ConfigRoot) -Layout $layout -IncumbentWorkDir $workDir | Out-Null

    $mainSource = [string]$Locations.Sources['mainDb']
    $mainCandidate = [string]$choice.Inspection.DefaultDatabasePath
    if ($mainSource -cne 'default') {
        try {
            $kept = Assert-CoworkerMainDatabaseLocation -Path ([string]$Locations.MainDatabase) -Layout $layout
            if ($workDir -and (Test-CoworkerPathWithin -Child $kept -Parent $workDir)) { $mainCandidate = $kept }
            else { $mainSource = 'default' }
        }
        catch { $mainSource = 'default' }
    }
    $mainFits = $true
    try { Assert-CoworkerMainDatabaseLocation -Path $mainCandidate -Layout $layout | Out-Null }
    catch { $mainFits = $false }
    if ($appFits -and $mainFits) {
        Assert-CoworkerInstallLocations -Layout $layout -MainDatabasePath $mainCandidate -IncumbentWorkDir $workDir -ParserPath $ParserPath
    }
    $layout.AppRoot = $appCandidate
    return [pscustomobject]@{
        Layout        = $layout
        Inspection    = $choice.Inspection
        WorkDir       = $workDir
        AppCandidate  = $appCandidate
        AppSource     = $appSource
        MainCandidate = $mainCandidate
        MainSource    = $mainSource
    }
}

# Changes one location picked at the confirmation. The answer must pass its own rule and then the same
# four-folder check that review and the lock run, against the other current folders, so a cross-folder
# conflict is refused here and asked again instead of failing later. A new incumbent folder moves WORK_DIR
# and the defaults derived from it; Get-CoworkerIncumbentChange decides what follows it. Returns new
# locations; the input is unchanged.
function Update-CoworkerInstallLocation {
    param(
        [Parameter(Mandatory)] [pscustomobject] $Locations,
        [Parameter(Mandatory)] [ValidateSet('incumbent', 'mainDb', 'configRoot', 'appRoot')] [string] $Id,
        [Parameter(Mandatory)] [pscustomobject] $Generation
    )
    $parserPath = Get-CoworkerBundledParserPath -Generation $Generation
    $keys = $script:CoworkerLocationKeys[$Id]
    $layout = $Locations.Layout | Select-Object *
    $mainDatabase = [string]$Locations.MainDatabase
    $workDir = [string]$Locations.IncumbentWorkDir
    $inspection = $Locations.Inspection
    $sources = $Locations.Sources.Clone()

    switch ($Id) {
        'appRoot' {
            $answer = Read-CoworkerLocationAnswer -LabelKey $keys.Label -PromptKey $keys.Prompt -FixKey $keys.Fix -Validate {
                param($Path)
                $value = Assert-CoworkerAppRootChoice -Path $Path -Layout $Locations.Layout -IncumbentWorkDir $Locations.IncumbentWorkDir
                $probe = $Locations.Layout | Select-Object *
                $probe.AppRoot = $value
                Assert-CoworkerInstallLocations -Layout $probe -MainDatabasePath $Locations.MainDatabase -IncumbentWorkDir $Locations.IncumbentWorkDir -ParserPath $parserPath
                $value
            }
            $layout.AppRoot = $answer.Value
        }
        'configRoot' {
            $answer = Read-CoworkerLocationAnswer -LabelKey $keys.Label -PromptKey $keys.Prompt -FixKey $keys.Fix -Validate {
                param($Path)
                $value = Assert-CoworkerConfigRootChoice -Path $Path -Layout $Locations.Layout -IncumbentWorkDir $Locations.IncumbentWorkDir
                $probe = $Locations.Layout | Select-Object *
                $probe.ConfigRoot = $value
                Assert-CoworkerInstallLocations -Layout $probe -MainDatabasePath $Locations.MainDatabase -IncumbentWorkDir $Locations.IncumbentWorkDir -ParserPath $parserPath
                $value
            }
            $layout.ConfigRoot = $answer.Value
        }
        'mainDb' {
            $answer = Read-CoworkerLocationAnswer -LabelKey $keys.Label -PromptKey $keys.Prompt -FixKey $keys.Fix -Validate {
                param($Path)
                $value = Assert-CoworkerMainDatabaseLocation -Path $Path -Layout $Locations.Layout
                Assert-CoworkerInstallLocations -Layout $Locations.Layout -MainDatabasePath $value -IncumbentWorkDir $Locations.IncumbentWorkDir -ParserPath $parserPath
                $value
            }
            $mainDatabase = [string]$answer.Value
        }
        'incumbent' {
            $answer = Read-CoworkerLocationAnswer -LabelKey $keys.Label -PromptKey $keys.Prompt -FixKey $keys.Fix -Validate {
                param($Path)
                Get-CoworkerIncumbentChange -Locations $Locations -Path $Path -ParserPath $parserPath
            }
            $change = $answer.Value
            $layout = $change.Layout
            $inspection = $change.Inspection
            $workDir = $change.WorkDir

            # The candidates below were checked inside the incumbent validator; one that did not fit there
            # is shown with its reason here and asked for, the same way the first resolution does it.
            $appKeys = $script:CoworkerLocationKeys['appRoot']
            $appRoot = Resolve-CoworkerLocationValue -Candidate $change.AppCandidate -CandidateSource $change.AppSource `
                -LabelKey $appKeys.Label -PromptKey $appKeys.Prompt -FixKey $appKeys.Fix -Validate {
                param($Path)
                $value = Assert-CoworkerAppRootChoice -Path $Path -Layout $layout -IncumbentWorkDir $workDir
                $probe = $layout | Select-Object *
                $probe.AppRoot = $value
                Assert-CoworkerConfigRootChoice -Path $probe.ConfigRoot -Layout $probe -IncumbentWorkDir $workDir | Out-Null
                $value
            }
            $layout.AppRoot = $appRoot.Value
            $sources['appRoot'] = $appRoot.Source

            $mainKeys = $script:CoworkerLocationKeys['mainDb']
            $database = Resolve-CoworkerLocationValue -Candidate $change.MainCandidate -CandidateSource $change.MainSource `
                -LabelKey $mainKeys.Label -PromptKey $mainKeys.Prompt -FixKey $mainKeys.Fix -Validate {
                param($Path)
                $value = Assert-CoworkerMainDatabaseLocation -Path $Path -Layout $layout
                Assert-CoworkerInstallLocations -Layout $layout -MainDatabasePath $value -IncumbentWorkDir $workDir -ParserPath $parserPath
                $value
            }
            $mainDatabase = [string]$database.Value
            $sources['mainDb'] = $database.Source

            # Guard only: every value above already passed this check, so a refusal here means a folder
            # changed on disk meanwhile and the install stops.
            Assert-CoworkerInstallLocations -Layout $layout -MainDatabasePath $mainDatabase -IncumbentWorkDir $workDir -ParserPath $parserPath
        }
    }
    $sources[$Id] = 'entered'
    return [pscustomobject]@{
        Layout           = $layout
        MainDatabase     = $mainDatabase
        IncumbentWorkDir = $workDir
        Inspection       = $inspection
        Sources          = $sources
        Summary          = (New-CoworkerLocationSummary -Layout $layout -MainDatabase $mainDatabase -Sources $sources)
    }
}

# Lists the four folders numbered and asks the operator to accept them or change one by number, so a folder
# taken from a default or the record is confirmed, never used unseen. Typed 'yes' accepts; any other answer
# re-asks, and too many in a row cancel, so an ambiguous answer never counts as consent. Changes are not
# capped: each one needs a valid typed path. Returns the accepted locations.
function Confirm-CoworkerInstallLocations {
    param(
        [Parameter(Mandatory)] [pscustomobject] $Locations,
        [Parameter(Mandatory)] [pscustomobject] $Generation
    )
    $current = $Locations
    $invalidAnswers = 0
    $showList = $true
    while ($true) {
        if ($showList) {
            Write-CoworkerLocationSummary -Summary $current.Summary -Warnings (Get-CoworkerLocationWarnings -Locations $current)
            $showList = $false
        }
        $count = @($current.Summary).Count
        $answer = Read-CoworkerLine -Prompt (Get-CoworkerText -Key 'loc.confirmPrompt' -Arguments @($count))
        if ($answer -ceq 'yes') { return $current }
        if ($answer -cin @(1..$count | ForEach-Object { [string]$_ })) {
            $current = Update-CoworkerInstallLocation -Locations $current -Id $current.Summary[[int]$answer - 1].Id -Generation $Generation
            $invalidAnswers = 0
            $showList = $true
            continue
        }
        Write-CoworkerText -Key 'loc.confirmInvalid' -Arguments @($count) -Color 'Yellow'
        $invalidAnswers++
        if ($invalidAnswers -ge $script:ManagerMaxPromptAttempts) {
            throw [System.OperationCanceledException]::new((Get-CoworkerText -Key 'prompt.noApproval'))
        }
    }
}

function Invoke-CoworkerGuidedInstall {
    param(
        [Parameter(Mandatory)] [pscustomobject] $Package,
        [Parameter(Mandatory)] [pscustomobject] $Generation,
        [Parameter(Mandatory)] [pscustomobject] $Layout
    )
    try {
        $status = Get-CoworkerManagerStatus -Layout $Layout -Generation $Generation
        if ($status.State -notin @('CleanInstall', 'RetainedData')) {
            Write-CoworkerText -Key 'op.refusedState' -Arguments @($status.State) -Color 'Red'
            return 1
        }
        Assert-CoworkerInteractiveConsole

        $locations = Resolve-CoworkerInstallLocations -Layout $Layout -Generation $Generation
        $locations = Confirm-CoworkerInstallLocations -Locations $locations -Generation $Generation
        # The state was read for the layout passed in; the confirmed folders decide it from here on.
        $statusLayout = $Layout
        $Layout = $locations.Layout
        $appRootChanged = -not [string]::Equals([string]$Layout.AppRoot, [string]$statusLayout.AppRoot, [StringComparison]::OrdinalIgnoreCase)
        $configRootChanged = -not [string]::Equals([string]$Layout.ConfigRoot, [string]$statusLayout.ConfigRoot, [StringComparison]::OrdinalIgnoreCase)
        if ($appRootChanged -or $configRootChanged) {
            $status = Get-CoworkerManagerStatus -Layout $Layout -Generation $Generation
            if ($status.State -notin @('CleanInstall', 'RetainedData')) {
                Write-CoworkerText -Key 'op.refusedState' -Arguments @($status.State) -Color 'Red'
                return 1
            }
        }

        Write-Host ''
        Write-CoworkerText -Key 'guided.why'
        Write-Host (Get-CoworkerText -Key 'guided.keep')
        $copyFootprint = Get-CoworkerMainDatabaseFootprint -DatabasePath $locations.MainDatabase
        Write-Host (Get-CoworkerText -Key 'guided.backup' -Arguments @(
                [math]::Round(($copyFootprint.DatabaseBytes + $copyFootprint.WalBytes) / 1MB), (Get-CoworkerMainBackupFolder)))
        Write-Host (Get-CoworkerText -Key 'guided.create' -Arguments @($Layout.ServiceName, $Layout.AppRoot, $Layout.ConfigRoot))
        Write-Host (Get-CoworkerText -Key 'guided.grant')
        Write-Host (Get-CoworkerText -Key 'guided.open' -Arguments @($Layout.Port))
        Write-Host (Get-CoworkerText -Key 'guided.not')
        Write-CoworkerText -Key 'guided.nothingYet' -Color 'Cyan'

        Read-CoworkerApproval -Question (Get-CoworkerText -Key 'guided.continue')

        $retained = @($status.RetainedNames)
        if ($status.State -eq 'RetainedData') {
            Write-CoworkerText -Key 'guided.retained' -Arguments @($retained -join ', ') -Color 'Yellow'
            Read-CoworkerApproval -Question (Get-CoworkerText -Key 'guided.retainedQ')
        }

        $inspection = Get-CoworkerInstallInspection -Layout $Layout -ParserPath (Get-CoworkerBundledParserPath -Generation $Generation)
        Write-CoworkerText -Key 'guided.envSummary' -Arguments @($inspection.InheritedKeyCount, $inspection.OverriddenKeyCount)
        foreach ($risk in $inspection.Risks) {
            Write-CoworkerText -Key 'guided.risk' -Arguments @($risk.Key, $risk.Category) -Color 'DarkYellow'
        }

        $mainDatabase = $locations.MainDatabase

        # The listing and ACL shown here are what the operator approves. They are captured now, before the
        # answer, and compared again at the final review and under the lock; nothing is refetched for display.
        $mainFolderApproved = Get-CoworkerMainFolderFact -DatabasePath $mainDatabase
        $listed = if ($mainFolderApproved.Names.Count) { $mainFolderApproved.Names -join ', ' } else { Get-CoworkerText -Key 'guided.noFiles' }
        Write-Host (Get-CoworkerText -Key 'guided.readText' -Arguments @($mainFolderApproved.Directory, $listed))
        Read-CoworkerApproval -Question (Get-CoworkerText -Key 'guided.readQ')
        Read-CoworkerApproval -Question (Get-CoworkerText -Key 'guided.inheritQ')

        Assert-CoworkerInstallDestination -Layout $Layout -MainDatabasePath $mainDatabase `
            -IncumbentWorkDir $inspection.IncumbentWorkDir -IncumbentAppPort $inspection.IncumbentAppPort -ShowWarnings

        $scope = Read-CoworkerNetworkScope
        Assert-CoworkerFirewallRuleNameAvailable -Port $Layout.Port -Scope $scope.Canonical
        $foreignSummary = Get-CoworkerForeignExposureNotice -Port $Layout.Port -AllowedRemoteAddress $scope.Canonical
        if ($foreignSummary) { Write-CoworkerText -Key 'guided.exposureWarn' -Arguments @($foreignSummary) -Color 'Yellow' }
        Read-CoworkerApproval -Question (Get-CoworkerText -Key 'guided.scopeQ' -Arguments @($Layout.Port, $scope.Canonical))

        Read-CoworkerApproval -Question (Get-CoworkerText -Key 'guided.windowQ')
        # Space is checked before any secret is asked, so a short volume costs the operator no typing.
        Assert-CoworkerMainBackupSpace -Path $script:CoworkerProtectedStateRoot -DatabasePath $locations.MainDatabase

        $pricingModel = Read-CoworkerPricingModel
        Write-CoworkerText -Key 'secret.keyNote'
        $managementKey = Read-CoworkerSecret -Prompt (Get-CoworkerText -Key 'secret.keyPrompt')
        $pricing = Invoke-CoworkerPricingProbe -BaseUrl $script:ManagerCreditManagerBaseUrl -Model $pricingModel -ManagementKey $managementKey
        Write-CoworkerPricingVerdict -Verdict $pricing
        if (-not $pricing.Ok) {
            Write-CoworkerText -Key 'pricing.blocked' -Color 'Red'
            return 1
        }
        $loginPassword = Read-CoworkerConfirmedSecret -Prompt (Get-CoworkerText -Key 'secret.loginPrompt') `
            -ConfirmPrompt (Get-CoworkerText -Key 'secret.loginConfirm')
        $loginPlain = Convert-CoworkerSecureToPlain -Secure $loginPassword
        $loginTrimmed = $loginPlain.Trim()
        $loginPlain = $null
        if ($loginTrimmed.Length -eq 0 -or $loginTrimmed -ceq $script:ManagerLoginPlaceholder) {
            throw (Get-CoworkerText -Key 'secret.loginInvalid')
        }

        # Built last so the file name carries the time of the review; the copy is created only after INSTALL.
        $mainBackupPath = Join-Path (Get-CoworkerMainBackupFolder) ('app-' + [DateTime]::UtcNow.ToString('yyyyMMdd\THHmmss\Z') + '.db')
        $approved = @{
            Scope = $scope.Canonical; Model = $pricingModel; MainDatabase = $mainDatabase
            MainFolderApproved = $mainFolderApproved; MainBackupPath = $mainBackupPath
        }
        $reviewSnapshot = Get-CoworkerInstallSnapshot -Layout $Layout -Generation $Generation -Status $status -Inspection $inspection `
            -MainDatabasePath $mainDatabase -MainFolderApproved $mainFolderApproved `
            -ScopeCanonical $scope.Canonical -PricingModel $pricingModel
        $fingerprint = Get-CoworkerSnapshotFingerprint -Snapshot $reviewSnapshot

        Write-Host ''
        Write-CoworkerText -Key 'review.heading' -Arguments @($fingerprint) -Color 'Cyan'
        Write-CoworkerText -Key 'guided.fingerprintNote'
        Write-CoworkerText -Key 'review.summary' -Arguments @($Package.Tag, $scope.Canonical, $scope.RangeCount, $scope.Count, $pricingModel)
        Write-CoworkerText -Key 'review.db' -Arguments @($mainDatabase, $mainBackupPath)
        $typed = Read-CoworkerLine -Prompt (Get-CoworkerText -Key 'review.installQ')
        if ($typed -cne 'INSTALL') { throw [System.OperationCanceledException]::new((Get-CoworkerText -Key 'review.installBad')) }

        return (Invoke-CoworkerInstallExecution -Package $Package -Generation $Generation -Layout $Layout -Approved $approved `
                -ReviewFingerprint $fingerprint -ManagementKey $managementKey -LoginPassword $loginPassword)
    }
    catch [System.OperationCanceledException] {
        Write-CoworkerText -Key 'op.canceled' -Color 'Yellow'
        return 0
    }
    catch {
        Write-CoworkerText -Key 'install.stoppedPre' -Arguments @((Get-CoworkerSanitizedText -Text $_.Exception.Message)) -Color 'Red'
        return 1
    }
}

function Invoke-CoworkerInstallExecution {
    param(
        [Parameter(Mandatory)] [pscustomobject] $Package,
        [Parameter(Mandatory)] [pscustomobject] $Generation,
        [Parameter(Mandatory)] [pscustomobject] $Layout,
        [Parameter(Mandatory)] [hashtable] $Approved,
        [Parameter(Mandatory)] [string] $ReviewFingerprint,
        [Parameter(Mandatory)] [securestring] $ManagementKey,
        [Parameter(Mandatory)] [securestring] $LoginPassword
    )
    $secretValues = @(
        (Convert-CoworkerSecureToPlain -Secure $ManagementKey)
        (Convert-CoworkerSecureToPlain -Secure $LoginPassword)
    )
    Enter-CoworkerOperationLock
    $previousScope = $null
    $changeStarted = $false
    try {
        $status = Get-CoworkerManagerStatus -Layout $Layout -Generation $Generation
        $inspection = Get-CoworkerInstallInspection -Layout $Layout -ParserPath (Get-CoworkerBundledParserPath -Generation $Generation)
        $currentSnapshot = Get-CoworkerInstallSnapshot -Layout $Layout -Generation $Generation -Status $status -Inspection $inspection `
            -MainDatabasePath $Approved.MainDatabase -MainFolderApproved $Approved.MainFolderApproved `
            -ScopeCanonical $Approved.Scope -PricingModel $Approved.Model
        if ((Get-CoworkerSnapshotFingerprint -Snapshot $currentSnapshot) -cne $ReviewFingerprint) {
            Write-CoworkerText -Key 'drift.values' -Color 'Red'
            return 1
        }
        Assert-CoworkerInstallDestination -Layout $Layout -MainDatabasePath $Approved.MainDatabase `
            -IncumbentWorkDir $inspection.IncumbentWorkDir -IncumbentAppPort $inspection.IncumbentAppPort

        Invoke-CoworkerMainBackup -Generation $Generation -MainDatabasePath $Approved.MainDatabase -BackupPath $Approved.MainBackupPath

        $intent = @{
            State = 'intent'; Operation = 'install'; Tag = $Package.Tag; PackageSha256 = $Package.Sha256
            ServiceName = $Layout.ServiceName; FirewallRuleName = $Layout.FirewallRuleName; Port = $Layout.Port
            AppRoot = $Layout.AppRoot; ConfigRoot = $Layout.ConfigRoot; NetworkScope = $Approved.Scope
            AclLedgerPath = (Join-Path $Layout.AppRoot 'acl-ledger.json'); StartedUtc = [DateTime]::UtcNow.ToString('o')
        }
        $previousScope = Read-CoworkerProtectedNetworkScope
        $changeStarted = $true
        Write-CoworkerReceiptSafe -Receipt $intent
        Save-CoworkerProtectedNetworkScope -Scope (ConvertTo-CoworkerNetworkScope -Text $Approved.Scope) | Out-Null

        $installArguments = @{
            KeeperZipPath                 = $Package.ZipPath
            KeeperSha256                  = $Package.Sha256
            MainSqlitePath                = $Approved.MainDatabase
            IncumbentAppRoot              = $Layout.IncumbentAppRoot
            AppRoot                       = $Layout.AppRoot
            ConfigRoot                    = $Layout.ConfigRoot
            ManagementKey                 = $ManagementKey
            LoginPassword                 = $LoginPassword
            ApproveIncumbentDirectoryRead = $true
            PricingModel                  = $Approved.Model
            CreditManagerBaseUrl          = $script:ManagerCreditManagerBaseUrl
            SuppressLocationWarnings      = $true
        }
        try {
            Invoke-CoworkerInstallScript -ScriptPath (Join-Path $Generation.BundleDir 'Install-CoworkerKeeper.ps1') `
                -Arguments $installArguments -Secrets $secretValues | Out-Null
        }
        catch {
            Restore-CoworkerPreviousScope -Previous $previousScope
            Write-CoworkerReceiptSafe -Receipt (Add-CoworkerReceiptFields -Receipt $intent -Fields @{ State = 'failed'; Reason = 'install script stopped' })
            Write-CoworkerText -Key 'install.failed' -Arguments @((Get-CoworkerFailureSummary -ErrorRecord $_ -Secrets $secretValues)) -Color 'Red'
            return 2
        }

        $verification = Invoke-CoworkerVerificationRun -Package $Package -Generation $Generation -Layout $Layout -Model $Approved.Model
        if ($verification.Passed) {
            Write-CoworkerReceiptSafe -Receipt (Add-CoworkerReceiptFields -Receipt $intent -Fields @{ State = 'completed'; VerifiedUtc = [DateTime]::UtcNow.ToString('o') })
            Write-CoworkerText -Key 'install.completed' -Color 'Green'
            return 0
        }
        Write-CoworkerReceiptSafe -Receipt (Add-CoworkerReceiptFields -Receipt $intent -Fields @{ State = 'verification-pending' })
        Write-CoworkerText -Key 'install.verifyPending' -Color 'Yellow'
        return 3
    }
    catch {
        $summary = Get-CoworkerFailureSummary -ErrorRecord $_ -Secrets $secretValues
        if ($changeStarted) {
            Write-CoworkerText -Key 'install.failedAfter' -Arguments @($summary) -Color 'Red'
            return 2
        }
        Write-CoworkerText -Key 'install.refused' -Arguments @($summary) -Color 'Red'
        return 1
    }
    finally {
        Exit-CoworkerOperationLock
    }
}

# ---------------------------------------------------------------------------
# Credit Manager plugin maintenance. Independent of the Keeper release: no tested pair is
# required. Order is fixed. The release tag and the staged candidate are proven BEFORE any
# downtime. The operator stops CPA by hand. Under the operation lock the reviewed fingerprint
# is rechecked, CPA and the DLL are proven stopped and unlocked, and a verified running
# Coworker is held for the window. The swap runs. The operator starts CPA by hand, and pricing
# decides whether Coworker resumes. A failed check leaves Coworker held.
# ---------------------------------------------------------------------------

# Paths derived from the active DLL. The swap record, attempt file, ledger and .backup folder
# all sit beside the DLL, which is where Update-CreditManagerDll.ps1 keeps them.
function Get-CoworkerCreditPaths {
    param([Parameter(Mandatory)] [string] $ActivePath)
    $targetDir = [IO.Path]::GetDirectoryName($ActivePath)
    $swapRecordPath = Join-Path $targetDir 'credit-manager.swap-record.txt'
    return [pscustomobject]@{
        ActivePath     = $ActivePath
        TargetDir      = $targetDir
        BackupDir      = Join-Path $targetDir '.backup'
        SwapRecordPath = $swapRecordPath
        AttemptPath    = Get-CmAttemptRecordPath -RecordPath $swapRecordPath
        LedgerPath     = Get-CmBackupLedgerPath -RecordDir $targetDir
    }
}

# The DLL is resolved on every run and never stored. Order: ask CPA, then derive it from the CPA
# service, process or config.yaml, then ask the operator for this run only.
function Read-CoworkerRequiredLine {
    param([Parameter(Mandatory)] [string] $Prompt)
    for ($attempt = 1; $attempt -le $script:ManagerMaxPromptAttempts; $attempt++) {
        $value = (Read-CoworkerLine -Prompt $Prompt).Trim().Trim('"').Trim()
        if ($value -ne '') { return $value }
        Write-CoworkerText -Key 'prompt.valueRequired' -Color 'Yellow'
    }
    throw [System.OperationCanceledException]::new((Get-CoworkerText -Key 'prompt.noValue'))
}

function Read-CoworkerReleaseTag {
    for ($attempt = 1; $attempt -le $script:ManagerMaxPromptAttempts; $attempt++) {
        $tag = Read-CoworkerRequiredLine -Prompt (Get-CoworkerText -Key 'plugin.tagPrompt')
        try { return (Resolve-CreditManagerRelease -Version $tag) }
        catch { Write-CoworkerText -Key 'plugin.tagInvalid' -Arguments @((Get-CoworkerSanitizedText -Text $_.Exception.Message)) -Color 'Yellow' }
    }
    throw [System.OperationCanceledException]::new((Get-CoworkerText -Key 'prompt.noValue'))
}

function Read-CoworkerCreditKey {
    Write-CoworkerText -Key 'plugin.keyPurpose'
    return (Read-CoworkerSecret -Prompt (Get-CoworkerText -Key 'secret.keyPrompt'))
}

# CPA may report the DLL path relative to its working directory or HTML-escaped, so the answer only
# counts when the file exists on disk under one unambiguous reading.
function Resolve-CoworkerCpaReportedPath {
    param([Parameter(Mandatory)] [pscustomobject] $Listing)
    if ([string]::IsNullOrWhiteSpace($Listing.Path)) { return $null }
    $reported = $Listing.Path
    if ([IO.Path]::IsPathRooted($reported)) {
        if (Test-Path -LiteralPath $reported -PathType Leaf) { return $reported }
        return $null
    }
    $roots = @($script:CpaInstallRoot)
    if ($Listing.PluginsDir -and [IO.Path]::IsPathRooted($Listing.PluginsDir)) { $roots += [IO.Path]::GetDirectoryName($Listing.PluginsDir.TrimEnd('\', '/')) }
    $hits = @($roots | Where-Object { $_ } | ForEach-Object { Join-Path $_ $reported } | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -Unique)
    if ($hits.Count -eq 1) { return $hits[0] }
    return $null
}

function Resolve-CoworkerCreditTarget {
    param(
        [AllowNull()] [securestring] $ManagementKey,
        [Parameter(Mandatory)] [pscustomobject] $Generation,
        [switch] $AllowMissing,
        [switch] $WillCreate
    )
    Write-CoworkerText -Key 'plugin.resolving'
    $path = $null
    $source = ''
    $loadedSha256 = ''
    if ($null -ne $ManagementKey) {
        try {
            $token = Convert-CoworkerSecureToPlain -Secure $ManagementKey
            $listing = Invoke-CpaPluginListRequest -BaseUrl $script:ManagerCreditManagerBaseUrl -BearerToken $token
            $path = Resolve-CoworkerCpaReportedPath -Listing $listing
            if ($path) { $source = 'cpa'; $loadedSha256 = [string]$listing.Sha256 }
        }
        catch {
            # A rejected key is known before any downtime; carrying on would only fail the pricing check
            # after the swap and leave Coworker held.
            if ($_.Exception.Message -match '\AHTTP 40[13]:') { throw (Get-CoworkerText -Key 'plugin.keyRejected') }
            Write-CoworkerText -Key 'plugin.cpaUnreachable' -Arguments @((Get-CoworkerSanitizedText -Text $_.Exception.Message)) -Color 'Yellow'
        }
    }
    $hits = @()
    if (-not $path) {
        try { $hits = @(Get-CmDerivedCreditTargets -ParserPath (Get-CoworkerBundledParserPath -Generation $Generation)) }
        catch {
            $hits = @()
            Write-CoworkerText -Key 'plugin.deriveFailed' -Arguments @((Get-CoworkerSanitizedText -Text $_.Exception.Message)) -Color 'Yellow'
        }
        if ($hits.Count -eq 1) { $path = [string]$hits[0]; $source = 'config' }
    }
    if (-not $path) {
        if ($hits.Count -gt 1) {
            Write-CoworkerText -Key 'plugin.ambiguous'
            for ($n = 0; $n -lt $hits.Count; $n++) { Write-Host ("  [{0}] {1}" -f ($n + 1), $hits[$n]) }
        }
        else {
            Write-CoworkerText -Key 'plugin.notFound' -Color 'Yellow'
        }
        $answer = Read-CoworkerRequiredLine -Prompt (Get-CoworkerText -Key 'plugin.pathPrompt')
        if ($answer -match '\A\d+\z' -and [int]$answer -ge 1 -and [int]$answer -le $hits.Count) { $path = [string]$hits[[int]$answer - 1] }
        else { $path = $answer }
        $source = 'operator'
    }
    $target = Assert-CmTargetPath -Path $path -AllowMissing:$AllowMissing -WillCreate:$WillCreate
    foreach ($finding in @($target.Findings)) {
        Write-CoworkerText -Key 'loc.warning' -Arguments @(Get-CoworkerSanitizedText -Text (Get-CoworkerText -Key $finding.Key -Arguments $finding.Arguments)) -Color 'Yellow'
    }
    $full = $target.Path
    $exists = Test-Path -LiteralPath $full -PathType Leaf
    if ($source -ceq 'cpa' -and $loadedSha256 -and $exists) {
        if ((Get-CmFileSha256 -Path $full) -ceq $loadedSha256) { $source = 'cpa-verified' }
        else { Write-CoworkerText -Key 'plugin.loadedMismatch' -Color 'Yellow' }
    }
    $sourceLabel = switch ($source) {
        'cpa-verified' { Get-CoworkerText -Key 'plugin.source.cpaVerified' }
        'cpa'          { Get-CoworkerText -Key 'plugin.source.cpa' }
        'config'       { Get-CoworkerText -Key 'plugin.source.config' }
        default        { Get-CoworkerText -Key 'plugin.source.operator' }
    }
    Write-CoworkerText -Key 'plugin.targetLine' -Arguments @($full, $sourceLabel)
    $paths = Get-CoworkerCreditPaths -ActivePath $full
    $paths | Add-Member -NotePropertyName Exists -NotePropertyValue $exists -Force
    $paths | Add-Member -NotePropertyName Source -NotePropertyValue $source -Force
    return $paths
}

# A leftover attempt file means a swap or restore never finished; changing the DLL on top of it
# would destroy the evidence Resolve needs.
function Assert-CoworkerCreditNoOpenAttempt {
    param([Parameter(Mandatory)] [pscustomobject] $Paths)
    if (Test-Path -LiteralPath $Paths.AttemptPath -PathType Leaf) { throw (Get-CoworkerText -Key 'plugin.recoverAttempt') }
}

function Get-CoworkerCreditFileHash {
    param([Parameter(Mandatory)] [string] $Path)
    $hash = Get-CoworkerFileSha256OrNull -Path $Path
    if ($null -eq $hash) { return 'none' }
    return $hash
}

# Maps the captured Win32_Service start mode to the value sc.exe config start= accepts.
function Get-CoworkerScStartMode {
    param(
        [Parameter(Mandatory)] [string] $StartMode,
        [bool] $DelayedAutoStart
    )
    switch ($StartMode) {
        'Auto' {
            if ($DelayedAutoStart) { return 'delayed-auto' }
            return 'auto'
        }
        'Manual' { return 'demand' }
        default { throw "Start type '$StartMode' cannot be restored by this tool; set it in services.msc." }
    }
}

# Reads Coworker's verified state. Coworker is "Untrusted" when its service exists but its installed
# files or identity fail the verified package, and such a service is never held.
function Get-CoworkerCreditCoworkerState {
    param(
        [Parameter(Mandatory)] [pscustomobject] $Layout,
        [Parameter(Mandatory)] [pscustomobject] $Generation
    )
    $identity = Get-CoworkerInstalledKeeperIdentity -Layout $Layout
    if (-not $identity.ServiceFound) {
        return [pscustomobject]@{ Kind = 'Absent'; Trusted = $false; Running = $false; StartMode = ''; DelayedAutoStart = $false }
    }
    $trust = Test-CoworkerInstalledKeeperTrust -Identity $identity -Generation $Generation -Layout $Layout
    $kind = 'Untrusted'
    if ($trust.Trusted) { $kind = 'Trusted' }
    $facts = Get-CoworkerServiceStartFacts -ServiceName $Layout.ServiceName
    return [pscustomobject]@{
        Kind             = $kind
        Trusted          = [bool]$trust.Trusted
        Running          = ((Get-CoworkerServiceRunState -ServiceName $Layout.ServiceName) -eq 'Running')
        StartMode        = [string]$facts.StartMode
        DelayedAutoStart = [bool]$facts.DelayedAutoStart
    }
}

# The reviewed fingerprint covers everything the operator approved: the resolved path and its live
# bytes, the staged candidate or restore source, the planned backup and Coworker's state. Any drift
# before the first write refuses the change.
function Get-CoworkerCreditFingerprint {
    param(
        [Parameter(Mandatory)] [pscustomobject] $Paths,
        [Parameter(Mandatory)] [pscustomobject] $Layout,
        [Parameter(Mandatory)] [pscustomobject] $Generation,
        [Parameter(Mandatory)] [string[]] $ChangeFacts
    )
    $coworker = Get-CoworkerCreditCoworkerState -Layout $Layout -Generation $Generation
    $facts = @("target=$($Paths.ActivePath)", "active=$(Get-CoworkerCreditFileHash -Path $Paths.ActivePath)") +
        $ChangeFacts +
        @("coworker=$($coworker.Kind)", "running=$($coworker.Running)", "start=$($coworker.StartMode)")
    return ($facts -join '|')
}

function Assert-CoworkerCreditNoJournal {
    if ($null -ne (Get-CoworkerJournal)) { throw (Get-CoworkerText -Key 'maint.interrupted') }
}

# The hold record is the durable, phased proof that this tool holds Coworker. It is a separate file
# from the install receipt and the journal. Phases: holding (before the first SCM change), held (after
# verified stopped and disabled), resuming (before any start-type or start change). Only a verified
# resume deletes it. Every use reconciles the exact record text, the bound package, service and path,
# and the live DLL. Nothing is defaulted: an unreadable or unknown record refuses.
function Get-CoworkerPluginHoldIntentPath {
    return Join-Path $script:CoworkerAppRoot 'plugin-hold-intent.json'
}

# Only the hold file itself is judged: a folder or link at its path is refused. The app folder is not
# checked here. It may be reached through a link or carry an ordinary inherited ACL, and the hold file
# is protected by its own DACL when it is written.
function Test-CoworkerPluginHoldIntentPresent {
    param([Parameter(Mandatory)] [string] $Path)
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if ($null -eq $item) { return $false }
    if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw (New-CoworkerReasonException -Key 'plugin.holdIntentInvalid' -Message (Get-CoworkerText -Key 'plugin.holdIntentInvalid'))
    }
    return $true
}

function Read-CoworkerPluginHoldIntentText {
    $path = Get-CoworkerPluginHoldIntentPath
    if (-not (Test-CoworkerPluginHoldIntentPresent -Path $path)) { return $null }
    return [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8)
}

function ConvertTo-CoworkerPluginHoldText {
    param([Parameter(Mandatory)] [hashtable] $Fields)
    $document = [ordered]@{ Schema = 3; Owner = 'plugin-hold' }
    foreach ($key in @('OperationId', 'Operation', 'ServiceName', 'KeeperTag', 'KeeperSha256', 'PriorStartMode',
            'PriorDelayedAutoStart', 'PriorRunning', 'ActivePath',
            'OriginalSha256', 'CandidateSha256', 'Phase', 'Written')) {
        $document[$key] = $Fields[$key]
    }
    return (ConvertTo-Json -InputObject $document -Depth 4)
}

# Refuses anything this tool did not write. A missing or altered field is never filled in.
function ConvertFrom-CoworkerPluginHoldIntent {
    param([Parameter(Mandatory)] [string] $Text)
    $invalid = New-CoworkerReasonException -Key 'plugin.holdIntentInvalid' -Message (Get-CoworkerText -Key 'plugin.holdIntentInvalid')
    try { $record = $Text | ConvertFrom-Json -ErrorAction Stop }
    catch { throw $invalid }
    if ($null -eq $record -or $record.Schema -notin @(2, 3) -or $record.Owner -cne 'plugin-hold') { throw $invalid }
    foreach ($name in @('OperationId', 'Operation', 'ServiceName', 'KeeperTag', 'KeeperSha256', 'PriorStartMode',
            'ActivePath', 'OriginalSha256', 'CandidateSha256', 'Phase', 'Written')) {
        if ([string]::IsNullOrWhiteSpace([string]$record.$name)) { throw $invalid }
    }
    if ($record.OperationId -cnotmatch '\A[0-9a-f]{32}\z' -or
        $record.Operation -cnotin @('update', 'create', 'restore') -or
        $record.Phase -cnotin @('holding', 'held', 'resuming') -or
        $record.PriorStartMode -cnotin @('Auto', 'Manual') -or
        $record.PriorRunning -isnot [bool] -or $record.PriorRunning -ne $true -or
        $record.PriorDelayedAutoStart -isnot [bool] -or
        $record.OriginalSha256 -cnotmatch '\A(none|[0-9a-f]{64})\z' -or
        $record.CandidateSha256 -cnotmatch '\A(none|[0-9a-f]{64})\z') {
        throw $invalid
    }
    if ($record.Schema -eq 2) {
        # Records written by earlier betas carry the retired declaration binding. They stay recoverable;
        # the legacy fields are shape-checked and then ignored, and the next phase write saves schema 3.
        foreach ($name in @('Binding', 'DeclarationHash')) {
            if ([string]::IsNullOrWhiteSpace([string]$record.$name)) { throw $invalid }
        }
        if ($record.Binding -cnotin @('declared', 'none') -or
            (($record.Binding -ceq 'none') -ne ($record.Operation -ceq 'create')) -or
            ($record.Binding -ceq 'none' -and $record.DeclarationHash -cne 'none') -or
            ($record.Binding -ceq 'declared' -and $record.DeclarationHash -cnotmatch '\A[0-9a-f]{64}\z')) {
            throw $invalid
        }
    }
    elseif (($record.OriginalSha256 -ceq 'none') -ne ($record.Operation -ceq 'create')) {
        throw $invalid
    }
    return [pscustomobject]@{
        Text                  = $Text
        OperationId           = [string]$record.OperationId
        Operation             = [string]$record.Operation
        ServiceName           = [string]$record.ServiceName
        KeeperTag             = [string]$record.KeeperTag
        KeeperSha256          = [string]$record.KeeperSha256
        PriorStartMode        = [string]$record.PriorStartMode
        PriorDelayedAutoStart = [bool]$record.PriorDelayedAutoStart
        ActivePath            = [string]$record.ActivePath
        OriginalSha256        = [string]$record.OriginalSha256
        CandidateSha256       = [string]$record.CandidateSha256
        Phase                 = [string]$record.Phase
    }
}

function Read-CoworkerPluginHoldIntent {
    $text = Read-CoworkerPluginHoldIntentText
    if ($null -eq $text) { return $null }
    return (ConvertFrom-CoworkerPluginHoldIntent -Text $text)
}

function Write-CoworkerPluginHoldIntent {
    param([Parameter(Mandatory)] [hashtable] $Fields)
    $path = Get-CoworkerPluginHoldIntentPath
    if (Test-CoworkerPluginHoldIntentPresent -Path $path) { throw (Get-CoworkerText -Key 'plugin.holdIntentExists') }
    $text = ConvertTo-CoworkerPluginHoldText -Fields $Fields
    [void](ConvertFrom-CoworkerPluginHoldIntent -Text $text)
    Write-CoworkerProtectedText -Path $path -Text $text
    return $text
}

# Moves the record to its next phase. The write happens only while the file still holds exactly the
# text this operation last proved; a record changed by anything else is never overwritten.
function Set-CoworkerPluginHoldPhase {
    param(
        [Parameter(Mandatory)] [string] $ExpectedText,
        [Parameter(Mandatory)] [ValidateSet('holding', 'held', 'resuming')] [string] $Phase
    )
    if ((Read-CoworkerPluginHoldIntentText) -cne $ExpectedText) { throw (Get-CoworkerText -Key 'plugin.holdIntentChanged') }
    $fields = @{}
    foreach ($property in ($ExpectedText | ConvertFrom-Json).PSObject.Properties) { $fields[$property.Name] = $property.Value }
    $fields['Phase'] = $Phase
    $text = ConvertTo-CoworkerPluginHoldText -Fields $fields
    [void](ConvertFrom-CoworkerPluginHoldIntent -Text $text)
    Write-CoworkerProtectedText -Path (Get-CoworkerPluginHoldIntentPath) -Text $text
    return $text
}

function Remove-CoworkerPluginHoldIntent {
    param([Parameter(Mandatory)] [string] $ExpectedText)
    $path = Get-CoworkerPluginHoldIntentPath
    if ((Read-CoworkerPluginHoldIntentText) -cne $ExpectedText) { throw (Get-CoworkerText -Key 'plugin.holdIntentChanged') }
    Remove-Item -LiteralPath $path -Force
    if (Test-Path -LiteralPath $path) { throw (Get-CoworkerText -Key 'plugin.holdIntentNotCleared') }
}

# Installs, removals, upgrades, rollbacks, journal recovery, scope adoption and every changing Credit
# Manager operation wait until the open hold is closed. Only the hold recovery itself may proceed.
function Assert-CoworkerNoPluginHold {
    if ($null -ne (Read-CoworkerPluginHoldIntent)) { throw (Get-CoworkerText -Key 'plugin.holdUnresolved') }
}

# Binds the record to the exact package and the bound service. The DLL path is the record's own;
# nothing else is stored or consulted.
function Assert-CoworkerHoldBinding {
    param(
        [Parameter(Mandatory)] [pscustomobject] $Record,
        [Parameter(Mandatory)] [pscustomobject] $Generation,
        [Parameter(Mandatory)] [pscustomobject] $Layout
    )
    if ($Record.KeeperTag -cne [string]$Generation.Tag -or $Record.KeeperSha256 -cne [string]$Generation.KeeperSha256 -or
        $Record.ServiceName -cne [string]$Layout.ServiceName) {
        throw (Get-CoworkerText -Key 'plugin.holdStale')
    }
}

# The live DLL must be exactly the original or exactly the candidate the record names. Any other bytes
# are drift; no state is guessed from them.
function Get-CoworkerHoldLiveState {
    param([Parameter(Mandatory)] [pscustomobject] $Record)
    $live = Get-CoworkerCreditFileHash -Path $Record.ActivePath
    if ($live -ceq $Record.CandidateSha256) { return 'candidate' }
    if ($live -ceq $Record.OriginalSha256) { return 'original' }
    throw (Get-CoworkerText -Key 'plugin.holdLiveDrift')
}

# Classifies the bound service against the record. Trust comes first: an untrusted or absent service is
# never held, resumed or started. A shape the phase does not allow is unknown and refuses.
function Get-CoworkerHoldShape {
    param(
        [Parameter(Mandatory)] [pscustomobject] $Record,
        [Parameter(Mandatory)] [pscustomobject] $Coworker
    )
    if (-not $Coworker.Trusted) { throw (Get-CoworkerText -Key 'plugin.coworkerUntrusted') }
    $priorMode = ($Coworker.StartMode -ceq $Record.PriorStartMode) -and ([bool]$Coworker.DelayedAutoStart -eq $Record.PriorDelayedAutoStart)
    $disabled = ($Coworker.StartMode -ceq 'Disabled')
    if ($Coworker.Running) {
        if ($priorMode) { $shape = 'prior-running' }
        elseif ($disabled) { $shape = 'disabled-running' }
        else { $shape = 'unknown' }
    }
    elseif ($disabled) { $shape = 'held' }
    elseif ($priorMode) { $shape = 'prior-stopped' }
    else { $shape = 'unknown' }
    $allowed = switch ($Record.Phase) {
        'holding'  { @('prior-running', 'disabled-running', 'prior-stopped', 'held') }
        'held'     { @('held', 'disabled-running') }
        'resuming' { @('held', 'disabled-running', 'prior-stopped', 'prior-running') }
    }
    if ($shape -cnotin $allowed) { throw (Get-CoworkerText -Key 'plugin.holdStateChanged') }
    return $shape
}

# Re-proves, under the lock, that the live DLL is exactly the state the operator reviewed. Any other
# bytes are drift, including a change between the two states the record names.
function Assert-CoworkerHoldLiveExpected {
    param(
        [Parameter(Mandatory)] [pscustomobject] $Record,
        [Parameter(Mandatory)] [string] $Expected
    )
    if ((Get-CoworkerHoldLiveState -Record $Record) -cne $Expected) { throw (Get-CoworkerText -Key 'plugin.holdLiveDrift') }
}

# Re-proves, under the lock, that the SCM shape is exactly the reviewed one. A shape change made by hand
# during the operator pause is refused, never resumed or held over.
function Assert-CoworkerHoldShapeExpected {
    param(
        [Parameter(Mandatory)] [pscustomobject] $Record,
        [Parameter(Mandatory)] [pscustomobject] $Coworker,
        [Parameter(Mandatory)] [string] $Expected
    )
    $shape = Get-CoworkerHoldShape -Record $Record -Coworker $Coworker
    if ($shape -cne $Expected) { throw (Get-CoworkerText -Key 'plugin.holdStateChanged') }
    return $shape
}

# Downloads and verifies the tagged release into a protected folder. Nothing outside that folder
# changes; the folder is removed when the operation ends.
function New-CoworkerCreditStage {
    param([Parameter(Mandatory)] [pscustomobject] $Release)
    $stageDir = New-CoworkerProtectedDirectory -Path (Join-Path (Get-CoworkerMaintenanceStagingRoot) ('credit-manager-' + [guid]::NewGuid().ToString('N')))
    try {
        $candidatePath = Get-CmVerifiedReleaseCandidate -Release $Release -StageDir $stageDir
    }
    catch {
        Remove-CoworkerCreditStage -Stage ([pscustomobject]@{ StageDir = $stageDir })
        throw
    }
    return [pscustomobject]@{ StageDir = $stageDir; CandidatePath = $candidatePath; Sha256 = (Get-CmFileSha256 -Path $candidatePath) }
}

function Remove-CoworkerCreditStage {
    param([AllowNull()] [pscustomobject] $Stage)
    if ($null -ne $Stage) { Remove-Item -LiteralPath $Stage.StageDir -Recurse -Force -ErrorAction SilentlyContinue }
}

function Write-CoworkerCreditReview {
    param(
        [Parameter(Mandatory)] [string] $Operation,
        [switch] $Downtime
    )
    $rows = @('why', 'what')
    if ($Downtime) { $rows += @('stay', 'check') }
    $rows += 'recover'
    foreach ($row in $rows) {
        $textKey = if ($row -in @('stay', 'check')) { "plugin.downtime.$row" } else { "plugin.$Operation.$row" }
        Write-Host ('  {0}: {1}' -f (Get-CoworkerText -Key "plugin.label.$row"), (Get-CoworkerText -Key $textKey))
    }
}

function Write-CoworkerCreditHoldNotice {
    param([Parameter(Mandatory)] [pscustomobject] $Coworker)
    if ($Coworker.Kind -ne 'Absent' -and $Coworker.Running) {
        Write-CoworkerText -Key 'plugin.holdNote' -Color 'Yellow'
        return
    }
    Write-CoworkerText -Key 'plugin.holdNone'
}

# Holds only a verified, running Coworker. The hold record is written before the first SCM change, so
# a crash after that change still leaves a record to recover from. A stopped or absent Coworker is
# left as it is and is never started later.
function Invoke-CoworkerCreditHold {
    param(
        [Parameter(Mandatory)] [pscustomobject] $Coworker,
        [Parameter(Mandatory)] [pscustomobject] $Paths,
        [Parameter(Mandatory)] [pscustomobject] $Layout,
        [Parameter(Mandatory)] [pscustomobject] $Generation,
        [Parameter(Mandatory)] [string] $Operation,
        [Parameter(Mandatory)] [string] $OriginalSha256,
        [Parameter(Mandatory)] [string] $CandidateSha256
    )
    if ($Coworker.Kind -eq 'Absent' -or -not $Coworker.Running) {
        return [pscustomobject]@{ Held = $false; Outcome = 'not-needed'; StartMode = ''; DelayedAutoStart = $false; IntentText = '' }
    }
    if (-not $Coworker.Trusted) { throw (Get-CoworkerText -Key 'plugin.coworkerUntrusted') }
    [void](Get-CoworkerScStartMode -StartMode $Coworker.StartMode -DelayedAutoStart $Coworker.DelayedAutoStart)
    $intentText = Write-CoworkerPluginHoldIntent -Fields @{
        OperationId           = [guid]::NewGuid().ToString('N')
        Operation             = $Operation
        ServiceName           = [string]$Layout.ServiceName
        KeeperTag             = [string]$Generation.Tag
        KeeperSha256          = [string]$Generation.KeeperSha256
        PriorStartMode        = [string]$Coworker.StartMode
        PriorDelayedAutoStart = [bool]$Coworker.DelayedAutoStart
        PriorRunning          = $true
        ActivePath            = [string]$Paths.ActivePath
        OriginalSha256        = $OriginalSha256
        CandidateSha256       = $CandidateSha256
        Phase                 = 'holding'
        Written               = [DateTime]::UtcNow.ToString('o')
    }
    $outcome = [string](Invoke-CoworkerServiceHold)
    if ($outcome -ceq 'held') { $intentText = Set-CoworkerPluginHoldPhase -ExpectedText $intentText -Phase 'held' }
    return [pscustomobject]@{
        Held             = ($outcome -ceq 'held')
        Outcome          = $outcome
        StartMode        = [string]$Coworker.StartMode
        DelayedAutoStart = [bool]$Coworker.DelayedAutoStart
        IntentText       = $intentText
    }
}

# Re-establishes the verified stopped and disabled hold after a failed resume or verification. The record
# moves to held only when the hold verifies; otherwise it keeps its phase for manual recovery.
function Invoke-CoworkerCreditRehold {
    param(
        [Parameter(Mandatory)] [pscustomobject] $Hold,
        [Parameter(Mandatory)] [string] $ExpectedText
    )
    if ((Invoke-CoworkerServiceHold) -ceq 'held') {
        Write-CoworkerText -Key 'plugin.reheld' -Color 'Yellow'
        return (Set-CoworkerPluginHoldPhase -ExpectedText $ExpectedText -Phase 'held')
    }
    Write-CoworkerText -Key 'plugin.reholdFailed' -Arguments @($Hold.StartMode) -Color 'Red'
    Write-CoworkerText -Key 'plugin.notProvenHeld' -Color 'Red'
    return $ExpectedText
}

# Brings a Coworker that an approved recovery left running but unproven back to the verified hold. The
# binding, the exact record text, the live DLL and the trusted identity are proven again under the lock
# first. Any drift, foreign identity or changed record refuses, changes nothing, and keeps the evidence.
function Invoke-CoworkerCreditReholdAfterAbort {
    param(
        [Parameter(Mandatory)] [string] $ExpectedText,
        [Parameter(Mandatory)] [pscustomobject] $Hold,
        [Parameter(Mandatory)] [pscustomobject] $Generation,
        [Parameter(Mandatory)] [pscustomobject] $Layout,
        [Parameter(Mandatory)] [string] $ExpectedLiveState,
        [Parameter(Mandatory)] [string] $ExpectedShape
    )
    Enter-CoworkerOperationLock
    try {
        try {
            Assert-CoworkerCreditNoJournal
            if ((Read-CoworkerPluginHoldIntentText) -cne $ExpectedText) { throw (Get-CoworkerText -Key 'plugin.holdIntentChanged') }
            $record = ConvertFrom-CoworkerPluginHoldIntent -Text $ExpectedText
            Assert-CoworkerHoldBinding -Record $record -Generation $Generation -Layout $Layout
            Assert-CoworkerHoldLiveExpected -Record $record -Expected $ExpectedLiveState
            [void](Assert-CoworkerHoldShapeExpected -Record $record -Coworker (Get-CoworkerCreditCoworkerState -Layout $Layout -Generation $Generation) -Expected $ExpectedShape)
        }
        catch {
            Write-CoworkerText -Key 'maint.refused' -Arguments @((Get-CoworkerSanitizedText -Text $_.Exception.Message)) -Color 'Red'
            Write-CoworkerText -Key 'plugin.notProvenHeld' -Color 'Red'
            return $ExpectedText
        }
        return (Invoke-CoworkerCreditRehold -Hold $Hold -ExpectedText $ExpectedText)
    }
    finally {
        Exit-CoworkerOperationLock
    }
}

# Starts Coworker only from a held or stopped-with-prior-mode shape. A Coworker already running with its
# prior start type is verified in place and never started a second time.
function Invoke-CoworkerCreditResume {
    param(
        [Parameter(Mandatory)] [pscustomobject] $Hold,
        [Parameter(Mandatory)] [pscustomobject] $Layout,
        [Parameter(Mandatory)] [string] $Shape
    )
    if ($Shape -ceq 'prior-running') { return }
    if ($Shape -ceq 'held') {
        Set-CoworkerServiceStartMode -ScStartMode (Get-CoworkerScStartMode -StartMode $Hold.StartMode -DelayedAutoStart $Hold.DelayedAutoStart)
    }
    Start-Service -Name $Layout.ServiceName -ErrorAction Stop
    if ((Get-CoworkerServiceRunState -ServiceName $Layout.ServiceName) -cne 'Running') {
        throw "service $($Layout.ServiceName) did not reach Running"
    }
}

# Pricing is the ground truth after restart: the probe is sent with the management key only as a
# bearer header, and its verdict is printed through the shared validator's output.
function Invoke-CoworkerCreditPricingGate {
    param(
        [Parameter(Mandatory)] [string] $Model,
        [AllowNull()] [securestring] $ManagementKey
    )
    $key = $ManagementKey
    if ($null -eq $key) {
        Write-CoworkerText -Key 'secret.keyNote'
        $key = Read-CoworkerSecret -Prompt (Get-CoworkerText -Key 'secret.keyPrompt')
    }
    $verdict = Invoke-CoworkerPricingProbe -BaseUrl $script:ManagerCreditManagerBaseUrl -Model $Model -ManagementKey $key
    Write-CoworkerPricingVerdict -Verdict $verdict
    return $verdict
}

# One locked resume window, shared by the downtime flow and hold recovery. Preconditions (no journal,
# the same hold record, Coworker verified stopped and disabled) refuse without touching the service: a
# refusal never stops a service this tool did not just verify. A failure after the first start re-holds
# Coworker and keeps the record. The record is deleted only after a verified run.
function Invoke-CoworkerCreditResumeWindow {
    param(
        [Parameter(Mandatory)] [pscustomobject] $Hold,
        [Parameter(Mandatory)] [string] $IntentText,
        [Parameter(Mandatory)] [pscustomobject] $Package,
        [Parameter(Mandatory)] [pscustomobject] $Generation,
        [Parameter(Mandatory)] [pscustomobject] $Layout,
        [Parameter(Mandatory)] [string] $Model,
        [Parameter(Mandatory)] [string] $ExpectedLiveState,
        [Parameter(Mandatory)] [string] $ExpectedShape
    )
    Enter-CoworkerOperationLock
    $text = $IntentText
    try {
        try {
            Assert-CoworkerCreditNoJournal
            if ((Read-CoworkerPluginHoldIntentText) -cne $text) { throw (Get-CoworkerText -Key 'plugin.holdIntentChanged') }
            $record = ConvertFrom-CoworkerPluginHoldIntent -Text $text
            Assert-CoworkerHoldBinding -Record $record -Generation $Generation -Layout $Layout
            Assert-CoworkerHoldLiveExpected -Record $record -Expected $ExpectedLiveState
            $shape = Assert-CoworkerHoldShapeExpected -Record $record -Coworker (Get-CoworkerCreditCoworkerState -Layout $Layout -Generation $Generation) -Expected $ExpectedShape
            if ($record.Phase -ceq 'holding' -or $shape -ceq 'disabled-running') {
                throw (Get-CoworkerText -Key 'plugin.holdStateChanged')
            }
        }
        catch {
            Write-CoworkerText -Key 'maint.refused' -Arguments @((Get-CoworkerSanitizedText -Text $_.Exception.Message)) -Color 'Red'
            Write-CoworkerText -Key 'plugin.holdIntentKept' -Color 'Yellow'
            return 2
        }
        try {
            if ($record.Phase -cne 'resuming') { $text = Set-CoworkerPluginHoldPhase -ExpectedText $text -Phase 'resuming' }
            Invoke-CoworkerCreditResume -Hold $Hold -Layout $Layout -Shape $shape
            $verification = Invoke-CoworkerVerificationRun -Package $Package -Generation $Generation -Layout $Layout -Model $Model
        }
        catch {
            Write-CoworkerText -Key 'plugin.resumeFailed' -Arguments @((Get-CoworkerSanitizedText -Text $_.Exception.Message)) -Color 'Red'
            $text = Invoke-CoworkerCreditRehold -Hold $Hold -ExpectedText $text
            return 2
        }
        if (-not $verification.Passed) {
            $text = Invoke-CoworkerCreditRehold -Hold $Hold -ExpectedText $text
            return 3
        }
        try { Remove-CoworkerPluginHoldIntent -ExpectedText $text }
        catch {
            Write-CoworkerText -Key 'plugin.resumeFailed' -Arguments @((Get-CoworkerSanitizedText -Text $_.Exception.Message)) -Color 'Red'
            $text = Invoke-CoworkerCreditRehold -Hold $Hold -ExpectedText $text
            return 2
        }
    }
    finally {
        Exit-CoworkerOperationLock
    }
    Write-CoworkerText -Key 'plugin.resumed' -Color 'Green'
    return 0
}

# The one downtime window shared by update, creation and restore. The caller has already proven the
# tag, staged candidate and review. Here the operator stops CPA by hand, the change is rechecked
# under the lock, Coworker is held if verified and running, the swap runs, the operator starts CPA
# by hand, and only a passing pricing probe lets Coworker resume.
function Invoke-CoworkerCreditDowntime {
    param(
        [Parameter(Mandatory)] [pscustomobject] $Paths,
        [Parameter(Mandatory)] [scriptblock] $Snapshot,
        [Parameter(Mandatory)] [string] $Reviewed,
        [Parameter(Mandatory)] [pscustomobject] $Coworker,
        [Parameter(Mandatory)] [string] $Model,
        [Parameter(Mandatory)] [scriptblock] $Change,
        [Parameter(Mandatory)] [pscustomobject] $Package,
        [Parameter(Mandatory)] [pscustomobject] $Generation,
        [Parameter(Mandatory)] [pscustomobject] $Layout,
        [Parameter(Mandatory)] [string] $Operation,
        [Parameter(Mandatory)] [string] $OriginalSha256,
        [Parameter(Mandatory)] [string] $CandidateSha256,
        [AllowNull()] [securestring] $ManagementKey
    )
    Write-CoworkerText -Key 'plugin.stopPrompt' -Color 'Yellow'
    Read-CoworkerTypedWord -Word 'STOPPED' -Question (Get-CoworkerText -Key 'plugin.stoppedQ')

    $hold = $null
    Enter-CoworkerOperationLock
    try {
        try {
            Assert-CoworkerCreditNoJournal
            if ((& $Snapshot) -cne $Reviewed) {
                Write-CoworkerText -Key 'maint.changed' -Color 'Red'
                return 1
            }
            Assert-CpaStopped
            Assert-CoworkerFileNotInUse -Path $Paths.ActivePath
        }
        catch {
            Write-CoworkerText -Key 'maint.refused' -Arguments @((Get-CoworkerSanitizedText -Text $_.Exception.Message)) -Color 'Red'
            return 1
        }
        $hold = Invoke-CoworkerCreditHold -Coworker $Coworker -Paths $Paths -Layout $Layout -Generation $Generation -Operation $Operation `
            -OriginalSha256 $OriginalSha256 -CandidateSha256 $CandidateSha256
        if ($hold.Outcome -ceq 'hold-failed') {
            Write-CoworkerText -Key 'plugin.holdFailed' -Color 'Red'
            Write-CoworkerText -Key 'plugin.holdIntentKept' -Color 'Yellow'
            return 2
        }
        $result = & $Change
        Write-CoworkerText -Key 'plugin.done' -Arguments @([string]$result.BackupPath) -Color 'Green'
        # Cleanup of an unused file must never turn a finished swap into a failure report.
        try {
            if (Remove-CmLegacyDeclaration -AppRoot $script:CoworkerAppRoot) { Write-CoworkerText -Key 'plugin.legacyDeclarationRemoved' }
        }
        catch { Write-CoworkerText -Key 'plugin.legacyDeclarationKept' -Arguments @((Get-CoworkerSanitizedText -Text $_.Exception.Message)) -Color 'Yellow' }
    }
    catch {
        Write-CoworkerText -Key 'plugin.failedAfter' -Arguments @((Get-CoworkerSanitizedText -Text $_.Exception.Message)) -Color 'Red'
        return 2
    }
    finally {
        Exit-CoworkerOperationLock
    }

    Write-CoworkerText -Key 'plugin.startPrompt' -Color 'Yellow'
    try {
        Read-CoworkerTypedWord -Word 'STARTED' -Question (Get-CoworkerText -Key 'plugin.startedQ')
        $verdict = Invoke-CoworkerCreditPricingGate -Model $Model -ManagementKey $ManagementKey
    }
    catch [System.OperationCanceledException] {
        Write-CoworkerText -Key 'plugin.heldUnverified' -Color 'Red'
        return 3
    }
    catch {
        Write-CoworkerText -Key 'plugin.failedAfter' -Arguments @((Get-CoworkerSanitizedText -Text $_.Exception.Message)) -Color 'Red'
        return 2
    }
    if (-not $verdict.Ok) {
        Write-CoworkerText -Key 'plugin.heldPricing' -Color 'Red'
        return 3
    }

    if (-not $hold.Held) {
        Write-CoworkerText -Key 'plugin.notHeld'
        return 0
    }

    return (Invoke-CoworkerCreditResumeWindow -Hold $hold -IntentText $hold.IntentText -Package $Package -Generation $Generation -Layout $Layout -Model $Model `
            -ExpectedLiveState 'candidate' -ExpectedShape 'held')
}

function Invoke-CoworkerCreditUpdate {
    param(
        [Parameter(Mandatory)] [pscustomobject] $Package,
        [Parameter(Mandatory)] [pscustomobject] $Generation,
        [Parameter(Mandatory)] [pscustomobject] $Layout
    )
    # Local refusals come first, so no secret is asked and no network is touched for a change that
    # cannot run.
    Assert-Administrator
    Assert-CoworkerCreditNoJournal
    $coworker = Get-CoworkerCreditCoworkerState -Layout $Layout -Generation $Generation
    if ($coworker.Kind -ceq 'Untrusted') { throw (Get-CoworkerText -Key 'plugin.coworkerUntrusted') }
    $key = Read-CoworkerCreditKey
    $paths = Resolve-CoworkerCreditTarget -ManagementKey $key -Generation $Generation -AllowMissing -WillCreate
    Assert-CoworkerCreditNoOpenAttempt -Paths $paths
    $release = Read-CoworkerReleaseTag
    $operation = if ($paths.Exists) { 'update' } else { 'create' }

    $stage = New-CoworkerCreditStage -Release $release
    try {
        if ($stage.Sha256 -ceq (Get-CoworkerCreditFileHash -Path $paths.ActivePath)) {
            Write-CoworkerText -Key 'plugin.noChange' -Color 'Green'
            return 0
        }
        $model = Read-CoworkerPricingModel
        $backupPath = '(none)'
        if ($paths.Exists) {
            $backupName = 'credit-manager-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6) + '.dll'
            $backupPath = Join-Path $paths.BackupDir $backupName
        }
        $snapshot = {
            Get-CoworkerCreditFingerprint -Paths $paths -Layout $Layout -Generation $Generation `
                -ChangeFacts @("candidate=$(Get-CmFileSha256 -Path $stage.CandidatePath)", "backup=$backupPath")
        }
        $reviewed = & $snapshot
        if ($paths.Exists) { Write-CoworkerText -Key 'plugin.liveLine' -Arguments @(Get-CoworkerCreditFileHash -Path $paths.ActivePath) }
        Write-CoworkerText -Key 'plugin.candidateLine' -Arguments @($stage.Sha256)
        Write-CoworkerCreditReview -Operation $operation -Downtime
        Write-CoworkerCreditHoldNotice -Coworker $coworker
        Read-CoworkerTypedWord -Word 'UPDATE' -Question (Get-CoworkerText -Key 'plugin.updateQ')

        $change = { Invoke-CmDllSwap -TargetPath $paths.ActivePath -CandidatePath $stage.CandidatePath -BackupPath $backupPath -RecordPath $paths.SwapRecordPath }
        return (Invoke-CoworkerCreditDowntime -Paths $paths -Snapshot $snapshot -Reviewed $reviewed -Coworker $coworker `
                -Model $model -Change $change -Package $Package -Generation $Generation -Layout $Layout -Operation $operation `
                -OriginalSha256 (Get-CoworkerCreditFileHash -Path $paths.ActivePath) -CandidateSha256 $stage.Sha256 -ManagementKey $key)
    }
    finally {
        Remove-CoworkerCreditStage -Stage $stage
    }
}

function Invoke-CoworkerCreditRestore {
    param(
        [Parameter(Mandatory)] [pscustomobject] $Package,
        [Parameter(Mandatory)] [pscustomobject] $Generation,
        [Parameter(Mandatory)] [pscustomobject] $Layout
    )
    Assert-Administrator
    Assert-CoworkerCreditNoJournal
    $coworker = Get-CoworkerCreditCoworkerState -Layout $Layout -Generation $Generation
    if ($coworker.Kind -ceq 'Untrusted') { throw (Get-CoworkerText -Key 'plugin.coworkerUntrusted') }
    $key = Read-CoworkerCreditKey
    $paths = Resolve-CoworkerCreditTarget -ManagementKey $key -Generation $Generation
    Assert-CoworkerCreditNoOpenAttempt -Paths $paths
    $ledger = Read-CmBackupLedger -Path $paths.LedgerPath
    if ($ledger.Count -eq 0) {
        Write-CoworkerText -Key 'plugin.restoreNone' -Color 'Yellow'
        return 1
    }
    Write-CoworkerText -Key 'plugin.restoreList'
    foreach ($name in @($ledger.Keys | Sort-Object)) { Write-Host "  - $name" }
    $chosen = Read-CoworkerRequiredLine -Prompt (Get-CoworkerText -Key 'plugin.restorePrompt')
    if (-not $ledger.ContainsKey($chosen)) {
        Write-CoworkerText -Key 'plugin.restoreNotLedger' -Color 'Red'
        return 1
    }
    $backupPath = Join-Path $paths.BackupDir $chosen
    $backupSha = [string]$ledger[$chosen]
    if ((Get-CoworkerCreditFileHash -Path $backupPath) -cne $backupSha) { throw (Get-CoworkerText -Key 'plugin.backupTampered') }
    if ((Get-CoworkerCreditFileHash -Path $paths.ActivePath) -ceq $backupSha) {
        Write-CoworkerText -Key 'plugin.noChange' -Color 'Green'
        return 0
    }
    $model = Read-CoworkerPricingModel

    $snapshot = {
        Get-CoworkerCreditFingerprint -Paths $paths -Layout $Layout -Generation $Generation `
            -ChangeFacts @("restore=$backupPath", "restoreSha=$(Get-CoworkerCreditFileHash -Path $backupPath)")
    }
    $reviewed = & $snapshot
    Write-CoworkerCreditReview -Operation 'restore' -Downtime
    Write-CoworkerCreditHoldNotice -Coworker $coworker
    Read-CoworkerTypedWord -Word 'RESTORE' -Question (Get-CoworkerText -Key 'plugin.restoreQ')

    $change = { Invoke-CmDllRestore -TargetPath $paths.ActivePath -BackupPath $backupPath -RecordPath $paths.SwapRecordPath }
    return (Invoke-CoworkerCreditDowntime -Paths $paths -Snapshot $snapshot -Reviewed $reviewed -Coworker $coworker `
            -Model $model -Change $change -Package $Package -Generation $Generation -Layout $Layout -Operation 'restore' `
            -OriginalSha256 (Get-CoworkerCreditFileHash -Path $paths.ActivePath) -CandidateSha256 $backupSha -ManagementKey $key)
}

# Completes a hold for a record still in holding, or re-establishes one for a held record whose service
# was started by hand. Runs under the lock; the record moves to held only when the hold verifies.
function Invoke-CoworkerCreditCompleteHold {
    param(
        [Parameter(Mandatory)] [string] $ExpectedText,
        [Parameter(Mandatory)] [pscustomobject] $Generation,
        [Parameter(Mandatory)] [pscustomobject] $Layout,
        [Parameter(Mandatory)] [string] $ExpectedLiveState,
        [Parameter(Mandatory)] [string] $ExpectedShape
    )
    Enter-CoworkerOperationLock
    try {
        try {
            Assert-CoworkerCreditNoJournal
            if ((Read-CoworkerPluginHoldIntentText) -cne $ExpectedText) { throw (Get-CoworkerText -Key 'plugin.holdIntentChanged') }
            $record = ConvertFrom-CoworkerPluginHoldIntent -Text $ExpectedText
            Assert-CoworkerHoldBinding -Record $record -Generation $Generation -Layout $Layout
            Assert-CoworkerHoldLiveExpected -Record $record -Expected $ExpectedLiveState
            [void](Assert-CoworkerHoldShapeExpected -Record $record -Coworker (Get-CoworkerCreditCoworkerState -Layout $Layout -Generation $Generation) -Expected $ExpectedShape)
        }
        catch {
            Write-CoworkerText -Key 'maint.refused' -Arguments @((Get-CoworkerSanitizedText -Text $_.Exception.Message)) -Color 'Red'
            return $null
        }
        if ((Invoke-CoworkerServiceHold) -cne 'held') {
            Write-CoworkerText -Key 'plugin.holdIntentKept' -Color 'Yellow'
            return $null
        }
        return (Set-CoworkerPluginHoldPhase -ExpectedText $ExpectedText -Phase 'held')
    }
    finally {
        Exit-CoworkerOperationLock
    }
}

# Closes an open hold from the plugin menu. Every refusal happens before any write, and each write
# re-reads the exact record text under the lock. Completing a hold needs typed HOLD; resuming needs typed
# RESUME and a passing pricing check after CPA is started by hand.
function Invoke-CoworkerCreditHoldRecovery {
    param(
        [Parameter(Mandatory)] [pscustomobject] $Package,
        [Parameter(Mandatory)] [pscustomobject] $Generation,
        [Parameter(Mandatory)] [pscustomobject] $Layout
    )
    Assert-Administrator
    $text = Read-CoworkerPluginHoldIntentText
    if ($null -eq $text) {
        Write-CoworkerText -Key 'plugin.noHoldIntent' -Color 'Yellow'
        return 0
    }
    $record = ConvertFrom-CoworkerPluginHoldIntent -Text $text
    Assert-CoworkerCreditNoJournal
    $attemptPath = (Get-CoworkerCreditPaths -ActivePath $record.ActivePath).AttemptPath
    if (Test-Path -LiteralPath $attemptPath -PathType Leaf) { throw (Get-CoworkerText -Key 'plugin.recoverAttempt') }
    Assert-CoworkerHoldBinding -Record $record -Generation $Generation -Layout $Layout
    $liveState = Get-CoworkerHoldLiveState -Record $record
    $shape = Get-CoworkerHoldShape -Record $record -Coworker (Get-CoworkerCreditCoworkerState -Layout $Layout -Generation $Generation)
    $needsHold = ($record.Phase -ceq 'holding') -or ($shape -ceq 'disabled-running')

    Write-CoworkerCreditReview -Operation 'recover-hold'
    if ($liveState -ceq 'original') { Write-CoworkerText -Key 'plugin.recoverOriginal' -Color 'Yellow' }
    if ($needsHold) {
        Read-CoworkerTypedWord -Word 'HOLD' -Question (Get-CoworkerText -Key 'plugin.completeHoldQ')
        $text = Invoke-CoworkerCreditCompleteHold -ExpectedText $text -Generation $Generation -Layout $Layout `
            -ExpectedLiveState $liveState -ExpectedShape $shape
        if ($null -eq $text) { return 2 }
        # The approved HOLD verified stopped and disabled, so the reviewed shape moves to held.
        $shape = 'held'
    }
    if ($shape -ceq 'prior-running') { Write-CoworkerText -Key 'plugin.resumeWarnRunning' -Color 'Yellow' }
    Read-CoworkerTypedWord -Word 'RESUME' -Question (Get-CoworkerText -Key 'plugin.recoverQ')

    # Approval is given. Any abort from here, including a canceled prompt, a failed pricing check or a
    # failed resume window, is re-held under the lock unless the service was already held.
    $hold = [pscustomobject]@{ StartMode = $record.PriorStartMode; DelayedAutoStart = $record.PriorDelayedAutoStart }
    $windowReached = $false
    $code = 2
    try {
        $model = Read-CoworkerPricingModel
        Write-CoworkerText -Key 'plugin.startPrompt' -Color 'Yellow'
        Read-CoworkerTypedWord -Word 'STARTED' -Question (Get-CoworkerText -Key 'plugin.startedQ')
        $verdict = Invoke-CoworkerCreditPricingGate -Model $model
        if (-not $verdict.Ok) {
            Write-CoworkerText -Key 'plugin.heldPricing' -Color 'Red'
            $code = 3
        }
        else {
            $windowReached = $true
            $code = Invoke-CoworkerCreditResumeWindow -Hold $hold -IntentText $text -Package $Package -Generation $Generation -Layout $Layout -Model $model `
                -ExpectedLiveState $liveState -ExpectedShape $shape
        }
    }
    catch [System.OperationCanceledException] {
        Write-CoworkerText -Key 'plugin.heldUnverified' -Color 'Red'
        $code = 3
    }
    catch {
        Write-CoworkerText -Key 'plugin.failedAfter' -Arguments @((Get-CoworkerSanitizedText -Text $_.Exception.Message)) -Color 'Red'
        $code = 2
    }
    if (-not $windowReached -and $shape -cne 'held') {
        [void](Invoke-CoworkerCreditReholdAfterAbort -ExpectedText $text -Hold $hold -Generation $Generation -Layout $Layout `
                -ExpectedLiveState $liveState -ExpectedShape $shape)
    }
    return $code
}

# Finalizes only when the live DLL already holds the attempted candidate, or discards only when it
# still holds the original. Any other state is refused and the attempt file is kept.
function Invoke-CoworkerCreditResolve {
    param([Parameter(Mandatory)] [pscustomobject] $Generation)
    Assert-Administrator
    # While a hold record is open, only the path it recorded may be resolved; otherwise the target is
    # found like any other run, without a key and tolerating a DLL that never got written.
    $record = Read-CoworkerPluginHoldIntent
    if ($null -ne $record) { $paths = Get-CoworkerCreditPaths -ActivePath (Get-CmSanitizedActivePath -Path $record.ActivePath) }
    else {
        # Same resolution as update, so the attempt is looked for where the update left it.
        $key = Read-CoworkerCreditKey
        $paths = Resolve-CoworkerCreditTarget -ManagementKey $key -Generation $Generation -AllowMissing
    }
    $attempt = Read-CmSwapRecord -Path $paths.AttemptPath
    if ($null -eq $attempt) {
        Write-CoworkerText -Key 'plugin.noAttempt' -Color 'Yellow'
        return 0
    }
    $fields = $attempt.Fields
    if (-not [string]::Equals([string]$fields['active_path'], $paths.ActivePath, [System.StringComparison]::OrdinalIgnoreCase)) {
        Write-CoworkerText -Key 'plugin.attemptPath' -Color 'Red'
        return 1
    }
    $observed = Get-CoworkerCreditFileHash -Path $paths.ActivePath
    if ($observed -ceq [string]$fields['candidate_sha256']) { $mode = 'finalize' }
    elseif ($observed -ceq [string]$fields['original_sha256']) { $mode = 'discard' }
    else {
        Write-CoworkerText -Key 'plugin.attemptUnknown' -Color 'Red'
        return 1
    }
    Write-CoworkerText -Key $(if ($mode -ceq 'finalize') { 'plugin.attemptFinalize' } else { 'plugin.attemptDiscard' })
    Write-CoworkerCreditReview -Operation 'resolve'
    Read-CoworkerTypedWord -Word 'RESOLVE' -Question (Get-CoworkerText -Key 'plugin.resolveQ')

    Enter-CoworkerOperationLock
    try {
        Assert-CoworkerCreditNoJournal
        if ((Get-CoworkerCreditFileHash -Path $paths.ActivePath) -cne $observed) {
            Write-CoworkerText -Key 'maint.changed' -Color 'Red'
            return 1
        }
        if ($mode -ceq 'finalize') {
            Write-CmSwapRecord -Path $paths.SwapRecordPath -Operation ([string]$fields['operation']) -ActivePath $paths.ActivePath `
                -OriginalSha256 ([string]$fields['original_sha256']) -CandidateSha256 ([string]$fields['candidate_sha256']) `
                -BackupPath ([string]$fields['backup_path']) | Out-Null
        }
        Remove-Item -LiteralPath $paths.AttemptPath -Force
        if (Test-Path -LiteralPath $paths.AttemptPath -PathType Leaf) { throw (Get-CoworkerText -Key 'plugin.attemptNotRemoved') }
    }
    finally {
        Exit-CoworkerOperationLock
    }
    Write-CoworkerText -Key 'plugin.resolved' -Color 'Green'
    return 0
}

function Invoke-CoworkerCreditAction {
    param(
        [Parameter(Mandatory)] [string] $Id,
        [Parameter(Mandatory)] [pscustomobject] $Package,
        [Parameter(Mandatory)] [pscustomobject] $Generation,
        [Parameter(Mandatory)] [pscustomobject] $Layout
    )
    try {
        if ($Id -cin @('update', 'restore')) { Assert-CoworkerNoPluginHold }
        switch ($Id) {
            'update'       { $outcome = Invoke-CoworkerCreditUpdate -Package $Package -Generation $Generation -Layout $Layout }
            'restore'      { $outcome = Invoke-CoworkerCreditRestore -Package $Package -Generation $Generation -Layout $Layout }
            'resolve'      { $outcome = Invoke-CoworkerCreditResolve -Generation $Generation }
            'recover-hold' { $outcome = Invoke-CoworkerCreditHoldRecovery -Package $Package -Generation $Generation -Layout $Layout }
            default   { throw "Unknown Credit Manager action '$Id'." }
        }
        return [int](@($outcome)[-1])
    }
    catch [System.OperationCanceledException] {
        Write-CoworkerText -Key 'op.canceled' -Color 'Yellow'
        return 0
    }
    catch {
        Write-CoworkerText -Key 'maint.refused' -Arguments @((Get-CoworkerSanitizedText -Text $_.Exception.Message)) -Color 'Red'
        return 1
    }
}

function Get-CoworkerCreditMenuActions {
    $ids = @('update', 'restore', 'resolve', 'back')
    if (Test-Path -LiteralPath (Get-CoworkerPluginHoldIntentPath) -PathType Leaf) { $ids = @('recover-hold') + $ids }
    return @($ids | ForEach-Object {
            [pscustomobject]@{ Id = $_; Label = (Get-CoworkerText -Key "plugin.sub.$_"); Enabled = $true; Reason = '' }
        })
}

# One menu entry for every Credit Manager operation. Each choice is a separate invocation that
# shows its own review and asks for its own typed approval.
function Invoke-CoworkerCreditMaintenanceMenu {
    param(
        [Parameter(Mandatory)] [pscustomobject] $Package,
        [Parameter(Mandatory)] [pscustomobject] $Generation,
        [Parameter(Mandatory)] [pscustomobject] $Layout
    )
    $actions = @(Get-CoworkerCreditMenuActions)
    Write-Host ''
    Write-Host (Get-CoworkerText -Key 'plugin.menu.title') -ForegroundColor Cyan
    Write-CoworkerMenu -Actions $actions
    $action = $null
    try {
        for ($attempt = 1; $attempt -le $script:ManagerMaxPromptAttempts -and $null -eq $action; $attempt++) {
            $choice = Read-CoworkerLine -Prompt (Get-CoworkerText -Key 'menu.choose')
            $choiceIndex = 0
            if ($choice -cmatch '\A[0-9]{1,4}\z' -and [int]::TryParse($choice, [ref]$choiceIndex) -and $choiceIndex -lt $actions.Count) { $action = $actions[$choiceIndex] }
            else { Write-CoworkerText -Key 'menu.invalid' -Color 'Yellow' }
        }
    }
    catch [System.OperationCanceledException] {
        Write-CoworkerText -Key 'op.canceled' -Color 'Yellow'
        return 0
    }
    if ($null -eq $action) {
        Write-CoworkerText -Key 'menu.attemptsEnded' -Color 'Yellow'
        return 0
    }
    if ($action.Id -ceq 'back') { return 0 }
    return (Invoke-CoworkerCreditAction -Id $action.Id -Package $Package -Generation $Generation -Layout $Layout)
}

function Invoke-CoworkerMenuAction {
    param(
        [Parameter(Mandatory)] [string] $Id,
        [Parameter(Mandatory)] [pscustomobject] $Package,
        [Parameter(Mandatory)] [pscustomobject] $Generation,
        [Parameter(Mandatory)] [pscustomobject] $Layout
    )
    if ($Id -cin @('install', 'remove', 'upgrade', 'rollback', 'recover', 'adopt')) {
        try { Assert-CoworkerNoPluginHold }
        catch {
            Write-CoworkerText -Key 'maint.refused' -Arguments @((Get-CoworkerSanitizedText -Text $_.Exception.Message)) -Color 'Red'
            return 1
        }
    }
    switch ($Id) {
        'status'  { return 0 }
        'install' { return (Invoke-CoworkerGuidedInstall -Package $Package -Generation $Generation -Layout $Layout) }
        'verify'  { return (Invoke-CoworkerVerifyOperation -Package $Package -Generation $Generation -Layout $Layout) }
        'pricing' { return (Invoke-CoworkerPricingOperation) }
        'plugin'  { return (Invoke-CoworkerCreditMaintenanceMenu -Package $Package -Generation $Generation -Layout $Layout) }
        'remove'  { return (Invoke-CoworkerRemovalOperation -Generation $Generation -Layout $Layout) }
        'upgrade' { return (Invoke-CoworkerUpgradeOperation -Package $Package -Generation $Generation -Layout $Layout) }
        'rollback' { return (Invoke-CoworkerRollbackOperation -Package $Package -Generation $Generation -Layout $Layout) }
        'recover' { return (Invoke-CoworkerRecoveryOperation -Package $Package -Generation $Generation -Layout $Layout) }
        'adopt'   {
            Enter-CoworkerOperationLock
            try { $status = Get-CoworkerManagerStatus -Layout $Layout -Generation $Generation }
            finally { Exit-CoworkerOperationLock }
            if ($null -eq $status.AdoptionCandidate -or -not $status.AdoptionCandidate.Ok) {
                Write-CoworkerText -Key 'adopt.changed' -Color 'Red'
                return 1
            }
            return (Invoke-CoworkerScopeAdoptionOperation -Layout $Layout -Candidate $status.AdoptionCandidate)
        }
        default {
            if ($Id.StartsWith('extension:')) {
                $extensionId = $Id.Substring('extension:'.Length)
                $extension = $script:CoworkerMenuExtensions | Where-Object { $_.Id -ceq $extensionId } | Select-Object -First 1
                if ($null -eq $extension) { throw "Menu extension '$extensionId' is not registered." }
                return [int](& $extension.Invoke @{ Package = $Package; Generation = $Generation; Layout = $Layout })
            }
            throw "Unknown menu action '$Id'."
        }
    }
}

# ---------------------------------------------------------------------------
# Session loop. Each iteration reloads locations (unless the caller passed a layout), checks that no
# operation lock is held, shows status and the menu, and reads one choice. Operations run one at a
# time. The loop ends at Exit, at `c` on the main menu, after three consecutive invalid entries, or
# on a package or lock integrity stop. The session code is the most severe operation result, and 0
# when no operation ran.
# ---------------------------------------------------------------------------

# Severity of a result, ranked 2 > 3 > 1 > 0. A code outside 0..3 counts as 2.
function Get-CoworkerSessionExitCode {
    param([Parameter(Mandatory)] [int] $Current, [Parameter(Mandatory)] [int] $Next)
    $rank = @{ 0 = 0; 1 = 1; 3 = 2; 2 = 3 }
    $currentCode = if ($rank.ContainsKey($Current)) { $Current } else { 2 }
    $nextCode = if ($rank.ContainsKey($Next)) { $Next } else { 2 }
    if ($rank[$nextCode] -gt $rank[$currentCode]) { return $nextCode }
    return $currentCode
}

function Invoke-CoworkerManagerSession {
    param(
        [pscustomobject] $Package,
        [pscustomobject] $Layout
    )
    $generation = Get-CoworkerTrustedGeneration -Package $Package
    $script:CoworkerActiveLanguage = Resolve-CoworkerLanguage -Package $Package
    Assert-Pwsh7 | Out-Null
    Assert-CoworkerInteractiveConsole | Out-Null
    $layoutFromCaller = $null -ne $Layout
    $sessionCode = 0
    $operationRan = $false
    $invalidEntries = 0
    try {
        while ($true) {
            try {
                if (-not $layoutFromCaller) {
                    Import-CoworkerDeploymentLocations
                    $Layout = Get-CoworkerDefaultLayout
                }
                if ($null -ne $global:CoworkerOperationLock) { throw (Get-CoworkerText -Key 'session.lockHeld') }
                $status = Get-CoworkerManagerStatus -Layout $Layout -Generation $generation
                if ($operationRan) { Write-CoworkerText -Key 'status.refreshed' }
                Write-CoworkerStatus -Status $status
                $actions = Get-CoworkerMenuActions -Status $status -CurrentTag $generation.Tag
                Write-CoworkerMenu -Actions $actions
            }
            catch {
                Write-CoworkerText -Key 'manager.stopped' -Arguments @((Get-CoworkerSanitizedText -Text $_.Exception.Message)) -Color 'Red'
                return (Get-CoworkerSessionExitCode -Current $sessionCode -Next 1)
            }

            $action = $null
            while ($null -eq $action) {
                try {
                    $choice = Read-CoworkerLine -Prompt (Get-CoworkerText -Key 'menu.choose')
                }
                catch [System.OperationCanceledException] {
                    Write-CoworkerText -Key 'session.stopped'
                    return $sessionCode
                }
                catch {
                    Write-CoworkerText -Key 'manager.stopped' -Arguments @((Get-CoworkerSanitizedText -Text $_.Exception.Message)) -Color 'Red'
                    return (Get-CoworkerSessionExitCode -Current $sessionCode -Next 1)
                }
                $choiceIndex = 0
                if ($choice -match '\A\d+\z' -and [int]::TryParse($choice, [ref]$choiceIndex) -and $choiceIndex -lt $actions.Count) {
                    $action = $actions[$choiceIndex]
                    $invalidEntries = 0
                }
                else {
                    $invalidEntries++
                    if ($invalidEntries -ge $script:ManagerMaxPromptAttempts) {
                        Write-CoworkerText -Key 'session.attemptsEnded' -Color 'Yellow'
                        return $sessionCode
                    }
                    Write-CoworkerText -Key 'menu.invalid' -Color 'Yellow'
                }
            }

            if ($action.Id -ceq 'exit') {
                Write-CoworkerText -Key 'session.stopped'
                return $sessionCode
            }
            if (-not $action.Enabled) {
                Write-CoworkerText -Key 'menu.unavailable' -Arguments @($action.Reason) -Color 'Yellow'
                continue
            }

            try {
                $generation = Get-CoworkerTrustedGeneration -Package $Package
            }
            catch {
                Write-CoworkerText -Key 'manager.stopped' -Arguments @((Get-CoworkerSanitizedText -Text $_.Exception.Message)) -Color 'Red'
                return (Get-CoworkerSessionExitCode -Current $sessionCode -Next 1)
            }

            $operationRan = $true
            try {
                $operationCode = [int](Invoke-CoworkerMenuAction -Id $action.Id -Package $Package -Generation $generation -Layout $Layout)
            }
            catch [System.OperationCanceledException] {
                Write-CoworkerText -Key 'op.canceled' -Color 'Yellow'
                $operationCode = 0
            }
            catch {
                Write-CoworkerText -Key 'op.failed' -Arguments @((Get-CoworkerSanitizedText -Text $_.Exception.Message)) -Color 'Red'
                $operationCode = 1
            }
            $sessionCode = Get-CoworkerSessionExitCode -Current $sessionCode -Next $operationCode
            if ($null -ne $global:CoworkerOperationLock) {
                Write-CoworkerText -Key 'manager.stopped' -Arguments @((Get-CoworkerText -Key 'session.lockHeld')) -Color 'Red'
                return (Get-CoworkerSessionExitCode -Current $sessionCode -Next 2)
            }
        }
    }
    catch {
        $stoppedCode = Get-CoworkerSessionExitCode -Current $sessionCode -Next 1
        Write-CoworkerText -Key 'manager.stopped' -Arguments @((Get-CoworkerSanitizedText -Text $_.Exception.Message)) -Color 'Red'
        return $stoppedCode
    }
}

# Entry point. Dot-sourcing (used by the offline tests) only defines the functions.
if ($MyInvocation.InvocationName -ne '.') {
    # Credit Manager swap, restore and record primitives come from the verified bundle, function-only.
    . (Join-Path $PSScriptRoot 'Update-CreditManagerDll.ps1') -FunctionsOnly
    $exitCode = 1
    try {
        $exitCode = Invoke-CoworkerManagerSession -Package $VerifiedPackage
    }
    catch {
        Write-CoworkerText -Key 'manager.stopped' -Arguments @((Get-CoworkerSanitizedText -Text $_.Exception.Message)) -Color 'Red'
        $exitCode = 1
    }
    [pscustomobject]@{ ExitCode = [int]$exitCode }
}
