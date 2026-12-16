# CLAUDE.md

## Overview

Repository-layer tests for queries, rollups, pricing storage, and coworker event storage.

## Files

| File | Contents (WHAT) | Read When (WHEN) |
| --- | --- | --- |
| `coworker_event_storage_test.go` | Coworker event insert, cost immutability, cursor atomicity | Changing event storage |
| `coworker_cost_settlement_test.go` | Exactly-once settlement deltas on overview buckets, batch rejection | Changing coworker cost settlement |
| `usage_events_test.go`, `usage_events_query_test.go`, `usage_event_*_test.go` | Event persistence and query tests | Changing event storage or queries |
| `usage_overview_*_test.go`, `usage_analysis_*_test.go` | Rollup and analysis tests | Changing rollups |
| `usage_identity_*_test.go`, `usage_identities_test.go` | Identity tests | Changing identities |
| `pricing_*_test.go` | Pricing storage, legacy migration, snapshot tests | Changing pricing storage |
| `quota_*_test.go`, `codex_quota_*_test.go`, `claude_quota_history_test.go` | Quota history tests | Changing quota storage |
| `db_test.go`, `dbresolver_test.go`, `database_pools_fixtures_test.go` | Database pool and resolver tests | Changing connection handling |
| other `*_test.go` | Area tests named for their subject | Changing the matching area |
