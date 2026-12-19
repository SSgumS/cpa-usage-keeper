# CLAUDE.md

## Overview

Operational scripts for the coworker keeper installation.

## Files

| File | Contents (WHAT) | Read When (WHEN) |
| --- | --- | --- |
| `coworker_deploy_check.sh` | Live deployment gates: independence, health, read-only Main, backup readability, rollback drill with staged previous binary; refuses without `COWORKER_DEPLOY_CHECK_DISPOSABLE_HOST=1` | Verifying a coworker deployment or rollback path on a disposable host |
| `build-coworker-deploy-parser.sh` | Cross-builds `coworker-deploy-parser.exe` (windows/amd64, CGO off, fixed flags) to the given path and prints its SHA-256; `release-binaries.yml` runs it for the release bundle | Changing parser source or dependencies, or the release bundle build |
| `Start-CoworkerDeployment.ps1` | Operator entry point for the Windows guided deployment, published as a separate release asset beside the ZIP and never inside it. Source modes: GitHub release download (picker or `-ReleaseTag`) or local ZIP and checksums list. Verifies one ZIP against a trusted checksums list, saves a verified GitHub pair under `ProgramData\CoworkerKeeperDeployment\releases`, stages a private admin-only copy, checks the 14-file `coworker-deploy` inventory, then dispatches the verified `Manage-CoworkerKeeper.ps1`; exit codes 0-3 from the controller, 2 on controller failure, 1 on refusal | Changing guided startup, source modes, download addresses, package trust, saved pairs, staging, or dispatch |

## Operational

```bash
COWORKER_DEPLOY_CHECK_DISPOSABLE_HOST=1 scripts/coworker_deploy_check.sh   # disposable host only; exits non-zero on any unproven gate or without the guard variable
scripts/build-coworker-deploy-parser.sh <output-path>   # prints "<sha256>  <file>"; non-zero on failure
```

```pwsh
# Windows operator: elevated PowerShell 7 in the trusted launcher folder; choose source 1 (GitHub) or 2 (local files)
pwsh -NoProfile -File .\Start-CoworkerDeployment.ps1
# Windows operator, offline reuse of a verified pair
pwsh -NoProfile -File .\Start-CoworkerDeployment.ps1 -PackagePath <zip> -ChecksumPath <checksums.txt>
```
