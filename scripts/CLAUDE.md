# CLAUDE.md

## Overview

Operational scripts for the coworker keeper installation.

## Files

| File | Contents (WHAT) | Read When (WHEN) |
| --- | --- | --- |
| `coworker_deploy_check.sh` | Live deployment gates: independence, health, read-only Main, backup readability, rollback drill with staged previous binary | Verifying a coworker deployment or rollback path |

## Operational

```bash
scripts/coworker_deploy_check.sh   # exits non-zero on any unproven gate
```
