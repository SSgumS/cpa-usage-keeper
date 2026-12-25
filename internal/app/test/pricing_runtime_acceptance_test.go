package test

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	keeperapp "cpa-usage-keeper/internal/app"
	"cpa-usage-keeper/internal/config"
)

// TestPricingRuntimeHTTPExposesWriteProxyContract 通过真正监听的 App 验证 M-005 后的定价契约：
// 本地定价路由全部返回 404，写代理路由已注册（上游不可达时返回 5xx 而非 404）。
func TestPricingRuntimeHTTPExposesWriteProxyContract(t *testing.T) {
	cfg := pricingRuntimeConfig(t)
	cfg.MainSQLitePath = createCoworkerSourceFixture(t)
	cfg.CreditManagerBaseURL = "https://cpa.example.com"
	cfg.CreditManagerAdminKey = "secret"
	cfg.SyncInterval = time.Minute
	cfg.SyncReadOverlap = 30 * time.Minute
	cfg.SyncStaleAfter = 15 * time.Minute
	cfg.PricingStaleAfter = 180 * time.Second
	_, baseURL, _ := startPricingRuntime(t, cfg)
	waitPricingRuntimePhase(t, baseURL, "ready")
	if status, body := pricingRuntimeRequest(t, http.MethodGet, baseURL+"/readyz", nil); status != http.StatusOK {
		t.Fatalf("fresh startup readiness: %d %s", status, body)
	}
	for _, route := range []struct{ method, path string }{
		{http.MethodGet, "/api/v1/pricing"},
		{http.MethodPut, "/api/v1/pricing"},
		{http.MethodGet, "/api/v1/pricing/models"},
		{http.MethodPut, "/api/v1/pricing/models"},
		{http.MethodDelete, "/api/v1/pricing/models"},
		{http.MethodGet, "/api/v1/pricing/model-options"},
		{http.MethodGet, "/api/v1/pricing/sync/fetch"},
		{http.MethodPost, "/api/v1/pricing/sync/apply"},
		{http.MethodGet, "/api/v1/pricing/sync/preview"},
		{http.MethodPost, "/api/v1/pricing/recalculations"},
		{http.MethodGet, "/api/v1/pricing/recalculations/current"},
		{http.MethodGet, "/api/v1/pricing/recalculations/options"},
	} {
		status, body := pricingRuntimeRequest(t, route.method, baseURL+route.path, nil)
		if status != http.StatusNotFound {
			t.Errorf("legacy pricing route %s %s: status=%d body=%s, want 404", route.method, route.path, status, body)
		}
	}
	// 写代理路由的信用管理端不可达，任何非 404 状态都证明路由已注册并进入代理路径。
	for _, path := range []string{"/api/v1/pricing/rules", "/api/v1/pricing/rules/enabled", "/api/v1/pricing/rules/delete"} {
		status, body := pricingRuntimeRequest(t, http.MethodPost, baseURL+path, []byte(`{}`))
		if status == http.StatusNotFound {
			t.Errorf("pricing write-proxy route %s is missing: status=%d body=%s", path, status, body)
		}
	}
}

// TestPricingRuntimeFailureKeepsPublicShell 证明无法打开数据库时仍可看失败状态，普通 API 不误报就绪。
func TestPricingRuntimeFailureKeepsPublicShell(t *testing.T) {
	cfg := pricingRuntimeConfig(t)
	cfg.SQLitePath = t.TempDir() // 目录不是 SQLite 文件，产生真实初始化错误。
	_, baseURL, _ := startPricingRuntime(t, cfg)
	waitPricingRuntimePhase(t, baseURL, "failed")
	status, body := pricingRuntimeRequest(t, http.MethodGet, baseURL+"/healthz", nil)
	if status != http.StatusOK {
		t.Fatalf("failed startup health: %d %s", status, body)
	}
	status, body = pricingRuntimeRequest(t, http.MethodGet, baseURL+"/readyz", nil)
	if status != http.StatusServiceUnavailable || !bytes.Contains(body, []byte(`"phase":"failed"`)) {
		t.Fatalf("failed startup readiness: %d %s", status, body)
	}
	status, body = pricingRuntimeRequest(t, http.MethodGet, baseURL+"/api/v1/pricing/models", nil)
	if status != http.StatusServiceUnavailable || !bytes.Contains(body, []byte("migration_in_progress")) {
		t.Fatalf("failed startup exposed business: %d %s", status, body)
	}
}

func pricingRuntimeConfig(t *testing.T) config.Config {
	t.Helper()
	cpa := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusNotFound)
		_, _ = io.WriteString(w, `{}`)
	}))
	t.Cleanup(cpa.Close)
	cfg := testAppConfig(t)
	cfg.AppHost, cfg.AppBasePath = "127.0.0.1", "/keeper"
	cfg.CPABaseURL, cfg.CPAManagementKey = cpa.URL, "test-only"
	cfg.RequestTimeout, cfg.MetadataSyncInterval = 200*time.Millisecond, time.Hour
	cfg.BackupEnabled = false
	cfg.AppPort = freeLoopbackPort(t)
	return cfg
}

// freeLoopbackPort releases the port before the app binds it, so slow setup
// belongs before this call.
func freeLoopbackPort(t *testing.T) string {
	t.Helper()
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	port := fmt.Sprint(listener.Addr().(*net.TCPAddr).Port)
	if err := listener.Close(); err != nil {
		t.Fatal(err)
	}
	return port
}

func startPricingRuntime(t *testing.T, cfg config.Config) (*keeperapp.App, string, context.CancelFunc) {
	t.Helper()
	application, err := keeperapp.NewWithConfig(cfg)
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- application.RunContext(ctx) }()
	t.Cleanup(func() {
		cancel()
		select {
		case err := <-done:
			if err != nil {
				t.Errorf("stop runtime: %v", err)
			}
		case <-time.After(10 * time.Second):
			t.Error("runtime did not stop after cancellation")
		}
		if err := application.Close(); err != nil {
			t.Errorf("close runtime: %v", err)
		}
	})
	return application, "http://" + cfg.ListenAddress() + cfg.AppBasePath, cancel
}

func waitPricingRuntimePhase(t *testing.T, baseURL, phase string) {
	t.Helper()
	client := &http.Client{Timeout: time.Second}
	deadline := time.Now().Add(15 * time.Second)
	for time.Now().Before(deadline) {
		response, err := client.Get(baseURL + "/api/v1/startup/status")
		if err == nil {
			var state struct {
				Phase string `json:"phase"`
			}
			decodeErr := json.NewDecoder(response.Body).Decode(&state)
			_ = response.Body.Close()
			if decodeErr == nil && state.Phase == phase {
				return
			}
			if decodeErr == nil && state.Phase == "failed" && phase != "failed" {
				t.Fatal("runtime initialization failed")
			}
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatalf("runtime did not reach phase %s", phase)
}

func pricingRuntimeRequest(t *testing.T, method, target string, body []byte) (int, []byte) {
	t.Helper()
	request, err := http.NewRequest(method, target, bytes.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	request.Header.Set("X-CPA-Usage-Keeper-Request", "fetch")
	request.Header.Set("Content-Type", "application/json")
	response, err := (&http.Client{Timeout: 3 * time.Second}).Do(request)
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	data, err := io.ReadAll(response.Body)
	if err != nil {
		t.Fatal(err)
	}
	return response.StatusCode, data
}
