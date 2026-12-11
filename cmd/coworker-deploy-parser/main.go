// coworker-deploy-parser is a deployment-time-only helper that parses
// .env files, CPA service command lines, and CPA config.yaml using the same
// libraries the applications themselves use (godotenv, stdlib flag, yaml.v3).
// PowerShell install scripts invoke it and consume one JSON object on stdout.
// It is never a runtime dependency of the keeper.
package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"os"
	"sort"
	"strings"
	"unicode/utf8"

	"github.com/joho/godotenv"
	"gopkg.in/yaml.v3"
)

const (
	exitOK    = 0
	exitError = 1
	exitUsage = 2
)

func main() {
	os.Exit(run(os.Args[1:], os.Stdin, os.Stdout, os.Stderr))
}

func run(args []string, stdin io.Reader, stdout, stderr io.Writer) int {
	if len(args) == 0 {
		fmt.Fprintln(stderr, "usage: coworker-deploy-parser <dotenv|dotenv-derive|cpa-command|yaml-plugins-dir> [--file PATH]")
		return exitUsage
	}
	var err error
	switch args[0] {
	case "dotenv":
		err = cmdDotenv(args[1:], stdin, stdout, false)
	case "dotenv-derive":
		err = cmdDotenv(args[1:], stdin, stdout, true)
	case "cpa-command":
		err = cmdCpaCommand(stdin, stdout)
	case "yaml-plugins-dir":
		err = cmdYamlPluginsDir(args[1:], stdout)
	default:
		fmt.Fprintf(stderr, "unknown subcommand %q\n", args[0])
		return exitUsage
	}
	if err != nil {
		if ue, ok := err.(usageError); ok {
			fmt.Fprintln(stderr, string(ue))
			return exitUsage
		}
		// Never echo raw parser errors, file contents or command lines: they can
		// carry secret values. Categories only.
		fmt.Fprintln(stderr, "error:", errCategory(err))
		return exitError
	}
	return exitOK
}

type usageError string

func (e usageError) Error() string { return string(e) }

func errCategory(err error) string {
	type categorizer interface{ category() string }
	if c, ok := err.(categorizer); ok {
		return c.category()
	}
	return "operation failed"
}

type codedError struct {
	cat string
	msg string
}

func (e codedError) Error() string   { return e.msg }
func (e codedError) category() string { return e.cat }

func fail(cat, msg string) error { return codedError{cat: cat, msg: msg} }

func fileArg(args []string) (string, error) {
	fs := flag.NewFlagSet("file", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	path := fs.String("file", "", "input file")
	if err := fs.Parse(args); err != nil || *path == "" {
		return "", usageError("missing or invalid --file argument")
	}
	return *path, nil
}

func writeJSON(stdout io.Writer, v any) error {
	enc := json.NewEncoder(stdout)
	return enc.Encode(v)
}

// --- dotenv / dotenv-derive ---

func readDotenv(path string) (map[string]string, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, fail("env-file-unreadable", err.Error())
	}
	if !utf8.Valid(data) {
		return nil, fail("env-file-invalid-utf8", "not valid UTF-8")
	}
	entries, err := godotenv.UnmarshalBytes(data)
	if err != nil {
		return nil, fail("env-file-parse", "dotenv parse failed")
	}
	return entries, nil
}

func cmdDotenv(args []string, stdin io.Reader, stdout io.Writer, derive bool) error {
	path, err := fileArg(args)
	if err != nil {
		return err
	}
	entries, err := readDotenv(path)
	if err != nil {
		return err
	}
	if !derive {
		keys := sortedKeys(entries)
		type kv struct {
			Key   string `json:"key"`
			Value string `json:"value"`
		}
		out := struct {
			Entries []kv `json:"entries"`
		}{Entries: make([]kv, 0, len(keys))}
		for _, k := range keys {
			out.Entries = append(out.Entries, kv{Key: k, Value: entries[k]})
		}
		return writeJSON(stdout, out)
	}
	return deriveEnv(entries, stdin, stdout)
}

func sortedKeys(m map[string]string) []string {
	keys := make([]string, 0, len(m))
	for k := range m {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	return keys
}

type deriveRequest struct {
	Overrides    map[string]string `json:"overrides"`
	CoworkerOnly map[string]string `json:"coworkerOnly"`
}

func deriveEnv(entries map[string]string, stdin io.Reader, stdout io.Writer) error {
	body, err := io.ReadAll(stdin)
	if err != nil {
		return fail("stdin-unreadable", err.Error())
	}
	var req deriveRequest
	if len(strings.TrimSpace(string(body))) == 0 {
		return usageError("dotenv-derive requires a JSON request on stdin")
	}
	dec := json.NewDecoder(strings.NewReader(string(body)))
	// A typo in a request field must not silently no-op the merge with exit 0.
	dec.DisallowUnknownFields()
	if err := dec.Decode(&req); err != nil {
		return usageError("invalid request JSON on stdin (unknown or malformed field)")
	}

	// Windows env vars are case-insensitive: two source keys differing only by
	// case make the runtime value nondeterministic. Refuse before any merge.
	seen := map[string]string{}
	for k := range entries {
		lk := strings.ToLower(k)
		if prev, clash := seen[lk]; clash && prev != k {
			return fail("env-key-case-collision", "case-colliding keys in source env")
		}
		seen[lk] = k
	}

	// Merge: canonical-case overrides replace any differently cased source
	// spelling of the same key; coworker-only keys overwrite likewise but are
	// not "inherited".
	final := map[string]string{}
	caseIndex := map[string]string{} // lower -> surviving key in final
	for k, v := range entries {
		final[k] = v
		caseIndex[strings.ToLower(k)] = k
	}
	inherited := map[string]bool{}
	for k := range entries {
		inherited[k] = true
	}
	// apply merges one key table: a differently cased source spelling of the
	// same key is evicted (Windows env vars are case-insensitive, so keeping
	// both would make the effective value nondeterministic), and the surviving
	// key is no longer reported as inherited because its value is replaced.
	apply := func(m map[string]string) {
		for k, v := range m {
			lk := strings.ToLower(k)
			if existing, ok := caseIndex[lk]; ok && existing != k {
				delete(final, existing)
				delete(inherited, existing)
			}
			delete(inherited, k)
			final[k] = v
			caseIndex[lk] = k
		}
	}
	// Go map iteration order is random: two case-colliding keys inside ONE
	// request table would evict each other nondeterministically and the emitted
	// env would differ run to run. Refuse instead of guessing.
	for _, table := range []map[string]string{req.Overrides, req.CoworkerOnly} {
		seenInTable := map[string]string{}
		for k := range table {
			lk := strings.ToLower(k)
			if prior, dup := seenInTable[lk]; dup && prior != k {
				return fail("env-key-case-collision", "case-colliding keys within one override table")
			}
			seenInTable[lk] = k
		}
	}
	apply(req.Overrides)
	apply(req.CoworkerOnly)

	text, err := emitDotenv(final)
	if err != nil {
		return err
	}
	inheritedKeys := make([]string, 0, len(inherited))
	for k := range inherited {
		inheritedKeys = append(inheritedKeys, k)
	}
	sort.Strings(inheritedKeys)
	out := struct {
		Text          string   `json:"text"`
		InheritedKeys []string `json:"inheritedKeys"`
	}{Text: text, InheritedKeys: inheritedKeys}
	return writeJSON(stdout, out)
}

// emitDotenv renders key/value pairs as dotenv text and proves correctness by
// reparsing: each value tries single-quoted then escaped double-quoted
// spelling, accepting the first candidate godotenv round-trips exactly. The
// whole document is reparsed and compared before return — a value that cannot
// round-trip is a loud failure, never a silent rewrite.
func emitDotenv(final map[string]string) (string, error) {
	for k, v := range final {
		if strings.ContainsRune(k, '\x00') || strings.ContainsRune(v, '\x00') {
			return "", fail("env-value-nul", "NUL byte in key or value")
		}
	}
	keys := sortedKeys(final)
	lines := make([]string, 0, len(keys))
	for _, k := range keys {
		// No key pre-validation: godotenv accepts dotted and lowercase keys,
		// and the whole-document reparse below is the only authority on what
		// is representable. A spelling that does not round-trip fails there.
		line, err := emitEntry(k, final[k])
		if err != nil {
			return "", err
		}
		lines = append(lines, line)
	}
	text := strings.Join(lines, "\n") + "\n"
	reparsed, err := godotenv.UnmarshalBytes([]byte(text))
	if err != nil {
		return "", fail("env-emission-roundtrip", "emitted document does not reparse")
	}
	if len(reparsed) != len(final) {
		return "", fail("env-emission-roundtrip", "reparse key count mismatch")
	}
	for k, v := range final {
		if rv, ok := reparsed[k]; !ok || rv != v {
			return "", fail("env-emission-roundtrip", "reparse value mismatch")
		}
	}
	return text, nil
}

func emitEntry(key, value string) (string, error) {
	single := key + "='" + value + "'"
	if !strings.ContainsRune(value, '\'') {
		if roundTrips(single, key, value) {
			return single, nil
		}
	}
	var b strings.Builder
	b.WriteString(key)
	b.WriteString("=\"")
	for _, r := range value {
		switch r {
		case '\\':
			b.WriteString("\\\\")
		case '"':
			b.WriteString("\\\"")
		case '$':
			b.WriteString("\\$")
		case '\n':
			b.WriteString("\\n")
		case '\r':
			b.WriteString("\\r")
		default:
			b.WriteRune(r)
		}
	}
	b.WriteString("\"")
	double := b.String()
	if roundTrips(double, key, value) {
		return double, nil
	}
	// Bare spelling last: godotenv cannot express a trailing backslash inside
	// either quote form (the end quote reads as escaped), but the same bytes
	// round-trip bare — Windows paths depend on this. Round-trip is the only
	// authority: if bare reparses byte-exactly, it is a correct emission.
	bare := key + "=" + value
	if roundTrips(bare, key, value) {
		return bare, nil
	}
	return "", fail("env-value-unrepresentable", "value cannot be emitted losslessly")
}

func roundTrips(line, key, value string) bool {
	m, err := godotenv.UnmarshalBytes([]byte(line + "\n"))
	if err != nil {
		return false
	}
	v, ok := m[key]
	return ok && v == value && len(m) == 1
}

// --- cpa-command ---

// cpaBoolFlags / cpaValueFlags mirror CPA's built-in CLI flags. stdlib flag
// gives exact consumption semantics for free: bool flags never eat the next
// token, value flags always do, unknown flags are an error, a positional or
// "--" terminates parsing.
var cpaBoolFlags = []string{
	"codex-login", "codex-device-login", "claude-login", "no-browser",
	"antigravity-login", "kimi-login", "kimi-ai-login", "xai-login",
	"copilot-login", "devin-login", "meta-login", "discover", "discover-json",
	"home-disable-cluster-discovery", "tui", "standalone", "local-model",
}

var cpaValueFlags = []string{
	"config", "oauth-callback-port", "login-proxy", "discover-timeout",
	"discover-service-type", "discover-include", "discover-exclude",
	"vertex-import", "vertex-import-prefix", "siwc-bind", "password",
	"home-jwt", "management-base-url",
}

func parseCpaArgv(argv []string) (exe, config string, err error) {
	if len(argv) == 0 {
		return "", "", fail("argv-empty", "empty argv")
	}
	fs := flag.NewFlagSet("cpa", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	bools := map[string]*bool{}
	for _, name := range cpaBoolFlags {
		bools[name] = fs.Bool(name, false, "")
	}
	values := map[string]*string{}
	for _, name := range cpaValueFlags {
		values[name] = fs.String(name, "", "")
	}
	if err := fs.Parse(argv[1:]); err != nil {
		return "", "", fail("cpa-command-unsupported", "command line uses flags outside the supported CPA set")
	}
	return argv[0], *values["config"], nil
}

func cmdCpaCommand(stdin io.Reader, stdout io.Writer) error {
	body, err := io.ReadAll(stdin)
	if err != nil {
		return fail("stdin-unreadable", err.Error())
	}
	var req struct {
		CommandLine string `json:"commandLine"`
	}
	if err := json.Unmarshal(body, &req); err != nil {
		return usageError("invalid request JSON on stdin")
	}
	if req.CommandLine == "" {
		return usageError("commandLine is required")
	}
	argv, err := decomposeCommandLine(req.CommandLine)
	if err != nil {
		return err
	}
	exe, config, err := parseCpaArgv(argv)
	if err != nil {
		return err
	}
	out := struct {
		Executable string  `json:"executable"`
		Config     *string `json:"config"`
	}{Executable: exe}
	if config != "" {
		out.Config = &config
	}
	return writeJSON(stdout, out)
}

// --- yaml-plugins-dir ---

func cmdYamlPluginsDir(args []string, stdout io.Writer) error {
	path, err := fileArg(args)
	if err != nil {
		return err
	}
	data, err := os.ReadFile(path)
	if err != nil {
		return fail("config-unreadable", err.Error())
	}
	var cfg struct {
		Plugins struct {
			Dir string `yaml:"dir"`
		} `yaml:"plugins"`
	}
	if err := yaml.Unmarshal(data, &cfg); err != nil {
		return fail("config-parse", "yaml parse failed")
	}
	out := struct {
		Dir string `json:"dir"`
	}{Dir: cfg.Plugins.Dir}
	return writeJSON(stdout, out)
}
