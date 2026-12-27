# CLAUDE.md

## Overview

HTTP API layer: admin routes, key-viewer routes, and the coworker route group with ownership enforcement.

## Files

| File | Contents (WHAT) | Read When (WHEN) |
| --- | --- | --- |
| `router.go` | Route registration, CoworkerProviders wiring, coworker veil middleware on admin/request-log groups, read-only guard and coworker variants of `/status` and `/models` | Adding routes or changing middleware order |
| `coworker_auth.go` | Coworker login/logout, session issue, 60s revalidation middleware | Changing coworker authentication |
| `coworker_read_only.go` | Coworker-install guard: admin writes outside the allow list, and listed reads, return 403 `read_only_mirror` | Adding an admin write route or a GET that calls a provider |
| `coworker_usage.go` | Session owner, status, key label and freshness; admin `/status` with `coworker_sync` (state, tables, pricing age) | Changing coworker identity or sync status |
| `coworker_account_names.go` | Stored account names shared by all coworkers: numbering, lookup, ordering (rules in `internal/coworkerupstream/README.md`) | Changing how accounts are named |
| `coworker_identity_labels.go` | Account names and owner-keyed rows for comparisons and analysis compositions, keyed session ids | Exposing identity-keyed data to coworkers |
| `coworker_usage_scope.go` | Owner-locked dashboard routes, event filters, sessions and cost coverage | Changing shared coworker usage reads |
| `keeper_logs.go` | `/keeper-logs` for the admin of a coworker install; pages the keeper's own log through `internal/logging/reader.go` and never logs | Changing the Keeper Logs endpoint |
| `models_test.go` | Catalog and effective rate projection tests | Verifying read-only Models |
| `coworker_quota.go` | Coworker personal quota and connected-accounts endpoints | Changing coworker quota reads |
| `connected_accounts_sync.go` | Independent inventory and quota snapshot refresh runner | Changing accounts refresh cadence |
| `connected_inventory.go` | Inventory projection, quota join keys and label protection | Changing connected-account inventory |
| `connected_tiers.go` | Configured tier backends: shares, standby and unavailable reasons | Changing tier membership or shares |
| `connected_model_guard.go` | Removes private names from model names shown to coworkers | Changing which model names coworkers see |
| `coworker_routing_distribution.go` | Session owner's request distribution per tier | Changing the Real backend mix |
| `coworker_auth_test.go` | Coworker auth, session, revalidation tests | Verifying auth behavior |
| `coworker_account_names_test.go`, `coworker_identity_labels_test.go`, `connected_inventory_labels_test.go` | Account name, pseudonym and label stability tests | Verifying coworker-visible labels |
| `pricing.go` | Pricing read routes; coworker installs proxy writes to credit-manager | Changing pricing routes |
| `auth.go` | Password login, API key login (refused on a coworker install) and session handlers | Changing admin or API key login |
| `auth_oidc.go` | OIDC login flow | Changing OIDC |
| `auth_sessions.go` | Session listing and revocation | Changing session management |
| `cost_read_routes.go` | Stored-cost read endpoints | Changing cost reads |
| `cpa_api_keys.go` | CPA API key management | Changing key management |
| `credential_priority.go` | Credential priority editing | Changing priorities |
| `credential_status.go` | Credential health status | Changing status views |
| `credentials.go` | Credential listing | Changing credential views |
| `error_events.go` | Error event endpoints | Changing error views |
| `errors.go` | Shared error responses | Changing error shapes |
| `health.go` | Health endpoint | Changing health checks |
| `models.go` | Model listing endpoints; a coworker install adds Credit Manager prices for admins and coworkers | Changing model views |
| `quota.go` | Quota endpoints | Changing quota views |
| `request_limits.go` | Request limit views | Changing limit views |
| `request_log_download_token.go` | Request-log preview/download tokens (404 for coworkers) | Changing request-log access |
| `startup.go` | Startup status endpoints | Changing startup flow |
| `static_routes.go` | Static asset serving | Changing asset serving |
| `update.go` | Self-update endpoints | Changing update flow |
| `usage_activity.go` | Activity endpoints | Changing activity views |
| `usage_analysis.go` | Analysis endpoints | Changing analysis views |
| `usage_api_key_options.go` | API key filter options | Changing filter options |
| `usage_events.go` | Usage event listing/detail | Changing event reads |
| `usage_events_live.go` | Live event stream (admin SSE) | Changing realtime |
| `usage_filter.go` | Shared usage filters | Changing filter semantics |
| `usage_identities.go` | Identity listing | Changing identity views |
| `usage_identity_models.go` | Per-identity model stats | Changing identity stats |
| `usage_identity_resolver.go` | Identity resolution | Changing identity mapping |
| `usage_overview.go` | Overview endpoints | Changing overview |
| `usage_overview_comparisons.go` | Overview comparison series | Changing comparisons |
| `usage_realtime_insights.go` | Realtime insights | Changing insights |
| `usage_resolution.go` | Usage resolution helpers | Changing resolution |

## Subdirectories

| Directory | Contents (WHAT) | Read When (WHEN) |
| --- | --- | --- |
| `test/` | API-level tests including coworker redaction and route tests | Verifying endpoint behavior |
