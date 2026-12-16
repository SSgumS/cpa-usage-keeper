# CLAUDE.md

## Overview

Independent deployment units for the coworker keeper installation. Windows deployment is the supported path (scripts under `windows/`); the systemd/compose files are Linux starting points, not hardened artifacts. There is no `env.coworker.example` — the coworker env is derived from the incumbent env at install time; see `README.md` for the exact key table. The Windows amd64 release zip ships `windows/` as `coworker-deploy/` (assembled by `release-binaries.yml`).

## Files

| File | Contents (WHAT) | Read When (WHEN) |
| --- | --- | --- |
| `cpa-coworker-keeper.example.service` | systemd unit starting point; read-only enforcement is host-configured, not in the unit | Deploying under systemd |
| `docker-compose.coworker.example.yml` | Compose example with `:ro` Main SQLite mount and own volumes | Deploying under Docker Compose |
| `README.md` | Script index, env derivation table, cost states and settlement, offline login, Main outage and staging, ACL approval and ledger, Windows safety, session transport, deploy-check gates, rollout record, Windows acceptance checklist | Planning rollout or rollback |
| `windows/CoworkerKeeper.Common.ps1` | Shared pins (keeper, WinSW), Credit Manager release-tag resolver and shared pricing validator, ACL helpers and `acl-ledger.json`, operation journal read/assert, atomic replace and in-use checks, SCM probe and failure-action parser, parser resolution (explicit, bundle, installed; no digest pin) and invocation, env publish, firewall exposure evaluator and probe | Any change to scripts — all dot-source it; CI parses the `KeeperVersion`/`WinSW*` pin lines, keep their one-line form |
| `../../cmd/coworker-deploy-parser/` | Deployment-only Go helper built by CI into the zip's `coworker-deploy/` (no digest pin; local build check: `scripts/build-coworker-deploy-parser.sh`): dotenv read/derive, CPA command-line, config.yaml plugins.dir — built on godotenv/flag/yaml.v3 | Changing how env/CLI/YAML is parsed at install |
| `windows/Install-CoworkerKeeper.ps1` | Fail-closed installer: destination/free-space/exposure preflight → verify binary + render env in memory → hidden secrets → register stopped → additive ACL grants (incumbent directory Read only with `-ApproveIncumbentDirectoryRead`, ledger written) → protected `versions` → install payload (binary, WinSW from explicit/bundle/pinned download, parser, nine scripts) → publish protected `.env` → register full → gate | Installing or changing install behavior |
| `windows/Register-CoworkerKeeperService.ps1` | WinSW v3 XML (`autoRefresh=false`, no `onfailure`), SCM identity and quoted PathName proof, SCM failure actions restart/restart/none verified via `qfailure`, probe-first firewall (own rule Private only), start | Changing service registration |
| `windows/Test-CoworkerKeeperDeployment.ps1` | Non-mutating deployment gates: identity, failure actions, exposure, ledger consistency, pricing, sync | Changing verification |
| `windows/Upgrade-CoworkerKeeper.ps1` | Staged upgrade, WAL-consistent recovery point, journal before disable, auto-rollback, protected `versions`, retention of newest valid point | Changing upgrade flow |
| `windows/Rollback-CoworkerKeeper.ps1` | Binary + matching scripts + deployment parser (+ optional database set) restore, `/readyz` verified; `-RecoverInterrupted` from operation journal | Changing rollback or crash recovery flow |
| `windows/Uninstall-CoworkerKeeper.ps1` | Service/rule/file removal with purge guard; refuses on journal; ledger-based ACL revert with ambiguity report | Changing removal flow |
| `windows/Update-CreditManagerDll.ps1` | Optional plugin swap: `-RecordActivePath` declaration (`credit-manager-active-path.txt` in the app root), explicit `-CreditManagerVersion` tag for downloads, active-plugin-path derivation, timestamped `.backup` with `credit-manager.backup-ledger.txt`, ledger-trusted restore, swap-attempt and swap-record files, atomic replace | Changing the CPA plugin swap |
| `windows/Test-CreditManagerPricingGate.ps1` | Standalone pricing/effective probe (shared validator) | Changing pricing verification |
| `windows/tests/Test-CreditManagerCompatibility.ps1` | Synthetic-fixture pwsh tests: release tags, pricing validator, gate scripts; not bundled in the release zip | Changing the resolver, validator, or gates |
| `windows/tests/Test-CoworkerLifecycleSafety.ps1` | Offline lifecycle safety tests: upgrade and rollback recovery marker lanes, recovery points, CM DLL swap and restore; not bundled in the release zip | Changing upgrade, rollback, recovery, or DLL-swap flow |
| `windows/tests/Test-CoworkerInstallSafety.ps1` | Offline install safety tests: incumbent `APP_PORT` derivation and firewall exposure probe; not bundled in the release zip | Changing install preflight or the exposure probe |

## Operational

```bash
# Linux-style deployment gates: starts services and runs a live rollback drill. Disposable host only, never the main server (run from repo root)
COWORKER_DEPLOY_CHECK_DISPOSABLE_HOST=1 scripts/coworker_deploy_check.sh

# Confirm the deployment parser builds; prints its SHA-256
bash scripts/build-coworker-deploy-parser.sh /tmp/coworker-deploy-parser.exe

# Windows: syntax-parse every script (requires pwsh 7)
pwsh -NoProfile -Command '$e=$null; [System.Management.Automation.Language.Parser]::ParseFile("<script>",[ref]$null,[ref]$e) > $null; if ($e.Count) { $e | ForEach-Object Message } else { "PASS" }'
```
