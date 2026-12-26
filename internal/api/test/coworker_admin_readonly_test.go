package test

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	keeperapi "cpa-usage-keeper/internal/api"
	"cpa-usage-keeper/internal/auth"
	"cpa-usage-keeper/internal/cpa/dto/models"
	"cpa-usage-keeper/internal/cpa/dto/response"
	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/pricing"
	"cpa-usage-keeper/internal/quota"
	"cpa-usage-keeper/internal/service"
	"github.com/gin-gonic/gin"
)

const readOnlyMirrorBody = `{"error":"this instance shows the main keeper read-only","code":"read_only_mirror"}`

// How an admin GET route behaves on a coworker install.
const (
	mirrorReadSynced  = "synced"
	mirrorReadLocal   = "local"
	mirrorReadRefused = "refused"
)

// adminReadRoutes names every admin GET route of a coworker install. A new route
// fails the sweep until it is classified here.
var adminReadRoutes = map[string]string{
	"/api/v1/auth/sessions":                              mirrorReadLocal,
	"/api/v1/keeper-logs":                                mirrorReadLocal,
	"/api/v1/models":                                     mirrorReadLocal,
	"/api/v1/quota/auto-refresh/settings":                mirrorReadLocal,
	"/api/v1/quota/claude-reset-grants/:auth_index":      mirrorReadRefused,
	"/api/v1/quota/history/:auth_index":                  mirrorReadSynced,
	"/api/v1/quota/inspection":                           mirrorReadLocal,
	"/api/v1/quota/refresh/:auth_index":                  mirrorReadLocal,
	"/api/v1/quota/reset-credits/:auth_index":            mirrorReadRefused,
	"/api/v1/status":                                     mirrorReadLocal,
	"/api/v1/update/check":                               mirrorReadLocal,
	"/api/v1/usage/activity":                             mirrorReadSynced,
	"/api/v1/usage/analysis":                             mirrorReadSynced,
	"/api/v1/usage/analysis/latency":                     mirrorReadSynced,
	"/api/v1/usage/analysis/subscription-quotas":         mirrorReadSynced,
	"/api/v1/usage/api-keys":                             mirrorReadSynced,
	"/api/v1/usage/api-keys/options":                     mirrorReadSynced,
	"/api/v1/usage/api-keys/settings":                    mirrorReadSynced,
	"/api/v1/usage/events":                               mirrorReadSynced,
	"/api/v1/usage/events/:id/request-log":               mirrorReadLocal,
	"/api/v1/usage/events/:id/request-log/download-file": mirrorReadRefused,
	"/api/v1/usage/events/export":                        mirrorReadSynced,
	"/api/v1/usage/events/filters/models":                mirrorReadSynced,
	"/api/v1/usage/events/filters/sources":               mirrorReadSynced,
	"/api/v1/usage/events/live":                          mirrorReadSynced,
	"/api/v1/usage/identities":                           mirrorReadSynced,
	"/api/v1/usage/identities/:id":                       mirrorReadSynced,
	"/api/v1/usage/identities/:id/errors":                mirrorReadSynced,
	"/api/v1/usage/identities/:id/models":                mirrorReadSynced,
	"/api/v1/usage/identities/page":                      mirrorReadSynced,
	"/api/v1/usage/overview":                             mirrorReadSynced,
	"/api/v1/usage/overview/comparisons":                 mirrorReadSynced,
	"/api/v1/usage/overview/realtime":                    mirrorReadSynced,
	"/api/v1/usage/sessions":                             mirrorReadSynced,
}

// mirrorAllowedWrites are the only admin writes live on a coworker install.
var mirrorAllowedWrites = map[string]bool{
	"POST /api/v1/quota/cache":           true,
	"PATCH /api/v1/auth/sessions/:id":    true,
	"DELETE /api/v1/auth/sessions/:id":   true,
	"POST /api/v1/pricing/rules":         true,
	"POST /api/v1/pricing/rules/enabled": true,
	"POST /api/v1/pricing/rules/delete":  true,
}

// routesOutsideAdmin are public, session, key-viewer and coworker routes. They
// sit outside the admin group, so the read-only guard does not cover them.
var routesOutsideAdmin = map[string]bool{
	"GET /healthz":                         true,
	"GET /readyz":                          true,
	"GET /api/v1/ping":                     true,
	"GET /api/v1/version":                  true,
	"GET /api/v1/startup/status":           true,
	"GET /api/v1/auth/session":             true,
	"GET /api/v1/auth/oidc/callback":       true,
	"POST /api/v1/auth/oidc/login":         true,
	"POST /api/v1/auth/login":              true,
	"POST /api/v1/auth/logout":             true,
	"POST /api/v1/auth/api-key-login":      true,
	"POST /api/v1/auth/coworker-login":     true,
	"GET /api/v1/key-activity":             true,
	"GET /api/v1/key-analysis":             true,
	"GET /api/v1/key-analysis/latency":     true,
	"GET /api/v1/key-overview":             true,
	"GET /api/v1/key-overview/comparisons": true,
	"GET /api/v1/key-overview/realtime":    true,
}

// newMirrorAdminHarness wires every admin provider the app wires. The credential
// and request-log providers panic when called, because their routes are refused.
func newMirrorAdminHarness(t *testing.T) (*coworkerHarness, *gin.Engine) {
	t.Helper()
	harness := newCoworkerHarness(t, newCoworkerUpstreamStub(), 0)
	config := keeperapi.AuthConfig{Enabled: true, LoginPassword: coworkerTestPassword, SessionTTL: time.Hour}
	handler := keeperapi.NewAuthHandler(config, auth.NewSessionManager(time.Hour))
	quotaService := quota.NewSyncedService(harness.db)
	t.Cleanup(quotaService.StopRefreshTasks)
	router := keeperapi.NewRouter(nil, nil, service.NewUsageService(harness.db, pricing.NewCatalog(pricing.EmptySnapshot())), nil, config, handler, "", keeperapi.OptionalProviders{
		Coworker:        harness.providers,
		CPAAPIKeys:      service.NewCPAAPIKeyService(harness.db),
		UsageIdentity:   service.NewUsageIdentityServiceWithOptions(harness.db, nil, service.UsageIdentityServiceOptions{ReadOnlyMirror: true}),
		ErrorEvents:     service.NewErrorEventService(harness.db),
		UsageEventsLive: service.NewUsageEventsNotifier(),
		Quota:           quotaService,
		Credentials: struct {
			service.CredentialsManagementProvider
		}{},
		CredentialStatus: struct {
			service.CredentialStatusProvider
		}{},
		CredentialPriority: struct {
			service.CredentialPriorityProvider
		}{},
		RequestLogs: struct{ service.RequestLogProvider }{},
		Models:      &availableModelsStub{result: &response.ModelsResult{Payload: models.ModelsResponse{Object: "list", Data: coworkerTestCatalog()}}},
		Status:      keeperapi.StatusRouteConfig{CoworkerInstall: true, CPARequestLogAccessEnabled: true},
	})
	harness.router = router
	return harness, router
}

var mirrorRouteParams = strings.NewReplacer(":auth_index", "abc", ":cycle_id", "1", ":id", "1")

// mirrorRequest bounds the request time, so the live stream returns too.
func mirrorRequest(t *testing.T, router http.Handler, method, path string, cookie *http.Cookie) *httptest.ResponseRecorder {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 500*time.Millisecond)
	defer cancel()
	request := httptest.NewRequest(method, mirrorRouteParams.Replace(path), strings.NewReader(`{}`)).WithContext(ctx)
	request.Header.Set("Content-Type", "application/json")
	request.Header.Set(coworkerIntentHeader, "fetch")
	if cookie != nil {
		request.AddCookie(cookie)
	}
	recorder := httptest.NewRecorder()
	router.ServeHTTP(recorder, request)
	return recorder
}

func TestCoworkerInstallGuardsEveryAdminRoute(t *testing.T) {
	harness, engine := newMirrorAdminHarness(t)
	admin := adminLoginCookieFor(t, harness.router)
	coworker := coworkerLoginCookieFor(t, harness.router, coworkerTestUserKey)

	seenReads, seenWrites := map[string]bool{}, map[string]bool{}
	for _, route := range engine.Routes() {
		name := route.Method + " " + route.Path
		if routesOutsideAdmin[name] || strings.HasPrefix(route.Path, "/api/v1/coworker/") {
			continue
		}
		refused := false
		if route.Method == http.MethodGet {
			class, classified := adminReadRoutes[route.Path]
			if !classified {
				t.Errorf("%s is not classified as synced, local or refused", name)
				continue
			}
			seenReads[route.Path] = true
			refused = class == mirrorReadRefused
		} else {
			seenWrites[name] = true
			refused = !mirrorAllowedWrites[name]
		}

		if response := mirrorRequest(t, engine, route.Method, route.Path, nil); response.Code != http.StatusUnauthorized {
			t.Errorf("%s without a session: status %d, want 401", name, response.Code)
		}
		if response := mirrorRequest(t, engine, route.Method, route.Path, coworker); response.Code != http.StatusNotFound {
			t.Errorf("%s with a coworker session: status %d, want 404", name, response.Code)
		}
		// Ending session 1 would log this test's admin out.
		if name == "DELETE /api/v1/auth/sessions/:id" {
			continue
		}
		response := mirrorRequest(t, engine, route.Method, route.Path, admin)
		body := response.Body.String()
		if refused && (response.Code != http.StatusForbidden || body != readOnlyMirrorBody) {
			t.Errorf("%s with an admin session: %d %s, want 403 %s", name, response.Code, body, readOnlyMirrorBody)
		}
		if !refused && strings.Contains(body, "read_only_mirror") {
			t.Errorf("%s is live on a coworker install but was refused", name)
		}
	}

	for path := range adminReadRoutes {
		if !seenReads[path] {
			t.Errorf("classified admin read GET %s is not registered", path)
		}
	}
	for name := range mirrorAllowedWrites {
		if !seenWrites[name] {
			t.Errorf("allowed write %s is not registered", name)
		}
	}
	for _, name := range []string{
		"POST /api/v1/usage/identities/:id/subscription-billing/renew",
		"POST /api/v1/usage/identities/:id/subscription-billing/undo",
		"PATCH /api/v1/ai-providers/:auth_index/priority",
		"PATCH /api/v1/ai-providers/:auth_index/status",
		"PATCH /api/v1/credentials/status",
		"POST /api/v1/usage/events/:id/request-log/download-token",
	} {
		if !seenWrites[name] {
			t.Errorf("write %s was not swept", name)
		}
	}
}

func TestCoworkerInstallEndsOneSessionLocally(t *testing.T) {
	harness, _ := newMirrorAdminHarness(t)
	admin := adminLoginCookieFor(t, harness.router)
	response := coworkerDo(t, harness.router, http.MethodDelete, "/api/v1/auth/sessions/unknown", admin)
	if strings.Contains(response.Body.String(), "read_only_mirror") {
		t.Fatalf("ending a session is allowed but was refused: %d", response.Code)
	}
}

func TestCoworkerInstallDoesNotRegisterMainOnlyWrites(t *testing.T) {
	harness, _ := newMirrorAdminHarness(t)
	admin := adminLoginCookieFor(t, harness.router)
	for _, name := range []string{
		"PUT /api/v1/pricing/models",
		"DELETE /api/v1/pricing/models",
		"POST /api/v1/pricing/sync/apply",
		"POST /api/v1/pricing/recalculations",
		"POST /api/v1/usage/events/import",
	} {
		method, path, _ := strings.Cut(name, " ")
		if response := coworkerDo(t, harness.router, method, path, admin); response.Code != http.StatusNotFound {
			t.Errorf("%s status %d, want 404 for a route not registered on a coworker install", name, response.Code)
		}
	}
}

func TestCoworkerInstallServesQuotaCardsFromSyncedCycles(t *testing.T) {
	harness, _ := newMirrorAdminHarness(t)
	admin := adminLoginCookieFor(t, harness.router)
	observedAt := time.Now().UTC().Truncate(time.Second).Add(-time.Minute)
	resetAt := observedAt.Add(time.Hour)
	if err := harness.db.Create(&entities.UsageIdentity{Name: "codex", AuthType: entities.UsageIdentityAuthTypeCredential, Identity: "auth-codex", Type: "codex"}).Error; err != nil {
		t.Fatalf("seed identity: %v", err)
	}
	cycle := entities.QuotaCycle{Provider: "codex", AuthIndex: "auth-codex", QuotaKey: "rate_limit.primary_window", WindowSeconds: 18000,
		ResetAtSource: entities.QuotaResetAtSourceAbsolute, WindowStartedAt: resetAt.Add(-5 * time.Hour), ResetAt: resetAt,
		FirstObservedAt: observedAt, LastObservedAt: observedAt, CreatedAt: observedAt, UpdatedAt: observedAt}
	if err := harness.db.Create(&cycle).Error; err != nil {
		t.Fatalf("seed cycle: %v", err)
	}
	if err := harness.db.Create(&entities.QuotaPercentSegment{CycleID: cycle.ID, RemainingPercent: 30, FirstObservedAt: observedAt, LastObservedAt: observedAt,
		ObservationCount: 1, CreatedAt: observedAt, UpdatedAt: observedAt}).Error; err != nil {
		t.Fatalf("seed segment: %v", err)
	}

	request := httptest.NewRequest(http.MethodPost, "/api/v1/quota/cache", strings.NewReader(`{"auth_indexes":["auth-codex"]}`))
	request.Header.Set("Content-Type", "application/json")
	request.Header.Set(coworkerIntentHeader, "fetch")
	request.AddCookie(admin)
	recorder := httptest.NewRecorder()
	harness.router.ServeHTTP(recorder, request)
	var body quota.CacheResponse
	if err := json.Unmarshal(recorder.Body.Bytes(), &body); err != nil || recorder.Code != http.StatusOK {
		t.Fatalf("quota cache: %d err=%v", recorder.Code, err)
	}
	if len(body.Items) != 1 || body.Items[0].Quota == nil || len(body.Items[0].Quota.Quota) != 1 || body.Items[0].Quota.Quota[0].UsedPercent == nil || *body.Items[0].Quota.Quota[0].UsedPercent != 70 {
		t.Fatalf("quota cache = %s, want one card at 70 percent used", recorder.Body.String())
	}
}

func TestCoworkerInstallReportsInspectionUnavailable(t *testing.T) {
	harness, _ := newMirrorAdminHarness(t)
	admin := adminLoginCookieFor(t, harness.router)
	response := coworkerGet(t, harness.router, "/api/v1/quota/inspection", admin)
	const want = `{"available":false,"total":0,"cached":0,"running":false,"completed":false,"normal":0,"limit_reached":0,"unauthorized_401":0,"payment_required_402":0,"unauthorized_401_402":0,"other_failed":0,"unknown":0,"results":[]}`
	if response.Code != http.StatusOK || response.Body.String() != want {
		t.Fatalf("inspection = %d %s, want 200 %s", response.Code, response.Body.String(), want)
	}
}

func TestCoworkerInstallRefusesAPIKeyLoginForCopiedNativeKey(t *testing.T) {
	stub := newCoworkerUpstreamStub()
	harness := newCoworkerHarness(t, stub, 0)
	if err := harness.db.AutoMigrate(&entities.CPAAPIKey{}); err != nil {
		t.Fatalf("migrate cpa api keys: %v", err)
	}
	const nativeKey = "copied-native-key-value"
	if err := harness.db.Create(&entities.CPAAPIKey{APIKey: nativeKey, SourceType: entities.CPAAPIKeySourceNative}).Error; err != nil {
		t.Fatalf("seed native key: %v", err)
	}

	request := httptest.NewRequest(http.MethodPost, "/api/v1/auth/api-key-login", strings.NewReader(fmt.Sprintf(`{"apiKey":%q}`, nativeKey)))
	request.Header.Set("Content-Type", "application/json")
	request.Header.Set(coworkerIntentHeader, "fetch")
	response := httptest.NewRecorder()
	harness.router.ServeHTTP(response, request)
	if response.Code != http.StatusUnauthorized {
		t.Fatalf("api-key-login status %d, want 401: %s", response.Code, response.Body.String())
	}
	if len(response.Result().Cookies()) != 0 {
		t.Fatal("api-key-login issued a session cookie on a coworker install")
	}
}

func TestCoworkerInstallSessionReportsAPIKeyLoginDisabledBeforeLogin(t *testing.T) {
	stub := newCoworkerUpstreamStub()
	harness := newCoworkerHarness(t, stub, 0)

	response := coworkerGet(t, harness.router, "/api/v1/auth/session", nil)
	if response.Code != http.StatusOK {
		t.Fatalf("GET auth/session status %d: %s", response.Code, response.Body.String())
	}
	body := decodeBody(t, response)
	enabled, present := body["api_key_login_enabled"]
	if !present {
		t.Fatalf("auth/session omits api_key_login_enabled on a coworker install: %v", body)
	}
	if enabled != false {
		t.Fatalf("api_key_login_enabled = %v, want false", enabled)
	}
}
