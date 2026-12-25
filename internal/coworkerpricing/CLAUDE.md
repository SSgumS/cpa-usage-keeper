# CLAUDE.md

## Overview

Effective-pricing snapshot store and insertion-time micro-USD cost engine for coworker events.

## Files

| File | Contents (WHAT) | Read When (WHEN) |
| --- | --- | --- |
| `store.go` | Single-row snapshot persistence, all-or-nothing replacement, age and `Fresh` query | Changing snapshot storage or freshness |
| `cost.go` | CostEngine: exact micro-USD cost at insertion, cost status matrix (final/unknown/provisional/pending) | Changing event costing, rounding, or cost status |
| `sync.go` | SyncRunner: batched refresh, snapshot replacement, post-replacement settlement callback | Changing pricing refresh cadence or settlement trigger |
| `pairs.go` | LocalPairs: pending/provisional pairs of both event tables first, other local pairs, optional Main pairs union | Changing which pairs are quoted |
| `settlement.go` | Settler: pause aggregation, catch up, reprice provisional/pending rows of both event tables once | Changing cost reconciliation |
| `README.md` | Pricing invariants, cost status matrix, insertion-time ordering, settlement | Understanding cost honesty rules |
| `cost_test.go` | Shared cost vectors replayed against the engine | Verifying parity with `money.CostFor` |
| `settlement_test.go` | Settlement exactly-once deltas, archived events, status matrix, pair ordering | Verifying settlement or cost status |
| `sync_test.go` | Batched round retention, settle-after-replace, snapshot survival across restart | Verifying refresh resilience |
