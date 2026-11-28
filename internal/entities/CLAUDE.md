# CLAUDE.md

## Overview

GORM entity definitions for all persisted tables.

## Files

| File | Contents (WHAT) | Read When (WHEN) |
| --- | --- | --- |
| `all.go` | AutoMigrate registry of all entities | Adding a new table |
| `coworker_sync.go` | CoworkerSyncState: per-table cursors, adapter version, success timestamps | Changing sync state storage |
| `usage_event.go` | UsageEvent including coworker cost columns (cost_micro_usd, cost_available, pricing_revision, source_event_id) | Changing event schema |
| `usage_event_archive.go` | Archived usage events | Changing archive schema |
| `auth_session.go` | Auth sessions including coworker KID/principal identity | Changing session schema |
| `pricing_state.go`, `pricing_migration_state.go` | Pricing snapshot and migration state | Changing pricing storage |
| `model_price_rule.go`, `model_price_setting.go` | Legacy price rules/settings | Changing price storage |
| `usage_identity.go` | Usage identities | Changing identity schema |
| `quota_cycle.go`, `codex_quota_cycle.go`, `*_quota_percent_segment.go` | Quota history tables | Changing quota storage |
| `usage_*_stat.go`, `usage_*_checkpoint.go` | Rollup stats and aggregation checkpoints | Changing rollups |
| `app_setting.go`, `cpa_api_key.go`, `error_event.go`, `redis_usage_inbox.go` | Settings, keys, errors, ingest inbox | Changing the matching table |

## Subdirectories

| Directory | Contents (WHAT) | Read When (WHEN) |
| --- | --- | --- |
| `test/` | Entity schema tests | Verifying entity shape |
