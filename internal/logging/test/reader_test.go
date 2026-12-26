package logging

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"cpa-usage-keeper/internal/config"
	"cpa-usage-keeper/internal/logging"
)

const (
	dayOne = "2026-12-25"
	dayTwo = "2026-12-26"
)

func readerFor(dir string) *logging.Reader {
	return logging.NewReader(config.Config{
		LogFileEnabled:        true,
		LogDir:                dir,
		CPAManagementKey:      "fixture-management-key",
		LoginPassword:         "fixture login password",
		CreditManagerAdminKey: "fixture-admin-key",
	})
}

func logPath(dir, date string) string {
	return filepath.Join(dir, "cpa-usage-keeper-"+date+".log")
}

func logLine(level, message string) string {
	return fmt.Sprintf("2026-12-26T10:00:00Z | %-5s | %s\n", level, message)
}

func appendLog(t testing.TB, path, content string) {
	t.Helper()
	file, err := os.OpenFile(path, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o600)
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	if _, err := file.WriteString(content); err != nil {
		t.Fatal(err)
	}
}

func numbered(from, to int) string {
	var content strings.Builder
	for i := from; i <= to; i++ {
		content.WriteString(logLine("info", fmt.Sprintf("m%d", i)))
	}
	return content.String()
}

func read(t *testing.T, reader *logging.Reader, query logging.Query) logging.Page {
	t.Helper()
	if query.Limit == 0 {
		query.Limit = 200
	}
	page, err := reader.Read(query)
	if err != nil {
		t.Fatalf("Read(%+v): %v", query, err)
	}
	return page
}

func texts(page logging.Page) string {
	values := make([]string, 0, len(page.Lines))
	for _, line := range page.Lines {
		values = append(values, line.Text)
	}
	return strings.Join(values, ",")
}

func wantTexts(t *testing.T, page logging.Page, want string) {
	t.Helper()
	if got := texts(page); got != want {
		t.Fatalf("lines = %q, want %q", got, want)
	}
}

func TestReaderPagesNewestThenOlderAcrossDays(t *testing.T) {
	dir := t.TempDir()
	appendLog(t, logPath(dir, dayOne), numbered(1, 3))
	appendLog(t, logPath(dir, dayTwo), numbered(4, 6))
	reader := readerFor(dir)

	page := read(t, reader, logging.Query{Limit: 2})
	wantTexts(t, page, "m5,m6")
	if page.State != "ok" || page.Older == nil || page.Lines[0].Level != "info" || page.Lines[0].Time != "2026-12-26T10:00:00Z" || !strings.HasPrefix(page.Lines[0].At, dayTwo+":") {
		t.Fatalf("page = %+v", page)
	}
	page = read(t, reader, logging.Query{Limit: 2, Before: *page.Older})
	wantTexts(t, page, "m3,m4")
	page = read(t, reader, logging.Query{Limit: 2, Before: *page.Older})
	wantTexts(t, page, "m1,m2")
	if page.Older != nil {
		t.Fatalf("older = %q, want none", *page.Older)
	}
}

func TestReaderFollowsAcrossMidnight(t *testing.T) {
	dir := t.TempDir()
	appendLog(t, logPath(dir, dayOne), numbered(1, 1))
	reader := readerFor(dir)

	// No file for today yet.
	first := read(t, reader, logging.Query{})
	wantTexts(t, first, "m1")
	idle := read(t, reader, logging.Query{After: first.Newer})
	wantTexts(t, idle, "")
	if idle.Reset || idle.More || idle.Newer != first.Newer {
		t.Fatalf("idle = %+v", idle)
	}

	appendLog(t, logPath(dir, dayOne), numbered(2, 2))
	appendLog(t, logPath(dir, dayTwo), numbered(3, 3))
	next := read(t, reader, logging.Query{After: idle.Newer})
	wantTexts(t, next, "m2,m3")
	if !strings.HasPrefix(next.Newer, dayTwo+":") {
		t.Fatalf("newer = %q", next.Newer)
	}
}

func TestReaderReportsMoreWhenFollowingExceedsLimit(t *testing.T) {
	dir := t.TempDir()
	appendLog(t, logPath(dir, dayTwo), numbered(1, 1))
	reader := readerFor(dir)
	first := read(t, reader, logging.Query{})
	appendLog(t, logPath(dir, dayTwo), numbered(2, 4))

	page := read(t, reader, logging.Query{After: first.Newer, Limit: 2})
	wantTexts(t, page, "m2,m3")
	if !page.More {
		t.Fatal("more = false")
	}
	page = read(t, reader, logging.Query{After: page.Newer, Limit: 2})
	wantTexts(t, page, "m4")
	if page.More {
		t.Fatal("more = true at the end")
	}
}

func TestReaderHoldsBackHalfWrittenLine(t *testing.T) {
	dir := t.TempDir()
	path := logPath(dir, dayTwo)
	appendLog(t, path, numbered(1, 1)+"2026-12-26T10:00:00Z | info  | hal")
	reader := readerFor(dir)

	first := read(t, reader, logging.Query{})
	wantTexts(t, first, "m1")
	wantTexts(t, read(t, reader, logging.Query{After: first.Newer}), "")
	appendLog(t, path, "f\n")
	next := read(t, reader, logging.Query{After: first.Newer})
	wantTexts(t, next, "half")
	wantTexts(t, read(t, reader, logging.Query{After: next.Newer}), "")

	// A finished file releases its unterminated tail.
	appendLog(t, path, "tail")
	appendLog(t, logPath(dir, "2026-12-27"), numbered(2, 2))
	wantTexts(t, read(t, reader, logging.Query{After: next.Newer}), "tail,m2")
	wantTexts(t, read(t, reader, logging.Query{}), "m1,half,tail,m2")
}

func TestReaderHandlesDeletedFilesAndOffsetsPastTheEnd(t *testing.T) {
	dir := t.TempDir()
	appendLog(t, logPath(dir, "2026-12-24"), numbered(1, 1))
	appendLog(t, logPath(dir, dayOne), numbered(2, 2))
	appendLog(t, logPath(dir, dayTwo), numbered(3, 3))
	reader := readerFor(dir)
	page := read(t, reader, logging.Query{Limit: 2})
	if err := os.Remove(logPath(dir, dayOne)); err != nil {
		t.Fatal(err)
	}

	older := read(t, reader, logging.Query{Before: dayOne + ":10"})
	wantTexts(t, older, "m1")
	if older.Older != nil {
		t.Fatalf("older = %q", *older.Older)
	}
	for _, position := range []string{dayOne + ":0", dayTwo + ":9999"} {
		reset := read(t, reader, logging.Query{After: position})
		if !reset.Reset || texts(reset) != "m1,m3" || reset.Newer != page.Newer || reset.Older != nil {
			t.Fatalf("after %s = %+v", position, reset)
		}
	}
}

func TestReaderTruncatesOversizedLines(t *testing.T) {
	dir := t.TempDir()
	appendLog(t, logPath(dir, dayTwo), logLine("info", strings.Repeat("x", 100<<10))+numbered(1, 1))
	reader := readerFor(dir)

	page := read(t, reader, logging.Query{})
	if len(page.Lines) != 2 || !page.Lines[0].Truncated || len(page.Lines[0].Text) > 8<<10 || page.Lines[1].Truncated {
		t.Fatalf("lines = %d, first = %d bytes", len(page.Lines), len(page.Lines[0].Text))
	}
}

func TestReaderContinuesAfterAnExhaustedScanBudget(t *testing.T) {
	dir := t.TempDir()
	filler := strings.Repeat(logLine("info", strings.Repeat("f", 1000)), 9000) // about 9 MiB
	appendLog(t, logPath(dir, dayTwo), logLine("error", "first")+filler+logLine("error", "last"))
	reader := readerFor(dir)

	page := read(t, reader, logging.Query{Level: "error"})
	wantTexts(t, page, "last")
	found := ""
	for requests := 0; page.Older != nil; requests++ {
		if requests > 5 {
			t.Fatal("older never ends")
		}
		page = read(t, reader, logging.Query{Level: "error", Before: *page.Older})
		found += texts(page)
	}
	if found != "first" {
		t.Fatalf("found = %q", found)
	}

	forward := read(t, reader, logging.Query{Level: "error", After: dayTwo + ":0"})
	wantTexts(t, forward, "first")
	for requests := 0; forward.More; requests++ {
		if requests > 5 {
			t.Fatal("more never ends")
		}
		forward = read(t, reader, logging.Query{Level: "error", After: forward.Newer})
	}
	wantTexts(t, forward, "last")
}

func TestReaderPassesALineLongerThanTheScanBudget(t *testing.T) {
	dir := t.TempDir()
	appendLog(t, logPath(dir, dayTwo), numbered(1, 1)+logLine("info", strings.Repeat("g", 9<<20))+numbered(2, 2))
	reader := readerFor(dir)

	page := read(t, reader, logging.Query{})
	seen := texts(page)
	for requests := 0; page.Older != nil; requests++ {
		if requests > 5 {
			t.Fatal("older never ends")
		}
		page = read(t, reader, logging.Query{Before: *page.Older})
		seen = texts(page) + "," + seen
	}
	if !strings.Contains(seen, "m1,") || !strings.Contains(seen, "m2") || !strings.Contains(seen, "gggg") {
		t.Fatalf("seen %d bytes", len(seen))
	}

	forward := read(t, reader, logging.Query{After: dayTwo + ":0"})
	seen = texts(forward)
	for requests := 0; forward.More; requests++ {
		if requests > 5 {
			t.Fatal("more never ends")
		}
		forward = read(t, reader, logging.Query{After: forward.Newer})
		seen += "," + texts(forward)
	}
	if !strings.HasPrefix(seen, "m1,") || !strings.HasSuffix(seen, ",m2") {
		t.Fatalf("seen %d bytes", len(seen))
	}
}

func TestReaderFiltersByLevelAndKeepsUnreadableLines(t *testing.T) {
	dir := t.TempDir()
	appendLog(t, logPath(dir, dayTwo), logLine("info", "i")+logLine("warn", "w")+logLine("error", "e")+logLine("fatal", "f")+"goroutine 1\n")
	reader := readerFor(dir)

	wantTexts(t, read(t, reader, logging.Query{Level: "warn"}), "w,e,f,goroutine 1")
	wantTexts(t, read(t, reader, logging.Query{Level: "error"}), "e,f,goroutine 1")
}

func TestReaderReadsOnlyDatedRegularLogFiles(t *testing.T) {
	root := t.TempDir()
	dir := filepath.Join(root, "logs")
	if err := os.Mkdir(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	outside := filepath.Join(root, "outside.log")
	appendLog(t, outside, numbered(90, 90))
	if err := os.Symlink(outside, logPath(dir, dayTwo)); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{
		"cpa-usage-keeper-error-2026-12-26.log", "winsw.out.log", "winsw.wrapper.log",
		"cpa-usage-keeper-2026-13-45.log", "cpa-usage-keeper-2026-12-26.log.bak",
	} {
		appendLog(t, filepath.Join(dir, name), numbered(91, 91))
	}
	if err := os.Mkdir(logPath(dir, "2026-12-23"), 0o700); err != nil {
		t.Fatal(err)
	}
	reader := readerFor(dir)

	if page := read(t, reader, logging.Query{}); page.State != "empty" || len(page.Lines) != 0 {
		t.Fatalf("page = %+v", page)
	}
	appendLog(t, logPath(dir, dayOne), numbered(1, 1))
	wantTexts(t, read(t, reader, logging.Query{}), "m1")
	for _, position := range []string{"../outside.log:0", "2026-13-45:0", "2026-12-26", "2026-12-26:-1", "2026-12-26:x", "../2026-12-26:0"} {
		for _, query := range []logging.Query{{Before: position, Limit: 1}, {After: position, Limit: 1}} {
			if _, err := reader.Read(query); !errors.Is(err, logging.ErrBadPosition) {
				t.Fatalf("Read(%+v) error = %v", query, err)
			}
		}
	}
}

func TestReaderStates(t *testing.T) {
	dir := t.TempDir()
	if page := read(t, logging.NewReader(config.Config{LogDir: dir}), logging.Query{}); page.State != "disabled" {
		t.Fatalf("state = %q", page.State)
	}
	if page := read(t, readerFor(filepath.Join(dir, "missing")), logging.Query{}); page.State != "empty" {
		t.Fatalf("state = %q", page.State)
	}
	file := filepath.Join(dir, "file")
	appendLog(t, file, "x")
	if _, err := readerFor(file).Read(logging.Query{Limit: 1}); !errors.Is(err, logging.ErrUnavailable) {
		t.Fatalf("error = %v", err)
	}
}

func TestReaderMasksSecrets(t *testing.T) {
	dir := t.TempDir()
	messages := []string{
		"key fixture-management-key and fixture-admin-key",
		`login | pw="fixture login password"`,
		"Authorization: Bearer abcdefgh.ijklmnop",
		"keys sk-abcdefgh123456 tk-kid1-secretvalue99",
		"jwt eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxIn0.c2lnbmF0dXJl",
		"dial https://user:urlpassvalue@example.com/v1",
		`password=hunterhunter client_secret: "two words" api_key=plainvalue123`,
		"visible someone@example.com /var/lib/keeper request_id=ab12cd input_tokens=42 task-runner",
	}
	var content strings.Builder
	for _, message := range messages {
		content.WriteString(logLine("info", message))
	}
	appendLog(t, logPath(dir, dayTwo), content.String())

	page := read(t, readerFor(dir), logging.Query{})
	all := texts(page)
	for _, secret := range []string{"fixture-management-key", "fixture-admin-key", "fixture login password", "abcdefgh.ijklmnop", "abcdefgh123456", "secretvalue99", "c2lnbmF0dXJl", "urlpassvalue", "hunterhunter", "two words", "plainvalue123"} {
		if strings.Contains(all, secret) {
			t.Errorf("%q is visible in %q", secret, all)
		}
	}
	if last := page.Lines[len(page.Lines)-1].Text; last != messages[len(messages)-1] {
		t.Errorf("visible line = %q", last)
	}
}

func TestReaderMasksSecretsAtTheTruncationEdge(t *testing.T) {
	dir := t.TempDir()
	prefix := logLine("info", "")
	prefix = prefix[:len(prefix)-1]
	var content strings.Builder
	// The secret straddles the 8 KiB cap, then the raw read cap.
	for _, edge := range []int{8 << 10, 64 << 10} {
		content.WriteString(prefix + strings.Repeat(" ", edge-len(prefix)-10) + "fixture-management-key tail\n")
		content.WriteString(prefix + strings.Repeat(" ", edge-len(prefix)-10) + "sk-abcdefgh123456 tail\n")
	}
	appendLog(t, logPath(dir, dayTwo), content.String())

	for _, line := range read(t, readerFor(dir), logging.Query{}).Lines {
		if strings.Contains(line.Text, "fixture") || strings.Contains(line.Text, "sk-abc") {
			t.Fatalf("partial secret at the edge: %q", strings.TrimSpace(line.Text))
		}
	}
}
