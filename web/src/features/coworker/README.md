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
- The backend mix has two views. **Theory** lists every backend configured for
  low, med, high and xhigh. Active shares are weight fractions among the highest
  priority that can serve. Lower priorities are standby. A backend that cannot
  serve stays listed without a share and with a reason: no login, login or group
  disabled, model not offered by the login, weight 0, or overridden by an earlier
  entry for the same alias and provider (CPA uses only the first). Hiding such
  backends made a tier look complete when it was not.
- Theory shares are not traffic predictions: strategy differences, session
  affinity and failover can route elsewhere. Weight 0 counts as unavailable under
  every strategy because shares are defined by weights; the page warns when a
  strategy is not weighted.
- **Real** counts only the session owner's successful requests of the last 7
  days. Pool-wide usage must not reach coworkers, so there is no pool view.
  Suffixed aliases such as `high(8192)` count under their tier. A login missing
  from the inventory shows as an unknown backend.
- Model names are part of the privacy boundary: known login, account and
  provider-group names are removed, and a slash-qualified name is sent only when
  the inventory lists it. A CPA login `prefix` stays visible because clients must
  type it, so it must not hold a private name.
- Account and backend names come from the server (`pseudonym` on cards, `label`
  on backends); the browser numbers nothing. Rules are in
  `internal/coworkerupstream/README.md`.
- Provider values use an allow list (`coworkerQuotaProviderTypes` in the backend,
  which includes `interactions`). Any other name is replaced by a keyed `acct-…`
  label, so a login, account or provider-group name, or a forged
  `openai-compatibility/<name>`, never reaches the browser. Openai-compatible groups
  use their keyed `openai-compatibility/acct-…` label from the same snapshot.
- Colors follow the backend across tiers and views where possible, but seven
  slots exist. Uniqueness inside one doughnut wins over a stable color. The
  legend always lists every backend, even when small slices fold into "Other".
- Account cards import the admin credential card parts
  (`components/usage/credentials`, `SubscriptionBadge`, `ProviderBrandIcon`), so
  a prop change there affects this page. Percentages mean remaining quota.
- Credit Manager sends raw window ids or Chinese text as labels. Labels are
  derived from the window id and duration, and unknown ids are humanized. A Codex
  additional window shows its upstream limit name, without Credit Manager's
  "primary" or "secondary" suffix, only when that name has a plain shape and is not
  the "additional-<number>" fallback; otherwise it shows the generic "Additional
  limit" label. A numbered limit with no duration or name shows "Quota <number>".
  Windows without a computable percentage stay visible with a reason.
- Claude limits are named by translated labels: "5h · all models", "Weekly · all
  models", and "Weekly · <model> only" for a per-model weekly window (Opus, Sonnet,
  or the model name from the upstream label when that name is a plain name, else
  "Weekly · one model"). Without a translator these windows have no label and show
  the generic "Quota <number>". Ungrouped bars span the full card row; Antigravity
  groups keep two columns.
- API-provider cards list the models of the whole group. Only the tier view
  follows overrides set on a single key.
- Older servers send no `state` or `reason`; the `standby` flag is the fallback.
- Routing warnings name a non-`cpa-native` Credit Manager strategy, a CPA
  strategy other than `weighted-round-robin`, and unknown strategies. Raw
  upstream messages and unknown fields are never rendered.

## Accepted limits

- Per-login alias overrides (`model_aliases` in an auth file) are not read by the
  inventory. The tier view follows only the global OAuth alias table and the
  models of provider groups.
- A Codex additional limit name and the Claude per-model weekly name (the
  "Weekly · <model> only" label) are checked by shape only (letters, digits, spaces
  and `.+()-`, up to 40 characters). The page cannot tell an upstream name from an
  account name of the same shape, so the backend must keep account names out of
  window labels. A Claude name that fails the check shows "Weekly · one model".
