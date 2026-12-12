# CLAUDE.md

## Overview

Operational scripts for the coworker keeper installation.

## Files

| File | Contents (WHAT) | Read When (WHEN) |
| --- | --- | --- |
| `coworker_deploy_check.sh` | Live deployment gates: independence, health, read-only Main, backup readability, rollback drill with staged previous binary | Verifying a coworker deployment or rollback path |
| `build-coworker-deploy-parser.sh` | Cross-builds `coworker-deploy-parser.exe` (windows/amd64, CGO off, fixed flags) to the given path and prints its SHA-256; `release-binaries.yml` runs it for the release bundle | Changing parser source or dependencies, or the release bundle build |

## Operational

```bash
scripts/coworker_deploy_check.sh   # exits non-zero on any unproven gate
scripts/build-coworker-deploy-parser.sh <output-path>   # prints "<sha256>  <file>"; non-zero on failure
```
