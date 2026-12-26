# internal/coworkerpricing

Effective-pricing snapshot store and insertion-time cost engine for coworker
events. credit-manager is the sole pricing authority; this package never
interprets raw pricing rules (ref: DL-005).

## Invariants

- The effective contract arrives pre-resolved from
  `POST /v0/management/credit-manager/pricing/effective`. Unknown fields are
  ignored; a malformed or incoherent required field fails the sync round
  instead of degrading into a partial snapshot (ref: DL-005).
- Snapshot replacement is all-or-nothing: any fetch error, non-200 status, or
  malformed body retains the previous complete snapshot; staleness surfaces
  through snapshot age (ref: DL-006). The snapshot is persisted in the
  coworker database, so it survives a restart during a credit-manager outage.
- Pairs are fetched in batches of at most 1000. Every batch must report the
  same revision and answer each requested pair exactly once; a revision drift
  retries the whole round once, and any missing, extra, or repeated pair fails
  the round (ref: DL-004).
- Event cost is computed at insertion in integer micro-USD. Ordinary refreshes
  and pricing revision changes never rewrite it; a new formula version may
  correct stored rows once (ref: DL-005, DL-006).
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

## What is priced

A keeper cost equals what Credit Manager (CM) billed, so pricing uses CM's
inputs and not the stored event as it is.

- **Requested name and backend model.** The requested name is
  `TRIM(model_alias)`, or `model` when there is no alias; the backend model is
  `model`. See "Pricing by pair and time". Pairs are quoted with an empty
  provider, because CM ignores the provider when it chooses a rule and settles
  with an empty one.
- **Service tier.** The event's `service_tier` (requested), not the upstream
  answer.
- **Failed events** are priced like any other: CM bills some of them.
- **Per-image** price 0 is `final` 0. A non-zero one is `unknown`; the image
  count is not stored.
- **Raw usage.** Ingest normalizes tokens; `rawUsageOf` reverses that with the
  handler `tokenprocessor.ResolveIdentity(executor, provider)` picks:

| Handler | What ingest changed | Reverse | Not recoverable |
| --- | --- | --- | --- |
| Claude (also carries Kimi) | input += read + creation; cached = read | subtract when input >= read + creation; cached = creation when read is 0, else read | a fold skipped on overflow while input is still that large |
| Gemini family and Antigravity | output += reasoning | subtract when output >= reasoning | with no executor, a row that already included reasoning is assumed folded |
| Responses (Codex, XAI, Meta) | cache read and cached made equal | none; CM falls back the same way | none for cost |
| Strict (Kimi, Devin, plugins, unknown) | alias and total only | none | none for cost |
| OpenAI-compatible | output += reasoning for one non-standard shape | none | that shape looks like the standard one |
| Token breakdown | canonical values | by provider as above | exact counters when the provider is unknown |

## Pricing by pair and time

CM prices a requested name by its own rule, else by the backend model's rule.
The precedence lives only in CM: the keeper sends its (requested, backend) pairs
in `resolve` and looks the answer up.

- Each resolved pair is a list of segments, each valid before `until_unix_ms`;
  the last is open. An event takes the segment of its `timestamp`.
- `priced` gives the cost, with `priced_model` naming the model used to infer an
  empty accounting mode. `unpriced` is `final` 0, as CM billed. `rule_lost`
  (the rule was deleted before CM kept copies) leaves stored rows unchanged and
  new rows `pending`.
- A pair missing from a snapshot with pair items is `pending`. It is never
  looked up by name, which would price an alias at the free catch-all.
- A CM that answers without `resolved` does not price by backend; the snapshot
  then has name items only and events are priced by requested name.
- The snapshot stores name items first and pair items (`backend_model`,
  `segments`) after them. A previous release takes the first item of a name, so
  it keeps working after a rollback.
- Names without a pair are not stored when CM resolves pairs, so an empty pair
  set cannot fall back to names.

A start asks again (bounded warmup) whenever the stored snapshot has no pair
items. Until a refresh in this process succeeds, such a snapshot prices nothing
and events stay `pending`.

## Formula stamp

`pricing_revision` is `billed-v1:<CM revision>`, or `billed-v1-kept:<CM
revision>` when the correction kept an old amount. A row without the `billed-v1`
prefix was written by an older formula.

## Correction of stored rows

`Corrector` runs in the price refresh loop after a successful refresh, never in
the startup warmup and outside the refresh mutex.

- It waits, and logs once, until the snapshot has pair items: correcting by name
  against a CM that cannot resolve would have to be redone.
- Segments keep every price version, so the result is the same whether alias
  rules are deleted before, during or after the correction.
- Rows of a lost rule stay unstamped and each name is logged once. When only
  such rows are left, they are read again only after the revision changes;
  recreating the rule in CM repairs them.
- It takes `final`, `unknown` and NULL-status rows without the stamp, from both
  event tables, newest first. `provisional` and `pending` rows are the settler's.
  Rows with NULL `cost_usd` or `cost_available` are excluded and counted in the
  log.
- A usable price (including an explicit 0) writes the new cost and `final`.
  Without one, the amount stays; a `final` amount is stamped `kept`. A pair the
  snapshot does not answer yet is left unstamped.
- Each page of 1,000 rows commits cost, stamp and bucket deltas in one
  transaction, so a stop at any point neither repeats nor skips a row. The stamp
  is the only marker, which also covers rows an older build writes after a
  rollback.
- Aggregation is paused for at most 25 pages at a time and one refresh spends at
  most 60 seconds, so the snapshot stays fresh. Stale quota cycles are
  recomputed after the last page.
- The pause does not queue: a sync round that needs a rollup repair while a
  slice holds it fails with "already paused". Its cursors advance only in the
  commit transaction, so the next round reads the same batch again, and the
  correction ends. A short gap between slices would not make a round that lands
  inside a slice succeed.
- A page that fails (for example a missing bucket) is logged and retried on the
  next refresh; other pages continue.
- The log has a start line, a progress line per slice and a summary: corrected,
  kept, moved to 0, excluded, failed, lost rules, rows by basis, USD before and
  after. Check the count moved to 0.
- Measured: 340,000 synthetic rows (all current, five quota cycles) took 24
  seconds of correction work on a Linux development machine, over two
  refreshes. The production Windows disk was not measured.

## Recheck after a price change

An event priced between a rule change and the next refresh has the old price
and is already `final`. Before the correction, each run of the refresh loop
rechecks current rows whose timestamp lies between a segment boundary of the
last 24 hours and that boundary plus `PRICING_STALE_AFTER` plus 2 minutes, and
whose stamp names another revision. It uses the correction's write path and
pauses aggregation only when there is something to write. If the keeper then
gets no snapshot for over 24 hours, those rows are never rechecked.

## Known differences from Credit Manager

- A price rule edited before CM kept rule versions: CM's rules at its install
  time are used.
- A request in flight when a rule changes: CM goes by reservation time, the
  keeper by the event's start.
- A change of CM's unknown-pricing policy has no history.
- CM billed from the parsed response body and its counters differ from the host
  usage.
- A failed request with tokens where CM wrote a zero `attempt_failed` row.
- Several usage records in one reservation: CM bills only the first.
- CM lost the usage and charged the reservation (`reserved_fallback`).
- A late CM correction that passes the provider with an empty accounting mode.
- Requests with a native CPA key: CM has no record; the keeper keeps an estimate.
- Quota cycles that started before the 90-day window keep their old cost.

`ledger_snapshot_test.go` checks the engine against a recorded CM ledger when the
local snapshots are present.

## Ordering

The pricing engine is wired before the source sync scheduler starts, so every
event inserted by backfill or incremental sync is priced at insertion (ref:
DL-011). Pairs to quote come from one query grouped by requested name and
backend over local `usage_events` and `usage_events_archive`: a pair with any
pending or provisional row leads, then the rest. In each group, pairs with a
current event come before pairs found only in the archive, because after a first
copy the archive holds the highest ids; then `MAX(id)` descending, with name and
backend as the stable tie. The list is unioned with Main's distinct pairs when
Main is readable; a Main failure is logged and ignored (ref: DL-005). Every
refresh also requests the pairs of the current snapshot, so a round that runs
before backfill or Main is open cannot price previously quoted pairs out of it.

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

Settlement never changes `final` and `unknown` rows. Source replay never writes cost
columns or `cost_status`, so repeating settlement or replaying the overlap
window adds nothing.
