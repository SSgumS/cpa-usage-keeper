# CLAUDE.md

## Overview

Effective-pricing snapshot store and insertion-time micro-USD cost engine for coworker events.

## Files

| File | Contents (WHAT) | Read When (WHEN) |
| --- | --- | --- |
| `store.go` | Single-row snapshot persistence, all-or-nothing replacement, age and `Fresh` query | Changing snapshot storage or freshness |
| `cost.go` | CostEngine: exact micro-USD cost at insertion, cost status matrix (final/unknown/provisional/pending) | Changing event costing, rounding, or cost status |
| `billed_usage.go` | Requested name, raw host usage rebuilt from a stored event, formula stamp | Changing what is priced |
| `correction.go` | Corrector: one-time repricing of rows an older formula wrote, in slices | Changing the stored-cost correction |
| `sync.go` | SyncRunner: batched refresh, snapshot replacement, settlement and correction callbacks, name coverage check | Changing pricing refresh cadence or settlement trigger |
| `pairs.go` | LocalPairs: requested names of pending/provisional rows of both event tables first, other local names, optional Main union | Changing which pairs are quoted |
| `settlement.go` | Settler: pause aggregation, catch up, reprice provisional/pending rows of both event tables once | Changing cost reconciliation |
| `README.md` | Pricing invariants, cost status matrix, insertion-time ordering, settlement | Understanding cost honesty rules |
| `billed_usage_test.go` | Round trip of raw usage through the real ingest normalizers | Verifying the reverse per handler |
| `correction_test.go` | Correction results, bucket and quota sums, interruption and rollback | Verifying the correction |
| `ledger_snapshot_test.go` | Engine against a recorded CM ledger; skips without the snapshots | Verifying parity with billed amounts |
| `cost_test.go` | Shared cost vectors replayed against the engine | Verifying parity with `money.CostFor` |
| `settlement_test.go` | Settlement exactly-once deltas, archived events, status matrix, pair ordering | Verifying settlement or cost status |
| `sync_test.go` | Batched round retention, settle-after-replace, snapshot survival across restart | Verifying refresh resilience |
