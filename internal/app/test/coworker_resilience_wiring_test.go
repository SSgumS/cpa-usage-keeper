package test

import (
	"database/sql"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"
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
