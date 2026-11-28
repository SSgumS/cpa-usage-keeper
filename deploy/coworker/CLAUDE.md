# CLAUDE.md

## Overview

Independent deployment units (systemd, compose, env template) for the coworker keeper installation.

## Files

| File | Contents (WHAT) | Read When (WHEN) |
| --- | --- | --- |
| `env.coworker.example` | Full coworker env template: ports, MAIN_SQLITE_PATH, sync/pricing intervals, scheme-aware sessions | Configuring a coworker installation |
| `cpa-coworker-keeper.example.service` | systemd unit with read-only Main mount and hardening | Deploying under systemd |
| `docker-compose.coworker.example.yml` | Compose example with `:ro` Main SQLite mount and own volumes | Deploying under Docker Compose |
| `README.md` | Independence invariants, session transport, deploy-check gates, rollout record | Planning rollout or rollback |

## Operational

```bash
# Prove deployment gates on a live host (run from repo root)
scripts/coworker_deploy_check.sh
```
