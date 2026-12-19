# CLAUDE.md

## Overview

Admin-facing pages: usage dashboard, login, and startup.

## Files

| File | Contents (WHAT) | Read When (WHEN) |
| --- | --- | --- |
| `LoginPage.tsx` | Login with admin/api_key/coworker tabs; coworker tab submits a tk- key | Changing login |
| `UsagePage.tsx` | Admin dashboard and shared coworker views | Changing usage panels, Models, or role-specific controls |
| `KeyOverviewPage.tsx`, `KeyAnalysisPage.tsx` | Key-viewer pages | Changing key-viewer UI |
| `StartupPage.tsx` | Startup progress page | Changing startup UI |
| `loginBackdrop.ts` | Login background rendering | Changing login visuals |
| `*.module.scss` | Page-scoped styles | Changing page styling |
