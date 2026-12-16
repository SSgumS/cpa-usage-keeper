# CLAUDE.md

## Overview

Startup, wiring, and lifecycle tests for the app assembly.

## Files

| File | Contents (WHAT) | Read When (WHEN) |
| --- | --- | --- |
| `app_test.go` | App construction and dual-mode wiring | Changing app assembly |
| `coworker_connected_accounts_sync_test.go` | Connected-accounts refresh runner wiring and cadence | Changing accounts sync |
| `coworker_resilience_wiring_test.go` | Coworker boot with Main absent, awaiting-first-sync freshness, recovery import | Changing coworker startup wiring or source independence |
| `cost_read_gate_test.go` | Stored-cost read gating | Changing cost reads |
| `database_pool_test.go`, `database_file_pool_test.go` | SQLite pool configuration | Changing database pools |
| `pricing_*_test.go` | Pricing catalog, runtime, startup, upgrade tests | Changing pricing startup |
| `usage_aggregation_startup_test.go` | Aggregation startup | Changing aggregation |
| `metadata_*_test.go` | Metadata sync tests | Changing metadata sync |
| `backup_runner_test.go`, `maintenance_test.go` | Backup and maintenance tests | Changing maintenance |
| other `*_test.go` | Lifecycle, security, ingest tests named for their area | Changing the matching area |
