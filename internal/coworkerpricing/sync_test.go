package coworkerpricing

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"cpa-usage-keeper/internal/coworkerupstream"
	"cpa-usage-keeper/internal/entities"
	"gorm.io/driver/sqlite"
	"gorm.io/gorm"
)

// echoPricingServer answers every requested pair with a priced item; the
// revision and item mutation hooks let a test inject drift or coverage gaps.
func echoPricingServer(t *testing.T, revisionFor func(request int64) string, mutate func(items []coworkerupstream.EffectivePair) []coworkerupstream.EffectivePair) (*httptest.Server, *atomic.Int64) {
	t.Helper()
	var requests atomic.Int64
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		request := requests.Add(1)
		var body struct {
			Items []coworkerupstream.EffectivePair `json:"items"`
		}
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
			t.Errorf("decode pricing request: %v", err)
		}
		items := body.Items
		if mutate != nil {
			items = mutate(items)
		}
		parts := make([]string, 0, len(items))
		for _, pair := range items {
			parts = append(parts, fmt.Sprintf(`{"provider":%q,"model":%q,"status":"priced","allowed":true,"rule_id":"r","price":{"input":1,"output":1,"reasoning":0,"cached":0,"cache_read":0,"cache_creation":0}}`, pair.Provider, pair.Model))
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{"revision":`+fmt.Sprintf("%q", revisionFor(request))+`,"items":[`+strings.Join(parts, ",")+`]}`)
	}))
	t.Cleanup(server.Close)
	return server, &requests
}

func mainPairsOf(count int) func(context.Context) ([]coworkerupstream.EffectiveBackendPair, error) {
	pairs := make([]coworkerupstream.EffectiveBackendPair, count)
	for i := range pairs {
		pairs[i] = coworkerupstream.EffectiveBackendPair{Model: fmt.Sprintf("m-%04d", i)}
	}
	return func(context.Context) ([]coworkerupstream.EffectiveBackendPair, error) { return pairs, nil }
}

// A refresh that runs before Main is open and before backfill has written local
// pairs must still request the snapshot's existing pairs, so the snapshot is
// replaced with a complete round rather than an empty or partial one.
func TestSyncRefreshKeepsCachedPairsWhenLocalPairsIncomplete(t *testing.T) {
	cases := []struct {
		name       string
		localModel string
	}{
		{name: "no local pairs"},
		{name: "partial local pairs", localModel: "claude-local"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			db := openSettlementDB(t)
			now := time.Date(2026, 12, 16, 12, 0, 0, 0, time.UTC)
			store := NewSnapshotStore(db)
			cachedItems := []byte(`[{"provider":"anthropic","model":"claude-cached","status":"priced","allowed":true,"rule_id":"r","price":{"input":1,"output":1,"reasoning":0,"cached":0,"cache_read":0,"cache_creation":0}}]`)
			if err := store.Replace("sha256:"+strings.Repeat("a", 64), cachedItems, now); err != nil {
				t.Fatalf("seed snapshot: %v", err)
			}
			if tc.localModel != "" {
				seedSettlementEvent(t, db, "anthropic", tc.localModel, CostStatusFinal, 100, now)
			}
			wantRevision := "sha256:" + strings.Repeat("b", 64)
			server, _ := echoPricingServer(t, func(int64) string { return wantRevision }, nil)
			runner := NewSyncRunner(coworkerupstream.NewClient(server.URL, "test-admin-key", 5*time.Second, false), store, time.Minute)
			runner.SetMainPairs(func(context.Context) ([]coworkerupstream.EffectiveBackendPair, error) {
				return nil, context.DeadlineExceeded
			})

			if err := runner.RefreshNow(context.Background()); err != nil {
				t.Fatalf("refresh must succeed with cached pairs: %v", err)
			}
			snapshot, found, err := store.Current()
			if err != nil || !found {
				t.Fatalf("snapshot missing: found=%v err=%v", found, err)
			}
			if snapshot.Revision != wantRevision {
				t.Fatalf("revision = %q, want refreshed %q", snapshot.Revision, wantRevision)
			}
			var items []coworkerupstream.EffectiveItem
			if err := json.Unmarshal(snapshot.ItemsJSON, &items); err != nil {
				t.Fatalf("decode snapshot items: %v", err)
			}
			models := make(map[string]bool, len(items))
			for _, item := range items {
				models[item.Model] = true
			}
			if !models["claude-cached"] || (tc.localModel != "" && !models[tc.localModel]) {
				t.Fatalf("snapshot models = %v, want cached pair retained alongside local pairs", models)
			}
		})
	}
}

// A malformed cached snapshot must not block refresh: the round rebuilds from
// local pairs and replaces the snapshot with the complete validated round.
func TestSyncRefreshRecoversFromMalformedCachedPairs(t *testing.T) {
	db := openSettlementDB(t)
	now := time.Date(2026, 12, 16, 12, 0, 0, 0, time.UTC)
	store := NewSnapshotStore(db)
	if err := store.Replace("sha256:"+strings.Repeat("a", 64), []byte(`{"not":"pairs"`), now); err != nil {
		t.Fatalf("seed malformed snapshot: %v", err)
	}
	seedSettlementEvent(t, db, "anthropic", "claude-local", CostStatusFinal, 100, now)
	wantRevision := "sha256:" + strings.Repeat("b", 64)
	server, _ := echoPricingServer(t, func(int64) string { return wantRevision }, nil)
	runner := NewSyncRunner(coworkerupstream.NewClient(server.URL, "test-admin-key", 5*time.Second, false), store, time.Minute)

	if err := runner.RefreshNow(context.Background()); err != nil {
		t.Fatalf("refresh must recover from malformed cache: %v", err)
	}
	snapshot, found, err := store.Current()
	if err != nil || !found || snapshot.Revision != wantRevision {
		t.Fatalf("snapshot = revision %q found=%v err=%v, want replaced by %q", snapshot.Revision, found, err, wantRevision)
	}
	var items []coworkerupstream.EffectiveItem
	if err := json.Unmarshal(snapshot.ItemsJSON, &items); err != nil || len(items) != 1 || items[0].Model != "claude-local" {
		t.Fatalf("snapshot items = %+v err=%v, want the local pair only", items, err)
	}
}

// A batched round that never agrees on one revision, or that misses or
// repeats a requested pair, must keep the previous snapshot and skip
// settlement; a consistent round replaces the snapshot and settles once.
func TestSyncBatchedRoundRetainsSnapshotUnlessComplete(t *testing.T) {
	revisionA := "sha256:" + strings.Repeat("a", 64)
	revisionB := "sha256:" + strings.Repeat("b", 64)
	cases := []struct {
		name         string
		revisionFor  func(int64) string
		mutate       func([]coworkerupstream.EffectivePair) []coworkerupstream.EffectivePair
		wantReplaced bool
		wantRequests int64
	}{
		{
			name:         "persistent revision drift",
			revisionFor:  func(request int64) string { return map[bool]string{true: revisionA, false: revisionB}[request%2 == 1] },
			wantRequests: 4,
		},
		{
			name:        "missing pair",
			revisionFor: func(int64) string { return revisionA },
			mutate: func(items []coworkerupstream.EffectivePair) []coworkerupstream.EffectivePair {
				return items[1:]
			},
			wantRequests: 1,
		},
		{
			name:        "duplicated pair",
			revisionFor: func(int64) string { return revisionA },
			mutate: func(items []coworkerupstream.EffectivePair) []coworkerupstream.EffectivePair {
				return append(append([]coworkerupstream.EffectivePair{}, items...), items[0])
			},
			wantRequests: 1,
		},
		{
			name:         "consistent round",
			revisionFor:  func(int64) string { return revisionA },
			wantReplaced: true,
			wantRequests: 2,
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			store := NewSnapshotStore(openSnapshotDatabase(t))
			if err := store.Replace("sha256:previous", pricedItemsJSON(t, 1_000_000), time.Now()); err != nil {
				t.Fatalf("seed snapshot: %v", err)
			}
			server, requests := echoPricingServer(t, tc.revisionFor, tc.mutate)
			runner := NewSyncRunner(coworkerupstream.NewClient(server.URL, "test-admin-key", 5*time.Second, false), store, time.Minute)
			runner.SetMainPairs(mainPairsOf(1500))
			settlements := 0
			runner.SetSettlement(func(context.Context) error {
				settlements++
				return nil
			})

			err := runner.RefreshNow(context.Background())
			snapshot, found, loadErr := store.Current()
			if loadErr != nil || !found {
				t.Fatalf("snapshot missing: found=%v err=%v", found, loadErr)
			}
			if requests.Load() != tc.wantRequests {
				t.Fatalf("requests = %d, want %d", requests.Load(), tc.wantRequests)
			}
			if !tc.wantReplaced {
				if err == nil || snapshot.Revision != "sha256:previous" || settlements != 0 {
					t.Fatalf("incomplete round must retain snapshot without settlement: err=%v revision=%q settlements=%d", err, snapshot.Revision, settlements)
				}
				return
			}
			var items []coworkerupstream.EffectiveItem
			if err := json.Unmarshal(snapshot.ItemsJSON, &items); err != nil {
				t.Fatalf("decode replaced items: %v", err)
			}
			if err != nil || snapshot.Revision != revisionA || len(items) != 1501 || settlements != 1 {
				t.Fatalf("complete round must replace and settle once: err=%v revision=%q items=%d settlements=%d", err, snapshot.Revision, len(items), settlements)
			}
		})
	}
}

// The snapshot lives in the coworker database, so a restart during a
// credit-manager outage keeps quoting the last known rate as provisional
// instead of losing every price.
func TestStaleSnapshotSurvivesRestart(t *testing.T) {
	path := filepath.Join(t.TempDir(), "restart.db")
	openStore := func() (*SnapshotStore, func()) {
		db, err := gorm.Open(sqlite.Open(path), &gorm.Config{})
		if err != nil {
			t.Fatalf("open snapshot database: %v", err)
		}
		if err := db.AutoMigrate(&PricingSnapshotRow{}); err != nil {
			t.Fatalf("migrate snapshot table: %v", err)
		}
		sqlDB, err := db.DB()
		if err != nil {
			t.Fatalf("resolve sql database: %v", err)
		}
		return NewSnapshotStore(db), func() { _ = sqlDB.Close() }
	}

	fetchedAt := time.Date(2026, 12, 16, 11, 0, 0, 0, time.UTC)
	store, closeStore := openStore()
	if err := store.Replace("sha256:before-restart", pricedItemsJSON(t, 2_000_000), fetchedAt); err != nil {
		t.Fatalf("seed snapshot: %v", err)
	}
	closeStore()

	restarted, closeRestarted := openStore()
	t.Cleanup(closeRestarted)
	engine := NewCostEngine(restarted, 180*time.Second)
	engine.now = func() time.Time { return fetchedAt.Add(time.Hour) }
	cost, status, revision := engine.CostForEvent(&entities.UsageEvent{Provider: "anthropic", Model: "claude-test", InputTokens: 1_000_000})
	if status != CostStatusProvisional || cost != 2_000_000 || revision != "billed-v1:sha256:before-restart" {
		t.Fatalf("restarted stale snapshot = cost=%d status=%q revision=%q, want provisional 2000000 at sha256:before-restart", cost, status, revision)
	}
}

// Snapshots written by the previous version hold one item per provider; they are asked once by name.
func TestSyncRefreshCollapsesCachedProviderPairs(t *testing.T) {
	db := openSettlementDB(t)
	store := NewSnapshotStore(db)
	item := `"status":"priced","allowed":true,"rule_id":"r","price":{"input":1,"output":1,"reasoning":0,"cached":0,"cache_read":0,"cache_creation":0}`
	cached := []byte(`[{"provider":"anthropic","model":"m",` + item + `},{"provider":"openai","model":"m",` + item + `}]`)
	if err := store.Replace("sha256:old", cached, time.Now()); err != nil {
		t.Fatalf("seed snapshot: %v", err)
	}
	var asked []coworkerupstream.EffectivePair
	server, _ := echoPricingServer(t, func(int64) string { return "sha256:new" }, func(items []coworkerupstream.EffectivePair) []coworkerupstream.EffectivePair {
		asked = items
		return items
	})
	runner := NewSyncRunner(coworkerupstream.NewClient(server.URL, "test-admin-key", 5*time.Second, false), store, time.Minute)
	if err := runner.RefreshNow(context.Background()); err != nil {
		t.Fatalf("refresh: %v", err)
	}
	if want := []coworkerupstream.EffectivePair{{Model: "m"}}; !slices.Equal(asked, want) {
		t.Fatalf("asked %v, want %v", asked, want)
	}
}

// A slow earlier refresh must not replace the snapshot of a later one.
func TestConcurrentRefreshesKeepTheNewerSnapshot(t *testing.T) {
	store := NewSnapshotStore(openSettlementDB(t))
	arrived := make(chan struct{})
	server, _ := echoPricingServer(t, func(request int64) string {
		if request == 1 {
			close(arrived)
			time.Sleep(200 * time.Millisecond)
		}
		return fmt.Sprintf("sha256:%d", request)
	}, nil)
	runner := NewSyncRunner(coworkerupstream.NewClient(server.URL, "test-admin-key", 5*time.Second, false), store, time.Minute)
	first := make(chan error, 1)
	go func() { first <- runner.RefreshNow(context.Background()) }()
	<-arrived
	if err := runner.RefreshNow(context.Background()); err != nil {
		t.Fatalf("second refresh: %v", err)
	}
	if err := <-first; err != nil {
		t.Fatalf("first refresh: %v", err)
	}
	snapshot, _, err := store.Current()
	if err != nil || snapshot.Revision != "sha256:2" {
		t.Fatalf("revision = %q err=%v, want sha256:2", snapshot.Revision, err)
	}
}

// The startup warmup calls RefreshNow, so only the Run loop may run the correction.
func TestCorrectionRunsFromTheRunLoopOnly(t *testing.T) {
	store := NewSnapshotStore(openSettlementDB(t))
	server, _ := echoPricingServer(t, func(int64) string { return "sha256:1" }, nil)
	runner := NewSyncRunner(coworkerupstream.NewClient(server.URL, "test-admin-key", 5*time.Second, false), store, time.Hour)
	ran := make(chan struct{}, 2)
	runner.SetCorrection(func(context.Context) error {
		ran <- struct{}{}
		return nil
	})
	if err := runner.RefreshNow(context.Background()); err != nil {
		t.Fatalf("refresh: %v", err)
	}
	if len(ran) != 0 {
		t.Fatalf("RefreshNow ran the correction")
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- runner.Run(ctx) }()
	select {
	case <-ran:
	case <-time.After(5 * time.Second):
		t.Errorf("Run never ran the correction")
	}
	cancel()
	<-done
}

// credit-manager trims names before it answers, so a name with other whitespace must not fail the
// round's coverage check.
func TestSyncRefreshAcceptsNamesWithSurroundingWhitespace(t *testing.T) {
	db := openSettlementDB(t)
	store := NewSnapshotStore(db)
	server, _ := echoPricingServer(t, func(int64) string { return "sha256:trim" }, func(items []coworkerupstream.EffectivePair) []coworkerupstream.EffectivePair {
		out := make([]coworkerupstream.EffectivePair, len(items))
		for i, item := range items {
			out[i] = coworkerupstream.EffectivePair{Provider: item.Provider, Model: strings.TrimSpace(item.Model)}
		}
		return out
	})
	runner := NewSyncRunner(coworkerupstream.NewClient(server.URL, "test-admin-key", 5*time.Second, false), store, time.Minute)
	runner.SetMainPairs(func(context.Context) ([]coworkerupstream.EffectiveBackendPair, error) {
		return []coworkerupstream.EffectiveBackendPair{{Model: "odd\t"}, {Model: "odd"}, {Model: "\n"}}, nil
	})
	if err := runner.RefreshNow(context.Background()); err != nil {
		t.Fatalf("refresh: %v", err)
	}
	engine := NewCostEngine(store, 180*time.Second)
	alias := "odd\t"
	if _, status, _ := engine.CostForEvent(&entities.UsageEvent{Model: "m", ModelAlias: &alias, InputTokens: 1}); status != CostStatusFinal {
		t.Fatalf("status = %q, want final", status)
	}
}
