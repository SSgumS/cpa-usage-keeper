package test

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/url"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"
	"unsafe"
	_ "unsafe"

	keeperapi "cpa-usage-keeper/internal/api"
	"cpa-usage-keeper/internal/auth"
	"cpa-usage-keeper/internal/coworkersync"
	"cpa-usage-keeper/internal/coworkerupstream"
	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/helper"
	"cpa-usage-keeper/internal/service"
	"gorm.io/driver/sqlite"
	"gorm.io/gorm"
)

const (
	coworkerTestAdminKey  = "test-coworker-routes-admin-key"
	coworkerTestPassword  = "admin-pass-123"
	coworkerTestUserKey   = "tk-kid1-secretvalue"
	coworkerTestOtherKey  = "tk-kid2-secretvalue"
	coworkerSessionCookie = "cpa_usage_keeper_session"
	coworkerIntentHeader  = "X-CPA-Usage-Keeper-Request"
)

//go:linkname refreshCoworkerAccountsCache cpa-usage-keeper/internal/api.refreshConnectedAccountsOnce
func refreshCoworkerAccountsCache(ctx context.Context, upstream *coworkerupstream.Client, cache unsafe.Pointer, pageSize, maxPages, maxAccounts int) error

// coworkerUpstreamStub implements the credit-manager probe, full lookup, and
// auth-quotas endpoints with configurable failure modes; identifying values
// carry unique secret-looking markers so redaction tests can scan for leaks.
type coworkerUpstreamStub struct {
	mu                 sync.Mutex
	validKeys          map[string]bool
	quotaStatus        int
	quotaBody          string
	accountsTotal      int
	accountsStatus     int
	accountsExtraField bool
	quotasQueries      []url.Values
	quotasMaxPage      int
}

func newCoworkerUpstreamStub() *coworkerUpstreamStub {
	stub := &coworkerUpstreamStub{
		validKeys: map[string]bool{
			coworkerTestUserKey:  true,
			coworkerTestOtherKey: true,
		},
		quotaStatus:    http.StatusOK,
		accountsStatus: http.StatusOK,
		accountsTotal:  3,
	}
	stub.quotaBody = `{
		"key": {
			"label": "topsecret-label-personal",
			"fingerprint": "fp-secret-999",
			"quota_micro_usd": 0,
			"daily_quota_micro_usd": 5000000,
			"weekly_quota_micro_usd": null,
			"monthly_quota_micro_usd": null,
			"settled_spend_micro_usd": 123456,
			"held_amount_micro_usd": 100,
			"remaining_micro_usd": null,
			"max_concurrent_requests": 3,
			"allowed_models": ["claude-test"],
			"model_token_limits": [{"model":"claude-test","total":{"tokens":1000,"mode":"unlimited","unlimited":false,"available":false},"daily":{"tokens":0,"mode":"unlimited","unlimited":true,"available":false},"weekly":{"tokens":0,"mode":"available","unlimited":true,"available":true},"monthly":{"tokens":0,"mode":"unlimited","unlimited":true,"available":false}}],
			"unmatched_models_mode": "allow",
			"expires_at": null
		},
		"overview": {},
		"model_token_usage": [],
		"by_model": {},
		"daily_trend": {},
		"usage_summary": {"request_count": 1, "input_tokens": 10, "output_tokens": 5, "reasoning_tokens": 0, "cached_tokens": 0, "cache_read_tokens": 0, "cache_creation_tokens": 0, "total_tokens": 15, "cost_micro_usd": 42},
		"recent_usage": [],
		"recent_pagination": {"page": 1, "page_size": 1, "total": 0, "total_pages": 0}
	}`
	return stub
}

func (s *coworkerUpstreamStub) server(t *testing.T) *httptest.Server {
	t.Helper()
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		bearer := strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
		switch {
		case strings.HasSuffix(r.URL.Path, "/credit-manager/lookup/data"):
			s.mu.Lock()
			valid := s.validKeys[bearer]
			s.mu.Unlock()
			if !valid {
				w.WriteHeader(http.StatusUnauthorized)
				_, _ = w.Write([]byte(`{"error":"invalid key"}`))
				return
			}
			if r.URL.Query().Get("recent_only") == "1" {
				w.WriteHeader(http.StatusOK)
				_, _ = w.Write([]byte(`{"recent_usage":[],"recent_pagination":{"page":1,"page_size":1,"total":0,"total_pages":0}}`))
				return
			}
			s.mu.Lock()
			status, body := s.quotaStatus, s.quotaBody
			s.mu.Unlock()
			w.WriteHeader(status)
			_, _ = w.Write([]byte(body))
		case strings.HasSuffix(r.URL.Path, "/credit-manager/auth-quotas"):
			if bearer != coworkerTestAdminKey {
				w.WriteHeader(http.StatusUnauthorized)
				_, _ = w.Write([]byte(`{"error":"invalid admin key"}`))
				return
			}
			s.mu.Lock()
			s.quotasQueries = append(s.quotasQueries, r.URL.Query())
			status, total, extra := s.accountsStatus, s.accountsTotal, s.accountsExtraField
			s.mu.Unlock()
			if status != http.StatusOK {
				w.WriteHeader(status)
				_, _ = w.Write([]byte(`{"error":"upstream failure detail must never surface"}`))
				return
			}
			page, _ := strconv.Atoi(r.URL.Query().Get("page"))
			pageSize, _ := strconv.Atoi(r.URL.Query().Get("page_size"))
			if page < 1 {
				page = 1
			}
			if pageSize < 1 {
				pageSize = 24
			}
			s.mu.Lock()
			if page > s.quotasMaxPage {
				s.quotasMaxPage = page
			}
			s.mu.Unlock()
			totalPages := (total + pageSize - 1) / pageSize
			items := make([]string, 0, pageSize)
			for index := (page - 1) * pageSize; index < page*pageSize && index < total; index++ {
				item := fmt.Sprintf(`{"auth_id":"secret-auth-id-%d@example.com","auth_index":"secret-index-%d","provider":"anthropic","status":"ok","plan":"pro","windows":[{"id":"w1","label":"weekly","unit":"usd","used":1.5,"remaining":2.5,"limit":4.0,"used_ratio":0.375}]}`, index, index)
				if extra {
					item = strings.TrimSuffix(item, "}") + `,"email":"leak@example.com","base_url":"https://secret-upstream.internal"}`
				}
				items = append(items, item)
			}
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte(fmt.Sprintf(`{"items":[%s],"page":%d,"page_size":%d,"total":%d,"total_pages":%d}`,
				strings.Join(items, ","), page, pageSize, total, totalPages)))
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	t.Cleanup(server.Close)
	return server
}

func (s *coworkerUpstreamStub) setAccounts(total, status int, extra bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.accountsTotal, s.accountsStatus, s.accountsExtraField = total, status, extra
}

func (s *coworkerUpstreamStub) quotasSawQParameter() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, query := range s.quotasQueries {
		if query.Get("q") != "" {
			return true
		}
	}
	return false
}

func (s *coworkerUpstreamStub) maxAccountsPage() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.quotasMaxPage
}

type coworkerHarness struct {
	router    http.Handler
	providers *keeperapi.CoworkerProviders
	client    *coworkerupstream.Client
	db        *gorm.DB
	stub      *coworkerUpstreamStub
}

func newCoworkerHarness(t *testing.T, stub *coworkerUpstreamStub, staleAfter time.Duration) *coworkerHarness {
	t.Helper()
	dbPath := filepath.Join(t.TempDir(), "coworker.db")
	db, err := gorm.Open(sqlite.Open(dbPath), &gorm.Config{})
	if err != nil {
		t.Fatalf("open coworker db: %v", err)
	}
	sqlDB, err := db.DB()
	if err != nil {
		t.Fatalf("load coworker sql db: %v", err)
	}
	t.Cleanup(func() {
		if err := sqlDB.Close(); err != nil {
			t.Errorf("close coworker db: %v", err)
		}
	})
	if err := db.AutoMigrate(&entities.UsageEvent{}, &entities.UsageEventArchive{}, &entities.CoworkerSyncState{}); err != nil {
		t.Fatalf("migrate coworker db: %v", err)
	}
	server := stub.server(t)
	client := coworkerupstream.NewClient(server.URL, coworkerTestAdminKey, 5*time.Second, false)
	config := keeperapi.AuthConfig{Enabled: true, LoginPassword: coworkerTestPassword, SessionTTL: time.Hour}
	handler := keeperapi.NewAuthHandler(config, auth.NewSessionManager(time.Hour))
	providers := &keeperapi.CoworkerProviders{
		DB:                 db,
		SyncState:          coworkersync.NewSyncStateStore(db),
		SyncStaleAfter:     staleAfter,
		Upstream:           client,
		RevalidateInterval: time.Minute,
	}
	router := keeperapi.NewRouter(nil, nil, nil, nil, config, handler, "", keeperapi.OptionalProviders{Coworker: providers})
	return &coworkerHarness{router: router, providers: providers, client: client, db: db, stub: stub}
}

func (h *coworkerHarness) seedSyncSuccess(t *testing.T) {
	t.Helper()
	now := time.Now()
	row := entities.CoworkerSyncState{
		SourceTable:     "usage_events",
		LastProcessedID: 1,
		LastSuccessAt:   &now,
		AdapterVersion:  coworkersync.AdapterVersion,
		UpdatedAt:       now,
	}
	if err := h.db.Create(&row).Error; err != nil {
		t.Fatalf("seed sync state: %v", err)
	}
}

func coworkerOwnerGroupKey(kid string) string {
	return helper.PluginAPIKeyGroupKey("plugin:credit-manager:credit-manager", "cmk:"+kid)
}

func (h *coworkerHarness) seedEvent(t *testing.T, id int64, groupKey, model string, inputTokens, outputTokens int64) {
	t.Helper()
	cost := int64(42)
	available := true
	event := entities.UsageEvent{
		ID: id, Timestamp: time.Now().Add(-time.Duration(id) * time.Minute),
		APIGroupKey: groupKey, Model: model, ResponseModel: model,
		Provider: "anthropic", Endpoint: "/v1/messages", AuthType: "api_key",
		RequestID: fmt.Sprintf("req-%s-%d", model, id), SessionID: "sess", AuthIndex: "idx-1",
		InputTokens: inputTokens, OutputTokens: outputTokens, TotalTokens: inputTokens + outputTokens,
		CostMicroUSD: &cost, CostAvailable: &available,
	}
	if err := h.db.Create(&event).Error; err != nil {
		t.Fatalf("seed event %d: %v", id, err)
	}
}

func coworkerLoginCookieFor(t *testing.T, router http.Handler, key string) *http.Cookie {
	t.Helper()
	request := httptest.NewRequest(http.MethodPost, "/api/v1/auth/coworker-login", strings.NewReader(fmt.Sprintf(`{"key":%q}`, key)))
	request.Header.Set("Content-Type", "application/json")
	request.Header.Set(coworkerIntentHeader, "fetch")
	response := httptest.NewRecorder()
	router.ServeHTTP(response, request)
	if response.Code != http.StatusOK {
		t.Fatalf("coworker login status %d: %s", response.Code, response.Body.String())
	}
	for _, cookie := range response.Result().Cookies() {
		if cookie.Name == coworkerSessionCookie {
			return cookie
		}
	}
	t.Fatal("coworker login did not set the session cookie")
	return nil
}

func adminLoginCookieFor(t *testing.T, router http.Handler) *http.Cookie {
	t.Helper()
	request := httptest.NewRequest(http.MethodPost, "/api/v1/auth/login", strings.NewReader(fmt.Sprintf(`{"password":%q}`, coworkerTestPassword)))
	request.Header.Set("Content-Type", "application/json")
	request.Header.Set(coworkerIntentHeader, "fetch")
	response := httptest.NewRecorder()
	router.ServeHTTP(response, request)
	if response.Code != http.StatusNoContent {
		t.Fatalf("admin login status %d: %s", response.Code, response.Body.String())
	}
	for _, cookie := range response.Result().Cookies() {
		if cookie.Name == coworkerSessionCookie {
			return cookie
		}
	}
	t.Fatal("admin login did not set the session cookie")
	return nil
}

func coworkerGet(t *testing.T, router http.Handler, target string, cookie *http.Cookie) *httptest.ResponseRecorder {
	t.Helper()
	request := httptest.NewRequest(http.MethodGet, target, nil)
	if cookie != nil {
		request.AddCookie(cookie)
	}
	response := httptest.NewRecorder()
	router.ServeHTTP(response, request)
	return response
}

func coworkerDo(t *testing.T, router http.Handler, method, target string, cookie *http.Cookie) *httptest.ResponseRecorder {
	t.Helper()
	request := httptest.NewRequest(method, target, strings.NewReader(`{}`))
	request.Header.Set("Content-Type", "application/json")
	request.Header.Set(coworkerIntentHeader, "fetch")
	if cookie != nil {
		request.AddCookie(cookie)
	}
	response := httptest.NewRecorder()
	router.ServeHTTP(response, request)
	return response
}

func decodeBody(t *testing.T, response *httptest.ResponseRecorder) map[string]any {
	t.Helper()
	var decoded map[string]any
	if err := json.Unmarshal(response.Body.Bytes(), &decoded); err != nil {
		t.Fatalf("decode response: %v body=%s", err, response.Body.String())
	}
	return decoded
}

func (h *coworkerHarness) refreshAccounts(t *testing.T) error {
	t.Helper()
	if h.providers.AccountsCache == nil {
		t.Fatal("router must default the connected accounts cache")
	}
	return refreshCoworkerAccountsCache(context.Background(), h.client, unsafe.Pointer(h.providers.AccountsCache), 24, 84, 2000)
}

func seedOwnershipEvents(t *testing.T, h *coworkerHarness) {
	t.Helper()
	owner := coworkerOwnerGroupKey("kid1")
	other := coworkerOwnerGroupKey("kid2")
	h.seedEvent(t, 1, owner, "m-a", 100, 50)
	h.seedEvent(t, 2, owner, "m-a", 200, 60)
	h.seedEvent(t, 3, owner, "m-b", 300, 70)
	h.seedEvent(t, 4, other, "other-user-model-marker", 999, 999)
	h.seedEvent(t, 5, other, "other-user-model-marker", 999, 999)
	h.seedEvent(t, 6, "unrelated-plain-key", "unrelated-marker-model", 5, 5)
}

func TestCoworkerPageEndpointsReturnOwnedDataWithFreshness(t *testing.T) {
	stub := newCoworkerUpstreamStub()
	h := newCoworkerHarness(t, stub, 15*time.Minute)
	h.seedSyncSuccess(t)
	seedOwnershipEvents(t, h)
	if err := h.refreshAccounts(t); err != nil {
		t.Fatalf("refresh accounts: %v", err)
	}
	cookie := coworkerLoginCookieFor(t, h.router, coworkerTestUserKey)

	events := coworkerGet(t, h.router, "/api/v1/coworker/events", cookie)
	if events.Code != http.StatusOK {
		t.Fatalf("events status %d: %s", events.Code, events.Body.String())
	}
	eventsBody := decodeBody(t, events)
	if eventsBody["total"].(float64) != 3 {
		t.Fatalf("events total must count only owner rows, got %v", eventsBody["total"])
	}
	items := eventsBody["items"].([]any)
	if len(items) != 3 {
		t.Fatalf("events items len %d, want 3", len(items))
	}
	if strings.Contains(events.Body.String(), "other-user-model-marker") || strings.Contains(events.Body.String(), "unrelated-marker-model") {
		t.Fatal("events response leaks other users' rows")
	}

	overview := coworkerGet(t, h.router, "/api/v1/coworker/overview", cookie)
	overviewBody := decodeBody(t, overview)
	summary := overviewBody["summary"].(map[string]any)
	if summary["requests"].(float64) != 3 || summary["input_tokens"].(float64) != 600 || summary["output_tokens"].(float64) != 180 {
		t.Fatalf("overview summary wrong: %v", summary)
	}

	realtime := coworkerGet(t, h.router, "/api/v1/coworker/realtime", cookie)
	realtimeBody := decodeBody(t, realtime)
	if len(realtimeBody["items"].([]any)) != 3 {
		t.Fatalf("realtime items len %v, want 3", len(realtimeBody["items"].([]any)))
	}
	if _, ok := realtimeBody["served_at"]; !ok {
		t.Fatal("realtime response misses served_at")
	}

	analysis := coworkerGet(t, h.router, "/api/v1/coworker/analysis", cookie)
	analysisBody := decodeBody(t, analysis)
	byModel := analysisBody["by_model"].([]any)
	if len(byModel) != 2 {
		t.Fatalf("analysis models len %d, want 2", len(byModel))
	}
	first := byModel[0].(map[string]any)
	if first["model"].(string) != "m-a" || first["requests"].(float64) != 2 {
		t.Fatalf("analysis top model wrong: %v", first)
	}

	for name, body := range map[string]map[string]any{
		"events": eventsBody, "overview": overviewBody, "realtime": realtimeBody, "analysis": analysisBody,
	} {
		syncPayload, ok := body["sync"].(map[string]any)
		if !ok {
			t.Fatalf("%s response misses sync freshness metadata", name)
		}
		if syncPayload["stale"].(bool) {
			t.Fatalf("%s response must not be stale right after success", name)
		}
		lanes, ok := syncPayload["lanes"].([]any)
		if !ok || len(lanes) == 0 {
			t.Fatalf("%s response misses freshness lanes", name)
		}
		lane := lanes[0].(map[string]any)
		if lane["last_success_at"] == nil {
			t.Fatalf("%s lane misses real last_success_at", name)
		}
	}

	quota := coworkerGet(t, h.router, "/api/v1/coworker/quota", cookie)
	if quota.Code != http.StatusOK {
		t.Fatalf("quota status %d: %s", quota.Code, quota.Body.String())
	}
	if !strings.Contains(quota.Body.String(), `"settled_spend_micro_usd":123456`) {
		t.Fatalf("quota response misses proxied spend: %s", quota.Body.String())
	}

	accounts := coworkerGet(t, h.router, "/api/v1/coworker/connected-accounts", cookie)
	accountsBody := decodeBody(t, accounts)
	if accountsBody["incomplete"].(bool) {
		t.Fatal("complete snapshot must not be flagged incomplete")
	}
	if accountsBody["stale"].(bool) {
		t.Fatal("fresh snapshot must not be flagged stale")
	}
	if len(accountsBody["items"].([]any)) != 3 {
		t.Fatalf("accounts items len %v, want 3", len(accountsBody["items"].([]any)))
	}
	if _, ok := accountsBody["fetched_at"]; !ok {
		t.Fatal("accounts response misses fetched_at freshness metadata")
	}
}

func TestCoworkerConnectedAccountsPseudonymizedAllowlisted(t *testing.T) {
	stub := newCoworkerUpstreamStub()
	h := newCoworkerHarness(t, stub, 15*time.Minute)
	if err := h.refreshAccounts(t); err != nil {
		t.Fatalf("refresh accounts: %v", err)
	}
	cookie := coworkerLoginCookieFor(t, h.router, coworkerTestUserKey)
	response := coworkerGet(t, h.router, "/api/v1/coworker/connected-accounts", cookie)
	body := response.Body.String()
	if !strings.Contains(body, `"pseudonym":"acct-`) {
		t.Fatalf("accounts response misses pseudonyms: %s", body)
	}
	for _, forbidden := range []string{"secret-auth-id", "secret-index", "@example.com", "auth_id", "auth_index"} {
		if strings.Contains(body, forbidden) {
			t.Fatalf("accounts response leaks %q: %s", forbidden, body)
		}
	}
	if stub.quotasSawQParameter() {
		t.Fatal("auth-quotas upstream calls must never carry a q parameter")
	}
	decoded := decodeBody(t, response)
	first := decoded["items"].([]any)[0].(map[string]any)
	if first["provider"].(string) != "anthropic" || first["status"].(string) != "ok" {
		t.Fatalf("allowlisted quota fields missing: %v", first)
	}
	windows := first["windows"].([]any)
	if len(windows) != 1 {
		t.Fatalf("windows len %d, want 1", len(windows))
	}
}

func TestCoworkerFilterTamperingStaysScoped(t *testing.T) {
	stub := newCoworkerUpstreamStub()
	h := newCoworkerHarness(t, stub, 15*time.Minute)
	h.seedSyncSuccess(t)
	seedOwnershipEvents(t, h)
	cookie := coworkerLoginCookieFor(t, h.router, coworkerTestUserKey)

	otherKey := coworkerOwnerGroupKey("kid2")
	targets := []string{
		"/api/v1/coworker/events?api_group_key=" + url.QueryEscape(otherKey),
		"/api/v1/coworker/events?auth_index=idx-1&user=cmk:kid2&kid=kid2",
		"/api/v1/coworker/events?owner=cmk:kid2&identity=cmk:kid2",
		"/api/v1/coworker/events?since=not-a-time",
		"/api/v1/coworker/realtime?api_group_key=" + url.QueryEscape(otherKey),
		"/api/v1/coworker/overview?api_group_key=" + url.QueryEscape(otherKey),
		"/api/v1/coworker/analysis?api_group_key=" + url.QueryEscape(otherKey),
	}
	for _, target := range targets {
		response := coworkerGet(t, h.router, target, cookie)
		if response.Code != http.StatusOK {
			t.Fatalf("%s status %d", target, response.Code)
		}
		body := response.Body.String()
		if strings.Contains(body, "other-user-model-marker") || strings.Contains(body, "unrelated-marker-model") {
			t.Fatalf("%s crosses ownership boundary: %s", target, body)
		}
	}

	// 篡改受害者本人的会话也读不到他人数据：kid2 登录后只能看到 kid2 的行。
	otherCookie := coworkerLoginCookieFor(t, h.router, coworkerTestOtherKey)
	otherView := coworkerGet(t, h.router, "/api/v1/coworker/events", otherCookie)
	otherBody := decodeBody(t, otherView)
	if otherBody["total"].(float64) != 2 {
		t.Fatalf("kid2 total must be 2, got %v", otherBody["total"])
	}
	if strings.Contains(otherView.Body.String(), `"model":"m-a"`) {
		t.Fatal("kid2 must not see kid1 rows")
	}
}

func TestCoworkerAuthQuotasPaginationCaps(t *testing.T) {
	stub := newCoworkerUpstreamStub()
	server := stub.server(t)
	client := coworkerupstream.NewClient(server.URL, coworkerTestAdminKey, 5*time.Second, false)

	// total=2001 且 page_size=24 时共 84 页；前 83 页贡献 1992 条，第 84 页
	// 最多再取 8 条就到 2000 上限，结果必须显式标记 incomplete。
	stub.setAccounts(2001, http.StatusOK, false)
	page, err := client.FetchAuthQuotas(context.Background(), 24, 84, 2000)
	if err != nil {
		t.Fatalf("capped fetch still returns collected items: %v", err)
	}
	if len(page.Items) != 2000 {
		t.Fatalf("capped items len %d, want exactly 2000 (page 84 contributes at most 8)", len(page.Items))
	}
	if !page.Incomplete {
		t.Fatal("hitting the account cap must mark the result incomplete")
	}
	if stub.maxAccountsPage() != 84 {
		t.Fatalf("fetch must stop at page 84, reached %d", stub.maxAccountsPage())
	}
	if stub.quotasSawQParameter() {
		t.Fatal("auth-quotas upstream calls must never carry a q parameter")
	}

	// 完整小结果不标记 incomplete，也不触发任何上限。
	small := newCoworkerUpstreamStub()
	smallServer := small.server(t)
	smallClient := coworkerupstream.NewClient(smallServer.URL, coworkerTestAdminKey, 5*time.Second, false)
	small.setAccounts(10, http.StatusOK, false)
	complete, err := smallClient.FetchAuthQuotas(context.Background(), 24, 84, 2000)
	if err != nil {
		t.Fatalf("small fetch: %v", err)
	}
	if complete.Incomplete || len(complete.Items) != 10 {
		t.Fatalf("complete fetch len %d incomplete %v", len(complete.Items), complete.Incomplete)
	}
}

func TestCoworkerAdminAndRequestLogRoutesReturn404(t *testing.T) {
	stub := newCoworkerUpstreamStub()
	h := newCoworkerHarness(t, stub, 15*time.Minute)
	cookie := coworkerLoginCookieFor(t, h.router, coworkerTestUserKey)

	get404 := []string{
		"/api/v1/status",
		"/api/v1/usage/events",
		"/api/v1/usage/events/export",
		"/api/v1/usage/events/1/request-log",
		"/api/v1/usage/events/1/request-log/download-file?token=whatever",
		"/api/v1/quota/inspection",
		"/api/v1/usage/overview",
	}
	for _, target := range get404 {
		response := coworkerGet(t, h.router, target, cookie)
		if response.Code != http.StatusNotFound {
			t.Fatalf("GET %s must be 404 for coworker, got %d", target, response.Code)
		}
	}
	post404 := []string{
		"/api/v1/usage/events/1/request-log/download-token",
		"/api/v1/quota/inspection",
	}
	for _, target := range post404 {
		response := coworkerDo(t, h.router, http.MethodPost, target, cookie)
		if response.Code != http.StatusNotFound {
			t.Fatalf("POST %s must be 404 for coworker, got %d", target, response.Code)
		}
	}

	// 管理会话行为完全不变：status 仍按管理员语义服务。
	adminCookie := adminLoginCookieFor(t, h.router)
	adminStatus := coworkerGet(t, h.router, "/api/v1/status", adminCookie)
	if adminStatus.Code != http.StatusOK {
		t.Fatalf("admin /status must stay 200, got %d", adminStatus.Code)
	}
	download := coworkerGet(t, h.router, "/api/v1/usage/events/1/request-log/download-file?token=bad", adminCookie)
	if download.Code == http.StatusNotFound {
		t.Fatal("admin path must not be veiled; token route must reach its handler")
	}
}

func TestCoworkerUpstreamFailureKeepsCompleteSnapshot(t *testing.T) {
	stub := newCoworkerUpstreamStub()
	h := newCoworkerHarness(t, stub, 300*time.Millisecond)
	cookie := coworkerLoginCookieFor(t, h.router, coworkerTestUserKey)

	stub.setAccounts(2, http.StatusOK, false)
	if err := h.refreshAccounts(t); err != nil {
		t.Fatalf("initial refresh: %v", err)
	}
	initial := coworkerGet(t, h.router, "/api/v1/coworker/connected-accounts", cookie)
	initialBody := decodeBody(t, initial)
	if len(initialBody["items"].([]any)) != 2 || initialBody["stale"].(bool) {
		t.Fatalf("initial snapshot wrong: %s", initial.Body.String())
	}

	// 上游彻底失败：抓取报错，上一份完整快照必须保留。
	stub.setAccounts(0, http.StatusInternalServerError, false)
	if err := h.refreshAccounts(t); err == nil {
		t.Fatal("failed upstream refresh must surface an error")
	}
	afterError := coworkerGet(t, h.router, "/api/v1/coworker/connected-accounts", cookie)
	if len(decodeBody(t, afterError)["items"].([]any)) != 2 {
		t.Fatal("failed refresh must not replace the previous complete snapshot")
	}

	// 上游返回超限数据：抓取不完整，replaceIfComplete 拒绝替换。
	stub.setAccounts(5000, http.StatusOK, false)
	if err := h.refreshAccounts(t); err != nil {
		t.Fatalf("capped refresh returns without transport error: %v", err)
	}
	afterIncomplete := coworkerGet(t, h.router, "/api/v1/coworker/connected-accounts", cookie)
	if len(decodeBody(t, afterIncomplete)["items"].([]any)) != 2 {
		t.Fatal("incomplete fetch must never replace the previous complete snapshot")
	}

	// 超过陈旧阈值后数据继续服务但明确标记 stale，绝不静默装作新鲜。
	time.Sleep(350 * time.Millisecond)
	stale := coworkerGet(t, h.router, "/api/v1/coworker/connected-accounts", cookie)
	staleBody := decodeBody(t, stale)
	if !staleBody["stale"].(bool) {
		t.Fatal("snapshot past the stale threshold must be flagged stale")
	}
	if len(staleBody["items"].([]any)) != 2 {
		t.Fatal("stale snapshot must still serve the last complete items")
	}
	if strings.Contains(stale.Body.String(), "upstream failure detail must never surface") {
		t.Fatal("raw upstream error detail must never reach the coworker response")
	}
}

// Archived events live in usage_events_archive after maintenance rotation but
// must remain visible to their owner: the coworker reads union both lanes and
// enforce api_group_key ownership on the union, not just the hot table.
func TestCoworkerArchivedEventsRemainVisibleAndOwned(t *testing.T) {
	stub := newCoworkerUpstreamStub()
	h := newCoworkerHarness(t, stub, 15*time.Minute)
	h.seedSyncSuccess(t)
	owner := coworkerOwnerGroupKey("kid1")
	other := coworkerOwnerGroupKey("kid2")
	h.seedEvent(t, 1, owner, "m-hot", 100, 50)
	h.seedEvent(t, 2, owner, "m-archived-marker", 200, 60)
	h.seedEvent(t, 3, other, "other-archived-marker", 9, 9)

	// Rotate event 2 (owner) and event 3 (other) into the archive lane.
	for _, id := range []int64{2, 3} {
		if err := h.db.Exec(`INSERT INTO usage_events_archive SELECT * FROM usage_events WHERE id = ?`, id).Error; err != nil {
			t.Fatalf("archive event %d: %v", id, err)
		}
		if err := h.db.Exec(`DELETE FROM usage_events WHERE id = ?`, id).Error; err != nil {
			t.Fatalf("delete hot event %d: %v", id, err)
		}
	}

	cookie := coworkerLoginCookieFor(t, h.router, coworkerTestUserKey)

	events := coworkerGet(t, h.router, "/api/v1/coworker/events", cookie)
	if events.Code != http.StatusOK {
		t.Fatalf("events status %d: %s", events.Code, events.Body.String())
	}
	body := events.Body.String()
	if strings.Contains(body, "other-archived-marker") {
		t.Fatal("archived other-user rows must not leak through the union")
	}
	if !strings.Contains(body, "m-archived-marker") {
		t.Fatal("owner archived event must remain visible")
	}
	if !strings.Contains(body, "m-hot") {
		t.Fatal("owner hot event must remain visible")
	}
	if total := decodeBody(t, events)["total"].(float64); total != 2 {
		t.Fatalf("events total = %v, want 2 (owner hot + owner archived)", total)
	}

	overview := coworkerGet(t, h.router, "/api/v1/coworker/overview", cookie)
	if overview.Code != http.StatusOK {
		t.Fatalf("overview status %d: %s", overview.Code, overview.Body.String())
	}
	if requests := decodeBody(t, overview)["summary"].(map[string]any)["requests"].(float64); requests != 2 {
		t.Fatalf("overview requests = %v, want 2 (both lanes)", requests)
	}

	realtime := coworkerGet(t, h.router, "/api/v1/coworker/realtime", cookie)
	if !strings.Contains(realtime.Body.String(), "m-archived-marker") {
		t.Fatal("realtime feed must include archived owner events")
	}

	analysis := coworkerGet(t, h.router, "/api/v1/coworker/analysis", cookie)
	analysisBody := analysis.Body.String()
	if !strings.Contains(analysisBody, "m-archived-marker") {
		t.Fatal("analysis must include archived owner events")
	}
	if strings.Contains(analysisBody, "other-archived-marker") {
		t.Fatal("analysis leaks archived other-user rows")
	}
}

// The analysis view aggregates per model AND day; every row carries the day it
// was grouped by so the UI can render a per-day table.
func TestCoworkerAnalysisGroupsByModelAndDay(t *testing.T) {
	stub := newCoworkerUpstreamStub()
	h := newCoworkerHarness(t, stub, 15*time.Minute)
	h.seedSyncSuccess(t)
	owner := coworkerOwnerGroupKey("kid1")
	// Same model on two distinct days plus another model: expect three rows,
	// each carrying day, and per-day token sums.
	days := []time.Time{
		time.Date(2026, 11, 27, 10, 0, 0, 0, time.UTC),
		time.Date(2026, 11, 28, 8, 0, 0, 0, time.UTC),
		time.Date(2026, 11, 28, 9, 0, 0, 0, time.UTC),
	}
	for index, day := range days {
		event := entities.UsageEvent{
			ID: int64(index + 1), Timestamp: day, APIGroupKey: owner,
			Model: "m-day", ResponseModel: "m-day", Provider: "anthropic",
			Endpoint: "/v1/messages", AuthType: "api_key",
			RequestID: fmt.Sprintf("req-day-%d", index), SessionID: "s", AuthIndex: "i",
			InputTokens: 10, OutputTokens: 5, TotalTokens: 15,
		}
		if index == 2 {
			event.Model = "m-second"
			event.ResponseModel = "m-second"
		}
		if err := h.db.Create(&event).Error; err != nil {
			t.Fatalf("seed day event: %v", err)
		}
	}
	cookie := coworkerLoginCookieFor(t, h.router, coworkerTestUserKey)

	analysis := coworkerGet(t, h.router, "/api/v1/coworker/analysis", cookie)
	if analysis.Code != http.StatusOK {
		t.Fatalf("analysis status %d: %s", analysis.Code, analysis.Body.String())
	}
	rows, ok := decodeBody(t, analysis)["by_model"].([]any)
	if !ok {
		t.Fatal("analysis response must carry by_model rows")
	}
	if len(rows) != 3 {
		t.Fatalf("analysis rows = %d, want 3 (model m-day spans two days + m-second)", len(rows))
	}
	seen := map[string]bool{}
	for _, raw := range rows {
		row := raw.(map[string]any)
		day, _ := row["day"].(string)
		if day == "" {
			t.Fatalf("analysis row missing day: %v", row)
		}
		seen[row["model"].(string)+"|"+day] = true
	}
	if !seen["m-day|2026-11-27"] || !seen["m-day|2026-11-28"] || !seen["m-second|2026-11-28"] {
		t.Fatalf("unexpected model/day grouping: %v", seen)
	}
}

// The CPA source field can carry the provider credential itself (project,
// email, or raw api_key depending on auth metadata). Correct key ownership
// never authorizes seeing shared pool credentials — coworker responses must
// not carry the raw source value at all.
func TestCoworkerEventsNeverExposeRawSourceCredential(t *testing.T) {
	stub := newCoworkerUpstreamStub()
	h := newCoworkerHarness(t, stub, 15*time.Minute)
	h.seedSyncSuccess(t)
	owner := coworkerOwnerGroupKey("kid1")
	cost := int64(1)
	available := true
	secretSource := "sk-live-pool-credential-value"
	event := entities.UsageEvent{
		ID: 1, Timestamp: time.Now(), APIGroupKey: owner, Model: "m", ResponseModel: "m",
		Provider: "anthropic", Endpoint: "/v1/messages", AuthType: "api_key",
		RequestID: "req-src", SessionID: "s", AuthIndex: "i", Source: secretSource,
		InputTokens: 1, OutputTokens: 1, TotalTokens: 2,
		CostMicroUSD: &cost, CostAvailable: &available,
	}
	if err := h.db.Create(&event).Error; err != nil {
		t.Fatalf("seed source-bearing event: %v", err)
	}
	cookie := coworkerLoginCookieFor(t, h.router, coworkerTestUserKey)

	for _, path := range []string{"/api/v1/coworker/events", "/api/v1/coworker/realtime"} {
		resp := coworkerGet(t, h.router, path, cookie)
		if resp.Code != http.StatusOK {
			t.Fatalf("%s status %d", path, resp.Code)
		}
		if strings.Contains(resp.Body.String(), secretSource) {
			t.Fatalf("%s leaks raw source credential", path)
		}
		if strings.Contains(resp.Body.String(), `"source"`) {
			t.Fatalf("%s must omit the source field entirely from viewer DTOs", path)
		}
	}
}

func TestCoworkerSessionCannotReachIncumbentWriteAndCostRoutes(t *testing.T) {
	stub := newCoworkerUpstreamStub()
	h := newCoworkerHarness(t, stub, 15*time.Minute)
	cookie := coworkerLoginCookieFor(t, h.router, coworkerTestUserKey)

	cases := []struct {
		name   string
		method string
		path   string
	}{
		{name: "event import", method: http.MethodPost, path: "/api/v1/usage/events/import"},
		{name: "event export", method: http.MethodGet, path: "/api/v1/usage/events/export"},
		{name: "subscription billing", method: http.MethodPut, path: "/api/v1/usage/identities/1/subscription-billing"},
		{name: "subscription billing renew", method: http.MethodPost, path: "/api/v1/usage/identities/1/subscription-billing/renew"},
		{name: "subscription billing undo", method: http.MethodPost, path: "/api/v1/usage/identities/1/subscription-billing/undo"},
		{name: "subscription quotas", method: http.MethodGet, path: "/api/v1/usage/analysis/subscription-quotas"},
		{name: "pricing sync fetch", method: http.MethodGet, path: "/api/v1/pricing/sync/fetch?source=models-dev"},
		{name: "pricing sync apply", method: http.MethodPost, path: "/api/v1/pricing/sync/apply"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			response := coworkerDo(t, h.router, tc.method, tc.path, cookie)
			if response.Code != http.StatusNotFound {
				t.Fatalf("%s %s must be 404 for coworker session, got %d", tc.method, tc.path, response.Code)
			}
		})
	}
}

func TestImportRouteRegistrationFollowsImportService(t *testing.T) {
	const importRoute = "POST /api/v1/usage/events/import"
	registered := func(t *testing.T, provider *service.UsageEventImportService) bool {
		t.Helper()
		router := keeperapi.NewRouter(nil, nil, nil, nil, keeperapi.AuthConfig{}, nil, "", keeperapi.OptionalProviders{UsageEventImport: provider})
		for _, route := range router.Routes() {
			if route.Method+" "+route.Path == importRoute {
				return true
			}
		}
		return false
	}
	if !registered(t, service.NewUsageEventImportService(nil)) {
		t.Fatalf("%s must register when an import service is provided", importRoute)
	}
	if registered(t, nil) {
		t.Fatalf("%s must not register when the import service is nil (coworker install)", importRoute)
	}
	router := keeperapi.NewRouter(nil, nil, nil, nil, keeperapi.AuthConfig{}, nil, "")
	response := coworkerDo(t, router, http.MethodPost, "/api/v1/usage/events/import", nil)
	if response.Code != http.StatusNotFound {
		t.Fatalf("POST import without service must be 404, got %d", response.Code)
	}
}

func TestStatusExposesCoworkerInstallFlag(t *testing.T) {
	router := keeperapi.NewRouter(nil, nil, nil, nil, keeperapi.AuthConfig{}, nil, "", keeperapi.OptionalProviders{
		Status: keeperapi.StatusRouteConfig{CoworkerInstall: true},
	})
	response := coworkerGet(t, router, "/api/v1/status", nil)
	if response.Code != http.StatusOK {
		t.Fatalf("GET /status status %d", response.Code)
	}
	if !strings.Contains(response.Body.String(), `"coworker_install":true`) {
		t.Fatalf("status must expose coworker_install=true, body=%s", response.Body.String())
	}
}
