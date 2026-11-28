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
