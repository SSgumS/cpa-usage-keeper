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
| `upsert.go` | Idempotent source_event_id upsert preserving immutable cost columns | Changing event insert or conflict handling |
| `README.md` | Isolation invariants, overlap evidence, failure posture | Understanding why sync behaves this way |
| `sync_test.go` | Sync round, upsert, and cursor tests | Verifying sync behavior changes |
| `load_test.go` | Backfill and busy-cycle load gate (rollout gate 1) | Running or tuning the quota load gate |
| `phase0_contract_test.go` | Phase-0 snapshot contract proofs (identity stability, ledger, mapping) | Re-validating source assumptions |
| `phase0_fixture_test.go` | Read-only snapshot copy fixture refusing sensitive artifacts | Writing snapshot-based tests |
