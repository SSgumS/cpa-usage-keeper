package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// runHelper invokes run() with the given args and stdin, capturing stdout/stderr.
func runHelper(t *testing.T, args []string, stdin string) (code int, out, errOut string) {
	t.Helper()
	var outBuf, errBuf strings.Builder
	code = run(args, strings.NewReader(stdin), &outBuf, &errBuf)
	return code, outBuf.String(), errBuf.String()
}

func writeTemp(t *testing.T, content string) string {
	t.Helper()
	p := filepath.Join(t.TempDir(), "input.env")
	if err := os.WriteFile(p, []byte(content), 0o600); err != nil {
		t.Fatal(err)
	}
	return p
}

type entriesOut struct {
	Entries []struct {
		Key   string `json:"key"`
		Value string `json:"value"`
	} `json:"entries"`
}

func TestDotenvBasic(t *testing.T) {
	f := writeTemp(t, "APP_PORT=8318\nTZ=UTC\n")
	code, out, _ := runHelper(t, []string{"dotenv", "--file", f}, "")
	if code != 0 {
		t.Fatalf("exit %d", code)
	}
	var r entriesOut
	if err := json.Unmarshal([]byte(out), &r); err != nil {
		t.Fatalf("bad json: %v", err)
	}
	if len(r.Entries) != 2 {
		t.Fatalf("want 2 entries, got %d", len(r.Entries))
	}
	// deterministic sorted order
	if r.Entries[0].Key != "APP_PORT" || r.Entries[0].Value != "8318" {
		t.Errorf("entries[0] = %+v", r.Entries[0])
	}
	if r.Entries[1].Key != "TZ" || r.Entries[1].Value != "UTC" {
		t.Errorf("entries[1] = %+v", r.Entries[1])
	}
}

func TestDotenvInvalidUTF8Rejected(t *testing.T) {
	p := filepath.Join(t.TempDir(), "bad.env")
	if err := os.WriteFile(p, []byte{'A', '=', 0xff, 0xfe}, 0o600); err != nil {
		t.Fatal(err)
	}
	code, out, _ := runHelper(t, []string{"dotenv", "--file", p}, "")
	if code != 1 {
		t.Fatalf("want exit 1, got %d", code)
	}
	if out != "" {
		t.Error("stdout must be empty on error")
	}
}

func TestDotenvMissingFile(t *testing.T) {
	code, out, _ := runHelper(t, []string{"dotenv", "--file", "/nonexistent/x.env"}, "")
	if code != 1 || out != "" {
		t.Fatalf("want exit 1 empty stdout, got %d %q", code, out)
	}
}

func TestUsageErrorExit2(t *testing.T) {
	code, _, _ := runHelper(t, []string{"bogus"}, "")
	if code != 2 {
		t.Fatalf("want exit 2, got %d", code)
	}
	code, _, _ = runHelper(t, []string{"dotenv"}, "")
	if code != 2 {
		t.Fatalf("want exit 2 for missing --file, got %d", code)
	}
}

type deriveOut struct {
	Text          string   `json:"text"`
	InheritedKeys []string `json:"inheritedKeys"`
}

func derive(t *testing.T, envContent, stdinJSON string) (int, deriveOut, string) {
	t.Helper()
	f := writeTemp(t, envContent)
	code, out, errOut := runHelper(t, []string{"dotenv-derive", "--file", f}, stdinJSON)
	var r deriveOut
	if code == 0 {
		if err := json.Unmarshal([]byte(out), &r); err != nil {
			t.Fatalf("bad json: %v", err)
		}
	}
	return code, r, errOut
}

func TestDeriveNumericStringPasswordRoundTrips(t *testing.T) {
	// godotenv.Marshal alone would turn 00123 into 123; the emitter must not.
	code, r, _ := derive(t, "APP_PORT=8318\n", `{"overrides":{"LOGIN_PASSWORD":"00123"},"coworkerOnly":{}}`)
	if code != 0 {
		t.Fatalf("exit %d", code)
	}
	if !strings.Contains(r.Text, "00123") {
		t.Fatalf("text lost leading zeros: %q", r.Text)
	}
}

func TestDerivePunctuationPasswordRoundTrips(t *testing.T) {
	pw := `p@$$"w'or\d ` + "\n"
	code, r, errOut := derive(t, "A=1\n", `{"overrides":{"LOGIN_PASSWORD":`+jsonString(pw)+`},"coworkerOnly":{}}`)
	if code != 0 {
		t.Fatalf("exit %d (%s) — password with quotes/dollars/backslash/LF must round-trip or fail loudly", code, errOut)
	}
	if !strings.Contains(r.Text, "LOGIN_PASSWORD") {
		t.Fatalf("missing key in %q", r.Text)
	}
}

func jsonString(s string) string {
	b, _ := json.Marshal(s)
	return string(b)
}

func TestDeriveCaseCollisionRejected(t *testing.T) {
	code, _, _ := derive(t, "APP_PORT=1\napp_port=2\n", `{"overrides":{},"coworkerOnly":{}}`)
	if code != 1 {
		t.Fatalf("want exit 1 on case-colliding keys, got %d", code)
	}
}

func TestDeriveOverrideReplacesDifferentlyCasedInput(t *testing.T) {
	code, r, _ := derive(t, "app_port=8318\nTZ=UTC\n", `{"overrides":{"APP_PORT":"8319"},"coworkerOnly":{}}`)
	if code != 0 {
		t.Fatalf("exit %d", code)
	}
	if strings.Contains(r.Text, "app_port") {
		t.Errorf("lowercase spelling survived: %q", r.Text)
	}
	if !strings.Contains(r.Text, "APP_PORT") {
		t.Errorf("canonical override missing: %q", r.Text)
	}
	// TZ retained untouched
	if !strings.Contains(r.Text, "TZ") {
		t.Errorf("TZ dropped: %q", r.Text)
	}
	// inheritedKeys names retained source keys — TZ yes, app_port no (overridden)
	foundTZ := false
	for _, k := range r.InheritedKeys {
		if k == "TZ" {
			foundTZ = true
		}
		if strings.EqualFold(k, "app_port") {
			t.Errorf("overridden key listed as inherited: %v", r.InheritedKeys)
		}
	}
	if !foundTZ {
		t.Errorf("TZ not in inheritedKeys: %v", r.InheritedKeys)
	}
}

func TestDeriveCoworkerOnlyOverwriteNotInherited(t *testing.T) {
	code, r, _ := derive(t, "SYNC_INTERVAL=99s\nA=1\n", `{"overrides":{},"coworkerOnly":{"SYNC_INTERVAL":"60s"}}`)
	if code != 0 {
		t.Fatalf("exit %d", code)
	}
	if !strings.Contains(r.Text, "60s") || strings.Contains(r.Text, "99s") {
		t.Errorf("coworkerOnly did not overwrite: %q", r.Text)
	}
	for _, k := range r.InheritedKeys {
		if strings.EqualFold(k, "SYNC_INTERVAL") {
			t.Errorf("overwritten key listed as inherited: %v", r.InheritedKeys)
		}
	}
}

func TestDeriveEmptyDocumentEmissionRoundTrips(t *testing.T) {
	code, r, _ := derive(t, "A=1\n", `{"overrides":{"EMPTY_KEY":""},"coworkerOnly":{}}`)
	if code != 0 {
		t.Fatalf("exit %d — empty value must round-trip", code)
	}
	_ = r
}

func TestDeriveNULRejected(t *testing.T) {
	// NUL arrives via JSON escape, not a raw byte (raw control chars are invalid JSON).
	code, _, _ := derive(t, "A=1\n", `{"overrides":{"K":"`+"\\u0000"+`"},"coworkerOnly":{}}`)
	if code != 1 {
		t.Fatalf("want exit 1 for NUL value, got %d", code)
	}
}

func TestDeriveUnicodeValue(t *testing.T) {
	code, _, errOut := derive(t, "A=1\n", `{"overrides":{"MOTD":"سلام"},"coworkerOnly":{}}`)
	if code != 0 {
		t.Fatalf("exit %d (%s) — unicode must round-trip", code, errOut)
	}
}

func TestYamlPluginsDirBlock(t *testing.T) {
	p := filepath.Join(t.TempDir(), "config.yaml")
	os.WriteFile(p, []byte("plugins:\n  dir: /live/plugins\nport: 8317\n"), 0o600)
	code, out, _ := runHelper(t, []string{"yaml-plugins-dir", "--file", p}, "")
	if code != 0 {
		t.Fatalf("exit %d", code)
	}
	var r struct {
		Dir string `json:"dir"`
	}
	json.Unmarshal([]byte(out), &r)
	if r.Dir != "/live/plugins" {
		t.Errorf("dir = %q", r.Dir)
	}
}

func TestYamlPluginsDirFlowAndComma(t *testing.T) {
	p := filepath.Join(t.TempDir(), "config.yaml")
	// Single-quoted YAML scalar: backslashes are literal, and a comma inside
	// flow mapping is exactly the case the regex parser mangled.
	os.WriteFile(p, []byte(`plugins: {dir: 'C:\weird,path\plugins'}`+"\n"), 0o600)
	code, out, _ := runHelper(t, []string{"yaml-plugins-dir", "--file", p}, "")
	if code != 0 {
		t.Fatalf("exit %d", code)
	}
	var r struct {
		Dir string `json:"dir"`
	}
	json.Unmarshal([]byte(out), &r)
	if r.Dir != `C:\weird,path\plugins` {
		t.Errorf("dir = %q", r.Dir)
	}
}

func TestYamlPluginsDirNestedDecoyIgnored(t *testing.T) {
	p := filepath.Join(t.TempDir(), "config.yaml")
	os.WriteFile(p, []byte("server:\n  dir: /decoy\nplugins:\n  dir: /real\n"), 0o600)
	code, out, _ := runHelper(t, []string{"yaml-plugins-dir", "--file", p}, "")
	if code != 0 {
		t.Fatalf("exit %d", code)
	}
	var r struct {
		Dir string `json:"dir"`
	}
	json.Unmarshal([]byte(out), &r)
	if r.Dir != "/real" {
		t.Errorf("dir = %q", r.Dir)
	}
}

func TestYamlPluginsDirAbsent(t *testing.T) {
	p := filepath.Join(t.TempDir(), "config.yaml")
	os.WriteFile(p, []byte("port: 8317\n"), 0o600)
	code, out, _ := runHelper(t, []string{"yaml-plugins-dir", "--file", p}, "")
	if code != 0 {
		t.Fatalf("exit %d", code)
	}
	var r struct {
		Dir string `json:"dir"`
	}
	json.Unmarshal([]byte(out), &r)
	if r.Dir != "" {
		t.Errorf("want empty dir, got %q", r.Dir)
	}
}

func TestYamlInvalid(t *testing.T) {
	p := filepath.Join(t.TempDir(), "config.yaml")
	os.WriteFile(p, []byte("plugins:\n  dir: [unclosed\n"), 0o600)
	code, out, _ := runHelper(t, []string{"yaml-plugins-dir", "--file", p}, "")
	if code != 1 || out != "" {
		t.Fatalf("want exit 1 empty stdout, got %d %q", code, out)
	}
}

// --- cpa-command flag layer (pure []string, testable on Linux) ---

func TestCpaArgvConfigForms(t *testing.T) {
	for _, tc := range []struct {
		name string
		argv []string
		want string
	}{
		{"separate", []string{"cpa.exe", "-config", `C:\cpa\config.yaml`}, `C:\cpa\config.yaml`},
		{"double-dash separate", []string{"cpa.exe", "--config", `C:\cpa\config.yaml`}, `C:\cpa\config.yaml`},
		{"equals", []string{"cpa.exe", `-config=C:\cpa\c.yaml`}, `C:\cpa\c.yaml`},
		{"double-dash equals", []string{"cpa.exe", "--config=x.yaml"}, "x.yaml"},
		{"absent", []string{"cpa.exe", "-tui"}, ""},
		{"bool does not consume next", []string{"cpa.exe", "--no-browser", "-config", "x"}, "x"},
		{"value flag consumes dash-leading", []string{"cpa.exe", "--password", "--config", "x"}, ""},
		{"positional stops parsing", []string{"cpa.exe", "pos", "-config", "x"}, ""},
		{"dashdash terminates", []string{"cpa.exe", "--", "-config", "x"}, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			exe, cfg, err := parseCpaArgv(tc.argv)
			if err != nil {
				t.Fatalf("err %v", err)
			}
			if exe != "cpa.exe" {
				t.Errorf("exe = %q", exe)
			}
			if cfg != tc.want {
				t.Errorf("config = %q, want %q", cfg, tc.want)
			}
		})
	}
}

func TestCpaArgvUnknownFlagErrors(t *testing.T) {
	_, _, err := parseCpaArgv([]string{"cpa.exe", "--bogus-flag", "1"})
	if err == nil {
		t.Fatal("unknown flag must error — the process cannot be running supported CPA")
	}
}

func TestCpaArgvEmpty(t *testing.T) {
	_, _, err := parseCpaArgv(nil)
	if err == nil {
		t.Fatal("empty argv must error")
	}
}

func TestDotenvDottedKeysAccepted(t *testing.T) {
	// godotenv accepts dotted and lowercase keys; the emitter must not reject
	// what the library it wraps accepts (QC round 2, finding 13).
	code, r, errOut := derive(t, "app.name=dotted\nA=1\n", `{"overrides":{},"coworkerOnly":{}}`)
	if code != 0 {
		t.Fatalf("exit %d (%s) — dotted key must survive emission", code, errOut)
	}
	if !strings.Contains(r.Text, "app.name='dotted'") {
		t.Errorf("dotted key missing from emission: %q", r.Text)
	}
}

func TestDeriveUnknownFieldRejected(t *testing.T) {
	code, _, _ := derive(t, "A=1\n", `{"overrides":{},"coworkerOnly":{},"typo":1}`)
	if code != 2 {
		t.Fatalf("want exit 2 on unknown request field, got %d", code)
	}
}

func TestDeriveIntraTableCaseCollisionRejected(t *testing.T) {
	code, _, _ := derive(t, "A=1\n", `{"overrides":{"APP_PORT":"1","app_port":"2"},"coworkerOnly":{}}`)
	if code != 1 {
		t.Fatalf("want exit 1 for case-colliding keys within one table, got %d", code)
	}
}

func TestDeriveTrailingBackslashRoundTrips(t *testing.T) {
	// godotenv cannot close a quote after a backslash — but the same bytes
	// round-trip bare. Windows paths depend on this (QC round 6).
	code, _, errOut := derive(t, "A=1\n", `{"overrides":{"DATA_DIR":"C:\\data\\"},"coworkerOnly":{}}`)
	if code != 0 {
		t.Fatalf("exit %d (%s) — trailing backslash must round-trip via bare spelling", code, errOut)
	}
}
