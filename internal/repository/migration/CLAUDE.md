# CLAUDE.md

## Overview

Ordered SQLite migration chain; each dated file is one idempotent schema step.

## Files

| File | Contents (WHAT) | Read When (WHEN) |
| --- | --- | --- |
| `migration.go` | Migration registry and runner | Adding a migration |
| `20261127_coworker_sync_state.go` | coworker_sync_state table for pre-existing databases | Changing sync state schema |
| `20261128_auth_session_coworker_identity.go` | Coworker KID/principal columns on auth sessions | Changing session schema |
| `20261216_coworker_cost_status_and_key_authority.go` | Event cost_status column plus key inventory/verifier tables | Changing coworker cost or key authority schema |
| `helpers.go` | Shared migration helpers | Writing migrations |
| `legacy_*.go` | Legacy schema handling | Touching pre-2026 upgrades |
| `pricing_legacy_overview.go`, `usage_event_replay.go` | Pricing/replay migration support | Changing pricing migrations |
| `2026*_*.go` | Dated schema steps named for their change | Changing the matching schema area |

## Subdirectories

| Directory | Contents (WHAT) | Read When (WHEN) |
| --- | --- | --- |
| `test/` | Per-migration tests and fixtures | Verifying migrations |
