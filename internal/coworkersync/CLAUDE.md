# CLAUDE.md

## Overview

Read-only sync of events, keys, identities, quota observations and error events from incumbent Main SQLite into Coworker SQLite: the only component holding a Main connection.

## Files

| File | Contents (WHAT) | Read When (WHEN) |
| --- | --- | --- |
| `reader.go` | Read-only source connection, event-table schema validation, keyset event paging, hot-table id check, `AdapterVersion` | Changing event source queries or schema validation |
| `backup.go` | Online backup (`VACUUM INTO`) staged copy for backfill/reconcile | Modifying backfill or reconcile staging |
| `scheduler.go` | Sync loop: event stage (backfill, incremental, reconcile, repair-lookback, archive label and move), then mirror stage, then `AfterRound` callback | Changing sync cadence, stage order or recovery behavior |
| `mirror.go` | Mirror stage: source snapshot, per-lane column lists, keyed compare and write for `cpa_api_keys` and `usage_identities`, paged `error_events` | Adding a copied table or column, changing copy or deletion rules |
| `mirror_quota.go` | `quota_cycles` and `quota_percent_segments` lane: copied observation columns, dirty marking, 90-day rule | Changing quota copy or local total recalculation |
| `archive_label.go` | Last part of the event stage: labels events main has archived, then moves counted ones to the local `usage_events_archive` | Changing archive labelling or the move |
| `sync_report.go` | Periodic `coworker sync round` log line: result, duration, row counts, tables in error | Changing sync logging |
| `state.go` | Per-table cursor and lane state persistence, coworker freshness, `AdminFreshness` for the admin status | Touching cursor or freshness semantics |
| `continuity.go` | Per-handle continuity probe: id regression and cursor-anchor identity, fail-closed `ErrContinuityLost` | Changing replacement, restore, or reconnect handling |
| `runtime_status.go` | Concurrency-safe runtime status (source availability, attempt time, error classes, first sync, per-lane state) | Consuming scheduler status in freshness payloads |
| `diskspace_unix.go` | Statfs free-space probe for staging checks | Changing staging space checks on Unix |
| `diskspace_windows.go` | GetDiskFreeSpaceEx free-space probe for staging checks | Changing staging space checks on Windows |
| `upsert.go` | Idempotent source_event_id upsert over both local event tables, preserving immutable cost columns | Changing event insert or conflict handling |
| `rollup_repair.go` | Aggregation coordination for corrected event buckets | Changing replay or reconciliation |
| `coworker_read_test.go`, `replay_drift_test.go` | Dashboard reads and replay corrections | Verifying owner totals after sync |
| `coworker_rollup_owner_test.go`, `coworker_realtime_freshness_test.go` | Rollup totals after owner moves and deletions; realtime, model speed and credential health after each round | Verifying rollup repair or read freshness changes |
| `README.md` | Isolation invariants, copied tables, archived events, latency sample key, rollback rule, known limits, overlap evidence, failure posture | Understanding why sync behaves this way |
| `sync_test.go` | Sync round, upsert, cursor, round log and callback tests | Verifying sync behavior changes |
| `mirror_test.go` | Key and identity lanes, lane isolation, unchanged `AdapterVersion`, admin freshness | Verifying copied tables or lane failure handling |
| `mirror_quota_test.go` | Quota totals with Credit Manager cost, dirty marking, old cycles, error event paging and reload | Verifying quota or error event copy |
| `archive_label_test.go` | Label and move, aggregation limit, interruption, every replay path, return to current, duplicates | Verifying archived-event handling |
| `beta09_upgrade_test.go` | In-place upgrade of a beta09 database; needs `BETA09_UPGRADE_DIR` | Verifying upgrade changes |
| `continuity_test.go` | Restart, regressed source, reused ids, archive moves | Verifying continuity handling |
| `source_outage_test.go` | Lazy source open, outage recovery, same-file guard, bounded warmup tests | Verifying source independence behavior |
| `requested_names_test.go` | Requested names read from main, upgrade warmup and coverage check | Verifying which names are quoted and first pricing after an upgrade |
| `staging_test.go` | Staging marker cleanup, free-space refusal, distinct-pair read tests | Verifying staging and pair-read behavior |
| `load_test.go` | Backfill and busy-cycle load gate (rollout gate 1) | Running or tuning the quota load gate |
| `phase0_contract_test.go` | Phase-0 snapshot contract proofs (identity stability, ledger, mapping) | Re-validating source assumptions |
| `phase0_fixture_test.go` | Read-only snapshot copy fixture refusing sensitive artifacts | Writing snapshot-based tests |
