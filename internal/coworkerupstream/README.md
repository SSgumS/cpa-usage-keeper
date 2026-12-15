# internal/coworkerupstream

Single outbound boundary from the keeper to credit-manager (via CPA). Every
upstream call — key revalidation, personal quota, connected-account quotas,
effective pricing — passes through this package (ref: DL-004, DL-005, DL-007).

## Invariants

- User keys (`tk-<kid>-<secret>`) are injected per request from the bounded
  in-memory TTL store and never persisted, logged, placed in URLs, or returned
  in errors; the admin key exists only server-side (ref: DL-004, DL-007).
- Responses decode into typed projections: additive upstream fields are
  ignored (compatible plugin releases keep working) and never escape because
  only the typed fields are re-exported; wrong-typed, missing required, or
  incoherent fields (status/allowed/price, negative micro-USD rates, missing
  key section) fail the call (ref: DL-007).
- Connected-account pagination is fixed at `page_size=24` with caps of 84
  pages / 2000 accounts and no `q` parameter; hitting a cap or any error marks
  the result visibly incomplete, and an incomplete fetch never replaces the
  previous complete snapshot (ref: DL-007).
- Pseudonymization happens inside this package before data crosses the
  boundary: identifiers, indices, names, emails, paths, base_urls,
  credentials, raw errors, warmup detail, and aggregate pool usage are never
  re-exported (ref: DL-007).
- Key revalidation probes `lookup/data?recent_only=1&page_size=1`; zero usage
  and zero balance are valid states, and errors classify into invalid key
  (401) versus upstream failure (503) (ref: DL-004).
- History stays with the original key identity: a replacement key (new `kid`)
  is a new principal (`cmk:<kid>`) and does not inherit the prior key's
  events — deliberate spec decision, not a gap.
