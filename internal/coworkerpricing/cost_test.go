package coworkerpricing

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"testing"
	"time"

	"cpa-usage-keeper/internal/coworkerupstream"
	"cpa-usage-keeper/internal/entities"
	"gorm.io/driver/sqlite"
	"gorm.io/gorm"
)

// The keeper-side engine must reproduce the shared cost vectors exactly;
// credit-manager/internal/money/cost_vector_test.go holds the oracle rows and
// both test suites fail on any arithmetic drift.
// (ref: DL-005)
func TestCostEngineMatchesSharedVectors(t *testing.T) {
	cases := []struct {
		name  string
		usage tokenUsage
		price coworkerupstream.EffectivePriceDimensions
		want  int64
	}{
		{"ceil rounding", tokenUsage{input: 1, output: 1}, coworkerupstream.EffectivePriceDimensions{Input: 1, Output: 3}, 2},
		{"exact million boundary no rounding residue", tokenUsage{input: 1_000_000, output: 2_000_000}, coworkerupstream.EffectivePriceDimensions{Input: 100, Output: 250}, 600},
		{"cache fallback excludes cache", tokenUsage{input: 1000, cached: 500}, coworkerupstream.EffectivePriceDimensions{Input: 100, Cached: 10, AccountingMode: accountingInputExcludesCache}, 2},
		{"includes cache subtraction", tokenUsage{input: 1000, cacheRead: 400, cacheCreation: 100}, coworkerupstream.EffectivePriceDimensions{Input: 1_000_000, CacheRead: 100_000, CacheCreation: 200_000, AccountingMode: accountingInputIncludesCache}, 560},
		{"excludes cache independent input", tokenUsage{input: 1000, cacheRead: 400}, coworkerupstream.EffectivePriceDimensions{Input: 1_000_000, CacheRead: 100_000, AccountingMode: accountingInputExcludesCache}, 1040},
		{"per image flat", tokenUsage{images: 3}, coworkerupstream.EffectivePriceDimensions{BillingMode: billingPerImage, PerImage: 40_000}, 120_000},
		{"per image zero images bills one", tokenUsage{}, coworkerupstream.EffectivePriceDimensions{BillingMode: billingPerImage, PerImage: 40_000}, 40_000},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got, overflow := costMicroUSD(tc.usage, tc.price, "", "")
			if overflow {
				t.Fatalf("unexpected overflow")
			}
			if got != tc.want {
				t.Fatalf("costMicroUSD = %d, want %d", got, tc.want)
			}
		})
	}
}

// Negative counters and arithmetic overflow must surface as unavailable cost,
// mirroring ErrNegativeValue/ErrOverflow in the shared vectors.
func TestCostMicroUSDRejectsNegativeAndOverflow(t *testing.T) {
	if _, overflow := costMicroUSD(tokenUsage{input: -1}, coworkerupstream.EffectivePriceDimensions{Input: 100}, "", ""); !overflow {
		t.Fatalf("negative usage must be rejected")
	}
	if _, overflow := costMicroUSD(tokenUsage{input: 1 << 62}, coworkerupstream.EffectivePriceDimensions{Input: 1 << 40}, "", ""); !overflow {
		t.Fatalf("overflow must surface instead of wrapping")
	}
	if _, overflow := costMicroUSD(tokenUsage{input: 100}, coworkerupstream.EffectivePriceDimensions{Input: -5}, "", ""); !overflow {
		t.Fatalf("negative price must be rejected")
	}
}

func openSnapshotDatabase(t *testing.T) *gorm.DB {
	t.Helper()
	db, err := gorm.Open(sqlite.Open(filepath.Join(t.TempDir(), "pricing.db")), &gorm.Config{})
	if err != nil {
		t.Fatalf("open snapshot database: %v", err)
	}
	sqlDB, err := db.DB()
	if err != nil {
		t.Fatalf("get sql database: %v", err)
	}
	t.Cleanup(func() {
		if err := sqlDB.Close(); err != nil {
			t.Errorf("close snapshot database: %v", err)
		}
	})
	if err := db.AutoMigrate(&PricingSnapshotRow{}); err != nil {
		t.Fatalf("migrate pricing snapshots: %v", err)
	}
	return db
}

func pricedItemsJSON(t *testing.T, inputPrice int64) []byte {
	t.Helper()
	items := []coworkerupstream.EffectiveItem{
		{
			Provider: "anthropic",
			Model:    "claude-test",
			Status:   "priced",
			Allowed:  true,
			Price:    &coworkerupstream.EffectivePriceDimensions{Input: inputPrice, Output: inputPrice},
		},
	}
	encoded, err := json.Marshal(items)
	if err != nil {
		t.Fatalf("encode items: %v", err)
	}
	return encoded
}

func engineWithSnapshot(t *testing.T, revision string, itemsJSON []byte, fetchedAt time.Time) *CostEngine {
	t.Helper()
	store := NewSnapshotStore(openSnapshotDatabase(t))
	if err := store.Replace(revision, itemsJSON, fetchedAt); err != nil {
		t.Fatalf("seed snapshot: %v", err)
	}
	return NewCostEngine(store, 180*time.Second)
}

// Stale snapshots must produce costAvailable=false for new events; pricing
// staleness honesty beats fresh-looking fabricated cost. The boundary is
// deterministic: age exactly at the threshold still prices, anything older
// does not.
func TestCostEngineStaleBoundaryDeterministic(t *testing.T) {
	fixedNow := time.Date(2026, 11, 28, 12, 0, 0, 0, time.UTC)
	event := &entities.UsageEvent{Provider: "anthropic", Model: "claude-test", InputTokens: 1000}

	fresh := engineWithSnapshot(t, "sha256:fresh", pricedItemsJSON(t, 1_000_000), fixedNow.Add(-180*time.Second))
	fresh.now = func() time.Time { return fixedNow }
	cost, status, revision := fresh.CostForEvent(event)
	if status != CostStatusFinal || cost != 1000 || revision != "billed-v1:sha256:fresh" {
		t.Fatalf("exactly 180 seconds old must still price: cost=%d status=%q revision=%q", cost, status, revision)
	}

	stale := engineWithSnapshot(t, "sha256:stale", pricedItemsJSON(t, 1_000_000), fixedNow.Add(-181*time.Second))
	stale.now = func() time.Time { return fixedNow }
	cost, status, revision = stale.CostForEvent(event)
	if status != CostStatusProvisional || cost != 1000 {
		t.Fatalf("older than 180 seconds must stay provisional at prior rate: cost=%d status=%q", cost, status)
	}
	if revision != "billed-v1:sha256:stale" {
		t.Fatalf("stale snapshot revision must still be recorded, got %q", revision)
	}
}

// A missing snapshot or an unknown/disabled model is honestly unknown — never
// zero, default, or estimated cost marked available.
func TestCostEngineUnavailableCases(t *testing.T) {
	store := NewSnapshotStore(openSnapshotDatabase(t))
	engine := NewCostEngine(store, 180*time.Second)
	event := &entities.UsageEvent{Provider: "anthropic", Model: "claude-test", InputTokens: 1000}
	if cost, status, revision := engine.CostForEvent(event); status != CostStatusPending || cost != 0 || revision != "" {
		t.Fatalf("missing snapshot must yield pending empty revision: cost=%d status=%q revision=%q", cost, status, revision)
	}

	engine = engineWithSnapshot(t, "sha256:rev", pricedItemsJSON(t, 1_000_000), time.Now())
	unknown := &entities.UsageEvent{Provider: "openai", Model: "gpt-unknown", InputTokens: 1000}
	if _, status, revision := engine.CostForEvent(unknown); status != CostStatusPending || revision != "billed-v1:sha256:rev" {
		t.Fatalf("absent model pair must stay pending with revision attached: status=%q revision=%q", status, revision)
	}

	perImage := []coworkerupstream.EffectiveItem{
		{
			Provider: "openai", Model: "gpt-image", Status: "priced", Allowed: true,
			Price: &coworkerupstream.EffectivePriceDimensions{BillingMode: billingPerImage, PerImage: 40_000},
		},
	}
	encoded, err := json.Marshal(perImage)
	if err != nil {
		t.Fatalf("encode per-image items: %v", err)
	}
	engine = engineWithSnapshot(t, "sha256:img", encoded, time.Now())
	imageEvent := &entities.UsageEvent{Provider: "openai", Model: "gpt-image"}
	if _, status, revision := engine.CostForEvent(imageEvent); status != CostStatusUnknown || revision != "billed-v1:sha256:img" {
		t.Fatalf("per-image events cannot be honestly priced without image counts: status=%q revision=%q", status, revision)
	}
}

// Revision change replaces the snapshot for events inserted afterwards;
// costs computed before the change are immutable values the rewrite never
// touches.
func TestRevisionChangeRefreshesSnapshotWithoutRewritingHistory(t *testing.T) {
	store := NewSnapshotStore(openSnapshotDatabase(t))
	if err := store.Replace("sha256:rev1", pricedItemsJSON(t, 1_000_000), time.Now()); err != nil {
		t.Fatalf("seed rev1: %v", err)
	}
	engine := NewCostEngine(store, 180*time.Second)
	event := &entities.UsageEvent{Provider: "anthropic", Model: "claude-test", InputTokens: 1000}

	costBefore, statusBefore, revisionBefore := engine.CostForEvent(event)
	if statusBefore != CostStatusFinal || revisionBefore != "billed-v1:sha256:rev1" {
		t.Fatalf("rev1 pricing failed: cost=%d status=%q revision=%q", costBefore, statusBefore, revisionBefore)
	}

	if err := store.Replace("sha256:rev2", pricedItemsJSON(t, 2_000_000), time.Now()); err != nil {
		t.Fatalf("replace rev2: %v", err)
	}
	costAfter, statusAfter, revisionAfter := engine.CostForEvent(event)
	if statusAfter != CostStatusFinal || revisionAfter != "billed-v1:sha256:rev2" {
		t.Fatalf("rev2 pricing failed: cost=%d status=%q revision=%q", costAfter, statusAfter, revisionAfter)
	}
	if costAfter != 2*costBefore {
		t.Fatalf("new snapshot must price new events with new rates: before=%d after=%d", costBefore, costAfter)
	}
	if costBefore != 1000 || revisionBefore != "billed-v1:sha256:rev1" {
		t.Fatalf("previously computed cost and revision are immutable: cost=%d revision=%q", costBefore, revisionBefore)
	}
	snapshot, found, err := store.Current()
	if err != nil || !found || snapshot.Revision != "sha256:rev2" {
		t.Fatalf("current snapshot must be rev2: %+v found=%v err=%v", snapshot, found, err)
	}
}

func TestServiceTierBeatsContextTier(t *testing.T) {
	base := coworkerupstream.EffectivePriceDimensions{Input: 1_000_000}
	tiers := []coworkerupstream.EffectiveTier{
		{Kind: "context", Threshold: 200_000, Price: coworkerupstream.EffectivePriceDimensions{Input: 4_000_000}},
		{Kind: "service", Service: "priority", Price: coworkerupstream.EffectivePriceDimensions{Input: 8_000_000}},
	}
	selected := selectTieredPrice(base, tiers, tokenUsage{input: 300_000}, "priority")
	if selected.Input != 8_000_000 {
		t.Fatalf("service tier must win: got input price %d", selected.Input)
	}
	selected = selectTieredPrice(base, tiers, tokenUsage{input: 300_000}, "")
	if selected.Input != 4_000_000 {
		t.Fatalf("highest context threshold must win: got %d", selected.Input)
	}
}

func TestContextTierSelectsHighestMatchingThreshold(t *testing.T) {
	base := coworkerupstream.EffectivePriceDimensions{Input: 1_000_000}
	tiers := []coworkerupstream.EffectiveTier{
		{Kind: "context", Threshold: 100_000, Price: coworkerupstream.EffectivePriceDimensions{Input: 2_000_000}},
		{Kind: "context", Threshold: 200_000, Price: coworkerupstream.EffectivePriceDimensions{Input: 4_000_000}},
	}
	selected := selectTieredPrice(base, tiers, tokenUsage{input: 300_000}, "")
	cost, overflow := costMicroUSD(tokenUsage{input: 300_000}, selected, "gpt-5", "")
	if overflow {
		t.Fatalf("unexpected overflow")
	}
	// 300000 tokens at 4 USD/Mtok = 1.2 USD = 1_200_000 micro-USD.
	if cost != 1_200_000 {
		t.Fatalf("context tier cost = %d, want 1200000", cost)
	}
}

// effectivePricingServer serves a mutable pricing/effective response so tests
// can flip between complete, malformed, and failing upstream behavior.
type effectivePricingServer struct {
	t        *testing.T
	status   int
	body     string
	requests int
}

func (s *effectivePricingServer) handler() http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		s.requests++
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(s.status)
		_, _ = w.Write([]byte(s.body))
	})
}

func completeEffectiveBody(revision string, inputPrice int64) string {
	return fmt.Sprintf(`{"revision":%q,"items":[{"provider":"","model":"claude-test","status":"priced","allowed":true,"rule_id":"rule-1","price":{"input":%d,"output":%d,"reasoning":0,"cached":0,"cache_read":0,"cache_creation":0}}]}`, revision, inputPrice, inputPrice)
}

func runRefresh(t *testing.T, store *SnapshotStore, upstream *httptest.Server) {
	t.Helper()
	client := coworkerupstream.NewClient(upstream.URL, "test-admin-key", 5*time.Second, false)
	runner := NewSyncRunner(client, store, time.Minute)
	runner.refreshOnce(context.Background())
}

// Failed or partial upstream fetches never replace the last complete snapshot.
func TestFailedOrMalformedFetchRetainsPreviousSnapshot(t *testing.T) {
	store := NewSnapshotStore(openSnapshotDatabase(t))
	if err := store.Replace("sha256:complete", pricedItemsJSON(t, 1_000_000), time.Now()); err != nil {
		t.Fatalf("seed snapshot: %v", err)
	}
	upstream := &effectivePricingServer{t: t, status: http.StatusOK, body: completeEffectiveBody("sha256:new", 2_000_000)}
	server := httptest.NewServer(upstream.handler())
	t.Cleanup(server.Close)

	assertRetained := func(label string) {
		t.Helper()
		runRefresh(t, store, server)
		snapshot, found, err := store.Current()
		if err != nil || !found {
			t.Fatalf("%s: snapshot missing after refresh: found=%v err=%v", label, found, err)
		}
		if snapshot.Revision != "sha256:complete" {
			t.Fatalf("%s: snapshot must retain sha256:complete, got %q", label, snapshot.Revision)
		}
	}

	upstream.status = http.StatusInternalServerError
	upstream.body = `{"error":"boom"}`
	assertRetained("upstream 500")

	upstream.status = http.StatusOK
	upstream.body = `{"revision":"sha256:broken","items":[{"provider":"","model":"claude-test","status":"priced","allowed":true}]}`
	assertRetained("priced item missing price")

	upstream.body = `{"revision":"sha256:broken","items":[{"provider":"","model":"claude-test","status":"mystery","allowed":true,"price":{"input":1,"output":1,"reasoning":0,"cached":0,"cache_read":0,"cache_creation":0}}]}`
	assertRetained("unknown status")

	upstream.body = `{"items":[]}`
	assertRetained("missing revision")

	upstream.body = `{"revision":"sha256:broken","items":"drift"}`
	assertRetained("wrong-typed items")

	upstream.body = `not json at all`
	assertRetained("malformed json")

	upstream.status = http.StatusOK
	upstream.body = completeEffectiveBody("sha256:new", 2_000_000)
	runRefresh(t, store, server)
	snapshot, found, err := store.Current()
	if err != nil || !found || snapshot.Revision != "sha256:new" {
		t.Fatalf("complete fetch must replace snapshot: %+v found=%v err=%v", snapshot, found, err)
	}
}

// Default policy pricing carries rule_id null; a default_priced item with a
// rule id is contract drift and fails the round, while rule_id null prices
// through the default card.
func TestDefaultPricedRuleIDNullContract(t *testing.T) {
	store := NewSnapshotStore(openSnapshotDatabase(t))
	upstream := &effectivePricingServer{t: t, status: http.StatusOK}
	server := httptest.NewServer(upstream.handler())
	t.Cleanup(server.Close)

	upstream.body = `{"revision":"sha256:drift","items":[{"provider":"","model":"claude-test","status":"default_priced","allowed":true,"rule_id":"rule-9","price":{"input":1,"output":1,"reasoning":0,"cached":0,"cache_read":0,"cache_creation":0}}]}`
	runRefresh(t, store, server)
	if _, found, err := store.Current(); err != nil || found {
		t.Fatalf("default_priced with rule_id must fail the round: found=%v err=%v", found, err)
	}

	// The refresh requests the previous snapshot's pairs, so the server may answer claude-test.
	if err := store.Replace("sha256:previous", pricedItemsJSON(t, 1_000_000), time.Now()); err != nil {
		t.Fatalf("seed previous snapshot: %v", err)
	}
	upstream.body = `{"revision":"sha256:default","items":[{"provider":"","model":"claude-test","status":"default_priced","allowed":true,"rule_id":null,"price":{"input":1000000,"output":1000000,"reasoning":0,"cached":0,"cache_read":0,"cache_creation":0}}]}`
	runRefresh(t, store, server)
	snapshot, found, err := store.Current()
	if err != nil || !found || snapshot.Revision != "sha256:default" {
		t.Fatalf("default_priced with rule_id null must be accepted: %+v found=%v err=%v", snapshot, found, err)
	}

	engine := NewCostEngine(store, 180*time.Second)
	cost, status, revision := engine.CostForEvent(&entities.UsageEvent{Provider: "anthropic", Model: "claude-test", InputTokens: 1000})
	if status != CostStatusFinal || cost != 1000 || revision != "billed-v1:sha256:default" {
		t.Fatalf("default card must price events: cost=%d status=%q revision=%q", cost, status, revision)
	}
}

// The sync runner must POST the provider/model pair set within the contract
// cap and reject oversize requests before they reach the wire.
func TestFetchEffectivePricingPairCap(t *testing.T) {
	client := coworkerupstream.NewClient("http://127.0.0.1:1", "test-admin-key", time.Second, false)
	pairs := make([]coworkerupstream.EffectivePair, 1001)
	if _, err := client.FetchEffectivePricing(context.Background(), pairs); err == nil {
		t.Fatalf("1001 pairs must be rejected before any upstream call")
	}
}

func TestStoreReplaceRejectsIncompleteShape(t *testing.T) {
	store := NewSnapshotStore(openSnapshotDatabase(t))
	if err := store.Replace("", []byte(`[]`), time.Now()); err == nil {
		t.Fatalf("empty revision must be rejected")
	}
	if err := store.Replace("sha256:x", nil, time.Now()); err == nil {
		t.Fatalf("empty items must be rejected")
	}
	if _, found, err := store.Current(); err != nil || found {
		t.Fatalf("rejected candidates must leave store empty: found=%v err=%v", found, err)
	}
}

func TestCostEngineBilledUsage(t *testing.T) {
	const usd = 1_000_000
	alias := "xhigh"
	rate := coworkerupstream.EffectivePriceDimensions{Input: 10 * usd, Output: 20 * usd, CacheRead: 1 * usd, CacheCreation: 2 * usd, AccountingMode: accountingInputExcludesCache}
	item := func(model string, price coworkerupstream.EffectivePriceDimensions, tiers ...coworkerupstream.EffectiveTier) coworkerupstream.EffectiveItem {
		return coworkerupstream.EffectiveItem{Model: model, Status: "priced", Allowed: true, Price: &price, Tiers: tiers}
	}
	noMode := rate
	noMode.AccountingMode = ""
	items := []coworkerupstream.EffectiveItem{
		item("claude-opus-5-5", coworkerupstream.EffectivePriceDimensions{Input: 4 * usd}),
		item("xhigh", rate),
		item("tiered", rate, coworkerupstream.EffectiveTier{Kind: "context", Threshold: 1000, Price: coworkerupstream.EffectivePriceDimensions{Input: 100 * usd}}),
		item("high", rate),
		item("plain", noMode),
		item("svc", rate, coworkerupstream.EffectiveTier{Kind: "service", Service: "priority", Price: coworkerupstream.EffectivePriceDimensions{Input: 50 * usd}}),
		item("free-image", coworkerupstream.EffectivePriceDimensions{BillingMode: billingPerImage}),
	}
	encoded, err := json.Marshal(items)
	if err != nil {
		t.Fatalf("encode items: %v", err)
	}
	engine := engineWithSnapshot(t, "sha256:billed", encoded, time.Now())
	claude := func(model string, input, read, creation int64) entities.UsageEvent {
		return entities.UsageEvent{Provider: "claude", ExecutorType: "ClaudeExecutor", Model: model,
			InputTokens: input + read + creation, CachedTokens: read, CacheReadTokens: read, CacheCreationTokens: creation}
	}
	aliased := claude("claude-opus-5-5", 100, 0, 0)
	aliased.ModelAlias = &alias
	codex := entities.UsageEvent{Provider: "codex", ExecutorType: "CodexExecutor", Model: "high", InputTokens: 100, CachedTokens: 40, CacheReadTokens: 40}
	upstreamClaude := claude("claude-x", 0, 0, 0)
	plain := "plain"
	upstreamClaude.ModelAlias, upstreamClaude.ExecutorType, upstreamClaude.Provider = &plain, "CodexExecutor", "claude"
	upstreamClaude.InputTokens, upstreamClaude.CacheReadTokens, upstreamClaude.CachedTokens = 100, 40, 40
	requestedTier := claude("svc", 100, 0, 0)
	requestedTier.ServiceTier, requestedTier.EffectiveServiceTier = "priority", "default"
	answeredTier := claude("svc", 100, 0, 0)
	answeredTier.ServiceTier, answeredTier.EffectiveServiceTier = "default", "priority"
	failed := claude("xhigh", 100, 0, 0)
	failed.Failed = true

	for name, tc := range map[string]struct {
		event entities.UsageEvent
		want  int64
	}{
		"read and creation charged once":         {claude("xhigh", 100, 300, 40), 1000 + 300 + 80},
		"folded cache does not raise the tier":   {claude("tiered", 500, 600, 0), 500*100 + 600}, // raw context is 1100
		"below the tier on raw usage":            {claude("tiered", 100, 500, 0), 1000 + 500},
		"cache write only also billed as read":   {entities.UsageEvent{Provider: "claude", ExecutorType: "ClaudeExecutor", Model: "xhigh", InputTokens: 140, CacheCreationTokens: 40}, 1000 + 40 + 80},
		"antigravity without reasoning":          {entities.UsageEvent{Provider: "antigravity", ExecutorType: "AntigravityExecutor", Model: "xhigh", OutputTokens: 57, ReasoningTokens: 50}, 140},
		"alias picks the rule":                   {aliased, 1000},
		"codex under excludes mode":              {codex, 1000 + 40},
		"empty mode inferred from the requested": {upstreamClaude, 600 + 40},
		"requested service tier":                 {requestedTier, 5000},
		"answered service tier ignored":          {answeredTier, 1000},
		"failed events priced":                   {failed, 1000},
		"free per image":                         {entities.UsageEvent{Model: "free-image"}, 0},
	} {
		cost, status, revision := engine.CostForEvent(&tc.event)
		if cost != tc.want || status != CostStatusFinal || revision != "billed-v1:sha256:billed" {
			t.Errorf("%s: cost=%d status=%q revision=%q, want %d final", name, cost, status, revision, tc.want)
		}
	}
}
