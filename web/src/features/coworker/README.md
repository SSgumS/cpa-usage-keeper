# web/src/features/coworker

Six coworker pages — Overview, Realtime, Analysis, Request Events, My
Balance/Limits, Connected Accounts — behind role-aware navigation inside the
forked keeper shell (ref: DL-001).

## Conventions

- Polling only: no EventSource and no WebSocket anywhere on the coworker
  surface; `startPolling` is the single realtime mechanism.
- Every page renders the sync freshness banner with the real `last_success_at`
  even before the stale threshold; stale and incomplete states are explicit,
  never hidden.
- Unavailable cost renders as unavailable, never as zero; zero quota means
  unlimited and null means unknown, and the two states render distinctly
  (ref: DL-006).
- Ownership is enforced server-side before every read; this client only
  renders the session owner's data and offers no preview/download affordance
  for raw request logs, which stay 404 for coworkers (ref: DL-008).
- Connected Accounts shows pseudonyms only; incomplete and stale pool views
  are first-class UI states (ref: DL-007).
