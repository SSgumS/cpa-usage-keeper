# CLAUDE.md

## Overview

Environment-driven configuration loading and validation for both keeper modes.

## Files

| File | Contents (WHAT) | Read When (WHEN) |
| --- | --- | --- |
| `config.go` | Config struct and env parsing; coworker knobs: MAIN_SQLITE_PATH, SYNC_INTERVAL, SYNC_READ_OVERLAP (30m), SYNC_STALE_AFTER (15m), SYNC_REPAIR_LOOKBACK, PRICING_STALE_AFTER (180s), COWORKER_REVALIDATE_INTERVAL (<=60s), TLS_* | Adding or changing env vars |
| `tzdata.go` | Embedded timezone data | Changing timezone handling |

## Subdirectories

| Directory | Contents (WHAT) | Read When (WHEN) |
| --- | --- | --- |
| `test/` | Config parsing and validation tests | Verifying config behavior |
