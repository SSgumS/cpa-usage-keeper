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

| Script | What it does |
| --- | --- |
| `windows/Install-CoworkerKeeper.ps1` | Validates inputs, verifies the binary and renders the env in memory before any mutation, registers the service STOPPED so the virtual account becomes resolvable, hardens ACLs, installs the payload, then completes registration, firewall, and gates. Failure unwinds only what this attempt did: files it created are deleted, files it OVERWROTE are restored byte-for-byte from unique per-attempt backups, every ACL it changed is restored from a pre-change security-descriptor snapshot, and a firewall rule it created is removed. Data trees (which may carry preserved databases from earlier installs) are never deleted, and never-created artifacts are never removed. |
| `windows/Register-CoworkerKeeperService.ps1` | Writes the WinSW v3 XML, registers through sc.exe (not `winsw install` — virtual accounts don't resolve pre-creation), proves the SCM identity, ensures firewall coverage, starts. |
| `windows/Test-CoworkerKeeperDeployment.ps1` | Non-mutating gates: identity, listener ownership, version, health, pricing contract, DB readability, firewall coverage. |
| `windows/Upgrade-CoworkerKeeper.ps1` | Verified staged upgrade with a WAL-consistent recovery point and automatic rollback. |
| `windows/Rollback-CoworkerKeeper.ps1` | Binary + optional database-set restore, verified by `/readyz`. |
| `windows/Uninstall-CoworkerKeeper.ps1` | Service/rule/file removal; data preserved unless `-PurgeData -ConfirmPurge`. |
| `windows/Update-CreditManagerDll.ps1` | Derives the active CPA plugin path, timestamped `.backup` folder, hash-verified swap. |
| `windows/Test-CreditManagerPricingGate.ps1` | Standalone pricing/effective contract probe. |
| `windows/CoworkerKeeper.Common.ps1` | Shared pins, ACL layout, godotenv-compatible env parser, firewall probe. Dot-sourced, never run. |

**Requirements**: PowerShell 7+ (`pwsh`) — the scripts refuse to run on 5.1
because they are UTF-8 without BOM and contain non-ASCII characters that 5.1
misdecodes. Elevated session required for every mutating script.

## Env handling

There is deliberately no `env.coworker.example`. The coworker `.env` is
**derived** from the incumbent keeper's `.env` at install time, so copying a
static sample would only invent a second, drifting source of truth. The
installer parses the incumbent file with godotenv v1.5.1 semantics (the keeper
reads it with godotenv), keeps comments and blank lines, re-emits entries in
canonical form, applies the overrides below, and appends the coworker-only
keys in one marked block. Nothing else changes — TZ and every unrelated key
are inherited untouched.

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
| `WORK_DIR` | `<config root>\data` | Own database; root stays read-only for the service |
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
| `<config root>` | Read + Execute (inherited) — service cannot delete/rename `.env` |
| `<config root>\.env` | Read only |
| `<config root>\data`, `logs`, `backups`, `tmp` | Modify — SQLite creates `-wal`/`-shm` here |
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
