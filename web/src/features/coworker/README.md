# web/src/features/coworker

Seven pages share a role-aware shell: Overview, Realtime, Analysis, Request
Events, and Models reuse the dashboard; My Balance & Limits and Connected
Accounts remain personal pages. Shared usage requests use a coworker transport
and a server-owned session scope, not an Admin key or browser-selected key.

## Conventions

- Polling only: no EventSource or WebSocket on the coworker surface. Manual
  refresh also reloads the active view.
- The session identity determines ownership; a matching local plugin alias is
  only a label. Missing local alias or history must not broaden the scope.
- Models is an informational catalog, not a list of permitted models. Rates
  come from credit-manager rather than local Admin pricing rules; unavailable
  rates do not hide catalog entries. Personal restrictions appear separately on
  My Balance & Limits.
- Nested coworker links and their assets resolve under the application base,
  including deployments served from a path prefix.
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
- Connected Accounts inventories OAuth auth files and keyed or keyless AI
  provider accounts; Credit Manager quotas are joined separately by auth index.
  Identity names and credentials are not exposed. Incomplete and stale views
  remain visible (ref: DL-007).
- The configured backend mix shows primary weighted shares for low, med, high,
  and xhigh regardless of actual routing strategies. These are not traffic
  predictions: strategy differences, session affinity, and failover can route
  elsewhere. OAuth auth eligibility requires the tier alias to be registered;
  unsupported targets are unresolved. Lower priorities are standby and weight
  zero is excluded. Missing tiers render no data, never invented shares.
  Invalid shares are counted and skipped. Doughnut slices are SVG, not canvas,
  with text labels and percentages; above seven backends, the tail folds into
  one "Other" slice.
- Routing warnings name a non-`cpa-native` Credit Manager strategy, a CPA
  strategy other than `weighted-round-robin`, and unknown strategies. Accounts
  are grouped by kind (OAuth/auth, AI provider credential, unclassified). Models
  collapse after four entries. Raw upstream messages and unknown fields are
  never rendered.
