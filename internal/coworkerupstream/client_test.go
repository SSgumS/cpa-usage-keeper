package coworkerupstream

import (
	"context"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
	"time"
)

const (
	testAdminKey = "test-admin-key-material"
	testUserKey  = "tk-testkid-testsecretmaterial"
)

type capturedRequest struct {
	method        string
	path          string
	query         string
	authorization string
	contentType   string
	accept        string
	body          string
}

func captureServer(t *testing.T, captured *capturedRequest) *httptest.Server {
	t.Helper()
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, err := io.ReadAll(r.Body)
		if err != nil {
			t.Errorf("read request body: %v", err)
		}
		captured.method = r.Method
		captured.path = r.URL.Path
		captured.query = r.URL.RawQuery
		captured.authorization = r.Header.Get("Authorization")
		captured.contentType = r.Header.Get("Content-Type")
		captured.accept = r.Header.Get("Accept")
		captured.body = string(body)
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(`{"ok":true}`))
	}))
	t.Cleanup(server.Close)
	return server
}

func TestDoAdminSendsBearerAdminKey(t *testing.T) {
	captured := &capturedRequest{}
	server := captureServer(t, captured)
	client := NewClient(server.URL+"/", testAdminKey, 5*time.Second, false)

	payload, status, err := client.doAdmin(context.Background(), http.MethodGet, "credit-manager/auth-quotas", url.Values{"page_size": {"24"}}, nil)
	if err != nil {
		t.Fatalf("doAdmin returned error: %v", err)
	}
	if status != http.StatusOK {
		t.Fatalf("expected status 200, got %d", status)
	}
	if string(payload) != `{"ok":true}` {
		t.Fatalf("unexpected payload: %s", payload)
	}
	if captured.authorization != "Bearer "+testAdminKey {
		t.Fatalf("expected bearer admin key, got %q", captured.authorization)
	}
	if captured.path != "/v0/management/credit-manager/auth-quotas" {
		t.Fatalf("unexpected management path: %q", captured.path)
	}
	if !strings.Contains(captured.query, "page_size=24") {
		t.Fatalf("expected query to carry page_size, got %q", captured.query)
	}
	if captured.accept != "application/json" {
		t.Fatalf("expected json accept header, got %q", captured.accept)
	}
}

func TestDoWithUserKeySendsPerRequestUserKey(t *testing.T) {
	captured := &capturedRequest{}
	server := captureServer(t, captured)
	client := NewClient(server.URL, testAdminKey, 5*time.Second, false)

	_, _, err := client.doWithUserKey(context.Background(), http.MethodGet, client.resourceURL("lookup/data"), url.Values{"recent_only": {"1"}, "page_size": {"1"}}, nil, testUserKey)
	if err != nil {
		t.Fatalf("doWithUserKey returned error: %v", err)
	}
	if captured.authorization != "Bearer "+testUserKey {
		t.Fatalf("expected bearer user key, got %q", captured.authorization)
	}
	if captured.path != "/v0/resource/plugins/credit-manager/lookup/data" {
		t.Fatalf("unexpected resource path: %q", captured.path)
	}
}

func TestKeysNeverAppearInURLOrQuery(t *testing.T) {
	captured := &capturedRequest{}
	server := captureServer(t, captured)
	client := NewClient(server.URL, testAdminKey, 5*time.Second, false)

	if _, _, err := client.doAdmin(context.Background(), http.MethodGet, "credit-manager/auth-quotas", nil, nil); err != nil {
		t.Fatalf("doAdmin returned error: %v", err)
	}
	if strings.Contains(captured.query, testAdminKey) {
		t.Fatalf("admin key leaked into query: %q", captured.query)
	}

	if _, _, err := client.doWithUserKey(context.Background(), http.MethodGet, client.resourceURL("lookup/data"), nil, nil, testUserKey); err != nil {
		t.Fatalf("doWithUserKey returned error: %v", err)
	}
	if strings.Contains(captured.query, testUserKey) {
		t.Fatalf("user key leaked into query: %q", captured.query)
	}
}

func TestKeysNeverAppearInErrors(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {}))
	serverURL := server.URL
	server.Close()

	client := NewClient(serverURL, testAdminKey, time.Second, false)
	_, _, err := client.doWithUserKey(context.Background(), http.MethodGet, client.resourceURL("lookup/data"), nil, nil, testUserKey)
	if err == nil {
		t.Fatal("expected connection error against closed server")
	}
	if strings.Contains(err.Error(), testUserKey) {
		t.Fatalf("user key leaked into error: %v", err)
	}
	if strings.Contains(err.Error(), testAdminKey) {
		t.Fatalf("admin key leaked into error: %v", err)
	}

	badURLClient := NewClient("://invalid-url", testAdminKey, time.Second, false)
	_, _, err = badURLClient.doAdmin(context.Background(), http.MethodGet, "credit-manager/auth-quotas", nil, nil)
	if err == nil {
		t.Fatal("expected error for invalid base url")
	}
	if strings.Contains(err.Error(), testAdminKey) {
		t.Fatalf("admin key leaked into error: %v", err)
	}
}

func TestForwardAdminWritePostsBodyVerbatim(t *testing.T) {
	captured := &capturedRequest{}
	server := captureServer(t, captured)
	client := NewClient(server.URL, testAdminKey, 5*time.Second, false)

	body := []byte(`{"pricing":"write-payload"}`)
	payload, status, err := client.ForwardAdminWrite(context.Background(), "credit-manager/pricing/rules", body)
	if err != nil {
		t.Fatalf("ForwardAdminWrite returned error: %v", err)
	}
	if status != http.StatusOK {
		t.Fatalf("expected status 200, got %d", status)
	}
	if len(payload) == 0 {
		t.Fatal("expected response payload")
	}
	if captured.method != http.MethodPost {
		t.Fatalf("expected POST, got %q", captured.method)
	}
	if captured.path != "/v0/management/credit-manager/pricing/rules" {
		t.Fatalf("unexpected path: %q", captured.path)
	}
	if captured.body != string(body) {
		t.Fatalf("expected verbatim body forwarding, got %q", captured.body)
	}
	if captured.contentType != "application/json" {
		t.Fatalf("expected json content type, got %q", captured.contentType)
	}
	if captured.authorization != "Bearer "+testAdminKey {
		t.Fatalf("expected bearer admin key, got %q", captured.authorization)
	}
}

func TestDecodeAllowlistRejectsUnknownFields(t *testing.T) {
	type allowlist struct {
		OK bool `json:"ok"`
	}

	var decoded allowlist
	if err := decodeAllowlist([]byte(`{"ok":true}`), &decoded); err != nil {
		t.Fatalf("expected exact-shape decode to succeed, got %v", err)
	}
	if !decoded.OK {
		t.Fatal("expected decoded ok=true")
	}

	if err := decodeAllowlist([]byte(`{"ok":true,"unexpected":"drift"}`), &decoded); err == nil {
		t.Fatal("expected unknown field to fail strict decode")
	} else if !strings.Contains(err.Error(), "upstream response shape drifted") {
		t.Fatalf("expected drift error, got %v", err)
	}

	if err := decodeAllowlist([]byte(`not-json`), &decoded); err == nil {
		t.Fatal("expected invalid json to fail decode")
	}
}

func TestRevalidateKeyRejectsEmptyObjectEnvelope(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{}`)
	}))
	t.Cleanup(server.Close)

	client := NewClient(server.URL, testAdminKey, 5*time.Second, false)
	if _, err := client.RevalidateKey(context.Background(), testUserKey); err == nil {
		t.Fatal("expected empty object envelope to fail validation")
	}
}

func TestRevalidateKeyAcceptsRealEnvelope(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{"recent_usage":[],"recent_pagination":{"page":1,"page_size":1,"total":0,"total_pages":0}}`)
	}))
	t.Cleanup(server.Close)

	client := NewClient(server.URL, testAdminKey, 5*time.Second, false)
	validation, err := client.RevalidateKey(context.Background(), testUserKey)
	if err != nil {
		t.Fatalf("expected real envelope accepted, got %v", err)
	}
	if !validation.Valid {
		t.Fatal("expected valid key")
	}
}

func TestUpstreamClientDoesNotFollowRedirects(t *testing.T) {
	target := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{"recent_usage":[],"recent_pagination":{"page":1,"page_size":1,"total":0,"total_pages":0}}`)
	}))
	t.Cleanup(target.Close)
	redirector := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, target.URL, http.StatusTemporaryRedirect)
	}))
	t.Cleanup(redirector.Close)

	client := NewClient(redirector.URL, testAdminKey, 5*time.Second, false)
	if _, err := client.RevalidateKey(context.Background(), testUserKey); err == nil {
		t.Fatal("expected redirect response to fail closed, never follow")
	}
}

// TestFetchAuthQuotasDecodesRealCreditManagerShape replays the exact response
// shape credit-manager serves (providers list, display_name, warmup, full
// window contract). Synthetic fixtures previously passed while real responses
// failed strict decoding — this fixture is the contract lock.
func TestFetchAuthQuotasDecodesRealCreditManagerShape(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{
			"items": [{
				"auth_id": "auth-1", "auth_index": "0", "provider": "anthropic",
				"display_name": "claude-main", "status": "active", "plan": "pro",
				"last_attempt_at": "2026-11-28T10:00:00Z", "last_success_at": "2026-11-28T10:00:00Z",
				"last_error_at": null, "error": "", "reset_credits": 10.5,
				"max_concurrent_requests": 5, "active_requests": 1,
				"warmup": {"id":"w1","provider":"anthropic","auth_id":"auth-1","auth_index":"0","model":"claude","schedule_key":"k","status":"done","started_at":"2026-11-28T09:00:00Z","completed_at":null,"input_tokens":1,"output_tokens":1,"window_observed":true},
				"windows": [{
					"id": "weekly", "label": "Weekly", "scope": "account", "mode": "hard",
					"unit": "usd", "currency": "USD", "used": null, "remaining": null, "limit": null,
					"used_ratio": 0.42, "remaining_ratio": 0.58, "resets_at": "2026-12-01T00:00:00Z",
					"duration_seconds": null, "cycle_start_at": null, "cycle_start_source": "",
					"partial": false, "local_attribution_status": "ok",
					"local_usage": {"request_count":1,"input_tokens":2,"output_tokens":3,"reasoning_tokens":0,"cached_tokens":0,"cache_read_tokens":0,"cache_creation_tokens":0,"total_tokens":5,"estimated_cost_micro_usd":100},
					"average_tokens_per_request": null, "estimated_remaining_requests": null,
					"prediction_available": false, "baseline_used": null, "observed_used": null,
					"history_source": "reconstructed", "scheduled_resets_at": null, "end_reason": "natural", "approximate": true
				}]
			}],
			"page": 1, "page_size": 24, "total": 1, "total_pages": 1,
			"providers": ["anthropic"]
		}`)
	}))
	t.Cleanup(server.Close)

	client := NewClient(server.URL, testAdminKey, 5*time.Second, false)
	page, err := client.FetchAuthQuotas(context.Background(), 24, 84, 2000)
	if err != nil {
		t.Fatalf("real-shape auth-quotas must decode: %v", err)
	}
	if len(page.Items) != 1 {
		t.Fatalf("expected 1 account, got %d", len(page.Items))
	}
	item := page.Items[0]
	if item.Provider != "anthropic" || item.Status != "active" || item.Plan != "pro" {
		t.Fatalf("unexpected mapping: %+v", item)
	}
	if len(item.Windows) != 1 {
		t.Fatalf("expected 1 window, got %d", len(item.Windows))
	}
	// Pseudonymization must hold: nothing upstream-identifying in the output.
	if item.Pseudonym == "" || item.Pseudonym == "auth-1" || item.Pseudonym == "claude-main" {
		t.Fatalf("pseudonym must be opaque, got %q", item.Pseudonym)
	}
}
