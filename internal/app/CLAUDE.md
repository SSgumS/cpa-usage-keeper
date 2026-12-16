# CLAUDE.md

## Overview

Application assembly: startup pipeline, runners, and HTTP server lifecycle.

## Files

| File | Contents (WHAT) | Read When (WHEN) |
| --- | --- | --- |
| `app.go` | App struct and wiring; coworker mode activates only when MAIN_SQLITE_PATH is set (dual-mode binary) and wires the lazy Main opener, pricing settlement, and key inventory runner | Changing startup wiring or runner set |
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
