# CLAUDE.md

## Overview

Independent deployment units for the coworker keeper installation. Windows deployment is the supported path (scripts under `windows/`); the systemd/compose files are Linux starting points, not hardened artifacts. There is no `env.coworker.example` — the coworker env is derived from the incumbent env at install time; see `README.md` for the exact key table. The Windows amd64 release zip ships `windows/` as `coworker-deploy/` (exactly 14 files, assembled by `release-binaries.yml`). The operator entry point `scripts/Start-CoworkerDeployment.ps1` is published as a separate release asset beside the zip, outside the 14 files and never inside the zip.

## Files

| File | Contents (WHAT) | Read When (WHEN) |
| --- | --- | --- |
| `cpa-coworker-keeper.example.service` | systemd unit starting point; read-only enforcement is host-configured, not in the unit | Deploying under systemd |
| `docker-compose.coworker.example.yml` | Compose example with `:ro` Main SQLite mount and own volumes | Deploying under Docker Compose |
| `README.md` | Script index, guided entry and controller scope, deployment locations and record, plugin hold and interruption, direct-CLI distinction, tested-pair gate, env derivation table, cost states and settlement, offline login, Main outage and staging, ACL approval and ledger, Main database backup, Windows safety, session transport, deploy-check gates, rollout record, Windows acceptance checklist, bundle count and guide pointer | Planning rollout, rollback, or operator guidance |
| `windows/Manage-CoworkerKeeper.ps1` | Release-only guided controller (14th bundle file, not installed): read-only status, menu loop until Exit (rebuilt each iteration, exit code = most severe operation code 2 > 3 > 1 > 0), typed confirmations, guided install that resolves the four locations, then has the operator confirm or change each by number before the preview, checked Main database backup after `INSTALL`, plugin maintenance, scope adoption, removal, journal-directed recovery; runs only from the verified launcher | Changing the operator menu or session loop, typed confirmations, guided install and location resolution, the install backup, plugin hold/resume, or removal flow |
| `windows/CoworkerKeeper.Common.ps1` | Shared pins (keeper, WinSW), Credit Manager release-tag resolver and shared pricing validator, byte-safe web text decoding (`Read-CoworkerWebText`), CPA plugin-list request, ACL helpers and `acl-ledger.json`, operation journal read/assert, atomic replace and in-use checks, SCM probe and failure-action parser, parser resolution (explicit, bundle, installed; no digest pin) and invocation, env publish, firewall exposure evaluator (warning summary) and probe, own-rule identity and ensure/undo helpers, deployment-locations record (read/write/import at dot-source, forbidden roots), coworker location hard checks (`Assert-CoworkerAppRootValue`), non-blocking location risks (`Get-Coworker*Risks`, owner and ACL facts), physical-path overlap, deployment-locations record reading, link-aware service and listener identity | Any change to scripts — all dot-source it; CI parses the `KeeperVersion`/`WinSW*` pin lines, keep their one-line form |
| `../../cmd/coworker-deploy-parser/` | Deployment-only Go helper built by CI into the zip's `coworker-deploy/` (no digest pin; local build check: `scripts/build-coworker-deploy-parser.sh`): dotenv read/derive, CPA command-line, config.yaml plugins.dir — built on godotenv/flag/yaml.v3 | Changing how env/CLI/YAML is parsed at install |
| `windows/Install-CoworkerKeeper.ps1` | Fail-closed installer: location resolution and risk warnings, destination preflight, payload, ACL grants, service registration and gates; the sequence and rules are in `README.md` | Installing or changing install behavior |
| `windows/Register-CoworkerKeeperService.ps1` | WinSW v3 XML (`autoRefresh=false`, no `onfailure`), SCM identity and quoted PathName proof, SCM failure actions restart/restart/none verified via `qfailure` (unconfirmed only warns), own firewall rule always ensured (create or repair, Domain and Private only; foreign rules only warn), start | Changing service registration |
| `windows/Test-CoworkerKeeperDeployment.ps1` | Non-mutating deployment gates: identity, own firewall rule, ledger consistency, pricing, sync; SCM failure actions as a WARN | Changing verification |
| `windows/Upgrade-CoworkerKeeper.ps1` | Staged upgrade, WAL-consistent recovery point, journal before disable, auto-rollback, protected `versions`, retention of newest valid point | Changing upgrade flow |
| `windows/Rollback-CoworkerKeeper.ps1` | Binary + matching scripts + deployment parser (+ optional database set) restore, `/readyz` verified; `-RecoverInterrupted` from operation journal | Changing rollback or crash recovery flow |
| `windows/Uninstall-CoworkerKeeper.ps1` | Service/rule/file removal with purge guard (refuses a data folder not named `.cpa-usage-keeper-coworker`); refuses on journal; ledger-based ACL revert with ambiguity report | Changing removal flow |
| `windows/Update-CreditManagerDll.ps1` | Optional plugin swap: per-run target resolution (nothing saved; `Get-CmDerivedCreditTargets`, `Assert-CmTargetPath`, versioned-sibling warning, missing folder created by the swap when -CreateTarget is given), explicit `-CreditManagerVersion` tag for downloads, timestamped `.backup` with `credit-manager.backup-ledger.txt`, ledger-trusted restore, swap-attempt and swap-record files, atomic replace | Changing the CPA plugin swap |
| `windows/Test-CreditManagerPricingGate.ps1` | Standalone pricing/effective probe (shared validator) | Changing pricing verification |
| `windows/tests/Test-CreditManagerCompatibility.ps1` | Synthetic-fixture pwsh tests: release tags, pricing validator, gate scripts; not bundled in the release zip | Changing the resolver, validator, or gates |
| `windows/tests/Test-CoworkerLifecycleSafety.ps1` | Offline lifecycle safety tests: upgrade and rollback recovery marker lanes, recovery points and their containment, CM DLL swap and restore (target findings returned as data; a missing folder is created only with `-CreateTarget`); not bundled in the release zip | Changing upgrade, rollback, recovery, or DLL-swap flow |
| `windows/tests/Test-CoworkerInstallSafety.ps1` | Offline install safety tests: incumbent `APP_PORT` derivation, firewall exposure probe, location risks (warn-only), foreign-overwrite refusal, physical overlap, deployment-locations record reading, link stop-at, service and listener identity through links; not bundled in the release zip | Changing install preflight, location risks, or the exposure probe |
| `windows/tests/Test-CoworkerGuidedDeployment.ps1` | Offline guided-controller tests: real helpers and flow, with services, firewall, ACLs, prompts, pricing, health and the installer stub mocked; location validators (Main database folder overlap, Windows path rules), folder confirmation and change, Main database backup (timing, failure, space, retention, keeper command call); not bundled in the release zip | Changing the controller menu, prompts, guided install flow, install backup, or folder confirmation and change |
| `windows/tests/Test-CoworkerDeploymentPackage.ps1` | Offline launcher tests with fake release lister and downloader: checksum rows, archive entry safety, 13- and 14-file inventory, WinSW pin, staging ownership, source modes (GitHub or local), release tags, candidate filtering and picker, retries, saved-pair publication, reuse (refetched checksums, no ZIP download) and replacement of an invalid pair, local-mode default folder and version listing, replaceable roots from the locations record, symlink refusal; not bundled in the release zip | Changing launcher verification, source modes, release picking or bundle inventory |
| `windows/tests/Test-CoworkerMaintenance.ps1` | Offline tests for guided remove, upgrade, rollback and interrupted recovery: menu gating, prompts, trust, recovery lanes; not bundled in the release zip | Changing removal, upgrade, rollback, or recovery flow |
| `windows/tests/Test-CoworkerPlugin.ps1` | Offline plugin tests: install or update (CPA-reported, derived or prompted target), ledger restore, interrupted-attempt resolution, and the Coworker hold, start-mode and resume window; not bundled in the release zip | Changing plugin maintenance or the Coworker hold |
| `windows/tests/Invoke-CoworkerTests.ps1` | Concurrent runner for every `Test-*.ps1` suite (one pwsh per suite, `-Suite` name filter, `-ThrottleLimit`); prints per-suite time and FAIL lines, exits 1 on any failure; not bundled in the release zip | Running the suites; adding a suite (it must keep GUID-named temp folders, no fixed global names, no fixed ports) |

## Operational

```bash
# Linux-style deployment gates: starts services and runs a live rollback drill. Disposable host only, never the main server (run from repo root)
COWORKER_DEPLOY_CHECK_DISPOSABLE_HOST=1 scripts/coworker_deploy_check.sh

# Confirm the deployment parser builds; prints its SHA-256
bash scripts/build-coworker-deploy-parser.sh /tmp/coworker-deploy-parser.exe

# Windows: run every offline suite concurrently (requires pwsh 7; ~30s wall vs ~75s serial; not in the release zip). Prefer this over a serial loop and re-run one suite with -Suite while iterating
pwsh -NoProfile -File deploy/coworker/windows/tests/Invoke-CoworkerTests.ps1
pwsh -NoProfile -File deploy/coworker/windows/tests/Invoke-CoworkerTests.ps1 -Suite Plugin,Maintenance

# Windows: syntax-parse every script (requires pwsh 7)
pwsh -NoProfile -Command '$e=$null; [System.Management.Automation.Language.Parser]::ParseFile("<script>",[ref]$null,[ref]$e) > $null; if ($e.Count) { $e | ForEach-Object Message } else { "PASS" }'
```
