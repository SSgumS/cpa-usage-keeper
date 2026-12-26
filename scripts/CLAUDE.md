# CLAUDE.md

## Overview

Operational scripts for the coworker keeper installation.

## Files

| File | Contents (WHAT) | Read When (WHEN) |
| --- | --- | --- |
| `coworker_deploy_check.sh` | Live deployment gates: independence, health, read-only Main, backup readability, rollback drill with staged previous binary; refuses without `COWORKER_DEPLOY_CHECK_DISPOSABLE_HOST=1` | Verifying a coworker deployment or rollback path on a disposable host |
| `CoworkerReleasePair.ps1` | Functions only (dot-sourced): picks the version being built and its source release from the published tags, and writes the manager's one tested pair from the source ZIP; not bundled in the release ZIP | Changing how the source release or the tested pair is chosen or written |
| `release-coworker.sh` | The only way to release a coworker beta, run from WSL: preflight, `KeeperVersion` pin and tested-pair commit, Go (UTC) and PowerShell tests on Linux, PowerShell suites on the local Windows as administrator with temporary files removed, the guided upgrade rehearsal there from the newest published beta below the built version (real release ZIPs, second service identity, per-phase seconds), push, tag, release wait and asset check; one run at a time, resumes a tagged commit, needs no prompt after `--setup` | Releasing a coworker version, or changing release gates |
| `build-coworker-deploy-parser.sh` | Cross-builds `coworker-deploy-parser.exe` (windows/amd64, CGO off, fixed flags) to the given path and prints its SHA-256; `release-binaries.yml` runs it for the release bundle | Changing parser source or dependencies, or the release bundle build |
| `Start-CoworkerDeployment.ps1` | Operator entry point for the Windows guided deployment, published as a separate release asset beside the ZIP and never inside it. Source modes: GitHub release download (picker or `-ReleaseTag`) or local files (default folder = the saved-release folder, listed newest first by version; a folder or ZIP is accepted). Verifies one ZIP against a trusted checksums list, saves a verified GitHub pair under `ProgramData\CoworkerKeeperDeployment\releases`, reuses a valid saved pair on later GitHub runs (`checksums.txt` refetched every run, ZIP not downloaded, saved ZIP re-verified from a staged copy) and replaces an invalid one, trusts the saved-release `checksums.txt` without `YES` only from a restricted folder, refuses source folders named by `deployment-locations.json`, stages a private admin-only copy, checks the 14-file `coworker-deploy` inventory, then dispatches the verified `Manage-CoworkerKeeper.ps1`; exit codes 0-3 from the controller, 2 on controller failure, 1 on refusal | Changing guided startup, source modes, download addresses, package trust, saved pairs, staging, or dispatch |

## Operational

```bash
scripts/release-coworker.sh v2.2.3-coworker-betaNN   # owner-requested releases only; 30-60 min, no prompts
scripts/release-coworker.sh --test-only              # its Linux and Windows tests; commits and publishes nothing
scripts/release-coworker.sh --rehearse               # only the upgrade rehearsal, built as the next beta in a temporary copy
scripts/release-coworker.sh --setup                  # once per machine: registers the elevated test task (one administrator click)
COWORKER_DEPLOY_CHECK_DISPOSABLE_HOST=1 scripts/coworker_deploy_check.sh   # disposable host only; exits non-zero on any unproven gate or without the guard variable
scripts/build-coworker-deploy-parser.sh <output-path>   # prints "<sha256>  <file>"; non-zero on failure
```

```pwsh
# Windows operator: elevated PowerShell 7 in the trusted launcher folder; choose source 1 (GitHub) or 2 (local files)
pwsh -NoProfile -File .\Start-CoworkerDeployment.ps1
# Windows operator, offline reuse of a verified pair (-PackagePath also accepts a folder of versions)
pwsh -NoProfile -File .\Start-CoworkerDeployment.ps1 -PackagePath <zip> -ChecksumPath <checksums.txt>
```
