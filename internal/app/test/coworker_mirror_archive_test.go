package test

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/url"
	"path/filepath"
	"sort"
	"strings"
	"testing"
	"time"

	keeperapp "cpa-usage-keeper/internal/app"
	"cpa-usage-keeper/internal/config"
	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/helper"
	"cpa-usage-keeper/internal/repository"
	repositorydto "cpa-usage-keeper/internal/repository/dto"
	"cpa-usage-keeper/internal/timeutil"
	"gorm.io/gorm"
)

// Values that only events main has archived carry.
const (
	archivedOnlyModel      = "gpt-archived-only"
	archivedOnlySource     = "source-archived-only"
	archivedOnlyCredential = "auth-archived"
	archivedOnlyKey        = "sk-archived-only"
	archivedOnlySession    = "session-archived-only"
	archivedOnlyUserAgent  = "cline/9.9-archived-only"
	// spanningSession has archived and current events.
	spanningSession = "session-spanning"

	// listedEventCount and currentEventCount exceed one page of 20 events.
	listedEventCount   = 24
	beyondEventCount   = 4
	currentEventCount  = 26
	spanningEventCount = 2
	ownerEventCount    = 3

	// Event lists accept only the last 90 days, and main archives what is older, so by one clock no
	// list can reach an archived event. Main's archiving runs with a clock this many days ahead.
	mainArchiveClockLead = 10
	// listedEventAge is archived by that clock and still inside the event lists' range.
	listedEventAge = 84
	// beyondEventAge is reachable only through totals, sessions and requests without a range.
	beyondEventAge = 110
)

// archivedOnlyValues may appear in a coworker answer only where main shows them too.
var archivedOnlyValues = []string{
	archivedOnlyModel, archivedOnlySource, archivedOnlyCredential, archivedOnlyKey,
	archivedOnlySession, archivedOnlyUserAgent, spanningSession,
}

// mirrorEvent is one CPA usage record with every value the filters of the admin pages read.
type mirrorEvent struct {
	id                                                int
	at                                                time.Time
	apiKey, credential, model, source, session, agent string
	accessProvider                                    string
}

func (e mirrorEvent) message(t *testing.T) string {
	t.Helper()
	record := map[string]any{
		"timestamp": e.at.UTC().Format(time.RFC3339Nano), "provider": "codex", "auth_type": "oauth",
		"auth_index": e.credential, "api_key": e.apiKey, "model": e.model, "endpoint": "/v1/responses",
		"request_id": fmt.Sprintf("archive-%d", e.id), "execution_id": fmt.Sprintf("archive-exec-%d", e.id),
		"session_id": e.session, "executor_type": "CodexExecutor", "source": e.source, "user_agent": e.agent,
		"latency_ms": 100 + e.id, "failed": e.id%7 == 0,
		"tokens": map[string]any{"input_tokens": 100 + e.id, "output_tokens": 50, "total_tokens": 150 + e.id},
	}
	if e.accessProvider != "" {
		record["access_provider"], record["is_native_key"] = e.accessProvider, false
	}
	raw, err := json.Marshal(record)
	if err != nil {
		t.Fatalf("encode usage record: %v", err)
	}
	return string(raw)
}

// insertMainEvents stores usage records in main's inbox, where main's own processor reads them.
func insertMainEvents(t *testing.T, db *gorm.DB, events ...mirrorEvent) {
	t.Helper()
	inputs := make([]repositorydto.RedisInboxInsert, 0, len(events))
	for _, event := range events {
		inputs = append(inputs, repositorydto.RedisInboxInsert{Source: "redis_subscribe:usage", RawMessage: event.message(t), PoppedAt: time.Now()})
	}
	if _, err := repository.InsertRedisUsageInboxMessages(db, inputs); err != nil {
		t.Fatalf("insert usage inbox: %v", err)
	}
}

// mirrorArchiveEvents are main's events: a group that main archives with values of its own, one
// session and the coworker key with archived and current events, and ordinary current events.
func mirrorArchiveEvents(now time.Time) []mirrorEvent {
	listed, beyond := now.AddDate(0, 0, -listedEventAge), now.AddDate(0, 0, -beyondEventAge)
	pluginKey := "cmk:" + mirrorCoworkerKID
	var events []mirrorEvent
	add := func(event mirrorEvent) {
		event.id = len(events) + 1
		events = append(events, event)
	}
	for i := range listedEventCount + beyondEventCount {
		at := listed.Add(-time.Duration(i) * time.Hour)
		if i >= listedEventCount {
			at = beyond.Add(-time.Duration(i) * time.Hour)
		}
		add(mirrorEvent{at: at, apiKey: archivedOnlyKey, credential: archivedOnlyCredential,
			model: archivedOnlyModel, source: archivedOnlySource, session: archivedOnlySession, agent: archivedOnlyUserAgent})
	}
	for i := range currentEventCount {
		add(mirrorEvent{at: now.Add(-time.Duration(i)*time.Minute - time.Second), apiKey: "sk-native-1", credential: "auth-codex",
			model: "gpt-5.4", source: "source-current", session: fmt.Sprintf("session-current-%d", i/2), agent: "codex_cli_rs/1.0"})
	}
	for i := range spanningEventCount {
		for _, at := range []time.Time{listed.Add(-time.Duration(i)*time.Hour - time.Minute), now.Add(-time.Duration(i)*time.Minute - 2*time.Second)} {
			add(mirrorEvent{at: at, apiKey: "sk-native-2", credential: "auth-claude", model: "gpt-5.4",
				source: "source-current", session: spanningSession, agent: "codex_cli_rs/1.0"})
		}
	}
	for i := range ownerEventCount {
		for _, at := range []time.Time{listed.Add(-time.Duration(i)*time.Hour - 2*time.Minute), beyond.Add(-time.Duration(i)*time.Hour - 2*time.Minute), now.Add(-time.Duration(i)*time.Minute - 3*time.Second)} {
			add(mirrorEvent{at: at, apiKey: pluginKey, accessProvider: mirrorCoworkerSource, credential: "auth-codex", model: "gpt-5.4",
				source: "source-current", session: "session-owner", agent: "codex_cli_rs/1.0"})
		}
	}
	return events
}

// mirrorArchiveFixture holds main's row ids that the filters need and the date windows of one case.
type mirrorArchiveFixture struct {
	ownerKey                string
	archivedKeyID, identity int64
	// sevenDays holds current events only, archived holds only the archived events that an event list
	// can reach, long holds everything.
	sevenDays, archived, long string
	archivedMain              int64
}

func fillMainArchiveEvents(t *testing.T, cfg config.Config, cpaURL string, now time.Time) mirrorArchiveFixture {
	t.Helper()
	pluginKey := helper.PluginAPIKeyGroupKey(mirrorCoworkerSource, "cmk:"+mirrorCoworkerKID)
	today := now.UTC().Truncate(24 * time.Hour)
	fixture := mirrorArchiveFixture{
		ownerKey:  pluginKey,
		sevenDays: mirrorDayWindow(now, 6),
		archived: fmt.Sprintf("range=custom&unit=day&start=%s&end=%s",
			today.AddDate(0, 0, -89).Format(time.DateOnly), today.AddDate(0, 0, -65).Format(time.DateOnly)),
		long:         mirrorLongWindow(now),
		archivedMain: listedEventCount + beyondEventCount + spanningEventCount + 2*ownerEventCount,
	}
	runMainMetadataSync(t, cfg, cpaURL, now)
	withMainDatabase(t, cfg, func(db *gorm.DB) {
		insertMainEvents(t, db, mirrorArchiveEvents(now)...)
		if _, err := newMainSyncService(db, cpaURL, now).ProcessRedisUsageInbox(context.Background()); err != nil {
			t.Fatalf("process archive usage inbox: %v", err)
		}
		// Main registers plugin keys in a runner that the fill does not start; this is the call it makes.
		if _, err := repository.RegisterPluginAPIKeys(context.Background(), db, []entities.PluginAPIKeyIdentity{{APIGroupKey: pluginKey, AccessProvider: mirrorCoworkerSource}}); err != nil {
			t.Fatalf("register plugin key: %v", err)
		}
		fixture.archivedKeyID = mirrorScalar(t, db, `SELECT COALESCE(MAX(id), 0) FROM cpa_api_keys WHERE api_key = ?`, archivedOnlyKey)
		fixture.identity = mirrorScalar(t, db, `SELECT COALESCE(MAX(id), 0) FROM usage_identities WHERE identity = ?`, archivedOnlyCredential)
	})
	if fixture.archivedKeyID == 0 || fixture.identity == 0 {
		t.Fatalf("main did not store the archived-only key (id %d) or credential (id %d)", fixture.archivedKeyID, fixture.identity)
	}
	return fixture
}

// archiveOnMain runs main's own archiving until every old event has moved: main waits for its aggregation first.
func archiveOnMain(t *testing.T, main *keeperapp.App, now time.Time, want int64) {
	t.Helper()
	deadline := time.Now().Add(mirrorSyntheticTimeout)
	for {
		if _, err := repository.ArchiveExpiredUsageEvents(context.Background(), main.DB, now.AddDate(0, 0, mainArchiveClockLead)); err != nil {
			t.Fatalf("archive expired events: %v", err)
		}
		archived := mirrorScalar(t, main.DB, `SELECT COUNT(*) FROM usage_events_archive`)
		if archived == want {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("main archived %d of %d events", archived, want)
		}
		time.Sleep(100 * time.Millisecond)
	}
}

const mirrorLiveRoute = "/api/v1/usage/events/live"

// mirrorArchiveRequests maps each synced admin GET route to the requests that are compared. The live
// stream has its own comparison, so its entry only marks the route as covered.
func mirrorArchiveRequests(fixture mirrorArchiveFixture) map[string][]string {
	keyFilter := fmt.Sprintf("api_key_id=%d", fixture.archivedKeyID)
	identityPath := fmt.Sprintf("/api/v1/usage/identities/%d", fixture.identity)
	combine := func(path string, windows []string, filters ...string) []string {
		var requests []string
		for _, window := range windows {
			for _, filter := range append([]string{""}, filters...) {
				requests = append(requests, strings.TrimSuffix(path+"?"+window+"&"+filter, "&"))
			}
		}
		return requests
	}
	lists := []string{fixture.sevenDays, fixture.archived}
	totals := []string{fixture.sevenDays, fixture.long}
	eventFilters := []string{
		"model=" + archivedOnlyModel, "auth_index=" + archivedOnlyCredential, "source=" + archivedOnlyCredential + "&auth_type=1",
		keyFilter, "result=failed", "result=success",
	}
	pagedFilters := []string{"cursor_mode=true&page_size=20"}
	for _, filter := range eventFilters {
		pagedFilters = append(pagedFilters, filter+"&cursor_mode=true&page_size=20")
	}
	optionRequests := []string{"/api/v1/usage/api-keys/options", "/api/v1/usage/api-keys/options?scope=realtime&window=60m"}
	for _, scope := range []string{"overview", "analysis"} {
		optionRequests = append(optionRequests, combine("/api/v1/usage/api-keys/options", totals, "scope="+scope)...)
	}
	optionRequests = append(optionRequests, combine("/api/v1/usage/api-keys/options", lists, "scope=request-events")...)
	return map[string][]string{
		"/api/v1/quota/history/:auth_index":          {"/api/v1/quota/history/" + archivedOnlyCredential, "/api/v1/quota/history/auth-codex"},
		"/api/v1/usage/activity":                     append(combine("/api/v1/usage/activity", totals, keyFilter), "/api/v1/usage/activity?window=year"),
		"/api/v1/usage/analysis":                     combine("/api/v1/usage/analysis", totals, keyFilter),
		"/api/v1/usage/analysis/latency":             combine("/api/v1/usage/analysis/latency", totals, keyFilter),
		"/api/v1/usage/analysis/subscription-quotas": {"/api/v1/usage/analysis/subscription-quotas"},
		"/api/v1/usage/api-keys":                     {"/api/v1/usage/api-keys"},
		"/api/v1/usage/api-keys/options":             optionRequests,
		"/api/v1/usage/api-keys/settings":            {"/api/v1/usage/api-keys/settings"},
		"/api/v1/usage/events": append(combine("/api/v1/usage/events", lists, append(eventFilters, pagedFilters...)...),
			"/api/v1/usage/events?cursor_mode=true&auth_type=1&source="+archivedOnlyCredential),
		"/api/v1/usage/events/export":          combine("/api/v1/usage/events/export", []string{"format=json&" + fixture.sevenDays, "format=json&" + fixture.archived}, eventFilters...),
		"/api/v1/usage/events/filters/models":  append(combine("/api/v1/usage/events/filters/models", lists), "/api/v1/usage/events/filters/models"),
		"/api/v1/usage/events/filters/sources": append(combine("/api/v1/usage/events/filters/sources", lists), "/api/v1/usage/events/filters/sources"),
		mirrorLiveRoute:                        nil,
		"/api/v1/usage/identities":             {"/api/v1/usage/identities"},
		"/api/v1/usage/identities/:id":         {identityPath},
		"/api/v1/usage/identities/:id/errors":  {identityPath + "/errors"},
		"/api/v1/usage/identities/:id/models":  {identityPath + "/models?range=today", identityPath + "/models?range=7d", identityPath + "/models?range=30d"},
		"/api/v1/usage/identities/page": {"/api/v1/usage/identities/page?auth_type=1&page_size=2&page=1",
			"/api/v1/usage/identities/page?auth_type=1&page_size=2&page=2", "/api/v1/usage/identities/page?active_only=true"},
		"/api/v1/usage/overview":             combine("/api/v1/usage/overview", totals, keyFilter),
		"/api/v1/usage/overview/comparisons": combine("/api/v1/usage/overview/comparisons", totals, keyFilter),
		"/api/v1/usage/overview/realtime":    {"/api/v1/usage/overview/realtime?window=60m", "/api/v1/usage/overview/realtime?" + keyFilter},
		"/api/v1/usage/sessions":             combine("/api/v1/usage/sessions", lists, keyFilter),
	}
}

// mirrorUncomparedRoutes are the coworker's GET routes without a main answer to compare, with the reason.
var mirrorUncomparedRoutes = map[string]string{
	"/healthz":                                           "liveness, no usage data",
	"/readyz":                                            "readiness, no usage data",
	"/api/v1/ping":                                       "public, no usage data",
	"/api/v1/version":                                    "public, no usage data",
	"/api/v1/startup/status":                             "public, no usage data",
	"/api/v1/auth/session":                               "local session",
	"/api/v1/auth/oidc/callback":                         "local session",
	"/api/v1/auth/sessions":                              "local sessions",
	"/api/v1/key-activity":                               "key viewer route, not admin",
	"/api/v1/key-analysis":                               "key viewer route, not admin",
	"/api/v1/key-analysis/latency":                       "key viewer route, not admin",
	"/api/v1/key-overview":                               "key viewer route, not admin",
	"/api/v1/key-overview/comparisons":                   "key viewer route, not admin",
	"/api/v1/key-overview/realtime":                      "key viewer route, not admin",
	"/api/v1/keeper-logs":                                "local keeper log",
	"/api/v1/models":                                     "local Credit Manager catalog",
	"/api/v1/status":                                     "local sync state",
	"/api/v1/update/check":                               "local version check",
	"/api/v1/quota/auto-refresh/settings":                "local setting",
	"/api/v1/quota/inspection":                           "local task state",
	"/api/v1/quota/refresh/:auth_index":                  "local task state",
	"/api/v1/quota/claude-reset-grants/:auth_index":      "refused on a read-only mirror",
	"/api/v1/quota/reset-credits/:auth_index":            "refused on a read-only mirror",
	"/api/v1/usage/events/:id/request-log":               "local request log access",
	"/api/v1/usage/events/:id/request-log/download-file": "refused on a read-only mirror",
}

// requireMirrorRouteTable fails for a GET route of the running coworker that nobody classified, so a
// route added upstream cannot stay uncompared unnoticed.
func requireMirrorRouteTable(t *testing.T, coworker *keeperapp.App, compared map[string][]string) {
	t.Helper()
	served := map[string]bool{}
	for _, route := range coworker.Router.Routes() {
		path := route.Path
		if index := strings.Index(path, "/api/v1/"); index > 0 {
			path = path[index:]
		}
		if route.Method != http.MethodGet || strings.HasPrefix(path, "/api/v1/coworker/") {
			continue
		}
		served[path] = true
		_, isCompared := compared[path]
		_, isExempt := mirrorUncomparedRoutes[path]
		if !isCompared && !isExempt && strings.HasPrefix(path, "/api/v1/") {
			t.Errorf("GET %s is neither compared with main nor listed as an exception", path)
		}
	}
	for path := range compared {
		if !served[path] {
			t.Errorf("GET %s is compared but the coworker does not serve it", path)
		}
	}
}

// mirrorPages returns the answers of one request, following the side's own next_cursor to the end.
func mirrorPages(t *testing.T, baseURL string, cookie *http.Cookie, request string) []any {
	t.Helper()
	const maxPages = 20
	answer := mirrorGetJSON(t, baseURL, cookie, request)
	pages := []any{answer}
	separator := "?"
	if strings.Contains(request, "?") {
		separator = "&"
	}
	for cursor, more := sessionNextCursor(answer); more; cursor, more = sessionNextCursor(answer) {
		if len(pages) == maxPages {
			t.Fatalf("GET %s has more than %d pages", request, maxPages)
		}
		answer = mirrorGetJSON(t, baseURL, cookie, request+separator+"cursor="+url.QueryEscape(cursor))
		pages = append(pages, answer)
	}
	return pages
}

// diffMirrorAnswers compares two answers and adds each archived-only value that only the coworker shows.
func diffMirrorAnswers(t *testing.T, path string, mainAnswer, coworkerAnswer any) []string {
	t.Helper()
	var diffs []string
	diffMirrorJSON(path, mainAnswer, coworkerAnswer, &diffs)
	mainBody, mainErr := json.Marshal(mainAnswer)
	coworkerBody, coworkerErr := json.Marshal(coworkerAnswer)
	if mainErr != nil || coworkerErr != nil {
		t.Fatalf("encode answers of %s: %v, %v", path, mainErr, coworkerErr)
	}
	for _, value := range archivedOnlyValues {
		if strings.Contains(string(coworkerBody), value) && !strings.Contains(string(mainBody), value) {
			diffs = append(diffs, fmt.Sprintf("%s: %s appears only on the coworker", path, value))
		}
	}
	return diffs
}

// waitMirrorDiffs repeats collect until it reports nothing or the time is up, then reports the rest.
func waitMirrorDiffs(t *testing.T, collect func() []string) {
	t.Helper()
	deadline := time.Now().Add(mirrorSyntheticTimeout)
	for {
		diffs := collect()
		if len(diffs) == 0 {
			return
		}
		if time.Now().After(deadline) {
			for _, diff := range diffs {
				t.Errorf("archive parity: %s", diff)
			}
			return
		}
		time.Sleep(200 * time.Millisecond)
	}
}

// waitMirrorRequests polls the requests that still differ, all within one shared deadline.
func waitMirrorRequests(t *testing.T, requests []string, diffRequest func(request string) []string) {
	t.Helper()
	pending := requests
	waitMirrorDiffs(t, func() []string {
		var diffs, differing []string
		for _, request := range pending {
			if found := diffRequest(request); len(found) > 0 {
				diffs = append(diffs, found...)
				differing = append(differing, request)
			}
		}
		pending = differing
		return diffs
	})
}

func compareMirrorArchiveRequests(t *testing.T, rt mirrorRuntimes, requestsByRoute map[string][]string) {
	t.Helper()
	var requests []string
	for _, routeRequests := range requestsByRoute {
		requests = append(requests, routeRequests...)
	}
	sort.Strings(requests)
	waitMirrorRequests(t, requests, func(request string) []string {
		mainPages := mirrorPages(t, rt.mainURL, rt.mainCookie, request)
		coworkerPages := mirrorPages(t, rt.coworkerURL, rt.coworkerCookie, request)
		return diffMirrorAnswers(t, request, any(mainPages), any(coworkerPages))
	})
}

// mirrorLiveFrame is one server-sent event of the live stream.
type mirrorLiveFrame struct {
	event string
	data  map[string]any
}

type mirrorLiveStream struct {
	t      *testing.T
	label  string
	frames chan mirrorLiveFrame
	close  context.CancelFunc
}

func openMirrorLive(t *testing.T, label, baseURL string, cookie *http.Cookie, query string) *mirrorLiveStream {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	t.Cleanup(cancel)
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, baseURL+mirrorLiveRoute+"?"+query, nil)
	if err != nil {
		t.Fatal(err)
	}
	request.Header.Set("X-CPA-Usage-Keeper-Request", "fetch")
	request.AddCookie(cookie)
	response, err := http.DefaultClient.Do(request)
	if err != nil {
		t.Fatalf("open %s live stream: %v", label, err)
	}
	if response.StatusCode != http.StatusOK {
		_ = response.Body.Close()
		t.Fatalf("open %s live stream = %d", label, response.StatusCode)
	}
	stream := &mirrorLiveStream{t: t, label: label, frames: make(chan mirrorLiveFrame, 100), close: cancel}
	go func() {
		defer response.Body.Close()
		defer close(stream.frames)
		reader := bufio.NewReader(response.Body)
		var frame mirrorLiveFrame
		for {
			line, err := reader.ReadString('\n')
			if err != nil {
				return
			}
			line = strings.TrimRight(line, "\r\n")
			if name, ok := strings.CutPrefix(line, "event: "); ok {
				frame.event = name
			} else if data, ok := strings.CutPrefix(line, "data: "); ok {
				frame.data = map[string]any{}
				if json.Unmarshal([]byte(data), &frame.data) != nil {
					return
				}
			} else if line == "" && frame.event != "" {
				stream.frames <- frame
				frame = mirrorLiveFrame{}
			}
		}
	}()
	return stream
}

// next returns the next frame named event and skips the frames that only confirm the position.
func (s *mirrorLiveStream) next(event string) map[string]any {
	s.t.Helper()
	timeout := time.After(mirrorSyntheticTimeout)
	for {
		select {
		case frame, open := <-s.frames:
			if !open {
				s.t.Fatalf("%s live stream ended before %q", s.label, event)
			}
			if frame.event == event {
				return frame.data
			}
			if frame.event != "checkpoint" && frame.event != "heartbeat" {
				s.t.Fatalf("%s live stream sent %q before %q", s.label, frame.event, event)
			}
		case <-timeout:
			s.t.Fatalf("%s live stream did not send %q", s.label, event)
		}
	}
}

// compareMirrorLive compares the live page and stream: first page and count with and without a filter,
// one new event, and the replay of that event after a reconnect.
func compareMirrorLive(t *testing.T, rt mirrorRuntimes, fixture mirrorArchiveFixture, now time.Time) {
	t.Helper()
	open := func(query string) (*mirrorLiveStream, *mirrorLiveStream) {
		return openMirrorLive(t, "main", rt.mainURL, rt.mainCookie, query), openMirrorLive(t, "coworker", rt.coworkerURL, rt.coworkerCookie, query)
	}
	filters := []string{"", "&model=" + archivedOnlyModel, "&auth_index=" + archivedOnlyCredential,
		"&source=" + archivedOnlyCredential + "&auth_type=1", fmt.Sprintf("&api_key_id=%d", fixture.archivedKeyID)}
	var queries []string
	for _, window := range []string{fixture.sevenDays, fixture.archived} {
		for _, filter := range filters {
			queries = append(queries, window+filter)
		}
	}
	waitMirrorRequests(t, queries, func(query string) []string {
		pageRequest := "/api/v1/usage/events?" + query + "&cursor_mode=true&include_live=true"
		diffs := diffMirrorAnswers(t, pageRequest, mirrorGetJSON(t, rt.mainURL, rt.mainCookie, pageRequest),
			mirrorGetJSON(t, rt.coworkerURL, rt.coworkerCookie, pageRequest))
		mainStream, coworkerStream := open(query)
		defer mainStream.close()
		defer coworkerStream.close()
		return append(diffs, diffMirrorAnswers(t, mirrorLiveRoute+"?"+query, any(mainStream.next("snapshot")), any(coworkerStream.next("snapshot")))...)
	})
	if t.Failed() {
		return
	}

	pageRequest := "/api/v1/usage/events?" + fixture.sevenDays + "&cursor_mode=true&include_live=true"
	cursorQuery := func(baseURL string, cookie *http.Cookie) string {
		page := mirrorGetJSON(t, baseURL, cookie, pageRequest).(map[string]any)
		cursor, _ := page["live_cursor"].(string)
		if cursor == "" {
			t.Fatalf("GET %s returned no live_cursor", pageRequest)
		}
		return fixture.sevenDays + "&live_cursor=" + url.QueryEscape(cursor)
	}
	mainCursor, coworkerCursor := cursorQuery(rt.mainURL, rt.mainCookie), cursorQuery(rt.coworkerURL, rt.coworkerCookie)
	mainStream, coworkerStream := open(fixture.sevenDays)
	mainStream.next("snapshot")
	coworkerStream.next("snapshot")
	mainResumed := openMirrorLive(t, "main resumed", rt.mainURL, rt.mainCookie, mainCursor)
	coworkerResumed := openMirrorLive(t, "coworker resumed", rt.coworkerURL, rt.coworkerCookie, coworkerCursor)
	mainResumed.next("ready")
	coworkerResumed.next("ready")

	insertMainEvents(t, rt.main.DB, mirrorEvent{id: 9001, at: now.Add(-500 * time.Millisecond), apiKey: "sk-native-1", credential: "auth-codex",
		model: "gpt-5.4", source: "source-current", session: "session-live", agent: "codex_cli_rs/1.0"})
	reportAppended := func(label string, mainFrame, coworkerFrame map[string]any) {
		if events, _ := mainFrame["events"].([]any); len(events) != 1 {
			t.Errorf("%s: main sent %d events, want the one new event", label, len(events))
		}
		for _, diff := range diffMirrorAnswers(t, mirrorLiveRoute+"#"+label, any(mainFrame), any(coworkerFrame)) {
			t.Errorf("archive parity: %s", diff)
		}
	}
	reportAppended("new", mainStream.next("append"), coworkerStream.next("append"))
	reportAppended("resumed", mainResumed.next("append"), coworkerResumed.next("append"))
	for _, stream := range []*mirrorLiveStream{mainStream, coworkerStream, mainResumed, coworkerResumed} {
		stream.close()
	}
	mainReplay := openMirrorLive(t, "main replay", rt.mainURL, rt.mainCookie, mainCursor)
	coworkerReplay := openMirrorLive(t, "coworker replay", rt.coworkerURL, rt.coworkerCookie, coworkerCursor)
	mainReplay.next("ready")
	coworkerReplay.next("ready")
	reportAppended("replay", mainReplay.next("append"), coworkerReplay.next("append"))
	mainReplay.close()
	coworkerReplay.close()
}

// ownerEventsOnMain lists the owner's events in both of main's tables as "timestamp model tokens".
func ownerEventsOnMain(t *testing.T, main *keeperapp.App, ownerKey string, from, to time.Time) []string {
	t.Helper()
	var rows []struct {
		Timestamp   string
		Model       string
		TotalTokens int64
	}
	if err := main.DB.Raw(`SELECT CAST(timestamp AS TEXT) AS timestamp, model, total_tokens FROM usage_events WHERE api_group_key = @key
		UNION ALL SELECT CAST(timestamp AS TEXT), model, total_tokens FROM usage_events_archive WHERE api_group_key = @key`,
		map[string]any{"key": ownerKey}).Scan(&rows).Error; err != nil {
		t.Fatalf("list owner events on main: %v", err)
	}
	var events []string
	for _, row := range rows {
		at, err := timeutil.ParseStorageTime(row.Timestamp)
		if err != nil {
			t.Fatalf("parse owner event time: %v", err)
		}
		if at.Before(from) || !at.Before(to) {
			continue
		}
		events = append(events, fmt.Sprintf("%s %s %d", timeutil.FormatStorageTime(at), row.Model, row.TotalTokens))
	}
	sort.Strings(events)
	return events
}

// requireOwnerHistory requires the coworker login to see the owner's current and archived events once each.
func requireOwnerHistory(t *testing.T, rt mirrorRuntimes, fixture mirrorArchiveFixture, now time.Time) {
	t.Helper()
	cookie := mirrorCoworkerLogin(t, rt.coworkerURL)
	today := now.UTC().Truncate(24 * time.Hour)
	waitMirrorDiffs(t, func() []string {
		var diffs []string
		for _, window := range []struct {
			query    string
			from, to time.Time
		}{
			{fixture.sevenDays, today.AddDate(0, 0, -6), today.AddDate(0, 0, 1)},
			{fixture.archived, today.AddDate(0, 0, -89), today.AddDate(0, 0, -64)},
		} {
			want := ownerEventsOnMain(t, rt.main, fixture.ownerKey, window.from, window.to)
			if len(want) != ownerEventCount {
				t.Fatalf("main holds %d owner events in %s, want %d", len(want), window.query, ownerEventCount)
			}
			var got []string
			for _, page := range mirrorPages(t, rt.coworkerURL, cookie, "/api/v1/coworker/usage/events?cursor_mode=true&page_size=20&"+window.query) {
				for _, item := range page.(map[string]any)["events"].([]any) {
					event := item.(map[string]any)
					got = append(got, fmt.Sprintf("%v %v %.0f", event["timestamp"], event["model"], event["tokens"].(map[string]any)["total_tokens"]))
				}
			}
			sort.Strings(got)
			if strings.Join(got, "\n") != strings.Join(want, "\n") {
				diffs = append(diffs, fmt.Sprintf("owner events in %s: coworker %v, main %v", window.query, got, want))
			}
			sessions := mirrorGetJSON(t, rt.coworkerURL, cookie, "/api/v1/coworker/usage/sessions?"+window.query).(map[string]any)
			if fmt.Sprint(sessions["total_count"]) != "1" {
				diffs = append(diffs, fmt.Sprintf("owner sessions in %s: %v, want 1", window.query, sessions["total_count"]))
			}
		}
		for _, route := range []struct{ path, field string }{
			{"/api/v1/coworker/usage/overview", "total_requests"}, {"/api/v1/coworker/usage/cost-coverage", "requests"},
		} {
			total, found := mirrorFindJSONNumber(mirrorGetJSON(t, rt.coworkerURL, cookie, route.path+"?"+fixture.long), route.field)
			if !found || total != 3*ownerEventCount {
				diffs = append(diffs, fmt.Sprintf("owner %s of %s: %v (found %t), want %d", route.field, route.path, total, found, 3*ownerEventCount))
			}
		}
		return diffs
	})
}

// TestCoworkerMirrorArchivedEvents requires every synced admin answer to equal main's after main has
// archived events, when the coworker copied them before the archiving and when it starts empty after it.
func TestCoworkerMirrorArchivedEvents(t *testing.T) {
	for _, testCase := range []struct {
		name                 string
		copiedBeforeArchived bool
	}{
		{name: "archived after the copy", copiedBeforeArchived: true},
		{name: "first copy after archiving", copiedBeforeArchived: false},
	} {
		t.Run(testCase.name, func(t *testing.T) {
			now := time.Now().UTC().Truncate(time.Second)
			dir := t.TempDir()
			state := &mirrorCPAState{extraKeys: []string{archivedOnlyKey}}
			state.set(mirrorCodexFile(), mirrorClaudeFile(),
				mirrorCredentialFile(archivedOnlyCredential, "codex-archived.json", "archived@example.com", "codex", "Codex Archived"))
			cpaURL := mirrorStatefulCPA(t, state)
			mainDB := filepath.Join(dir, "main.db")
			mainCfg := pricingRuntimeConfig(t)
			mainCfg.SQLitePath, mainCfg.WorkDir, mainCfg.CPABaseURL, mainCfg.RedisQueueBatchSize = mainDB, dir, cpaURL, 100
			fixture := fillMainArchiveEvents(t, mainCfg, cpaURL, now)

			rt := startMirrorMain(t, dir, mainDB, cpaURL)
			if testCase.copiedBeforeArchived {
				startMirrorCoworker(t, &rt, dir, mainDB)
				waitMirrorFresh(t, rt.coworkerURL, rt.coworkerCookie, mirrorSyntheticTimeout)
				archiveOnMain(t, rt.main, now, fixture.archivedMain)
			} else {
				archiveOnMain(t, rt.main, now, fixture.archivedMain)
				startMirrorCoworker(t, &rt, dir, mainDB)
				waitMirrorFresh(t, rt.coworkerURL, rt.coworkerCookie, mirrorSyntheticTimeout)
			}

			requests := mirrorArchiveRequests(fixture)
			requireMirrorRouteTable(t, rt.coworker, requests)
			compareMirrorArchiveRequests(t, rt, requests)
			requireOwnerHistory(t, rt, fixture, now)
			compareMirrorLive(t, rt, fixture, now)

			// The coworker looks archived events up by main's id; main's own archive keeps no index.
			const archiveIndexes = `SELECT COUNT(*) FROM sqlite_master WHERE type = 'index' AND name = 'uniq_usage_events_archive_source_event_id'`
			if onMain, onCoworker := mirrorScalar(t, rt.main.DB, archiveIndexes), mirrorScalar(t, rt.coworker.DB, archiveIndexes); onMain != 0 || onCoworker != 1 {
				t.Fatalf("archive index count: main %d, coworker %d, want 0 and 1", onMain, onCoworker)
			}
		})
	}
}
