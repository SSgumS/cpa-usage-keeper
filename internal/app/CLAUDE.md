# CLAUDE.md

## Overview

Application assembly: startup pipeline, runners, and HTTP server lifecycle.

## Files

| File | Contents (WHAT) | Read When (WHEN) |
| --- | --- | --- |
| `app.go` | App struct and wiring; coworker mode activates only when MAIN_SQLITE_PATH is set (dual-mode binary) and wires the lazy Main opener, pricing settlement, key inventory runner, synced quota service, the archived-event index and account naming (at startup and after each sync round), without metadata sync, quota refresh, credential writes or identity statistics | Changing startup wiring or runner set |
| `coworker_latency_reset.go` | One-time latency rebuild of a coworker database, guarded by `app_settings` key `coworker.latency_sample_key` | Changing latency sampling or coworker upgrade steps |
| `coworker_pseudonym.go` | Per-install pseudonym secret, created once in `app_settings` | Changing coworker-visible labels |
| `coworker_read_state.go` | Recent cache and credential health reload, live stream wake after a sync round or price settlement | Changing post-sync read freshness |
| `coworker_latency_reset_test.go`, `coworker_pseudonym_test.go`, `coworker_read_state_test.go` | Tests for the three files above | Verifying coworker startup state |
| `startup_pipeline.go` | Ordered startup phases handing runners to the app | Changing startup order |
| `http_server.go` | HTTP server lifecycle and TLS | Changing serving or TLS |
| `backup_runner.go` | Scheduled SQLite backups | Changing backup behavior |
| `maintenance.go` | Retention and maintenance jobs | Changing maintenance |
| `metadata_sync.go` | CPA metadata refresh | Changing metadata sync |
| `pricing_migration_failure.go` | Pricing migration failure posture | Changing pricing migration |
| `usage_ingest.go` | Redis usage ingestion | Changing ingestion |
| `usage_ingest_bridge.go` | Ingest bridge to aggregation | Changing ingest flow |

## Subdirectories

| Directory | Contents (WHAT) | Read When (WHEN) |
| --- | --- | --- |
| `test/` | Startup, wiring, and lifecycle tests including coworker mode | Verifying startup behavior |
