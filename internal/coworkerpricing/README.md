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
  through snapshot age (ref: DL-006). The snapshot is persisted in the
  coworker database, so it survives a restart during a credit-manager outage.
- Pairs are fetched in batches of at most 1000. Every batch must report the
  same revision and answer each requested pair exactly once; a revision drift
  retries the whole round once, and any missing, extra, or repeated pair fails
  the round (ref: DL-004).
- Event cost is computed once at insertion in integer micro-USD with the
  pricing revision stored beside it; historical event costs are immutable and
  a revision change affects only events inserted afterwards (ref: DL-005,
  DL-006).
- Each event carries a `cost_status` (ref: DL-001, DL-002):

  | Snapshot | Pair answer | Status | Amount |
  | --- | --- | --- | --- |
  | fresh | priced or `allowed_zero` | `final` | current rate (zero for free) |
  | fresh | disabled, denied, per-image, or unpriceable | `unknown` | none |
  | fresh | absent | `pending` | none |
  | stale (older than `PRICING_STALE_AFTER`, default 180s) | priced | `provisional` | last stored rate |
  | stale or missing | absent or unpriceable | `pending` | none |

  Rows without an amount keep `cost_available=false` — never zero, default, or
  estimated. Legacy rows with NULL `cost_status` are derived from
  `cost_available` by readers.
- Arithmetic mirrors `money.CostFor`/`CostForTiered` exactly; the shared cost
  vector table in `credit-manager/internal/money` is the oracle both test
  suites replay (ref: DL-005).

## Ordering

The pricing engine is wired before the source sync scheduler starts, so every
event inserted by backfill or incremental sync is priced at insertion (ref:
DL-011). Pairs to quote come from one `GROUP BY provider, model` query over
local `usage_events` and `usage_events_archive`: a pair with any pending or
provisional row leads, then the rest. In each group, pairs with a current event
come before pairs found only in the archive, because after a first copy the
archive holds the highest ids; then `MAX(id)` descending, provider and model as
stable ties. The list is unioned with Main's distinct
pairs when Main is readable; a Main
failure is logged and ignored (ref: DL-005). Every refresh also requests the
pairs of the current snapshot, so a round that runs before backfill or Main
is open cannot price previously quoted pairs out of the snapshot.

## Settlement

After each successful snapshot replacement the settler runs once (ref:
DL-003):

1. Pause ordinary aggregation and catch overview buckets up to the current
   maximum event id (the target).
2. Page `provisional`/`pending` rows, 1000 per page, and re-evaluate them
   against the fresh snapshot: current rows with id at or below the target, then
   all archived rows, which are counted before they move.
3. Apply each page in one writer transaction: only rows still
   `provisional`/`pending` are updated, and only those rows add their
   old-to-new cost and unavailable-count deltas to the hourly/daily overview
   buckets and mark quota cycles `cost_stale`.
4. Recompute `cost_stale` quota cycles, then resume aggregation.

`final` and `unknown` rows never change. Source replay never writes cost
columns or `cost_status`, so repeating settlement or replaying the overlap
window adds nothing.
