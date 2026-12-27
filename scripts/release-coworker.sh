#!/usr/bin/env bash
# Releases a coworker beta from WSL. Every gate must pass before the tag is pushed:
# 1. bump and commit the KeeperVersion pin and the manager's tested pair (generated from the newest
#    published source ZIP); this commit is the only one that can be tagged,
# 2. run the Go and PowerShell tests on Linux,
# 3. run the PowerShell suites on this machine's Windows as administrator (beside the Linux PowerShell
#    suites), then rehearse the guided upgrade
#    there from the newest published beta below the built version, with the real release ZIPs under a
#    second service identity, and delete every temporary file,
# 4. push coworker and the tag, then wait for the release run and check its files.
# The release run repeats the full CI and publishes only if it passes, so no separate CI run is started.
# A failed run is fixed, committed and run again with the same tag. Running it again on an already
# tagged commit goes straight to the release run.
# Nothing here asks for a click: it must work while the owner is away. Windows rights come from the
# scheduled task that --setup registers once.
# --test-only and --rehearse build the next beta in a temporary copy; the tracked pin stays.
set -euo pipefail
export GIT_TERMINAL_PROMPT=0 GH_PROMPT_DISABLED=1

usage="usage: scripts/release-coworker.sh v2.M.P-coworker-betaNN | --test-only | --rehearse | --setup
  --test-only  Linux and Windows tests and the upgrade rehearsal; nothing is committed or published
  --rehearse   only the upgrade rehearsal (real release ZIPs, second service identity, one elevated run)
  --setup      register the elevated test task once (one administrator click)"
pin_file=deploy/coworker/windows/CoworkerKeeper.Common.ps1
suites=deploy/coworker/windows/tests/Invoke-CoworkerTests.ps1
task=CpaCoworkerTests
manager_file=deploy/coworker/windows/Manage-CoworkerKeeper.ps1
# A rehearsal slower than this is warned about.
rehearsal_target_seconds=480
rehearsal_repo=https://github.com/SSgumS/cpa-usage-keeper
rehearsal_cache=$HOME/.cache/cpa-coworker-rehearsal
mingw=$HOME/.cache/cpa-mingw

die() { printf 'release: %s\n' "$*" >&2; exit 1; }
step() { printf '\n== %s\n' "$*"; }

tag=''
test_only=0
rehearse_only=0
case "${1:-}" in
  --test-only) test_only=1 ;;
  --rehearse) test_only=1 rehearse_only=1 ;;
  --setup) tag=--setup ;;
  '') die "$usage" ;;
  *) tag=$1 ;;
esac
[[ $# -eq 1 ]] || die "$usage"

# With fragmented memory WSL cannot open the sockets that start a Windows program ("accept4 failed 110").
# Windows creates the process only after they are all open, so nothing ran and repeating is safe.
# Returns the program's exit code, or 75 when it never started: schtasks.exe itself answers with 1.
win_run() {
  local program=$1 out err attempt code
  shift
  err=$(mktemp) || return 75
  for attempt in $(seq 10); do
    code=0
    out=$(cd /mnt/c && "$program" "$@" 2>"$err") || code=$?
    (( code != 0 )) && grep -qF 'accept4 failed 110' "$err" || break
    code=75
    # Cleanup calls this after Ctrl-C may have closed the log pipe.
    printf 'release: WSL could not start %s (try %s of 10)\n' "$program" "$attempt" >&2 || true
    (( attempt == 10 )) || sleep $((attempt * 2))
  done
  cat "$err" >&2 || true
  rm -f "$err"
  [[ -z $out ]] || printf '%s\n' "$out" | tr -d '\r'
  return "$code"
}
win_powershell() { win_run pwsh.exe -NoProfile "$@"; }
# missing means schtasks.exe answered with an error; unknown means it gave no answer.
# 126 and 127 come from the shell when it cannot execute the program.
task_state() {
  local out code=0
  out=$(win_run schtasks.exe /query /tn "$task" /fo csv /nh) || code=$?
  if (( code == 75 || code == 126 || code == 127 )); then echo unknown
  elif (( code != 0 )); then echo missing
  elif [[ $out == *'"Running"'* ]]; then echo running
  else echo idle
  fi
}

# One administrator click, once. The task then runs the suites elevated without asking.
# Any program running as this user can start it, so it is a standing way to gain administrator rights.
if [[ $tag == --setup ]]; then
  setup=$(mktemp "$(wslpath -u "$(win_powershell -Command '[IO.Path]::GetTempPath()')")/cpa-setup-XXXX.ps1")
  trap 'rm -f "$setup"' EXIT
  cat >"$setup" <<PS1
\$ErrorActionPreference = 'Stop'
\$runner = Join-Path \$env:LOCALAPPDATA 'cpa-coworker-tests\\run.ps1'
\$action = New-ScheduledTaskAction -Execute (Get-Process -Id \$PID).Path -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \`"\$runner\`""
\$principal = New-ScheduledTaskPrincipal -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Highest
\$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 20) -MultipleInstances IgnoreNew
Register-ScheduledTask -TaskName '$task' -Action \$action -Principal \$principal -Settings \$settings -Force | Out-Null
PS1
  quote="'"
  setup_win=$(wslpath -w "$setup")
  setup_win=${setup_win//$quote/$quote$quote}
  win_powershell -Command "Start-Process -FilePath (Get-Process -Id \$PID).Path -Verb RunAs -Wait -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-File','\"$setup_win\"'" ||
    die 'the setup did not start (was the administrator prompt declined?)'
  case $(task_state) in
    idle | running) ;;
    *) die "the $task task was not registered" ;;
  esac
  echo "Registered the $task scheduled task. Releases need no further approval."
  exit 0
fi

(( test_only )) || [[ $tag =~ ^v2\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)-coworker-beta(0[1-9]|[1-9][0-9])$ ]] || die "$usage"

cd "$(git -C "$(dirname "$(readlink -f "$0")")" rev-parse --show-toplevel)"

# One run at a time: they share the Windows work folder and the tag.
exec 9>"/tmp/cpa-release-$(id -u).lock"
flock -n 9 || die 'another release or test run is active; wait for it to finish'

# GitHub reads fail now and then with a server error; a release is never judged on one of those.
gh_read() {
  local out attempt
  for attempt in 1 2 3 4 5; do
    if out=$(timeout 60 gh "$@"); then
      printf '%s\n' "$out"
      return 0
    fi
    (( attempt == 5 )) || sleep $((attempt * 5))
  done
  return 1
}
published_tags() { gh_read release list -R "$slug" --exclude-drafts --limit 200 --json tagName --jq '.[].tagName'; }
release_runs() {
  gh_read run list -R "$slug" --workflow release.yml --branch "$tag" --limit 20 \
    --json databaseId,headSha,status,conclusion --jq '.[] | "\(.databaseId) \(.headSha) \(.status) \(.conclusion)"'
}
pinned_version() { sed -n "s/^\$script:KeeperVersion = '\([^']*\)'.*/\1/p" "$pin_file"; }
# A run still going for another commit could publish while the tag moves under it.
refuse_older_run() {
  local other
  other=$(awk -v sha="$2" 'NF && $2 != sha && $3 != "completed" { print $1; exit }' <<<"$1")
  [[ -z $other ]] || die "release run $other for an older $tag is still going; wait for it or cancel it"
}

# A published release and its checksum list, checked. A release published again keeps its name, so the
# checksum list is read every run; the kept ZIP is used only while it matches.
fetch_release() {
  local tag_name=$1 out=$2 zip="cpa-usage-keeper_${1}_windows_amd64.zip" dir=$rehearsal_cache/$1
  local url=$rehearsal_repo/releases/download/$1
  mkdir -p "$dir" "$out"
  curl -fsSL --retry 5 -o "$dir/checksums.txt.part" "$url/checksums.txt" ||
    die "could not download checksums.txt of $tag_name"
  mv "$dir/checksums.txt.part" "$dir/checksums.txt"
  if ! (cd "$dir" && grep -F "  $zip" checksums.txt | sha256sum -c --status -) 2>/dev/null; then
    curl -fsSL --retry 5 -o "$dir/$zip.part" "$url/$zip" || die "could not download $zip of $tag_name"
    mv "$dir/$zip.part" "$dir/$zip"
    (cd "$dir" && grep -F "  $zip" checksums.txt | sha256sum -c --quiet -) ||
      die "$dir/$zip does not match its published checksum"
  fi
  cp "$dir/$zip" "$dir/checksums.txt" "$out/"
}

# Writes the version being built into a Common script and the tested pair into a manager script; the
# pair's hashes come from the checksum-verified source ZIP in the given folder.
set_version() {
  local common=$1 manager=$2 source_dir=$3
  [[ $(grep -c "^\$script:KeeperVersion = '" "$common") -eq 1 ]] || die "expected exactly one KeeperVersion pin in $common"
  sed -i "s/^\(\$script:KeeperVersion = '\)[^']*'/\1$build_tag'/" "$common"
  [[ $(sed -n "s/^\$script:KeeperVersion = '\([^']*\)'.*/\1/p" "$common") == "$build_tag" ]] || die 'the KeeperVersion pin was not updated'
  PAIR_MANAGER=$(realpath "$manager") PAIR_ZIP=$source_dir/cpa-usage-keeper_${source_tag}_windows_amd64.zip \
    PAIR_SOURCE=$source_tag PAIR_TARGET=$build_tag pwsh -NoProfile -Command '
    $ErrorActionPreference = "Stop"
    . ./scripts/CoworkerReleasePair.ps1
    Set-CoworkerTestedReleasePair -ManagerPath $env:PAIR_MANAGER -SourceZip $env:PAIR_ZIP -SourceTag $env:PAIR_SOURCE -TargetTag $env:PAIR_TARGET' ||
    die "could not write the tested pair from $source_tag"
}

# resume: 0 = full release, 1 = tag already on HEAD, 2 = already published from HEAD.
resume=0
step 'Preflight'
command -v gh >/dev/null || die 'gh is not on PATH'
slug=$(git remote get-url origin | sed -E 's#^(git@github\.com:|https://github\.com/)##; s#\.git$##')
if (( ! test_only )); then
  [[ $(git branch --show-current) == coworker ]] || die 'check out the coworker branch first'
  [[ -z $(git status --porcelain) ]] || die 'commit or remove the uncommitted changes first'
  git fetch -q origin coworker
  git merge-base --is-ancestor origin/coworker HEAD || die 'coworker is behind origin/coworker; pull first'
  remote_tag=$(git ls-remote origin "refs/tags/$tag" | cut -f1)
  # The tag is pushed only after every gate, so a tag on this commit means they already passed.
  if [[ $remote_tag == "$(git rev-parse HEAD)" && $(pinned_version) == "$tag" ]]; then resume=1; fi
  runs=$(release_runs) || die "could not list the release runs of $tag"
  refuse_older_run "$runs" "$(git rev-parse HEAD)"
  published=$(published_tags) || die 'could not list the published releases'
  if ! grep -qxF "$tag" <<<"$published"; then
    newest=$(printf '%s\n%s\n' "$published" "$tag" | grep -e '-coworker-beta' | sort -V | tail -n 1)
    [[ $newest == "$tag" ]] || die "$tag is older than the published $newest"
  elif (( resume )); then
    resume=2
  else
    die "$tag is already published; use the next beta number"
  fi
fi

if (( ! resume )); then
  for tool in go pwsh pwsh.exe schtasks.exe wslpath curl python3 npm unzip; do
    command -v "$tool" >/dev/null || die "$tool is not on PATH"
  done
  case $(task_state) in
    missing) die "the $task scheduled task is missing; run: scripts/release-coworker.sh --setup (one administrator click)" ;;
    unknown) die 'WSL cannot start Windows programs right now; run again later' ;;
  esac

  # The version being built and the source release of its upgrade.
  published=$(published_tags) || die 'could not list the published releases'
  selection=$(PUBLISHED=$published BUILD_TAG=$tag pwsh -NoProfile -Command '
    $ErrorActionPreference = "Stop"
    . ./scripts/CoworkerReleasePair.ps1
    $selected = Get-CoworkerReleaseSelection -PublishedTags ($env:PUBLISHED -split "\n") -Tag $env:BUILD_TAG
    "$($selected.Source) $($selected.Target)"') || die 'could not pick the source release'
  read -r source_tag build_tag <<<"$selection"

  if (( ! test_only )); then
    step "Pin KeeperVersion to $tag, upgrading from $source_tag"
    payload_source=$(mktemp -d)
    # The pin and the pair are committed together or not changed at all, so the same command can run
    # again. The preflight saw both files unchanged.
    trap 'rm -rf "$payload_source"; git checkout -q HEAD -- "$pin_file" "$manager_file"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    fetch_release "$source_tag" "$payload_source"
    set_version "$pin_file" "$manager_file" "$payload_source"
    if ! git diff --quiet -- "$pin_file" "$manager_file"; then
      git commit -q -m "fix(deploy): bump coworker KeeperVersion pin to ${tag##*-}" "$pin_file" "$manager_file"
    fi
    rm -rf "$payload_source"
    trap - EXIT INT TERM
  fi
fi
sha=$(git rev-parse HEAD)

# Another session may commit while the tests run; that commit would be untested.
assert_unchanged() {
  [[ $(git branch --show-current) == coworker && $(git rev-parse HEAD) == "$sha" && -z $(git status --porcelain) ]] ||
    die "the checkout changed during the release; only ${sha:0:8} was being tested, so run again"
}

# An elevated run outlives an interrupted launcher, so wait for it before deleting its folder.
remove_windows_files() {
  [[ -d $work ]] || return 0
  if [[ -e $work/started && ! -e $work/done ]]; then
    printf 'release: waiting for the elevated Windows run to finish\n' >&2 || true
    sleep 15
    # A deadline, as one unanswered query takes minutes; it is past the task's 20 minute limit.
    local deadline=$((SECONDS + 1250)) state
    while (( SECONDS < deadline )); do
      [[ -e $work/done ]] && break
      state=$(task_state)
      [[ $state == running || $state == unknown ]] || break
      sleep 10
    done
  fi
  rm -rf "$work" 2>/dev/null || true
  [[ ! -e $work ]] || printf 'release: temporary files are left on Windows: %s\n' "$work" >&2 || true
}

# The Linux suites run beside the Windows suites, in their own process group so that one signal reaches
# every suite process. Their output is kept in a file and printed whole.
linux_pid='' linux_log='' linux_tmp=''
# The suites get a temp folder of their own: a signalled suite does not remove its own temp files.
start_linux_suites() {
  linux_tmp=$(mktemp -d)
  # Without the lock descriptor, so a stray process cannot block the next run.
  TMPDIR=$linux_tmp setsid pwsh -NoProfile -File "$suites" >"$linux_log" 2>&1 9>&- &
  linux_pid=$!
}
# Ends whatever is left of the Linux suites and prints their output. Does nothing when none were started.
stop_linux_suites() {
  # Ctrl-C also ends a reader such as tee; this and the cleanup after it must outlive the closed pipe.
  trap '' PIPE
  [[ -n $linux_pid ]] || { rm -rf "$linux_tmp"; return 0; }
  if kill -TERM -- "-$linux_pid" 2>/dev/null; then
    for _ in $(seq 50); do
      kill -0 -- "-$linux_pid" 2>/dev/null || break
      sleep 0.1
    done
    kill -KILL -- "-$linux_pid" 2>/dev/null || true
  fi
  wait "$linux_pid" 2>/dev/null || true
  linux_pid=''
  rm -rf "$linux_tmp" || true
  step 'Linux: PowerShell suites, output' || true
  cat "$linux_log" || true
  rm -f "$linux_log"
}

# Ubuntu's cross compiler for the cgo keeper, unpacked without root.
ensure_mingw() {
  local root=$mingw/root
  if [[ ! -x $root/usr/bin/x86_64-w64-mingw32-gcc-posix ]]; then
    mkdir -p "$mingw/debs" "$root"
    (cd "$mingw/debs" && apt-get download gcc-mingw-w64-x86-64-posix gcc-mingw-w64-x86-64-posix-runtime \
      gcc-mingw-w64-base binutils-mingw-w64-x86-64 mingw-w64-common mingw-w64-x86-64-dev) ||
      die 'could not download the Windows cross compiler packages'
    local deb
    for deb in "$mingw"/debs/*.deb; do dpkg -x "$deb" "$root"; done
  fi
  mingw_cc=$root/usr/bin/x86_64-w64-mingw32-gcc-posix
  "$mingw_cc" --version >/dev/null || die 'the Windows cross compiler does not run'
}

# The target release as the release job would pack it, built from the working tree.
build_target() {
  local version=$1 out=$2 base_zip=$3 build=$4 scripts=$5
  local name="cpa-usage-keeper_${version}_windows_amd64"
  step "Linux: cross-build $version"
  ensure_mingw
  [[ -d web/node_modules ]] || npm --prefix web ci
  npm --prefix web run build
  # The build empties web/dist, which holds a tracked placeholder.
  : >web/dist/.gitkeep
  CGO_ENABLED=1 GOOS=windows GOARCH=amd64 CC=$mingw_cc \
    go build -trimpath -ldflags="-s -w -X cpa-usage-keeper/internal/version.Version=${version}" -o "$build/cpa-usage-keeper.exe" ./cmd/server/main.go
  bash scripts/build-coworker-deploy-parser.sh "$build/coworker-deploy-parser.exe" >/dev/null
  mkdir -p "$out"
  python3 - "$base_zip" "$out/$name.zip" "$name" "$build" "$scripts" <<'PY'
import glob, hashlib, os, sys, zipfile

base_path, out_path, name, build, scripts = sys.argv[1:]
deploy = scripts + '/'


def read(path):
    with open(path, 'rb') as handle:
        return handle.read()


def crlf(data):
    return data.replace(b'\r\n', b'\n').replace(b'\n', b'\r\n')


files = {'cpa-usage-keeper.exe': read(build + '/cpa-usage-keeper.exe')}
for path in ['.env.example', 'README.md', 'README.zh.md', 'LICENSE'] + sorted(glob.glob('docs/*.md')):
    files[path] = crlf(read(path))
for path in sorted(glob.glob(deploy + '*.ps1')):
    files['coworker-deploy/' + os.path.basename(path)] = crlf(read(path))
files['coworker-deploy/README.md'] = crlf(read('deploy/coworker/README.md'))
files['coworker-deploy/coworker-deploy-parser.exe'] = read(build + '/coworker-deploy-parser.exe')

# WinSW and its license are release downloads: take them from a published ZIP and hold them to their pins.
pins = {}
for line in read(deploy + 'CoworkerKeeper.Common.ps1').decode('utf-8-sig').splitlines():
    if line.startswith("$script:WinSWSha256 = '"):
        pins['WinSW-x64.exe'] = line.split("'")[1]
for line in read('.github/workflows/release-binaries.yml').decode().splitlines():
    if line.strip().startswith('WINSW_LICENSE_SHA256:'):
        pins['WinSW-LICENSE.txt'] = line.split(':')[1].strip()
with zipfile.ZipFile(base_path) as base:
    names = {entry.filename.replace('\\', '/').split('/', 1)[1]: entry for entry in base.infolist()}
    for leaf in ('WinSW-x64.exe', 'WinSW-LICENSE.txt'):
        data = base.read(names['coworker-deploy/' + leaf])
        if hashlib.sha256(data).hexdigest() != pins.get(leaf):
            sys.exit(leaf + ' does not match its pin')
        files['coworker-deploy/' + leaf] = data
    expected = {path for path in names if path and not path.endswith('/')}
if set(files) != expected:
    sys.exit('the built layout differs from the published one: %s' % sorted(set(files) ^ expected))

with zipfile.ZipFile(out_path, 'w', zipfile.ZIP_DEFLATED) as out:
    out.writestr(name + '/data/', b'')
    for path, data in files.items():
        out.writestr(name + '/' + path, data)
PY
  (cd "$out" && sha256sum "$name.zip" >checksums.txt)
}

# A small Main database with the current schema and synthetic rows, and a copy without quota_cycles.
build_main_database() {
  local out=$1 build=$2 port pid ready=0
  step 'Linux: synthetic Main database'
  CGO_ENABLED=1 go build -o "$build/keeper-linux" ./cmd/server/main.go
  port=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
  mkdir -p "$build/main"
  printf '%s\n' "APP_HOST=127.0.0.1" "APP_PORT=$port" "WORK_DIR=$build/main" 'AUTH_ENABLED=false' \
    'CPA_BASE_URL=http://127.0.0.1:9' 'CPA_MANAGEMENT_KEY=synthetic' >"$build/main.env"
  env -i PATH="$PATH" HOME="$build" TZ=UTC "$build/keeper-linux" --env "$build/main.env" >"$build/main.log" 2>&1 &
  pid=$!
  for _ in $(seq 120); do
    if curl -fs -m 2 "http://127.0.0.1:$port/readyz" >/dev/null; then ready=1; break; fi
    sleep 0.5
  done
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  (( ready )) || die "the Linux keeper did not get ready; log: $build/main.log"
  python3 - "$build/main/app.db" "$out/main.db" "$out/main-noquota.db" <<'PY'
import datetime, shutil, sqlite3, sys

source, main, noquota = sys.argv[1:]
now = datetime.datetime.now(datetime.timezone.utc)
tables = ['usage_events', 'usage_identities', 'cpa_api_keys', 'quota_cycles', 'error_events']
db = sqlite3.connect(source)


def value(table, column, kind, index):
    kind = kind.upper()
    stamp = (now - datetime.timedelta(minutes=index + 5)).strftime('%Y-%m-%d %H:%M:%S+00:00')
    if column in ('id', 'source_event_id'):
        return index + 1
    if column == 'reset_at_source':
        return 'absolute'
    if column == 'deleted_at':
        return None
    if column in ('reset_at', 'window_end', 'auth_quota_next_recover_at'):
        return (now + datetime.timedelta(hours=index + 1)).strftime('%Y-%m-%d %H:%M:%S+00:00')
    if 'DATE' in kind or 'TIME' in kind or column.endswith('_at') or column == 'timestamp':
        return stamp
    if 'BOOL' in kind or 'NUMERIC' in kind or column.startswith('is_') or column in ('disabled', 'failed', 'dirty'):
        return 0
    if column == 'auth_type':
        return 1
    if column == 'window_seconds':
        return 18000
    if column in ('status_code',):
        return 429
    if 'INT' in kind:
        return 1 + index % 7
    if 'REAL' in kind or 'FLOA' in kind or 'DOUB' in kind:
        return 1.0
    return '%s-%s-%d' % (table, column, index % 40 if column in ('model', 'auth_index') and table == 'usage_events' else index)


for table in tables:
    columns = db.execute('SELECT name, type FROM pragma_table_info(?)', (table,)).fetchall()
    if not columns:
        sys.exit('the schema has no table ' + table)
    count = 300 if table == 'usage_events' else 40
    marks = ','.join('?' * len(columns))
    names = ','.join('"%s"' % name for name, _ in columns)
    db.executemany('INSERT INTO %s (%s) VALUES (%s)' % (table, names, marks),
                   [[value(table, name, kind, index) for name, kind in columns] for index in range(count)])
db.commit()
# No Main Keeper writes in the rehearsal, and a WAL file set could not be opened read-only.
db.execute('PRAGMA wal_checkpoint(TRUNCATE)')
db.execute('PRAGMA journal_mode=DELETE')
db.close()
shutil.copyfile(source, main)
shutil.copyfile(source, noquota)
copy = sqlite3.connect(noquota)
copy.execute('DROP TABLE quota_cycles')
copy.commit()
copy.close()
PY
}

rehearsal_prepare() {
  local out=$1 build
  step "Linux: published source release $source_tag"
  fetch_release "$source_tag" "$out/source"
  # The deployment scripts of the target are copies that carry the version being built.
  build=$(mktemp -d)
  mkdir "$build/scripts"
  cp deploy/coworker/windows/*.ps1 "$build/scripts/"
  set_version "$build/scripts/${pin_file##*/}" "$build/scripts/${manager_file##*/}" "$out/source"
  build_target "$build_tag" "$out/target" "$out/source/cpa-usage-keeper_${source_tag}_windows_amd64.zip" "$build" "$build/scripts"
  build_main_database "$out" "$build"
  rm -rf "$build"
}

# Event counts of the coworker database copies must all equal the synthetic Main database's.
check_event_counts() {
  python3 - "$1" "$2" "$3" <<'PY'
import glob, os, sqlite3, sys

main, out, source = sys.argv[1:]


def count(path):
    db = sqlite3.connect(path)
    total = db.execute('SELECT COUNT(*) FROM usage_events').fetchone()[0]
    if db.execute("SELECT 1 FROM sqlite_master WHERE name = 'usage_events_archive'").fetchone():
        total += db.execute('SELECT COUNT(*) FROM usage_events_archive').fetchone()[0]
    db.close()
    return total


expected = count(main)
names = [source + '-installed', source + '-upgraded', 'recovered-interruption', 'undone', 'recovered-refresh']
bad = []
for name in names:
    path = os.path.join(out, name + '.db')
    found = count(path) if os.path.exists(path) else 'no copy'
    if found != expected:
        bad.append('%s: %s' % (name, found))
if expected == 0 or bad:
    print('FAIL event counts differ from %d: %s' % (expected, ', '.join(bad)))
    sys.exit(1)
print('PASS event count %d kept in every scenario from %s' % (expected, source))
PY
}

windows_folder() {
  local appdata
  appdata=$(win_powershell -Command '[Environment]::GetFolderPath("LocalApplicationData")') || appdata=''
  [[ -n $appdata ]] || die 'could not find the Windows local application data folder'
  work="$(wslpath -u "$appdata")/cpa-coworker-tests"
  case $(task_state) in
    idle) ;;
    running) die 'the Windows test task is still running; wait for it' ;;
    missing) die "the $task scheduled task is missing; run: scripts/release-coworker.sh --setup (one administrator click)" ;;
    *) die 'WSL cannot start Windows programs right now; run again later' ;;
  esac

  trap 'stop_linux_suites; remove_windows_files' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM

  mkdir -p "$work"
  rm -rf "$work/src" "$work/payload" "$work/out" "$work/started" "$work/running" "$work/done" "$work/exit.txt" \
    "$work/suites.log" "$work/suites.err" "$work/cleanup.log"
  mkdir "$work/src"
  local file
  git ls-files -z -co --exclude-standard -- cmd scripts deploy .github |
    while IFS= read -r -d '' file; do
      if [[ -e $file ]]; then printf '%s\0' "$file"; fi
    done | tar -c --null -T - | tar -x -C "$work/src"
}

# Runs $work/run.ps1 through the elevated task and collects its result and log.
# Arguments: label, minutes to wait (longer than the limit inside run.ps1).
run_windows() {
  local label=$1 minutes=$2 result code=0
  : >"$work/started"
  win_run schtasks.exe /run /tn "$task" >/dev/null || code=$?
  if (( code == 75 )); then
    # Nothing to wait for.
    rm -f "$work/started"
    die 'WSL cannot start Windows programs right now; run again later'
  fi
  (( code == 0 )) || die "could not start the $task task"
  for _ in $(seq $((minutes * 6))); do
    [[ -e $work/done ]] && break
    sleep 10
  done
  [[ -e $work/done ]] || die "the Windows run did not finish within $minutes minutes (is the Windows user signed in?)"

  log_dir=$(mktemp -d)
  cat "$work/suites.log" "$work/suites.err" "$work/cleanup.log" 2>/dev/null | tr -d '\r' >"$log_dir/windows-$label.log" || true
  result=$(cat "$work/exit.txt" 2>/dev/null | tr -d '\r\n' || true)
  if [[ -d $work/out ]]; then cp -r "$work/out" "$log_dir/out" || true; fi
  if [[ $label == rehearsal && $result == 0 ]]; then
    check_event_counts "$work/payload/main.db" "$log_dir/out" "${source_tag##*-}" || result=1
  fi
  grep -E '^(PASS|WARN|FAIL|TIME)|^[[:space:]]+FAIL' "$log_dir/windows-$label.log" || true
  [[ ! -e $work/t && ! -e $work/src ]] ||
    die "the elevated $label run (exit ${result:-unknown}) left temporary files in $work; logs: $log_dir"
  remove_windows_files
  [[ ! -e $work ]] || die "temporary files are left on Windows: $work; logs: $log_dir"
  # The Windows files are gone, but the Linux suites may still be running.
  trap stop_linux_suites EXIT
  [[ $result == 0 ]] || die "Windows $label failed (exit ${result:-unknown}); logs: $log_dir"
  rm -rf "$log_dir"
}

windows_suites() {
  step 'Windows: PowerShell suites (elevated scheduled task)'
  windows_folder

  # The suites create folders that only Administrators can delete, so the elevated run cleans up itself.
  # Its own 10 minute limit is shorter than the wait below, so cleanup still happens when a suite hangs.
  # A rehearsal cut off by a reboot or sign-out leaves its service running from t, so that is cleared first.
  cat >"$work/run.ps1" <<'PS1'
Set-Content -LiteralPath (Join-Path $PSScriptRoot 'running') -Value 1
$temp = Join-Path $PSScriptRoot 't'
try {
    $rehearsal = Join-Path $PSScriptRoot 'src\deploy\coworker\windows\tests\Rehearse-CoworkerUpgrade.ps1'
    $cleanup = Start-Process -FilePath (Get-Process -Id $PID).Path -PassThru -NoNewWindow `
        -ArgumentList '-NoProfile', '-File', "`"$rehearsal`"", '-CleanupOnly' `
        -RedirectStandardOutput (Join-Path $PSScriptRoot 'cleanup.log') `
        -RedirectStandardError (Join-Path $PSScriptRoot 'cleanup.err')
    $null = $cleanup.Handle
    if (-not $cleanup.WaitForExit(180000)) { $cleanup.Kill($true); $cleanup.WaitForExit() }
    if ($cleanup.ExitCode -ne 0) {
        Set-Content -LiteralPath (Join-Path $PSScriptRoot 'exit.txt') -Value 125
        return
    }
    if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Recurse -Force }
    New-Item -ItemType Directory -Path $temp | Out-Null
    $env:TEMP = $env:TMP = $temp
    $runner = Join-Path $PSScriptRoot 'src\deploy\coworker\windows\tests\Invoke-CoworkerTests.ps1'
    $tests = Start-Process -FilePath (Get-Process -Id $PID).Path -PassThru -NoNewWindow `
        -ArgumentList '-NoProfile', '-File', "`"$runner`"" `
        -RedirectStandardOutput (Join-Path $PSScriptRoot 'suites.log') `
        -RedirectStandardError (Join-Path $PSScriptRoot 'suites.err')
    $null = $tests.Handle
    $code = 124
    if ($tests.WaitForExit(600000)) { $code = $tests.ExitCode } else { $tests.Kill($true); $tests.WaitForExit() }
    Set-Content -LiteralPath (Join-Path $PSScriptRoot 'exit.txt') -Value $code
}
finally {
    Remove-Item -LiteralPath $temp, (Join-Path $PSScriptRoot 'src') -Recurse -Force -ErrorAction SilentlyContinue
    Set-Content -LiteralPath (Join-Path $PSScriptRoot 'done') -Value 1
}
PS1

  run_windows suites 17
}

# The rehearsal is one elevated run.
rehearse() {
  local payload=$1
  step "Windows: upgrade rehearsal from $source_tag (elevated scheduled task)"
  windows_folder
  cp -r "$payload" "$work/payload"

  # 15 minutes for the rehearsal and 3 for the cleanup, inside the task's 20 minute limit. The cleanup-only
  # call always runs, so a hung or failed rehearsal does not leave its service behind.
  cat >"$work/run.ps1" <<'PS1'
Set-Content -LiteralPath (Join-Path $PSScriptRoot 'running') -Value 1
$temp = Join-Path $PSScriptRoot 't'
$script = Join-Path $PSScriptRoot 'src\deploy\coworker\windows\tests\Rehearse-CoworkerUpgrade.ps1'
$code = 124
function Start-Rehearsal {
    param([string[]] $Arguments, [string] $Log, [int] $Milliseconds)
    $process = Start-Process -FilePath (Get-Process -Id $PID).Path -PassThru -NoNewWindow `
        -ArgumentList (@('-NoProfile', '-File', "`"$script`"") + $Arguments) `
        -RedirectStandardOutput (Join-Path $PSScriptRoot "$Log.log") -RedirectStandardError (Join-Path $PSScriptRoot "$Log.err")
    $null = $process.Handle
    if ($process.WaitForExit($Milliseconds)) { return $process.ExitCode }
    $process.Kill($true)
    $process.WaitForExit()
    return 124
}
try {
    # A rehearsal cut off earlier may still hold files in t; the rehearsal clears it before it starts.
    if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue }
    New-Item -ItemType Directory -Path $temp -Force | Out-Null
    $env:TEMP = $env:TMP = $temp
    $code = Start-Rehearsal -Log 'suites' -Milliseconds 900000 -Arguments @(
        '-Payload', "`"$(Join-Path $PSScriptRoot 'payload')`"", '-Out', "`"$(Join-Path $PSScriptRoot 'out')`"")
}
finally {
    $cleanup = Start-Rehearsal -Log 'cleanup' -Milliseconds 180000 -Arguments @('-CleanupOnly')
    if ($cleanup -ne 0) { $code = 125 }
    else { Remove-Item -LiteralPath $temp, (Join-Path $PSScriptRoot 'src') -Recurse -Force -ErrorAction SilentlyContinue }
    Set-Content -LiteralPath (Join-Path $PSScriptRoot 'exit.txt') -Value $code
    Set-Content -LiteralPath (Join-Path $PSScriptRoot 'done') -Value 1
}
PS1

  run_windows rehearsal 21
}

windows_rehearsal() {
  local payload started=$SECONDS prepared total
  payload=$(mktemp -d)
  rehearsal_prepare "$payload"
  prepared=$((SECONDS - started))
  rehearse "$payload"
  rm -rf "$payload"
  total=$((SECONDS - started))
  printf 'TIME Linux preparation %ss\nTIME Windows run %ss\nTIME rehearsal total %ss\n' "$prepared" "$((total - prepared))" "$total"
  (( total <= rehearsal_target_seconds )) ||
    printf 'WARN the rehearsal took %ss, more than %ss\n' "$total" "$rehearsal_target_seconds"
}

local_tests() {
  step 'Linux: Go tests'
  # CI runs in UTC; some date tests fail in other time zones.
  TZ=UTC go test ./cmd/... ./internal/...

  step 'Linux: PowerShell suites (in the background; output follows the Windows suites)'
  linux_log=$(mktemp)
  trap stop_linux_suites EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
  start_linux_suites

  windows_suites
  local linux_code=0
  wait "$linux_pid" || linux_code=$?
  stop_linux_suites
  trap - EXIT HUP INT TERM PIPE
  (( linux_code == 0 )) || die "the Linux PowerShell suites failed (exit $linux_code)"

  windows_rehearsal
  # An interrupt during push, tag and the release wait ends the script at once again.
  trap - INT TERM
}

if (( rehearse_only )); then
  windows_rehearsal
  step 'The rehearsal passed; nothing was committed, pushed or tagged'
  exit 0
fi

if (( ! resume )); then local_tests; fi

if (( test_only )); then
  step 'All local tests passed; nothing was committed, pushed or tagged'
  exit 0
fi

run=''
if (( resume == 0 )); then
  step 'Push coworker'
  assert_unchanged
  git push -q origin "$sha:refs/heads/coworker"

  step "Tag $tag on ${sha:0:8}"
  assert_unchanged
  # An unpublished tag from a failed run moves to the fixed commit; a published one never does.
  runs=$(release_runs) || die "could not list the release runs of $tag"
  refuse_older_run "$runs" "$sha"
  remote_tag=$(git ls-remote origin "refs/tags/$tag" | cut -f1)
  # Read last, so a release published meanwhile is seen before the tag moves.
  published=$(published_tags) || die 'could not list the published releases'
  if grep -qxF "$tag" <<<"$published"; then die "$tag was published meanwhile"; fi
  seen=$(awk 'NF { printf "%s ", $1 }' <<<"$runs")
  git tag -f "$tag" "$sha" >/dev/null
  git push -q --force-with-lease="refs/tags/$tag:$remote_tag" origin "refs/tags/$tag"
  for _ in $(seq 30); do
    sleep 10
    runs=$(release_runs || true)
    run=$(awk -v sha="$sha" -v seen=" $seen" '$2 == sha && index(seen, " " $1 " ") == 0 { print $1; exit }' <<<"$runs")
    [[ -n $run ]] && break
  done
  [[ -n $run ]] || die 'the release run did not start'
elif (( resume == 1 )); then
  step "$tag is already on ${sha:0:8}; continuing with its release run"
  for _ in $(seq 30); do
    run=$(awk -v sha="$sha" '$2 == sha { print $1; exit }' <<<"$runs")
    [[ -n $run ]] && break
    sleep 10
    runs=$(release_runs || true)
  done
  [[ -n $run ]] || die "$tag has no release run yet; run again later, and delete the remote tag only if none ever appears"
  state=$(awk -v run="$run" '$1 == run { print $3 " " $4 }' <<<"$runs")
  if [[ $state == completed\ * && $state != 'completed success' ]]; then
    # Only the failed jobs, so finished builds are not uploaded twice. Their artifacts expire after a day;
    # an older run needs a new commit instead.
    gh run rerun "$run" -R "$slug" --failed || die "could not rerun release run $run"
  fi
fi

if (( resume < 2 )); then
  step "Wait for https://github.com/$slug/actions/runs/$run"
  deadline=$((SECONDS + 3600))
  sleep 30
  until [[ $(timeout 60 gh run view "$run" -R "$slug" --json status --jq .status) == completed ]]; do
    (( SECONDS < deadline )) || die 'the release run did not finish within 60 minutes; run again to keep waiting'
    sleep 60
  done
  conclusion=$(gh_read run view "$run" -R "$slug" --json conclusion --jq .conclusion) || die "could not query release run $run"
  if [[ $conclusion != success ]]; then
    gh run view "$run" -R "$slug" --json jobs --jq '.jobs[] | select(.conclusion == "failure") | .name' >&2 || true
    die "the release run ended with $conclusion; see: gh run view $run -R $slug --log-failed"
  fi
fi

step 'Check the release files'
assets=$(gh_read release view "$tag" -R "$slug" --json assets --jq '.assets[].name') || die "could not read the $tag release"
for asset in "cpa-usage-keeper_${tag}_windows_amd64.zip" Start-CoworkerDeployment.ps1 checksums.txt; do
  grep -qxF "$asset" <<<"$assets" || die "the release has no $asset"
done
echo "Published: https://github.com/$slug/releases/tag/$tag"
