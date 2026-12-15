# CLAUDE.md

## Overview

Single outbound boundary from the keeper to credit-manager with typed allowlist decoding and pseudonymization.

## Files

| File | Contents (WHAT) | Read When (WHEN) |
| --- | --- | --- |
| `client.go` | HTTP client, admin/user-key request paths, allowlist decoder, admin write forwarder | Changing upstream transport or auth headers |
| `lookup.go` | Key revalidation probe (`lookup/data?recent_only=1`) and personal quota fetch | Changing revalidation or quota reads |
| `auth_quotas.go` | Connected-account pagination (page_size=24, caps 84/2000) and pseudonymization | Changing connected-account fetch or redaction |
| `pricing_effective.go` | Effective pricing contract types and fetch with contract validation | Changing the pricing contract |
| `README.md` | Boundary invariants: key custody, allowlists, incomplete-never-replaces | Understanding leak-prevention rules |
| `client_test.go` | Client, allowlist, pagination, and pseudonymization tests | Verifying boundary behavior |
| `compat_test.go` | Additive-field compatibility, no-leak, and malformed-contract tests | Changing decode tolerance |
