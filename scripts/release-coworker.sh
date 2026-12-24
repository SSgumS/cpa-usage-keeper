#!/usr/bin/env bash
# Releases a coworker beta from WSL. Every gate must pass before the tag is pushed:
# 1. bump and commit the KeeperVersion pin; this commit is the only one that can be tagged,
# 2. run the Go and PowerShell tests on Linux,
# 3. run the PowerShell suites on this machine's Windows as administrator, and delete every temporary file,
# 4. push coworker and the tag, then wait for the release run and check its files.
# The release run repeats the full CI and publishes only if it passes, so no separate CI run is started.
# A failed run is fixed, committed and run again with the same tag. Running it again on an already
# tagged commit goes straight to the release run.
# Nothing here asks for a click: it must work while the owner is away. Windows rights come from the
# scheduled task that --setup registers once.
set -euo pipefail
export GIT_TERMINAL_PROMPT=0 GH_PROMPT_DISABLED=1

usage="usage: scripts/release-coworker.sh v2.M.P-coworker-betaNN | --test-only | --setup"
pin_file=deploy/coworker/windows/CoworkerKeeper.Common.ps1
suites=deploy/coworker/windows/tests/Invoke-CoworkerTests.ps1
task=CpaCoworkerTests

die() { printf 'release: %s\n' "$*" >&2; exit 1; }
step() { printf '\n== %s\n' "$*"; }

tag=''
test_only=0
case "${1:-}" in
  --test-only) test_only=1 ;;
  --setup) tag=--setup ;;
  '') die "$usage" ;;
  *) tag=$1 ;;
esac
[[ $# -eq 1 ]] || die "$usage"

win_powershell() { (cd /mnt/c && pwsh.exe -NoProfile "$@") | tr -d '\r'; }
task_exists() { (cd /mnt/c && schtasks.exe /query /tn "$task") >/dev/null 2>&1; }
task_running() { (cd /mnt/c && schtasks.exe /query /tn "$task" /fo csv /nh) | grep -q '"Running"'; }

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
  task_exists || die "the $task task was not registered"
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

# resume: 0 = full release, 1 = tag already on HEAD, 2 = already published from HEAD.
resume=0
step 'Preflight'
if (( ! test_only )); then
  command -v gh >/dev/null || die 'gh is not on PATH'
  slug=$(git remote get-url origin | sed -E 's#^(git@github\.com:|https://github\.com/)##; s#\.git$##')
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
  for tool in go pwsh pwsh.exe schtasks.exe wslpath; do
    command -v "$tool" >/dev/null || die "$tool is not on PATH"
  done
  task_exists || die "the $task scheduled task is missing; run: scripts/release-coworker.sh --setup (one administrator click)"

  if (( ! test_only )); then
    step "Pin KeeperVersion to $tag"
    [[ $(pinned_version | wc -l) -eq 1 ]] || die "expected exactly one KeeperVersion pin in $pin_file"
    if [[ $(pinned_version) != "$tag" ]]; then
      sed -i "s/^\(\$script:KeeperVersion = '\)[^']*'/\1$tag'/" "$pin_file"
      git commit -q -m "fix(deploy): bump coworker KeeperVersion pin to ${tag##*-}" "$pin_file"
    fi
    [[ $(pinned_version) == "$tag" ]] || die 'the KeeperVersion pin was not updated'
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
    printf 'release: waiting for the elevated Windows run to finish\n' >&2
    sleep 15
    for _ in $(seq 70); do
      [[ -e $work/done ]] && break
      task_running || break
      sleep 10
    done
  fi
  rm -rf "$work" 2>/dev/null || true
  [[ ! -e $work ]] || printf 'release: temporary files are left on Windows: %s\n' "$work" >&2
}

local_tests() {
  step 'Linux: Go tests'
  # CI runs in UTC; some date tests fail in other time zones.
  TZ=UTC go test ./cmd/... ./internal/...

  step 'Linux: PowerShell suites'
  pwsh -NoProfile -File "$suites"

  step 'Windows: PowerShell suites (elevated scheduled task)'
  local appdata log_dir result file
  appdata=$(win_powershell -Command '[Environment]::GetFolderPath("LocalApplicationData")') || appdata=''
  [[ -n $appdata ]] || die 'could not find the Windows local application data folder'
  work="$(wslpath -u "$appdata")/cpa-coworker-tests"
  if task_running; then die 'the Windows test task is still running; wait for it'; fi

  trap remove_windows_files EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM

  mkdir -p "$work"
  rm -rf "$work/src" "$work/started" "$work/running" "$work/done" "$work/exit.txt" "$work/suites.log" "$work/suites.err"
  mkdir "$work/src"
  git ls-files -z -co --exclude-standard -- cmd scripts deploy .github |
    while IFS= read -r -d '' file; do
      if [[ -e $file ]]; then printf '%s\0' "$file"; fi
    done | tar -c --null -T - | tar -x -C "$work/src"

  # The suites create folders that only Administrators can delete, so the elevated run cleans up itself.
  # Its own 10 minute limit is shorter than the wait below, so cleanup still happens when a suite hangs.
  cat >"$work/run.ps1" <<'PS1'
Set-Content -LiteralPath (Join-Path $PSScriptRoot 'running') -Value 1
$temp = Join-Path $PSScriptRoot 't'
try {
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

  : >"$work/started"
  (cd /mnt/c && schtasks.exe /run /tn "$task") >/dev/null || die "could not start the $task task"
  for _ in $(seq 72); do
    [[ -e $work/done ]] && break
    sleep 10
  done
  [[ -e $work/done ]] || die 'the Windows run did not finish within 12 minutes (is the Windows user signed in?)'

  log_dir=$(mktemp -d)
  cat "$work/suites.log" "$work/suites.err" 2>/dev/null | tr -d '\r' >"$log_dir/windows-suites.log" || true
  result=$(cat "$work/exit.txt" 2>/dev/null | tr -d '\r\n' || true)
  [[ ! -e $work/t && ! -e $work/src ]] || die "the elevated run left temporary files in $work"
  remove_windows_files
  [[ ! -e $work ]] || die "temporary files are left on Windows: $work"
  trap - EXIT INT TERM
  grep -E '^(PASS|FAIL)|^[[:space:]]+FAIL' "$log_dir/windows-suites.log" || true
  [[ $result == 0 ]] || die "Windows suites failed (exit ${result:-unknown}); log: $log_dir/windows-suites.log"
  rm -rf "$log_dir"
}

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
