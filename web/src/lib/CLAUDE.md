# CLAUDE.md

## Overview

Shared frontend client code: API access, types, and helpers.

## Files

| File | Contents (WHAT) | Read When (WHEN) |
| --- | --- | --- |
| `api.ts` | API fetch helpers; coworker login posts to `/auth/coworker-login` with a tk- key | Changing API calls or auth |
| `types.ts` | Shared types; AuthRole union covers admin, api_key_viewer, coworker | Changing shared types |
| `chartjs.ts` | Chart.js setup | Changing charts |
| `startup.ts` | Startup status polling | Changing startup flow |
| `usageNavigation.ts` | Usage page navigation helpers | Changing navigation |
