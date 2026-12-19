package cpa_test

import (
	"context"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"cpa-usage-keeper/internal/cpa"
)

// fakeInventoryCPA serves the CPA management routes; a missing key in routes
// answers 404, matching a CPA install without that section.
func fakeInventoryCPA(t *testing.T, routes map[string]func(w http.ResponseWriter)) *httptest.Server {
	t.Helper()
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		handler, ok := routes[r.URL.Path]
		if !ok {
			http.NotFound(w, r)
			return
		}
		handler(w)
	}))
	t.Cleanup(server.Close)
	return server
}

func writeJSON(body string) func(w http.ResponseWriter) {
	return func(w http.ResponseWriter) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(body))
	}
}

func writeStatus(status int) func(w http.ResponseWriter) {
	return func(w http.ResponseWriter) { w.WriteHeader(status) }
}

const emptyCredentialsPage = `{"files":[],"observed_at":"2026-12-19T00:00:00Z","page":1,"page_size":100,"total":0,"has_more":false}`

func TestConnectedInventoryTreatsAbsentRoutesAsEmptySections(t *testing.T) {
	server := fakeInventoryCPA(t, map[string]func(http.ResponseWriter){
		"/v8/management/credentials": writeJSON(emptyCredentialsPage),
	})
	client := cpa.NewClient(server.URL, "management-key", 5*time.Second, false)

	inventory, err := client.FetchConnectedInventory(context.Background())

	if err != nil {
		t.Fatalf("FetchConnectedInventory() error = %v, want an absent-section install to succeed", err)
	}
	if len(inventory.ProviderGroups) != 0 || len(inventory.OAuthAliases) != 0 || inventory.CPAStrategy != "" {
		t.Fatalf("inventory = %+v, want empty sections for absent routes", inventory)
	}
}

func TestConnectedInventoryUpstreamRejectionFailsRound(t *testing.T) {
	server := fakeInventoryCPA(t, map[string]func(http.ResponseWriter){
		"/v8/management/config/api-keys":          writeStatus(http.StatusInternalServerError),
		"/v8/management/credentials":              writeJSON(emptyCredentialsPage),
		"/v8/management/config/oauth/model-alias": writeJSON(`{}`),
	})
	client := cpa.NewClient(server.URL, "management-key", 5*time.Second, false)

	_, err := client.FetchConnectedInventory(context.Background())

	if err == nil || !strings.Contains(err.Error(), "upstream status 500") {
		t.Fatalf("error = %v, want upstream status failure", err)
	}
	if strings.Contains(err.Error(), server.URL) {
		t.Fatalf("error %q leaks the upstream URL", err.Error())
	}
}

func TestConnectedInventoryMalformedBodyIsDistinctFromRejection(t *testing.T) {
	server := fakeInventoryCPA(t, map[string]func(http.ResponseWriter){
		"/v8/management/config/api-keys":          writeJSON(`not-json`),
		"/v8/management/credentials":              writeJSON(emptyCredentialsPage),
		"/v8/management/config/oauth/model-alias": writeJSON(`{}`),
	})
	client := cpa.NewClient(server.URL, "management-key", 5*time.Second, false)

	_, err := client.FetchConnectedInventory(context.Background())

	if err == nil || !strings.Contains(err.Error(), "malformed response") {
		t.Fatalf("error = %v, want malformed-response failure", err)
	}
}

func TestConnectedInventoryRetainsAuthWhenModelsFail(t *testing.T) {
	server := fakeInventoryCPA(t, map[string]func(http.ResponseWriter){
		"/v8/management/credentials":        writeJSON(`{"files":[{"id":"one","provider":"claude","disabled":true}],"page":1,"page_size":100,"total":1,"has_more":false}`),
		"/v8/management/credentials/models": writeStatus(http.StatusInternalServerError),
	})
	client := cpa.NewClient(server.URL, "management-key", 5*time.Second, false)
	inventory, err := client.FetchConnectedInventory(context.Background())
	if err != nil || len(inventory.Auths) != 1 || !inventory.Auths[0].Disabled || !inventory.ModelsIncomplete || len(inventory.Auths[0].Models) != 0 {
		t.Fatalf("inventory = %+v, error = %v", inventory, err)
	}
}
