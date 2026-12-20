package test

import (
	"os"
	"os/exec"
	"path"
	"path/filepath"
	"strings"
	"testing"

	"gopkg.in/yaml.v3"
)

type workflowStep struct {
	Name string            `yaml:"name"`
	If   string            `yaml:"if"`
	Run  string            `yaml:"run"`
	Uses string            `yaml:"uses"`
	With map[string]string `yaml:"with"`
}

type releaseWorkflow struct {
	On   map[string]yaml.Node `yaml:"on"`
	Jobs map[string]struct {
		If    string         `yaml:"if"`
		Uses  string         `yaml:"uses"`
		Needs yaml.Node      `yaml:"needs"`
		With  map[string]any `yaml:"with"`
		Steps []workflowStep `yaml:"steps"`
	} `yaml:"jobs"`
}

func TestReleaseDownloadsOnlyCurrentBinaryPackages(t *testing.T) {
	workflow := readReleaseWorkflow(t, "release-binaries.yml")
	const tag = "v1.15.12"
	for _, jobID := range []string{"publish-release", "update-homebrew-tap"} {
		t.Run(jobID, func(t *testing.T) {
			downloads := 0
			for _, step := range workflow.Jobs[jobID].Steps {
				if !strings.HasPrefix(step.Uses, "actions/download-artifact@") {
					continue
				}
				downloads++
				pattern := strings.ReplaceAll(step.With["pattern"], "${{ github.ref_name }}", tag)
				if pattern == "" || step.With["name"] != "" || step.With["artifact-ids"] != "" {
					t.Fatal("release downloads must filter artifacts by the current version's binary package names")
				}
				check := func(name string, want bool) {
					t.Helper()
					matched, err := path.Match(pattern, name)
					if err != nil || matched != want {
						t.Errorf("pattern %q matches %q = %t, want %t (err=%v)", pattern, name, matched, want, err)
					}
				}
				for _, platform := range []string{"linux", "darwin", "windows"} {
					for _, arch := range []string{"amd64", "arm64"} {
						check("cpa-usage-keeper-"+tag+"-"+platform+"-"+arch, true)
					}
				}
				for _, unrelated := range []string{
					"willxup~cpa-usage-keeper~build123.dockerbuild",
					"cpa-usage-keeper-v1.15.11-darwin-arm64",
					"frontend-test-results",
				} {
					check(unrelated, false)
				}
			}
			if downloads != 1 {
				t.Fatalf("expected one filtered download, got %d", downloads)
			}
		})
	}
}

const launcherTestTag = "v1.15.12"

func findWorkflowStep(t *testing.T, steps []workflowStep, name string) workflowStep {
	t.Helper()
	for _, step := range steps {
		if step.Name == name {
			return step
		}
	}
	t.Fatalf("workflow step %q not found", name)
	return workflowStep{}
}

func TestWindowsLauncherIsSeparateAmd64Artifact(t *testing.T) {
	workflow := readReleaseWorkflow(t, "release-binaries.yml")
	steps := workflow.Jobs["binary-release-windows"].Steps

	stage := findWorkflowStep(t, steps, "Stage coworker launcher")
	if stage.If != "${{ matrix.asset_arch == 'amd64' }}" {
		t.Errorf("launcher staging must be amd64 only, got if=%q", stage.If)
	}
	for _, expected := range []string{"scripts/Start-CoworkerDeployment.ps1", "dist/launcher", "Get-FileHash", "ParseFile"} {
		if !strings.Contains(stage.Run, expected) {
			t.Errorf("launcher staging step lacks %q", expected)
		}
	}

	archive := findWorkflowStep(t, steps, "Archive binary package")
	if strings.Contains(archive.Run, "launcher") {
		t.Error("the Windows ZIP must not contain the launcher")
	}

	var upload workflowStep
	found := false
	for _, step := range steps {
		if strings.HasPrefix(step.Uses, "actions/upload-artifact@") && step.With["name"] == "cpa-usage-keeper-${{ github.ref_name }}-coworker-launcher" {
			upload = step
			found = true
		}
	}
	if !found {
		t.Fatal("launcher artifact upload step is missing")
	}
	if upload.If != "${{ matrix.asset_arch == 'amd64' }}" {
		t.Errorf("launcher upload must be amd64 only, got if=%q", upload.If)
	}
	if upload.With["path"] != "dist/launcher/Start-CoworkerDeployment.ps1" {
		t.Errorf("launcher upload path = %q", upload.With["path"])
	}
	if upload.With["if-no-files-found"] != "error" {
		t.Error("launcher upload must fail when the launcher is missing")
	}

	publishDownload := findWorkflowStep(t, workflow.Jobs["publish-release"].Steps, "Download binary package artifacts")
	pattern := strings.ReplaceAll(publishDownload.With["pattern"], "${{ github.ref_name }}", launcherTestTag)
	artifactName := strings.ReplaceAll(upload.With["name"], "${{ github.ref_name }}", launcherTestTag)
	if matched, err := path.Match(pattern, artifactName); err != nil || !matched {
		t.Errorf("publish-release download pattern %q does not match launcher artifact %q (err=%v)", pattern, artifactName, err)
	}
}

func TestPublishReleasePublishesLauncherBesideArchives(t *testing.T) {
	workflow := readReleaseWorkflow(t, "release-binaries.yml")
	steps := workflow.Jobs["publish-release"].Steps

	checksums := findWorkflowStep(t, steps, "Generate checksums")
	if !strings.Contains(checksums.Run, "Start-CoworkerDeployment.ps1") || !strings.Contains(checksums.Run, "exit 1") {
		t.Error("checksum step must require and checksum the launcher")
	}
	if !strings.Contains(checksums.Run, "sha256sum *.tar.gz *.zip Start-CoworkerDeployment.ps1") {
		t.Error("checksum step must list the launcher with the archives")
	}

	upload := findWorkflowStep(t, steps, "Upload release assets")
	hasLauncher := false
	for _, line := range strings.Split(upload.With["files"], "\n") {
		if strings.TrimSpace(line) == "dist/Start-CoworkerDeployment.ps1" {
			hasLauncher = true
		}
	}
	if !hasLauncher {
		t.Error("release assets must include dist/Start-CoworkerDeployment.ps1")
	}
}

func TestPublishChecksumStepRequiresLauncher(t *testing.T) {
	bash, err := exec.LookPath("bash")
	if err != nil {
		t.Skip("bash is required to run the checksum step")
	}
	if _, err := exec.LookPath("sha256sum"); err != nil {
		t.Skip("sha256sum is required to run the checksum step")
	}
	workflow := readReleaseWorkflow(t, "release-binaries.yml")
	run := findWorkflowStep(t, workflow.Jobs["publish-release"].Steps, "Generate checksums").Run

	archives := []string{
		"cpa-usage-keeper_" + launcherTestTag + "_darwin_arm64.tar.gz",
		"cpa-usage-keeper_" + launcherTestTag + "_windows_amd64.zip",
	}
	cases := []struct {
		name      string
		files     []string
		wantRows  int
		wantError string
	}{
		{name: "with launcher", files: append(append([]string{}, archives...), "Start-CoworkerDeployment.ps1"), wantRows: 3},
		{name: "without launcher", files: archives, wantError: "Start-CoworkerDeployment.ps1 is missing"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			root := t.TempDir()
			dist := filepath.Join(root, "dist")
			if err := os.Mkdir(dist, 0o755); err != nil {
				t.Fatal(err)
			}
			for _, name := range tc.files {
				if err := os.WriteFile(filepath.Join(dist, name), []byte("fake "+name+"\n"), 0o644); err != nil {
					t.Fatal(err)
				}
			}
			command := exec.Command(bash, "-c", run)
			command.Dir = root
			output, runErr := command.CombinedOutput()
			checksums, readErr := os.ReadFile(filepath.Join(dist, "checksums.txt"))
			if tc.wantError != "" {
				if runErr == nil {
					t.Fatalf("checksum step passed without the launcher:\n%s", output)
				}
				if !strings.Contains(string(output), tc.wantError) {
					t.Errorf("missing launcher message not reported:\n%s", output)
				}
				if readErr == nil {
					t.Error("checksums.txt was written despite the missing launcher")
				}
				return
			}
			if runErr != nil {
				t.Fatalf("checksum step failed: %v\n%s", runErr, output)
			}
			rows := strings.Split(strings.TrimSpace(string(checksums)), "\n")
			if len(rows) != tc.wantRows {
				t.Fatalf("checksum rows = %d, want %d: %q", len(rows), tc.wantRows, checksums)
			}
			// sha256sum from Git for Windows marks rows binary with " *" instead of two spaces.
			last := rows[len(rows)-1]
			if !strings.HasSuffix(last, "  Start-CoworkerDeployment.ps1") && !strings.HasSuffix(last, " *Start-CoworkerDeployment.ps1") {
				t.Errorf("launcher row missing or misplaced: %q", rows)
			}
		})
	}
}

func TestWindowsLauncherStagingStepCopiesUnchangedSource(t *testing.T) {
	pwsh, err := exec.LookPath("pwsh")
	if err != nil {
		t.Skip("pwsh is required to run the launcher staging step")
	}
	workflow := readReleaseWorkflow(t, "release-binaries.yml")
	run := findWorkflowStep(t, workflow.Jobs["binary-release-windows"].Steps, "Stage coworker launcher").Run
	source, err := os.ReadFile(filepath.Join("..", "..", "..", "scripts", "Start-CoworkerDeployment.ps1"))
	if err != nil {
		t.Fatal(err)
	}

	cases := []struct {
		name     string
		source   []byte
		wantPass bool
	}{
		{name: "unchanged launcher", source: source, wantPass: true},
		{name: "unparseable launcher", source: []byte("function {\n"), wantPass: false},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			root := t.TempDir()
			if err := os.MkdirAll(filepath.Join(root, "scripts"), 0o755); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(filepath.Join(root, "scripts", "Start-CoworkerDeployment.ps1"), tc.source, 0o644); err != nil {
				t.Fatal(err)
			}
			script := filepath.Join(root, "stage.ps1")
			if err := os.WriteFile(script, []byte(run), 0o644); err != nil {
				t.Fatal(err)
			}
			command := exec.Command(pwsh, "-NoProfile", "-File", script)
			command.Dir = root
			output, runErr := command.CombinedOutput()
			if !tc.wantPass {
				if runErr == nil {
					t.Fatalf("staging passed for an unparseable launcher:\n%s", output)
				}
				return
			}
			if runErr != nil {
				t.Fatalf("staging failed: %v\n%s", runErr, output)
			}
			staged, err := os.ReadFile(filepath.Join(root, "dist", "launcher", "Start-CoworkerDeployment.ps1"))
			if err != nil {
				t.Fatal(err)
			}
			if string(staged) != string(source) {
				t.Error("staged launcher differs from the source bytes")
			}
		})
	}
}

func readReleaseWorkflow(t *testing.T, name string) releaseWorkflow {
	t.Helper()
	path := filepath.Join("..", "..", "..", ".github", "workflows", name)
	content, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var workflow releaseWorkflow
	if err := yaml.Unmarshal(content, &workflow); err != nil {
		t.Fatalf("decode %s: %v", name, err)
	}
	return workflow
}

func TestCIHasNoBranchPushTrigger(t *testing.T) {
	workflow := readReleaseWorkflow(t, "ci.yml")
	if _, ok := workflow.On["push"]; ok {
		t.Fatal("CI must not rerun on branch pushes after a PR merge")
	}
	for _, event := range []string{"pull_request", "workflow_dispatch", "workflow_call"} {
		if _, ok := workflow.On[event]; !ok {
			t.Errorf("CI is missing %s", event)
		}
	}
}

func TestBetaReleasesSkipDockerImage(t *testing.T) {
	workflow := readReleaseWorkflow(t, "release.yml")
	docker := workflow.Jobs["docker"]
	if docker.If != "${{ !contains(github.ref_name, '-beta') }}" {
		t.Errorf("docker job must be skipped for beta tags, got if=%q", docker.If)
	}
	if binaries := workflow.Jobs["binaries"]; binaries.If != "" {
		t.Errorf("binaries must still run for beta tags, got if=%q", binaries.If)
	}
}

func TestReleasePublishersWaitForOneFullCI(t *testing.T) {
	workflow := readReleaseWorkflow(t, "release.yml")
	var push struct {
		Branches []string `yaml:"branches"`
		Tags     []string `yaml:"tags"`
	}
	trigger := workflow.On["push"]
	if err := trigger.Decode(&push); err != nil {
		t.Fatal(err)
	}
	if len(push.Branches) != 0 || len(push.Tags) != 1 || push.Tags[0] != "v*" {
		t.Fatalf("release must only trigger for version tags: %+v", push)
	}
	ciCalls := 0
	for _, job := range workflow.Jobs {
		if job.Uses == "./.github/workflows/ci.yml" {
			ciCalls++
		}
	}
	if ci := workflow.Jobs["ci"]; ciCalls != 1 || ci.Uses != "./.github/workflows/ci.yml" || ci.With["full"] != true {
		t.Fatal("release must run exactly one complete CI matrix")
	}
	for _, name := range []string{"release-docker.yml", "release-binaries.yml"} {
		publisher := readReleaseWorkflow(t, name)
		if _, callable := publisher.On["workflow_call"]; !callable || len(publisher.On) != 1 {
			t.Errorf("%s has a trigger that can bypass release CI", name)
		}
		calls := 0
		for id, job := range workflow.Jobs {
			if job.Uses != "./.github/workflows/"+name {
				continue
			}
			calls++
			var dependency string
			if err := job.Needs.Decode(&dependency); err != nil || dependency != "ci" {
				t.Errorf("publisher %s must depend on CI success", id)
			}
		}
		if calls != 1 {
			t.Errorf("expected one call to %s, got %d", name, calls)
		}
	}
}

func TestCIGateRejectsIncompleteReleaseChecks(t *testing.T) {
	bash, err := exec.LookPath("bash")
	if err != nil {
		t.Skip("bash is required to exercise the GitHub Actions gate")
	}
	workflow := readReleaseWorkflow(t, "ci.yml")
	gate := workflow.Jobs["ci-gate"]
	if len(gate.Steps) != 1 || gate.Steps[0].Run == "" {
		t.Fatal("missing CI gate script")
	}
	runGate := func(t *testing.T, full bool, results [4]string, wantPass bool) {
		t.Helper()
		command := exec.Command(bash, "-e", "-c", strings.ReplaceAll(gate.Steps[0].Run, "\r\n", "\n"))
		fullValue := "false"
		if full {
			fullValue = "true"
		}
		command.Env = append(os.Environ(),
			"FULL_CHECK="+fullValue,
			"CHANGES_RESULT="+results[0],
			"BACKEND_RESULT="+results[1],
			"FRONTEND_RESULT="+results[2],
			"CONTAINER_RESULT="+results[3],
		)
		output, err := command.CombinedOutput()
		if (err == nil) != wantPass {
			t.Fatalf("full=%t results=%v: want pass=%t, err=%v\n%s", full, results, wantPass, err, output)
		}
	}
	for _, full := range []bool{false, true} {
		runGate(t, full, [4]string{"success", "success", "success", "success"}, true)
		for i, job := range []string{"changes", "backend", "frontend", "container"} {
			for _, result := range []string{"failure", "cancelled", "skipped"} {
				t.Run(job+"/"+result+"/full="+map[bool]string{false: "false", true: "true"}[full], func(t *testing.T) {
					results := [4]string{"success", "success", "success", "success"}
					results[i] = result
					runGate(t, full, results, !full && i > 0 && result == "skipped")
				})
			}
		}
	}
}
