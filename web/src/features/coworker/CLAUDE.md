# CLAUDE.md

## Overview

Six coworker pages behind role-aware navigation with polling-only realtime.

## Files

| File | Contents (WHAT) | Read When (WHEN) |
| --- | --- | --- |
| `index.tsx` | CoworkerShell, route paths, role-aware navigation | Adding or renaming coworker routes |
| `CoworkerOverviewPage.tsx` | Overview, Realtime, Analysis, Balance, Connected Accounts pages | Changing those five pages |
| `CoworkerRequestEventsPage.tsx` | Request Events page with pagination | Changing event list UI |
| `coworkerApi.ts` | Typed coworker API client and `startPolling` helper | Changing API calls or polling |
| `shared.tsx` | `SyncFreshnessBanner`, status-aware `CostValue`/`formatCost`, coverage counters | Changing cost or freshness presentation |
| `README.md` | Polling-only rule, freshness banner, cost status and quota rendering | Understanding coworker UI invariants |
| `test/coworkerPages.test.tsx` | Page rendering and polling tests | Verifying page behavior |
