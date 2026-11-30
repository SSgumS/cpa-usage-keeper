# CLAUDE.md

## Overview

Independent deployment units for the coworker keeper installation. Windows deployment is the supported path (scripts under `windows/`); the systemd/compose files are Linux starting points, not hardened artifacts. There is no `env.coworker.example` — the coworker env is derived from the incumbent env at install time; see `README.md` for the exact key table.

## Files

| File | Contents (WHAT) | Read When (WHEN) |
| --- | --- | --- |
| `cpa-coworker-keeper.example.service` | systemd unit starting point; read-only enforcement is host-configured, not in the unit | Deploying under systemd |
| `docker-compose.coworker.example.yml` | Compose example with `:ro` Main SQLite mount and own volumes | Deploying under Docker Compose |
| `README.md` | Script index, env derivation table, ACL layout, invariants, session transport, deploy-check gates, rollout record, Windows acceptance checklist | Planning rollout or rollback |
| `windows/CoworkerKeeper.Common.ps1` | Shared pins, ACL constants, godotenv-compatible parser, firewall coverage probe | Any change to scripts — all dot-source it |
| `windows/Install-CoworkerKeeper.ps1` | Fail-closed installer: validate → verify binary + render env in memory → register stopped → harden → install payload → register full → gate | Installing or changing install behavior |
| `windows/Register-CoworkerKeeperService.ps1` | WinSW v3 XML, SCM identity proof, probe-first firewall, start | Changing service registration |
| `windows/Test-CoworkerKeeperDeployment.ps1` | Non-mutating deployment gates | Changing verification |
| `windows/Upgrade-CoworkerKeeper.ps1` | Staged upgrade, WAL-consistent recovery point, auto-rollback | Changing upgrade flow |
| `windows/Rollback-CoworkerKeeper.ps1` | Binary + database-set restore, `/readyz` verified | Changing rollback flow |
| `windows/Uninstall-CoworkerKeeper.ps1` | Service/rule/file removal with purge guard | Changing removal flow |
| `windows/Update-CreditManagerDll.ps1` | Active-plugin-path derivation, timestamped `.backup`, hash-verified swap | Changing the CPA plugin swap |
| `windows/Test-CreditManagerPricingGate.ps1` | Standalone pricing/effective contract probe | Changing pricing verification |

## Operational

```bash
# Prove Linux-style deployment gates on a live host (run from repo root)
scripts/coworker_deploy_check.sh

# Windows: syntax-parse every script (requires pwsh 7)
pwsh -NoProfile -Command '$e=$null; [System.Management.Automation.Language.Parser]::ParseFile("<script>",[ref]$null,[ref]$e) > $null; if ($e.Count) { $e | ForEach-Object Message } else { "PASS" }'
```
