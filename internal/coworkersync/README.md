# internal/coworkersync

Read-only synchronization from incumbent Main SQLite into Coworker SQLite.
This package is the only component in the installation holding a connection to
Main SQLite; web request paths read only Coworker SQLite (ref: DL-002).

## Invariants

- Main SQLite is opened read-only; SQLite online backup (`VACUUM INTO`) onto a
  staged copy is reserved for initial backfill and affected-table reconcile,
  never for steady-state incremental reads (ref: DL-002).
- `source_event_id` equal to the source row id is the sole event identity;
  `request_id` and `event_key` never deduplicate, and `source_table` is
  location metadata only because rows move between active and archive tables
  (ref: DL-003).
- Each source table advances an independent id cursor plus a
  `SYNC_READ_OVERLAP` (default 30m) `(timestamp,id)` replay window; cursors
  advance atomically inside the event commit transaction, never before it
  (ref: DL-003).
- Unknown source schema fails closed and retains the last complete data;
  an adapter-version bump forces an affected-table reconcile at next startup
  before incremental sync resumes.
- After every committed batch the scheduler calls
  `NotifyUsageEventsCommitted`; raw insertion alone does not wake rollups or
  quota aggregation (ref: DL-009).
- Event cost history is immutable: replayed conflicts update only
  source-mutable columns and never rewrite `cost_micro_usd`, the legacy
  aggregation-compatible `cost_usd` projection, `cost_available`, or
  `pricing_revision` (ref: DL-006). `cost_micro_usd` is the authoritative exact
  value; `cost_usd` exists so the incumbent rollup/quota readers can consume
  coworker events without a second pricing path.

## Evidence anchors

The 30m overlap default derives from the phase-0 snapshot measurements:
4445 timestamp/insertion inversions, maximum observed insertion lag 10m56.6s,
and 108 duplicate `request_id` groups. Lowering the overlap requires fresh lag
analysis; the id cursor backstop stays active regardless (ref: DL-003).

## Failure posture

Security and historical correctness outrank availability: failed or partial
rounds keep the last complete state and surface staleness through
`sync_state` freshness instead of fabricating partial fresh data.
