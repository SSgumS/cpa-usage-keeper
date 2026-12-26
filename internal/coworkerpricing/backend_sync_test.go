package coworkerpricing

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"cpa-usage-keeper/internal/coworkerupstream"
)

// pairPricingServer answers like credit-manager; answer edits each resolved segment list.
func pairPricingServer(t *testing.T, segments string) *httptest.Server {
	t.Helper()
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body struct {
			Items   []coworkerupstream.EffectivePair        `json:"items"`
			Resolve []coworkerupstream.EffectiveBackendPair `json:"resolve"`
		}
		_ = json.NewDecoder(r.Body).Decode(&body)
		items := []string{}
		for _, pair := range body.Items {
			name, _ := json.Marshal(pair.Model)
			items = append(items, `{"provider":"","model":`+string(name)+`,"status":"allowed_zero","allowed":true,"rule_id":"r","price":{"input":0,"output":0,`+zeroRates+`}}`)
		}
		answer := `{"revision":"sha256:pairs","items":[` + strings.Join(items, ",") + `]`
		if segments != "" {
			resolved := []string{}
			for _, pair := range body.Resolve {
				encoded, _ := json.Marshal(pair)
				resolved = append(resolved, strings.TrimSuffix(string(encoded), "}")+`,"segments":`+segments+`}`)
			}
			answer += `,"resolved":[` + strings.Join(resolved, ",") + `]`
		}
		_, _ = io.WriteString(w, answer+"}")
	}))
	t.Cleanup(server.Close)
	return server
}

func refreshPairs(t *testing.T, segments string, pairs ...coworkerupstream.EffectiveBackendPair) (*SyncRunner, *SnapshotStore, error) {
	t.Helper()
	store := NewSnapshotStore(openSnapshotDatabase(t))
	runner := NewSyncRunner(coworkerupstream.NewClient(pairPricingServer(t, segments).URL, "key", 5*time.Second, false), store, time.Minute)
	runner.SetMainPairs(func(context.Context) ([]coworkerupstream.EffectiveBackendPair, error) { return pairs, nil })
	return runner, store, runner.RefreshNow(context.Background())
}

func storedItems(t *testing.T, store *SnapshotStore) []coworkerupstream.EffectiveItem {
	t.Helper()
	snapshot, found, err := store.Current()
	if err != nil || !found {
		t.Fatalf("snapshot: found=%v err=%v", found, err)
	}
	var items []coworkerupstream.EffectiveItem
	if err := json.Unmarshal(snapshot.ItemsJSON, &items); err != nil {
		t.Fatal(err)
	}
	return items
}

var twoBackends = []coworkerupstream.EffectiveBackendPair{{Model: "xhigh", BackendModel: "a"}, {Model: "xhigh", BackendModel: "b"}}

func TestSyncStoresNameItemsBeforePairItems(t *testing.T) {
	runner, store, err := refreshPairs(t, `[{"status":"unpriced","basis":"none","rule_id":null}]`, twoBackends...)
	if err != nil {
		t.Fatal(err)
	}
	items := storedItems(t, store)
	// The previous release takes the first item of a name, which must be a name item.
	if len(items) != 3 || items[0].Status != "allowed_zero" || isPairItem(items[0]) || items[1].BackendModel != "a" || items[2].BackendModel != "b" {
		t.Fatalf("items = %+v", items)
	}
	// The next round asks for the stored pairs even when Main has none.
	runner.SetMainPairs(nil)
	if err := runner.RefreshNow(context.Background()); err != nil {
		t.Fatal(err)
	}
	if again := storedItems(t, store); len(again) != 3 {
		t.Fatalf("items after a second round = %+v", again)
	}
	runner.SetMainPairs(func(context.Context) ([]coworkerupstream.EffectiveBackendPair, error) {
		return []coworkerupstream.EffectiveBackendPair{{Model: "xhigh", BackendModel: "c"}}, nil
	})
	if runner.SnapshotCoversLocalNames(context.Background()) {
		t.Fatal("a known name with a new backend is not covered")
	}
}

func TestSyncWithoutResolvedKeepsNameItems(t *testing.T) {
	runner, store, err := refreshPairs(t, "", twoBackends...)
	if err != nil {
		t.Fatal(err)
	}
	items := storedItems(t, store)
	if len(items) != 1 || resolvesPairs(items) {
		t.Fatalf("items = %+v", items)
	}
	// A snapshot without pairs never counts as covering, so a start always asks again.
	if runner.SnapshotCoversLocalNames(context.Background()) {
		t.Fatal("a snapshot without pair items must not cover")
	}
}

func TestSyncRejectsAMalformedResolvedAnswer(t *testing.T) {
	const price = `"price":{"input":1,"output":1,` + zeroRates + `}`
	for name, segments := range map[string]string{
		"no segment":         `[]`,
		"closed last":        `[{"status":"unpriced","basis":"none","until_unix_ms":5}]`,
		"open middle":        `[{"status":"unpriced","basis":"none"},{"status":"unpriced","basis":"none"}]`,
		"falling times":      `[{"status":"unpriced","basis":"none","until_unix_ms":5},{"status":"unpriced","basis":"none","until_unix_ms":5},{"status":"unpriced","basis":"none"}]`,
		"unknown status":     `[{"status":"free","basis":"none"}]`,
		"priced no price":    `[{"status":"priced","basis":"backend","priced_model":"a"}]`,
		"priced no model":    `[{"status":"priced","basis":"backend",` + price + `}]`,
		"priced no basis":    `[{"status":"priced","basis":"none","priced_model":"a",` + price + `}]`,
		"unpriced priced":    `[{"status":"unpriced","basis":"none",` + price + `}]`,
		"implicit free":      `[{"status":"priced","basis":"backend","priced_model":"a","price":{"input":1}}]`,
		"implicit free tier": `[{"status":"priced","basis":"backend","priced_model":"a",` + price + `,"tiers":[{"kind":"context","threshold":1,"price":{"input":1}}]}]`,
	} {
		if _, store, err := refreshPairs(t, segments, twoBackends...); err == nil {
			t.Errorf("%s: accepted", name)
		} else if _, found, _ := store.Current(); found {
			t.Errorf("%s: stored", name)
		}
	}
}

func TestSyncDropsACachedNameWithoutAPair(t *testing.T) {
	store := NewSnapshotStore(openSnapshotDatabase(t))
	legacy := `[{"provider":"","model":"legacy","status":"allowed_zero","allowed":true,"price":{"input":0,"output":0,` + zeroRates + `}}]`
	if err := store.Replace("sha256:old", []byte(legacy), time.Now()); err != nil {
		t.Fatal(err)
	}
	server := pairPricingServer(t, `[{"status":"unpriced","basis":"none"}]`)
	runner := NewSyncRunner(coworkerupstream.NewClient(server.URL, "key", 5*time.Second, false), store, time.Minute)
	if err := runner.RefreshNow(context.Background()); err != nil {
		t.Fatal(err)
	}
	if items := storedItems(t, store); len(items) != 0 {
		t.Fatalf("items = %+v, want no name left to look up", items)
	}
}
