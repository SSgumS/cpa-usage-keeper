# CLAUDE.md

## Overview

React application shell: routing, startup gate, and global styles.

## Files

| File | Contents (WHAT) | Read When (WHEN) |
| --- | --- | --- |
| `App.tsx` | Route tree and role-based routing including coworker paths | Adding routes or roles |
| `StartupGate.tsx` | Startup status gate before the app renders | Changing startup flow |
| `main.tsx` | Entry point | Changing bootstrap |
| `App.css`, `index.css` | Global styles | Changing styling |
| `vite-env.d.ts` | Vite type declarations | Changing env typing |

## Subdirectories

| Directory | Contents (WHAT) | Read When (WHEN) |
| --- | --- | --- |
| `features/coworker/` | Seven coworker routes, shared dashboard integration, balance and connected accounts | Changing coworker UI |
| `features/keeper-logs/` | Keeper Logs tab (coworker install admin): paging, follow, grouping | Changing the log page |
| `features/key-viewer/` | API-key viewer pages | Changing key-viewer UI |
| `lib/` | API client, types, shared helpers | Changing shared client code |
| `pages/` | Admin pages (usage, login, startup) | Changing admin UI |
| `i18n/` | Translation resources | Changing strings |
