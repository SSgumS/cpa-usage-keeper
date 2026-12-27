package test

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/url"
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
	"cpa-usage-keeper/internal/cpa"
	"cpa-usage-keeper/internal/cpa/dto/models"
	"cpa-usage-keeper/internal/cpa/dto/response"
	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/helper"
	"cpa-usage-keeper/internal/pricing"
	"cpa-usage-keeper/internal/service"
	"github.com/sirupsen/logrus"
	logtest "github.com/sirupsen/logrus/hooks/test"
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

//go:linkname refreshCoworkerInventory cpa-usage-keeper/internal/api.refreshConnectedInventoryOnce
func refreshCoworkerInventory(ctx context.Context, source keeperapi.ConnectedInventorySource, upstream *coworkerupstream.Client, cache unsafe.Pointer) error

// coworkerTestCompatOwner is a configured OpenAI-compatible provider name. It is
// an account or person label, so every coworker surface must hide it.
const coworkerTestCompatOwner = "compat-owner-marker@example.test"

// coworkerTestCatalog carries one built-in owner and one compatible-provider owner.
func coworkerTestCatalog() []models.ModelInfo {
	return []models.ModelInfo{
		{ID: "claude-marker-model", OwnedBy: "anthropic"},
		{ID: "compat-marker-model", OwnedBy: coworkerTestCompatOwner},
	}
}

// coworkerInventoryStub returns CPA inventory whose names must never leave the
// API boundary: an OAuth auth name and a compatible provider name. Its auth
// indexes match two credit-manager account rows, so the join puts the rows on
// the connected-accounts response and the names are exercised, not just stored.
type coworkerInventoryStub struct{}

func (coworkerInventoryStub) FetchConnectedInventory(context.Context) (cpa.ConnectedInventory, error) {
	return cpa.ConnectedInventory{
		Auths: []cpa.InventoryAuth{{
			ID: "auth-inventory-id", AuthIndex: "secret-index-1", Name: "inventory-auth-marker@example.test",
			Provider: "codex", Status: "active",
		}},
		ProviderGroups: []cpa.InventoryProviderGroup{{
			Type: "openai-compatibility", Name: coworkerTestCompatOwner, AuthIndex: "idx-inventory-compat",
			Keys: []cpa.InventoryProviderKey{{AuthIndex: "secret-index-2"}},
		}},
		FetchedAt: time.Now(),
	}, nil
}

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
	quotaDelay         time.Duration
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
			status, body, delay := s.quotaStatus, s.quotaBody, s.quotaDelay
			s.mu.Unlock()
			if delay > 0 {
				select {
				case <-time.After(delay):
				case <-r.Context().Done():
				}
			}
			w.WriteHeader(status)
			_, _ = w.Write([]byte(body))
		case strings.HasSuffix(r.URL.Path, "/credit-manager/pricing/effective"):
			if bearer != coworkerTestAdminKey {
				w.WriteHeader(http.StatusUnauthorized)
				_, _ = w.Write([]byte(`{"error":"invalid admin key"}`))
				return
			}
			var request struct {
				Items []coworkerupstream.EffectivePair `json:"items"`
			}
			if err := json.NewDecoder(r.Body).Decode(&request); err != nil {
				w.WriteHeader(http.StatusBadRequest)
				return
			}
			items := make([]map[string]any, 0, len(request.Items))
			for _, pair := range request.Items {
				items = append(items, map[string]any{
					"provider": pair.Provider, "model": pair.Model, "status": "priced", "allowed": true,
					"rule_id": "rule-test", "price": map[string]int64{
						"input": 1, "output": 2, "reasoning": 0, "cached": 0, "cache_read": 0, "cache_creation": 0,
					},
				})
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"revision": "sha256:rev-test", "items": items})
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
	return newCoworkerHarnessWithUpstreamTimeout(t, stub, staleAfter, 5*time.Second)
}

func newCoworkerHarnessWithUpstreamTimeout(t *testing.T, stub *coworkerUpstreamStub, staleAfter, upstreamTimeout time.Duration) *coworkerHarness {
	t.Helper()
	db := openAPITestDatabase(t)
	if err := db.AutoMigrate(&entities.UsageEvent{}, &entities.UsageEventArchive{}, &entities.CoworkerSyncState{}); err != nil {
		t.Fatalf("migrate coworker db: %v", err)
	}
	server := stub.server(t)
	client := coworkerupstream.NewClient(server.URL, coworkerTestAdminKey, upstreamTimeout, false).WithPseudonymizer(testCoworkerPseudonyms())
	config := keeperapi.AuthConfig{Enabled: true, LoginPassword: coworkerTestPassword, SessionTTL: time.Hour}
	handler := keeperapi.NewAuthHandler(config, auth.NewSessionManager(time.Hour))
	providers := &keeperapi.CoworkerProviders{
		Pseudonyms:         testCoworkerPseudonyms(),
		AccountNames:       testCoworkerAccountNames(t, db),
		DB:                 db,
		SyncState:          coworkersync.NewSyncStateStore(db),
		SyncStaleAfter:     staleAfter,
		Upstream:           client,
		RevalidateInterval: time.Minute,
	}
	router := keeperapi.NewRouter(nil, nil, service.NewUsageService(db, pricing.NewCatalog(pricing.EmptySnapshot())), nil, config, handler, "", keeperapi.OptionalProviders{
		Coworker:   providers,
		CPAAPIKeys: service.NewCPAAPIKeyService(db),
		Models:     &availableModelsStub{result: &response.ModelsResult{Payload: models.ModelsResponse{Object: "list", Data: coworkerTestCatalog()}}},
	})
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
	costUSD := 0.000042
	available := true
	event := entities.UsageEvent{
		ID: id, Timestamp: time.Now().Add(-time.Duration(id) * time.Minute),
		APIGroupKey: groupKey, Model: model, ResponseModel: model,
		Provider: "anthropic", Endpoint: "/v1/messages", AuthType: "api_key",
		RequestID: fmt.Sprintf("req-%s-%d", model, id), SessionID: "sess", AuthIndex: "idx-1",
		InputTokens: inputTokens, OutputTokens: outputTokens, TotalTokens: inputTokens + outputTokens,
		CostUSD: &costUSD, CostMicroUSD: &cost, CostAvailable: &available,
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

func (h *coworkerHarness) refreshInventory(t *testing.T) error {
	t.Helper()
	return refreshCoworkerInventory(context.Background(), coworkerInventoryStub{}, h.client, unsafe.Pointer(h.providers.AccountsCache))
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

func TestCoworkerConnectedAccountsPseudonymizedAllowlisted(t *testing.T) {
	stub := newCoworkerUpstreamStub()
	h := newCoworkerHarness(t, stub, 15*time.Minute)
	if err := h.refreshAccounts(t); err != nil {
		t.Fatalf("refresh accounts: %v", err)
	}
	cookie := coworkerLoginCookieFor(t, h.router, coworkerTestUserKey)
	response := coworkerGet(t, h.router, "/api/v1/coworker/connected-accounts", cookie)
	body := response.Body.String()
	// Without an inventory no account is named yet, so each card carries its brand.
	if !strings.Contains(body, `"pseudonym":"Anthropic"`) || strings.Contains(body, "acct-") || strings.Contains(body, "Source ") {
		t.Fatalf("accounts response misses brand titles: %s", body)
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
		"/api/v1/coworker/usage/events?range=7d&api_group_key=" + url.QueryEscape(otherKey),
		"/api/v1/coworker/usage/events?range=7d&auth_index=idx-1&user=cmk:kid2&kid=kid2",
		"/api/v1/coworker/usage/events?range=7d&owner=cmk:kid2&identity=cmk:kid2",
		"/api/v1/coworker/usage/events?range=7d&since=not-a-time",
		"/api/v1/coworker/usage/overview/realtime?range=7d&api_group_key=" + url.QueryEscape(otherKey),
		"/api/v1/coworker/usage/overview?range=7d&api_group_key=" + url.QueryEscape(otherKey),
		"/api/v1/coworker/usage/analysis?range=7d&api_group_key=" + url.QueryEscape(otherKey),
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
	otherView := coworkerGet(t, h.router, "/api/v1/coworker/usage/events?range=7d", otherCookie)
	otherBody := decodeBody(t, otherView)
	if otherBody["total_count"].(float64) != 2 {
		t.Fatalf("kid2 total must be 2, got %v", otherBody["total_count"])
	}
	if strings.Contains(otherView.Body.String(), `"model":"m-a"`) {
		t.Fatal("kid2 must not see kid1 rows")
	}
}

func TestCoworkerAuthQuotasPaginationCaps(t *testing.T) {
	stub := newCoworkerUpstreamStub()
	server := stub.server(t)
	client := coworkerupstream.NewClient(server.URL, coworkerTestAdminKey, 5*time.Second, false).WithPseudonymizer(testCoworkerPseudonyms())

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
	smallClient := coworkerupstream.NewClient(smallServer.URL, coworkerTestAdminKey, 5*time.Second, false).WithPseudonymizer(testCoworkerPseudonyms())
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
		"/api/v1/keeper-logs",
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
	costUSD := 0.000042
	event := entities.UsageEvent{
		ID: 1, Timestamp: time.Now(), APIGroupKey: owner, Model: "m", ResponseModel: "m",
		Provider: "anthropic", Endpoint: "/v1/messages", AuthType: "api_key",
		RequestID: "req-src", SessionID: "s", AuthIndex: "i", Source: secretSource,
		InputTokens: 1, OutputTokens: 1, TotalTokens: 2,
		CostUSD: &costUSD, CostMicroUSD: &cost, CostAvailable: &available,
	}
	if err := h.db.Create(&event).Error; err != nil {
		t.Fatalf("seed source-bearing event: %v", err)
	}
	cookie := coworkerLoginCookieFor(t, h.router, coworkerTestUserKey)

	for _, path := range []string{"/api/v1/coworker/usage/events?range=7d", "/api/v1/coworker/usage/overview/realtime?range=7d"} {
		resp := coworkerGet(t, h.router, path, cookie)
		if resp.Code != http.StatusOK {
			t.Fatalf("%s status %d", path, resp.Code)
		}
		if strings.Contains(resp.Body.String(), secretSource) {
			t.Fatalf("%s leaks raw source credential", path)
		}
		if strings.Contains(resp.Body.String(), `"source"`) {
			events, _ := decodeBody(t, resp)["events"].([]any)
			for _, item := range events {
				source, _ := item.(map[string]any)["source"].(string)
				if source == secretSource {
					t.Fatalf("%s source echoes the raw credential", path)
				}
			}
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

// testCoworkerPseudonyms keys every coworker label in API tests; the secret is fixed so assertions are repeatable.
func testCoworkerPseudonyms() *coworkerupstream.Pseudonymizer {
	pseudonyms, err := coworkerupstream.NewPseudonymizer([]byte(strings.Repeat("p", 32)))
	if err != nil {
		panic(err)
	}
	return pseudonyms
}

const coworkerQuotaFailureMessage = "coworker personal quota unavailable"

func coworkerQuotaFailureLogs(hook *logtest.Hook) []logrus.Entry {
	var entries []logrus.Entry
	for _, entry := range hook.AllEntries() {
		if entry.Message == coworkerQuotaFailureMessage {
			entries = append(entries, *entry)
		}
	}
	return entries
}

func newQuotaLogHook(t *testing.T) *logtest.Hook {
	t.Helper()
	original := logrus.StandardLogger().ReplaceHooks(make(logrus.LevelHooks))
	hook := logtest.NewGlobal()
	t.Cleanup(func() { logrus.StandardLogger().ReplaceHooks(original) })
	return hook
}

func TestCoworkerQuotaFailureIsLoggedWithoutUpstreamDetail(t *testing.T) {
	const marker = "upstream-secret-marker"
	cases := map[string]struct {
		break_ func(*coworkerUpstreamStub)
		reason string
		status any
	}{
		"upstream status": {
			break_: func(s *coworkerUpstreamStub) {
				s.quotaStatus, s.quotaBody = http.StatusBadGateway, `{"error":"`+marker+`"}`
			},
			reason: "upstream_status",
			status: http.StatusBadGateway,
		},
		"timeout": {
			break_: func(s *coworkerUpstreamStub) { s.quotaDelay = 2 * time.Second },
			reason: "timeout",
		},
		"malformed body": {
			break_: func(s *coworkerUpstreamStub) {
				s.quotaBody = strings.Replace(s.quotaBody, `"expires_at": null`, `"expires_at": "`+marker+`"`, 1)
			},
			reason: "invalid_response",
		},
	}
	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			stub := newCoworkerUpstreamStub()
			h := newCoworkerHarnessWithUpstreamTimeout(t, stub, 15*time.Minute, 300*time.Millisecond)
			cookie := coworkerLoginCookieFor(t, h.router, coworkerTestUserKey)
			tc.break_(stub)
			hook := newQuotaLogHook(t)

			response := coworkerGet(t, h.router, "/api/v1/coworker/quota", cookie)

			if response.Code != http.StatusServiceUnavailable {
				t.Fatalf("status = %d, want 503: %s", response.Code, response.Body.String())
			}
			entries := coworkerQuotaFailureLogs(hook)
			if len(entries) != 1 {
				t.Fatalf("want one failure log, got %d", len(entries))
			}
			entry := entries[0]
			if entry.Level != logrus.WarnLevel || entry.Data["reason"] != tc.reason || entry.Data["status"] != tc.status {
				t.Fatalf("log = %s %v", entry.Level, entry.Data)
			}
			if _, ok := entry.Data["elapsed_ms"]; !ok {
				t.Fatalf("log must carry elapsed_ms: %v", entry.Data)
			}
			logged := fmt.Sprintf("%v %s", entry.Data, entry.Message)
			for _, secret := range []string{marker, coworkerTestUserKey} {
				if strings.Contains(logged, secret) || strings.Contains(response.Body.String(), secret) {
					t.Fatalf("%q leaked: log=%s body=%s", secret, logged, response.Body.String())
				}
			}
		})
	}
}

func TestCoworkerQuotaBrowserCancelIsNotLogged(t *testing.T) {
	h := newCoworkerHarness(t, newCoworkerUpstreamStub(), 15*time.Minute)
	cookie := coworkerLoginCookieFor(t, h.router, coworkerTestUserKey)
	hook := newQuotaLogHook(t)
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	request := httptest.NewRequest(http.MethodGet, "/api/v1/coworker/quota", nil).WithContext(ctx)
	request.AddCookie(cookie)

	h.router.ServeHTTP(httptest.NewRecorder(), request)

	if entries := coworkerQuotaFailureLogs(hook); len(entries) != 0 {
		t.Fatalf("a cancelled browser request is not an upstream failure: %v", entries[0].Data)
	}
}

func testCoworkerAccountNames(t *testing.T, db *gorm.DB) *keeperapi.CoworkerAccountNames {
	t.Helper()
	names, err := keeperapi.LoadCoworkerAccountNames(context.Background(), db)
	if err != nil {
		t.Fatalf("load account names: %v", err)
	}
	return names
}

// nameAccounts stands in for the background naming that runs after a sync round.
func (h *coworkerHarness) nameAccounts(t *testing.T) {
	t.Helper()
	if err := h.providers.AccountNames.Refresh(context.Background()); err != nil {
		t.Fatalf("name accounts: %v", err)
	}
}
