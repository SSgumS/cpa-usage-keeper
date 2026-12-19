# CLAUDE.md

## Overview

Single outbound boundary from the keeper to credit-manager with typed allowlist decoding and pseudonymization.

## Files

| File | Contents (WHAT) | Read When (WHEN) |
| --- | --- | --- |
| `client.go` | HTTP client, admin/user-key request paths, allowlist decoder, admin write forwarder | Changing upstream transport or auth headers |
| `lookup.go` | Key revalidation probe (`lookup/data?recent_only=1`) and personal quota fetch | Changing revalidation or quota reads |
| `auth_quotas.go` | Connected-account quota pagination (page_size=24, caps 84/2000) and pseudonymization | Changing quota fetch or redaction |
| `routing_settings.go` | Credit Manager routing strategy lookup | Changing connected-account routing warnings |
| `pricing_effective.go` | Effective pricing contract types, fetch with contract validation, batched fetch (<=1000 pairs, one revision, exact coverage) | Changing the pricing contract or batching |
| `key_inventory.go` | Admin key inventory paging (page_size=100, cap 1000 pages) with DL-008 completeness validation and public-only allowlist | Changing key inventory sync or CM keys contract decoding |
| `README.md` | Boundary invariants: key custody, allowlists, incomplete-never-replaces | Understanding leak-prevention rules |
| `client_test.go` | Client, allowlist, pagination, and pseudonymization tests | Verifying boundary behavior |
| `compat_test.go` | Additive-field compatibility, no-leak, and malformed-contract tests | Changing decode tolerance |
