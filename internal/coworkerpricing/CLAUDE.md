# CLAUDE.md

## Overview

Effective-pricing snapshot store and insertion-time micro-USD cost engine for coworker events.

## Files

| File | Contents (WHAT) | Read When (WHEN) |
| --- | --- | --- |
| `store.go` | Single-row snapshot persistence, all-or-nothing replacement, age query | Changing snapshot storage or freshness |
| `cost.go` | CostEngine: exact micro-USD cost at insertion, staleness to `cost_available=false` | Changing event costing or rounding |
| `sync.go` | SyncRunner refreshing the snapshot on the sync interval | Changing pricing refresh cadence |
| `README.md` | Pricing invariants, credit-manager authority, insertion-time ordering | Understanding cost honesty rules |
| `cost_test.go` | Shared cost vectors replayed against the engine | Verifying parity with `money.CostFor` |
