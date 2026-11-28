# CLAUDE.md

## Overview

Configuration parsing and validation tests.

## Files

| File | Contents (WHAT) | Read When (WHEN) |
| --- | --- | --- |
| `coworker_config_test.go` | Coworker env parsing, MAIN_SQLITE_PATH requirements, revalidate interval cap | Changing coworker config |
| `config_test.go` | General config parsing | Changing config parsing |
| `validation_test.go` | Validation error cases | Changing validation |
| other `*_test.go` | Area-specific tests (auth defaults, OIDC, timezone, listen host, retention, cleanup) | Changing the matching area |
