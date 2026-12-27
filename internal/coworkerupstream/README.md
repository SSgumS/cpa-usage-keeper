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

## Account names

Every coworker sees one name per upstream account ("Claude 1", "Codex 2") on the
cards, request list, filters, sessions, realtime, comparisons and analysis. The
names are built by `internal/api/coworker_account_names.go`.

- Stored in the coworker database, `app_settings` key `coworker.account_names`
  (auth index to brand and number). The sync never copies that table from main,
  and backups copy the whole file.
- An entry is never changed or deleted, and the next number is the highest of
  the brand plus 1. Removed accounts keep their name in history.
- Named in the background only: at startup, after each sync round and on each
  inventory refresh. The first numbering takes active accounts, then deleted
  ones, then accounts seen only in history.
- OAuth logins and API keys of one brand share a sequence. OpenAI-compatible
  keys are "OpenAI-compatible N"; a provider outside the allow list is "AI
  provider N", never its real name. An account not named yet is "New account",
  or the brand alone on a card. An empty auth index is "Unattributed".
- Rows are keyed by the per-viewer filter token, never by the name, so filter
  tokens and session ids still differ between coworkers.

### What a shared name shows

Coworkers can match accounts with each other by name, and a gap or a high number
hints that other accounts existed. It does not show emails, file names, custom
provider names, auth indexes or anyone else's requests.

### When a name stays

The name is bound to the CPA auth index, a hash of the auth file path, or of the
base URL and API key.

| Event | Result |
| --- | --- |
| Token refresh, restart, reorder, disable, or remove and add back the same file | Same name |
| CPA's re-login on an existing account (it keeps the file) | Same name |
| New login of the same Claude, Antigravity, xAI or Devin account | Same name when the file name is the same, which is the normal case. A one-time CPA rename of an old Claude file gives a new name |
| New Codex login after a plan change | New name: the plan is part of the file name |
| New Kimi login without choosing the existing account | New name: the file name contains the time |
| File content replaced by another account under the same file name | Same name: CPA itself sees the same account |
| API key or base URL changed, or auth folder moved | New name |

Restoring an older database loses the names given after that copy; those
accounts are numbered again.
