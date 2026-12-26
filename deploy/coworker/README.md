# deploy/coworker

Independent deployment units for the coworker keeper installation (ref: DL-010).

Two supported deployment shapes; the scripts under `windows/` are the
supported path for the current rollout. Operators use the guided entry point
(`Start-CoworkerDeployment.ps1`, a separate release asset, see below); the scripts
under `windows/` remain the direct interface for maintainers and automation.

- **Windows (supported, scripts in `windows/`)**: registered service under the
  per-service virtual account `NT SERVICE\CPAUsageKeeperCoworker`, with WinSW v3
  as the wrapper binary that the SCM launches.
- **Linux (examples only)**: `cpa-coworker-keeper.example.service` and
  `docker-compose.coworker.example.yml` are starting points, not hardened
  artifacts — see the caveat below.

## Windows deployment scripts

**Deployment bundle.** The `coworker-deploy\` folder inside the Windows amd64
release zip (`cpa-usage-keeper_<tag>_windows_amd64.zip`) IS the deployment
bundle. Release CI assembles it on every tag as exactly 14 files: the nine
scripts under `windows/`, `Manage-CoworkerKeeper.ps1` (the release-only guided
controller), this README, `coworker-deploy-parser.exe`, `WinSW-x64.exe` and
`WinSW-LICENSE.txt`. Nothing binary is committed to git. The controller is
deliberately outside the nine installed scripts, so the installed set stays the
recovery set and current installs remain upgradeable.

- **Guided entry point.** `Start-CoworkerDeployment.ps1` is published as its own
  asset beside the Windows amd64 ZIP and its `checksums.txt`. It is never inside
  the ZIP, and it must not sit inside the installed application or work-data
  folders. Before running it, compare its SHA-256 with its row in the release
  `checksums.txt`, viewed on the official release page, and use `Unblock-File`
  only after that check. Keep the launcher, the ZIP and the checksum list in one
  folder outside the installed application and work data, then run
  `pwsh -NoProfile -File .\Start-CoworkerDeployment.ps1` from an elevated
  PowerShell 7.
  - **Source modes.** After the language prompt the launcher asks for the source;
    Enter selects `1`, which downloads from the official GitHub release, `2` uses
    local files. `-ReleaseTag <tag>` downloads that release directly, without a
    list query. `-PackagePath` or `-ChecksumPath` selects local files directly.
    `-ReleaseTag` cannot be combined with either local parameter. The launcher
    never switches source by itself: a failed download stops with a message that
    names the local fallback.
  - **Release list.** Mode `1` queries `https://api.github.com/repos/SSgumS/cpa-usage-keeper/releases?per_page=100`
    with a generic User-Agent and bounded timeouts. A release is listed only when
    it is not a draft, its tag is `v2.M.P-coworker-betaNN` (NN 01 to 99) at or
    above `v2.2.3-coworker-beta01`, and it carries exactly one
    `cpa-usage-keeper_<tag>_windows_amd64.zip` and one `checksums.txt`. Releases are
    numbered newest first by numeric M, P and NN. The picker gives three tries,
    Enter picks number 1 (the newest), and `q` cancels. Historical `v2.2.3-coworker-beta01` needs no launcher
    asset, so use the launcher from an approved checkout for it.
  - **Download addresses.** Only the fixed
    `https://github.com/SSgumS/cpa-usage-keeper/releases/download/<tag>/<file>`
    addresses are requested, for `checksums.txt` first and then the ZIP. No URL
    is taken from the operator or from the API response. Transient failures retry
    three times, and refusals (HTTP 401, 403, 429 and other client errors) and missing
    assets (HTTP 404) are not retried.
  - **Verification.** Every mode runs the same checks: exactly one checksum row
    for the ZIP name, the staged SHA-256, the ZIP layout (27 files, the 14-file
    bundle plus root and docs, with `Manage-CoworkerKeeper.ps1`), safe expansion,
    the `KeeperVersion` pin against the tag, the WinSW pin, and the disk inventory.
    A launcher inside the ZIP is refused, and a legacy 13-file package without the
    controller is refused. Nothing is extracted before the checksum row and the ZIP
    layout pass.
  - **Saved pair and reuse.** A GitHub download that verifies is published to
    `ProgramData\CoworkerKeeperDeployment\releases\<tag>\` (the ZIP and its
    `checksums.txt`) before dispatch. The folder is restricted to Administrators and
    SYSTEM, and it is created as a fresh folder and moved in with an atomic rename.
    The saved folder is kept after the launcher exits.
    - **Reuse.** A GitHub run for a tag that is already saved downloads
      `checksums.txt` again on every run and does not download the ZIP. The saved
      folder is reusable only when it passes the restricted-folder check, holds
      exactly the ZIP and `checksums.txt` (no subfolder, no link), and its
      `checksums.txt` is byte-identical to the fresh one. The saved ZIP is then copied
      into staging and verified there like a fresh download (checksum row, archive
      safety, layout, `KeeperVersion` and WinSW pins) with the fresh checksums, and
      the launcher prints `SavedReused`. Why refetch: it keeps the official
      `checksums.txt` as the trust anchor instead of an admin-writable local file,
      and it catches a re-published release, at the cost of one small request.
      Why a staged copy: the saved file cannot change between verification and
      use. GitHub mode therefore needs the network on every run; offline use is
      local mode (below).
    - **Replacement.** A saved folder that fails any check, or whose copy fails
      verification, is reported (`SavedInvalid`), removed without following links
      (a link at the folder or inside it is removed as a link, its target is never
      touched), and the ZIP is downloaded, verified and saved in its place. A bad
      cache never blocks the operator. If the folder cannot be removed
      (`SavedNotRemoved`), the run uses the fresh download from staging, saves
      nothing, and tells the operator to delete the folder as administrator.
    - **Still refused.** A failed `checksums.txt` download (exit 1; the saved pair
      stays untouched), a fresh ZIP that fails verification, a releases or
      deployment root that fails its restricted-folder check (they are security
      boundaries, not cache), and a race where another launcher saves a different
      pair between the check and the publish (`SavedMismatch`).
    - **Offline.** Use local mode on the saved folder (see Offline install).
  - **Dispatch.** After every check passes, the launcher dispatches the verified
    `Manage-CoworkerKeeper.ps1` in-process. The package's `ZipPath` is the staged ZIP
    under the staging folder, which stays in place until the manager returns; the
    retained saved pair is the `SourcePath` and sits outside staging. The dispatch
    contract is one result
    object with an `ExitCode` in 0..3; the launcher exits 2 when the controller
    throws or returns a malformed result, and 1 when it refuses before dispatch.
    Launcher and controller need Windows amd64, PowerShell 7 and an elevated
    interactive console; redirected input is refused. The staging folder is
    deleted on exit. The launcher's language prompt selects `en` (default) or
    `fa`; the language comes from the verified package.
- **Controller scope.** The controller is a menu loop. Each iteration re-reads the
  recorded locations (unless a layout was passed in by a test), checks that no
  operation lock is held, shows read-only status, rebuilds the menu from that
  status and reads one choice; it runs until the operator chooses Exit. There is
  no operation cap. Before every operation the verified package is proved again,
  because a long session would otherwise run scripts verified hours earlier; a
  failure, or an operation lock still held afterwards, ends the session. A disabled
  pick prints its reason and returns to the menu. `c` at the main menu ends the
  session like Exit, as do 3 consecutive invalid entries (the count resets after
  a valid number). A cancelled operation counts 0; an exception inside an
  operation prints the error, returns to the menu and counts 1. The session emits
  one `ExitCode` in 0..3: the most severe code among the operations that ran,
  ranked 2 > 3 > 1 > 0 (so a later success never masks an earlier "failed after
  change"), or 0 when none ran; the `status` action returns 0. A stale-trust
  state after a restore is not specially handled: status recomputes it from host
  facts, and a fresh launcher shows the same. The controller asks for a
  separate typed confirmation for every
  change (`yes` for approvals; `INSTALL`, `UPGRADE`, `RECOVER`,
  `REMOVE`, `PURGE`, `UPDATE`, `RESTORE`, `RESOLVE`,
  `STOPPED`, `STARTED`; `c` cancels). A machine-wide operation lock is held
  while it writes. Its review fingerprint covers SCM state, folder ACLs,
  the approved scope and retained data; network changes are not fingerprinted.
  Drift under the lock stops the operation with nothing changed.
- **Plugin hold and interruption.** Plugin maintenance (`UPDATE`, `RESTORE`,
  `RESOLVE`, `RECOVER HOLD`) only stops CPA when the
  operator does it by hand. For `UPDATE` (which also creates a missing DLL) and `RESTORE`, a verified
  running Coworker is held. The controller writes `plugin-hold-intent.json` in
  `<app root>`, a separate protected schema-3 record (a schema-2 record from an earlier beta is still read and is rewritten as schema 3 on its next phase change) that never touches the
  install receipt or the journal. Its phase moves in order. `holding` is written
  before the first SCM change. `held` is written only after the stop and the
  disabled start type are read back. `resuming` is written before any start-type
  or start change. The record is deleted only after a verified run. It stores a
  stable operation id, the exact package (Keeper tag and SHA-256), the service
  name, the prior start type and delayed flag, the running state, the resolved
  DLL path, and
  the original and candidate DLL SHA-256 values. Every use re-reads the exact
  record text under the lock and refuses if it changed. A failed start or
  verification re-holds the service, verified stopped and disabled, and moves the
  record to `held` only when that verifies. A failed re-hold leaves the record in
  its phase for manual recovery. Nothing starts the service at boot while the
  record is open. While a record is open, install, removal, upgrade,
  journal recovery, scope adoption and every changing Credit Manager operation
  are refused. `RECOVER HOLD` in the plugin menu closes the record. It refuses a
  damaged, altered, stale or other-tag record, an open journal or swap attempt,
  an untrusted service, a live DLL that is neither the original nor the
  candidate, and a service state the phase does not allow. A `holding` record,
  or a `held` record whose service was started by hand, needs typed `HOLD` to
  complete or re-establish the stop and disable. Resuming then needs typed
  `RESUME`, a hand-started CPA, and a passing pricing check. A Coworker already
  running with its prior start type is verified in place and never started
  twice. `RESOLVE` operates on the recorded target while a
  record is open, and it never changes the hold or the service. A Coworker that
  was stopped before the operation never gets a record and is never started. A
  Coworker that was not running is never held.
  Before the typed `RESUME` prompt, an already-running Coworker in its prior
  start mode produces a warning: if the operation is canceled or fails before it
  is verified, Coworker is stopped and disabled again. Rejected consent (a
  wrong typed word three times, which the prompt treats as cancellation) exits
  before any start, and a running Coworker is not re-held. After approval, a
  canceled step or a failed pricing check first re-proves the record, the
  trusted service identity and the live DLL under the lock. If all still match,
  the controller stops and disables Coworker and verifies that. If they do not
  match, or the hold cannot be verified, the record stays open and the
  controller warns that the hold is not proven. A failed start or verification
  inside the resume window re-holds Coworker the same way, without repeating the
  identity proof. An interrupted stop or disable of a Coworker that is still
  running needs typed `HOLD` before `RESUME`. CPA stop and start are always
  manual; the controller never stops or starts CPA.
  `RESOLVE` reconciles an interrupted swap attempt with the live DLL: if the
  live file equals the attempted candidate it writes the swap record, if it
  equals the original it only clears the attempt, and otherwise it changes
  nothing. It never changes the DLL.
- **Deployment locations.** Four locations are not fixed: the incumbent app
  folder (holds the incumbent `.env`), the coworker app folder (`AppRoot`), the
  Main database, and the coworker data folder (`ConfigRoot`). The protected state
  root `C:\ProgramData\CPAUsageKeeperCoworker` stays a machine constant, because
  the journal, ACL ledger and trust checks bind to it and it anchors the record
  itself.
  - **Defaults.** (The guided install derives the app folder as below; a direct
    `Install-CoworkerKeeper.ps1` without `-AppRoot` or a record uses the machine default.)
    Incumbent folder `C:\Program Files\CLIProxyAPI\cpa-usage-keeper`;
    app folder `cpa-usage-keeper-coworker` beside the incumbent folder, or
    `C:\Program Files\CLIProxyAPI\cpa-usage-keeper-coworker` when that sibling
    already holds other files, cannot be inspected, or draws an owner/ACL or link warning; Main DB `<incumbent WORK_DIR>\app.db`; `ConfigRoot` is
    `<user profile>\.cpa-usage-keeper-coworker`, with the profile read from the
    environment (empty profile means no default).
  - **Asking.** The guided install resolves all four right after the state check,
    before the first approval and before any write. A valid candidate is taken
    without a question at this step. An invalid one is shown with its reason and asked up to 3
    times; giving up prints every path checked and the fix, then cancels
    (exit 0, nothing written). Only a location that cannot be used is asked again: a missing incumbent folder or `.env`, a missing Main DB, a file at a folder path, an overlap (including with the Main database folder), a path that is not a full local path, a folder that already holds an installer file or `app.db` the coworker did not create, or a drive that is not available. Anything else is accepted with a `WARNING:` line under its row. An empty or unusable incumbent `WORK_DIR` draws a warning and the Main DB is asked with no default.
  - **Confirming.** All four are then listed numbered with their source (default,
    saved record or entered), so no folder is used unseen. The operator types
    `yes` to accept, a number to change that folder, or `c` to cancel; 3 other
    answers in a row cancel. A change is checked by its own rules and then
    against the other three folders (the same check review runs), is asked up
    to 3 times, and giving up cancels (exit 0, nothing written). Typing `c` at
    a folder's path prompt cancels the whole install, not just that change. A new
    incumbent folder re-derives, from itself, the app folder and the Main DB that
    are still marked default; a saved or entered app folder, and the data folder, must still
    fit the new incumbent folder and its `WORK_DIR` or the incumbent is asked
    again, and a saved or entered Main DB is kept only if it lies inside the new `WORK_DIR` and passes the hard Main DB checks, otherwise the new default replaces it. A new
    default that does not fit is shown with its reason and asked for. The list is printed again
    after each change, and the install state is recomputed from the accepted
    app and data folders before the preview.
    The accepted values are re-validated at review and again under the lock; any change in between refuses with exit 1 before a write. Of the folder ACLs only the Main DB folder's listing and ACL are part of that fingerprint; network changes are not. Warnings are printed under each listed folder, and typing `yes` accepts them. The guided controller passes `-SuppressLocationWarnings` to the installer, so the installer does not print them a second time; a direct run of `Install-CoworkerKeeper.ps1` omits the switch and prints each WARNING before it continues.
  - **Hard stops.** These are the only cases that re-prompt or stop: a path that is
    not fully qualified and local (UNC, `\\?\` or `\\.\` device prefixes and 8.3
    segments are refused); a file at a folder path; an overlap between the coworker
    roots, the incumbent folder, `WORK_DIR`, the Main DB folder and the protected state
    root, checked on the resolved target of a link or junction; a Main DB that is
    missing or is the coworker database itself; a non-standard app folder that already holds the install's payload files, `versions` or `pre-rollback-data`; a non-standard data folder that already holds an
    `app.db` (or its `-wal`/`-shm`) the record does not name; a drive that does not
    exist. Uninstall's purge also refuses a data folder not named
    `.cpa-usage-keeper-coworker`, and deletes nothing.
  - **Warnings.** Everything else is accepted and printed as a `WARNING:` line under
    the folder it concerns, with its consequence. App folder: name not
    `cpa-usage-keeper-coworker`; an owner or ACL chain that lets non-administrators
    write, delete or re-permission it; a reparse point on the path. A folder other
    users can write means any other local account there could replace the service
    program or `.env` (which holds the CPA management key) and so gain the service's
    access. The warning names that account; the current user is trusted.
    Data folder: name not `.cpa-usage-keeper-coworker` (purge deletes it recursively);
    not directly in a profile (the service gets inheritable Modify there); a drive root.
    Main DB: outside `WORK_DIR`; in a shared or protected folder; not SQLite (sync
    fails). `WORK_DIR` unknown or unusable. Free space short or unknown. A probe that cannot run (the owner and ACL, the ProfileList, a link, the Main database header or folder) is listed on its row as `Could not inspect ...`; nothing is refused for it.
  - **Record.** `Install-CoworkerKeeper.ps1` (its `-IncumbentAppRoot`,
    `-AppRoot`, `-ConfigRoot` and `-MainSqlitePath` parameters carry the choices) writes
    `deployment-locations.json` in `C:\ProgramData\CPAUsageKeeperCoworker`, after
    the path-safety assert and before the operation journal. The record is kept
    when the install unwinds and on uninstall, like `network-scope.json`, because
    recovery and removal need the locations of the last attempt. Only Install
    writes it; nothing rewrites it silently. `CoworkerKeeper.Common.ps1` reads it
    at dot-source, so every script and the controller (each iteration) use it;
    the launcher reads it separately to refuse source folders under the recorded
    `ConfigRoot` and incumbent folder. The protected state folder must be
    Administrators and SYSTEM only before the record is read. A record that is present but malformed, linked, wrong-owner or fails the hard stops above stops the script (fail closed); delete it only when no Coworker Keeper is installed. Warnings are never re-evaluated at script start.
  - **Precedence.** Record, then defaults. When a record exists, defaults are not
    consulted; in the guided install the record values are the first candidates.
  - **Known limitation.** Release scripts that predate the record, for
    example ones restored by the undo of a failed upgrade, do not know the record. Older release scripts that still enforce the app folder name and ACL on the record throw at dot-source on a record with a non-standard `ConfigRoot` leaf or a weak-ACL `AppRoot`; a direct-CLI rollback to such a script against a record written by this build stops there.
  - **No record.** `ConfigRoot` defaults to the current user's profile. An install
    made from another Windows account than the current one is not found, and
    uninstall refuses on its receipt check (fail closed).
- **Network scope.** The guided install asks for a comma-separated list of
  IPv4 hosts, CIDR blocks and `a-b` ranges, or the keyword `private` for all
  RFC1918 space (`10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`). There is no
  size cap and no connected-subnet requirement, but every entry must lie
  entirely inside RFC1918; public space, link-local, loopback, `100.64.0.0/10`,
  `Any`, `*` and empty input are refused. Entries are merged into a sorted
  set, so the canonical text depends only on the address set. The firewall
  rule receives one remote-address token per range, and a live rule is compared
  by address set, not by string, so order, mask form (`/255.255.255.0`) and
  merged ranges do not cause drift. The approved scope is saved as protected,
  nonsecret configuration in `network-scope.json` under the protected state
  root: a single scope of at most 256 addresses is written as schema 1 (still
  readable by older releases), anything wider or multi-range as schema 2, which
  an older release refuses to load (re-approve a single small scope before
  rolling back to one). Schema 1 files keep loading as written, even if they
  predate the private-space rule. Every consumer (registration, probes, gates,
  upgrade, rollback) reads that record. Adoption of an existing owned rule is a
  separate menu action that records the scope without touching the firewall.
- **Direct scripts.** The scripts under `windows/` keep their parameter
  interfaces and exit codes. They do not show the guided review and do not ask
  for a network scope. Without a recorded approved scope, the direct install
  path uses the release default `CoworkerAllowedRemoteAddress = 'Any'`, which
  opens TCP 8319 from any address on a Domain or Private network, so the
  default also covers a domain network. The direct CLI also keeps the
  `-ApproveIncumbentDirectoryRead` switch and the `-PurgeData -ConfirmPurge`
  guard, which also refuses a config root not named `.cpa-usage-keeper-coworker`. Operator installs go through the guided controller. Run scripts from the release, not from the install folder, where other users may be able to write.
- **Tested release pair.** The controller offers an upgrade only from the one
  source release in `$script:ManagerTestedReleasePairs` in
  `Manage-CoworkerKeeper.ps1`: the newest coworker release published before this
  one. The entry pins the SHA-256 of the 12 installed files as the published
  source ZIP holds them, so the operator supplies no old ZIP, tag or checksum
  list. One changed byte in an installed file refuses the upgrade before any
  write. There is no guided rollback.
  - **Adding the next pair.** Nothing to do by hand.
    `scripts/release-coworker.sh <tag>` picks the newest published beta below the
    tag, checks its ZIP against the published checksum, writes the tags and hashes
    into the entry (never from git: ZIP scripts are CRLF) and commits it with the
    `KeeperVersion` pin. `--rehearse` and `--test-only` do the same for the next
    beta in a temporary copy and leave the tracked files unchanged.
- **Guided upgrade.** Choose "Upgrade Coworker Keeper", read the summary and type
  `UPGRADE`; nothing else is asked. The service must be running. The current
  version must pass every check before downtime, and free space must hold the
  recovery point and one rollback archive. After the swap, checks the new program
  cannot influence (Main health, Credit Manager pricing, database read access, ACL
  ledger) only warn. The keeper must copy every table from Main: a table that
  fails in two sync rounds for a reason other than an unreachable or busy source
  undoes the upgrade; tables not copied in time warn and keep it. A failed upgrade
  that was undone says that the previous version is running (exit 3); one that
  did not finish says to choose the Recover item (exit 2).
- **Recovery.** "Recover an interrupted operation" asks only for `RECOVER`. It
  proves the service identity, `winsw.exe` and the recovery point, then ends with
  the previous version running, or the new one when its scripts were already
  refreshed, and says which.
- **Direct upgrade.** Maintainers can run the release's own scripts instead. From
  an elevated PowerShell 7, in a folder outside the installed application and
  work-data folders that holds the release's Windows amd64 ZIP and
  `checksums.txt`:

  ```powershell
  $zip = Join-Path (Get-Location) 'cpa-usage-keeper_<tag>_windows_amd64.zip'
  $sha = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash
  Select-String -LiteralPath .\checksums.txt -SimpleMatch (Split-Path $zip -Leaf)
  # Stop unless $sha equals the ZIP's row above.
  Unblock-File -LiteralPath $zip
  Expand-Archive -LiteralPath $zip -DestinationPath (Join-Path (Get-Location) 'release') -Force
  $bundle = Join-Path (Get-Location) 'release\cpa-usage-keeper_<tag>_windows_amd64\coworker-deploy'
  & (Join-Path $bundle 'Upgrade-CoworkerKeeper.ps1') -KeeperZipPath $zip -KeeperSha256 $sha
  ```

  It runs the same gates and undoes itself the same way. If it is interrupted, run
  `& (Join-Path $bundle 'Rollback-CoworkerKeeper.ps1') -RecoverInterrupted` from the
  same `coworker-deploy` folder; it restores the saved set and completes the journal
  only after `/readyz`. Any later return to `v2.2.3-coworker-beta08` or
  `v2.2.3-coworker-beta09` needs `-RestoreDatabase` (see Rollback after archive
  moves); those builds are only ever a safe result as the automatic undo of a
  failed upgrade.

- **Trust.** Verify the zip against the release `checksums.txt` before
  extracting. The release publishes `Start-CoworkerDeployment.ps1` beside the ZIP
  as a separate asset, with its own row in the same `checksums.txt`; the ZIP never
  contains it. The parser has no hardcoded digest; it is trusted through the
  zip's checksum row, the same chain the keeper zip uses. WinSW keeps its
  SHA-256 pin in `windows/CoworkerKeeper.Common.ps1` because its origin is
  external; CI checks that pin before zipping and the installer checks it again.
- **Parser.** `coworker-deploy-parser.exe` (built from
  `cmd/coworker-deploy-parser`) parses the incumbent `.env`, CPA command lines
  and CPA `config.yaml` with the real libraries. Resolution order: explicit
  `-ParserPath`, the copy beside the scripts, the installed copy. There is no
  download lane. `Install-CoworkerKeeper.ps1 -ParserSha256` hash-checks an
  explicit `-ParserPath`.
- **WinSW.** Install order: explicit `-WinSWPath`, the copy beside the scripts,
  the pinned download. All lanes verify the same pin.
- **Offline install.** Operator path: choose source `2` (or pass `-PackagePath`
  and/or `-ChecksumPath`); no network access is needed. The location question
  defaults (Enter) to the saved-release folder
  `ProgramData\CoworkerKeeperDeployment\releases`, computed read-only and never
  created in local mode. A location is a ZIP or a folder. A folder lists, newest
  first, the release ZIPs directly inside it plus each direct child folder whose
  name is a valid release tag and holds that tag's ZIP (one level deep; link
  children are skipped and never followed). Tags the GitHub picker would hide
  (malformed, below the floor) are not listed and are counted (`LocalHidden`); the
  floor applies to a direct ZIP as well. One entry is picked automatically,
  several give a numbered list or accept another path. A missing or empty default
  asks for a path instead of failing. `-PackagePath` accepts a file or a folder
  (a folder skips the location question); `-SearchDirectory` is an internal
  parameter whose default is the releases root. Checksum source: an explicit
  `-ChecksumPath` wins; a release inside
  `releases\<tag>` uses its own `checksums.txt` without the `YES` question only
  when that folder passes the saved-pair checks (restricted ACL, exactly the two
  files, no links), because the launcher wrote it there; any other folder, including a
  copy of a release made elsewhere, still needs a typed `YES` for its sibling
  `checksums.txt` or a typed checksum path. Verification after selection is
  identical to a download. Scripts,
  parser and WinSW come from the bundle. Direct path (maintainers): verify and extract the release
  zip, then run `coworker-deploy\Install-CoworkerKeeper.ps1 -KeeperZipPath
  <that zip> -KeeperSha256 <its row in checksums.txt>`. Scripts, parser and WinSW
  come from the bundle in both paths.

Maintainer runbook:

Release with `scripts/release-coworker.sh <tag>` from WSL, never by hand. It
commits the pin, runs the tests on Linux and on the local Windows, and only then
pushes `coworker` and the tag; the release run repeats the full CI before it
publishes; betas skip only the container image build. Between the two, the elevated task rehearses the guided upgrade with
the real release ZIPs under a second service identity (`--rehearse` runs only
that) and checks that the live deployment did not change. The rehearsal is one
elevated run from the newest published beta below the version being built, with a
15 minute limit; it prints the seconds of each phase and warns above 8 minutes in
total. Its sandbox keeper syncs every 3 seconds after the install, and a source
release without the bulk firewall lookup gets it in the rewritten copy. Its service,
firewall rule, processes, listeners and folders must be gone afterwards. Only a
rehearsal service profile that Windows still holds loaded is a warning, and a
later run removes it once unloaded. The Windows run is elevated, because several checks execute only for
an administrator, through a scheduled task registered once with `--setup`. Any
program under that Windows account can start the task and gain administrator
rights.
The script handles the pin, the branch and the push order. The base version in
the tag, the parser build check and the dev-zip rule below stay manual:

1. Tag every coworker release `v<upstream-base-version>-coworker-betaNN`, where
   the base version matches the upstream release integrated into the coworker
   branch (for example `v2.2.3-coworker-beta01` on upstream `v2.2.3`).
   Increment `NN` (01 to 99) for each successive release on the same base;
   restart at `01` for a new upstream version.
   Every tag needs a commit that first bumps `$script:KeeperVersion` in
   `Common.ps1` to the exact tag. `release-policy.yml` fails the release
   (Docker and binaries) when the pin differs from the tag.
   Source ancestry: push the `coworker` branch before its tag. Plain
   `v2.x.y-betaNN` tags are also accepted and route to the `coworker` branch as
   prereleases. v2 stable tags sit on `main`; v1 tags (stable and beta) sit on
   `release/v1`.
2. After changing parser source or its dependencies, run
   `scripts/build-coworker-deploy-parser.sh <out.exe>` to confirm it builds.
   CI builds the shipped binary; its digest depends on the toolchain, so there
   is nothing to compare.
3. Dev zips (`dev-binaries.yml`) ship no bundle and are not deployable.


| Script | What it does |
| --- | --- |
| `scripts/Start-CoworkerDeployment.ps1` | Operator entry point, published as a separate release asset beside the Windows ZIP and never inside it. Language prompt, source prompt (GitHub release or local files; Enter chooses GitHub), `-ReleaseTag` direct download, numbered release picker, staging under `ProgramData\CoworkerKeeperDeployment\staging` (admin-only, owned marker, removed on exit), a verified GitHub pair saved under `ProgramData\CoworkerKeeperDeployment\releases\<tag>` (kept, reused on later runs after `checksums.txt` is refetched, replaced when invalid), local mode defaulting to that folder with a version list, source folders refused from the deployment-locations record, checksum and package-shape verification, then in-process dispatch of the verified controller. Exit codes: controller's 0..3; 2 when the controller fails; 1 when refused before dispatch. Not part of the 14-file bundle. |
| `windows/Manage-CoworkerKeeper.ps1` | Release-only guided controller, part of the 14-file bundle and not one of the nine installed scripts. Read-only status, then a menu loop until Exit (exit code = most severe operation code, 2 > 3 > 1 > 0): guided install (resolves the incumbent folder, Main DB and coworker data folder before any approval; takes a checked Main database backup after `INSTALL`), install with retained-data adoption, read-only verify and pricing probe, Credit Manager plugin maintenance, scope adoption, guided removal (separate PURGE and REMOVE confirmations), and journal-directed recovery. Upgrade is offered for a pinned source release; there is no guided rollback. Its status states are clean install, retained data, running, stopped, upgradable, interrupted, mixed and unknown. |
| `windows/Install-CoworkerKeeper.ps1` | Validates inputs (destination, free space, firewall rule name collision and an other-rules warning, port and path independence) before any directory creation or mutation, verifies the binary, resolves the bundled deployment parser and renders the env in memory, prompts for secrets with hidden input (`-ManagementKey` and `-LoginPassword` are `SecureString`), registers the service STOPPED so the virtual account becomes resolvable, adds additive ACL grants (the incumbent directory Read ACE only with `-ApproveIncumbentDirectoryRead` after listing the directory's direct file names, recorded in `acl-ledger.json`), creates `versions` with a protected DACL, installs the payload (binary, WinSW from explicit/bundle/pinned download, parser, nine scripts), publishes `.env` with its protected DACL at creation via one atomic rename, then completes registration, firewall, and gates. Failure unwinds only what this attempt did: files it created are deleted, files it OVERWROTE are restored from unique per-attempt backups, each additive grant is reversed only while the live DACL still matches the recorded delta, and a firewall rule it created is removed. Data trees are never deleted, and never-created artifacts are never removed. Once the commit is journaled, no later failure unwinds the install. The installer never swaps the Credit Manager plugin DLL. Location findings (profile, owner and ACL, name, links, foreign files, Main database placement) are warnings from the shared risk helpers, never refusals; the destination preflight refuses only an overlap on the resolved physical path (including the Main database folder), a port clash, and a non-standard folder that already holds an installer file or `app.db`. |
| `windows/Register-CoworkerKeeperService.ps1` | Writes the WinSW v3 XML (`autoRefresh=false`, no `onfailure` elements), registers through sc.exe (not `winsw install` — virtual accounts don't resolve pre-creation), proves the quoted `PathName` and `StartName` (`NT SERVICE\CPAUsageKeeperCoworker`), sets SCM failure actions (restart 10s, restart 30s, then `none/0`; reset 86400) and verifies them through `sc.exe qfailure` plus the stored registry value (an unconfirmed result is a WARN and the service stays installed), ensures the own firewall rule (create or repair, Domain and Private only, never skipped because another rule covers the port; foreign rules only warn), starts. |
| `windows/Test-CoworkerKeeperDeployment.ps1` | Non-mutating gates: identity and quoted `PathName`, listener ownership, version, health, pricing contract (shared validator; pass `-PricingModel` to also validate that model's item with the same rules as the standalone probe), DB readability, own firewall rule present and correct (foreign rules only warn), ACL ledger present and consistent with the live ACE. Failure-action shape and firewall coverage only warn. |
| `windows/Upgrade-CoworkerKeeper.ps1` | Verified staged upgrade with a WAL-consistent recovery point, durable operation journal written before the service is disabled, protected `versions` directory, automatic rollback, retention of only the newest manifest-valid recovery point after commit. |
| `windows/Rollback-CoworkerKeeper.ps1` | Restores the binary together with its matching script generation and deployment parser (plus optional database set), verified by `/readyz`. Before any replacement, every rollback archives the live coworker database set into a protected `pre-rollback-data` directory below the app root; after success only the newest three archives are kept. `-RecoverInterrupted` consumes an upgrade/rollback journal: journals that stopped before the first replacement restore only the prior start mode and running state, and later journals restore from the complete recovery point. A standalone rollback that fails restores the archived pre-rollback state and restarts the service only after that restore is verified. An inherited or interrupted rollback that fails never restarts the unverified generation: the service startup type is set to Disabled where possible and the service is stopped, the journal is kept, and unresolved errors need operator review. The guided controller offers only its journal-directed recovery. |
| `windows/Uninstall-CoworkerKeeper.ps1` | Service/rule/file removal; refuses while any journal exists and never deletes it; reverts an ACL ledger entry only when the live ACE still matches the recorded delta and reports anything else untouched; data preserved unless `-PurgeData -ConfirmPurge`. |
| `windows/Update-CreditManagerDll.ps1` | Optional plugin updater for the CPA-loaded `credit-manager.dll`. Nothing about the target is saved between runs: every run resolves the DLL again. The CLI uses `-CreditTargetPath <dll>` when given, otherwise it derives the path from CPA's services, processes and `config.yaml` (CPA looks in `<plugins.dir>\windows\amd64` first, then `<plugins.dir>`) and refuses an ambiguous or missing result. A target with a versioned `credit-manager-v*.dll` beside it, or one that a platform-folder `credit-manager.dll` shadows, draws a warning, because CPA keeps loading its own file and the swap changes nothing it loads. A missing target folder is created by the swap when -CreateTarget is given. A wrong file name and a missing file are still refused. Operator order: stop CPA, then swap with `-CreditManagerVersion <release tag>`, or restore with `-RestoreBackup`. Swap and restore refuse while `cli-proxy-api.exe` or any CPA service is not stopped (a restore whose live bytes already equal the backup changes nothing and skips the stop gate), and take no backup on a byte-identical no-op. Backups are timestamped `credit-manager-*.dll` in `.backup` beside the target; each is hashed and its line written to `credit-manager.backup-ledger.txt` before the live DLL is replaced. Restore accepts only a backup with a trusted ledger hash, a valid PE header, and a matching hash; backups without a ledger line are refused. Downloads require an explicit `-CreditManagerVersion` release tag (stable or prerelease, e.g. `v1.10.2`) whose single `checksums.txt` row comes from the trusted Credit Manager release repository; `checksums.txt` is decoded from bytes because GitHub serves release assets as `application/octet-stream`. `-RestoreBackup` needs no version. A first-time install needs `-CreateTarget`. Keeper pins no plugin version. The script does not read the operation journal. |
| `windows/Test-CreditManagerPricingGate.ps1` | Standalone pricing/effective probe for one model using the shared validator in `CoworkerKeeper.Common.ps1`: requested pair, revision, coherent status/allowed/price, explicit integer micro-USD rates (missing is never free). A valid `disabled`, `denied` or `unpriced` item (not allowed, no price) passes with a warning that usage records as unknown cost, so the default `low` model never blocks install; explicit free passes; the seeded `bootstrap-all-models` rule and policy-allowed zero (`allowed_zero`, or an all-zero `default_priced` card) pass with a warning. |
| `windows/CoworkerKeeper.Common.ps1` | Shared pins (keeper, WinSW), Credit Manager release-tag resolver and pricing validator, ACL helpers and ledger, journal read/assert with operation awareness, atomic replace and file-in-use checks, SCM probe with failure-action parser, parser resolution and invocation, env publish, firewall exposure evaluator and warning summary, own-rule identity and ensure/undo helpers. Location risks (`Get-Coworker*Risks`, one ProfileList read), physical-path overlap, and link-aware service and listener identity (`Test-CoworkerServicePathNameMatches`, `Test-CoworkerListenerIsKeeper`). Dot-sourced, never run. |

**Requirements**: PowerShell 7+ (`pwsh`) — the scripts refuse to run on 5.1
because they are UTF-8 without BOM and contain non-ASCII characters that 5.1
misdecodes. Elevated session required for every mutating script. The launcher
and the guided controller also require an interactive console (redirected
input is refused) and Windows amd64.

## Main database backup

The guided install copies the Main database itself; the operator supplies no backup path and stops nothing. Confirming that now is a good time to install is a separate `yes` approval.

- **When.** After typed `INSTALL`, under the operation lock and after the drift check, before the receipt, network scope and install script. A failed backup (space, folder ACL, open, copy, `integrity_check`) stops the install with exit 1 before any of those three.
- **Where.** `C:\ProgramData\CPAUsageKeeperCoworker\main-database-backup\app-<UTC yyyyMMddTHHmmssZ>.db`. The review shows the exact path.
- **Readers.** Administrators and SYSTEM only (protected folder DACL). The copy holds the usage history.
- **Retention.** Never pruned: a successful or failed install, removal and purge leave it. Every attempt that completes a copy adds one full-size file. The next backup sweeps only abandoned `*.partial*` files.
- **Restore.** Nothing restores it automatically.
- **Direct CLI.** `Install-CoworkerKeeper.ps1` makes no backup.
- **Free space.** A copy needs 1.25x the Main database plus WAL on the state root's volume. It blocks, also when free space is unknown: checked after the window approval (before any secret is asked) and again under the lock. When `ConfigRoot` is on the same drive, the sync free-space warning counts both copies (2.5x).
- **Damaged source.** A Main database that fails `integrity_check` stops the install: such a copy is not a backup.
- **Why after the drift check.** Opening a cleanly closed WAL database read-only can create `-wal`/`-shm` beside it. The review compares the Main folder's file names exactly, so an earlier copy would make the installer refuse itself. It also keeps the host unchanged when the operator cancels at `INSTALL`.
- **Why the keeper binary.** The controller runs the verified package's `cpa-usage-keeper.exe --backup-database <source> --backup-output <file>`. SQLite here needs CGO: release keepers are built with it, the deployment parser is cross-built without it. Controller and keeper ship in one ZIP, so their flags match. The command needs no env file, runs no migration, writes `<file>.partial`, runs `integrity_check`, then renames. Exit codes: 1 failed copy, 2 only one of the two flags given.

## Env handling

There is deliberately no `env.coworker.example`. The coworker `.env` is
**derived** from the incumbent keeper's `.env` at install time, so copying a
static sample would only invent a second, drifting source of truth. The
installer parses the incumbent file with the bundled Go deployment parser
(`cmd/coworker-deploy-parser`, built on godotenv v1.5.1 — the same library the
keeper uses), applies the overrides below, and emits a canonical, sorted
`KEY=value` list in which every value's spelling is proved to round-trip
through that library before the file is written. Source comments and blank
lines are not carried over: godotenv exposes values, not source spans. Every
other effective value — including `TZ`, and anything already expanded — is
inherited untouched.

Full inheritance is intentional, but it has a consequence worth stating: an
inherited auth setting (`OIDC_*`, `AUTH_*`, `LOGIN_*`), proxy/path trust
setting (`*PROXY*`, `FORWARDED_*`, `BASE_PATH`, `TRUSTED_*`), or secret
(`*PASSWORD*`, `*SECRET*`, `*TOKEN*`, `*_KEY`) does not merely sit in the
file — the coworker keeper activates whatever applies. The installer
therefore prints a **risk report** naming every such inherited key before
writing the env file, with secret values redacted. It never blocks: the
values may be exactly what is wanted. Treat an unexpected line in that report
as a reason to review the coworker `.env` before starting the service.

The installer also refuses an incumbent env containing the same key in two
different cases (`APP_PORT` and `app_port`): the keeper loads it with
`godotenv.Overload`, which applies the parsed map through `os.Setenv` in
Go's random map order, and Windows environment variables are
case-insensitive — so the effective value would be nondeterministic, and a
coworker override could be silently defeated.

### Overrides applied to inherited keys

| Key | Value | Why |
| --- | --- | --- |
| `APP_HOST` | `0.0.0.0` | LAN-visible |
| `APP_PORT` | `8319` | Distinct from the incumbent `APP_PORT`, which the installer reads from the incumbent `.env`; equal ports are refused |
| `WORK_DIR` | `<config root>` | Own database, logs and backups; never any secret |
| `TLS_ENABLED` | `false` | Plain HTTP on trusted LAN |
| `AUTH_ENABLED` | `true` | Admin login required |
| `LOGIN_PASSWORD` | install param | Coworker admin password |
| `CPA_BASE_URL` | install param | Credit Manager endpoint |
| `CPA_MANAGEMENT_KEY` | install param | Same key Credit Manager uses |
| `CPA_REQUEST_LOG_ACCESS_ENABLED` | `false` | Coworker never reads CPA request logs |

### Coworker-only keys (always written, overwriting inherited values if present)

`MAIN_SQLITE_PATH` (read-only incumbent DB), `SYNC_INTERVAL`, `SYNC_READ_OVERLAP`,
`SYNC_STALE_AFTER`, `SYNC_REPAIR_LOOKBACK`, `CREDIT_MANAGER_BASE_URL`,
`CREDIT_MANAGER_ADMIN_KEY`, `PRICING_STALE_AFTER`, `COWORKER_REVALIDATE_INTERVAL`,
`CONNECTED_ACCOUNTS_PAGE_SIZE`, `CONNECTED_ACCOUNTS_MAX_PAGES`,
`CONNECTED_ACCOUNTS_MAX_ACCOUNTS`.

## ACL layout (Windows)

| Path | Service account rights |
| --- | --- |
| `<app root>\` (default Program Files; any other folder draws a warning when its owner or ACL chain lets non-administrators write) | The folder keeps the ACL it inherits (default Program Files: admins write, Users read). Install accepts a folder whose inherited or existing ACL lets non-administrators write, delete or re-permission it or its parent chain, with a warning: such a user can replace the service program or `.env` (which holds the CPA management key), and so gains the service's access. PLUS one additive inheritable `ReadAndExecute` grant for the service SID — the virtual account is not in `Users`, so it would otherwise have nothing |
| `<app root>\.env` | Protected DACL created with the file: SYSTEM+Administrators full, service SID **Read** |
| `<config root>` (= `WORK_DIR`) | Additive inheritable **Modify** for the service SID, plus explicit **Modify** on its `logs` and `backups` subfolders — SQLite creates `app.db` and `-wal`/`-shm` here |
| Incumbent DB directory | One additive **Read** ACE for the service SID with `ObjectInherit` and `NoPropagateInherit` (direct files only, not subfolders) — granted only with `-ApproveIncumbentDirectoryRead` after the installer lists the directory's direct file names; sidecars recreated by the incumbent inherit read |

The inherited directory ACE on the incumbent DB folder exists because SQLite
deletes `-wal`/`-shm` on clean close and recreates them on next open; per-file
ACEs would die with the file and silently break sync after any incumbent
restart. Because the ACE is wider than three files, installation requires the
explicit `-ApproveIncumbentDirectoryRead` switch. The switch is required even when a similar ACE
already exists. Without it the installer lists the directory's direct file
names and stops before any mutation, so nothing needs rolling back. The exact delta of every direct grant (WORK_DIR, its `logs` and `backups`,
the app root and this directory) is written to a protected `acl-ledger.json`
in `<app root>` before the DACL changes. Uninstall
reverts only an ACE that still matches the ledger; a changed, merged, or
otherwise ambiguous ACE is reported untouched, the ledger is kept with the
unresolved entries, and the app root is retained.

## Invariants

- The coworker installation shares nothing with the incumbent keeper: own
  port, `WORK_DIR`, configuration, SQLite database, backups, release, and
  rollback (ref: DL-010).
- `MAIN_SQLITE_PATH` points at the incumbent database and is read-only for the
  coworker. On Windows this is enforced by ACLs; the compose example uses a
  `:ro` mount. The systemd example does **not** enforce read-only itself —
  it relies on file permissions you configure on the host.
- Admin login uses the password flow (`LOGIN_PASSWORD`,
  `AUTH_SESSION_TTL`) inside the coworker installation (ref: DL-001).
- Rollback is a binary swap plus unit/compose file; by construction it cannot
  touch the incumbent installation (ref: DL-010). On Windows the recovery
  point keeps the retiring binary plus a WAL-consistent database set.

## Admin mirror

The coworker copies main's usage events, API keys, usage identities with their
statistics, quota observations and error events into its own database every
`SYNC_INTERVAL`. Admin pages read that copy and can lag main by about one round.

- **Differences from main.** Costs and Models page prices come from Credit
  Manager. Quota totals are recomputed locally with that cost. Quota cards show
  the last copied observation, and inspection results are available only on main.
- **Read-only admin.** Admin writes return 403 with code `read_only_mirror`; make
  the change on main and the next round copies it. A local edit would be
  overwritten, and a write to CPA would change main's live system. Ending login
  sessions of this instance and the Credit Manager price-rule routes stay
  available.
- **Sync state.** The admin header and `/status` (`coworker_sync`) show the
  overall state, each copied table and the price age. One failing table keeps its
  last copy and does not stop the others.
- **Sensitive data.** The coworker database and its backups hold main's account
  names and any native API keys. Protect them like main's database.
- **Upgrade from beta09.** In place, with no full event re-import. The first start
  rebuilds the latency statistics once.
- **Rollback rule.** Never choose to return to `v2.2.3-coworker-beta08` or
  `v2.2.3-coworker-beta09`: they have live admin writes to CPA, corrupt the
  copied identity statistics and expose account names to coworkers. The guided
  controller offers no rollback. A failed upgrade undoes itself to the generation
  it captured, which can be one of them; fix the cause and upgrade again.
- **Rollback after archive moves.** Once this build has moved archived events into
  its local `usage_events_archive`, an older build does not read that table. Its
  normal rounds still work, but a full reconcile there would insert those events a
  second time. Go back to an older build only together with the database set
  captured before the upgrade: `Rollback-CoworkerKeeper.ps1 -RestoreDatabase`.
  Any return to beta08 or beta09 needs that switch.
  Plain `Rollback-CoworkerKeeper.ps1` (without `-RestoreDatabase`) restores the
  binary and scripts only and leaves the moved rows in the database. The
  pre-upgrade snapshot is taken by `Upgrade-CoworkerKeeper.ps1` as `app.db.backup`
  with its WAL and SHM sidecars whenever `app.db` exists, and `-RestoreDatabase`
  restores that set. Rolling back without restoring the database accepts the
  duplicate-insert risk knowingly.

## Keeper Logs page

The admin of a coworker install has a Keeper Logs tab showing the keeper's own application log (`cpa-usage-keeper-YYYY-MM-DD.log` in the log folder), newest first, with follow and older pages. The separate error log and the WinSW files are not shown. It needs `LOG_FILE_ENABLED`; a main install has neither the tab nor the route, and coworker sessions get 404. Configured secrets and common token shapes are masked when read; the files on disk are unchanged, and emails, paths and identifiers stay visible.

## Cost states and settlement

Each coworker event carries `cost_status` beside `cost_available`:

| `cost_status` | Amount | Meaning |
| --- | --- | --- |
| `final` | present | Priced from a fresh snapshot (`priced`, `default_priced`, `allowed_zero`, or an explicit zero) |
| `unknown` | absent | A valid fresh answer says the model has no price (`disabled`, `denied`, a non-zero `per_image`, or overflow) |
| `provisional` | present at the last known rate | Snapshot is stale but still carries a priced item for the same requested model |
| `pending` | absent | The fresh snapshot lacks the requested model, or there is no snapshot or usable prior rate |

Legacy rows with `cost_status=NULL` derive `final` or `unknown` from
`cost_available`.

Insertion follows that matrix. A stale snapshot never discards a usable prior
rate, and a missing quote is never treated as a valid no-price answer.
Effective pricing requests send at most 1000 pairs per POST; every batch must
return the same revision and answer every requested pair exactly once, and the
previous snapshot is replaced only after all batches validate.

After each successful snapshot replacement, settlement reprices only
`provisional` and `pending` rows through a conditional update, so repeated
sync rounds are no-ops and settlement never changes `final`/`unknown` rows. Priced rows
become `final`; a valid answer without a price becomes `unknown`; rows still
absent stay `pending`. The same transaction applies generic overview hourly
and daily cost and unavailable-count deltas and marks affected quota cycles
`cost_stale`, exactly once, under the aggregation runner pause and catch-up.
Replayed source rows never write cost columns or `cost_status`.

A cost is priced as Credit Manager billed it, from the raw host token counts: by
the requested model's own price rule, otherwise by the rule of the model that
served it, using the rule in force at the time of the request. A Credit Manager
that does not resolve this is followed by requested name only, and the one-time
correction of stored rows waits for it.

Install order for switching aliases to backend pricing:

1. Install the new Credit Manager. Aliases with their own rule cost the same.
2. Upgrade the Coworker Keeper and let the correction finish (Keeper Logs shows
   a summary).
3. Add prices for the backend models listed on the Credit Manager pricing page.
4. Delete the alias rules in the new Credit Manager. Never delete them while the
   old Credit Manager runs; it keeps no copy. If Keeper Logs names a lost rule,
   create that rule again with the old price.

After an upgrade that changes the formula, the keeper corrects stored `final` and
`unknown` rows once, after the settler, a slice per price refresh. Pages stay
available and figures move from old to corrected, newest first; quota cards
change at the end. A row whose price is now unavailable keeps its amount. The
Keeper Logs page shows the start, the progress and a summary with USD before and
after, so mention the changed totals to users. A rollback keeps corrected rows;
rows the older build writes are corrected by the next upgrade, and
`Rollback-CoworkerKeeper.ps1 -RestoreDatabase` brings back the old values, which
the next upgrade corrects again.

## Offline login and key authority

The first successful login for a coworker key requires credit-manager
online. That validation creates a local argon2id verifier (salted, bound
to the credit-manager key id from the local inventory) and never persists the
raw key. The inventory exposes public metadata only (id, kid, and lifecycle
timestamps), so it can never prove possession of the key material itself. A
key that has never passed a full online login cannot log in offline.

The local key inventory is refreshed at startup and every 5 minutes by paging
`credit-manager/keys` (`page_size=100`); a round replaces the inventory only
when every page is complete and consistent, and any failure keeps the last
healthy inventory. While credit-manager is unreachable, a key with an active
inventory row and a matching verifier logs in; an unknown key is rejected
with `401`.

Revocation may lag during an outage until the first healthy refresh: when a
complete refresh marks a key revoked, disabled, expired, or absent (for
sessions created before the refresh started), its verifier and all sessions
in persistent and in-memory stores are deleted. An online `401`/`403` does
the same immediately. When revalidation fails because the upstream is down,
the middleware falls back to the inventory and allows unless the inventory
affirmatively marks the key inactive.

## Main DB outage behavior and staging

The scheduler opens the Main SQLite source lazily and runs without it. While
the source is unavailable the coworker serves local data, or an
awaiting-first-sync state when no sync has completed yet, retries opening
every `SYNC_INTERVAL` (default 60s), and warns after `SYNC_STALE_AFTER`
(default 15m) without a successful sync. After I/O-class errors it closes and
reopens the source; each open re-checks that Main and coworker are not the
same file. After reconnection it resumes from each table's id cursor and
replays the last 30 minutes, so multi-hour outages recover without duplicate
events.

Backfill and reconcile staging lives under
`WORK_DIR/tmp/coworker-staging/<prefix>-<random>` with an ownership marker.
Before `VACUUM INTO`, free space on that volume must be at least 1.25x the
Main database plus WAL size. Startup removes only marked staging directories;
unmarked foreign directories are left untouched. Pricing warmup is bounded to
120 seconds of retry; backfill and reconcile then proceed and pending rows
settle after recovery.

## Windows service, firewall and versions safety

- **WinSW and SCM restart cap.** WinSW XML sets `autoRefresh=false` and
  carries no `onfailure` elements. SCM failure actions are set once through
  `sc.exe`: restart 10s, restart 30s, then `none/0`, reset 86400. `sc.exe`
  drops an action that has no delay, so a bare `none` is never stored. `sc.exe
  qfailure` never prints a terminal `none`, so registration and the deployment
  check confirm the shape through `qfailure` plus the stored `FailureActions`
  registry value; a mismatch is a WARN, not a failure. SCM must be
  the single failure-action source, because a repeated last action would
  restart forever and WinSW auto-refresh would rewrite service settings from
  the XML. A host installed before this fix stores only the two restarts; apply
  the one-off elevated command once:
  `sc.exe failure CPAUsageKeeperCoworker reset= 86400 actions= restart/10000/restart/30000/none/0`
- **Own firewall rule only.** The installer manages exactly one rule,
  `CPAUsageKeeperCoworker-TCP8319` (inbound Allow, TCP, Domain and Private profiles only,
  the approved scope as remote addresses). Install and upgrade ensure it: a
  missing rule is created, a drifted one (disabled, wrong profile or scope,
  stale filters) is repaired in place and restored on failure, a correct one is
  kept. A same-named rule that is not an inbound TCP allow for that port
  (Block, UDP, another port, outbound) is refused and left unchanged. Uninstall
  removes only a rule that passes that identity check.
- **Other firewall rules only warn.** A shared exposure probe lists enabled
  inbound Allow rules not owned by the installer that match TCP 8319 and either
  include a profile other than Domain or Private (Public) or a remote scope outside
  `CoworkerAllowedRemoteAddress` (judged against the merged allowed ranges; an
  unparseable scope counts as exposure). Rules bound to another program or service, an app
  package (Store/UWP) or owner cannot admit this service's traffic and are
  ignored. The remaining hits produce one summary warning (count plus up to
  three names) at install, register and gate time. They never block the
  install, upgrade, adoption or gate, and are never modified. The deployment
  gate checks only that the own rule is present, enabled, Domain and Private only and in scope. On a Public-only network the gate prints a WARN instead of failing, because Windows blocks inbound there.
- **Upgrade and rollback journals.** Upgrade and Rollback write a durable
  operation journal (`install-journal.txt` in `<app root>`, with the
  operation, prior start mode, recovery directory, and phase markers) before
  disabling the service and record phase markers after each step. Every
  mutating script and Uninstall refuse while a journal exists and never
  delete it. Install, Upgrade, Rollback and Uninstall refuse while a journal
  exists; the CM DLL script does not read it. `Rollback-CoworkerKeeper.ps1
  -RecoverInterrupted` chooses its lane from the journal's last phase marker.
  Unchanged lane (nothing replaced yet): upgrade markers `journal-started`,
  `service-disabled`, `writer-stopped` and `recovery-captured`, or no marker.
  Only the prior start mode and running state are restored, waiting for
  `/readyz` when the service was running. Changed lane (restore from the
  complete recovery point): upgrade markers `binary-replace-started` (written
  before the replace), `binary-swapped`, `service-started`, `gates-passed` and
  `commit-started`; and every `rollback-*` marker except
  `rollback-readyz-passed`. Finalize only: upgrade `scripts-refreshed`, and
  `rollback-readyz-passed`, whether the rollback journal is standalone or was
  inherited by an upgrade journal. Any other marker, including an unknown
  `rollback-*` name, leaves the journal intact. An unreadable journal or an
  incomplete recovery point also stops recovery.
- **Pre-rollback data.** Every rollback archives the live coworker database set
  (`app.db` with `-wal` and `-shm` where present) before any replacement, into
  a protected directory `<app root>\pre-rollback-data\<stamp>-<id>` (DACL:
  SYSTEM and Administrators only; an existing directory is reused only with exactly that DACL, otherwise the archive step fails before any replacement). This happens without `-RestoreDatabase`; the
  flag controls only whether the recovery point's database is restored. Retention
  runs only after `rollback-readyz-passed` and keeps the three newest archives,
  including the one just taken; a retention failure is a warning and does not
  fail the rollback. The binary and script copies from the same rollback are
  `.rollback-archive-*` items in the app root; the binary copy and parser copy
  are removed once readiness verifies the restored binary.
- **State folder repair.** `C:\ProgramData\CPAUsageKeeperCoworker` is re-protected in place when it is still a plain folder with an inherited DACL: not a link or reparse point, no files directly in it, and owned by SYSTEM, Administrators or the current user. The installer sets the protected DACL (SYSTEM and Administrators only) and prints one line. Any other shape is left unchanged, and the read-back check then refuses it for manual review.
- **Versions ACL and retention.** `<app root>\versions` is created with a
  protected DACL (SYSTEM and Administrators FullControl, no inheritance) and
  reused before every capture only when it already has exactly that DACL. An existing directory with any other DACL, or a link or reparse point, is refused for manual review and never rewritten; the operation stops before any binary or database replacement. After a committed upgrade only the newest
  manifest-valid recovery point is kept, and stale `.capturing-*` remnants
  are removed.
- **Plugin target resolution.** Plugin maintenance resolves the DLL on every run and stores no target for later runs (the open hold record and the swap and attempt records name the path only until the operation closes). Order: ask the running CPA (`GET /v8/management/plugins`, then `/v0/management/plugins`, with the management key asked once up front and reused for the pricing check); a relative or escaped path counts only when it exists on disk, and a matching `artifact_sha256` marks it verified. Next, derive it from CPA's service, process and `config.yaml`. Last, ask the operator for this run only. A `credit-manager-v*.dll` sitting in either CPA folder (`windows\amd64` or the plugins root; CPA prefers it), and a root-level file that the `windows\amd64` one shadows, draw a warning, because CPA keeps loading its own file. A missing folder is created by the swap when `-CreateTarget` is given and is warned about then. Only a file name other than `credit-manager.dll` is refused, along with a missing file unless the swap creates it. A 401 or 403 from CPA stops the run before any downtime. On Windows CPA loads a shadow copy of the DLL, so an unlocked source file does not prove CPA stopped; only the process and service check does.
- **CM DLL trust records.** `Update-CreditManagerDll.ps1` keeps three records; the controller adds a fourth, `plugin-hold-intent.json`, for the open Coworker hold (see Plugin hold and interruption above).
  Earlier betas also kept `credit-manager-active-path.txt` in `<app root>`, a saved
  operator-typed DLL path; it is never read now and is deleted after the next
  successful plugin change and by removal. `credit-manager.backup-ledger.txt` beside the
  live DLL holds one `backup=<name> sha256=<hex>` line per backup, written and
  flushed before the live DLL is replaced and never rewritten.
  `credit-manager.swap-attempt.txt` holds the intent of the current swap or
  restore and is written before the stop gate. `credit-manager.swap-record.txt`
  holds the last successful operation and is updated only after post-swap hash
  verification. A swap requires CPA stopped and an unlocked target, then backs
  up, verifies the backup hash, and replaces through a same-directory temp file
  with atomic replace. A restore requires a ledger-trusted hash for the chosen
  backup and refuses every backup without one. The installer never swaps the
  plugin DLL.

## Session transport

Coworker cookies always retain `HttpOnly` and `SameSite=Strict`. `Secure`
follows the request scheme: it is enabled for direct HTTPS or when
`X-Forwarded-Proto` is `https`, and remains disabled on plain HTTP. Plain HTTP
is supported on trusted networks; restrict exposure with the listen address
and firewall rules.

## Verification

`scripts/coworker_deploy_check.sh` proves the Linux-style gates on a live host:
port and path independence, health, no writable handle to Main SQLite held by
the coworker process, backup/restore readability, and a live rollback drill.
The check starts the service and swaps the live binary, so it refuses to run
unless `COWORKER_DEPLOY_CHECK_DISPOSABLE_HOST=1` is set; never run it on the
main server. A host without a staged previous binary makes rollback unprovable
and the check fails loudly rather than recording a silent pass (ref: DL-002,
DL-010, DL-020).

On Windows, `windows/Test-CoworkerKeeperDeployment.ps1` (health and readiness
before listener ownership; after an upgrade swap, outside checks only warn and
the mirror is proven through the admin status) covers what a
non-mutating gate can prove: SCM identity, listener ownership, exact version,
coworker `/healthz` and `/readyz` and incumbent `/healthz` on the port read from its `APP_PORT`, with bounded retries, the pricing contract, incumbent DB
readability through the inherited ACL. Failure actions and firewall coverage
are reported as warnings only. Sync-lane freshness and browser isolation are
manual checklist items in the Persian deployment guide — the gate reports sync
state as informational output only, never claiming a pass it cannot verify.

Synthetic-fixture tests for the release-tag resolver and pricing validator
(no real service; loopback listener only):
`pwsh -NoProfile -File deploy/coworker/windows/tests/Test-CreditManagerCompatibility.ps1`.

Offline lifecycle and install safety tests use the same form:
`pwsh -NoProfile -File deploy/coworker/windows/tests/Test-CoworkerLifecycleSafety.ps1` and
`pwsh -NoProfile -File deploy/coworker/windows/tests/Test-CoworkerInstallSafety.ps1`.
The `tests/` folder is not part of the 14-file `coworker-deploy\` bundle.
The Windows `coworker-suites` CI job runs every `windows/tests/Test-*.ps1` suite (guided,
package, install, lifecycle, maintenance, plugin and Credit Manager
compatibility) as a separate `pwsh -NoProfile -File` invocation. Command count
check: the bundle must list exactly 14 entries (nine scripts, the controller,
this README, the parser and two WinSW files); the release job fails on any
other count.

Operator guide (Persian, PDF and Typst source, outside this repository):
`../../../.local/coworker-deployment-guide/coworker-deployment-fa.pdf` and
`coworker-deployment-fa.typ` in the same folder. Its sections follow the
operator flow: scope and prerequisites, one start command, status and menu,
guided install, verification and manual acceptance, plugin maintenance,
upgrade and recovery status, removal, and the deployment record.

## Rollout gate record

Upgrade credit-manager to a build serving `POST
/v0/management/credit-manager/pricing/effective` before first keeper start.
Events inserted while no complete pricing snapshot exists are recorded as
`pending` or `provisional` (never as a fabricated zero or a permanent
unavailable state) and are settled once a valid snapshot is available; final
and unknown rows are immutable (ref: DL-002, DL-005, DL-006, DL-011).

Before rollout, record outcomes for all four live gates; do not fabricate
results or persist disposable keys in env files, logs, shell history, or this
repository:

1. Reference-scale quota load: `TZ=UTC go test -race -count=1 ./internal/coworkersync -run TestBackfillAndBusyCycleLoad -v`.
2. Frontend build and tests: `cd web && npm run build && npm test`.
3. Live backfill and incremental sync against the real incumbent database.
4. Disposable-key coworker login, ownership filtering, and redaction against
   the real credit-manager upstream.

Gates 3 and 4 require the live installation and therefore run only during
deployment; the deploy check output and the operator's redaction evidence are
the rollout record.

## Windows acceptance checklist (cannot be proven off-machine)

Run on the target host after install, once:

1. Clean install on a fresh machine with no prior service, through the guided controller.
2. Re-run the guided install on the installed host — the menu must not offer install, and the direct installer must refuse, not half-install.
3. Occupy port 8319 with another process — the installer must fail before mutating anything.
4. Restart the incumbent keeper (deletes and recreates `-wal`/`-shm`) — coworker sync must keep working.
5. Connect from a second LAN machine to `http://<host>:8319` — must load.
6. With the narrow scope recorded by the guided install, connect from outside the scope — must fail. Also run `Get-NetFirewallRule -Direction Inbound -Action Allow -Enabled True | Where-Object { (Get-NetFirewallPortFilter -AssociatedNetFirewallRule $_).LocalPort -match '8319' }` and confirm no rule you do not own permits a *wider* source range: the probe reports whether the port is reachable, and deliberately leaves foreign allows untouched, so a wider foreign allow can keep outsiders in.
7. Genuine version upgrade through the guided controller from a pinned source release: only `UPGRADE` is asked, the mirror warns nothing, and the menu offers no rollback.
8. Force a gate failure (stop the incumbent) during upgrade: before downtime it must refuse with nothing changed; stopped after the swap it must warn and keep the upgrade.
9. Remove through the guided controller: REMOVE alone keeps settings and data; PURGE followed by REMOVE deletes them. Either way only the coworker root and service disappear; incumbent data untouched. The direct uninstall with `-PurgeData -ConfirmPurge` is the maintainer equivalent.
10. With internet access disabled but the local CPA and incumbent Keeper available, run the launcher from a trusted folder with the approved ZIP and its `checksums.txt` beside it, or with `-PackagePath` and `-ChecksumPath` pointing at a saved pair. No download and no separate WinSW or parser path should be needed, and the run must make no network call.
11. After the incumbent keeper restarts and recreates `-wal`/`-shm`, read coworker data again: the inherited directory Read ACE must keep sync working, and the deployment gate must prove the ledger entry matches the live ACE.
12. Force three consecutive service failures: the SCM must restart once after 10s, once after 30s, then stop (no fourth start); the stored `FailureActions` value under `HKLM\SYSTEM\CurrentControlSet\Services\CPAUsageKeeperCoworker` must hold three actions ending in `none`, because `sc.exe qfailure` never prints that terminal action; and `autoRefresh=false` must be present in `winsw.xml`.
13. Create a foreign inbound Allow rule for TCP 8319 with a wider scope or a profile other than Domain and Private (Public): install must warn (summary line, no block), create or keep the own rule, and leave the foreign rule unchanged; uninstall must remove only the own rule. Rename an unrelated rule to the own rule name with action Block: install must refuse and leave it unchanged.
14. Interrupt an upgrade after the journal is written and before commit, then run `Rollback-CoworkerKeeper.ps1 -RecoverInterrupted` (guided equivalent: the interrupted-operation menu item, confirmed by RECOVER, which must name the running version): it must restore the binary, scripts, parser, optional DB set, and prior start mode from the complete recovery point, and complete the journal only after `/readyz` passes.
15. Uninstall after an admin edits the inherited incumbent-directory ACE: the ledger entry must not be removed when the live ACE no longer matches; the difference must be reported and the ledger kept.
16. Login with a never-online-validated key while credit-manager is unreachable: it must be rejected; a key validated online before the outage must still log in; revocation after recovery must remove its verifier and sessions at the first healthy refresh.
17. Cancel at each guided prompt (`c`, or a wrong typed word such as `Yes` for `yes`): the controller must report no deployment change, and the status afterwards must match the status before.
18. Enter `Any`, `*`, an empty answer, a public address, or a `169.254.x`, `127.x` or `100.64.x` entry at the scope prompt: each must be refused, while a comma-separated list of private ranges such as `192.168.2.0/24,192.168.22.0/24` and the keyword `private` must be accepted (the rule then shows the Domain and Private profiles and one remote-address entry per range), and the other-rules warning must appear before any change.
19. Run the launcher with a ZIP whose checksum row is missing or duplicated, and with a `checksums.txt` beside the ZIP that is not typed `YES`: both must stop before extraction.
20. Interrupt a plugin `UPDATE` after Coworker is held, or cancel at its start step: `plugin-hold-intent.json` must remain in the app root, the service must stay stopped with start type `Disabled`, and a guided install, removal or upgrade must be refused. Then run plugin `RECOVER HOLD`: typed `HOLD` completes the stop and disable when the record is still `holding`; with CPA started by hand and a passing pricing check, typed `RESUME` must start Coworker only at that point, and the record must be removed only after the verified run. Interrupt a first creation of a missing DLL: recovery must need no declaration step, and the typed path may appear only in the open hold record and the swap or attempt records, never as a saved target for later runs. With CPA running, `UPDATE` must show the DLL path as reported by CPA and not ask for a path; with CPA stopped and no CPA service, it must ask for the path for that run only, re-ask on an empty answer, and ask again on the next run.
21. Online, current beta: on a clean host with network access, run the launcher, choose `1`, and pick the current release (`v2.2.3-coworker-beta01` or the newer tag in the picker). Confirm the two downloads come from `https://github.com/SSgumS/cpa-usage-keeper/releases/download/<tag>/`, that the saved pair appears under `ProgramData\CoworkerKeeperDeployment\releases\<tag>\`, and that the staging folder is gone after exit.
22. Offline reuse: with network access disabled, run the launcher with `-PackagePath` and `-ChecksumPath` pointing at the saved pair (or `-PackagePath` at the saved folder); it must dispatch the same pair without any download.
23. Refusals: with network access disabled, choose `1` (the launcher stops with the local fallback message and saves nothing, and an existing saved pair stays untouched). With a tampered saved ZIP run it again online: it prints `SavedInvalid`, replaces the pair with a fresh verified download and dispatches.
24. A second GitHub run of the same tag prints `SavedReused` and downloads no ZIP.
25. Put a junction at `releases\<tag>`: the junction is removed, its target and content are untouched, and a fresh real folder is saved.
26. Grant Users read on a saved folder: the folder is replaced, and the new folder's ACL is Administrators and SYSTEM only.
27. Make the saved folder undeletable (a deny ACE): `SavedNotRemoved` is shown and the dispatch still happens from staging.
28. On a clean host with the incumbent installed somewhere other than the default, install stays enabled, the guided flow asks for the incumbent folder before any approval, and `deployment-locations.json` holds the entered path.
29. After that install, run verify, then remove (without purge) in the same session: both use the recorded locations.
30. Purge refuses when the record's `IncumbentWorkDir` overlaps the purge target.
31. Run several operations in one session (status, verify, pricing, Exit): the exit code is the most severe one, 2 > 3 > 1 > 0.
32. Run as a second administrator account: the existing install from the first account is still found through the record.
33. Offline, choose source `2` and press Enter at the location question: saved releases are listed newest first, picking one dispatches without a `YES` question, and a release folder copied elsewhere still asks `YES`.
34. `Directory.Delete(path, recursive)` on a junction must remove the junction and leave its target intact (the saved-folder removal and test cleanup depend on it).
35. Run the path checks with 8.3 short-name temp fixtures (for example a `C:\Users\RUNNER~1\...` temp path): short-name segments are refused in entered locations, and canonical comparisons still match the long form.
36. Non-elevated read of the record: from a standard-user session, try to read `C:\ProgramData\CPAUsageKeeperCoworker\deployment-locations.json`. Record the outcome (the folder must be Administrators and SYSTEM only, so the read is expected to be denied), and confirm no script silently falls back to defaults when the record cannot be read.
37. On a clean host where every default is valid, the guided install lists the four folders numbered with their source and asks `yes`, a number, or `c` before the preview. Change the app folder by number: the list is printed again with the new path marked entered, and after the install `deployment-locations.json` holds that path.
38. Install with the app folder under `C:\Users\<user>\Downloads\CPA\cpa-usage-keeper-coworker`: the install proceeds after `WARNING:` lines under the app folder row, verify passes, and no `Refused:` line names that folder.
39. Purge with a data folder not named `.cpa-usage-keeper-coworker` (set in the record on a disposable host): purge is refused with "is not named .cpa-usage-keeper-coworker" and no files are deleted.
40. Run the guided install while Main Keeper is running and recording: the backup succeeds and sync keeps working afterwards.
41. Run it with Main Keeper stopped: the backup succeeds, and Main Keeper then starts with the `-wal` and `-shm` files the elevated process left.
42. The `main-database-backup` folder and the copy grant Administrators and SYSTEM only: a standard user and the coworker service cannot read the file.
43. The package's `cpa-usage-keeper.exe` runs the backup from `ProgramData` under the host's antivirus and application control.
44. Press Ctrl+C during the copy: no `.partial` file remains, or the next backup removes it.
45. Record the copy and `integrity_check` time on the real database size.
46. The Persian backup prompts and messages display correctly in the console.
