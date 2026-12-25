# CLAUDE.md

## Overview

Startup, wiring, and lifecycle tests for the app assembly.

## Files

| File | Contents (WHAT) | Read When (WHEN) |
| --- | --- | --- |
| `app_test.go` | App construction and dual-mode wiring | Changing app assembly |
| `coworker_connected_accounts_sync_test.go` | Connected-accounts refresh runner wiring and cadence | Changing accounts sync |
| `coworker_mirror_acceptance_test.go` | Real main and coworker apps compared on admin routes, with synthetic data or a production snapshot | Verifying admin parity with main |
| `coworker_mirror_archive_test.go` | Admin routes, live path included, compared with main while main archives events; owner history over both tables | Verifying archived-event reads; add every new admin event route to its table |
| `coworker_mirror_rounds_test.go` | Parity over repeated rounds: changes on main, archive moves, unchanged round; coworker routes against main filtered by key | Verifying copy, archive or owner-scope changes |
| `coworker_resilience_wiring_test.go` | Coworker boot with Main absent, awaiting-first-sync freshness, recovery import, no metadata/quota/credential calls to CPA | Changing coworker startup wiring, background jobs or source independence |
| `cost_read_gate_test.go` | Stored-cost read gating | Changing cost reads |
| `database_pool_test.go`, `database_file_pool_test.go` | SQLite pool configuration | Changing database pools |
| `pricing_*_test.go` | Pricing catalog, runtime, startup, upgrade tests | Changing pricing startup |
| `usage_aggregation_startup_test.go` | Aggregation startup | Changing aggregation |
| `metadata_*_test.go` | Metadata sync tests | Changing metadata sync |
| `backup_runner_test.go`, `maintenance_test.go` | Backup and maintenance tests | Changing maintenance |
| other `*_test.go` | Lifecycle, security, ingest tests named for their area | Changing the matching area |

## Test

```bash
# Synthetic mirror parity (run from repo root)
TZ=UTC go test ./internal/app/test -run 'TestCoworkerMirrorAcceptance'

# Production snapshot parity: directory holding app.db, and the IANA zone it was written in
PHASE0_KEEPER_SNAPSHOT_DIR=<dir> PHASE0_KEEPER_SNAPSHOT_TZ=<zone> go test ./internal/app/test -run TestCoworkerMirrorRealSnapshotParity -timeout 60m
```
