package test

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	keeperapi "cpa-usage-keeper/internal/api"
	"cpa-usage-keeper/internal/coworkerupstream"
	"cpa-usage-keeper/internal/cpa/dto/models"
	"cpa-usage-keeper/internal/cpa/dto/response"
	"github.com/sirupsen/logrus"
	logtest "github.com/sirupsen/logrus/hooks/test"
)

func TestAvailableModelsRouteLogsFetchErrorBeforeFailingClosed(t *testing.T) {
	hook := logtest.NewGlobal()
	defer hook.Reset()
	fetchErr := errors.New("CPA model catalog status 503")
	router := keeperapi.NewRouter(nil, nil, nil, nil, keeperapi.AuthConfig{}, nil, "/keeper", keeperapi.OptionalProviders{Models: &availableModelsStub{err: fetchErr}})
	req := httptest.NewRequest(http.MethodGet, "/keeper/api/v1/models", nil)
	req.Header.Set(requestIntentHeaderName, requestIntentHeaderValueFetch)
	out := httptest.NewRecorder()
	router.ServeHTTP(out, req)
	if out.Code != http.StatusBadGateway {
		t.Fatalf("status = %d, want %d", out.Code, http.StatusBadGateway)
	}
	for _, entry := range hook.AllEntries() {
		if entry.Level == logrus.WarnLevel && entry.Data["error"] == fetchErr {
			return
		}
	}
	t.Fatalf("models fetch error was not logged; entries=%d", len(hook.AllEntries()))
}

type availableModelsStub struct {
	result *response.ModelsResult
	err    error
	calls  int
}

func (s *availableModelsStub) FetchModels(context.Context) (*response.ModelsResult, error) {
	s.calls++
	return s.result, s.err
}

func TestAvailableModelsRoute(t *testing.T) {
	for _, tc := range []struct {
		name     string
		provider *availableModelsStub
		auth     bool
		status   int
		want     string
	}{
		{"catalog", &availableModelsStub{result: &response.ModelsResult{Body: []byte("private upstream payload"), Payload: models.ModelsResponse{Object: "list", Data: []models.ModelInfo{{ID: "custom/model", OwnedBy: "anthropic"}}}}}, false, 200, `"owned_by":"anthropic"`},
		{"empty", &availableModelsStub{result: &response.ModelsResult{}}, false, 200, `"data":[]`},
		{"upstream failure", &availableModelsStub{err: errors.New("secret upstream detail")}, false, 502, "models_unavailable"},
		{"nil result", &availableModelsStub{}, false, 502, "models_unavailable"},
		{"unauthenticated", &availableModelsStub{}, true, 401, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			router := keeperapi.NewRouter(nil, nil, nil, nil, keeperapi.AuthConfig{Enabled: tc.auth}, nil, "/keeper", keeperapi.OptionalProviders{Models: tc.provider})
			req := httptest.NewRequest(http.MethodGet, "/keeper/api/v1/models", nil)
			req.Header.Set(requestIntentHeaderName, requestIntentHeaderValueFetch)
			out := httptest.NewRecorder()
			router.ServeHTTP(out, req)
			if out.Code != tc.status || !strings.Contains(out.Body.String(), tc.want) {
				t.Fatalf("status=%d body=%s", out.Code, out.Body.String())
			}
			if strings.Contains(out.Body.String(), "secret") || strings.Contains(out.Body.String(), "private") {
				t.Fatal("leaked upstream details")
			}
			if tc.auth && tc.provider.calls != 0 {
				t.Fatal("unauthenticated request reached CPA")
			}
			if !tc.auth && out.Header().Get("Cache-Control") != "no-store" {
				t.Fatal("catalog must not be cached")
			}
		})
	}
}

func TestAdminModelsOnCoworkerInstallEqualsCoworkerModels(t *testing.T) {
	harness := newCoworkerHarness(t, newCoworkerUpstreamStub(), time.Minute)
	admin := coworkerGet(t, harness.router, "/api/v1/models", adminLoginCookieFor(t, harness.router))
	coworker := coworkerGet(t, harness.router, "/api/v1/coworker/usage/models", coworkerLoginCookieFor(t, harness.router, coworkerTestUserKey))
	if admin.Code != http.StatusOK || coworker.Code != http.StatusOK {
		t.Fatalf("admin=%d coworker=%d", admin.Code, coworker.Code)
	}
	// The configured provider name is the only difference: coworkers get a label for it.
	if strings.ReplaceAll(admin.Body.String(), coworkerTestCompatOwner, "openai-compatibility/1") != coworker.Body.String() {
		t.Fatalf("admin and coworker answers differ:\nadmin=%s\ncoworker=%s", admin.Body.String(), coworker.Body.String())
	}
	prices, ok := decodeBody(t, admin)["prices"].(map[string]any)
	if !ok || prices["state"] != "ok" {
		t.Fatalf("prices = %v, want state ok", prices)
	}
	items, _ := prices["items"].([]any)
	if len(items) == 0 || items[0].(map[string]any)["state"] != "priced" {
		t.Fatalf("price items = %v, want priced items", items)
	}
	if admin.Header().Get("Cache-Control") != "no-store" {
		t.Fatal("catalog must not be cached")
	}
}

func TestAdminModelsOnCoworkerInstallListsModelsWhenCreditManagerIsDown(t *testing.T) {
	down := httptest.NewServer(http.NotFoundHandler())
	down.Close()
	upstream := coworkerupstream.NewClient(down.URL, coworkerTestAdminKey, time.Second, false)
	catalog := &availableModelsStub{result: &response.ModelsResult{Payload: models.ModelsResponse{Object: "list", Data: []models.ModelInfo{{ID: "claude-test", OwnedBy: "anthropic"}}}}}
	router := keeperapi.NewRouter(nil, nil, nil, nil, keeperapi.AuthConfig{}, nil, "", keeperapi.OptionalProviders{
		Models:   catalog,
		Coworker: &keeperapi.CoworkerProviders{Upstream: upstream, Pseudonyms: testCoworkerPseudonyms(), AccountNames: testCoworkerAccountNames(t, openAPITestDatabase(t))},
	})
	out := coworkerGet(t, router, "/api/v1/models", nil)
	want := `{"object":"list","data":[{"id":"claude-test","owned_by":"anthropic"}],"prices":{"state":"unavailable","items":[]}}`
	if out.Code != http.StatusOK || out.Body.String() != want {
		t.Fatalf("status=%d body=%s, want %s", out.Code, out.Body.String(), want)
	}
}

func TestAdminModelsOnMainCarriesNoPrices(t *testing.T) {
	catalog := &availableModelsStub{result: &response.ModelsResult{Payload: models.ModelsResponse{Object: "list", Data: []models.ModelInfo{{ID: "custom/model", OwnedBy: "acme"}}}}}
	router := keeperapi.NewRouter(nil, nil, nil, nil, keeperapi.AuthConfig{}, nil, "", keeperapi.OptionalProviders{Models: catalog})
	out := coworkerGet(t, router, "/api/v1/models", nil)
	want := `{"object":"list","data":[{"id":"custom/model","owned_by":"acme"}]}`
	if out.Code != http.StatusOK || out.Body.String() != want {
		t.Fatalf("status=%d body=%s, want %s", out.Code, out.Body.String(), want)
	}
}
