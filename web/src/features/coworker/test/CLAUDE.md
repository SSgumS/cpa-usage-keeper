# CLAUDE.md

## Overview

Tests for the coworker frontend pages.

## Files

| File | Contents (WHAT) | Read When (WHEN) |
| --- | --- | --- |
| `coworkerPages.test.tsx` | Page and freshness behavior | Verifying coworker display states |
| `coworkerShell.test.tsx` | Navigation and shared views | Verifying coworker routes |
| `CoworkerBalancePage.test.tsx` | Personal balance presentation | Verifying quota and limit states |
| `CoworkerAccountsPage.test.tsx` | Account cards, Theory and Real views, locale coverage | Verifying account and routing states |
| `accountsRouting.test.ts` | Tier normalization, color slots and strategy warnings | Verifying routing helper rules |
| `accountsObserved.test.ts` | Request distribution normalization | Verifying Real view data |
| `accountsWindows.test.ts` | Quota window labels and capacity | Verifying window labels per provider |
| `accountsPlanBrand.test.ts` | Provider names, group numbers and plan mapping | Verifying names and badges |
