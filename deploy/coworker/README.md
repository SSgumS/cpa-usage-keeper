# deploy/coworker

Independent deployment units for the coworker keeper installation (ref: DL-010).

Two supported deployment shapes; the scripts under `windows/` are the
supported path for the current rollout.

- **Windows (supported, scripts in `windows/`)**: registered service under the
  per-service virtual account `NT SERVICE\CPAUsageKeeperCoworker`, with WinSW v3
  as the wrapper binary that the SCM launches.
- **Linux (examples only)**: `cpa-coworker-keeper.example.service` and
  `docker-compose.coworker.example.yml` are starting points, not hardened
  artifacts — see the caveat below.

## Windows deployment scripts

**Deployment bundle.** The `coworker-deploy\` folder inside the Windows amd64
release zip (`cpa-usage-keeper_<tag>_windows_amd64.zip`) IS the deployment
bundle. Release CI assembles it on every tag as exactly 13 files: the nine
scripts under `windows/`, this README, `coworker-deploy-parser.exe`,
`WinSW-x64.exe` and `WinSW-LICENSE.txt`. Nothing binary is committed to git.

- **Trust.** Verify the zip against the release `checksums.txt` before
  extracting. The parser has no hardcoded digest; it is trusted through the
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
- **Offline install.** Verify and extract the release zip, then run
  `coworker-deploy\Install-CoworkerKeeper.ps1 -KeeperZipPath <that zip>
  -KeeperSha256 <its row in checksums.txt>`. Scripts, parser and WinSW come
  from the bundle.

Maintainer runbook:

1. Tag every coworker release `v<upstream-base-version>-coworker-betaNN`, where
   the base version matches the upstream release the coworker branch was
   rebased onto (for example `v2.2.2-coworker-beta01` on upstream `v2.2.2`).
   Increment `NN` (01 to 99) for each successive release on the same base;
   restart at `01` after rebasing onto a new upstream version.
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
| `windows/Install-CoworkerKeeper.ps1` | Validates inputs, verifies the binary, resolves the bundled deployment parser and renders the env in memory before any mutation, registers the service STOPPED so the virtual account becomes resolvable, adds additive ACL grants, installs the payload (binary, WinSW from explicit/bundle/pinned download, parser, nine scripts), publishes `.env` with its protected DACL at creation via one atomic rename, then completes registration, firewall, and gates. Failure unwinds only what this attempt did: files it created are deleted, files it OVERWROTE are restored byte-for-byte from unique per-attempt backups, each additive grant is reversed only while the live DACL still matches the recorded delta, and a firewall rule it created is removed. Data trees (which may carry preserved databases from earlier installs) are never deleted, and never-created artifacts are never removed. Once the commit is journaled, no later failure unwinds the install. |
| `windows/Register-CoworkerKeeperService.ps1` | Writes the WinSW v3 XML, registers through sc.exe (not `winsw install` — virtual accounts don't resolve pre-creation), proves the SCM identity, ensures firewall coverage, starts. |
| `windows/Test-CoworkerKeeperDeployment.ps1` | Non-mutating gates: identity, listener ownership, version, health, pricing contract (shared validator; pass `-PricingModel` to also prove one model is usable), DB readability, firewall coverage. |
| `windows/Upgrade-CoworkerKeeper.ps1` | Verified staged upgrade with a WAL-consistent recovery point and automatic rollback. |
| `windows/Rollback-CoworkerKeeper.ps1` | Restores the binary together with its matching script generation and deployment parser (plus optional database set), verified by `/readyz`. |
| `windows/Uninstall-CoworkerKeeper.ps1` | Service/rule/file removal; data preserved unless `-PurgeData -ConfirmPurge`. |
| `windows/Update-CreditManagerDll.ps1` | Optional plugin updater: derives the active CPA plugin path, timestamped `.backup` folder, hash-verified swap. Downloading requires an explicit `-CreditManagerVersion <release tag>` (stable or prerelease, e.g. `v1.10.2`); the Windows amd64 asset and its single `checksums.txt` row come from the trusted Credit Manager release repository. `-RestoreBackup` needs no version. Keeper pins no plugin version: a compatible plugin already installed needs no update. |
| `windows/Test-CreditManagerPricingGate.ps1` | Standalone pricing/effective probe for one model using the shared validator in `CoworkerKeeper.Common.ps1`: requested pair, revision, coherent status/allowed/price, explicit integer micro-USD rates (missing is never free). Denied/disabled fail; explicit free passes; the seeded `bootstrap-all-models` rule and policy-allowed zero (`allowed_zero`, or an all-zero `default_priced` card) pass with a warning. |
| `windows/CoworkerKeeper.Common.ps1` | Shared pins (keeper, WinSW), Credit Manager release-tag resolver and pricing validator, ACL helpers, SCM probe, parser resolution (explicit, bundle, installed; no digest pin) and invocation, env publish, firewall probe. Dot-sourced, never run. |

**Requirements**: PowerShell 7+ (`pwsh`) — the scripts refuse to run on 5.1
because they are UTF-8 without BOM and contain non-ASCII characters that 5.1
misdecodes. Elevated session required for every mutating script.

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
| `APP_PORT` | `8319` | Distinct from incumbent 8318 |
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
| `<app root>\` (Program Files) | Default Program Files ACL left intact (admins write, Users read) PLUS one additive inheritable `ReadAndExecute` grant for the service SID — the virtual account is not in `Users`, so it would otherwise have nothing |
| `<app root>\.env` | Protected DACL created with the file: SYSTEM+Administrators full, service SID **Read** |
| `<config root>` (= `WORK_DIR`) | Additive inheritable **Modify** for the service SID — SQLite creates `app.db`, `-wal`/`-shm`, logs, backups here |
| Incumbent DB directory | Inherited **Read** ACE (additive) — sidescars recreated by the incumbent inherit read |

The inherited directory ACE on the incumbent DB folder exists because SQLite
deletes `-wal`/`-shm` on clean close and recreates them on next open; per-file
ACEs would die with the file and silently break sync after any incumbent
restart.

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
A host without a staged previous binary makes rollback unprovable and the
check fails loudly rather than recording a silent pass (ref: DL-002, DL-010).

On Windows, `windows/Test-CoworkerKeeperDeployment.ps1` covers what a
non-mutating gate can prove: SCM identity, listener ownership, exact version,
both health endpoints with bounded retries, the pricing contract, incumbent DB
readability through the inherited ACL, and firewall coverage computed by the
same probe the installer uses. Sync-lane freshness and browser isolation are
manual checklist items in the Persian deployment guide — the gate reports sync
state as informational output only, never claiming a pass it cannot verify.

Synthetic-fixture tests for the release-tag resolver and pricing validator
(no real service; loopback listener only):
`pwsh -NoProfile -File deploy/coworker/windows/tests/Test-CreditManagerCompatibility.ps1`.

## Rollout gate record

Upgrade credit-manager to a build serving `POST
/v0/management/credit-manager/pricing/effective` before first keeper start.
Events inserted while no complete pricing snapshot exists are permanently
`cost_available=false` — costs are immutable at insertion and no repricing
pass exists (ref: DL-005, DL-006, DL-011).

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

1. Clean install on a fresh machine with no prior service.
2. Re-run the installer — it must refuse, not half-install.
3. Occupy port 8319 with another process — the installer must fail before mutating anything.
4. Restart the incumbent keeper (deletes and recreates `-wal`/`-shm`) — coworker sync must keep working.
5. Connect from a second LAN machine to `http://<host>:8319` — must load.
6. With a narrowed scope configured, connect from outside the scope — must fail. Also run `Get-NetFirewallRule -Direction Inbound -Action Allow -Enabled True | Where-Object { (Get-NetFirewallPortFilter -AssociatedNetFirewallRule $_).LocalPort -match '8319' }` and confirm no rule you do not own permits a *wider* source range: the probe reports whether the port is reachable, and deliberately leaves foreign allows untouched, so a wider foreign allow can keep outsiders in.
7. Force a genuine version upgrade — gates must pass, not roll back.
8. Force a gate failure (stop the incumbent) during upgrade — automatic rollback must restore a ready service.
9. Uninstall with `-PurgeData -ConfirmPurge` — only the coworker root disappears; incumbent data untouched.
10. With internet access disabled but the local CPA and incumbent Keeper available, install from the extracted `coworker-deploy\` folder using `-KeeperZipPath` and `-KeeperSha256` only for artifacts. No separate WinSW or parser path should be needed.
