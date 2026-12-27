# CLAUDE.md

## Overview

API-level tests for admin, key-viewer, and coworker surfaces.

## Files

| File | Contents (WHAT) | Read When (WHEN) |
| --- | --- | --- |
| `coworker_routes_test.go` | Coworker route access, 404 veil on admin/request-log surfaces | Verifying coworker authorization |
| `coworker_admin_readonly_test.go` | Every admin route of a coworker install classified as served or refused; quota cards from synced cycles, inspection unavailable, API key login refused | Adding an admin route or changing the read-only guard |
| `coworker_admin_status_test.go` | Admin `/status` `coworker_sync`: healthy, first sync, source gone, broken table, stale price | Changing the admin sync status |
| `coworker_identity_compositions_test.go` | Account names in comparisons and analysis compositions, unnamed accounts kept apart | Changing coworker compositions |
| `coworker_redaction_test.go` | Response scanning for identifier/credential leaks across coworker GET routes | Verifying redaction guarantees |
| `keeper_logs_test.go` | Keeper log access per role and install kind, states, no log line on failure | Changing the Keeper Logs endpoint |
| `models_test.go` | Model catalog on main and coworker installs, Credit Manager prices | Changing model routes |
| `coworker_usage_contract_test.go` | Cost status values, provisional/pending counters, freshness states | Changing coworker usage payloads |
| `coworker_usage_scope_test.go`, `coworker_usage_shared_test.go` | Scoped reads, Admin parity, archive visibility and filter options | Checking owner-specific responses |
| `coworker_session_cost_test.go`, `coworker_cost_coverage_test.go` | Session costs and range coverage | Verifying mixed pricing states and fractional boundaries |
| `coworker_source_pseudonym_test.go` | One account name across events, sessions, filters, cards and realtime for two coworkers | Verifying consistency across authentication types |
| `coworker_routing_distribution_test.go` | Owner isolation, window, role access and leak checks for the tier distribution | Changing the Real backend mix |
| `static_nested_assets_test.go` | Nested SPA bundle loading | Verifying direct links under a base path |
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
