package api

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"cpa-usage-keeper/internal/auth"
	"cpa-usage-keeper/internal/config"
	"cpa-usage-keeper/internal/coworkerauth"
	"cpa-usage-keeper/internal/coworkerupstream"
	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/repository"
	"cpa-usage-keeper/internal/service"
	"github.com/gin-gonic/gin"
	"gorm.io/driver/sqlite"
	"gorm.io/gorm"
	"gorm.io/gorm/logger"
)

// fakeCoworkerRevalidator 是可控的 revalidation 假实现：测试按场景翻转有效、
// 吊销与上游故障三种状态，并统计探测次数以验证 60 秒边界的重新验证节奏。
type fakeCoworkerRevalidator struct {
	mu       sync.Mutex
	valid    bool
	err      error
	calls    int
	lastKeys []string
}

func (f *fakeCoworkerRevalidator) RevalidateKey(_ context.Context, userKey string) (coworkerupstream.KeyValidation, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.calls++
	f.lastKeys = append(f.lastKeys, userKey)
	if f.err != nil {
		return coworkerupstream.KeyValidation{}, f.err
	}
	return coworkerupstream.KeyValidation{Valid: f.valid}, nil
}

func (f *fakeCoworkerRevalidator) callCount() int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.calls
}

func (f *fakeCoworkerRevalidator) set(valid bool, err error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.valid = valid
	f.err = err
}

func newCoworkerTestHandler(config AuthConfig, sessions *auth.SessionManager, upstream coworkerupstream.KeyRevalidator, interval time.Duration) *authHandler {
	handler := NewAuthHandler(config, sessions)
	handler.setCoworkerAuth(upstream, interval)
	return handler
}

// newCoworkerTestEngine 把登录端点与一个探针读端点装在 coworker 中间件之后，
// 探测端点本身不是业务路由——它只是中间件放行与否的可观察出口。
func newCoworkerTestEngine(handler *authHandler) *gin.Engine {
	gin.SetMode(gin.TestMode)
	router := gin.New()
	authGroup := router.Group("/auth")
	handler.registerRoutes(authGroup)
	protected := router.Group("/coworker")
	protected.Use(handler.coworkerMiddleware())
	protected.GET("/probe", func(c *gin.Context) {
		c.JSON(http.StatusOK, gin.H{"ok": true})
	})
	return router
}

func serveCoworkerRequest(router http.Handler, method, target, body string, cookies ...*http.Cookie) *httptest.ResponseRecorder {
	request := httptest.NewRequest(method, target, strings.NewReader(body))
	request.Header.Set("Content-Type", "application/json")
	for _, cookie := range cookies {
		request.AddCookie(cookie)
	}
	response := httptest.NewRecorder()
	router.ServeHTTP(response, request)
	return response
}

func coworkerLoginCookie(t *testing.T, router http.Handler, key string) *http.Cookie {
	t.Helper()
	resp := serveCoworkerRequest(router, http.MethodPost, "/auth/coworker-login", fmt.Sprintf(`{"key":%q}`, key))
	if resp.Code != http.StatusOK {
		t.Fatalf("expected coworker login 200, got %d %s", resp.Code, resp.Body.String())
	}
	for _, cookie := range resp.Result().Cookies() {
		if cookie.Name == sessionCookieName {
			return cookie
		}
	}
	t.Fatalf("expected session cookie in %+v", resp.Result().Cookies())
	return nil
}

func TestCoworkerLoginReadLogoutFlow(t *testing.T) {
	upstream := &fakeCoworkerRevalidator{valid: true}
	sessions := auth.NewSessionManager(time.Hour)
	config := AuthConfig{Enabled: true, LoginPassword: "secret", SessionTTL: time.Hour}
	handler := newCoworkerTestHandler(config, sessions, upstream, time.Minute)
	router := newCoworkerTestEngine(handler)

	resp := serveCoworkerRequest(router, http.MethodPost, "/auth/coworker-login", `{"key":"tk-kid1-secret123"}`)
	if resp.Code != http.StatusOK {
		t.Fatalf("expected login 200, got %d %s", resp.Code, resp.Body.String())
	}
	if !strings.Contains(resp.Body.String(), `"role":"coworker"`) {
		t.Fatalf("expected coworker role in response: %s", resp.Body.String())
	}
	var cookie *http.Cookie
	for _, candidate := range resp.Result().Cookies() {
		if candidate.Name == sessionCookieName {
			cookie = candidate
		}
	}
	if cookie == nil {
		t.Fatalf("expected session cookie in %+v", resp.Result().Cookies())
	}
	if !cookie.HttpOnly || cookie.Secure || cookie.SameSite != http.SameSiteStrictMode {
		t.Fatalf("expected HttpOnly+insecure-HTTP+SameSite=Strict cookie, got %+v", cookie)
	}
	if upstream.callCount() != 1 {
		t.Fatalf("expected exactly one upstream validation at login, got %d", upstream.callCount())
	}

	session, ok := sessions.Get(cookie.Value)
	if !ok || session.Role != auth.RoleCoworker || session.CoworkerKID != "kid1" || session.CoworkerPrincipal != "cmk:kid1" {
		t.Fatalf("expected coworker session bound to cmk:kid1, got %+v ok=%v", session, ok)
	}

	read := serveCoworkerRequest(router, http.MethodGet, "/coworker/probe", "", cookie)
	if read.Code != http.StatusOK {
		t.Fatalf("expected coworker read 200, got %d %s", read.Code, read.Body.String())
	}

	logout := serveCoworkerRequest(router, http.MethodPost, "/auth/logout", "", cookie)
	if logout.Code != http.StatusNoContent {
		t.Fatalf("expected logout 204, got %d", logout.Code)
	}
	after := serveCoworkerRequest(router, http.MethodGet, "/coworker/probe", "", cookie)
	if after.Code != http.StatusUnauthorized {
		t.Fatalf("expected read after logout to be 401, got %d", after.Code)
	}
}

func TestCoworkerLoginCookieMatchesRequestScheme(t *testing.T) {
	for _, tc := range []struct {
		name           string
		target         string
		forwardedProto string
		wantSecure     bool
	}{
		{name: "direct HTTP", target: "http://keeper.test/auth/coworker-login", wantSecure: false},
		{name: "forwarded HTTP", target: "http://keeper.test/auth/coworker-login", forwardedProto: "http", wantSecure: false},
		{name: "direct HTTPS", target: "https://keeper.test/auth/coworker-login", wantSecure: true},
		{name: "forwarded HTTPS", target: "http://keeper.test/auth/coworker-login", forwardedProto: "https", wantSecure: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			upstream := &fakeCoworkerRevalidator{valid: true}
			sessions := auth.NewSessionManager(time.Hour)
			config := AuthConfig{Enabled: true, LoginPassword: "secret", SessionTTL: time.Hour}
			handler := newCoworkerTestHandler(config, sessions, upstream, time.Minute)
			router := newCoworkerTestEngine(handler)

			request := httptest.NewRequest(http.MethodPost, tc.target, strings.NewReader(`{"key":"tk-scheme-secret123"}`))
			request.Header.Set("Content-Type", "application/json")
			if tc.forwardedProto != "" {
				request.Header.Set("X-Forwarded-Proto", tc.forwardedProto)
			}
			response := httptest.NewRecorder()
			router.ServeHTTP(response, request)
			if response.Code != http.StatusOK {
				t.Fatalf("expected login 200, got %d %s", response.Code, response.Body.String())
			}

			var cookie *http.Cookie
			for _, candidate := range response.Result().Cookies() {
				if candidate.Name == sessionCookieName {
					cookie = candidate
				}
			}
			if cookie == nil {
				t.Fatalf("expected session cookie in %+v", response.Result().Cookies())
			}
			if cookie.Secure != tc.wantSecure || !cookie.HttpOnly || cookie.SameSite != http.SameSiteStrictMode {
				t.Fatalf("unexpected cookie attributes: got %+v, want Secure=%t with HttpOnly and SameSite=Strict", cookie, tc.wantSecure)
			}
		})
	}
}

func TestCoworkerRevokedKeyLosesReadsWithinRevalidateInterval(t *testing.T) {
	upstream := &fakeCoworkerRevalidator{valid: true}
	sessions := auth.NewSessionManager(time.Hour)
	config := AuthConfig{Enabled: true, LoginPassword: "secret", SessionTTL: time.Hour}
	interval := 50 * time.Millisecond
	handler := newCoworkerTestHandler(config, sessions, upstream, interval)
	router := newCoworkerTestEngine(handler)
	cookie := coworkerLoginCookie(t, router, "tk-kid2-secret123")

	upstream.set(false, nil) // 上游吊销。

	// 吊销窗口内的缓存读取仍然放行——60 秒上限语义允许的最大滞后。
	cached := serveCoworkerRequest(router, http.MethodGet, "/coworker/probe", "", cookie)
	if cached.Code != http.StatusOK {
		t.Fatalf("expected cached read inside revalidate window to pass, got %d", cached.Code)
	}

	time.Sleep(2 * interval)
	blocked := serveCoworkerRequest(router, http.MethodGet, "/coworker/probe", "", cookie)
	if blocked.Code != http.StatusUnauthorized {
		t.Fatalf("expected revoked key read after interval to be 401, got %d %s", blocked.Code, blocked.Body.String())
	}
	if _, ok := sessions.Get(cookie.Value); ok {
		t.Fatal("expected revoked session to be deleted")
	}
	// 会话已删：后续读取一律 401，绝不复活。
	again := serveCoworkerRequest(router, http.MethodGet, "/coworker/probe", "", cookie)
	if again.Code != http.StatusUnauthorized {
		t.Fatalf("expected post-revocation read to stay 401, got %d", again.Code)
	}
}

func TestCoworkerZeroBalanceKeyAcceptedThroughRealClient(t *testing.T) {
	// 零用量零余额的上游响应：recent_usage 为空、总额为零，但 key 本身有效。
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/v0/resource/plugins/credit-manager/lookup/data" {
			t.Errorf("unexpected upstream path %q", r.URL.Path)
		}
		if r.Header.Get("Authorization") != "Bearer tk-kid3-secret123" {
			t.Errorf("expected user key in Authorization header, got %q", r.Header.Get("Authorization"))
		}
		if r.URL.Query().Get("recent_only") != "1" || r.URL.Query().Get("page_size") != "1" {
			t.Errorf("expected recent_only=1&page_size=1 probe, got %q", r.URL.RawQuery)
		}
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprint(w, `{"recent_usage":[],"recent_pagination":{"page":1,"page_size":1,"total":0,"total_pages":0}}`)
	}))
	defer server.Close()

	client := coworkerupstream.NewClient(server.URL, "admin-key", 5*time.Second, false)
	validation, err := client.RevalidateKey(context.Background(), "tk-kid3-secret123")
	if err != nil || !validation.Valid {
		t.Fatalf("expected zero-usage zero-balance key to validate, got %+v err=%v", validation, err)
	}

	sessions := auth.NewSessionManager(time.Hour)
	config := AuthConfig{Enabled: true, LoginPassword: "secret", SessionTTL: time.Hour}
	handler := newCoworkerTestHandler(config, sessions, client, time.Minute)
	router := newCoworkerTestEngine(handler)
	cookie := coworkerLoginCookie(t, router, "tk-kid3-secret123")
	read := serveCoworkerRequest(router, http.MethodGet, "/coworker/probe", "", cookie)
	if read.Code != http.StatusOK {
		t.Fatalf("expected zero-balance coworker read 200, got %d", read.Code)
	}
}

func TestCoworkerRevalidationBoundary(t *testing.T) {
	upstream := &fakeCoworkerRevalidator{valid: true}
	sessions := auth.NewSessionManager(time.Hour)
	config := AuthConfig{Enabled: true, LoginPassword: "secret", SessionTTL: time.Hour}
	interval := 50 * time.Millisecond
	handler := newCoworkerTestHandler(config, sessions, upstream, interval)
	router := newCoworkerTestEngine(handler)
	cookie := coworkerLoginCookie(t, router, "tk-kid4-secret123")
	callsAfterLogin := upstream.callCount()

	// 间隔内的读取不触发新的上游探测。
	inside := serveCoworkerRequest(router, http.MethodGet, "/coworker/probe", "", cookie)
	if inside.Code != http.StatusOK {
		t.Fatalf("expected read inside interval to pass, got %d", inside.Code)
	}
	if upstream.callCount() != callsAfterLogin {
		t.Fatalf("expected no revalidation inside interval, calls=%d want %d", upstream.callCount(), callsAfterLogin)
	}

	// 越过间隔后的第一次读取必须重新验证。
	time.Sleep(2 * interval)
	beyond := serveCoworkerRequest(router, http.MethodGet, "/coworker/probe", "", cookie)
	if beyond.Code != http.StatusOK {
		t.Fatalf("expected read beyond interval to pass after revalidation, got %d", beyond.Code)
	}
	if upstream.callCount() != callsAfterLogin+1 {
		t.Fatalf("expected exactly one revalidation beyond interval, calls=%d want %d", upstream.callCount(), callsAfterLogin+1)
	}

	// 重新验证刷新时间戳：紧接的读取不再探测。
	immediate := serveCoworkerRequest(router, http.MethodGet, "/coworker/probe", "", cookie)
	if immediate.Code != http.StatusOK {
		t.Fatalf("expected immediate follow-up read to pass, got %d", immediate.Code)
	}
	if upstream.callCount() != callsAfterLogin+1 {
		t.Fatalf("expected refreshed validation timestamp to suppress probing, calls=%d", upstream.callCount())
	}
}

func TestCoworkerInvalidKeyRejectedWithoutSession(t *testing.T) {
	upstream := &fakeCoworkerRevalidator{valid: false}
	sessions := auth.NewSessionManager(time.Hour)
	config := AuthConfig{Enabled: true, LoginPassword: "secret", SessionTTL: time.Hour}
	handler := newCoworkerTestHandler(config, sessions, upstream, time.Minute)
	router := newCoworkerTestEngine(handler)

	for _, body := range []string{`{"key":"not-a-key"}`, `{"key":"tk-"}`, `{"key":"tk-kid5-secret123"}`} {
		resp := serveCoworkerRequest(router, http.MethodPost, "/auth/coworker-login", body)
		if resp.Code != http.StatusUnauthorized {
			t.Fatalf("expected 401 for %s, got %d", body, resp.Code)
		}
		for _, cookie := range resp.Result().Cookies() {
			if cookie.Name == sessionCookieName && cookie.Value != "" && cookie.MaxAge >= 0 {
				t.Fatalf("expected no session cookie for invalid key, got %+v", cookie)
			}
		}
	}
	// 畸形密钥永远不到达上游。
	if upstream.callCount() != 1 {
		t.Fatalf("expected only the well-formed invalid key to reach upstream, calls=%d", upstream.callCount())
	}
}

func TestCoworkerUpstreamOutageAfterValidityExpiryReturns503(t *testing.T) {
	upstream := &fakeCoworkerRevalidator{valid: true}
	sessions := auth.NewSessionManager(time.Hour)
	config := AuthConfig{Enabled: true, LoginPassword: "secret", SessionTTL: time.Hour}
	interval := 50 * time.Millisecond
	handler := newCoworkerTestHandler(config, sessions, upstream, interval)
	router := newCoworkerTestEngine(handler)
	cookie := coworkerLoginCookie(t, router, "tk-kid6-secret123")

	upstream.set(false, fmt.Errorf("upstream unreachable"))
	time.Sleep(2 * interval)
	outage := serveCoworkerRequest(router, http.MethodGet, "/coworker/probe", "", cookie)
	if outage.Code != http.StatusServiceUnavailable {
		t.Fatalf("expected 503 after validity lapse with upstream outage, got %d %s", outage.Code, outage.Body.String())
	}
	// 503 不删会话：上游恢复后同一会话直接恢复服务。
	upstream.set(true, nil)
	recovered := serveCoworkerRequest(router, http.MethodGet, "/coworker/probe", "", cookie)
	if recovered.Code != http.StatusOK {
		t.Fatalf("expected session to recover after upstream returns, got %d", recovered.Code)
	}
}

func TestCoworkerExpiredKeyStoreEntryDeletesSession(t *testing.T) {
	upstream := &fakeCoworkerRevalidator{valid: true}
	sessions := auth.NewSessionManager(time.Hour)
	config := AuthConfig{Enabled: true, LoginPassword: "secret", SessionTTL: time.Hour}
	handler := newCoworkerTestHandler(config, sessions, upstream, time.Minute)
	router := newCoworkerTestEngine(handler)
	cookie := coworkerLoginCookie(t, router, "tk-kid7-secret123")

	// 密钥条目消失（重启或 TTL 过期）= 会话必须删除并返回 401。
	handler.coworkerKeys.delete(cookie.Value)
	resp := serveCoworkerRequest(router, http.MethodGet, "/coworker/probe", "", cookie)
	if resp.Code != http.StatusUnauthorized {
		t.Fatalf("expected 401 for session without key entry, got %d", resp.Code)
	}
	if _, ok := sessions.Get(cookie.Value); ok {
		t.Fatal("expected session to be deleted when key entry is gone")
	}
}

func TestCoworkerMiddlewareRejectsNonCoworkerRoles(t *testing.T) {
	upstream := &fakeCoworkerRevalidator{valid: true}
	sessions := auth.NewSessionManager(time.Hour)
	config := AuthConfig{Enabled: true, LoginPassword: "secret", SessionTTL: time.Hour}
	handler := newCoworkerTestHandler(config, sessions, upstream, time.Minute)
	router := newCoworkerTestEngine(handler)

	adminToken, _, err := sessions.Create()
	if err != nil {
		t.Fatalf("create admin session: %v", err)
	}
	adminCookie := &http.Cookie{Name: sessionCookieName, Value: adminToken}
	resp := serveCoworkerRequest(router, http.MethodGet, "/coworker/probe", "", adminCookie)
	if resp.Code != http.StatusUnauthorized {
		t.Fatalf("expected admin session to be rejected on coworker path, got %d", resp.Code)
	}

	// 无 cookie、空 cookie、伪造 token 一律 401。
	for _, cookies := range [][]*http.Cookie{{}, {{Name: sessionCookieName, Value: ""}}, {{Name: sessionCookieName, Value: "forged"}}} {
		resp := serveCoworkerRequest(router, http.MethodGet, "/coworker/probe", "", cookies...)
		if resp.Code != http.StatusUnauthorized {
			t.Fatalf("expected 401 for cookies %+v, got %d", cookies, resp.Code)
		}
	}
}

func TestCoworkerAuthDisabledGrantsNoAccess(t *testing.T) {
	upstream := &fakeCoworkerRevalidator{valid: true}
	sessions := auth.NewSessionManager(time.Hour)
	config := AuthConfig{Enabled: false, SessionTTL: time.Hour}
	handler := newCoworkerTestHandler(config, sessions, upstream, time.Minute)
	router := newCoworkerTestEngine(handler)

	// auth 关闭时登录端点是 no-op：绝不发会话，也绝不触达上游。
	resp := serveCoworkerRequest(router, http.MethodPost, "/auth/coworker-login", `{"key":"tk-kid8-secret123"}`)
	if resp.Code != http.StatusNoContent {
		t.Fatalf("expected 204 no-op login when auth disabled, got %d", resp.Code)
	}
	if upstream.callCount() != 0 {
		t.Fatalf("expected no upstream call when auth disabled, calls=%d", upstream.callCount())
	}
	// 手工种入的 coworker 会话也读不到任何东西——中间件只认完整的密钥条目链。
	token, _, err := sessions.CreateCoworkerWithSourceAndMetadata("kid8", "cmk:kid8", auth.SessionSourceStandard, auth.SessionClientMetadata{})
	if err != nil {
		t.Fatalf("seed coworker session: %v", err)
	}
	read := serveCoworkerRequest(router, http.MethodGet, "/coworker/probe", "", &http.Cookie{Name: sessionCookieName, Value: token})
	if read.Code != http.StatusUnauthorized {
		t.Fatalf("expected 401 for session without key custody when auth disabled, got %d", read.Code)
	}
	// admin 会话同样不能进入 coworker 路径。
	adminToken, _, err := sessions.Create()
	if err != nil {
		t.Fatalf("create admin session: %v", err)
	}
	adminRead := serveCoworkerRequest(router, http.MethodGet, "/coworker/probe", "", &http.Cookie{Name: sessionCookieName, Value: adminToken})
	if adminRead.Code != http.StatusUnauthorized {
		t.Fatalf("expected admin session rejected on coworker path, got %d", adminRead.Code)
	}
}

func TestCoworkerSessionPersistenceRoundTripWithoutKeyMaterial(t *testing.T) {
	db, err := repository.OpenDatabase(config.Config{SQLitePath: filepath.Join(t.TempDir(), "coworker-auth-test.db")})
	if err != nil {
		t.Fatalf("OpenDatabase: %v", err)
	}
	sqlDB, err := db.DB()
	if err != nil {
		t.Fatalf("sql db: %v", err)
	}
	defer sqlDB.Close()

	// 迁移必须提供 coworker 身份列。
	for _, column := range []string{"coworker_kid", "coworker_principal"} {
		if !db.Migrator().HasColumn("auth_sessions", column) {
			t.Fatalf("expected auth_sessions.%s column after migrations", column)
		}
	}

	store := auth.NewGormSessionStore(db)
	sessions := auth.NewPersistentSessionManager(time.Hour, store)
	secret := "secret123-never-persisted"
	token, _, err := sessions.CreateCoworkerWithSourceAndMetadata("kid9", "cmk:kid9", auth.SessionSourceStandard, auth.SessionClientMetadata{})
	if err != nil {
		t.Fatalf("create coworker session: %v", err)
	}

	// 新 manager 实例强制走持久层回读，验证 kid/principal 绑定往返一致。
	reloaded := auth.NewPersistentSessionManager(time.Hour, store)
	session, ok := reloaded.Get(token)
	if !ok || session.Role != auth.RoleCoworker || session.CoworkerKID != "kid9" || session.CoworkerPrincipal != "cmk:kid9" {
		t.Fatalf("expected persisted coworker binding round-trip, got %+v ok=%v", session, ok)
	}

	// 持久层绝不出现密钥材料：逐列扫描整表文本。
	var rows []map[string]any
	if err := db.Table("auth_sessions").Find(&rows).Error; err != nil {
		t.Fatalf("scan auth_sessions: %v", err)
	}
	for _, row := range rows {
		for column, value := range row {
			if text, isString := value.(string); isString && strings.Contains(text, secret) {
				t.Fatalf("key material found in auth_sessions.%s", column)
			}
		}
	}

	// 空 kid/principal 永远建不了 coworker 会话——空身份不能放行。
	if _, _, err := sessions.CreateCoworkerWithSourceAndMetadata("", "cmk:x", auth.SessionSourceStandard, auth.SessionClientMetadata{}); err == nil {
		t.Fatal("expected empty kid to be rejected")
	}
	if _, _, err := sessions.CreateCoworkerWithSourceAndMetadata("kid9", "", auth.SessionSourceStandard, auth.SessionClientMetadata{}); err == nil {
		t.Fatal("expected empty principal to be rejected")
	}
}

func TestCoworkerKeyStoreBoundedAndTTL(t *testing.T) {
	store := newCoworkerKeyStore(2, time.Hour)
	store.put("a", "key-a", "kid-a", "cmk:kid-a")
	store.put("b", "key-b", "kid-b", "cmk:kid-b")
	store.put("c", "key-c", "kid-c", "cmk:kid-c")
	count := 0
	for _, token := range []string{"a", "b", "c"} {
		if _, ok := store.get(token); ok {
			count++
		}
	}
	if count != 2 {
		t.Fatalf("expected bounded store to hold at most 2 entries, found %d", count)
	}

	expiring := newCoworkerKeyStore(8, 10*time.Millisecond)
	expiring.put("x", "key-x", "kid-x", "cmk:kid-x")
	time.Sleep(20 * time.Millisecond)
	if _, ok := expiring.get("x"); ok {
		t.Fatal("expected TTL-expired key entry to be gone")
	}
}

func TestCoworkerRevalidateKeyClassification(t *testing.T) {
	tests := []struct {
		name      string
		status    int
		body      string
		wantValid bool
		wantErr   bool
	}{
		{"valid zero usage", http.StatusOK, `{"recent_usage":[],"recent_pagination":{"page":1,"page_size":1,"total":0,"total_pages":0}}`, true, false},
		{"valid with usage rows", http.StatusOK, `{"recent_usage":[{"id":1}],"recent_pagination":{"page":1,"page_size":1,"total":5,"total_pages":5}}`, true, false},
		{"revoked key", http.StatusUnauthorized, `{"error":"invalid"}`, false, false},
		{"forbidden key", http.StatusForbidden, `{"error":"forbidden"}`, false, false},
		{"upstream server error", http.StatusInternalServerError, `{"error":"boom"}`, false, true},
		{"additive field stays valid", http.StatusOK, `{"recent_usage":[],"recent_pagination":{"page":1,"page_size":1,"total":0,"total_pages":0},"unexpected_field":1}`, true, false},
		{"wrong-typed envelope fails closed", http.StatusOK, `{"recent_usage":[],"recent_pagination":{"page":"1","page_size":1,"total":0,"total_pages":0}}`, false, true},
		{"missing pagination echo fails closed", http.StatusOK, `{"recent_usage":[],"unexpected_field":1}`, false, true},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				w.Header().Set("Content-Type", "application/json")
				w.WriteHeader(tc.status)
				fmt.Fprint(w, tc.body)
			}))
			defer server.Close()
			client := coworkerupstream.NewClient(server.URL, "admin-key", 5*time.Second, false)
			validation, err := client.RevalidateKey(context.Background(), "tk-kid-secret")
			if tc.wantErr && err == nil {
				t.Fatal("expected error")
			}
			if !tc.wantErr && err != nil {
				t.Fatalf("unexpected error: %v", err)
			}
			if err == nil && validation.Valid != tc.wantValid {
				t.Fatalf("valid=%v want %v", validation.Valid, tc.wantValid)
			}
		})
	}
}

func TestParseCoworkerKey(t *testing.T) {
	kid, secret, ok := parseCoworkerKey("tk-abc-secret-with-dashes")
	if !ok || kid != "abc" || secret != "secret-with-dashes" {
		t.Fatalf("unexpected parse: kid=%q secret=%q ok=%v", kid, secret, ok)
	}
	for _, invalid := range []string{"", "abc", "tk-", "tk-abc-", "tk--secret", "sk-abc-secret"} {
		if _, _, ok := parseCoworkerKey(invalid); ok {
			t.Fatalf("expected %q to be rejected", invalid)
		}
	}
}

// TestCoworkerInstallIgnoresIncumbentCookieName pins the namespace isolation
// contract: on a host running both the incumbent (8318) and coworker (8319)
// Keeper, cookies are NOT port-scoped, so a coworker install must ignore a
// session presented under the incumbent cookie name and vice versa. Without
// this, a valid incumbent session would authenticate a coworker read — or the
// two installs would overwrite each other's session on login/logout.
func TestCoworkerInstallIgnoresIncumbentCookieName(t *testing.T) {
	upstream := &fakeCoworkerRevalidator{valid: true}
	sessions := auth.NewSessionManager(time.Hour)
	config := AuthConfig{Enabled: true, LoginPassword: "secret", SessionTTL: time.Hour, CoworkerInstall: true}
	handler := newCoworkerTestHandler(config, sessions, upstream, time.Minute)
	router := newCoworkerTestEngine(handler)

	// Log in through the coworker namespace and confirm the issued cookie name.
	loginResp := serveCoworkerRequest(router, http.MethodPost, "/auth/coworker-login", `{"key":"tk-kid1-secret123"}`)
	if loginResp.Code != http.StatusOK {
		t.Fatalf("expected login 200, got %d %s", loginResp.Code, loginResp.Body.String())
	}
	var coworkerCookie *http.Cookie
	for _, cookie := range loginResp.Result().Cookies() {
		if cookie.Name == "cpa_usage_keeper_coworker_session" {
			coworkerCookie = cookie
		}
	}
	if coworkerCookie == nil {
		t.Fatalf("expected coworker-namespaced cookie, got %+v", loginResp.Result().Cookies())
	}

	// The same valid token replayed under the incumbent cookie name must NOT
	// authenticate: the coworker middleware reads only its own namespace.
	spoofed := &http.Cookie{Name: sessionCookieName, Value: coworkerCookie.Value}
	if resp := serveCoworkerRequest(router, http.MethodGet, "/coworker/probe", "", spoofed); resp.Code == http.StatusOK {
		t.Fatalf("incumbent-named cookie must not authenticate a coworker install, got %d", resp.Code)
	}

	// The correctly named cookie still works.
	if resp := serveCoworkerRequest(router, http.MethodGet, "/coworker/probe", "", coworkerCookie); resp.Code != http.StatusOK {
		t.Fatalf("coworker-named cookie must authenticate, got %d %s", resp.Code, resp.Body.String())
	}
}

type staticInventoryFetcher struct {
	mu    sync.Mutex
	items []coworkerupstream.KeyInventoryItem
	err   error
	calls int
}

func (f *staticInventoryFetcher) FetchKeyInventory(context.Context) ([]coworkerupstream.KeyInventoryItem, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.calls++
	if f.err != nil {
		return nil, f.err
	}
	return append([]coworkerupstream.KeyInventoryItem(nil), f.items...), nil
}

func newAuthorityTestHandler(t *testing.T, upstream coworkerupstream.KeyRevalidator, fetcher coworkerupstream.KeyInventoryFetcher, sessions *auth.SessionManager) (*authHandler, *coworkerauth.Authority, *coworkerauth.Store, *gorm.DB) {
	t.Helper()
	db, err := gorm.Open(sqlite.Open(filepath.Join(t.TempDir(), "authority-api.db")), &gorm.Config{Logger: logger.Default.LogMode(logger.Silent)})
	if err != nil {
		t.Fatalf("open db: %v", err)
	}
	sqlDB, err := db.DB()
	if err != nil {
		t.Fatalf("sql db: %v", err)
	}
	t.Cleanup(func() { _ = sqlDB.Close() })
	if err := db.AutoMigrate(&entities.CoworkerKeyInventoryRow{}, &entities.CoworkerKeyInventoryMeta{}, &entities.CoworkerKeyVerifier{}, &entities.AuthSession{}); err != nil {
		t.Fatalf("migrate: %v", err)
	}
	store := coworkerauth.NewStore(db)
	config := AuthConfig{Enabled: true, LoginPassword: "secret", SessionTTL: time.Hour}
	handler := NewAuthHandler(config, sessions)
	handler.setCoworkerAuth(upstream, time.Minute)
	authority := coworkerauth.NewAuthority(store, handler.RevokeCoworkerKID)
	handler.setCoworkerAuthority(authority)
	if fetcher != nil {
		runner := coworkerauth.NewInventoryRunner(fetcher, authority, time.Minute)
		_ = runner.RefreshNow(context.Background())
	}
	return handler, authority, store, db
}

func seedActiveInventory(t *testing.T, store *coworkerauth.Store, keyID, kid string, enabled bool) {
	t.Helper()
	now := time.Date(2026, 12, 16, 12, 0, 0, 0, time.UTC)
	row := entities.CoworkerKeyInventoryRow{KeyID: keyID, KID: kid, Enabled: enabled, KeyCreatedAt: now.Add(-time.Hour), RefreshedAt: now}
	if err := store.ReplaceInventory([]entities.CoworkerKeyInventoryRow{row}, now, now); err != nil {
		t.Fatalf("seed inventory: %v", err)
	}
}

func TestCoworkerOfflineLoginAndReadWhenUpstreamDown(t *testing.T) {
	upstream := &fakeCoworkerRevalidator{valid: true}
	sessions := auth.NewSessionManager(time.Hour)
	handler, _, store, _ := newAuthorityTestHandler(t, upstream, nil, sessions)
	seedActiveInventory(t, store, "key-1", "kid1", true)
	router := newCoworkerTestEngine(handler)
	cookie := coworkerLoginCookie(t, router, "tk-kid1-secret123")

	// Upstream down + previously online-validated active key -> offline login succeeds.
	upstream.set(false, fmt.Errorf("cm down"))
	offlineResp := serveCoworkerRequest(router, http.MethodPost, "/auth/coworker-login", `{"key":"tk-kid1-secret123"}`)
	if offlineResp.Code != http.StatusOK {
		t.Fatalf("expected offline login 200, got %d %s", offlineResp.Code, offlineResp.Body.String())
	}
	var offlineCookie *http.Cookie
	for _, candidate := range offlineResp.Result().Cookies() {
		if candidate.Name == sessionCookieName {
			offlineCookie = candidate
		}
	}
	if offlineCookie == nil {
		t.Fatal("expected offline session cookie")
	}
	read := serveCoworkerRequest(router, http.MethodGet, "/coworker/probe", "", offlineCookie)
	if read.Code != http.StatusOK {
		t.Fatalf("expected offline session read 200, got %d %s", read.Code, read.Body.String())
	}
	_ = cookie
}

func TestCoworkerOfflineLoginRejectsUnknownNeverOnlineAndWrongSecret(t *testing.T) {
	upstream := &fakeCoworkerRevalidator{valid: true}
	sessions := auth.NewSessionManager(time.Hour)
	handler, _, store, _ := newAuthorityTestHandler(t, upstream, nil, sessions)
	seedActiveInventory(t, store, "key-1", "kid1", true)
	router := newCoworkerTestEngine(handler)
	// Online-validate kid1 once so a verifier exists.
	_ = coworkerLoginCookie(t, router, "tk-kid1-secret123")

	upstream.set(false, fmt.Errorf("cm down"))
	cases := []struct {
		name string
		key  string
	}{
		{"unknown key", "tk-kid-unknown-secret123"},
		{"never online", "tk-kid2-secret123"},
		{"wrong secret known kid", "tk-kid1-wrongsecret"},
		{"kid only", "kid1"},
		{"malformed", "tk-kid-"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			resp := serveCoworkerRequest(router, http.MethodPost, "/auth/coworker-login", fmt.Sprintf(`{"key":%q}`, tc.key))
			if resp.Code != http.StatusUnauthorized {
				t.Fatalf("expected 401 for %s, got %d %s", tc.name, resp.Code, resp.Body.String())
			}
		})
	}
}

func TestCoworkerWrongSecretOnlineRejectionDoesNotEvictLegitimateSessions(t *testing.T) {
	upstream := &fakeCoworkerRevalidator{valid: true}
	sessions := auth.NewSessionManager(time.Hour)
	handler, _, store, _ := newAuthorityTestHandler(t, upstream, nil, sessions)
	seedActiveInventory(t, store, "key-1", "kid1", true)
	router := newCoworkerTestEngine(handler)
	cookie := coworkerLoginCookie(t, router, "tk-kid1-secret123")

	// Online wrong-secret attempt: upstream rejects, but credential does not
	// match the bound verifier so legitimate sessions survive.
	upstream.set(false, nil)
	rejected := serveCoworkerRequest(router, http.MethodPost, "/auth/coworker-login", `{"key":"tk-kid1-guesssecret"}`)
	if rejected.Code != http.StatusUnauthorized {
		t.Fatalf("expected 401 for wrong secret, got %d", rejected.Code)
	}
	if read := serveCoworkerRequest(router, http.MethodGet, "/coworker/probe", "", cookie); read.Code != http.StatusOK {
		t.Fatalf("legitimate session must survive wrong-secret attempt, got %d", read.Code)
	}
	// Matching credential rejected online -> full revoke.
	upstream.set(false, nil)
	matching := serveCoworkerRequest(router, http.MethodPost, "/auth/coworker-login", `{"key":"tk-kid1-secret123"}`)
	if matching.Code != http.StatusUnauthorized {
		t.Fatalf("expected 401 for rejected matching credential, got %d", matching.Code)
	}
	if read := serveCoworkerRequest(router, http.MethodGet, "/coworker/probe", "", cookie); read.Code != http.StatusUnauthorized {
		t.Fatalf("session must be revoked after matching rejection, got %d", read.Code)
	}
}

func TestCoworkerRefreshRevocationBlocksSessionsAndOfflineLogin(t *testing.T) {
	upstream := &fakeCoworkerRevalidator{valid: true}
	sessions := auth.NewSessionManager(time.Hour)
	fetcher := &staticInventoryFetcher{items: []coworkerupstream.KeyInventoryItem{
		{KeyID: "key-1", KID: "kid1", Enabled: true, KeyCreatedAt: time.Date(2026, 12, 16, 10, 0, 0, 0, time.UTC)},
	}}
	handler, authority, _, _ := newAuthorityTestHandler(t, upstream, fetcher, sessions)
	router := newCoworkerTestEngine(handler)
	cookie := coworkerLoginCookie(t, router, "tk-kid1-secret123")

	// Refresh marks the key revoked.
	now := time.Now()
	fetcher.mu.Lock()
	fetcher.items = []coworkerupstream.KeyInventoryItem{
		{KeyID: "key-1", KID: "kid1", Enabled: true, RevokedAt: &now, KeyCreatedAt: time.Date(2026, 12, 16, 10, 0, 0, 0, time.UTC)},
	}
	fetcher.mu.Unlock()
	runner := coworkerauth.NewInventoryRunner(fetcher, authority, time.Minute)
	// Drive the runner past the 30s spacing via a fresh runner instance.
	authority.SetRefresher(nil)
	if err := runner.RefreshNow(context.Background()); err != nil {
		t.Fatalf("refresh: %v", err)
	}
	read := serveCoworkerRequest(router, http.MethodGet, "/coworker/probe", "", cookie)
	if read.Code != http.StatusUnauthorized {
		t.Fatalf("expected revoked session 401, got %d %s", read.Code, read.Body.String())
	}
	if _, ok := sessions.Get(cookie.Value); ok {
		t.Fatal("expected session removed from manager on refresh revocation")
	}
	upstream.set(false, fmt.Errorf("cm down"))
	offline := serveCoworkerRequest(router, http.MethodPost, "/auth/coworker-login", `{"key":"tk-kid1-secret123"}`)
	if offline.Code != http.StatusUnauthorized {
		t.Fatalf("expected offline login refused after revocation, got %d", offline.Code)
	}
}

func TestCoworkerMiddlewareUpstreamOutageUsesLocalInventory(t *testing.T) {
	upstream := &fakeCoworkerRevalidator{valid: true}
	sessions := auth.NewSessionManager(time.Hour)
	handler, _, store, _ := newAuthorityTestHandler(t, upstream, nil, sessions)
	seedActiveInventory(t, store, "key-1", "kid1", true)
	router := newCoworkerTestEngine(handler)
	token, _, err := sessions.CreateCoworkerWithSourceAndMetadata("kid1", "cmk:kid1", auth.SessionSourceStandard, auth.SessionClientMetadata{})
	if err != nil {
		t.Fatalf("create session: %v", err)
	}
	handler.coworkerKeys.put(token, "tk-kid1-secret123", "kid1", "cmk:kid1")

	upstream.set(false, fmt.Errorf("cm down"))
	handler.coworkerRevalidateInterval = 1 * time.Nanosecond
	time.Sleep(time.Millisecond)
	allowed := serveCoworkerRequest(router, http.MethodGet, "/coworker/probe", "", &http.Cookie{Name: sessionCookieName, Value: token})
	if allowed.Code != http.StatusOK {
		t.Fatalf("active inventory key must be allowed during outage, got %d %s", allowed.Code, allowed.Body.String())
	}
	// Inventory affirmatively marks inactive -> 401 and deletion.
	seedActiveInventory(t, store, "key-1", "kid1", false)
	handler.coworkerRevalidateInterval = 1 * time.Nanosecond
	time.Sleep(time.Millisecond)
	denied := serveCoworkerRequest(router, http.MethodGet, "/coworker/probe", "", &http.Cookie{Name: sessionCookieName, Value: token})
	if denied.Code != http.StatusUnauthorized {
		t.Fatalf("inactive inventory key must be 401 during outage, got %d %s", denied.Code, denied.Body.String())
	}
}

func TestCoworkerNoRawKeyInSQLiteAfterLogin(t *testing.T) {
	upstream := &fakeCoworkerRevalidator{valid: true}
	sessions := auth.NewSessionManager(time.Hour)
	handler, _, store, db := newAuthorityTestHandler(t, upstream, nil, sessions)
	seedActiveInventory(t, store, "key-1", "kid1", true)
	router := newCoworkerTestEngine(handler)
	rawKey := "tk-kid1-secretvalue-never-persist"
	cookie := coworkerLoginCookie(t, router, rawKey)
	_ = cookie

	tables := []string{"coworker_key_inventory", "coworker_key_inventory_meta", "coworker_key_verifiers", "auth_sessions"}
	for _, table := range tables {
		var rows []map[string]any
		if err := db.Table(table).Find(&rows).Error; err != nil {
			t.Fatalf("scan %s: %v", table, err)
		}
		for _, row := range rows {
			for column, value := range row {
				if text, ok := value.(string); ok && strings.Contains(text, rawKey) {
					t.Fatalf("raw key leaked into %s.%s", table, column)
				}
			}
		}
	}
}

// viewerKeyProviderStub answers the key lookup a viewer session needs. The coworker
// renumbers keys, so an incumbent session pointing at id 42 must not resolve to a row.
type viewerKeyProviderStub struct {
	service.CPAAPIKeyProvider
	row entities.CPAAPIKey
}

func (s viewerKeyProviderStub) FindActiveCPAAPIKeyByID(_ context.Context, id int64) (entities.CPAAPIKey, error) {
	if id != s.row.ID {
		return entities.CPAAPIKey{}, fmt.Errorf("unexpected key id %d", id)
	}
	return s.row, nil
}

func TestCoworkerInstallRefusesAPIKeyViewerSessions(t *testing.T) {
	sessions := auth.NewSessionManager(time.Hour)
	viewerToken, _, err := sessions.CreateAPIKeyViewer(42)
	if err != nil {
		t.Fatalf("create viewer session: %v", err)
	}
	adminToken, _, err := sessions.CreateWithSource(auth.SessionSourceStandard)
	if err != nil {
		t.Fatalf("create admin session: %v", err)
	}
	config := AuthConfig{Enabled: true, LoginPassword: "secret", SessionTTL: time.Hour, CoworkerInstall: true}
	handler := newCoworkerTestHandler(config, sessions, &fakeCoworkerRevalidator{valid: true}, time.Minute)
	handler.setCPAAPIKeyProvider(viewerKeyProviderStub{row: entities.CPAAPIKey{ID: 42, KeyAlias: "someone-else"}})

	gin.SetMode(gin.TestMode)
	router := gin.New()
	handler.registerRoutes(router.Group("/auth"))
	router.GET("/viewer-probe", handler.apiKeyViewerMiddleware(), func(c *gin.Context) {
		c.JSON(http.StatusOK, gin.H{"ok": true})
	})
	cookieName := handler.config.standardCookieName()
	viewerCookie := &http.Cookie{Name: cookieName, Value: viewerToken}
	adminCookie := &http.Cookie{Name: cookieName, Value: adminToken}

	session := serveCoworkerRequest(router, http.MethodGet, "/auth/session", "", viewerCookie)
	var answer sessionResponse
	if err := json.Unmarshal(session.Body.Bytes(), &answer); err != nil {
		t.Fatalf("decode session response %q: %v", session.Body.String(), err)
	}
	if answer.Authenticated || answer.APIKey != nil {
		t.Fatalf("viewer session on coworker install answered as authenticated: %s", session.Body.String())
	}
	probe := serveCoworkerRequest(router, http.MethodGet, "/viewer-probe", "", viewerCookie)
	if probe.Code != http.StatusUnauthorized {
		t.Fatalf("viewer probe on coworker install = %d, want 401", probe.Code)
	}
	if _, ok := sessions.Get(viewerToken); ok {
		t.Fatal("refused viewer session was not revoked")
	}

	admin := serveCoworkerRequest(router, http.MethodGet, "/auth/session", "", adminCookie)
	var adminAnswer sessionResponse
	if err := json.Unmarshal(admin.Body.Bytes(), &adminAnswer); err != nil {
		t.Fatalf("decode admin session response %q: %v", admin.Body.String(), err)
	}
	if !adminAnswer.Authenticated {
		t.Fatalf("admin session lost on coworker install: %s", admin.Body.String())
	}
}
