package test

import (
	"bytes"
	"os"
	"os/exec"
	"path"
	"path/filepath"
	"sort"
	"strconv"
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
	Env  map[string]string `yaml:"env"`

	ContinueOnError any `yaml:"continue-on-error"`
}

type releaseWorkflow struct {
	On          map[string]yaml.Node `yaml:"on"`
	Permissions map[string]string    `yaml:"permissions"`
	Jobs        map[string]struct {
		If          string            `yaml:"if"`
		Uses        string            `yaml:"uses"`
		Needs       yaml.Node         `yaml:"needs"`
		With        map[string]any    `yaml:"with"`
		Outputs     map[string]string `yaml:"outputs"`
		Secrets     yaml.Node         `yaml:"secrets"`
		Permissions map[string]string `yaml:"permissions"`
		Steps       []workflowStep    `yaml:"steps"`

		ContinueOnError any `yaml:"continue-on-error"`
	} `yaml:"jobs"`
}

func TestReleaseDownloadsOnlyCurrentBinaryPackages(t *testing.T) {
	workflow := readReleaseWorkflow(t, "release.yml")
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

	publishDownload := findWorkflowStep(t, readReleaseWorkflow(t, "release.yml").Jobs["publish-release"].Steps, "Download binary package artifacts")
	pattern := strings.ReplaceAll(publishDownload.With["pattern"], "${{ github.ref_name }}", launcherTestTag)
	artifactName := strings.ReplaceAll(upload.With["name"], "${{ github.ref_name }}", launcherTestTag)
	if matched, err := path.Match(pattern, artifactName); err != nil || !matched {
		t.Errorf("publish-release download pattern %q does not match launcher artifact %q (err=%v)", pattern, artifactName, err)
	}
}

func TestPublishReleasePublishesLauncherBesideArchives(t *testing.T) {
	workflow := readReleaseWorkflow(t, "release.yml")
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
	workflow := readReleaseWorkflow(t, "release.yml")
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
	if container, _ := workflow.Jobs["ci"].With["container"].(string); container != docker.If {
		t.Errorf("ci container input = %q, want the docker job condition %q so betas skip both image builds", container, docker.If)
	}
	if binaries := workflow.Jobs["binaries"]; binaries.If != "" {
		t.Errorf("binaries must still run for beta tags, got if=%q", binaries.If)
	}
}

func TestCIContainerInputDefaultsToTrueAndGatesOutput(t *testing.T) {
	workflow := readReleaseWorkflow(t, "ci.yml")
	var call struct {
		Inputs map[string]struct {
			Type    string `yaml:"type"`
			Default any    `yaml:"default"`
		} `yaml:"inputs"`
	}
	callNode := workflow.On["workflow_call"]
	if err := callNode.Decode(&call); err != nil {
		t.Fatal(err)
	}
	container, ok := call.Inputs["container"]
	if !ok || container.Type != "boolean" || container.Default != true {
		t.Fatalf("workflow_call container input = %+v, want boolean defaulting to true", container)
	}
	const wantOutput = "${{ (github.event_name == 'workflow_dispatch' || (inputs.full && inputs.container)) && 'true' || steps.filter.outputs.container }}"
	if got := workflow.Jobs["changes"].Outputs["container"]; got != wantOutput {
		t.Errorf("changes.outputs.container = %q, want %q", got, wantOutput)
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
			if name == "release-docker.yml" && !strings.Contains("|"+strings.Join(releaseJobNeeds(t, job.Needs), "|")+"|", "|ci|") {
				t.Errorf("publisher %s must depend on CI success", id)
			}
			if name == "release-binaries.yml" && (len(job.Permissions) != 1 || job.Permissions["contents"] != "read" || job.Secrets.Kind != 0) {
				t.Errorf("%s runs before CI passes, so it must be read-only and receive no secrets", id)
			}
		}
		if calls != 1 {
			t.Errorf("expected one call to %s, got %d", name, calls)
		}
	}

	// release-binaries.yml builds in parallel with CI, so it must never gain write access or secrets.
	content, err := os.ReadFile(filepath.Join("..", "..", "..", ".github", "workflows", "release-binaries.yml"))
	if err != nil {
		t.Fatal(err)
	}
	for _, forbidden := range []string{"contents: write", "${{ secrets."} {
		if strings.Contains(string(content), forbidden) {
			t.Errorf("release-binaries.yml must not contain %q: it runs before CI passes", forbidden)
		}
	}
	builds := readReleaseWorkflow(t, "release-binaries.yml")
	if _, ok := builds.Jobs["build-gate"]; !ok {
		t.Error("release-binaries.yml must keep its build-gate job")
	}
	permissionBlocks := map[string]map[string]string{"workflow": builds.Permissions}
	for id, job := range builds.Jobs {
		permissionBlocks[id] = job.Permissions
	}
	for owner, block := range permissionBlocks {
		for scope, level := range block {
			if level != "read" {
				t.Errorf("release-binaries.yml %s grants %s: %s; it runs before CI passes", owner, scope, level)
			}
		}
	}

	// Every job that publishes (release assets, Homebrew tap, Pages) must be gated on CI success, directly or through publish-release.
	// Exact comparison: an extra `||` or always() would let a failed CI still publish.
	publish := workflow.Jobs["publish-release"]
	const wantPublishCondition = "${{ needs.ci.result == 'success' && needs.release-policy.result == 'success' && needs.binaries.result == 'success' }}"
	publishNeeds := "|" + strings.Join(releaseJobNeeds(t, publish.Needs), "|") + "|"
	if publish.If != wantPublishCondition || !strings.Contains(publishNeeds, "|ci|") || !strings.Contains(publishNeeds, "|binaries|") || !strings.Contains(publishNeeds, "|release-policy|") {
		t.Errorf("publish-release must require CI, the release policy and the binary builds, got needs=%v if=%q", releaseJobNeeds(t, publish.Needs), publish.If)
	}
	if !strings.Contains("|"+strings.Join(releaseJobNeeds(t, workflow.Jobs["update-homebrew-tap"].Needs), "|")+"|", "|publish-release|") {
		t.Error("update-homebrew-tap must depend on publish-release")
	}
	demo := workflow.Jobs["demo"]
	const wantDemoCondition = "${{ !cancelled() && needs.publish-release.result == 'success' && needs.release-policy.outputs.latest == 'true' && !startsWith(github.ref_name, 'v1.') && !startsWith(github.ref_name, 'v0.') }}"
	if !strings.Contains("|"+strings.Join(releaseJobNeeds(t, demo.Needs), "|")+"|", "|publish-release|") || demo.If != wantDemoCondition {
		t.Errorf("demo must deploy only after publish-release succeeded, got if=%q", demo.If)
	}
}

func releaseJobNeeds(t *testing.T, node yaml.Node) []string {
	t.Helper()
	if node.Kind == yaml.ScalarNode {
		return []string{node.Value}
	}
	var needs []string
	if err := node.Decode(&needs); err != nil {
		t.Fatal(err)
	}
	return needs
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
	runGate := func(t *testing.T, full, containerRequired bool, results [5]string, wantPass bool) {
		t.Helper()
		command := exec.Command(bash, "-e", "-c", strings.ReplaceAll(gate.Steps[0].Run, "\r\n", "\n"))
		command.Env = append(os.Environ(),
			"FULL_CHECK="+strconv.FormatBool(full),
			"CONTAINER_REQUIRED="+strconv.FormatBool(containerRequired),
			"CHANGES_RESULT="+results[0],
			"BACKEND_RESULT="+results[1],
			"COWORKER_SUITES_RESULT="+results[2],
			"FRONTEND_RESULT="+results[3],
			"CONTAINER_RESULT="+results[4],
		)
		output, err := command.CombinedOutput()
		if (err == nil) != wantPass {
			t.Fatalf("full=%t containerRequired=%t results=%v: want pass=%t, err=%v\n%s", full, containerRequired, results, wantPass, err, output)
		}
	}
	for _, tc := range []struct {
		name                    string
		full, containerRequired bool
	}{
		{name: "not full", full: false, containerRequired: false},
		{name: "full with container required", full: true, containerRequired: true},
		{name: "full without container", full: true, containerRequired: false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			allGreen := [5]string{"success", "success", "success", "success", "success"}
			runGate(t, tc.full, tc.containerRequired, allGreen, true)
			for i, job := range []string{"changes", "backend", "coworker-suites", "frontend", "container"} {
				for _, result := range []string{"failure", "cancelled", "skipped"} {
					t.Run(job+"/"+result, func(t *testing.T) {
						results := allGreen
						results[i] = result
						wantPass := false
						switch {
						case result == "skipped" && job == "container":
							wantPass = !tc.containerRequired
						case result == "skipped" && i > 0:
							wantPass = !tc.full
						}
						runGate(t, tc.full, tc.containerRequired, results, wantPass)
					})
				}
			}
		})
	}
}

func TestBuildGateRejectsIncompleteBuilds(t *testing.T) {
	bash, err := exec.LookPath("bash")
	if err != nil {
		t.Skip("bash is required to exercise the GitHub Actions gate")
	}
	gate := readReleaseWorkflow(t, "release-binaries.yml").Jobs["build-gate"]
	if gate.If != "${{ always() }}" {
		t.Errorf("build-gate must run even when a build was skipped or failed, got if=%q", gate.If)
	}
	wantNeeds := []string{"binary-release-darwin", "binary-release-linux", "binary-release-windows", "coworker-deploy-parser"}
	gotNeeds := releaseJobNeeds(t, gate.Needs)
	sort.Strings(gotNeeds)
	if strings.Join(gotNeeds, ",") != strings.Join(wantNeeds, ",") {
		t.Errorf("build-gate needs = %v, want %v", gotNeeds, wantNeeds)
	}
	step := findWorkflowStep(t, gate.Steps, "Verify build results")

	// Results order: parser, linux, darwin, windows.
	run := func(t *testing.T, prerelease string, results [4]string, wantPass bool) {
		t.Helper()
		command := exec.Command(bash, "-e", "-c", strings.ReplaceAll(step.Run, "\r\n", "\n"))
		command.Env = append(os.Environ(),
			"PRERELEASE="+prerelease,
			"PARSER_RESULT="+results[0],
			"LINUX_RESULT="+results[1],
			"DARWIN_RESULT="+results[2],
			"WINDOWS_RESULT="+results[3],
		)
		output, err := command.CombinedOutput()
		if (err == nil) != wantPass {
			t.Fatalf("prerelease=%s results=%v: want pass=%t, err=%v\n%s", prerelease, results, wantPass, err, output)
		}
	}
	for _, prerelease := range []string{"true", "false", ""} {
		allGreen := [4]string{"success", "success", "success", "success"}
		run(t, prerelease, allGreen, true)
		for i, build := range []string{"parser", "linux", "darwin", "windows"} {
			for _, result := range []string{"failure", "cancelled", "skipped"} {
				t.Run(build+"/"+result+"/prerelease="+prerelease, func(t *testing.T) {
					results := allGreen
					results[i] = result
					run(t, prerelease, results, build == "darwin" && result == "skipped" && prerelease == "true")
				})
			}
		}
	}
}

// A gate that can be bypassed by continue-on-error, or a parser artifact that the release download pattern matches,
// would defeat the checks above without changing any condition they compare.
func TestReleaseGatesCannotBeBypassed(t *testing.T) {
	for _, name := range []string{"ci.yml", "release.yml", "release-binaries.yml"} {
		workflow := readReleaseWorkflow(t, name)
		for id, job := range workflow.Jobs {
			if job.ContinueOnError != nil {
				t.Errorf("%s/%s must not set continue-on-error", name, id)
			}
			for _, step := range job.Steps {
				if step.ContinueOnError != nil {
					t.Errorf("%s/%s step %q must not set continue-on-error", name, id, step.Name)
				}
			}
		}
	}

	release := readReleaseWorkflow(t, "release.yml")
	wantPermissions := map[string]map[string]string{
		"publish-release":     {"contents": "write"},
		"update-homebrew-tap": {"contents": "read"},
		"demo":                {"contents": "read", "pages": "write", "id-token": "write"},
	}
	for id, want := range wantPermissions {
		got := release.Jobs[id].Permissions
		if len(got) != len(want) {
			t.Errorf("release.yml/%s permissions = %v, want %v", id, got, want)
			continue
		}
		for scope, level := range want {
			if got[scope] != level {
				t.Errorf("release.yml/%s permissions = %v, want %v", id, got, want)
			}
		}
	}

	parser := findWorkflowStep(t, readReleaseWorkflow(t, "release-binaries.yml").Jobs["coworker-deploy-parser"].Steps, "Upload coworker deploy parser artifact")
	parserName := strings.ReplaceAll(parser.With["name"], "${{ github.ref_name }}", launcherTestTag)
	download := findWorkflowStep(t, release.Jobs["publish-release"].Steps, "Download binary package artifacts")
	pattern := strings.ReplaceAll(download.With["pattern"], "${{ github.ref_name }}", launcherTestTag)
	if matched, err := path.Match(pattern, parserName); err != nil || matched {
		t.Errorf("release download pattern %q must not match the parser artifact %q (err=%v)", pattern, parserName, err)
	}
	if parserName != "coworker-deploy-parser-"+launcherTestTag {
		t.Errorf("parser artifact name = %q; the Windows job downloads coworker-deploy-parser-<tag>", parserName)
	}
	windowsDownload := findWorkflowStep(t, readReleaseWorkflow(t, "release-binaries.yml").Jobs["binary-release-windows"].Steps, "Download coworker deploy parser")
	if windowsDownload.With["name"] != parser.With["name"] {
		t.Errorf("Windows download name %q differs from the parser upload name %q", windowsDownload.With["name"], parser.With["name"])
	}
}

func TestGateWiringMatchesJobResults(t *testing.T) {
	check := func(file, gateJob, step string, wantNeeds []string, wantEnv map[string]string) {
		t.Helper()
		gate := readReleaseWorkflow(t, file).Jobs[gateJob]
		if gate.If != "${{ always() }}" {
			t.Errorf("%s/%s must run even when a dependency was skipped or failed, got if=%q", file, gateJob, gate.If)
		}
		gotNeeds := releaseJobNeeds(t, gate.Needs)
		sort.Strings(gotNeeds)
		sort.Strings(wantNeeds)
		if strings.Join(gotNeeds, ",") != strings.Join(wantNeeds, ",") {
			t.Errorf("%s/%s needs = %v, want %v", file, gateJob, gotNeeds, wantNeeds)
		}
		env := findWorkflowStep(t, gate.Steps, step).Env
		if len(env) != len(wantEnv) {
			t.Errorf("%s/%s env = %v, want %v", file, gateJob, env, wantEnv)
		}
		for key, want := range wantEnv {
			if env[key] != want {
				t.Errorf("%s/%s env %s = %q, want %q", file, gateJob, key, env[key], want)
			}
		}
	}
	check("ci.yml", "ci-gate", "Verify CI results",
		[]string{"changes", "backend", "coworker-suites", "frontend", "container"},
		map[string]string{
			"FULL_CHECK":             "${{ github.event_name == 'workflow_dispatch' || inputs.full }}",
			"CONTAINER_REQUIRED":     "${{ github.event_name == 'workflow_dispatch' || (inputs.full && inputs.container) }}",
			"CHANGES_RESULT":         "${{ needs.changes.result }}",
			"BACKEND_RESULT":         "${{ needs.backend.result }}",
			"COWORKER_SUITES_RESULT": "${{ needs.coworker-suites.result }}",
			"FRONTEND_RESULT":        "${{ needs.frontend.result }}",
			"CONTAINER_RESULT":       "${{ needs.container.result }}",
		})
	check("release-binaries.yml", "build-gate", "Verify build results",
		[]string{"coworker-deploy-parser", "binary-release-linux", "binary-release-darwin", "binary-release-windows"},
		map[string]string{
			"PRERELEASE":     "${{ inputs.prerelease }}",
			"PARSER_RESULT":  "${{ needs.coworker-deploy-parser.result }}",
			"LINUX_RESULT":   "${{ needs.binary-release-linux.result }}",
			"DARWIN_RESULT":  "${{ needs.binary-release-darwin.result }}",
			"WINDOWS_RESULT": "${{ needs.binary-release-windows.result }}",
		})
}

// The CI backend job builds SQLite without disk flushes because its test databases are thrown away.
// A shipped binary built that way could lose data, so no other file that can feed a build may name the switch.
func TestSQLiteNoSyncStaysInTheCIBackendJob(t *testing.T) {
	root := filepath.Join("..", "..", "..")
	const ciWorkflow = ".github/workflows/ci.yml"
	// Only what git would commit: ignored local data, logs and nested checkouts are not build inputs.
	list := exec.Command("git", "ls-files", "-z", "--cached", "--others", "--exclude-standard")
	list.Dir = root
	output, err := list.Output()
	if err != nil {
		t.Fatalf("git ls-files (this test needs a git checkout): %v", err)
	}
	sawCIWorkflow := false
	for _, file := range strings.Split(string(output), "\x00") {
		name := path.Base(file)
		if file == "" || strings.HasPrefix(name, ".env") || strings.HasSuffix(name, ".md") || strings.HasSuffix(name, "_test.go") {
			continue
		}
		onDisk := filepath.Join(root, filepath.FromSlash(file))
		info, err := os.Lstat(onDisk)
		// A tracked file may be deleted in the working tree; links and nested repositories are not read.
		if os.IsNotExist(err) || (err == nil && !info.Mode().IsRegular()) {
			continue
		}
		if err != nil {
			t.Fatal(err)
		}
		content, err := os.ReadFile(onDisk)
		if err != nil {
			t.Fatal(err)
		}
		if file == ciWorkflow {
			sawCIWorkflow = true
			content = workflowWithoutJob(t, content, "backend")
		}
		if bytes.Contains(content, []byte("SQLITE_NO_SYNC")) {
			t.Errorf("%s contains SQLITE_NO_SYNC; only the backend job of ci.yml may", file)
		}
	}
	if !sawCIWorkflow {
		t.Fatalf("git ls-files did not list %s, so nothing was checked", ciWorkflow)
	}
}

func workflowWithoutJob(t *testing.T, content []byte, jobID string) []byte {
	t.Helper()
	var workflow map[string]any
	if err := yaml.Unmarshal(content, &workflow); err != nil {
		t.Fatal(err)
	}
	jobs, ok := workflow["jobs"].(map[string]any)
	if !ok || jobs[jobID] == nil {
		t.Fatalf("workflow has no %s job", jobID)
	}
	delete(jobs, jobID)
	rest, err := yaml.Marshal(workflow)
	if err != nil {
		t.Fatal(err)
	}
	return rest
}
