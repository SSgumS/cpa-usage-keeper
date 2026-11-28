package test

import (
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	keeperapi "cpa-usage-keeper/internal/api"
	"cpa-usage-keeper/internal/coworkerupstream"
)

func TestPricingRouterRegistersOnlyCompleteContract(t *testing.T) {
	upstream := coworkerupstream.NewClient("http://127.0.0.1:0", "test-key", 5*time.Second, false)
	router := keeperapi.NewRouter(nil, nil, nil, nil, keeperapi.AuthConfig{}, nil, "",
		keeperapi.OptionalProviders{Coworker: &keeperapi.CoworkerProviders{Upstream: upstream}})
	registered := make(map[string]bool)
	for _, route := range router.Routes() {
		registered[route.Method+" "+route.Path] = true
	}
	for _, route := range []string{
		"POST /api/v1/pricing/rules", "POST /api/v1/pricing/rules/enabled", "POST /api/v1/pricing/rules/delete",
	} {
		if !registered[route] {
			t.Errorf("pricing write-proxy route %s is missing", route)
		}
	}
	for _, route := range []struct{ method, path string }{
		{http.MethodGet, "/api/v1/pricing"}, {http.MethodPut, "/api/v1/pricing"}, {http.MethodDelete, "/api/v1/pricing"},
		{http.MethodGet, "/api/v1/pricing/models"}, {http.MethodPut, "/api/v1/pricing/models"}, {http.MethodDelete, "/api/v1/pricing/models"},
		{http.MethodGet, "/api/v1/pricing/model-options"}, {http.MethodPut, "/api/v1/pricing/:model"},
		{http.MethodGet, "/api/v1/pricing/rules"}, {http.MethodPut, "/api/v1/pricing/rules"},
		{http.MethodPut, "/api/v1/pricing/batch"},
		{http.MethodGet, "/api/v1/pricing/sync/fetch"}, {http.MethodPost, "/api/v1/pricing/sync/apply"}, {http.MethodGet, "/api/v1/pricing/sync/preview"},
		{http.MethodGet, "/api/v1/pricing/recalculations/options"}, {http.MethodPost, "/api/v1/pricing/recalculations"}, {http.MethodGet, "/api/v1/pricing/recalculations/current"},
		{http.MethodGet, "/api/v1/models/used"},
	} {
		if registered[route.method+" "+route.path] {
			t.Errorf("legacy local pricing route %s %s is registered", route.method, route.path)
		}
		response := httptest.NewRecorder()
		router.ServeHTTP(response, newPricingRequest(route.method, route.path, ""))
		if response.Code != http.StatusNotFound {
			t.Errorf("legacy pricing request %s %s returned %d, want 404", route.method, route.path, response.Code)
		}
	}

	noUpstream := keeperapi.NewRouter(nil, nil, nil, nil, keeperapi.AuthConfig{}, nil, "")
	rejectRegistered := make(map[string]bool)
	for _, route := range noUpstream.Routes() {
		rejectRegistered[route.Method+" "+route.Path] = true
	}
	for _, route := range []string{
		"POST /api/v1/pricing/*any", "PUT /api/v1/pricing/*any", "DELETE /api/v1/pricing/*any",
	} {
		if !rejectRegistered[route] {
			t.Errorf("pricing write rejection route %s is missing without upstream", route)
		}
	}
	for _, route := range []string{
		"POST /api/v1/pricing/rules", "POST /api/v1/pricing/rules/enabled", "POST /api/v1/pricing/rules/delete",
	} {
		if rejectRegistered[route] {
			t.Errorf("pricing write-proxy route %s must not register without upstream", route)
		}
	}
}
