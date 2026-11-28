# CLAUDE.md

## Overview

Per-migration tests proving idempotence and shape parity.

## Files

| File | Contents (WHAT) | Read When (WHEN) |
| --- | --- | --- |
| `migration_test.go` | Whole-chain migration tests | Changing the migration chain |
| `coworker_sync_state_test.go` | Coworker sync state and session identity migration tests | Changing coworker migrations |
| `migration_fixtures_test.go`, `migration_seed_test.go`, `migration_support_test.go`, `legacy_migration_fixtures_test.go` | Shared fixtures and seed data | Writing migration tests |
| `2026*_test.go`, named `*_test.go` | One test per migration named for its change | Changing the matching migration |
