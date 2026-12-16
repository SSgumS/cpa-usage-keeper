# web/src/features/coworker

Six coworker pages — Overview, Realtime, Analysis, Request Events, My
Balance/Limits, Connected Accounts — behind role-aware navigation inside the
forked keeper shell (ref: DL-001).

## Conventions

- Polling only: no EventSource and no WebSocket anywhere on the coworker
  surface; `startPolling` is the single realtime mechanism.
- Every page renders the sync freshness banner with the real `last_success_at`
  and `last_attempt_at` even before the stale threshold; fresh, stale,
  awaiting-first-sync and source-unavailable states are explicit, never
  hidden. The banner renders on empty results too, so recovery through
  polling is visible without any data.
- Cost status is explicit: `final` (real amount, including zero), `provisional`
  (last known rate, badged and revised after recovery), `unknown` (no valid
  price, no amount) and `pending` (awaiting price, no amount). Legacy events
  without `cost_status` derive `final`/`unknown` from `cost_available`.
  Unknown and pending amounts never render as `$0`; totals add provisional
  amounts and label unknown and pending coverage separately, with
  `cost_unknown_count` treated as inclusive of pending rows.
- Unavailable cost renders as unavailable, never as zero; zero quota means
  unlimited and null means unknown, and the two states render distinctly
  (ref: DL-006).
- Ownership is enforced server-side before every read; this client only
  renders the session owner's data and offers no preview/download affordance
  for raw request logs, which stay 404 for coworkers (ref: DL-008).
- Connected Accounts shows pseudonyms only; incomplete and stale pool views
  are first-class UI states (ref: DL-007).
