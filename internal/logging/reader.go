package logging

import (
	"bytes"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"cpa-usage-keeper/internal/config"
)

const (
	readWindowBytes = 1 << 20
	scanBudgetBytes = 4 << 20
	maxLineBytes    = 8 << 10
	// Masking sees more than is returned, so a secret crossing the line cap is still matched.
	maskReadBytes = 64 << 10
)

var (
	// ErrBadPosition marks a position that is not "YYYY-MM-DD:offset".
	ErrBadPosition = errors.New("invalid log position")
	// ErrUnavailable marks an unreadable log directory or file. It carries no path.
	ErrUnavailable = errors.New("log files are unavailable")
)

var logFileNamePattern = regexp.MustCompile(`^` + logFilePrefix + `(\d{4}-\d{2}-\d{2})\.log$`)

// Values as they can follow a key: inside a quoted field (escaped once, or deeper), quoted, or bare.
const secretValue = `(` +
	`\\"(?:\\\\\\"|\\\\\\\\|\\\\[^\\"]|\\[^\\"]|[^\\"])*(?:\\")?` +
	`|\\{2,}"(?:[^"]*\\{4,}")*[^"]*"?` +
	`|"(?:[^"\\]|\\.)*"?` +
	`|'[^']*'?` +
	`|[^\s"'&,;]+)`

var secretShapes = []struct {
	pattern     *regexp.Regexp
	replacement string
}{
	{regexp.MustCompile(`(?i)\b(bearer\s+)[A-Za-z0-9._~+/=-]{8,}`), "${1}***"},
	{regexp.MustCompile(`\b(sk|tk)-[A-Za-z0-9_-]{6,}`), "${1}-***"},
	{regexp.MustCompile(`\beyJ[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]{4,}(\.[A-Za-z0-9_-]*)?`), "***"},
	{regexp.MustCompile(`(://[^/\s:@"]*:)[^/\s"]+@`), "${1}***@"},
	{regexp.MustCompile(`(?i)((?:password|passwd|pwd|secret|api[_-]?key|management[_-]?key|(?:\b|(?:access|refresh|id|session)[_-]?)token)\\*["']?\s*[=:]\s*)` + secretValue), "${1}***"},
}

// An authorization key up to its value; group 1 is the quote opening the value, with its escapes.
var authorizationKey = regexp.MustCompile(`(?i)authorization\\*["']?\s*[=:]\s*\[?(\\*["'])?`)

var nextFieldPattern = regexp.MustCompile(`^(?:$| [\w.-]+=)`)

// maskAuthorization masks the whole header value, whatever its scheme.
func maskAuthorization(text string) string {
	var masked strings.Builder
	for {
		match := authorizationKey.FindStringSubmatchIndex(text)
		if match == nil {
			break
		}
		opener := ""
		if match[2] >= 0 {
			opener = text[match[2]:match[3]]
		}
		value := text[match[1]:]
		end := authorizationEnd(value, opener)
		masked.WriteString(text[:match[1]])
		if end > 0 {
			masked.WriteString("***")
		}
		text = value[end:]
	}
	masked.WriteString(text)
	return masked.String()
}

// authorizationEnd returns where the value stops. A quoted value stops at the quote
// escaped as deeply as its opener, so the deeper quotes of Digest parameters stay inside.
// A bare value stops at a bracket, a " | " separator or the quote closing its log field.
func authorizationEnd(value, opener string) int {
	for index := range len(value) {
		if opener != "" {
			if value[index] != opener[len(opener)-1] {
				continue
			}
			escapes := len(value[:index]) - len(strings.TrimRight(value[:index], `\`))
			if depth := len(opener) - 1; escapes%(2*depth+2) == depth {
				return index - depth
			}
			continue
		}
		if value[index] == ']' || strings.HasPrefix(value[index:], " | ") {
			return index
		}
		if value[index] == '"' && (index == 0 || value[index-1] != '\\') && nextFieldPattern.MatchString(value[index+1:]) {
			return index
		}
	}
	return len(value)
}

// Query selects log lines. Before and After are positions; with neither, the newest lines are read.
type Query struct {
	Before string
	After  string
	// Level is "", "warn" or "error". Lines without a readable level always match.
	Level string
	Limit int
}

// Line is one masked log line. At is its position.
type Line struct {
	At        string `json:"at"`
	Time      string `json:"time"`
	Level     string `json:"level"`
	Text      string `json:"text"`
	Truncated bool   `json:"truncated"`
}

// Page lists lines oldest first. Older is nil when nothing older remains.
type Page struct {
	State string  `json:"state"`
	Lines []Line  `json:"lines"`
	Older *string `json:"older"`
	Newer string  `json:"newer"`
	More  bool    `json:"more"`
	Reset bool    `json:"reset"`
}

// Reader reads the combined daily log files written by Configure.
type Reader struct {
	enabled bool
	dir     string
	secrets []string
}

// NewReader builds a reader for the configured log directory, masking the configured secrets.
func NewReader(cfg config.Config) *Reader {
	reader := &Reader{enabled: cfg.LogFileEnabled, dir: resolveLogDir(cfg)}
	for _, secret := range []string{cfg.CPAManagementKey, cfg.LoginPassword, cfg.CreditManagerAdminKey} {
		if secret == "" {
			continue
		}
		reader.secrets = append(reader.secrets, secret)
		// Quoted log fields carry the escaped form.
		if quoted := strconv.Quote(secret); quoted[1:len(quoted)-1] != secret {
			reader.secrets = append(reader.secrets, quoted[1:len(quoted)-1])
		}
	}
	// Longest first, so a secret containing another is masked whole.
	slices.SortFunc(reader.secrets, func(a, b string) int { return len(b) - len(a) })
	return reader
}

type position struct {
	date   string
	offset int64
}

func (p position) String() string { return p.date + ":" + strconv.FormatInt(p.offset, 10) }

func parsePosition(value string) (position, error) {
	date, offsetText, found := strings.Cut(value, ":")
	if !found {
		return position{}, ErrBadPosition
	}
	if _, err := time.Parse(time.DateOnly, date); err != nil {
		return position{}, ErrBadPosition
	}
	offset, err := strconv.ParseInt(offsetText, 10, 64)
	if err != nil || offset < 0 {
		return position{}, ErrBadPosition
	}
	return position{date: date, offset: offset}, nil
}

// Read returns one page. It opens files per call and keeps nothing open.
func (r *Reader) Read(query Query) (Page, error) {
	page := Page{State: "ok", Lines: []Line{}}
	var from position
	if value := query.Before + query.After; value != "" {
		parsed, err := parsePosition(value)
		if err != nil {
			return Page{}, err
		}
		from = parsed
	}
	if r == nil || !r.enabled {
		page.State = "disabled"
		return page, nil
	}
	root, err := os.OpenRoot(r.dir)
	if errors.Is(err, fs.ErrNotExist) {
		page.State = "empty"
		return page, nil
	}
	if err != nil {
		return Page{}, ErrUnavailable
	}
	defer root.Close()
	// Listing before reading: a file with a newer sibling in this list is no longer written.
	dates, err := listLogDates(root)
	if err != nil {
		return Page{}, ErrUnavailable
	}
	if len(dates) == 0 {
		page.State = "empty"
		return page, nil
	}
	if query.After != "" {
		reset, err := r.readAfter(root, dates, from, query, &page)
		if err != nil || !reset {
			return page, err
		}
		page.Reset, page.Older = true, nil
		query.After = ""
	}
	return page, r.readBefore(root, dates, from, query, &page)
}

func listLogDates(root *os.Root) ([]string, error) {
	dir, err := root.Open(".")
	if err != nil {
		return nil, err
	}
	defer dir.Close()
	entries, err := dir.ReadDir(-1)
	if err != nil {
		return nil, err
	}
	var dates []string
	for _, entry := range entries {
		match := logFileNamePattern.FindStringSubmatch(entry.Name())
		if match == nil || !entry.Type().IsRegular() {
			continue
		}
		if _, err := time.Parse(time.DateOnly, match[1]); err != nil {
			continue
		}
		dates = append(dates, match[1])
	}
	slices.Sort(dates)
	return dates, nil
}

// window is the one read buffer of a request. It holds data read at start from the open file.
type window struct {
	buffer []byte
	data   []byte
	start  int64
}

type logFile struct {
	file     *os.File
	size     int64
	finished bool
	window   *window
}

// openLogFile returns nil without an error when the file was deleted after listing.
func openLogFile(root *os.Root, dates []string, index int, shared *window) (*logFile, error) {
	file, err := root.Open(logFilePrefix + dates[index] + ".log")
	if errors.Is(err, fs.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, ErrUnavailable
	}
	info, err := file.Stat()
	if err != nil || !info.Mode().IsRegular() {
		_ = file.Close()
		return nil, ErrUnavailable
	}
	shared.data = nil
	return &logFile{file: file, size: info.Size(), finished: index < len(dates)-1, window: shared}, nil
}

func (f *logFile) windowEnd() int64 { return f.window.start + int64(len(f.window.data)) }

func (f *logFile) holds(offset int64) bool {
	return offset >= f.window.start && offset < f.windowEnd()
}

// load fills the window from start, stopping at the size seen when the file was opened.
func (f *logFile) load(start int64) error {
	length := min(int64(len(f.window.buffer)), f.size-start)
	read, err := f.file.ReadAt(f.window.buffer[:length], start)
	if err != nil && !errors.Is(err, io.EOF) {
		return ErrUnavailable
	}
	f.window.start, f.window.data = start, f.window.buffer[:read]
	return nil
}

// slice returns the held bytes in [from, to), cut to what the window holds.
func (f *logFile) slice(from, to int64) []byte {
	to = min(to, f.windowEnd())
	if from >= to {
		return nil
	}
	return f.window.data[from-f.window.start : to-f.window.start]
}

// loadEndingAt fills the window so that it ends at end, for reading backwards.
func (f *logFile) loadEndingAt(end int64) error {
	return f.load(max(0, end-int64(len(f.window.buffer))))
}

func (f *logFile) startsLine(offset int64) (bool, error) {
	if offset == 0 {
		return true, nil
	}
	if !f.holds(offset - 1) {
		if err := f.load(offset - 1); err != nil {
			return false, err
		}
	}
	previous := f.slice(offset-1, offset)
	return len(previous) == 1 && previous[0] == '\n', nil
}

// nextNewline returns the offset after the first newline in [from, limit), or -1.
func (f *logFile) nextNewline(from, limit int64) (int64, error) {
	limit = min(limit, f.size)
	for from < limit {
		if !f.holds(from) {
			if err := f.load(from); err != nil {
				return -1, err
			}
		}
		chunk := f.slice(from, limit)
		if len(chunk) == 0 {
			break
		}
		if index := bytes.IndexByte(chunk, '\n'); index >= 0 {
			return from + int64(index) + 1, nil
		}
		from += int64(len(chunk))
	}
	return -1, nil
}

// previousLineStart returns the start of the line ending at end. found is false when
// the start lies below floor.
func (f *logFile) previousLineStart(end, floor int64) (start int64, found bool, err error) {
	// The byte at end-1 is this line's own newline.
	for upper := end - 1; upper > floor; {
		if !f.holds(upper - 1) {
			if err := f.loadEndingAt(min(f.size, upper+1)); err != nil {
				return 0, false, err
			}
		}
		lower := max(floor, f.window.start)
		chunk := f.slice(lower, upper)
		if len(chunk) == 0 {
			break
		}
		if index := bytes.LastIndexByte(chunk, '\n'); index >= 0 {
			return lower + int64(index) + 1, true, nil
		}
		upper = lower
	}
	starts, err := f.startsLine(floor)
	return floor, starts, err
}

type rawLine struct {
	content []byte
	// terminated: a newline was found within the masking read; capped: the line is longer than it.
	terminated bool
	capped     bool
}

// lineAt returns the line at start. Its content is valid until the window moves.
func (f *logFile) lineAt(start int64) (rawLine, error) {
	limit := min(f.size, start+maskReadBytes+1)
	var content []byte
	if f.holds(start) {
		content = f.slice(start, limit)
	}
	index := bytes.IndexByte(content, '\n')
	if index < 0 && start+int64(len(content)) < limit {
		if err := f.load(start); err != nil {
			return rawLine{}, err
		}
		content = f.slice(start, limit)
		index = bytes.IndexByte(content, '\n')
	}
	switch {
	case index >= 0:
		return rawLine{content: content[:index], terminated: true}, nil
	case len(content) > maskReadBytes:
		return rawLine{content: content[:maskReadBytes], capped: true}, nil
	}
	return rawLine{content: content}, nil
}

// header splits the keeper log format. level is "" when the line has no readable header.
func header(line []byte) (timeText, level string, message []byte) {
	first, rest, found := bytes.Cut(line, []byte(" | "))
	if !found {
		return "", "", line
	}
	word, message, found := bytes.Cut(rest, []byte(" | "))
	if !found {
		return "", "", line
	}
	level = string(bytes.TrimSpace(word))
	if levelRank(level) == 0 {
		return "", "", line
	}
	if _, err := time.Parse(time.RFC3339, string(first)); err != nil {
		return "", "", line
	}
	return string(first), level, message
}

// render masks, then truncates, then splits the keeper log format.
func (r *Reader) render(at position, raw rawLine) Line {
	text := strings.TrimSuffix(string(raw.content), "\r")
	longestSecret := 0
	for _, secret := range r.secrets {
		text = strings.ReplaceAll(text, secret, "***")
		longestSecret = max(longestSecret, len(secret))
	}
	text = maskAuthorization(text)
	for _, shape := range secretShapes {
		text = shape.pattern.ReplaceAllString(text, shape.replacement)
	}
	line := Line{At: at.String(), Truncated: raw.capped}
	if raw.capped {
		// The read may have split a secret at its end.
		text = text[:max(0, len(text)-longestSecret)]
	}
	if len(text) > maxLineBytes {
		cut := maxLineBytes
		for cut > 0 && !utf8.RuneStart(text[cut]) {
			cut--
		}
		text, line.Truncated = text[:cut], true
	}
	timeText, level, message := header([]byte(text))
	line.Time, line.Level, line.Text = timeText, level, string(message)
	return line
}

func levelRank(level string) int {
	switch level {
	case "trace", "debug", "info":
		return 1
	case "warn":
		return 2
	case "error", "fatal", "panic":
		return 3
	}
	return 0
}

// matchesLevel reads only the header, so dropped lines are never masked.
func matchesLevel(raw rawLine, filter string) bool {
	if filter == "" {
		return true
	}
	_, level, _ := header(raw.content)
	return level == "" || levelRank(level) >= levelRank(filter)
}

// readBefore collects the lines starting before from, newest first, then returns them oldest first.
// Without a Before position it starts at the newest complete line and sets Newer.
func (r *Reader) readBefore(root *os.Root, dates []string, from position, query Query, page *Page) error {
	newest := query.Before == ""
	index := len(dates) - 1
	if !newest {
		page.Newer = from.String()
		for index >= 0 && dates[index] > from.date {
			index--
		}
	} else {
		page.Newer = position{date: dates[index]}.String()
	}
	shared := &window{buffer: make([]byte, readWindowBytes)}
	var scanned int64
	for ; index >= 0; index-- {
		done, err := func() (bool, error) {
			file, err := openLogFile(root, dates, index, shared)
			if err != nil || file == nil {
				return false, err
			}
			defer file.file.Close()
			end := file.size
			if !newest && dates[index] == from.date {
				end = min(end, from.offset)
			}
			for end > 0 {
				if len(page.Lines) == query.Limit || scanned >= scanBudgetBytes {
					older := position{dates[index], end}.String()
					page.Older = &older
					return true, nil
				}
				floor := max(0, end-(scanBudgetBytes-scanned))
				start, found, err := file.previousLineStart(end, floor)
				if err != nil {
					return false, err
				}
				if !found && scanned > 0 {
					older := position{dates[index], end}.String()
					page.Older = &older
					return true, nil
				}
				if !found {
					// A line longer than the budget: continue from inside it next time.
					older := position{dates[index], floor}.String()
					page.Older = &older
					if newest && index == len(dates)-1 && end == file.size {
						page.Newer = position{dates[index], end}.String()
					}
					return true, nil
				}
				raw, err := file.lineAt(start)
				if err != nil {
					return false, err
				}
				unfinishedTail := !file.finished && !raw.terminated && !raw.capped
				if newest && index == len(dates)-1 && end == file.size {
					newer := file.size
					if unfinishedTail {
						newer = start
					}
					page.Newer = position{dates[index], newer}.String()
				}
				scanned += end - start
				end = start
				if unfinishedTail {
					continue
				}
				if matchesLevel(raw, query.Level) {
					page.Lines = append(page.Lines, r.render(position{dates[index], start}, raw))
				}
			}
			return false, nil
		}()
		if err != nil {
			return err
		}
		if done {
			break
		}
	}
	slices.Reverse(page.Lines)
	return nil
}

// readAfter collects the lines from from onwards. reset is true when that position no longer exists.
func (r *Reader) readAfter(root *os.Root, dates []string, from position, query Query, page *Page) (reset bool, err error) {
	index, found := slices.BinarySearch(dates, from.date)
	if !found {
		return true, nil
	}
	shared := &window{buffer: make([]byte, readWindowBytes)}
	offset := from.offset
	var scanned int64
	older := from.String()
	page.Older = &older
	page.Newer = older
	for ; index < len(dates); index, offset = index+1, 0 {
		done, err := func() (bool, error) {
			file, err := openLogFile(root, dates, index, shared)
			if err != nil || file == nil {
				return false, err
			}
			defer file.file.Close()
			if offset > file.size {
				reset = true
				return true, nil
			}
			startsLine, err := file.startsLine(offset)
			if err != nil {
				return false, err
			}
			if !startsLine {
				// The head of this line was already returned; skip the rest.
				next, err := file.nextNewline(offset, offset+scanBudgetBytes)
				if err != nil {
					return false, err
				}
				if next < 0 {
					next = min(file.size, offset+scanBudgetBytes)
				}
				scanned += next - offset
				offset = next
				page.Newer = position{dates[index], offset}.String()
			}
			for offset < file.size {
				if scanned >= scanBudgetBytes {
					page.More = true
					return true, nil
				}
				remaining := scanBudgetBytes - scanned
				next, err := file.nextNewline(offset, offset+remaining)
				if err != nil {
					return false, err
				}
				if next < 0 {
					switch {
					case file.size-offset <= remaining:
						if !file.finished {
							return true, nil
						}
						next = file.size
					case scanned > 0:
						page.More = true
						return true, nil
					default:
						next = offset + remaining
					}
				}
				raw, err := file.lineAt(offset)
				if err != nil {
					return false, err
				}
				if matchesLevel(raw, query.Level) {
					if len(page.Lines) == query.Limit {
						page.More = true
						return true, nil
					}
					page.Lines = append(page.Lines, r.render(position{dates[index], offset}, raw))
				}
				scanned += next - offset
				offset = next
				page.Newer = position{dates[index], offset}.String()
			}
			if file.finished {
				page.Newer = position{date: dates[index+1]}.String()
			}
			return false, nil
		}()
		if err != nil {
			return false, fmt.Errorf("follow log: %w", err)
		}
		if done {
			break
		}
	}
	return reset, nil
}
