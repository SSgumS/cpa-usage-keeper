# CLAUDE.md

## Overview

Read-only sync from incumbent Main SQLite into Coworker SQLite: the only component holding a Main connection.

## Files

| File | Contents (WHAT) | Read When (WHEN) |
| --- | --- | --- |
| `reader.go` | Read-only source connection, schema validation, keyset event paging, identity reads | Changing source queries or schema validation |
| `backup.go` | Online backup (`VACUUM INTO`) staged copy for backfill/reconcile | Modifying backfill or reconcile staging |
| `scheduler.go` | Sync loop: backfill, incremental, reconcile, repair-lookback, identity refresh | Changing sync cadence or recovery behavior |
| `state.go` | Per-table cursor persistence, atomic cursor advance with event commit | Touching cursor or freshness semantics |
| `continuity.go` | Per-handle continuity probe: id regression and cursor-anchor identity, fail-closed `ErrContinuityLost` | Changing replacement, restore, or reconnect handling |
| `runtime_status.go` | Concurrency-safe runtime status (source availability, attempt time, error class, first sync) | Consuming scheduler status in freshness payloads |
| `diskspace_unix.go` | Statfs free-space probe for staging checks | Changing staging space checks on Unix |
| `diskspace_windows.go` | GetDiskFreeSpaceEx free-space probe for staging checks | Changing staging space checks on Windows |
| `upsert.go` | Idempotent source_event_id upsert preserving immutable cost columns | Changing event insert or conflict handling |
| `rollup_repair.go` | Aggregation coordination for corrected event buckets | Changing replay or reconciliation |
| `coworker_read_test.go`, `replay_drift_test.go` | Dashboard reads and replay corrections | Verifying owner totals after sync |
| `coworker_rollup_owner_test.go`, `coworker_realtime_freshness_test.go` | Rollup totals after owner moves and deletions; realtime freshness without a recent cache | Verifying rollup repair or read freshness changes |
| `README.md` | Isolation invariants, overlap evidence, failure posture | Understanding why sync behaves this way |
| `sync_test.go` | Sync round, upsert, and cursor tests | Verifying sync behavior changes |
| `source_outage_test.go` | Lazy source open, outage recovery, same-file guard, bounded warmup tests | Verifying source independence behavior |
| `staging_test.go` | Staging marker cleanup, free-space refusal, distinct-pair read tests | Verifying staging and pair-read behavior |
| `load_test.go` | Backfill and busy-cycle load gate (rollout gate 1) | Running or tuning the quota load gate |
| `phase0_contract_test.go` | Phase-0 snapshot contract proofs (identity stability, ledger, mapping) | Re-validating source assumptions |
| `phase0_fixture_test.go` | Read-only snapshot copy fixture refusing sensitive artifacts | Writing snapshot-based tests |
