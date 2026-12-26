package test

import (
	"context"
	"database/sql"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	keeperapp "cpa-usage-keeper/internal/app"
	"cpa-usage-keeper/internal/config"
	"cpa-usage-keeper/internal/coworkerpricing"
	"cpa-usage-keeper/internal/coworkersync"
	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/overview"
	"cpa-usage-keeper/internal/quota"
	"cpa-usage-keeper/internal/repository"
)

const resilienceTestKID = "aaaaaaaaaaaaaaaa"
const resilienceTestKey = "tk-" + resilienceTestKID + "-resilience-secret"

func createResilienceSourceDB(t *testing.T, path string) *sql.DB {
	t.Helper()
	db, err := sql.Open("sqlite3", fmt.Sprintf("file:%s", path))
	if err != nil {
		t.Fatalf("open resilience source: %v", err)
	}
	t.Cleanup(func() { db.Close() })
	statements := []string{
		`CREATE TABLE usage_events (
			id INTEGER PRIMARY KEY,
			timestamp TEXT, created_at TEXT, api_group_key TEXT, access_provider TEXT, provider TEXT,
			endpoint TEXT, auth_type TEXT, request_id TEXT, session_id TEXT, client_ip TEXT, user_agent TEXT,
			model TEXT, response_model TEXT, service_tier TEXT, effective_service_tier TEXT, auth_index TEXT,
			failed INTEGER, status_code INTEGER, latency_ms INTEGER, input_tokens INTEGER, output_tokens INTEGER,
			reasoning_tokens INTEGER, cached_tokens INTEGER, cache_read_tokens INTEGER, cache_creation_tokens INTEGER,
			total_tokens INTEGER, cost_usd REAL, cost_available INTEGER, source TEXT, stream INTEGER, generate INTEGER,
			reasoning_effort TEXT, executor_type TEXT, is_native_key INTEGER
		)`,
		`CREATE TABLE usage_identities (id INTEGER PRIMARY KEY, name TEXT, auth_type INTEGER, identity TEXT, type TEXT, provider TEXT, lookup_key TEXT)`,
		`CREATE TABLE schema_migrations (version TEXT PRIMARY KEY, applied_at DATETIME NOT NULL)`,
	}
	for _, statement := range statements {
		if _, err := db.Exec(statement); err != nil {
			t.Fatalf("create resilience source schema: %v", err)
		}
	}
	for i := 0; i < 77; i++ {
		if _, err := db.Exec(`INSERT INTO schema_migrations (version, applied_at) VALUES (?, ?)`,
			fmt.Sprintf("2026%05d_pinned", i), time.Now()); err != nil {
			t.Fatalf("seed resilience ledger: %v", err)
		}
	}
	return db
}

func insertResilienceSourceEvent(t *testing.T, db *sql.DB, id int64, ts time.Time) {
	t.Helper()
	stored := ts.UTC().Format("2006-01-02 15:04:05")
	_, err := db.Exec(`INSERT INTO usage_events (
		id, timestamp, created_at, api_group_key, provider, endpoint, auth_type, request_id,
		session_id, model, response_model, service_tier, effective_service_tier, auth_index,
		failed, latency_ms, input_tokens, output_tokens, reasoning_tokens, cached_tokens,
		cache_read_tokens, cache_creation_tokens, total_tokens, source
	) VALUES (?, ?, ?, '', 'anthropic', '/v1/messages', 'api_key', ?, '', 'claude-resilience', 'claude-resilience', '', '', 'idx-1', 0, 120, 100, 50, 0, 0, 0, 0, 150, 'test')`,
		id, stored, stored, fmt.Sprintf("req-resilience-%d", id))
	if err != nil {
		t.Fatalf("insert resilience event %d: %v", id, err)
	}
}

func resilienceUpstream(t *testing.T) *httptest.Server {
	t.Helper()
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch {
		case strings.HasSuffix(r.URL.Path, "/credit-manager/keys"):
			_, _ = io.WriteString(w, fmt.Sprintf(`{"items":[{"id":"key-id-1","kid":%q,"enabled":true,"revoked_at":null,"expires_at":null,"created_at":"2026-11-01T00:00:00Z"}],"page":1,"page_size":100,"total":1,"total_pages":1}`, resilienceTestKID))
		case strings.HasSuffix(r.URL.Path, "/credit-manager/lookup/data"):
			if r.Header.Get("Authorization") != "Bearer "+resilienceTestKey {
				w.WriteHeader(http.StatusUnauthorized)
				_, _ = io.WriteString(w, `{"error":"invalid"}`)
				return
			}
			if r.URL.Query().Get("recent_only") == "1" {
				_, _ = io.WriteString(w, `{"recent_usage":[],"recent_pagination":{"page":1,"page_size":1,"total":0,"total_pages":0}}`)
				return
			}
			w.WriteHeader(http.StatusNotFound)
			_, _ = io.WriteString(w, `{}`)
		case strings.HasSuffix(r.URL.Path, "/credit-manager/auth-quotas"):
			_, _ = io.WriteString(w, `{"items":[],"page":1,"page_size":24,"total":0,"total_pages":0}`)
		default:
			w.WriteHeader(http.StatusNotFound)
			_, _ = io.WriteString(w, `{}`)
		}
	}))
	t.Cleanup(server.Close)
	return server
}

func resilienceJSONRequest(t *testing.T, method, target string, cookie *http.Cookie) (int, []byte, *http.Response) {
	t.Helper()
	request, err := http.NewRequest(method, target, nil)
	if err != nil {
		t.Fatal(err)
	}
	request.Header.Set("X-CPA-Usage-Keeper-Request", "fetch")
	if cookie != nil {
		request.AddCookie(cookie)
	}
	response, err := (&http.Client{Timeout: 3 * time.Second}).Do(request)
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	data, err := io.ReadAll(response.Body)
	if err != nil {
		t.Fatal(err)
	}
	return response.StatusCode, data, response
}

// TestCoworkerModeBootsWithMissingMainAndRecovers proves the coordinator
// acceptance: a coworker install boots and serves /readyz and coworker routes
// with awaiting_first_sync while Main SQLite is absent, then recovers and
// imports source rows exactly once when the file appears.
func TestCoworkerModeBootsWithMissingMainAndRecovers(t *testing.T) {
	upstream := resilienceUpstream(t)
	dir := t.TempDir()
	mainPath := filepath.Join(dir, "main-missing.db")

	cfg := pricingRuntimeConfig(t)
	cfg.MainSQLitePath = mainPath
	// Backfill stages a private copy under WORK_DIR; production config always
	// resolves it (default ./data), so the fixture must provide one too.
	cfg.WorkDir = dir
	cfg.CreditManagerBaseURL = upstream.URL
	cfg.CreditManagerAdminKey = "secret"
	cfg.SyncInterval = 50 * time.Millisecond
	cfg.SyncReadOverlap = 30 * time.Minute
	cfg.SyncStaleAfter = 15 * time.Minute
	cfg.PricingStaleAfter = 180 * time.Second
	cfg.AuthEnabled = true
	cfg.LoginPassword = "admin-password"
	cfg.AuthSessionTTL = time.Hour
	cfg.CoworkerRevalidateInterval = time.Minute

	app, baseURL, _ := startPricingRuntime(t, cfg)
	waitPricingRuntimePhase(t, baseURL, "ready")

	if status, body := pricingRuntimeRequest(t, http.MethodGet, baseURL+"/readyz", nil); status != http.StatusOK {
		t.Fatalf("readyz with missing Main: %d %s", status, body)
	}
	if app.CoworkerSync == nil {
		t.Fatal("coworker sync scheduler must be wired in coworker mode")
	}
	if app.CoworkerInventorySync == nil {
		t.Fatal("coworker key inventory runner must be wired in coworker mode")
	}

	// Coworker login works while Main is absent: the session and reads only
	// depend on the local database and CM upstream.
	loginRequest, err := http.NewRequest(http.MethodPost, baseURL+"/api/v1/auth/coworker-login", strings.NewReader(fmt.Sprintf(`{"key":%q}`, resilienceTestKey)))
	if err != nil {
		t.Fatal(err)
	}
	loginRequest.Header.Set("Content-Type", "application/json")
	loginRequest.Header.Set("X-CPA-Usage-Keeper-Request", "fetch")
	loginResponse, err := (&http.Client{Timeout: 3 * time.Second}).Do(loginRequest)
	if err != nil {
		t.Fatalf("coworker login: %v", err)
	}
	loginBody, _ := io.ReadAll(loginResponse.Body)
	_ = loginResponse.Body.Close()
	if loginResponse.StatusCode != http.StatusOK {
		t.Fatalf("coworker login status %d: %s", loginResponse.StatusCode, loginBody)
	}
	var cookie *http.Cookie
	for _, c := range loginResponse.Cookies() {
		if c.Name == "cpa_usage_keeper_coworker_session" {
			cookie = c
		}
	}
	if cookie == nil {
		t.Fatal("coworker login did not issue the install-specific session cookie")
	}

	// Wait until the scheduler has attempted an open, then assert the
	// awaiting_first_sync contract on the served route.
	deadline := time.Now().Add(5 * time.Second)
	var overviewData []byte
	for {
		status, body, _ := resilienceJSONRequest(t, http.MethodGet, baseURL+"/api/v1/coworker/usage/status", cookie)
		if status != http.StatusOK {
			t.Fatalf("status with missing Main: %d %s", status, body)
		}
		overviewData = body
		var decoded struct {
			Sync map[string]any `json:"sync"`
		}
		if err := json.Unmarshal(body, &decoded); err == nil {
			if decoded.Sync["state"] == "awaiting_first_sync" && decoded.Sync["last_attempt_at"] != nil {
				if decoded.Sync["source_available"] != false {
					t.Fatalf("source_available must be false while Main is missing: %v", decoded.Sync)
				}
				if decoded.Sync["stale"] != false {
					t.Fatalf("stale must stay false inside the threshold: %v", decoded.Sync)
				}
				break
			}
		}
		if time.Now().After(deadline) {
			t.Fatalf("status never reached awaiting_first_sync with an attempt: %s", overviewData)
		}
		time.Sleep(20 * time.Millisecond)
	}

	// Main appears with events: the next round backfills them and freshness
	// turns fresh.
	sourceDB := createResilienceSourceDB(t, mainPath)
	now := time.Now()
	for id := int64(1); id <= 3; id++ {
		insertResilienceSourceEvent(t, sourceDB, id, now.Add(-time.Duration(id)*time.Minute))
	}

	deadline = time.Now().Add(10 * time.Second)
	for {
		status, body, _ := resilienceJSONRequest(t, http.MethodGet, baseURL+"/api/v1/coworker/usage/status", cookie)
		if status == http.StatusOK {
			var decoded struct {
				Sync    map[string]any `json:"sync"`
				Summary map[string]any `json:"summary"`
			}
			if err := json.Unmarshal(body, &decoded); err == nil && decoded.Sync["state"] == "fresh" {
				if decoded.Sync["source_available"] != true {
					t.Fatalf("source_available must be true after recovery: %v", decoded.Sync)
				}
				break
			}
		}
		if time.Now().After(deadline) {
			t.Fatalf("freshness never recovered to fresh; last body: %s", body)
		}
		time.Sleep(20 * time.Millisecond)
	}

	if err := coworkerpricing.NewSnapshotStore(app.DB).Replace("rev-1", []byte(`{"items":[]}`), time.Now()); err != nil {
		t.Fatalf("seed price snapshot: %v", err)
	}
	assertAdminStatusFromScheduler(t, baseURL)

	// Recovered events land exactly once and belong to the source owner (no
	// owner group key here means coworker routes see no foreign rows); verify
	// the local mirror directly for duplicate-free recovery.
	var count, distinctSources int64
	if err := app.DB.Table("usage_events").Count(&count).Error; err != nil {
		t.Fatalf("count recovered events: %v", err)
	}
	if err := app.DB.Table("usage_events").Select("COUNT(DISTINCT source_event_id)").Row().Scan(&distinctSources); err != nil {
		t.Fatalf("count distinct source ids: %v", err)
	}
	if count != 3 || distinctSources != 3 {
		t.Fatalf("recovered events count=%d distinct source ids=%d, want 3/3", count, distinctSources)
	}
}

// assertAdminStatusFromScheduler proves the app hands scheduler, table and price
// state to the admin status route.
func assertAdminStatusFromScheduler(t *testing.T, baseURL string) {
	t.Helper()
	login, err := http.NewRequest(http.MethodPost, baseURL+"/api/v1/auth/login", strings.NewReader(`{"password":"admin-password"}`))
	if err != nil {
		t.Fatal(err)
	}
	login.Header.Set("Content-Type", "application/json")
	login.Header.Set("X-CPA-Usage-Keeper-Request", "fetch")
	response, err := (&http.Client{Timeout: 3 * time.Second}).Do(login)
	if err != nil {
		t.Fatalf("admin login: %v", err)
	}
	_ = response.Body.Close()
	if response.StatusCode != http.StatusNoContent || len(response.Cookies()) == 0 {
		t.Fatalf("admin login status %d with %d cookies", response.StatusCode, len(response.Cookies()))
	}
	deadline := time.Now().Add(10 * time.Second)
	for {
		status, body, _ := resilienceJSONRequest(t, http.MethodGet, baseURL+"/api/v1/status", response.Cookies()[0])
		if status != http.StatusOK {
			t.Fatalf("admin status: %d %s", status, body)
		}
		var decoded struct {
			Running      bool `json:"running"`
			ReadOnly     bool `json:"read_only"`
			CoworkerSync struct {
				State           string `json:"state"`
				SourceAvailable bool   `json:"source_available"`
				Tables          []struct {
					Name       string `json:"name"`
					State      string `json:"state"`
					ErrorClass string `json:"error_class"`
				} `json:"tables"`
				Pricing struct {
					FetchedAt *time.Time `json:"fetched_at"`
					Stale     bool       `json:"stale"`
				} `json:"pricing"`
			} `json:"coworker_sync"`
		}
		if err := json.Unmarshal(body, &decoded); err != nil {
			t.Fatalf("decode admin status: %v", err)
		}
		sync := decoded.CoworkerSync
		states := make(map[string]string, len(sync.Tables))
		for _, table := range sync.Tables {
			states[table.Name] = table.State + "/" + table.ErrorClass
		}
		// This source has no cpa_api_keys table, so that one table fails.
		if decoded.Running && decoded.ReadOnly && sync.State == "fresh" && sync.SourceAvailable &&
			states["usage_events"] == "fresh/" && states["cpa_api_keys"] == "failed/source_schema" &&
			sync.Pricing.FetchedAt != nil && !sync.Pricing.Stale {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("admin status never reported the scheduler state: %s", body)
		}
		time.Sleep(20 * time.Millisecond)
	}
}

// countingCPA is a fake CPA that records every request it receives.
type countingCPA struct {
	mu    sync.Mutex
	calls []string
}

func newCountingCPA(t *testing.T) (*countingCPA, string) {
	t.Helper()
	fake := &countingCPA{}
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		call := r.Method + " " + r.URL.Path
		if r.URL.RawQuery != "" {
			call += "?" + r.URL.RawQuery
		}
		fake.mu.Lock()
		fake.calls = append(fake.calls, call)
		fake.mu.Unlock()
		w.Header().Set("Content-Type", "application/json")
		if strings.HasSuffix(r.URL.Path, "/observability/usage/queue") {
			_, _ = io.WriteString(w, `[]`)
			return
		}
		w.WriteHeader(http.StatusNotFound)
		_, _ = io.WriteString(w, `{}`)
	}))
	t.Cleanup(server.Close)
	return fake, server.URL
}

// isInventoryCall reports the read-only calls of the connected accounts
// inventory, the only background CPA reader of a coworker install. The metadata
// sync reads the credentials list without a page query.
func isInventoryCall(call string) bool {
	path, paged := strings.CutPrefix(call, "GET /v8/management/")
	if !paged {
		return false
	}
	for _, exact := range []string{"config/api-keys", "config/oauth/model-alias", "config/routing/strategy"} {
		if path == exact {
			return true
		}
	}
	return strings.HasPrefix(path, "credentials?") || strings.HasPrefix(path, "credentials/models?")
}

func (f *countingCPA) count(match func(string) bool) int {
	f.mu.Lock()
	defer f.mu.Unlock()
	total := 0
	for _, call := range f.calls {
		if match(call) {
			total++
		}
	}
	return total
}

func (f *countingCPA) unexpected() []string {
	f.mu.Lock()
	defer f.mu.Unlock()
	var out []string
	for _, call := range f.calls {
		if !isInventoryCall(call) {
			out = append(out, call)
		}
	}
	return out
}

func (f *countingCPA) waitFor(t *testing.T, what string, match func(string) bool, count int) {
	t.Helper()
	deadline := time.Now().Add(10 * time.Second)
	for f.count(match) < count {
		if time.Now().After(deadline) {
			t.Fatalf("CPA received fewer than %d %s calls", count, what)
		}
		time.Sleep(20 * time.Millisecond)
	}
}

// seedAutoRefreshState writes one Codex account with an open quota cycle and
// turns quota auto refresh on, as a database once used by a main keeper holds.
func seedAutoRefreshState(t *testing.T, cfg config.Config) {
	t.Helper()
	db, err := repository.OpenDatabase(cfg)
	if err != nil {
		t.Fatalf("open seed database: %v", err)
	}
	observedAt := time.Now().UTC().Truncate(time.Second).Add(-time.Minute)
	resetAt := observedAt.Add(time.Hour)
	cycle := entities.QuotaCycle{Provider: "codex", AuthIndex: "auth-codex", QuotaKey: "rate_limit.primary_window", WindowSeconds: 18000,
		ResetAtSource: entities.QuotaResetAtSourceAbsolute, WindowStartedAt: resetAt.Add(-5 * time.Hour), ResetAt: resetAt,
		FirstObservedAt: observedAt, LastObservedAt: observedAt, CreatedAt: observedAt, UpdatedAt: observedAt}
	enabled, schedule := "true", `{"unit":"minute","value":1}`
	for _, row := range []any{
		&entities.UsageIdentity{Name: "codex", AuthType: entities.UsageIdentityAuthTypeCredential, Identity: "auth-codex", Type: "codex", Provider: "codex"},
		&cycle,
		&entities.AppSetting{SettingKey: "quota.auto_refresh.enabled", Value: &enabled, ValueType: entities.AppSettingValueTypeBool},
		&entities.AppSetting{SettingKey: "quota.auto_refresh.schedule", Value: &schedule, ValueType: entities.AppSettingValueTypeJSON},
	} {
		if err := db.Create(row).Error; err != nil {
			t.Fatalf("seed %T: %v", row, err)
		}
	}
	if err := db.Create(&entities.QuotaPercentSegment{CycleID: cycle.ID, RemainingPercent: 30, FirstObservedAt: observedAt, LastObservedAt: observedAt,
		ObservationCount: 1, CreatedAt: observedAt, UpdatedAt: observedAt}).Error; err != nil {
		t.Fatalf("seed segment: %v", err)
	}
	closeDatabasePoolTestDB(t, db)
}

// quotaJobs are the quota entry points background jobs use.
type quotaJobs interface {
	RunAutoRefresh(context.Context) error
	WaitRefreshTasks()
	TryAppendUsageHeaderSnapshots([]*quota.UsageHeaderSnapshot) bool
}

func quotaJobsOf(t *testing.T, app *keeperapp.App) quotaJobs {
	t.Helper()
	jobs, ok := app.QuotaService.(quotaJobs)
	if !ok {
		t.Fatalf("quota service %T lacks the background entry points", app.QuotaService)
	}
	return jobs
}

func coworkerResilienceConfig(t *testing.T, upstreamURL string) config.Config {
	t.Helper()
	dir := t.TempDir()
	cfg := pricingRuntimeConfig(t)
	cfg.MainSQLitePath = filepath.Join(dir, "main-missing.db")
	cfg.WorkDir = dir
	cfg.CreditManagerBaseURL = upstreamURL
	cfg.CreditManagerAdminKey = "secret"
	cfg.SyncInterval = 50 * time.Millisecond
	cfg.SyncReadOverlap = 30 * time.Minute
	cfg.SyncStaleAfter = 15 * time.Minute
	cfg.PricingStaleAfter = 180 * time.Second
	return cfg
}

func TestCoworkerAppMakesNoMetadataQuotaOrCredentialCall(t *testing.T) {
	fake, cpaURL := newCountingCPA(t)
	cfg := coworkerResilienceConfig(t, resilienceUpstream(t).URL)
	cfg.CPABaseURL = cpaURL
	seedAutoRefreshState(t, cfg)
	cfg.AppPort = freeLoopbackPort(t)
	app, baseURL, _ := startPricingRuntime(t, cfg)
	waitPricingRuntimePhase(t, baseURL, "ready")

	jobs := quotaJobsOf(t, app)
	if jobs.TryAppendUsageHeaderSnapshots([]*quota.UsageHeaderSnapshot{{AuthIndex: "auth-codex", ObservedAt: time.Now()}}) {
		t.Fatal("coworker quota service accepted a header observation")
	}
	if err := jobs.RunAutoRefresh(context.Background()); err != nil {
		t.Fatalf("run auto refresh: %v", err)
	}
	app.MetadataSync.NotifyIngestConnected()

	status, body := pricingRuntimeRequest(t, http.MethodPost, baseURL+"/api/v1/quota/cache", []byte(`{"auth_indexes":["auth-codex"]}`))
	if status != http.StatusOK || !strings.Contains(string(body), `"usedPercent":70`) {
		t.Fatalf("quota cache = %d %s, want the card from quota_cycles", status, body)
	}
	const refused = `{"error":"this instance shows the main keeper read-only","code":"read_only_mirror"}`
	for _, route := range []string{
		"PATCH /api/v1/credentials/status",
		"DELETE /api/v1/credentials",
		"PATCH /api/v1/credentials/auth-codex/status",
		"PATCH /api/v1/credentials/auth-codex/priority",
		"PATCH /api/v1/ai-providers/auth-codex/status",
		"PATCH /api/v1/ai-providers/auth-codex/priority",
		"POST /api/v1/quota/refresh",
		"POST /api/v1/quota/reset",
		"GET /api/v1/quota/reset-credits/auth-codex",
		"GET /api/v1/quota/claude-reset-grants/auth-codex",
	} {
		method, path, _ := strings.Cut(route, " ")
		payload := []byte(`{"names":["a.json"],"disabled":true,"priority":1,"auth_index":"auth-codex","auth_indexes":["auth-codex"]}`)
		status, body := pricingRuntimeRequest(t, method, baseURL+path, payload)
		if status != http.StatusForbidden || string(body) != refused {
			t.Errorf("%s = %d %s, want 403 %s", route, status, body, refused)
		}
	}

	fake.waitFor(t, "inventory", isInventoryCall, 10)
	jobs.WaitRefreshTasks()
	if calls := fake.unexpected(); len(calls) != 0 {
		t.Fatalf("coworker app called CPA for more than the inventory: %v", calls)
	}
}

func TestMainAppKeepsEveryBackgroundJob(t *testing.T) {
	fake, cpaURL := newCountingCPA(t)
	cfg := pricingRuntimeConfig(t)
	cfg.CPABaseURL = cpaURL
	seedAutoRefreshState(t, cfg)
	cfg.AppPort = freeLoopbackPort(t)
	app, baseURL, _ := startPricingRuntime(t, cfg)
	waitPricingRuntimePhase(t, baseURL, "ready")

	for name, runner := range map[string]any{
		"redis ingest": app.RedisIngest, "redis process": app.RedisProcess, "CPA errors": app.CPAErrors,
		"usage aggregation": app.UsageAggregation, "plugin API keys": app.PluginAPIKeys, "quota auto refresh": app.QuotaAutoRefresh,
	} {
		if runner == nil {
			t.Errorf("main app has no %s job", name)
		}
	}
	if app.MetadataSync == nil || app.Maintenance == nil {
		t.Error("main app has no metadata sync or maintenance job")
	}
	if app.CoworkerSync != nil || app.CoworkerPricingSync != nil {
		t.Error("main app must not run coworker jobs")
	}

	jobs := quotaJobsOf(t, app)
	if !jobs.TryAppendUsageHeaderSnapshots([]*quota.UsageHeaderSnapshot{{AuthIndex: "auth-codex", ObservedAt: time.Now()}}) {
		t.Fatal("main quota service refused a header observation")
	}
	if err := jobs.RunAutoRefresh(context.Background()); err != nil {
		t.Fatalf("run auto refresh: %v", err)
	}
	fake.waitFor(t, "quota", func(call string) bool { return call == "POST /v8/management/requests/api-call" }, 1)
	app.MetadataSync.NotifyIngestConnected()
	fake.waitFor(t, "metadata", func(call string) bool { return call == "GET /v8/management/config/access/api-keys" }, 1)
	if status, body := pricingRuntimeRequest(t, http.MethodPatch, baseURL+"/api/v1/credentials/status", []byte(`{"names":["a.json"],"disabled":true}`)); strings.Contains(string(body), "read_only_mirror") {
		t.Fatalf("main app refused a credential write: %d %s", status, body)
	}
	fake.waitFor(t, "credential", func(call string) bool { return strings.HasPrefix(call, "PATCH /v8/management/credentials") }, 1)
}

// Main is missing here, so no sync round succeeds: only the settlement that
// follows a price refresh can bring the settled cost into the recent cache.
func TestCoworkerSettlementReloadsRecentCache(t *testing.T) {
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		if strings.HasSuffix(r.URL.Path, "/credit-manager/pricing/effective") {
			_, _ = io.WriteString(w, `{"revision":"sha256:settle","items":[{"provider":"","model":"claude-settle","status":"priced","allowed":true,"rule_id":"rule-1","price":{"input":4000000,"output":0,"reasoning":0,"cached":0,"cache_read":0,"cache_creation":0}}]}`)
			return
		}
		w.WriteHeader(http.StatusNotFound)
		_, _ = io.WriteString(w, `{}`)
	}))
	t.Cleanup(upstream.Close)
	cfg := coworkerResilienceConfig(t, upstream.URL)
	cfg.SyncInterval = time.Hour

	db, err := repository.OpenDatabase(cfg)
	if err != nil {
		t.Fatalf("open seed database: %v", err)
	}
	zero, unavailable, pending := 0.0, false, coworkerpricing.CostStatusPending
	eventTime := time.Now().Add(-5 * time.Minute)
	if err := db.Create(&entities.UsageEvent{EventKey: "settle-1", APIGroupKey: "key-a", Provider: "anthropic", Model: "claude-settle", AuthType: "oauth", AuthIndex: "idx-1",
		Timestamp: eventTime, InputTokens: 1_000_000, TotalTokens: 1_000_000, CostUSD: &zero, CostAvailable: &unavailable, CostStatus: &pending}).Error; err != nil {
		t.Fatalf("seed pending event: %v", err)
	}
	closeDatabasePoolTestDB(t, db)
	cfg.AppPort = freeLoopbackPort(t)

	app, baseURL, _ := startPricingRuntime(t, cfg)
	waitPricingRuntimePhase(t, baseURL, "ready")
	deadline := time.Now().Add(10 * time.Second)
	for {
		events, cached := app.RecentUsageCache.EventsSince(eventTime.Add(-time.Minute), "")
		if cached && len(events) == 1 && events[0].CostUSD != nil && *events[0].CostUSD == 4 {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("recent cache never showed the settled cost: cached=%v events=%d", cached, len(events))
		}
		time.Sleep(20 * time.Millisecond)
	}
}

// A stored final row written by the previous formula is corrected by the Run loop and reaches the
// recent cache.
func TestCoworkerCorrectionReloadsRecentCache(t *testing.T) {
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		if strings.HasSuffix(r.URL.Path, "/credit-manager/pricing/effective") {
			_, _ = io.WriteString(w, `{"revision":"sha256:settle","items":[{"provider":"","model":"claude-settle","status":"priced","allowed":true,"rule_id":"rule-1","price":{"input":4000000,"output":0,"reasoning":0,"cached":0,"cache_read":0,"cache_creation":0}}],"resolved":[{"model":"claude-settle","backend_model":"claude-settle","segments":[{"status":"priced","basis":"requested","rule_id":"rule-1","priced_model":"claude-settle","price":{"input":4000000,"output":0,"reasoning":0,"cached":0,"cache_read":0,"cache_creation":0}}]}]}`)
			return
		}
		w.WriteHeader(http.StatusNotFound)
		_, _ = io.WriteString(w, `{}`)
	}))
	t.Cleanup(upstream.Close)
	cfg := coworkerResilienceConfig(t, upstream.URL)
	cfg.SyncInterval = time.Hour

	db, err := repository.OpenDatabase(cfg)
	if err != nil {
		t.Fatalf("open seed database: %v", err)
	}
	old, available, final := 9.0, true, coworkerpricing.CostStatusFinal
	eventTime := time.Now().Add(-5 * time.Minute)
	if err := db.Create(&entities.UsageEvent{EventKey: "settle-1", APIGroupKey: "key-a", Provider: "anthropic", Model: "claude-settle", AuthType: "oauth", AuthIndex: "idx-1",
		Timestamp: eventTime, InputTokens: 1_000_000, TotalTokens: 1_000_000, CostUSD: &old, CostAvailable: &available, CostStatus: &final}).Error; err != nil {
		t.Fatalf("seed final event: %v", err)
	}
	var seeded []entities.UsageEvent
	if err := db.Find(&seeded).Error; err != nil {
		t.Fatalf("load seeded events: %v", err)
	}
	hourly, daily, maxID, err := overview.BuildRows(seeded)
	if err != nil {
		t.Fatalf("build overview rows: %v", err)
	}
	if err := repository.ApplyUsageOverviewAggregationPage(context.Background(), db, 0, maxID, hourly, daily, time.Now()); err != nil {
		t.Fatalf("seed overview: %v", err)
	}
	closeDatabasePoolTestDB(t, db)
	cfg.AppPort = freeLoopbackPort(t)

	app, baseURL, _ := startPricingRuntime(t, cfg)
	waitPricingRuntimePhase(t, baseURL, "ready")
	deadline := time.Now().Add(10 * time.Second)
	for {
		events, cached := app.RecentUsageCache.EventsSince(eventTime.Add(-time.Minute), "")
		if cached && len(events) == 1 && events[0].CostUSD != nil && *events[0].CostUSD == 4 {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("recent cache never showed the corrected cost: cached=%v events=%d", cached, len(events))
		}
		time.Sleep(20 * time.Millisecond)
	}
}

type seedCost struct{}

func (seedCost) CostForEvent(*entities.UsageEvent) (int64, string, string) {
	return 1, coworkerpricing.CostStatusFinal, "billed-v1:seed"
}

// seedUpgradedCoworker leaves the state of the previous version: backfill done and a fresh snapshot
// with name items only. It returns the main database.
func seedUpgradedCoworker(t *testing.T, cfg *config.Config) *sql.DB {
	t.Helper()
	cfg.MainSQLitePath = filepath.Join(cfg.WorkDir, "main.db")
	source := createResilienceSourceDB(t, cfg.MainSQLitePath)
	if _, err := source.Exec(`ALTER TABLE usage_events ADD COLUMN model_alias TEXT`); err != nil {
		t.Fatalf("add alias column: %v", err)
	}
	insertResilienceSourceEvent(t, source, 1, time.Now().Add(-10*time.Minute))

	db, err := repository.OpenDatabase(*cfg)
	if err != nil {
		t.Fatalf("open seed database: %v", err)
	}
	reader, err := coworkersync.OpenSourceReadOnly(cfg.MainSQLitePath)
	if err != nil {
		t.Fatalf("open source: %v", err)
	}
	previous := coworkersync.NewScheduler(reader, db, seedCost{}, nil, coworkersync.SchedulerOptions{
		Interval: time.Minute, ReadOverlap: 30 * time.Minute, StaleAfter: 15 * time.Minute, PageSize: 100, WorkDir: cfg.WorkDir,
	})
	if err := previous.RunRound(context.Background()); err != nil {
		t.Fatalf("previous version round: %v", err)
	}
	if err := previous.Close(); err != nil {
		t.Fatalf("close previous scheduler: %v", err)
	}
	old := []byte(`[{"provider":"anthropic","model":"claude-resilience","status":"priced","allowed":true,"price":{"input":1,"output":1,"reasoning":0,"cached":0,"cache_read":0,"cache_creation":0}}]`)
	if err := coworkerpricing.NewSnapshotStore(db).Replace("sha256:old", old, time.Now()); err != nil {
		t.Fatalf("seed old snapshot: %v", err)
	}
	closeDatabasePoolTestDB(t, db)
	return source
}

// The stored snapshot of an upgraded install lacks requested names and no backfill is due, so only
// the coverage check holds the first round back until prices are warm.
func TestCoworkerUpgradeWarmsPricesBeforeTheFirstInsert(t *testing.T) {
	release := make(chan struct{})
	var once sync.Once
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !strings.HasSuffix(r.URL.Path, "/credit-manager/pricing/effective") {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		var body struct {
			Items []struct {
				Model string `json:"model"`
			} `json:"items"`
		}
		_ = json.NewDecoder(r.Body).Decode(&body)
		select {
		case <-release:
		case <-r.Context().Done():
			return
		}
		parts := make([]string, 0, len(body.Items))
		for _, item := range body.Items {
			parts = append(parts, fmt.Sprintf(`{"provider":"","model":%q,"status":"priced","allowed":true,"rule_id":"r","price":{"input":1000000,"output":0,"reasoning":0,"cached":0,"cache_read":0,"cache_creation":0}}`, item.Model))
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{"revision":"sha256:new","items":[`+strings.Join(parts, ",")+`]}`)
	}))
	t.Cleanup(upstream.Close)
	t.Cleanup(func() { once.Do(func() { close(release) }) })
	cfg := coworkerResilienceConfig(t, upstream.URL)
	cfg.RequestTimeout = 30 * time.Second // the held pricing request must not time out
	source := seedUpgradedCoworker(t, &cfg)
	insertResilienceSourceEvent(t, source, 2, time.Now().Add(-5*time.Minute))
	if _, err := source.Exec(`UPDATE usage_events SET model_alias = 'xhigh' WHERE id = 2`); err != nil {
		t.Fatalf("set alias: %v", err)
	}
	cfg.AppPort = freeLoopbackPort(t)

	_, baseURL, _ := startPricingRuntime(t, cfg)
	waitPricingRuntimePhase(t, baseURL, "ready")
	read, err := repository.OpenReadDatabase(cfg)
	if err != nil {
		t.Fatalf("open read database: %v", err)
	}
	t.Cleanup(func() { closeDatabasePoolTestDB(t, read) })
	load := func() []entities.UsageEvent {
		var rows []entities.UsageEvent
		if err := read.Where("source_event_id = ?", 2).Find(&rows).Error; err != nil {
			t.Fatalf("load event: %v", err)
		}
		return rows
	}
	for until := time.Now().Add(2 * time.Second); time.Now().Before(until); time.Sleep(20 * time.Millisecond) {
		if rows := load(); len(rows) != 0 {
			t.Fatalf("row inserted as %v before prices were warm", *rows[0].CostStatus)
		}
	}
	once.Do(func() { close(release) })
	for until := time.Now().Add(10 * time.Second); ; time.Sleep(20 * time.Millisecond) {
		if rows := load(); len(rows) == 1 {
			if *rows[0].CostStatus != coworkerpricing.CostStatusFinal || *rows[0].PricingRevision != "billed-v1:sha256:new" {
				t.Fatalf("row = %v %v, want final at the new revision", *rows[0].CostStatus, rows[0].PricingRevision)
			}
			return
		}
		if time.Now().After(until) {
			t.Fatalf("row never arrived")
		}
	}
}

// The old snapshot knows the name, but credit-manager may now price it by backend. With the warmup
// failed the row must not become final by name.
func TestCoworkerFailedWarmupLeavesRowsPendingOnANameSnapshot(t *testing.T) {
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusBadGateway)
	}))
	t.Cleanup(upstream.Close)
	cfg := coworkerResilienceConfig(t, upstream.URL)
	source := seedUpgradedCoworker(t, &cfg)
	insertResilienceSourceEvent(t, source, 2, time.Now().Add(-5*time.Minute))
	cfg.AppPort = freeLoopbackPort(t)

	_, baseURL, _ := startPricingRuntime(t, cfg)
	waitPricingRuntimePhase(t, baseURL, "ready")
	read, err := repository.OpenReadDatabase(cfg)
	if err != nil {
		t.Fatalf("open read database: %v", err)
	}
	t.Cleanup(func() { closeDatabasePoolTestDB(t, read) })
	for until := time.Now().Add(10 * time.Second); ; time.Sleep(20 * time.Millisecond) {
		var rows []entities.UsageEvent
		if err := read.Where("source_event_id = ?", 2).Find(&rows).Error; err != nil {
			t.Fatalf("load event: %v", err)
		}
		if len(rows) == 1 {
			if *rows[0].CostStatus != coworkerpricing.CostStatusPending {
				t.Fatalf("row = %v %v, want pending", *rows[0].CostStatus, *rows[0].PricingRevision)
			}
			return
		}
		if time.Now().After(until) {
			t.Fatalf("row never arrived")
		}
	}
}
