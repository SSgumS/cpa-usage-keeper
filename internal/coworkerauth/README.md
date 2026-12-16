# internal/coworkerauth

Offline coworker authorization against a locally synced snapshot of the
credit-manager key inventory (ref: DL-007, DL-008, DL-009).

## Invariants

- Raw user keys are never persisted. After a successful online validation the
  raw key is hashed with argon2id (random 16-byte salt, m=19456 KiB, t=2, p=1,
  keyLen 32) into a PHC string bound to the inventory `key_id`. Errors and logs
  never contain raw key material or verifier strings.
- Offline login accepts only a key whose inventory row exists and is active
  (`enabled`, no `revoked_at`, unexpired) AND whose verifier is bound to that
  same inventory `key_id` AND whose hash matches. A key never validated online
  cannot log in offline; a verifier bound to a rotated-away `key_id` is
  rejected.
- Inventory replacement is atomic: a complete round swaps rows and meta in one
  transaction; any failure leaves the last healthy inventory and meta.
- A complete refresh revokes keys that are disabled, revoked, expired, or
  absent. Absent keys use a refresh-start cutoff so sessions minted after the
  fetch began are not judged by a stale snapshot. Revocation deletes the
  verifier and both persistent and in-memory sessions.
- Revocation work is owed only for a transition since the previous complete
  round, or while a kid still holds a verifier or persisted coworker session.
  A steady inactive key with nothing left produces no deletes. A failed session
  delete leaves its rows behind, so the next refresh retries until they drain.
- Online 401/403 revokes only when the credential is authenticated/bound (it
  verifies against the bound verifier) or when the inventory affirmatively
  marks the key disabled/revoked/expired. A wrong secret with a known public
  `kid` never evicts legitimate sessions or the verifier.
- Middleware upstream outage allows the session unless the inventory
  affirmatively marks the key inactive. An unreadable local inventory during an
  outage is a temporary 503, never an allow and never a revocation.
- On-demand refresh from login is single-flight and spaced at least 30 seconds
  apart.
