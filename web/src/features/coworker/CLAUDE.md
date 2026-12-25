# CLAUDE.md

## Files

| File | What | When |
| --- | --- | --- |
| `index.tsx` | Seven routes, toolbar, status and shared `UsagePage` integration | Changing navigation or refresh |
| `CoworkerBalancePage.tsx` | Personal balance, limits and model usage | Changing quota presentation |
| `CoworkerAccountsPage.tsx` | Connected accounts and configured backend doughnuts | Changing account presentation |
| `CoworkerAccountsPage.module.scss` | Account and routing-mix styles, palette slots | Changing account or doughnut styling |
| `accountsRouting.ts` | Pure routing-tier, strategy, and account-kind helpers | Changing how routing data is normalized |
| `coworkerApi.ts` | Personal quota and connected-account requests | Changing personal page data |
| `useCoworkerResource.ts` | Resource polling and cancellation | Changing refresh behavior |
| `shared.tsx` | Shared display helpers, `SyncFreshnessBanner`, and its detailed admin variant fed by `adminSyncFreshness` (tables, last error class, price age) | Changing coworker or admin sync status presentation |
| `README.md` | Ownership, freshness, quotas and configured routing shares | Checking view constraints |

## Subdirectories

| Directory | What | When |
| --- | --- | --- |
| `test/` | Navigation, role and personal page tests | Verifying the coworker UI |
