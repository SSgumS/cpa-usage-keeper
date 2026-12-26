package api

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"maps"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"cpa-usage-keeper/internal/coworkerupstream"
	"cpa-usage-keeper/internal/cpa/dto/models"
	"cpa-usage-keeper/internal/cpa/dto/response"
	"cpa-usage-keeper/internal/service"
	"github.com/gin-gonic/gin"
)

const coworkerModelsTestAdminKey = "test-coworker-models-admin-key"

type coworkerModelsCatalogStub struct {
	result *response.ModelsResult
	err    error
}

func (s *coworkerModelsCatalogStub) FetchModels(context.Context) (*response.ModelsResult, error) {
	return s.result, s.err
}

// effectivePricingFake answers credit-manager's effective pricing contract for
// each requested pair and records what was requested.
type effectivePricingFake struct {
	mu        sync.Mutex
	statuses  map[string]string
	bases     map[string]string
	failWith  int
	requested []coworkerupstream.EffectivePair
	server    *httptest.Server
}

func newEffectivePricingFake(t *testing.T, statuses map[string]string) *effectivePricingFake {
	t.Helper()
	fake := &effectivePricingFake{statuses: statuses}
	fake.server = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if got := r.Header.Get("Authorization"); got != "Bearer "+coworkerModelsTestAdminKey {
			t.Errorf("credit-manager call must carry the admin key bearer, got %q", got)
		}
		if !strings.HasSuffix(r.URL.Path, "/credit-manager/pricing/effective") {
			t.Errorf("unexpected upstream path %q", r.URL.Path)
			w.WriteHeader(http.StatusNotFound)
			return
		}
		body, err := io.ReadAll(r.Body)
		if err != nil {
			t.Errorf("read upstream body: %v", err)
		}
		var request struct {
			Items   []coworkerupstream.EffectivePair        `json:"items"`
			Resolve []coworkerupstream.EffectiveBackendPair `json:"resolve"`
		}
		if err := json.Unmarshal(body, &request); err != nil {
			t.Errorf("decode upstream body: %v", err)
		}
		fake.mu.Lock()
		fake.requested = append(fake.requested, request.Items...)
		failWith := fake.failWith
		fake.mu.Unlock()
		if failWith != 0 {
			w.WriteHeader(failWith)
			_, _ = w.Write([]byte(`{"error":"secret-upstream-body"}`))
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(fake.resolving(fake.answer(request.Items), request.Resolve))
	}))
	t.Cleanup(fake.server.Close)
	return fake
}

func (f *effectivePricingFake) answer(pairs []coworkerupstream.EffectivePair) map[string]any {
	items := make([]map[string]any, 0, len(pairs))
	for _, pair := range pairs {
		status := "priced"
		if configured, ok := f.statuses[pair.Provider+"/"+pair.Model]; ok {
			status = configured
		}
		item := map[string]any{
			"provider": pair.Provider,
			"model":    pair.Model,
			"status":   status,
			"allowed":  status == "priced" || status == "allowed_zero",
			"rule_id":  "rule-secret-7",
		}
		switch status {
		case "priced":
			item["price"] = fullRates(3000000, 15000000)
		case "allowed_zero":
			item["price"] = fullRates(0, 0)
			item["rule_id"] = nil
		case "disabled", "denied":
			item["rule_id"] = "rule-secret-8"
		}
		items = append(items, item)
	}
	return map[string]any{"revision": "sha256:0123456789abcdef", "items": items}
}

// resolving adds "resolved" when bases is set, as a credit-manager that prices by backend does.
func (f *effectivePricingFake) resolving(answer map[string]any, pairs []coworkerupstream.EffectiveBackendPair) map[string]any {
	if f.bases == nil {
		return answer
	}
	resolved := make([]map[string]any, 0, len(pairs))
	for _, pair := range pairs {
		segment := map[string]any{"status": "unpriced", "basis": "none"}
		if basis := f.bases[pair.Model]; basis != "" {
			segment = map[string]any{"status": "priced", "basis": basis, "priced_model": pair.Model, "price": fullRates(1, 1)}
		}
		resolved = append(resolved, map[string]any{"model": pair.Model, "backend_model": pair.BackendModel, "segments": []any{segment}})
	}
	answer["resolved"] = resolved
	return answer
}

func TestCoworkerModelsShowNoPriceForANameWithoutItsOwnRule(t *testing.T) {
	catalog := &coworkerModelsCatalogStub{result: &response.ModelsResult{Payload: models.ModelsResponse{Object: "list", Data: []models.ModelInfo{
		{ID: "own"}, {ID: "fallback"}, {ID: "alias"},
	}}}}
	fake := newEffectivePricingFake(t, map[string]string{"/alias": "allowed_zero"})
	fake.bases = map[string]string{"own": "requested", "fallback": "default"}
	upstream := coworkerupstream.NewClient(fake.server.URL, coworkerModelsTestAdminKey, 5*time.Second, false)

	wire := decodeCoworkerModels(t, serveCoworkerModels(t, catalog, upstream))

	got := map[string]string{}
	for _, item := range wire.Prices.Items {
		got[item.Model] = item.State
	}
	want := map[string]string{"own": "priced", "fallback": "priced", "alias": "unavailable"}
	if !maps.Equal(got, want) {
		t.Fatalf("states = %v, want %v", got, want)
	}
}

func fullRates(input, output int64) map[string]int64 {
	return map[string]int64{"input": input, "output": output, "reasoning": 0, "cached": 0, "cache_read": 0, "cache_creation": 0}
}

func (f *effectivePricingFake) requestedPairs() []coworkerupstream.EffectivePair {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]coworkerupstream.EffectivePair{}, f.requested...)
}

type coworkerModelsWire struct {
	Object string             `json:"object"`
	Data   []models.ModelInfo `json:"data"`
	Prices struct {
		State string `json:"state"`
		Items []struct {
			Provider string         `json:"provider"`
			Model    string         `json:"model"`
			State    string         `json:"state"`
			Price    map[string]any `json:"price"`
			Tiers    []any          `json:"tiers"`
		} `json:"items"`
	} `json:"prices"`
}

func serveCoworkerModels(t *testing.T, provider service.ModelsFetcher, upstream *coworkerupstream.Client) *httptest.ResponseRecorder {
	t.Helper()
	gin.SetMode(gin.TestMode)
	engine := gin.New()
	registerCoworkerModelsRoutes(engine.Group("/api/v1/coworker/usage"), provider, upstream)
	recorder := httptest.NewRecorder()
	engine.ServeHTTP(recorder, httptest.NewRequest(http.MethodGet, "/api/v1/coworker/usage/models", nil))
	return recorder
}

func decodeCoworkerModels(t *testing.T, recorder *httptest.ResponseRecorder) coworkerModelsWire {
	t.Helper()
	var wire coworkerModelsWire
	if err := json.Unmarshal(recorder.Body.Bytes(), &wire); err != nil {
		t.Fatalf("decode body %s: %v", recorder.Body.String(), err)
	}
	return wire
}

func TestCoworkerModelsCatalogCarriesEffectiveRatesWithoutPolicyMetadata(t *testing.T) {
	catalog := &coworkerModelsCatalogStub{result: &response.ModelsResult{Payload: models.ModelsResponse{Object: "list", Data: []models.ModelInfo{
		{ID: "claude-3-opus", Object: "model", OwnedBy: "anthropic"},
		{ID: "gpt-4o", OwnedBy: "openai"},
		{ID: "custom/free", OwnedBy: "acme"},
		{ID: "off-model", OwnedBy: "acme"},
	}}}}
	fake := newEffectivePricingFake(t, map[string]string{
		"openai/gpt-4o":    "allowed_zero",
		"acme/off-model":   "disabled",
		"acme/custom/free": "priced",
	})
	upstream := coworkerupstream.NewClient(fake.server.URL, coworkerModelsTestAdminKey, 5*time.Second, false)

	recorder := serveCoworkerModels(t, catalog, upstream)

	if recorder.Code != http.StatusOK {
		t.Fatalf("status = %d body=%s", recorder.Code, recorder.Body.String())
	}
	if got := recorder.Header().Get("Cache-Control"); got != "no-store" {
		t.Fatalf("Cache-Control = %q, want no-store", got)
	}
	for _, forbidden := range []string{"rule_id", "rule-secret", "revision", "allowed", "sha256", "acme"} {
		if strings.Contains(recorder.Body.String(), forbidden) {
			t.Fatalf("response leaked %q: %s", forbidden, recorder.Body.String())
		}
	}
	wire := decodeCoworkerModels(t, recorder)
	if wire.Object != "list" || len(wire.Data) != 4 || wire.Data[0].OwnedBy != "anthropic" {
		t.Fatalf("catalog must keep the Admin shape, got %+v", wire)
	}
	if wire.Prices.State != "ok" || len(wire.Prices.Items) != 4 {
		t.Fatalf("prices = %+v, want ok with one item per catalog model", wire.Prices)
	}
	byModel := map[string]int{}
	for index, item := range wire.Prices.Items {
		byModel[item.Model] = index
	}
	claude := wire.Prices.Items[byModel["claude-3-opus"]]
	if claude.Provider != "anthropic" || claude.State != "priced" || claude.Price["input"] != float64(3000000) || claude.Price["output"] != float64(15000000) {
		t.Fatalf("claude item = %+v", claude)
	}
	free := wire.Prices.Items[byModel["gpt-4o"]]
	if free.Provider != "openai" || free.State != "free" {
		t.Fatalf("free item = %+v", free)
	}
	custom := wire.Prices.Items[byModel["custom/free"]]
	if custom.Provider == "acme" || !strings.HasPrefix(custom.Provider, "openai-compatibility/") || custom.State != "priced" {
		t.Fatalf("custom item must carry the owner label and stay priced, got %+v", custom)
	}
	disabled := wire.Prices.Items[byModel["off-model"]]
	if disabled.State != "unavailable" || disabled.Price != nil || disabled.Tiers != nil {
		t.Fatalf("disabled item must carry no price, got %+v", disabled)
	}
}

// Built-in owners are the identifiers CPA's registry and executors emit literally.
// Any other owner can be a configured compatible-provider name, so it must not pass,
// even when it spells a built-in type such as "codex" or "claude".
func TestCoworkerOwnerAllowlistPassesOnlyBuiltInProviderIdentifiers(t *testing.T) {
	builtIn := []string{"anthropic", "antigravity", "cognition", "copilot", "deepseek", "devin", "google", "meta", "moonshot", "nvidia", "openai", "xai", "zhipu"}
	configurable := []string{"claude", "codex", "gemini", "vertex", "custom", "acme"}
	catalog := make([]models.ModelInfo, 0, len(builtIn)+len(configurable))
	for _, owner := range append(append([]string{}, builtIn...), configurable...) {
		catalog = append(catalog, models.ModelInfo{ID: "m-" + owner, OwnedBy: owner})
	}
	labels := coworkerOwnerLabels(catalog)
	for _, owner := range builtIn {
		if got := coworkerOwnedByLabel(owner, labels); got != owner {
			t.Fatalf("built-in owner %q must pass through, got %q", owner, got)
		}
	}
	for _, owner := range configurable {
		if got := coworkerOwnedByLabel(owner, labels); !strings.HasPrefix(got, connectedOpenAICompatibilityType+"/") {
			t.Fatalf("configurable owner %q must be labelled, got %q", owner, got)
		}
	}
}

func TestCoworkerModelsRequestsOwnedByProviderWithoutFamilyInference(t *testing.T) {
	catalog := &coworkerModelsCatalogStub{result: &response.ModelsResult{Payload: models.ModelsResponse{Object: "list", Data: []models.ModelInfo{
		{ID: "claude-3-haiku", OwnedBy: "anthropic"},
		{ID: "vendor/gpt-4.1"},
		{ID: "my-model", OwnedBy: " OpenAI "},
		{ID: "blank-owner", OwnedBy: "  "},
		{ID: "claude-3-haiku", OwnedBy: "anthropic"},
	}}}}
	fake := newEffectivePricingFake(t, nil)
	upstream := coworkerupstream.NewClient(fake.server.URL, coworkerModelsTestAdminKey, 5*time.Second, false)

	recorder := serveCoworkerModels(t, catalog, upstream)

	if recorder.Code != http.StatusOK {
		t.Fatalf("status = %d body=%s", recorder.Code, recorder.Body.String())
	}
	requested := map[string]string{}
	for _, pair := range fake.requestedPairs() {
		requested[pair.Model] = pair.Provider
	}
	want := map[string]string{
		"claude-3-haiku": "anthropic",
		"vendor/gpt-4.1": "",
		"my-model":       "OpenAI",
		"blank-owner":    "",
	}
	if len(requested) != len(want) {
		t.Fatalf("requested pairs = %v, want %v", requested, want)
	}
	for model, provider := range want {
		if got, ok := requested[model]; !ok || got != provider {
			t.Fatalf("provider for %q = %q (present=%v), want %q", model, got, ok, provider)
		}
	}
	wire := decodeCoworkerModels(t, recorder)
	if len(wire.Prices.Items) != 4 {
		t.Fatalf("every distinct catalog pair needs one price item, got %d", len(wire.Prices.Items))
	}
}

func TestCoworkerModelsCatalogSurvivesPriceFailure(t *testing.T) {
	catalog := &coworkerModelsCatalogStub{result: &response.ModelsResult{Payload: models.ModelsResponse{Object: "list", Data: []models.ModelInfo{{ID: "gpt-4o", OwnedBy: "openai"}}}}}
	fake := newEffectivePricingFake(t, nil)
	fake.failWith = http.StatusInternalServerError
	upstream := coworkerupstream.NewClient(fake.server.URL, coworkerModelsTestAdminKey, 5*time.Second, false)

	recorder := serveCoworkerModels(t, catalog, upstream)

	if recorder.Code != http.StatusOK {
		t.Fatalf("price failure must not hide the catalog, status = %d", recorder.Code)
	}
	if strings.Contains(recorder.Body.String(), "secret-upstream-body") {
		t.Fatal("upstream pricing body leaked")
	}
	wire := decodeCoworkerModels(t, recorder)
	if len(wire.Data) != 1 || wire.Prices.State != "unavailable" || len(wire.Prices.Items) != 0 {
		t.Fatalf("wire = %+v, want catalog with unavailable prices and no items", wire)
	}
}

func TestCoworkerModelsWithoutUpstreamReturnsCatalogAndUnavailablePrices(t *testing.T) {
	catalog := &coworkerModelsCatalogStub{result: &response.ModelsResult{Payload: models.ModelsResponse{Object: "list", Data: []models.ModelInfo{{ID: "gpt-4o", OwnedBy: "openai"}}}}}

	recorder := serveCoworkerModels(t, catalog, nil)

	if recorder.Code != http.StatusOK {
		t.Fatalf("status = %d body=%s", recorder.Code, recorder.Body.String())
	}
	wire := decodeCoworkerModels(t, recorder)
	if len(wire.Data) != 1 || wire.Prices.State != "unavailable" {
		t.Fatalf("wire = %+v", wire)
	}
}

func TestCoworkerModelsCatalogFailureHidesUpstreamDetail(t *testing.T) {
	for _, tc := range []struct {
		name     string
		provider service.ModelsFetcher
		status   int
	}{
		{"upstream failure", &coworkerModelsCatalogStub{err: errors.New("secret catalog detail")}, http.StatusBadGateway},
		{"nil result", &coworkerModelsCatalogStub{}, http.StatusBadGateway},
		{"nil provider", nil, http.StatusServiceUnavailable},
	} {
		t.Run(tc.name, func(t *testing.T) {
			fake := newEffectivePricingFake(t, nil)
			upstream := coworkerupstream.NewClient(fake.server.URL, coworkerModelsTestAdminKey, 5*time.Second, false)

			recorder := serveCoworkerModels(t, tc.provider, upstream)

			if recorder.Code != tc.status || !strings.Contains(recorder.Body.String(), "models_unavailable") {
				t.Fatalf("status=%d body=%s", recorder.Code, recorder.Body.String())
			}
			if strings.Contains(recorder.Body.String(), "secret") {
				t.Fatal("leaked upstream catalog detail")
			}
			if len(fake.requestedPairs()) != 0 {
				t.Fatal("pricing must not be requested without a catalog")
			}
		})
	}
}

func TestNestedStaticAssetPathMapsOnlyNestedAssetSegments(t *testing.T) {
	for _, tc := range []struct {
		path   string
		want   string
		nested bool
	}{
		{"/coworker/assets/index-abc.js", "assets/index-abc.js", true},
		{"/coworker/usage/models/assets/index-abc.js", "assets/index-abc.js", true},
		{"/assets/index-abc.js", "", false},
		{"/coworker/models", "", false},
		{`/coworker/assets\index.js`, "", false},
	} {
		got, nested := nestedStaticAssetPath(tc.path)
		if nested != tc.nested || got != tc.want {
			t.Fatalf("nestedStaticAssetPath(%q) = (%q, %v), want (%q, %v)", tc.path, got, nested, tc.want, tc.nested)
		}
	}
}
