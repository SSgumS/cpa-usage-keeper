package test

import (
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	keeperapi "cpa-usage-keeper/internal/api"
	"cpa-usage-keeper/internal/coworkerupstream"
)

const pricingWriteProxyAdminKey = "test-pricing-proxy-admin-key"

// pricingUpstreamStub records the sequence of upstream calls so tests can
// prove the write reaches credit-manager verbatim and the revision reread
// happens strictly after a successful write.
type pricingUpstreamStub struct {
	mu     sync.Mutex
	events []string
	bodies map[string]string
	// writeStatus and effectiveStatus control the two endpoint classes.
	writeStatus     int
	effectiveStatus int
	effectiveBody   string
	writePayload    string
}

func newPricingUpstreamStub() *pricingUpstreamStub {
	return &pricingUpstreamStub{
		bodies:          map[string]string{},
		writeStatus:     http.StatusOK,
		writePayload:    `{"ok":true}`,
		effectiveStatus: http.StatusOK,
		effectiveBody:   `{"revision":"sha256:0123456789abcdef","items":[]}`,
	}
}

func (s *pricingUpstreamStub) record(event, body string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.events = append(s.events, event)
	s.bodies[event] = body
}

func (s *pricingUpstreamStub) calls() []string {
	s.mu.Lock()
	defer s.mu.Unlock()
	out := make([]string, len(s.events))
	copy(out, s.events)
	return out
}

func (s *pricingUpstreamStub) server(t *testing.T) *httptest.Server {
	t.Helper()
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, err := io.ReadAll(r.Body)
		if err != nil {
			t.Errorf("read upstream body: %v", err)
		}
		if got := r.Header.Get("Authorization"); got != "Bearer "+pricingWriteProxyAdminKey {
			t.Errorf("upstream call must carry the admin key bearer, got %q", got)
		}
		w.Header().Set("Content-Type", "application/json")
		switch {
		case strings.HasSuffix(r.URL.Path, "/credit-manager/pricing/effective"):
			s.record("effective", string(body))
			w.WriteHeader(s.effectiveStatus)
			_, _ = w.Write([]byte(s.effectiveBody))
		case strings.HasSuffix(r.URL.Path, "/credit-manager/pricing/enabled"):
			s.record("write:enabled", string(body))
			w.WriteHeader(s.writeStatus)
			_, _ = w.Write([]byte(s.writePayload))
		case strings.HasSuffix(r.URL.Path, "/credit-manager/pricing/delete"):
			s.record("write:delete", string(body))
			w.WriteHeader(s.writeStatus)
			_, _ = w.Write([]byte(s.writePayload))
		case strings.HasSuffix(r.URL.Path, "/credit-manager/pricing"):
			s.record("write:rules", string(body))
			w.WriteHeader(s.writeStatus)
			_, _ = w.Write([]byte(s.writePayload))
		default:
			t.Errorf("unexpected upstream path %q", r.URL.Path)
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	t.Cleanup(server.Close)
	return server
}

func coworkerPricingRouter(t *testing.T, upstreamURL string) http.Handler {
	client := coworkerupstream.NewClient(upstreamURL, pricingWriteProxyAdminKey, 5*time.Second, false).WithPseudonymizer(testCoworkerPseudonyms())
	return keeperapi.NewRouter(nil, nil, nil, nil, keeperapi.AuthConfig{}, nil, "",
		keeperapi.OptionalProviders{Coworker: &keeperapi.CoworkerProviders{Upstream: client, Pseudonyms: testCoworkerPseudonyms(), AccountNames: testCoworkerAccountNames(t, openAPITestDatabase(t))}})
}

func postPricingWrite(router http.Handler, target, body string) *httptest.ResponseRecorder {
	request := httptest.NewRequest(http.MethodPost, target, strings.NewReader(body))
	request.Header.Set(requestIntentHeaderName, requestIntentHeaderValueFetch)
	request.Header.Set("Content-Type", "application/json")
	response := httptest.NewRecorder()
	router.ServeHTTP(response, request)
	return response
}

func TestPricingWriteProxiesToCreditManagerAndRereadsRevision(t *testing.T) {
	stub := newPricingUpstreamStub()
	server := stub.server(t)
	router := coworkerPricingRouter(t, server.URL)

	writeBody := `{"provider":"anthropic","model":"claude-test","price":{"input":1000000}}`
	response := postPricingWrite(router, "/api/v1/pricing/rules", writeBody)
	if response.Code != http.StatusOK {
		t.Fatalf("proxied write status %d: %s", response.Code, response.Body.String())
	}
	if strings.TrimSpace(response.Body.String()) != stub.writePayload {
		t.Fatalf("upstream payload must pass through verbatim, got %q", response.Body.String())
	}
	calls := stub.calls()
	if len(calls) != 2 || calls[0] != "write:rules" || calls[1] != "effective" {
		t.Fatalf("write must reach credit-manager before the revision reread, got sequence %v", calls)
	}
	if stub.bodies["write:rules"] != writeBody {
		t.Fatalf("write body must forward verbatim, got %q", stub.bodies["write:rules"])
	}
}

func TestPricingWriteEnabledAndDeleteProxyPaths(t *testing.T) {
	stub := newPricingUpstreamStub()
	server := stub.server(t)
	router := coworkerPricingRouter(t, server.URL)

	if response := postPricingWrite(router, "/api/v1/pricing/rules/enabled", `{"id":"rule-1","enabled":false}`); response.Code != http.StatusOK {
		t.Fatalf("enabled write status %d: %s", response.Code, response.Body.String())
	}
	if response := postPricingWrite(router, "/api/v1/pricing/rules/delete", `{"id":"rule-1"}`); response.Code != http.StatusOK {
		t.Fatalf("delete write status %d: %s", response.Code, response.Body.String())
	}
	calls := stub.calls()
	if len(calls) != 4 || calls[0] != "write:enabled" || calls[2] != "write:delete" {
		t.Fatalf("both writes must proxy in order with rereads, got %v", calls)
	}
}

func TestPricingWriteUpstreamErrorSkipsReread(t *testing.T) {
	stub := newPricingUpstreamStub()
	stub.writeStatus = http.StatusUnprocessableEntity
	stub.writePayload = `{"error":"invalid price"}`
	server := stub.server(t)
	router := coworkerPricingRouter(t, server.URL)

	response := postPricingWrite(router, "/api/v1/pricing/rules", `{"bad":true}`)
	if response.Code != http.StatusUnprocessableEntity {
		t.Fatalf("upstream error status must pass through, got %d", response.Code)
	}
	for _, call := range stub.calls() {
		if call == "effective" {
			t.Fatalf("failed write must not trigger a revision reread: %v", stub.calls())
		}
	}
}

func TestPricingWriteRereadFailureYieldsBadGateway(t *testing.T) {
	stub := newPricingUpstreamStub()
	stub.effectiveStatus = http.StatusInternalServerError
	server := stub.server(t)
	router := coworkerPricingRouter(t, server.URL)

	response := postPricingWrite(router, "/api/v1/pricing/rules", `{"provider":"anthropic"}`)
	if response.Code != http.StatusBadGateway {
		t.Fatalf("reread failure must surface as 502, got %d", response.Code)
	}
}

func TestPricingWriteUpstreamOutageYieldsBadGateway(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {}))
	serverURL := server.URL
	server.Close()
	router := coworkerPricingRouter(t, serverURL)

	response := postPricingWrite(router, "/api/v1/pricing/rules", `{"provider":"anthropic"}`)
	if response.Code != http.StatusBadGateway {
		t.Fatalf("unreachable upstream must surface as 502, got %d", response.Code)
	}
}

// Without a credit-manager upstream the router is an incumbent install: local
// pricing writes are served by the local pricing authority and must NOT be
// rejected. Rejecting them was the coworker regression that silently killed
// every incumbent admin pricing write.
func TestPricingWritesServedLocallyWithoutUpstream(t *testing.T) {
	router := keeperapi.NewRouter(nil, nil, nil, nil, keeperapi.AuthConfig{}, nil, "")

	for _, target := range []string{"/api/v1/pricing/rules", "/api/v1/pricing/models", "/api/v1/pricing/sync/apply"} {
		response := postPricingWrite(router, target, `{}`)
		if response.Code == http.StatusServiceUnavailable {
			t.Fatalf("POST %s without upstream must not be rejected as upstream-only, got 503", target)
		}
	}

	for _, method := range []string{http.MethodPut, http.MethodDelete} {
		request := httptest.NewRequest(method, "/api/v1/pricing/models", strings.NewReader(`{}`))
		request.Header.Set(requestIntentHeaderName, requestIntentHeaderValueFetch)
		response := httptest.NewRecorder()
		router.ServeHTTP(response, request)
		if response.Code == http.StatusServiceUnavailable {
			t.Fatalf("%s /pricing/models without upstream must not be rejected as upstream-only, got 503", method)
		}
	}
}
