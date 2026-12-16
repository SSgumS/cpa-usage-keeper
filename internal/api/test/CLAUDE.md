# CLAUDE.md

## Overview

API-level tests for admin, key-viewer, and coworker surfaces.

## Files

| File | Contents (WHAT) | Read When (WHEN) |
| --- | --- | --- |
| `coworker_routes_test.go` | Coworker route access, 404 veil on admin/request-log surfaces | Verifying coworker authorization |
| `coworker_redaction_test.go` | Response scanning for identifier/credential leaks | Verifying redaction guarantees |
| `coworker_usage_contract_test.go` | Cost status values, provisional/pending counters, freshness states | Changing coworker usage payloads |
| `pricing_write_proxy_test.go` | Coworker pricing writes proxying to credit-manager | Verifying write proxying |
| `auth*_test.go` | Password, OIDC, embed-session, session metadata tests | Changing authentication |
| `login_security_test.go` | Login rate limiting and security | Changing login protection |
| `key_viewer_*_test.go` | Key-viewer scoped access tests | Changing key-viewer role |
| `usage_*_test.go` | Usage overview/analysis/events/filter/identity endpoint tests | Changing usage endpoints |
| `quota_*_test.go` | Quota endpoint tests | Changing quota endpoints |
| `credential*_test.go` | Credential route tests | Changing credential routes |
| `pricing_test.go`, `pricing_test_helper_test.go` | Pricing route tests and helpers | Changing pricing routes |
| `router_test.go`, `startup_test.go`, `readiness_test.go` | Router, startup, readiness tests | Changing routing or startup |
| `api_fixtures_test.go`, `session_fixtures_test.go`, `credential_api_fixtures_test.go` | Shared test fixtures | Writing API tests |
| other `*_test.go` | Endpoint-specific tests named for their route | Changing the matching endpoint |
