# internal/coworkerpricing

Effective-pricing snapshot store and insertion-time cost engine for coworker
events. credit-manager is the sole pricing authority; this package never
interprets raw pricing rules (ref: DL-005).

## Invariants

- The effective contract arrives pre-resolved from
  `POST /v0/management/credit-manager/pricing/effective`; strict allowlist
  decoding rejects unknown fields so contract drift fails the sync round
  instead of degrading into a partial snapshot (ref: DL-005).
- Snapshot replacement is all-or-nothing: any fetch error, non-200 status, or
  malformed body retains the previous complete snapshot; staleness surfaces
  through snapshot age (ref: DL-006).
- Event cost is computed once at insertion in integer micro-USD with the
  pricing revision stored beside it; historical event costs are immutable and
  a revision change affects only events inserted afterwards (ref: DL-005,
  DL-006).
- A snapshot older than `PRICING_STALE_AFTER` (default 180s) or an incomplete
  contract yields `cost_available=false` for new events — honestly unknown,
  never zero, default, or estimated (ref: DL-006).
- Arithmetic mirrors `money.CostFor`/`CostForTiered` exactly; the shared cost
  vector table in `credit-manager/internal/money` is the oracle both test
  suites replay (ref: DL-005).

## Ordering

The pricing engine is wired before the source sync scheduler starts, so every
event inserted by backfill or incremental sync is priced at insertion; no
repricing pass exists (ref: DL-011).
