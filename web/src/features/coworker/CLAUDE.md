# CLAUDE.md

## Files

| File | What | When |
| --- | --- | --- |
| `index.tsx` | Seven routes, toolbar, status and shared `UsagePage` integration | Changing navigation or refresh |
| `CoworkerBalancePage.tsx` | Personal balance, limits and model usage | Changing quota presentation |
| `CoworkerAccountsPage.tsx` | Connected accounts page: banners, backend mix, account groups | Changing page structure |
| `CoworkerAccountsPage.module.scss` | Account grid and backend-mix styles, palette slots | Changing layout or doughnut styling |
| `ConnectedAccountCard.tsx`, `ConnectedAccountCard.module.scss` | Account card built on the admin card parts | Changing account cards |
| `AccountProviderIcon.tsx`, `AccountProviderIcon.module.scss` | Brand icon with neutral fallback | Changing provider icons |
| `RoutingMix.tsx` | Theory/Real switch and Theory tier panels | Changing the configured view |
| `RoutingObserved.tsx` | Real tier panels and their polling | Changing the traffic view |
| `RoutingDonut.tsx`, `RoutingLegend.tsx` | Doughnut and legend rows shared by both views | Changing chart rendering |
| `accountsRouting.ts` | Tier normalization, color slots, strategy flags, account kinds | Changing how routing data is normalized |
| `accountsObserved.ts` | Normalization of the owner's request distribution | Changing Real view data |
| `accountsWindows.ts` | Quota window labels, capacity and card rows | Changing or adding window labels |
| `accountsPlanBrand.ts` | Routing backend label and plan badges | Changing backend labels or adding a plan |
| `coworkerApi.ts` | Personal quota, connected-account and routing-distribution requests | Changing personal page data |
| `useCoworkerResource.ts` | Resource polling and cancellation | Changing refresh behavior |
| `shared.tsx` | Shared display helpers, `SyncFreshnessBanner`, and its detailed admin variant fed by `adminSyncFreshness` (tables, last error class, price age) | Changing coworker or admin sync status presentation |
| `README.md` | Ownership, freshness, quotas, backend mix and privacy rules | Checking view constraints |

## Subdirectories

| Directory | What | When |
| --- | --- | --- |
| `test/` | Navigation, role and personal page tests | Verifying the coworker UI |
