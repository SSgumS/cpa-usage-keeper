# internal/coworkerupstream

Outbound boundary from the keeper to credit-manager (via CPA): key
revalidation, personal quota, connected-account quotas, routing strategy, and
effective pricing pass through this package. The CPA client separately reads
connected-account inventory (ref: DL-004, DL-005, DL-007).

## Invariants

- User keys (`tk-<kid>-<secret>`) are injected per request from the bounded
  in-memory TTL store and never persisted, logged, placed in URLs, or returned
  in errors; the admin key exists only server-side (ref: DL-004, DL-007).
- Responses decode into typed projections: additive upstream fields are
  ignored (compatible plugin releases keep working) and never escape because
  only the typed fields are re-exported; wrong-typed, missing required, or
  incoherent fields (status/allowed/price, negative micro-USD rates, missing
  key section) fail the call (ref: DL-007).
- Effective pricing sends `items` and `resolve` (at most 1000 each). `resolved`
  absent means Credit Manager does not price by backend. When present, every
  pair must be answered once, with explicit rates, rising segment times and one
  open last segment.
- Connected-account quota pagination uses `page_size=24`, caps of 84 pages /
  2000 accounts, and no `q` parameter. CPA inventory is fetched separately
  through the existing CPA client from v8 config and credentials endpoints:
  credential pages are capped at 50 / 5000 accounts, with four model lookup
  workers. Inventory and quotas refresh independently, join server-side by auth
  index, and retain their last complete snapshots on incomplete fetches
  (ref: DL-007).
- Per window id, only current windows cross the boundary: those with no reset or
  a reset after now, or, when none is current, the newest ended non-partial cycle.
  Credit Manager returns ended cycles as history for its own week picker; shown
  beside a current window they read as extra limits. Codename windows are dropped.
- Release order: ship this Keeper before the Credit Manager that sends
  `seven_day_model_*` windows. An older Keeper has no label for that id, so it
  humanises the id into a reworded name and skips the model-name check that this
  Keeper applies before it shows a model name.
- Pseudonymization happens inside this package before data crosses the
  boundary: identifiers, indices, names, emails, paths, base_urls,
  credentials, raw errors, warmup detail, and aggregate pool usage are never
  re-exported (ref: DL-007).
- Both `lookup/data` calls send a far-future `from`: Credit Manager otherwise
  scans the key's whole ledger for history the keeper discards, on the one
  database connection it shares with live traffic. `key`, `overview` and
  `model_token_usage` ignore the filter; history totals come back as zeros, so
  they are never relayed.
- Key revalidation probes `lookup/data?recent_only=1&page_size=1`; zero usage
  and zero balance are valid states, and errors classify into invalid key
  (401) versus upstream failure (503) (ref: DL-004).
- Key inventory fetch pages admin `GET credit-manager/keys` with
  `page_size=100` and caps at 1000 pages. A round is complete only when every
  page is 200 with echoed `page`/`page_size`/`total`/`total_pages` staying
  constant, unique ids equal `total`, and kids are unique and well-formed
  base32 (16 chars, 10-byte decoded). Items decode only `id`, `kid`,
  `enabled`, `revoked_at`, `expires_at`, and `created_at`; bodies and keys
  never appear in errors (ref: DL-008).
- History stays with the original key identity: a replacement key (new `kid`)
  is a new principal (`cmk:<kid>`) and does not inherit the prior key's
  events — deliberate spec decision, not a gap.
