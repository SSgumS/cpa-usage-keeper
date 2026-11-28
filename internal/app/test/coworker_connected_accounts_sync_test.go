package test

import (
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

// TestCoworkerConnectedAccountsRefreshWiredIntoStartup proves the production
// startup path runs the background refresh and that the handler reads the same
// cache the runner fills. Without the shared instance the endpoint remains in
// its empty-incomplete state even though the upstream was fetched successfully.
func TestCoworkerConnectedAccountsRefreshWiredIntoStartup(t *testing.T) {
	var quotaCalls atomic.Int32
	var pageSizeSeen atomic.Value
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/v0/management/credit-manager/auth-quotas":
			quotaCalls.Add(1)
			pageSizeSeen.Store(r.URL.Query().Get("page_size"))
			if r.URL.Query().Get("page_size") != "24" || r.URL.Query().Has("q") {
				w.WriteHeader(http.StatusBadRequest)
				_, _ = io.WriteString(w, `{}`)
				return
			}
			_, _ = io.WriteString(w, `{"items":[{"auth_id":"raw-auth-id","auth_index":"raw-auth-index","provider":"openai","status":"active","windows":[]}],"page":1,"page_size":24,"total":1,"total_pages":1}`)
		case "/v0/resource/plugins/credit-manager/lookup/data":
			if r.Header.Get("Authorization") != "Bearer tk-loadtest-secret" {
				w.WriteHeader(http.StatusUnauthorized)
				_, _ = io.WriteString(w, `{}`)
				return
			}
			_, _ = io.WriteString(w, `{"recent_usage":[],"recent_pagination":{"page":1,"page_size":1,"total":0,"total_pages":0}}`)
		default:
			w.WriteHeader(http.StatusNotFound)
			_, _ = io.WriteString(w, `{}`)
		}
	}))
	t.Cleanup(upstream.Close)

	cfg := pricingRuntimeConfig(t)
	cfg.MainSQLitePath = createCoworkerSourceFixture(t)
	cfg.SyncReadOverlap = 30 * time.Minute
	cfg.SyncStaleAfter = 15 * time.Minute
	cfg.PricingStaleAfter = 180 * time.Second
	cfg.CreditManagerAdminKey = "secret"
	cfg.CreditManagerBaseURL = upstream.URL
	cfg.SyncInterval = 20 * time.Millisecond
	cfg.AuthEnabled = true
	cfg.LoginPassword = "admin-password"
	cfg.AuthSessionTTL = time.Hour
	cfg.CoworkerRevalidateInterval = time.Minute
	cfg.ConnectedAccountsPageSize = 24
	cfg.ConnectedAccountsMaxPages = 84
	cfg.ConnectedAccountsMaxAccounts = 2000

	app, baseURL, _ := startPricingRuntime(t, cfg)
	waitPricingRuntimePhase(t, baseURL, "ready")
	if app.CoworkerAccountsSync == nil {
		t.Fatal("connected accounts sync runner is not wired into the application")
	}

	deadline := time.Now().Add(3 * time.Second)
	for quotaCalls.Load() == 0 && time.Now().Before(deadline) {
		time.Sleep(10 * time.Millisecond)
	}
	if quotaCalls.Load() == 0 {
		t.Fatal("background connected accounts refresh did not call upstream")
	}
	if got, _ := pageSizeSeen.Load().(string); got != "24" {
		t.Fatalf("connected accounts page size = %q, want 24", got)
	}

	loginBody := strings.NewReader(`{"key":"tk-loadtest-secret"}`)
	loginReq, err := http.NewRequest(http.MethodPost, baseURL+"/api/v1/auth/coworker-login", loginBody)
	if err != nil {
		t.Fatal(err)
	}
	loginReq.Header.Set("Content-Type", "application/json")
	loginReq.Header.Set("X-CPA-Usage-Keeper-Request", "fetch")
	loginResp, err := (&http.Client{Timeout: 3 * time.Second}).Do(loginReq)
	if err != nil {
		t.Fatalf("coworker login request: %v", err)
	}
	defer loginResp.Body.Close()
	if loginResp.StatusCode != http.StatusOK {
		body, _ := io.ReadAll(loginResp.Body)
		t.Fatalf("coworker login status = %d body=%s", loginResp.StatusCode, body)
	}
	var sessionCookie *http.Cookie
	for _, cookie := range loginResp.Cookies() {
		// coworker 安装的 cookie 命名空间独立于 incumbent：同主机并存的两个
		// 实例不能用同一个 cookie 名互相覆盖会话。
		if cookie.Name == "cpa_usage_keeper_coworker_session" {
			sessionCookie = cookie
		}
	}
	if sessionCookie == nil {
		t.Fatal("coworker login did not issue a session cookie")
	}

	accountsReq, err := http.NewRequest(http.MethodGet, baseURL+"/api/v1/coworker/connected-accounts", nil)
	if err != nil {
		t.Fatal(err)
	}
	accountsReq.Header.Set("X-CPA-Usage-Keeper-Request", "fetch")
	accountsReq.AddCookie(sessionCookie)
	accountsResp, err := (&http.Client{Timeout: 3 * time.Second}).Do(accountsReq)
	if err != nil {
		t.Fatalf("connected accounts request: %v", err)
	}
	defer accountsResp.Body.Close()
	body, err := io.ReadAll(accountsResp.Body)
	if err != nil {
		t.Fatalf("read connected accounts response: %v", err)
	}
	if accountsResp.StatusCode != http.StatusOK {
		t.Fatalf("connected accounts status = %d body=%s", accountsResp.StatusCode, body)
	}
	text := string(body)
	if !strings.Contains(text, `"pseudonym"`) || strings.Contains(text, `"incomplete":true`) {
		t.Fatalf("background snapshot did not reach coworker endpoint: %s", text)
	}
	if strings.Contains(text, "raw-auth-id") || strings.Contains(text, "raw-auth-index") {
		t.Fatalf("connected accounts response leaked raw identifiers: %s", text)
	}
}
