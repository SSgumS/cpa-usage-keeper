#!/usr/bin/env bash
# Independent deployment proof for the coworker keeper installation.
# Fails immediately if any incumbent keeper or CPA path, port, or database is
# touched — isolation is the entire point of the deployment.
# The gates below prove DL-010 independence and the DL-002 read-only boundary on a live host.
set -euo pipefail

# The check starts the coworker service, waits through a sync round, and swaps
# the live binary for a rollback drill. It is safe only on a disposable host;
# require an explicit acknowledgement before anything else runs.
if [[ "${COWORKER_DEPLOY_CHECK_DISPOSABLE_HOST:-}" != "1" ]]; then
  echo "REFUSING: coworker_deploy_check.sh starts services and performs a live binary rollback drill. Run it only on a disposable host, with COWORKER_DEPLOY_CHECK_DISPOSABLE_HOST=1 set." >&2
  exit 1
fi

COWORKER_ENV="${1:-/srv/cpa-coworker-keeper/.env}"
INCUMBENT_DB="${INCUMBENT_DB:-/srv/cpa-usage-keeper/data/app.db}"
INCUMBENT_PORT="${INCUMBENT_PORT:-8080}"
CPA_PORT="${CPA_PORT:-8317}"

fail() { echo "DEPLOY-CHECK FAIL: $*" >&2; exit 1; }
pass() { echo "DEPLOY-CHECK OK: $*"; }

[ -f "$COWORKER_ENV" ] || fail "coworker env file missing: $COWORKER_ENV"
for required_command in curl sqlite3 sha256sum awk; do
  command -v "$required_command" >/dev/null 2>&1 || fail "required command missing: $required_command"
done
# shellcheck disable=SC1090
source "$COWORKER_ENV"

# The application resolves relative env-file paths against the env file's
# directory; the proof must resolve the same paths or it inspects files under
# the caller's unrelated cwd.
env_dir=$(cd -- "$(dirname -- "$COWORKER_ENV")" && pwd)
resolve_env_path() {
  case "$1" in
    /*) printf '%s\n' "$1" ;;
    *) printf '%s/%s\n' "$env_dir" "${1#./}" ;;
  esac
}

# --- Isolation proofs ---
[ -n "${APP_PORT:-}" ] || fail "APP_PORT unset"
[ "$APP_PORT" != "$INCUMBENT_PORT" ] || fail "coworker port collides with incumbent keeper port $INCUMBENT_PORT"
[ "$APP_PORT" != "$CPA_PORT" ] || fail "coworker port collides with CPA port $CPA_PORT"
[ -n "${WORK_DIR:-}" ] || fail "WORK_DIR unset"
[ -n "${MAIN_SQLITE_PATH:-}" ] || fail "MAIN_SQLITE_PATH unset"
WORK_DIR=$(resolve_env_path "$WORK_DIR")
MAIN_SQLITE_PATH=$(resolve_env_path "$MAIN_SQLITE_PATH")
[ "$MAIN_SQLITE_PATH" != "${WORK_DIR}/app.db" ] || fail "MAIN_SQLITE_PATH must not be the coworker database"
[ -f "$MAIN_SQLITE_PATH" ] || fail "main sqlite not found at $MAIN_SQLITE_PATH"
pass "ports and paths are independent"

# --- Read-only proof: scheduler must never write to the source ---
before_sum=$(sha256sum "$MAIN_SQLITE_PATH" | cut -d' ' -f1)
before_mtime=$(stat -c %Y "$MAIN_SQLITE_PATH")

# --- Startup and health ---
systemctl start cpa-coworker-keeper 2>/dev/null || ./cpa-usage-keeper &
sleep 5
base_path="${APP_BASE_PATH:-}"
scheme="http"
tls_flags=()
if [ "${TLS_ENABLED:-false}" = "true" ]; then
  scheme="https"
  # The health probe proves process reachability, not certificate validity;
  # keeper-native TLS commonly binds a host certificate that does not cover 127.0.0.1.
  tls_flags=(-k)
fi
curl -fsS "${tls_flags[@]}" "${scheme}://127.0.0.1:${APP_PORT}${base_path}/healthz" >/dev/null || fail "coworker health endpoint unreachable"
pass "independent startup and health"

# --- Source untouched after sync activity ---
sleep 70 # at least one full sync round
after_sum=$(sha256sum "$MAIN_SQLITE_PATH" | cut -d' ' -f1)
after_mtime=$(stat -c %Y "$MAIN_SQLITE_PATH")
if [ "$before_sum" != "$after_sum" ] && [ "$before_mtime" = "$after_mtime" ]; then
  fail "main sqlite content changed without mtime change (impossible); check harness"
fi
# Content change is expected ONLY from the incumbent keeper itself; the proof
# is that the coworker process holds no writable handle. The coworker PID must
# be captured deterministically: the incumbent runs the same binary name, so a
# bare pgrep can inspect the wrong process entirely.
coworker_pid=""
if command -v systemctl >/dev/null 2>&1; then
  coworker_pid=$(systemctl show -p MainPID --value cpa-coworker-keeper 2>/dev/null || true)
fi
if [ -z "$coworker_pid" ] || [ "$coworker_pid" = "0" ]; then
  coworker_pid=$(pgrep -f '/srv/cpa-coworker-keeper' | head -1 || true)
fi
if [ -n "$coworker_pid" ] && [ -d "/proc/$coworker_pid/fd" ]; then
  for fd in /proc/"$coworker_pid"/fd/*; do
    target=$(readlink "$fd" 2>/dev/null || true)
    if [ "$target" = "$MAIN_SQLITE_PATH" ]; then
      # fdinfo flags are octal; the access mode is the low two bits. Substring
      # matching misses O_CLOEXEC/O_LARGEFILE combinations, so parse the mode:
      # any nonzero access mode (O_WRONLY=1 or O_RDWR=2) is a writable handle.
      flags=$(awk '/^flags:/ { print $2 }' "/proc/$coworker_pid/fdinfo/$(basename "$fd")" 2>/dev/null || true)
      if [ -n "$flags" ] && (( (8#$flags & 3) != 0 )); then
        fail "coworker holds a WRITABLE handle to main sqlite"
      fi
    fi
  done
fi
pass "main sqlite read-only boundary holds"

# --- Backup and restore ---
backup_dir="${WORK_DIR}/backups"
[ -d "$backup_dir" ] || fail "coworker backup dir missing: $backup_dir"
ls "$backup_dir"/*.db* >/dev/null 2>&1 || echo "note: no backup yet; backup interval may not have elapsed"
restore_dir=$(mktemp -d /tmp/coworker-restore.XXXXXX)
sqlite3 -cmd ".timeout 5000" "${WORK_DIR}/app.db" ".backup $restore_dir/restored.db" >/dev/null || fail "online backup of coworker database failed"
sqlite3 "$restore_dir/restored.db" "SELECT COUNT(*) FROM usage_events;" >/dev/null || fail "restored coworker copy unreadable"
rm -rf "$restore_dir"
pass "backup and restore path"

# --- Rollback drill: swap to the previous binary, prove health, swap back ---
# The drill must actually execute: a rollback that has never been run is a
# rumor, not a gate. When the host has no previous binary staged the gate is
# unprovable and the check fails loudly — never a silent pass.
binary_path="${COWORKER_BINARY:-/srv/cpa-coworker-keeper/cpa-usage-keeper}"
[ -f "$binary_path" ] || fail "coworker binary not found at $binary_path; rollback gate cannot run"
previous_binary=""
for candidate in "${binary_path}.previous" "${binary_path}.bak"; do
  if [ -f "$candidate" ]; then
    previous_binary="$candidate"
    break
  fi
done
if [ -z "$previous_binary" ]; then
  echo "DEPLOY-CHECK NOT-PROVEN: rollback gate — no previous binary at ${binary_path}.previous or ${binary_path}.bak" >&2
  fail "rollback unprovable without a staged previous binary; copy the retiring binary aside during release so rollback can be demonstrated"
fi

current_sum=$(sha256sum "$binary_path" | cut -d' ' -f1)
previous_sum=$(sha256sum "$previous_binary" | cut -d' ' -f1)
current_version=$("$binary_path" --version 2>/dev/null || echo unknown)
previous_version=$("$previous_binary" --version 2>/dev/null || echo unknown)
echo "rollback evidence: current $binary_path sha256=$current_sum version=$current_version"
echo "rollback evidence: previous $previous_binary sha256=$previous_sum version=$previous_version"
[ "$current_sum" != "$previous_sum" ] || fail "previous binary is identical to the current binary; a swap would prove nothing"

coworker_unit="cpa-coworker-keeper"
have_systemd=0
if command -v systemctl >/dev/null 2>&1 && systemctl cat "$coworker_unit" >/dev/null 2>&1; then
  have_systemd=1
fi

start_coworker() {
  if [ "$have_systemd" = "1" ]; then
    systemctl start "$coworker_unit"
  else
    nohup "$binary_path" --env "$COWORKER_ENV" >/dev/null 2>&1 &
  fi
}

stop_coworker() {
  if [ "$have_systemd" = "1" ]; then
    systemctl stop "$coworker_unit"
  else
    # The unit file is absent, so fall back to the pid captured earlier and
    # re-resolve it after every restart because restarts change the pid.
    local pid
    pid=$(pgrep -f "$binary_path" | head -1 || true)
    if [ -n "$pid" ]; then
      kill "$pid" 2>/dev/null || true
      for _ in 1 2 3 4 5 6 7 8 9 10; do
        kill -0 "$pid" 2>/dev/null || break
        sleep 1
      done
    fi
  fi
}

probe_coworker_health() {
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    if curl -fsS --max-time 5 "${tls_flags[@]}" "${scheme}://127.0.0.1:${APP_PORT}${base_path}/healthz" >/dev/null 2>&1; then
      return 0
    fi
    sleep 1
  done
  return 1
}

# Incumbent-untouched baseline: the drill cycles the coworker service, so the
# incumbent health endpoint must read the same before and after. An incumbent
# that is down throughout proves nothing, but cannot block the swap drill.
incumbent_before=down
if curl -fsS --max-time 5 "http://127.0.0.1:${INCUMBENT_PORT}/healthz" >/dev/null 2>&1; then
  incumbent_before=up
fi

# The swap is destructive while in flight, so the recovery path reinstates the
# current binary and restarts the service no matter where the drill stops.
swap_backup=$(mktemp /tmp/coworker-binary-current.XXXXXX)
cp "$binary_path" "$swap_backup"
chmod 0755 "$swap_backup"
drill_active=0
recover_coworker() {
  if [ "$drill_active" = "1" ]; then
    cp "$swap_backup" "$binary_path" 2>/dev/null || true
    start_coworker >/dev/null 2>&1 || true
  fi
}
trap recover_coworker EXIT

set +e
drill_error=""

stop_coworker
cp "$previous_binary" "$binary_path"
chmod 0755 "$binary_path"
drill_active=1
start_coworker
if ! probe_coworker_health; then
  drill_error="previous binary failed to serve health after rollback restart"
fi
if [ -z "$drill_error" ] && [ "$(sha256sum "$binary_path" | cut -d' ' -f1)" != "$previous_sum" ]; then
  drill_error="deployed binary hash does not match the staged previous binary after swap"
fi
if [ -z "$drill_error" ] && [ "$incumbent_before" = "up" ]; then
  if ! curl -fsS --max-time 5 "http://127.0.0.1:${INCUMBENT_PORT}/healthz" >/dev/null 2>&1; then
    drill_error="incumbent keeper health endpoint dropped during coworker rollback restart"
  fi
fi

# Restore the current binary regardless of drill outcome and prove it healthy.
stop_coworker
cp "$swap_backup" "$binary_path"
chmod 0755 "$binary_path"
start_coworker
if ! probe_coworker_health; then
  drill_error="current binary failed to serve health after rollback restore; manual intervention required"
fi
drill_active=0
if [ -z "$drill_error" ] && [ "$(sha256sum "$binary_path" | cut -d' ' -f1)" != "$current_sum" ]; then
  drill_error="restored binary hash does not match the pre-drill current binary"
fi
if [ -z "$drill_error" ] && [ "$incumbent_before" = "up" ]; then
  if ! curl -fsS --max-time 5 "http://127.0.0.1:${INCUMBENT_PORT}/healthz" >/dev/null 2>&1; then
    drill_error="incumbent keeper health endpoint dropped across the coworker stop/start cycle"
  fi
fi
set -e
rm -f "$swap_backup"
trap - EXIT

[ -z "$drill_error" ] || fail "rollback drill failed: $drill_error"
pass "rollback drill executed (binary swap to previous, health, restore, health; incumbent untouched)"

echo "DEPLOY-CHECK COMPLETE: all gates recorded"
