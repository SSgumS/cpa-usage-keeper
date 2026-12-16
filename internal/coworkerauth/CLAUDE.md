# CLAUDE.md

## Overview

Offline coworker authority: local credit-manager key inventory, argon2id verifiers bound to credit-manager key ids, and session/verifier revocation.

## Files

| File | Contents (WHAT) | Read When (WHEN) |
| --- | --- | --- |
| `verifier.go` | argon2id PHC encode (`NewVerifier`) and constant-time `Verify` | Changing verifier format or hash parameters |
| `store.go` | GORM access to inventory, meta, and verifier tables; atomic `ReplaceInventory`, `BindPending` | Changing persistence or inventory replacement |
| `authority.go` | `Authority`: offline authorization, online success/rejection recording, outage decision, `Revoke` | Changing offline login or revocation rules |
| `runner.go` | `InventoryRunner`: startup + 5m refresh, 30s single-flight `RefreshNow`, revocation callback | Changing refresh cadence or completeness handling |
| `authority_test.go` | Verifier, authority, store atomicity, and runner tests | Verifying offline and revocation behavior |
| `README.md` | Invariants: no raw keys, binding, fail-closed offline rules | Understanding security guarantees |
