package test

import (
	"context"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	keeperapi "cpa-usage-keeper/internal/api"
	"cpa-usage-keeper/internal/coworkerupstream"
	"cpa-usage-keeper/internal/pricing"
	servicedto "cpa-usage-keeper/internal/service/dto"
)

type pricingStub struct {
	usedModels    []string
	err           error
	recalcOptions servicedto.RecalculationOptions
	recalcStart   *servicedto.StartRecalculationRequest
	recalcReply   servicedto.StartRecalculationResponse
	recalcCurrent *servicedto.RecalculationTask
	recalcErr     error
}

func (s *pricingStub) ListPricingModels(context.Context) (servicedto.PricingModelsResponse, error) {
	return servicedto.PricingModelsResponse{}, s.err
}

func (s *pricingStub) SavePricingModel(context.Context, pricing.ModelPricingConfig) (servicedto.SavePricingModelResponse, error) {
	return servicedto.SavePricingModelResponse{}, s.err
}

func (s *pricingStub) DeletePricingModel(context.Context, string) (servicedto.DeletePricingModelResponse, error) {
	return servicedto.DeletePricingModelResponse{}, s.err
}

func (s *pricingStub) FetchPricingSync(context.Context, string) (servicedto.PricingSyncFetchResponse, error) {
	return servicedto.PricingSyncFetchResponse{}, s.err
}

func (s *pricingStub) ApplyPricingSync(context.Context, servicedto.PricingSyncApplyRequest) (servicedto.PricingSyncApplyResponse, error) {
	return servicedto.PricingSyncApplyResponse{}, s.err
}

func (s *pricingStub) GetPricingRecalculationOptions(context.Context) (servicedto.RecalculationOptions, error) {
	return s.recalcOptions, s.recalcErr
}

func (s *pricingStub) StartPricingRecalculation(_ context.Context, input servicedto.StartRecalculationRequest) (servicedto.StartRecalculationResponse, error) {
	s.recalcStart = &input
	return s.recalcReply, s.recalcErr
}

func (s *pricingStub) CurrentPricingRecalculation(context.Context) (*servicedto.RecalculationTask, error) {
	return s.recalcCurrent, s.recalcErr
}

func (s *pricingStub) WaitPricingRecalculation() {}

func (s *pricingStub) ListUsedModels(context.Context) ([]string, error) {
	return s.usedModels, s.err
}

func TestPricingRouterRegistersOnlyCompleteContract(t *testing.T) {
	// coworker 形态：写操作代理到 credit-manager，本地定价权威路由一律不注册。
	upstream := coworkerupstream.NewClient("http://127.0.0.1:0", "test-key", 5*time.Second, false).WithPseudonymizer(testCoworkerPseudonyms())
	router := keeperapi.NewRouter(nil, nil, nil, nil, keeperapi.AuthConfig{}, nil, "",
		keeperapi.OptionalProviders{Coworker: &keeperapi.CoworkerProviders{Upstream: upstream, Pseudonyms: testCoworkerPseudonyms(), AccountNames: testCoworkerAccountNames(t, openAPITestDatabase(t))}})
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
			t.Errorf("legacy local pricing route %s %s is registered in coworker mode", route.method, route.path)
		}
		response := httptest.NewRecorder()
		router.ServeHTTP(response, newPricingRequest(route.method, route.path, ""))
		if response.Code != http.StatusNotFound {
			t.Errorf("legacy pricing request %s %s returned %d, want 404", route.method, route.path, response.Code)
		}
	}

	// incumbent 形态：本地定价权威路由必须完整注册——coworker 功能不得删除
	// incumbent 的管理面板能力（这正是此前回归的形态）。
	incumbent := keeperapi.NewRouter(nil, nil, nil, nil, keeperapi.AuthConfig{}, nil, "")
	incumbentRegistered := make(map[string]bool)
	for _, route := range incumbent.Routes() {
		incumbentRegistered[route.Method+" "+route.Path] = true
	}
	for _, route := range []struct{ method, path string }{
		{http.MethodGet, "/api/v1/pricing/models"},
		{http.MethodPut, "/api/v1/pricing/models"},
		{http.MethodDelete, "/api/v1/pricing/models"},
		{http.MethodGet, "/api/v1/pricing/sync/fetch"},
		{http.MethodPost, "/api/v1/pricing/sync/apply"},
		{http.MethodPost, "/api/v1/pricing/recalculations"},
		{http.MethodGet, "/api/v1/pricing/recalculations/options"},
		{http.MethodGet, "/api/v1/pricing/recalculations/current"},
	} {
		if !incumbentRegistered[route.method+" "+route.path] {
			t.Errorf("incumbent pricing route %s %s is missing", route.method, route.path)
		}
	}
	for _, route := range []string{
		"POST /api/v1/pricing/rules", "POST /api/v1/pricing/rules/enabled", "POST /api/v1/pricing/rules/delete",
	} {
		if incumbentRegistered[route] {
			t.Errorf("coworker write-proxy route %s must not register for incumbent", route)
		}
	}
}
