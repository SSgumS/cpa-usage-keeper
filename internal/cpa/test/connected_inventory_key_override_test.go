package cpa_test

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"reflect"
	"strings"
	"testing"
	"time"

	"cpa-usage-keeper/internal/cpa"
)

func TestConnectedInventoryReadsKeyOverridesWithoutKeyValues(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/v8/management/config/api-keys":
			_, _ = w.Write([]byte(`{"claude":[{"name":"g","priority":1,"excluded-models":["x*"],"models":[{"name":"a","alias":"low"}],
				"keys":[{"api-key":"sk-must-not-decode","auth_index":"inherits"},
				{"api-key":"sk-must-not-decode","auth_index":"own","priority":0,"excluded-models":[],"models":[{"name":" b ","alias":"med"}]},
				{"auth_index":"empty","models":[]}]}]}`))
		case "/v8/management/credentials":
			_, _ = w.Write([]byte(`{"files":[],"page":1,"page_size":100,"total":0,"has_more":false}`))
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	t.Cleanup(server.Close)

	inventory, err := cpa.NewClient(server.URL, "management", 5*time.Second, false).FetchConnectedInventory(context.Background())
	if err != nil {
		t.Fatalf("fetch: %v", err)
	}
	group := inventory.ProviderGroups[0]
	zero := 0
	want := []cpa.InventoryProviderKey{
		{AuthIndex: "inherits"},
		{AuthIndex: "own", Priority: &zero, ExcludedModels: []string{}, Models: []cpa.InventoryModelAlias{{Name: "b", Alias: "med"}}},
		{AuthIndex: "empty", Models: []cpa.InventoryModelAlias{}},
	}
	if !reflect.DeepEqual(group.Keys, want) || !reflect.DeepEqual(group.ExcludedModels, []string{"x*"}) {
		t.Fatalf("group = %+v", group)
	}
	encoded, err := json.Marshal(inventory)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(encoded), "must-not-decode") {
		t.Fatalf("key value decoded: %s", encoded)
	}
}
