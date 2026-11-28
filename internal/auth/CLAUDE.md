# CLAUDE.md

## Overview

Session issuance and validation for admin, key-viewer, and coworker roles.

## Files

| File | Contents (WHAT) | Read When (WHEN) |
| --- | --- | --- |
| `session.go` | Session create/validate, role resolution (admin/coworker/key-viewer), coworker KID/principal identity | Changing session or role logic |
| `session_oidc.go` | OIDC-backed sessions | Changing OIDC sessions |
| `login_limiter.go` | Login rate limiting | Changing login protection |
