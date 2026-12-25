package test

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"math"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"testing"
	"time"

	keeperapp "cpa-usage-keeper/internal/app"
	"cpa-usage-keeper/internal/config"
	"cpa-usage-keeper/internal/cpa"
	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/pricing"
	"cpa-usage-keeper/internal/repository"
	repositorydto "cpa-usage-keeper/internal/repository/dto"
	"cpa-usage-keeper/internal/service"
	"cpa-usage-keeper/internal/timeutil"

	_ "github.com/mattn/go-sqlite3"
)

const (
	mirrorAdminPassword = "admin-password"
	// mirrorSnapshotEnv names the owner's production snapshot of main. The same variable
	// drives the phase-0 fixtures in internal/coworkersync.
	mirrorSnapshotEnv = "PHASE0_KEEPER_SNAPSHOT_DIR"
	// mirrorSnapshotZoneEnv names the IANA zone the snapshot was written in. Main writes
	// hour and day buckets as local-time text, so the test must run in that zone.
	mirrorSnapshotZoneEnv = "PHASE0_KEEPER_SNAPSHOT_TZ"
	// mirrorSyntheticTimeout bounds convergence on the small fixture.
	mirrorSyntheticTimeout = 20 * time.Second
	// mirrorRealTimeout bounds first sync and rollup catch-up on a production-sized database.
	mirrorRealTimeout = 15 * time.Minute
)

// mirrorCPA is the upstream seen by main. Only the metadata routes that main's own
// services read are answered; everything else is 404.
func mirrorCPA(t *testing.T) string {
	t.Helper()
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/v8/management/credentials":
			_, _ = io.WriteString(w, `{"files":[`+
				`{"auth_index":"auth-codex","name":"codex-owner.json","path":"/secret/codex-owner.json","email":"owner@example.com","type":"codex","provider":"codex","label":"Codex Owner","status":"active","source":"file"},`+
				`{"auth_index":"auth-claude","name":"claude-team.json","path":"/secret/claude-team.json","email":"team@example.com","type":"claude","provider":"claude","label":"Claude Team","status":"active","source":"file"}`+
				`]}`)
		case "/v8/management/config/access/api-keys":
			_, _ = io.WriteString(w, `["sk-native-1","sk-native-2"]`)
		default:
			w.WriteHeader(http.StatusNotFound)
			_, _ = io.WriteString(w, `{}`)
		}
	}))
	t.Cleanup(server.Close)
	return server.URL
}

// mirrorNotFoundCPA answers every upstream path with 404. The real-data case must not
// let main replace the owner's credentials or keys with fixture values.
func mirrorNotFoundCPA(t *testing.T) string {
	t.Helper()
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusNotFound)
		_, _ = io.WriteString(w, `{}`)
	}))
	t.Cleanup(server.Close)
	return server.URL
}

// mirrorUsageMessage is one CPA usage record as the redis inbox stores it.
func mirrorUsageMessage(id int, at time.Time, apiKey, authIndex, authType, model string, failed bool) string {
	return fmt.Sprintf(`{"timestamp":%q,"provider":"codex","auth_type":%q,"auth_index":%q,"api_key":%q,`+
		`"model":%q,"endpoint":"/v1/responses","request_id":"mirror-%d","execution_id":"exec-%d","session_id":"session-%d",`+
		`"executor_type":"CodexExecutor","source":"source-%d","latency_ms":120,"failed":%t,`+
		`"tokens":{"input_tokens":100,"output_tokens":50,"total_tokens":150}}`,
		at.UTC().Format(time.RFC3339Nano), authType, authIndex, apiKey, model, id, id, id%3, id, failed)
}

// fillMainThroughServices writes main's database with main's own services: metadata
// sync, redis inbox writer and processor, and the error event sink.
func fillMainThroughServices(t *testing.T, cfg config.Config, cpaURL string, now time.Time) {
	t.Helper()
	ctx := context.Background()
	db, err := repository.OpenDatabase(cfg)
	if err != nil {
		t.Fatalf("open main database: %v", err)
	}
	defer closeDatabasePoolTestDB(t, db)
	syncService := service.NewSyncServiceWithOptions(db, service.SyncServiceOptions{
		BaseURL:            cpaURL,
		Client:             cpa.NewClient(cpaURL, "test-only", 5*time.Second, false),
		PricingCatalog:     pricing.NewCatalog(pricing.EmptySnapshot()),
		CredentialMetadata: &service.CredentialMetadataCoordinator{},
		Now:                func() time.Time { return now },
	})
	// The fixture answers no provider endpoints; main reports that as a warning after
	// it has committed credentials and keys, which is the only error accepted here.
	if err := syncService.SyncMetadata(ctx); err != nil && !strings.HasPrefix(err.Error(), "fetch provider metadata") {
		t.Fatalf("main metadata sync: %v", err)
	}
	var inputs []repositorydto.RedisInboxInsert
	for id := 1; id <= 12; id++ {
		apiKey, authIndex := "sk-native-1", "auth-codex"
		if id%2 == 0 {
			apiKey, authIndex = "sk-native-2", "auth-claude"
		}
		inputs = append(inputs, repositorydto.RedisInboxInsert{
			Source:     "redis_subscribe:usage",
			RawMessage: mirrorUsageMessage(id, now.Add(-time.Duration(id)*time.Minute), apiKey, authIndex, "oauth", "gpt-5.4", id%5 == 0),
			PoppedAt:   now,
		})
	}
	if _, err := repository.InsertRedisUsageInboxMessages(db, inputs); err != nil {
		t.Fatalf("insert usage inbox: %v", err)
	}
	if _, err := syncService.ProcessRedisUsageInbox(ctx); err != nil {
		t.Fatalf("process usage inbox: %v", err)
	}
	errorPayload := fmt.Sprintf(`{"timestamp":%q,"provider":"codex","model":"gpt-5.4","auth_index":"auth-codex","status_code":429}`,
		now.Add(-2*time.Minute).UTC().Format(time.RFC3339Nano))
	if err := service.NewErrorEventService(db).StoreErrorEvent(ctx, errorPayload, now); err != nil {
		t.Fatalf("store error event: %v", err)
	}
}

// mirrorLogin returns the admin session cookie of one running app.
func mirrorLogin(t *testing.T, baseURL string) *http.Cookie {
	t.Helper()
	request, err := http.NewRequest(http.MethodPost, baseURL+"/api/v1/auth/login", strings.NewReader(fmt.Sprintf(`{"password":%q}`, mirrorAdminPassword)))
	if err != nil {
		t.Fatal(err)
	}
	request.Header.Set("Content-Type", "application/json")
	request.Header.Set("X-CPA-Usage-Keeper-Request", "fetch")
	response, err := (&http.Client{Timeout: 3 * time.Second}).Do(request)
	if err != nil {
		t.Fatal(err)
	}
	_ = response.Body.Close()
	if len(response.Cookies()) == 0 {
		t.Fatalf("admin login %s issued no cookie", baseURL)
	}
	return response.Cookies()[0]
}

// mirrorRuntimes is a running main and a running coworker. The coworker reads the
// main database named by coworkerSource, which is a separate copy in the real case.
type mirrorRuntimes struct {
	mainURL, coworkerURL       string
	mainCookie, coworkerCookie *http.Cookie
	main, coworker             *keeperapp.App
}

func startMirrorRuntimes(t *testing.T, dir, mainServeDB, coworkerSource, cpaURL string) mirrorRuntimes {
	t.Helper()
	rt := startMirrorMain(t, dir, mainServeDB, cpaURL)
	startMirrorCoworker(t, &rt, dir, coworkerSource)
	return rt
}

// startMirrorMain starts only main, for cases where main must run before the coworker copies it.
func startMirrorMain(t *testing.T, dir, mainServeDB, cpaURL string) mirrorRuntimes {
	t.Helper()
	mainCfg := pricingRuntimeConfig(t)
	mainCfg.SQLitePath = mainServeDB
	mainCfg.WorkDir = dir
	mainCfg.CPABaseURL = cpaURL
	mainCfg.AuthEnabled = true
	mainCfg.LoginPassword = mirrorAdminPassword
	mainCfg.AuthSessionTTL = time.Hour
	mainCfg.RedisQueueBatchSize = 100
	mainCfg.AppPort = freeLoopbackPort(t)
	mainApp, mainURL, _ := startPricingRuntime(t, mainCfg)
	waitPricingRuntimePhase(t, mainURL, "ready")
	return mirrorRuntimes{mainURL: mainURL, mainCookie: mirrorLogin(t, mainURL), main: mainApp}
}

// startMirrorCoworker starts the coworker on coworkerSource and adds it to rt.
func startMirrorCoworker(t *testing.T, rt *mirrorRuntimes, dir, coworkerSource string) {
	t.Helper()
	upstream := resilienceUpstream(t)
	coworkerCfg := pricingRuntimeConfig(t)
	coworkerCfg.MainSQLitePath = coworkerSource
	coworkerCfg.SQLitePath = filepath.Join(dir, "coworker.db")
	coworkerCfg.WorkDir = dir
	coworkerCfg.CreditManagerBaseURL = upstream.URL
	coworkerCfg.CreditManagerAdminKey = "secret"
	coworkerCfg.SyncInterval = 50 * time.Millisecond
	coworkerCfg.SyncReadOverlap = 30 * time.Minute
	coworkerCfg.SyncStaleAfter = 15 * time.Minute
	coworkerCfg.PricingStaleAfter = 180 * time.Second
	coworkerCfg.AuthEnabled = true
	coworkerCfg.LoginPassword = mirrorAdminPassword
	coworkerCfg.AuthSessionTTL = time.Hour
	coworkerCfg.CoworkerRevalidateInterval = time.Minute
	coworkerCfg.AppPort = freeLoopbackPort(t)
	coworker, coworkerURL, _ := startPricingRuntime(t, coworkerCfg)
	waitPricingRuntimePhase(t, coworkerURL, "ready")
	rt.coworkerURL, rt.coworkerCookie, rt.coworker = coworkerURL, mirrorLogin(t, coworkerURL), coworker
}

// waitMirrorFresh waits until the coworker reports fresh for every copied lane.
func waitMirrorFresh(t *testing.T, baseURL string, cookie *http.Cookie, timeout time.Duration) {
	t.Helper()
	deadline := time.Now().Add(timeout)
	// quota_percent_segments is reported under the quota_cycles lane, so it has no row of its own.
	lanes := []string{"usage_events", "cpa_api_keys", "usage_identities", "quota_cycles", "error_events"}
	var last struct {
		CoworkerSync struct {
			State  string `json:"state"`
			Tables []struct {
				Name       string `json:"name"`
				State      string `json:"state"`
				ErrorClass string `json:"error_class"`
			} `json:"tables"`
		} `json:"coworker_sync"`
	}
	for {
		status, body, _ := resilienceJSONRequest(t, http.MethodGet, baseURL+"/api/v1/status", cookie)
		if status == http.StatusOK && json.Unmarshal(body, &last) == nil {
			states := map[string]string{}
			for _, table := range last.CoworkerSync.Tables {
				states[table.Name] = table.State
			}
			ready := last.CoworkerSync.State == "fresh"
			for _, lane := range lanes {
				ready = ready && states[lane] == "fresh"
			}
			if ready {
				return
			}
		}
		if time.Now().After(deadline) {
			// Lane names, states and error classes only; no error text, which can carry names.
			t.Fatalf("coworker lanes never became fresh: state=%s tables=%+v", last.CoworkerSync.State, last.CoworkerSync.Tables)
		}
		time.Sleep(50 * time.Millisecond)
	}
}

// mirrorIgnoredKey skips the fields the parity comparison does not cover: cost fields
// come from Credit Manager on the coworker, and the event id is the coworker's own. The event
// cursors hold that local id and the time of the request.
func mirrorIgnoredKey(path, key string) bool {
	if strings.Contains(path, "/usage/events") {
		switch key {
		case "id", "next_cursor", "live_cursor", "snapshot_at":
			return true
		}
	}
	// next_cursor carries each side's own request time and local id; page two is compared by following it.
	if key == "next_cursor" && strings.Contains(path, "/usage/sessions") {
		return true
	}
	// data_time and generated_at are stamped with the clock of each answer, like response_time_ms.
	return strings.Contains(strings.ToLower(key), "cost") || key == "unpriced_count" || key == "pricing_style" || key == "response_time_ms" ||
		key == "data_time" || key == "generated_at"
}

// diffMirrorJSON records every differing path as "path: detail". The detail carries
// values, so callers that must not print values use reportMirrorDiffs with reveal false.
func diffMirrorJSON(path string, left, right any, diffs *[]string) {
	switch l := left.(type) {
	case map[string]any:
		r, ok := right.(map[string]any)
		if !ok {
			*diffs = append(*diffs, fmt.Sprintf("%s: type %T vs %T", path, left, right))
			return
		}
		keys := map[string]struct{}{}
		for k := range l {
			keys[k] = struct{}{}
		}
		for k := range r {
			keys[k] = struct{}{}
		}
		sorted := make([]string, 0, len(keys))
		for k := range keys {
			sorted = append(sorted, k)
		}
		sort.Strings(sorted)
		for _, k := range sorted {
			if mirrorIgnoredKey(path, k) {
				continue
			}
			lv, lok := l[k]
			rv, rok := r[k]
			if !lok || !rok {
				*diffs = append(*diffs, fmt.Sprintf("%s.%s: present main=%t coworker=%t", path, k, lok, rok))
				continue
			}
			diffMirrorJSON(path+"."+k, lv, rv, diffs)
		}
	case []any:
		r, ok := right.([]any)
		if !ok {
			*diffs = append(*diffs, fmt.Sprintf("%s: type %T vs %T", path, left, right))
			return
		}
		if strings.HasSuffix(path, ".model_efficiency") {
			// Rows are ordered by cost, which the coworker recalculates, so rows match by model.
			l, r = sortMirrorRowsByModel(l), sortMirrorRowsByModel(r)
		}
		if len(l) != len(r) {
			*diffs = append(*diffs, fmt.Sprintf("%s: length %d vs %d", path, len(l), len(r)))
		}
		for i := range l {
			if i < len(r) {
				diffMirrorJSON(fmt.Sprintf("%s[%d]", path, i), l[i], r[i], diffs)
			}
		}
	default:
		if mirrorFloatsWithinTolerance(path, left, right) || mirrorRealtimeTimesWithinTolerance(path, left, right) {
			return
		}
		if fmt.Sprint(left) != fmt.Sprint(right) {
			*diffs = append(*diffs, fmt.Sprintf("%s: main=%v coworker=%v", path, left, right))
		}
	}
}

// sortMirrorRowsByModel returns a copy of rows ordered by their model field.
func sortMirrorRowsByModel(rows []any) []any {
	sorted := append([]any(nil), rows...)
	sort.SliceStable(sorted, func(i, j int) bool {
		return fmt.Sprint(sorted[i].(map[string]any)["model"]) < fmt.Sprint(sorted[j].(map[string]any)["model"])
	})
	return sorted
}

// mirrorRealtimeTimesWithinTolerance accepts a second of difference in the timestamps of
// the realtime view. Its buckets are anchored on the clock of each request, so two
// requests made a few milliseconds apart cannot carry the same instant.
func mirrorRealtimeTimesWithinTolerance(path string, left, right any) bool {
	if !strings.Contains(path, "/usage/overview/realtime") {
		return false
	}
	l, lok := left.(string)
	r, rok := right.(string)
	if !lok || !rok {
		return false
	}
	lt, lerr := time.Parse(time.RFC3339Nano, l)
	rt, rerr := time.Parse(time.RFC3339Nano, r)
	if lerr != nil || rerr != nil {
		return false
	}
	return lt.Sub(rt).Abs() <= time.Second
}

// mirrorFloatsWithinTolerance accepts a relative error of 1e-9 on model speed, whose
// sums are accumulated in a different order on the two sides.
func mirrorFloatsWithinTolerance(path string, left, right any) bool {
	if !strings.Contains(path, ".model_speed") {
		return false
	}
	l, lok := left.(float64)
	r, rok := right.(float64)
	if !lok || !rok {
		return false
	}
	scale := math.Max(1, math.Max(math.Abs(l), math.Abs(r)))
	return math.Abs(l-r) <= 1e-9*scale
}

// mirrorRouteDiffs fetches one route from both apps and returns the differences once.
func mirrorRouteDiffs(t *testing.T, rt mirrorRuntimes, route string) []string {
	t.Helper()
	mainAnswer := mirrorGetJSON(t, rt.mainURL, rt.mainCookie, route)
	coworkerAnswer := mirrorGetJSON(t, rt.coworkerURL, rt.coworkerCookie, route)
	var diffs []string
	diffMirrorJSON(route, mainAnswer, coworkerAnswer, &diffs)
	if strings.HasPrefix(route, "/api/v1/usage/sessions") {
		diffs = append(diffs, mirrorSessionPageTwoDiffs(t, rt, route, mainAnswer, coworkerAnswer)...)
	}
	return diffs
}

// mirrorSessionPageTwoDiffs follows each side's own next_cursor. The cursor holds that side's request time and local id, so the two pages are not requested with one shared value.
func mirrorSessionPageTwoDiffs(t *testing.T, rt mirrorRuntimes, route string, mainAnswer, coworkerAnswer any) []string {
	t.Helper()
	mainCursor, mainHasMore := sessionNextCursor(mainAnswer)
	coworkerCursor, coworkerHasMore := sessionNextCursor(coworkerAnswer)
	if !mainHasMore && !coworkerHasMore {
		return nil
	}
	if mainHasMore != coworkerHasMore {
		return []string{route + "#page2: next page exists on one side only"}
	}
	mainPage := mirrorGetJSON(t, rt.mainURL, rt.mainCookie, route+"&cursor="+url.QueryEscape(mainCursor))
	coworkerPage := mirrorGetJSON(t, rt.coworkerURL, rt.coworkerCookie, route+"&cursor="+url.QueryEscape(coworkerCursor))
	var diffs []string
	diffMirrorJSON(route+"#page2", mainPage, coworkerPage, &diffs)
	return diffs
}

func sessionNextCursor(answer any) (string, bool) {
	object, ok := answer.(map[string]any)
	if !ok {
		return "", false
	}
	cursor, _ := object["next_cursor"].(string)
	return cursor, cursor != ""
}

// reportMirrorDiffs prints each difference. With reveal false only the field path is
// printed, with the count, so no value from the owner's snapshot reaches the output.
func reportMirrorDiffs(t *testing.T, route string, diffs []string, reveal bool) {
	t.Helper()
	for _, diff := range diffs {
		if reveal {
			t.Errorf("admin parity: %s", diff)
			continue
		}
		path, _, _ := strings.Cut(diff, ": ")
		t.Errorf("admin parity: field differs at %s", path)
	}
	if !reveal {
		t.Logf("route %s: %d differing field(s)", route, len(diffs))
	}
}

// mirrorGetJSON never prints the response body, which on the real data can carry names.
func mirrorGetJSON(t *testing.T, baseURL string, cookie *http.Cookie, path string) any {
	t.Helper()
	status, body, _ := resilienceJSONRequest(t, http.MethodGet, baseURL+path, cookie)
	if status != http.StatusOK {
		t.Fatalf("GET %s = %d (body not printed)", path, status)
	}
	var decoded any
	if err := json.Unmarshal(body, &decoded); err != nil {
		t.Fatalf("decode GET %s: %v", path, err)
	}
	return decoded
}

// compareMirrorRoutes requires every route to match main's answer after convergence.
// All routes share one deadline: each round polls the routes that still differ, and
// the routes that remain at the deadline are reported once.
func compareMirrorRoutes(t *testing.T, rt mirrorRuntimes, routes []string, timeout time.Duration, reveal bool) {
	t.Helper()
	deadline := time.Now().Add(timeout)
	pending := routes
	last := map[string][]string{}
	for len(pending) > 0 {
		var stillDiffering []string
		for _, route := range pending {
			diffs := mirrorRouteDiffs(t, rt, route)
			last[route] = diffs
			if len(diffs) > 0 {
				stillDiffering = append(stillDiffering, route)
			}
		}
		if len(stillDiffering) == 0 || time.Now().After(deadline) {
			break
		}
		pending = stillDiffering
		time.Sleep(200 * time.Millisecond)
	}
	for _, route := range routes {
		reportMirrorDiffs(t, route, last[route], reveal)
	}
}

// TestCoworkerMirrorAcceptanceAdminParity fills main through its own code, starts the
// real main and coworker runtimes, and requires every synced admin answer on the
// coworker to equal main's answer apart from cost fields.
func TestCoworkerMirrorAcceptanceAdminParity(t *testing.T) {
	now := time.Now().UTC().Truncate(time.Second)
	dir := t.TempDir()
	cpaURL := mirrorCPA(t)
	mainDB := filepath.Join(dir, "main.db")

	mainCfg := pricingRuntimeConfig(t)
	mainCfg.SQLitePath = mainDB
	mainCfg.WorkDir = dir
	mainCfg.CPABaseURL = cpaURL
	mainCfg.RedisQueueBatchSize = 100
	fillMainThroughServices(t, mainCfg, cpaURL, now)

	rt := startMirrorRuntimes(t, dir, mainDB, mainDB, cpaURL)
	waitMirrorFresh(t, rt.coworkerURL, rt.coworkerCookie, mirrorSyntheticTimeout)

	// Custom hour ranges start and end on hour boundaries and may not end in the future.
	hour := now.Truncate(time.Hour)
	window := fmt.Sprintf("range=custom&unit=hour&start=%s&end=%s",
		hour.Add(-22*time.Hour).Format(time.RFC3339), hour.Format(time.RFC3339))
	routes := []string{
		"/api/v1/usage/overview?" + window,
		"/api/v1/usage/overview/comparisons?" + window,
		"/api/v1/usage/analysis?" + window,
		"/api/v1/usage/activity?" + window,
		"/api/v1/usage/events?" + window,
		"/api/v1/usage/events/filters/models?" + window,
		"/api/v1/usage/events/filters/sources?" + window,
		"/api/v1/usage/identities",
		"/api/v1/usage/api-keys",
		"/api/v1/usage/api-keys/options",
		"/api/v1/usage/api-keys/settings",
	}
	compareMirrorRoutes(t, rt, routes, mirrorSyntheticTimeout, true)
}

// copyMirrorSnapshot stages main's snapshot trio into dir. The owner's files are only
// read; every write goes to the copy, which the test's temp dir removes.
func copyMirrorSnapshot(t *testing.T, sourceDir, dir string) string {
	t.Helper()
	if err := os.MkdirAll(dir, 0o700); err != nil {
		t.Fatalf("create snapshot copy dir: %v", err)
	}
	for _, suffix := range []string{"", "-wal", "-shm"} {
		data, err := os.ReadFile(filepath.Join(sourceDir, "app.db"+suffix))
		if err != nil {
			if suffix != "" && os.IsNotExist(err) {
				continue
			}
			t.Fatalf("read snapshot file app.db%s: %v", suffix, err)
		}
		if err := os.WriteFile(filepath.Join(dir, "app.db"+suffix), data, 0o600); err != nil {
			t.Fatalf("stage snapshot copy app.db%s: %v", suffix, err)
		}
	}
	return filepath.Join(dir, "app.db")
}

// mirrorCopiedRowCounts counts the rows of every copied table on the coworker. A
// round that writes nothing leaves these counts unchanged.
func mirrorCopiedRowCounts(t *testing.T, app *keeperapp.App) map[string]int64 {
	t.Helper()
	counts := map[string]int64{}
	for _, table := range []string{"usage_events", "usage_events_archive", "cpa_api_keys", "usage_identities", "quota_cycles", "quota_percent_segments", "error_events"} {
		var count int64
		if err := app.DB.Table(table).Count(&count).Error; err != nil {
			t.Fatalf("count copied table %s: %v", table, err)
		}
		counts[table] = count
	}
	return counts
}

// waitMirrorRollups waits until every rollup checkpoint has reached the highest
// usage event id, so the admin answers are compared after aggregation has caught up.
func waitMirrorRollups(t *testing.T, app *keeperapp.App, timeout time.Duration) {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for {
		var minCheckpoint, maxEventID, checkpoints int64
		err := app.DB.Raw(`SELECT COUNT(*), COALESCE(MIN(last_aggregated_usage_event_id), 0) FROM usage_aggregation_checkpoints`).Row().Scan(&checkpoints, &minCheckpoint)
		if err == nil {
			err = app.DB.Raw(`SELECT COALESCE(MAX(id), 0) FROM usage_events`).Row().Scan(&maxEventID)
		}
		if err != nil {
			t.Fatalf("read rollup checkpoints: %v", err)
		}
		if checkpoints == 4 && minCheckpoint >= maxEventID {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("rollup checkpoints did not reach the highest event id: checkpoints=%d min=%d max=%d", checkpoints, minCheckpoint, maxEventID)
		}
		time.Sleep(200 * time.Millisecond)
	}
}

// mirrorTableDigest returns the row count and a digest of every row of one table in
// one database. Only the count and the digest leave this function, never the values.
func mirrorTableDigest(t *testing.T, path, table string) (int64, string) {
	t.Helper()
	db, err := sql.Open("sqlite3", "file:"+filepath.ToSlash(path)+"?mode=ro")
	if err != nil {
		t.Fatalf("open %s digest source: %v", table, err)
	}
	defer db.Close()
	rows, err := db.Query(`SELECT * FROM ` + table + ` ORDER BY 1`)
	if err != nil {
		t.Fatalf("digest query %s: %v", table, err)
	}
	defer rows.Close()
	columns, err := rows.Columns()
	if err != nil {
		t.Fatalf("digest columns %s: %v", table, err)
	}
	hash := sha256.New()
	var count int64
	values := make([]any, len(columns))
	pointers := make([]any, len(columns))
	for index := range values {
		pointers[index] = &values[index]
	}
	for rows.Next() {
		if err := rows.Scan(pointers...); err != nil {
			t.Fatalf("digest scan %s: %v", table, err)
		}
		fmt.Fprintf(hash, "%#v\n", values)
		count++
	}
	if err := rows.Err(); err != nil {
		t.Fatalf("digest rows %s: %v", table, err)
	}
	return count, hex.EncodeToString(hash.Sum(nil))
}

// quotaHistoryRoutes lists the quota history route of each active credential account, up
// to a small limit, so the owner's full account list is not walked in one run.
func quotaHistoryRoutes(t *testing.T, app *keeperapp.App, limit int) []string {
	t.Helper()
	var authIndexes []string
	if err := app.DB.Raw(`SELECT identity FROM usage_identities WHERE auth_type = ? AND is_deleted = ? ORDER BY identity LIMIT ?`,
		entities.UsageIdentityAuthTypeCredential, false, limit).Scan(&authIndexes).Error; err != nil {
		t.Fatalf("list quota history accounts: %v", err)
	}
	routes := make([]string, 0, len(authIndexes))
	for _, authIndex := range authIndexes {
		routes = append(routes, "/api/v1/quota/history/"+url.PathEscape(authIndex))
	}
	return routes
}

// TestCoworkerMirrorRealSnapshotParity runs the admin parity comparison on temporary
// copies of the owner's production snapshot of main. It skips without the snapshot.
// Output names fields and counts only; the snapshot holds real names and keys.
func TestCoworkerMirrorRealSnapshotParity(t *testing.T) {
	sourceDir := strings.TrimSpace(os.Getenv(mirrorSnapshotEnv))
	if sourceDir == "" {
		t.Skipf("%s not set: no production snapshot of main, so the real-data case was not run", mirrorSnapshotEnv)
	}
	if _, err := os.Stat(filepath.Join(sourceDir, "app.db")); err != nil {
		t.Skipf("no app.db in the production snapshot directory: the real-data case was not run")
	}
	zoneName := strings.TrimSpace(os.Getenv(mirrorSnapshotZoneEnv))
	if zoneName == "" {
		t.Fatalf("%s must name the IANA zone the snapshot was written in", mirrorSnapshotZoneEnv)
	}
	zone, err := time.LoadLocation(zoneName)
	if err != nil {
		t.Fatalf("load snapshot zone: %v", err)
	}
	previousLocal := time.Local
	time.Local = zone
	t.Cleanup(func() { time.Local = previousLocal })

	dir := t.TempDir()
	cpaURL := mirrorNotFoundCPA(t)
	// Main serves one copy and the coworker reads another, so the app's own writes to
	// its copy do not change the source the coworker copies.
	serveDB := copyMirrorSnapshot(t, sourceDir, filepath.Join(dir, "main-serve"))
	sourceDB := copyMirrorSnapshot(t, sourceDir, filepath.Join(dir, "coworker-source"))

	startedAt := time.Now()
	rt := startMirrorRuntimes(t, dir, serveDB, sourceDB, cpaURL)
	waitMirrorFresh(t, rt.coworkerURL, rt.coworkerCookie, mirrorRealTimeout)
	t.Logf("first sync reached fresh after %s (includes startup)", time.Since(startedAt).Round(time.Millisecond))
	waitMirrorRollups(t, rt.coworker, mirrorRealTimeout)

	// Day unit: the production window is the last seven days, ending today in the snapshot zone.
	now := time.Now().In(zone)
	today := time.Date(now.Year(), now.Month(), now.Day(), 0, 0, 0, 0, zone)
	window := fmt.Sprintf("range=custom&unit=day&start=%s&end=%s",
		today.AddDate(0, 0, -6).Format(time.DateOnly), today.Format(time.DateOnly))
	routes := []string{
		"/api/v1/usage/overview?" + window,
		"/api/v1/usage/overview/comparisons?" + window,
		"/api/v1/usage/overview/realtime",
		"/api/v1/usage/analysis?" + window,
		"/api/v1/usage/analysis/latency?" + window,
		"/api/v1/usage/activity?" + window,
		"/api/v1/usage/events?" + window,
		"/api/v1/usage/events/filters/models?" + window,
		"/api/v1/usage/events/filters/sources?" + window,
		"/api/v1/usage/sessions?" + window,
		"/api/v1/usage/identities",
		"/api/v1/usage/api-keys",
		"/api/v1/usage/api-keys/options",
		"/api/v1/usage/api-keys/settings",
	}
	routes = append(routes, quotaHistoryRoutes(t, rt.coworker, 3)...)
	compareMirrorRoutes(t, rt, routes, mirrorRealTimeout, false)

	// Main's request total must equal the raw events stored in the same window, in the snapshot zone.
	mainOverview := mirrorGetJSON(t, rt.mainURL, rt.mainCookie, "/api/v1/usage/overview?"+window)
	mainTotal, found := mirrorFindJSONNumber(mainOverview, "total_requests")
	if !found {
		t.Fatalf("main overview answer has no total_requests field")
	}
	if rawTotal := mirrorRawEventCount(t, serveDB, today.AddDate(0, 0, -6), today.AddDate(0, 0, 1)); float64(rawTotal) != mainTotal {
		t.Errorf("main total_requests=%d, raw events stored in the window=%d", int64(mainTotal), rawTotal)
	}

	// Main's own keys and identities must still equal the snapshot: the stub answers 404,
	// so main may not replace them.
	for _, table := range []string{"cpa_api_keys", "usage_identities"} {
		serveCount, serveDigest := mirrorTableDigest(t, serveDB, table)
		sourceCount, sourceDigest := mirrorTableDigest(t, sourceDB, table)
		if serveCount != sourceCount || serveDigest != sourceDigest {
			t.Errorf("main table %s changed from the snapshot: rows %d vs %d, digest equal=%t", table, serveCount, sourceCount, serveDigest == sourceDigest)
		}
	}

	// Let one more round run over the unchanged source and require no copied row change.
	before := mirrorCopiedRowCounts(t, rt.coworker)
	time.Sleep(2 * time.Second)
	after := mirrorCopiedRowCounts(t, rt.coworker)
	for table, count := range before {
		if after[table] != count {
			t.Errorf("no-change rounds changed row count of %s: %d -> %d", table, count, after[table])
		}
	}
}

// mirrorRawEventCount counts the stored usage events whose timestamp lies in [start, end).
// Only the count leaves this function; no timestamp or other value is printed.
func mirrorRawEventCount(t *testing.T, path string, start, end time.Time) int64 {
	t.Helper()
	db, err := sql.Open("sqlite3", "file:"+filepath.ToSlash(path)+"?mode=ro")
	if err != nil {
		t.Fatalf("open raw event count source: %v", err)
	}
	defer db.Close()
	rows, err := db.Query(`SELECT timestamp FROM usage_events`)
	if err != nil {
		t.Fatalf("query raw event timestamps: %v", err)
	}
	defer rows.Close()
	var count int64
	for rows.Next() {
		var stored string
		if err := rows.Scan(&stored); err != nil {
			t.Fatalf("scan raw event timestamp: %v", err)
		}
		at, err := timeutil.ParseStorageTime(stored)
		if err != nil {
			t.Fatalf("parse stored event timestamp: %v", err)
		}
		if !at.Before(start) && at.Before(end) {
			count++
		}
	}
	if err := rows.Err(); err != nil {
		t.Fatalf("iterate raw event timestamps: %v", err)
	}
	return count
}

// mirrorFindJSONNumber returns the first number stored under key anywhere in a decoded answer.
func mirrorFindJSONNumber(value any, key string) (float64, bool) {
	switch typed := value.(type) {
	case map[string]any:
		if number, ok := typed[key].(float64); ok {
			return number, true
		}
		for _, child := range typed {
			if number, ok := mirrorFindJSONNumber(child, key); ok {
				return number, true
			}
		}
	case []any:
		for _, child := range typed {
			if number, ok := mirrorFindJSONNumber(child, key); ok {
				return number, true
			}
		}
	}
	return 0, false
}
