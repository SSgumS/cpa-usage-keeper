# internal/coworkersync

Read-only synchronization from incumbent Main SQLite into Coworker SQLite.
This package is the only component in the installation holding a connection to
Main SQLite; web request paths read only Coworker SQLite (ref: DL-002).

## Invariants

- Main SQLite is opened read-only; SQLite online backup (`VACUUM INTO`) onto a
  staged copy is reserved for initial backfill and affected-table reconcile,
  never for steady-state incremental reads (ref: DL-002).
- `source_event_id` equal to the source row id is the sole event identity;
  `request_id` and `event_key` never deduplicate. `source_table` records where
  main holds the row; it scopes admin reads and is never part of the identity,
  because rows move between active and archive tables (ref: DL-003).
- Each event table advances an independent id cursor plus a
  `SYNC_READ_OVERLAP` (default 30m) `(timestamp,id)` replay window; cursors
  advance atomically inside the event commit transaction, never before it
  (ref: DL-003).
- Unknown event-table schema fails the event stage closed and retains the last
  complete data; an adapter-version bump forces an affected-table reconcile at next startup
  before incremental sync resumes. Under that drift the probe still runs each
  check whose columns exist, and a continuity loss stops the round before the mirror stage.
- A reopened Main source is probed once per handle before any cursor is used.
  Ids regressing below stored cursors, or a different identity at a cursor
  anchor, fail closed with the `continuity_lost` class. Local rows are never
  rewritten automatically. Recovery needs the correct original Main source
  restored, or an operator investigation; no reconcile command exists and nothing
  resets automatically. Hot-to-archive moves keep their ids, so the probe reads
  both lanes (ref: DL-003).
- After every committed batch the scheduler calls
  `NotifyUsageEventsCommitted`; raw insertion alone does not wake rollups or
  quota aggregation (ref: DL-009). When replay changes an existing event's
  aggregated projection, or reconciliation deletes missing events, affected
  rollup buckets are repaired in the event transaction with aggregation paused.
  Repair includes old and new timestamps and is bounded to affected buckets.
- Source replay never changes cost history: replayed conflicts update only
  source-mutable columns and never rewrite `cost_micro_usd`, the legacy
  aggregation-compatible `cost_usd` projection, `cost_available`, or
  `pricing_revision` (ref: DL-006). `cost_micro_usd` is the authoritative exact
  value; `cost_usd` exists so the incumbent rollup/quota readers can consume
  coworker events without a second pricing path.

## Copied tables

The mirror stage runs after the event stage of each round, so admin pages read
main's data from local tables. It reads main in one read-only transaction and
closes it before any local write; error event pages are read after it.

| Main table | Copy rule |
| --- | --- |
| `usage_events`, `usage_events_archive` | Event stage; each row ends in the local table of the same name (see Archived events). Local ids and Credit Manager costs differ from main |
| `cpa_api_keys` | All listed columns, compared by id |
| `usage_identities` | All listed columns including statistics, compared by id |
| `quota_cycles`, `quota_percent_segments` | One lane. Observation columns copied; totals recomputed from local events with Credit Manager cost |
| `error_events` | Appended by id; reloaded when main's highest id falls below the cursor |

- Mirror-stage rows keep main's ids. The stage writes only differences, so an
  unchanged main causes no row write in those tables.
- A key, identity or quota row missing on main is deleted locally. A failed
  read deletes nothing.
- Each lane has its own required columns and `coworker_sync_state` row. A
  missing table or column stops that lane only, keeps its last copy, and is
  named in the admin status. An extra column on main is logged once, not copied.
- An event-stage error does not skip the mirror stage unless main is
  unreadable or continuity is lost.
- `last_success_at` is set only after the last page of a lane.
- The local identity statistics job is off (`DisableIdentityStatistics`). Its
  watermark, `last_aggregated_usage_event_id`, is in main's id space; running it
  against local ids would count events twice or skip them.
- A changed cycle boundary or segment marks the cycle dirty for the local
  aggregator. A cycle that started before the 90-day window is never
  recalculated: its first copy takes main's counts with cost unavailable, not
  zero, which would read as free.
- `AdapterVersion` stays unchanged when a mirror lane is added. A new value
  forces a full event re-import and gives the mirror lanes nothing.
- Writes bypass the recent-event cache. `AfterRound` reloads the cache instead of
  appending, because every round replays the overlap window.

## Archived events

Every copied event is in exactly one local table, the same one as on main:
`usage_events` or `usage_events_archive`. Main's admin reads use only its current
table, so admin reads here are right without a filter. Coworker reads set
`IncludeArchive` and see the full own history.

- **Label first, move later.** A row read through the archive lane is inserted
  into `usage_events` with the archive label. That lane reads ids above its
  cursor, but main archives by time, so `relabelArchivedEvents` also asks main's
  current table for old local rows and labels the missing ones. In
  `usage_events` the label means "waiting to move".
- **Aggregation limit.** Aggregation reads only `usage_events`. A row moves when
  the overview, activity and latency positions have all passed it. Until then an
  admin list can show an event that main has just archived.
- **The move** runs at the end of the event stage, in transactions of 500 rows,
  and changes no column: same id, cost, status and label. Nothing records its
  progress, so an interrupted move continues in the next round. It runs only
  after a start, a new label, a reconcile, or while rows still wait.
- **Writes find the row.** A replayed event updates its archived row instead of
  inserting and pricing a second one. When main shows the event as current again
  (restored backup), the row moves back under the same id first.
- **One row per event** rests on the unique `source_event_id` index of each
  table. The archive's index is created at coworker startup, not by a migration:
  main's own archive must keep no secondary index. An event found in both tables
  is logged at startup and never moved.
- **Read both tables** in anything that repairs or rebuilds totals: bucket
  repair, phantom deletion, continuity probe, settlement and pricing pairs do. A
  rebuild of a rollup from `usage_events` alone would lose the archived part.

Local archiving by age stays off (`MirrorUsageEvents`): main alone decides which
events are archived.

## Latency samples

Latency sampling picks requests by id. Aggregation uses `source_event_id` when
set, so the coworker samples by main's id; main has no value there and uses `id`.
Only `LoadUsageAggregationEventPageWithSampleKey` reads the column: the shared
`UsageAggregationEventProjectionColumns` must not include it, because legacy
migrations use that list before the column exists.

A database written by an older build holds samples keyed by local ids. The first
start deletes the latency rows, sets the latency checkpoint to 0 and stores the
`app_settings` marker `coworker.latency_sample_key`, all in one transaction. The
marker prevents a second reset.

## Upgrade and rollback

Upgrade from beta09 is in place, without a full event re-import. Roll back only
to a build that contains the copy lanes above. beta09 has live admin writes to
CPA, runs the identity statistics job against copied statistics, and exposes
account names to coworkers.

After the first move, go back to an older build only together with the database
set captured before the upgrade (`Rollback-CoworkerKeeper.ps1 -RestoreDatabase`).
An older build does not read `usage_events_archive`; its next full reconcile
inserts the moved events again and counts them twice. The automatic rollback of
`Upgrade-CoworkerKeeper.ps1` restores the database itself; a rollback that keeps
the current data does not.

A newer build corrects stored costs once (see `internal/coworkerpricing`). A
build without that correction keeps the corrected rows, writes new rows with its
own formula, and the next upgrade corrects exactly those.

## Known limits

- Live quota and inspection results exist only in main's memory. Quota cards show
  the last copied observation; inspection is unavailable here.

## Evidence anchors

The 30m overlap default derives from the phase-0 snapshot measurements:
4445 timestamp/insertion inversions, maximum observed insertion lag 10m56.6s,
and 108 duplicate `request_id` groups. Lowering the overlap requires fresh lag
analysis; the id cursor backstop stays active regardless (ref: DL-003).

## Source independence

The scheduler opens Main SQLite lazily and retries every sync interval while
Main is missing or unreadable; it never exits on an unavailable source. Opening
re-checks that Main and Coworker resolve to different files (ref: DL-010).
I/O-class failures drop the handle and reopen on the next round; unknown source
schema keeps its fail-closed handling. Runtime status exposes availability,
attempt time, error class, start time, and first-sync completion.

## Staging safety

Backfill and reconcile staging lives under `<WORK_DIR>/tmp/coworker-staging/`
in a private directory carrying an ownership marker. Before `VACUUM INTO`, the
target volume must hold at least 1.25x the Main database plus its WAL sidecar;
startup and cleanup remove only marked staging directories (ref: DL-011).

## Failure posture

Security and historical correctness outrank availability: failed or partial
rounds keep the last complete state and surface staleness through
`sync_state` freshness instead of fabricating partial fresh data. Pricing
warmup is a single bounded attempt (120s default), made before a backfill or
reconcile and whenever the stored snapshot lacks a requested and backend pair found
locally or in main, as after an upgrade or against a Credit Manager that does
not resolve pairs; its failure is logged and
does not block startup (ref: DL-006).
