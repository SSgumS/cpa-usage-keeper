# deploy/coworker

Independent deployment units for the coworker keeper installation (ref: DL-010).

## Invariants

- The coworker installation shares nothing with the incumbent keeper: own
  port, `WORK_DIR`, configuration, SQLite database, backups, release, TLS, and
  rollback (ref: DL-010).
- `MAIN_SQLITE_PATH` points at the incumbent database and is mounted
  read-only; the sync scheduler is the only reader, which the container mount
  (`:ro`) and the systemd unit both enforce (ref: DL-002).
- Admin login uses the password flow (`LOGIN_PASSWORD`,
  `AUTH_SESSION_TTL`) inside the coworker installation (ref: DL-001).
- Rollback is a binary swap plus unit/compose file; by construction it cannot
  touch the incumbent installation (ref: DL-010). The release process copies
  the retiring binary aside as `<binary>.previous` (or `<binary>.bak`) so the
  rollback drill has a real target to swap to.

## TLS requirement

Coworker sessions use `Secure` cookies with `SameSite=Strict`. A deployment
must therefore terminate HTTPS before browser traffic reaches the keeper:
either enable the keeper's own TLS settings (`TLS_ENABLED`, `TLS_CERT_FILE`,
`TLS_KEY_FILE`) or place the loopback-only keeper behind an HTTPS reverse
proxy. Plain HTTP is not a valid production rollout because browsers will not
send the coworker session cookie.

## Verification

`scripts/coworker_deploy_check.sh` proves the gates on a live host: port and
path independence, health, no writable handle to Main SQLite held by the
coworker process, backup/restore readability, and a live rollback drill —
the script swaps in the staged previous binary, restarts the coworker service,
probes health, restores the current binary, probes health again, and verifies
the incumbent keeper health endpoint survives the whole stop/start cycle.
A host without a staged previous binary makes rollback unprovable and the
check fails loudly rather than recording a silent pass (ref: DL-002, DL-010).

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
