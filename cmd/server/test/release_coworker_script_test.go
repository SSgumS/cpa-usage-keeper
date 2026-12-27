package test

import (
	"bytes"
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime"
	"strconv"
	"strings"
	"testing"
	"time"
)

const (
	wslStartFault = "accept4 failed 110"
	runAgainLater = "WSL cannot start Windows programs right now; run again later"
)

// Each call takes one planned answer; the last one repeats. A call records whether the elevated
// run's folder was still there.
const schtasksStub = `#!/usr/bin/env bash
kept=gone
[[ -e $WORK/started ]] && kept=kept
printf '%s %s\n' "$kept" "$*" >>"$STUB/calls"
answer=$(head -n 1 "$STUB/plan")
(( $(wc -l <"$STUB/plan") == 1 )) || sed -i 1d "$STUB/plan"
case $answer in
  fault) echo '<3>WSL (1) ERROR: UtilAcceptVsock:271: accept4 failed 110' >&2; exit 1 ;;
  Ready|Running) printf '"\\CpaCoworkerTests","N/A","%s"\r\n' "$answer" ;;
  Done) : >"$WORK/done"; printf '"\\CpaCoworkerTests","N/A","Running"\r\n' ;;
  missing) echo 'ERROR: The system cannot find the file specified.' >&2; exit 1 ;;
  other) echo 'ERROR: Access is denied.' >&2; exit 1 ;;
  ok) echo started >>"$STUB/starts"; rm -rf "$WORK/src"; : >"$WORK/done"; echo 0 >"$WORK/exit.txt" ;;
  noexec) exit 126 ;;
  notfound) exit 127 ;;
  *) exit 99 ;;
esac
`

// The clock is a file because sleeps inside $(...) run in a subshell; the DEBUG trap copies it
// into SECONDS before each command.
const releaseScriptStubs = `
task=CpaCoworkerTests
linux_pid='' linux_tmp=''
cd() { [[ $1 == /mnt/c ]] || builtin cd "$@"; }
sleep() {
  local now
  read -r now <"$STUB/clock"
  echo $((now + $1)) >"$STUB/clock"
  echo "$1" >>"$STUB/slept"
}
win_powershell() { echo 'C:\Users\someone\AppData\Local'; }
wslpath() { printf '%s\n' "${WORK%/*}"; }
set -T
trap 'read -r clock_now <"$STUB/clock"; SECONDS=$clock_now' DEBUG
`

type releaseScriptRun struct {
	code   int
	stdout string
	stderr string
	calls  []string
	starts int
	slept  int
	work   string
}

// runReleaseScript runs body with the script's own functions and a stub schtasks.exe. PATH holds no
// Windows folder, so no real Windows program can start.
func runReleaseScript(t *testing.T, plan string, workFiles []string, body string) releaseScriptRun {
	t.Helper()
	if runtime.GOOS != "linux" {
		t.Skip("the release script runs on WSL and Linux CI only")
	}
	bash, err := exec.LookPath("bash")
	if err != nil {
		t.Skip("bash is required to run the release script")
	}
	content, err := os.ReadFile(filepath.Join("..", "..", "..", "scripts", "release-coworker.sh"))
	if err != nil {
		t.Fatal(err)
	}

	script := "set -euo pipefail\n"
	// Extracted by name: other functions hold heredocs with a "}" in column 0.
	for _, name := range []string{"die", "win_run", "task_state", "windows_folder", "remove_windows_files", "start_linux_suites", "stop_linux_suites", "run_windows"} {
		function := regexp.MustCompile(`(?m)^` + name + `\(\) \{(?:.*\}$|\n(?:.*\n)*?\}$)`)
		script += function.FindString(string(content)) + "\n"
	}
	script += releaseScriptStubs + body

	dir := t.TempDir()
	work := filepath.Join(dir, "appdata", "cpa-coworker-tests")
	write := func(name, data string, mode os.FileMode) {
		t.Helper()
		if err := os.MkdirAll(filepath.Dir(name), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(name, []byte(data), mode); err != nil {
			t.Fatal(err)
		}
	}
	write(filepath.Join(dir, "bin", "schtasks.exe"), schtasksStub, 0o755)
	write(filepath.Join(dir, "plan"), strings.ReplaceAll(plan, " ", "\n")+"\n", 0o644)
	write(filepath.Join(dir, "clock"), "0\n", 0o644)
	for _, name := range workFiles {
		write(filepath.Join(work, name), "kept\n", 0o644)
	}

	ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
	defer cancel()
	command := exec.CommandContext(ctx, bash, "-c", script)
	command.Dir = dir
	command.Env = []string{"PATH=" + filepath.Join(dir, "bin") + ":/usr/bin:/bin", "STUB=" + dir, "WORK=" + work, "TMPDIR=" + dir}
	var stdout, stderr bytes.Buffer
	command.Stdout, command.Stderr = &stdout, &stderr
	if err := command.Run(); command.ProcessState == nil || ctx.Err() != nil {
		t.Fatalf("run the script functions: %v (%v)", err, ctx.Err())
	}

	lines := func(name string) []string {
		data, err := os.ReadFile(filepath.Join(dir, name))
		if err != nil && !os.IsNotExist(err) {
			t.Fatal(err)
		}
		return strings.FieldsFunc(string(data), func(r rune) bool { return r == '\n' })
	}
	run := releaseScriptRun{
		code:   command.ProcessState.ExitCode(),
		stdout: stdout.String(),
		stderr: stderr.String(),
		calls:  lines("calls"),
		starts: len(lines("starts")),
		work:   work,
	}
	for _, line := range lines("slept") {
		seconds, err := strconv.Atoi(line)
		if err != nil {
			t.Fatal(err)
		}
		run.slept += seconds
	}
	return run
}

func (run releaseScriptRun) expect(t *testing.T, code, calls, slept int) {
	t.Helper()
	if run.code != code || len(run.calls) != calls || run.slept != slept {
		t.Fatalf("exit %d, %d calls, %d s slept; want %d, %d, %d\n%s", run.code, len(run.calls), run.slept, code, calls, slept, run.stderr)
	}
}

func (run releaseScriptRun) expectFolder(t *testing.T, want bool) {
	t.Helper()
	_, err := os.Stat(run.work)
	if got := err == nil; got != want {
		t.Fatalf("work folder exists = %t, want %t\n%s", got, want, run.stderr)
	}
}

func TestCoworkerReleaseRetriesOnlyProgramsThatNeverStarted(t *testing.T) {
	const body = `win_run schtasks.exe /query`

	t.Run("starts on the third try", func(t *testing.T) {
		run := runReleaseScript(t, "fault fault Ready", nil, body)
		run.expect(t, 0, 3, 6)
		if run.stdout != "\"\\CpaCoworkerTests\",\"N/A\",\"Ready\"\n" {
			t.Fatalf("stdout = %q", run.stdout)
		}
		if !strings.Contains(run.stderr, "release: WSL could not start schtasks.exe (try 2 of 10)") {
			t.Fatalf("failed starts are not logged:\n%s", run.stderr)
		}
	})
	t.Run("never starts", func(t *testing.T) {
		run := runReleaseScript(t, "fault", nil, body)
		run.expect(t, 75, 10, 90)
		if !strings.Contains(run.stderr, wslStartFault) {
			t.Fatalf("the last stderr is missing:\n%s", run.stderr)
		}
	})
	t.Run("another failure", func(t *testing.T) {
		runReleaseScript(t, "other", nil, body).expect(t, 1, 1, 0)
	})
}

func TestCoworkerReleaseTaskState(t *testing.T) {
	for answer, want := range map[string]string{"Ready": "idle", "Running": "running", "missing": "missing", "fault": "unknown"} {
		t.Run(want, func(t *testing.T) {
			run := runReleaseScript(t, answer, nil, `task_state`)
			if run.code != 0 || run.stdout != want+"\n" {
				t.Fatalf("exit %d, state %q, want %q\n%s", run.code, run.stdout, want, run.stderr)
			}
		})
	}
}

func TestCoworkerReleaseTaskStateWithoutAnAnswer(t *testing.T) {
	for name, test := range map[string]struct{ plan, body string }{
		"no temporary file": {"Ready", `mktemp() { return 1; }; task_state`},
		"not executable":    {"noexec", `task_state`},
		"not found":         {"notfound", `task_state`},
	} {
		t.Run(name, func(t *testing.T) {
			run := runReleaseScript(t, test.plan, nil, test.body)
			if run.code != 0 || run.stdout != "unknown\n" {
				t.Fatalf("exit %d, state %q, want \"unknown\"\n%s", run.code, run.stdout, run.stderr)
			}
		})
	}
}

func TestCoworkerReleaseKeepsFilesOfAPossiblyLiveRun(t *testing.T) {
	for answer, message := range map[string]string{"fault": runAgainLater, "Running": "still running", "missing": "scheduled task is missing"} {
		t.Run(answer, func(t *testing.T) {
			files := []string{"src/file", "done", "exit.txt"}
			run := runReleaseScript(t, answer, files, `windows_folder`)
			if run.code != 1 || !strings.Contains(run.stderr, message) {
				t.Fatalf("exit %d, want 1 with %q\n%s", run.code, message, run.stderr)
			}
			for _, name := range files {
				if _, err := os.Stat(filepath.Join(run.work, name)); err != nil {
					t.Errorf("%s was touched: %v", name, err)
				}
			}
		})
	}
}

func TestCoworkerReleaseCleanupWaitsForTheElevatedRun(t *testing.T) {
	const body = `work=$WORK; remove_windows_files`
	started := []string{"started"}

	t.Run("until an answer says it ended", func(t *testing.T) {
		run := runReleaseScript(t, strings.Repeat("fault ", 20)+"Running Ready", started, body)
		run.expect(t, 0, 22, 15+2*(90+10)+10)
		for _, call := range run.calls {
			if !strings.HasPrefix(call, "kept ") {
				t.Fatalf("the folder was deleted before the last answer: %q", run.calls)
			}
		}
		run.expectFolder(t, false)
	})
	t.Run("until the deadline", func(t *testing.T) {
		run := runReleaseScript(t, "fault", started, body)
		if run.code != 0 || run.slept < 1250 || run.slept > 1460 {
			t.Fatalf("exit %d after %d s, want 0 between 1250 s and 1460 s\n%s", run.code, run.slept, run.stderr)
		}
		run.expectFolder(t, false)
	})
	t.Run("until done appears", func(t *testing.T) {
		run := runReleaseScript(t, "Done", started, body)
		run.expect(t, 0, 1, 25)
		run.expectFolder(t, false)
	})
	t.Run("with the log pipe closed", func(t *testing.T) {
		run := runReleaseScript(t, "fault fault Ready", started, `
work=$WORK
exec 2> >(:)
wait $!
trap 'stop_linux_suites; remove_windows_files' EXIT
exit 130`)
		run.expect(t, 130, 3, 15+6)
		run.expectFolder(t, false)
	})
}

func TestCoworkerReleaseStartsTheElevatedRunOnce(t *testing.T) {
	const body = `
work=$WORK
trap 'stop_linux_suites; remove_windows_files' EXIT
run_windows suites 1`
	mkdir := []string{"src/file"}

	t.Run("after failed starts", func(t *testing.T) {
		run := runReleaseScript(t, "fault fault ok", mkdir, body)
		run.expect(t, 0, 3, 6)
		if run.starts != 1 {
			t.Fatalf("started %d times", run.starts)
		}
		run.expectFolder(t, false)
	})
	t.Run("never started", func(t *testing.T) {
		run := runReleaseScript(t, "fault", mkdir, body)
		run.expect(t, 1, 10, 90)
		if !strings.Contains(run.stderr, runAgainLater) {
			t.Fatalf("missing %q\n%s", runAgainLater, run.stderr)
		}
		run.expectFolder(t, false)
	})
	t.Run("another failure", func(t *testing.T) {
		run := runReleaseScript(t, "other", mkdir, body)
		starts := strings.Count(fmt.Sprint(run.calls), "/run")
		if run.code != 1 || starts != 1 || !strings.Contains(run.stderr, "could not start the CpaCoworkerTests task") {
			t.Fatalf("exit %d after %d /run calls\n%s", run.code, starts, run.stderr)
		}
		run.expectFolder(t, false)
	})
}

// SIGTERM skips the cleanup inside pwsh, so the script owns the temp folder of the Linux suites.
func TestCoworkerReleaseRemovesTheLinuxSuitesTempFolder(t *testing.T) {
	// A stand-in pwsh that leaves a file in its temp folder and then ends or hangs, as $1 says.
	const body = `
cat >"$STUB/bin/pwsh" <<'STUB_PWSH'
#!/usr/bin/env bash
mkdir "$TMPDIR/coworker-run-left"
printf '%s\n' "$TMPDIR" >"$STUB/linux-tmp"
: >"$STUB/written"
[[ $(<"$STUB/mode") == hang ]] && exec /bin/sleep 30
exit 0
STUB_PWSH
chmod +x "$STUB/bin/pwsh"
sleep() { /bin/sleep "$@"; }
suites=unused linux_log=$(mktemp)
`
	for _, mode := range []string{"end", "hang"} {
		t.Run(mode, func(t *testing.T) {
			run := runReleaseScript(t, "fault", nil, body+`echo `+mode+` >"$STUB/mode"
start_linux_suites
while [[ ! -e $STUB/written ]]; do /bin/sleep 0.05; done
[[ $(<"$STUB/mode") == hang ]] || wait "$linux_pid"
stop_linux_suites`)
			if run.code != 0 {
				t.Fatalf("exit %d\n%s", run.code, run.stderr)
			}
			dir := filepath.Dir(filepath.Dir(run.work))
			recorded, err := os.ReadFile(filepath.Join(dir, "linux-tmp"))
			if err != nil {
				t.Fatal(err)
			}
			folder := strings.TrimSpace(string(recorded))
			if folder == dir {
				t.Fatal("the suites got no temp folder of their own")
			}
			if _, err := os.Stat(folder); !os.IsNotExist(err) {
				t.Fatalf("%s is left behind: %v", folder, err)
			}
		})
	}
}
