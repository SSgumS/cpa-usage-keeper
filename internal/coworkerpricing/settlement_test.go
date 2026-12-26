package coworkerpricing

import (
	"context"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"cpa-usage-keeper/internal/config"
	"cpa-usage-keeper/internal/coworkersync"
	"cpa-usage-keeper/internal/coworkerupstream"
	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/overview"
	"cpa-usage-keeper/internal/repository"
	"gorm.io/gorm"
)

type fakeSettlementGate struct {
	paused   int
	resumed  int
	catchUp  []int64
	catchErr error
}

func (g *fakeSettlementGate) Pause(context.Context) (func(), error) {
	g.paused++
	return func() { g.resumed++ }, nil
}

func (g *fakeSettlementGate) CatchUpOverviewTo(_ context.Context, target int64) error {
	g.catchUp = append(g.catchUp, target)
	return g.catchErr
}

func openSettlementDB(t *testing.T) *gorm.DB {
	t.Helper()
	db, err := repository.OpenDatabase(config.Config{SQLitePath: filepath.Join(t.TempDir(), "settlement.db")})
	if err != nil {
		t.Fatalf("open settlement database: %v", err)
	}
	t.Cleanup(func() {
		if sqlDB, err := db.DB(); err == nil {
			_ = sqlDB.Close()
		}
	})
	return db
}

func seedSettlementEvent(t *testing.T, db *gorm.DB, provider, model string, status string, costMicro int64, at time.Time) int64 {
	t.Helper()
	costUSD := float64(costMicro) / 1_000_000
	available := status == CostStatusFinal || status == CostStatusProvisional
	event := entities.UsageEvent{
		EventKey:      at.Format(time.RFC3339Nano) + "-" + model,
		APIGroupKey:   "key-a",
		Provider:      provider,
		Model:         model,
		Timestamp:     at,
		InputTokens:   1_000_000,
		TotalTokens:   1_000_000,
		CostUSD:       &costUSD,
		CostAvailable: &available,
		CostStatus:    &status,
	}
	if available {
		costMicroCopy := costMicro
		event.CostMicroUSD = &costMicroCopy
	}
	if err := db.Create(&event).Error; err != nil {
		t.Fatalf("seed event: %v", err)
	}
	return event.ID
}

func seedOverviewForEvents(t *testing.T, db *gorm.DB, events []entities.UsageEvent, now time.Time) {
	t.Helper()
	hourly, daily, maxID, err := overview.BuildRows(events)
	if err != nil {
		t.Fatalf("build overview rows: %v", err)
	}
	if err := repository.ApplyUsageOverviewAggregationPage(context.Background(), db, 0, maxID, hourly, daily, now); err != nil {
		t.Fatalf("apply overview: %v", err)
	}
}

func readBucketCosts(t *testing.T, db *gorm.DB) (hourly, daily float64, hourlyUnavailable, dailyUnavailable int64) {
	t.Helper()
	var hourlyRows []entities.UsageOverviewHourlyStat
	if err := db.Order("id ASC").Find(&hourlyRows).Error; err != nil {
		t.Fatalf("load hourly buckets: %v", err)
	}
	if len(hourlyRows) == 0 {
		t.Fatalf("expected hourly buckets")
	}
	for _, row := range hourlyRows {
		hourly += *row.CostUSD
		hourlyUnavailable += *row.UnavailableCostCount
	}
	var dailyRows []entities.UsageOverviewDailyStat
	if err := db.Order("id ASC").Find(&dailyRows).Error; err != nil {
		t.Fatalf("load daily buckets: %v", err)
	}
	if len(dailyRows) == 0 {
		t.Fatalf("expected daily buckets")
	}
	for _, row := range dailyRows {
		daily += *row.CostUSD
		dailyUnavailable += *row.UnavailableCostCount
	}
	return hourly, daily, hourlyUnavailable, dailyUnavailable
}

func TestSettlementRepricesProvisionalExactlyOnce(t *testing.T) {
	db := openSettlementDB(t)
	now := time.Date(2026, 12, 16, 12, 0, 0, 0, time.UTC)
	store := NewSnapshotStore(db)
	items := pricedItemsJSON(t, 4_000_000)
	if err := store.Replace("sha256:fresh", items, now); err != nil {
		t.Fatalf("seed snapshot: %v", err)
	}
	eventID := seedSettlementEvent(t, db, "anthropic", "claude-test", CostStatusProvisional, 3_000_000, now.Add(-time.Hour))
	finalID := seedSettlementEvent(t, db, "anthropic", "claude-test", CostStatusFinal, 2_000_000, now.Add(-2*time.Hour))
	var events []entities.UsageEvent
	if err := db.Order("id ASC").Find(&events).Error; err != nil {
		t.Fatalf("load events: %v", err)
	}
	seedOverviewForEvents(t, db, events, now)
	baselineHourly, baselineDaily, _, _ := readBucketCosts(t, db)
	if baselineHourly != 5.0 || baselineDaily != 5.0 {
		t.Fatalf("initial buckets = %v/%v, want 5 USD provisional+final", baselineHourly, baselineDaily)
	}

	gate := &fakeSettlementGate{}
	settler := NewSettler(SettlerOptions{Store: store, DB: db, Gate: gate, StaleAfter: 180 * time.Second, Now: func() time.Time { return now }})
	if err := settler.Run(context.Background()); err != nil {
		t.Fatalf("settle: %v", err)
	}
	if gate.paused != 1 || gate.resumed != 1 || len(gate.catchUp) != 1 || gate.catchUp[0] != finalID {
		t.Fatalf("gate calls = %+v, want one pause/catch-up/resume through max event id %d", gate, finalID)
	}
	var settled entities.UsageEvent
	if err := db.First(&settled, eventID).Error; err != nil {
		t.Fatalf("load settled event: %v", err)
	}
	if settled.CostStatus == nil || *settled.CostStatus != CostStatusFinal || settled.CostMicroUSD == nil || *settled.CostMicroUSD != 4_000_000 || settled.CostUSD == nil || *settled.CostUSD != 4.0 {
		t.Fatalf("settled event = status=%v micro=%v usd=%v", settled.CostStatus, settled.CostMicroUSD, settled.CostUSD)
	}
	var finalRow entities.UsageEvent
	if err := db.First(&finalRow, finalID).Error; err != nil {
		t.Fatalf("load final event: %v", err)
	}
	if finalRow.CostUSD == nil || *finalRow.CostUSD != 2.0 {
		t.Fatalf("prior final row changed: %v", finalRow.CostUSD)
	}
	hourly, daily, _, _ := readBucketCosts(t, db)
	if hourly-baselineHourly != 1.0 || daily-baselineDaily != 1.0 {
		t.Fatalf("buckets must increase by exactly 1 USD: hourly=%v->%v daily=%v->%v", baselineHourly, hourly, baselineDaily, daily)
	}

	// Repeating settlement must change nothing.
	if err := settler.Run(context.Background()); err != nil {
		t.Fatalf("repeat settle: %v", err)
	}
	hourly, daily, _, _ = readBucketCosts(t, db)
	if hourly != baselineHourly+1.0 || daily != baselineDaily+1.0 {
		t.Fatalf("repeat settlement changed buckets: hourly=%v daily=%v", hourly, daily)
	}

	// Source replay through the real upsert path must never touch cost columns
	// or cost_status, even when the calculator now reports a different price.
	replaySourceID := int64(9001)
	replayEvent := entities.UsageEvent{
		EventKey: "replay-9001", APIGroupKey: "key-a", Provider: "anthropic", Model: "claude-test",
		Timestamp: now.Add(-time.Hour), InputTokens: 1_000_000, TotalTokens: 1_000_000,
		CostUSD: &replayCostZero, CostAvailable: &replayUnavailable, CostStatus: &replayPending,
	}
	if err := db.Create(&replayEvent).Error; err != nil {
		t.Fatalf("create replay event: %v", err)
	}
	replayEvent.SourceEventID = &replaySourceID
	if err := db.Model(&entities.UsageEvent{}).Where("id = ?", replayEvent.ID).UpdateColumn("source_event_id", replaySourceID).Error; err != nil {
		t.Fatalf("attach replay identity: %v", err)
	}
	if _, err := func() ([]entities.UsageEvent, error) {
		var out []entities.UsageEvent
		err := db.Transaction(func(tx *gorm.DB) error {
			var err error
			out, err = coworkersync.UpsertEventsTx(tx, fakeReplayCost{}, "usage_events", []coworkersync.SourceEvent{{
				ID: replaySourceID, EventKey: "replay-9001", APIGroupKey: "key-a",
				Provider: "anthropic", Model: "claude-test", Timestamp: now.Add(-time.Hour),
				InputTokens: 1_000_000, TotalTokens: 1_000_000,
			}})
			return err
		})
		return out, err
	}(); err != nil {
		t.Fatalf("replay upsert: %v", err)
	}
	var replayed entities.UsageEvent
	if err := db.First(&replayed, replayEvent.ID).Error; err != nil {
		t.Fatalf("load replayed event: %v", err)
	}
	if replayed.CostStatus == nil || *replayed.CostStatus != CostStatusPending || replayed.CostUSD == nil || *replayed.CostUSD != 0 || replayed.CostMicroUSD != nil {
		t.Fatalf("source replay touched cost columns: status=%v usd=%v micro=%v", replayed.CostStatus, replayed.CostUSD, replayed.CostMicroUSD)
	}
	hourly, daily, _, _ = readBucketCosts(t, db)
	if hourly != baselineHourly+1.0 || daily != baselineDaily+1.0 {
		t.Fatalf("source replay changed buckets: hourly=%v daily=%v", hourly, daily)
	}
}

var (
	replayCostZero    = 0.0
	replayUnavailable = false
	replayPending     = CostStatusPending
)

type fakeReplayCost struct{}

func (fakeReplayCost) CostForEvent(*entities.UsageEvent) (int64, string, string) {
	return 9_000_000, CostStatusFinal, "sha256:other"
}

func TestSettlementPendingToFinalMovesUnavailableCountByMinusOne(t *testing.T) {
	db := openSettlementDB(t)
	now := time.Date(2026, 12, 16, 12, 0, 0, 0, time.UTC)
	store := NewSnapshotStore(db)
	if err := store.Replace("sha256:fresh", pricedItemsJSON(t, 4_000_000), now); err != nil {
		t.Fatalf("seed snapshot: %v", err)
	}
	seedSettlementEvent(t, db, "anthropic", "claude-test", CostStatusPending, 0, now.Add(-time.Hour))
	var events []entities.UsageEvent
	if err := db.Order("id ASC").Find(&events).Error; err != nil {
		t.Fatalf("load events: %v", err)
	}
	seedOverviewForEvents(t, db, events, now)
	baselineHourly, baselineDaily, baselineHourlyUnavailable, baselineDailyUnavailable := readBucketCosts(t, db)

	settler := NewSettler(SettlerOptions{Store: store, DB: db, Gate: &fakeSettlementGate{}, StaleAfter: 180 * time.Second, Now: func() time.Time { return now }})
	if err := settler.Run(context.Background()); err != nil {
		t.Fatalf("settle: %v", err)
	}
	hourly, daily, hourlyUnavailable, dailyUnavailable := readBucketCosts(t, db)
	if hourly-baselineHourly != 4.0 || daily-baselineDaily != 4.0 {
		t.Fatalf("cost buckets must rise by exactly 4 USD: hourly=%v->%v daily=%v->%v", baselineHourly, hourly, baselineDaily, daily)
	}
	if hourlyUnavailable-baselineHourlyUnavailable != -1 || dailyUnavailable-baselineDailyUnavailable != -1 {
		t.Fatalf("unavailable counts must fall by exactly 1: hourly=%d->%d daily=%d->%d", baselineHourlyUnavailable, hourlyUnavailable, baselineDailyUnavailable, dailyUnavailable)
	}

	if err := settler.Run(context.Background()); err != nil {
		t.Fatalf("repeat settle: %v", err)
	}
	repeatHourly, repeatDaily, repeatHourlyUnavailable, repeatDailyUnavailable := readBucketCosts(t, db)
	if repeatHourly != hourly || repeatDaily != daily || repeatHourlyUnavailable != hourlyUnavailable || repeatDailyUnavailable != dailyUnavailable {
		t.Fatalf("repeat settlement changed buckets: hourly=%v daily=%v unavailable=%d/%d", repeatHourly, repeatDaily, repeatHourlyUnavailable, repeatDailyUnavailable)
	}
}

func TestSettlementProvisionalToUnknownMovesUnavailableCountByPlusOne(t *testing.T) {
	db := openSettlementDB(t)
	now := time.Date(2026, 12, 16, 12, 0, 0, 0, time.UTC)
	store := NewSnapshotStore(db)
	items := []byte(`[{"provider":"openai","model":"gpt-denied","status":"denied","allowed":false}]`)
	if err := store.Replace("sha256:fresh", items, now); err != nil {
		t.Fatalf("seed snapshot: %v", err)
	}
	seedSettlementEvent(t, db, "openai", "gpt-denied", CostStatusProvisional, 3_000_000, now.Add(-time.Hour))
	var events []entities.UsageEvent
	if err := db.Order("id ASC").Find(&events).Error; err != nil {
		t.Fatalf("load events: %v", err)
	}
	seedOverviewForEvents(t, db, events, now)
	baselineHourly, baselineDaily, baselineHourlyUnavailable, baselineDailyUnavailable := readBucketCosts(t, db)

	settler := NewSettler(SettlerOptions{Store: store, DB: db, Gate: &fakeSettlementGate{}, StaleAfter: 180 * time.Second, Now: func() time.Time { return now }})
	if err := settler.Run(context.Background()); err != nil {
		t.Fatalf("settle: %v", err)
	}
	hourly, daily, hourlyUnavailable, dailyUnavailable := readBucketCosts(t, db)
	if hourly-baselineHourly != -3.0 || daily-baselineDaily != -3.0 {
		t.Fatalf("cost buckets must fall by exactly 3 USD: hourly=%v->%v daily=%v->%v", baselineHourly, hourly, baselineDaily, daily)
	}
	if hourlyUnavailable-baselineHourlyUnavailable != 1 || dailyUnavailable-baselineDailyUnavailable != 1 {
		t.Fatalf("unavailable counts must rise by exactly 1: hourly=%d->%d daily=%d->%d", baselineHourlyUnavailable, hourlyUnavailable, baselineDailyUnavailable, dailyUnavailable)
	}

	if err := settler.Run(context.Background()); err != nil {
		t.Fatalf("repeat settle: %v", err)
	}
	repeatHourly, repeatDaily, repeatHourlyUnavailable, repeatDailyUnavailable := readBucketCosts(t, db)
	if repeatHourly != hourly || repeatDaily != daily || repeatHourlyUnavailable != hourlyUnavailable || repeatDailyUnavailable != dailyUnavailable {
		t.Fatalf("repeat settlement changed buckets: hourly=%v daily=%v unavailable=%d/%d", repeatHourly, repeatDaily, repeatHourlyUnavailable, repeatDailyUnavailable)
	}
}

func TestSettlementPendingToUnknownKeepsUnavailableCount(t *testing.T) {
	db := openSettlementDB(t)
	now := time.Date(2026, 12, 16, 12, 0, 0, 0, time.UTC)
	store := NewSnapshotStore(db)
	items := []byte(`[{"provider":"openai","model":"gpt-denied","status":"denied","allowed":false}]`)
	if err := store.Replace("sha256:fresh", items, now); err != nil {
		t.Fatalf("seed snapshot: %v", err)
	}
	seedSettlementEvent(t, db, "openai", "gpt-denied", CostStatusPending, 0, now.Add(-time.Hour))
	seedSettlementEvent(t, db, "openai", "gpt-absent", CostStatusPending, 0, now.Add(-time.Hour))
	var events []entities.UsageEvent
	if err := db.Order("id ASC").Find(&events).Error; err != nil {
		t.Fatalf("load events: %v", err)
	}
	seedOverviewForEvents(t, db, events, now)
	baselineHourly, baselineDaily, baselineHourlyUnavailable, baselineDailyUnavailable := readBucketCosts(t, db)

	settler := NewSettler(SettlerOptions{Store: store, DB: db, Gate: &fakeSettlementGate{}, StaleAfter: 180 * time.Second, Now: func() time.Time { return now }})
	for pass := 1; pass <= 2; pass++ {
		if err := settler.Run(context.Background()); err != nil {
			t.Fatalf("settle pass %d: %v", pass, err)
		}
		hourly, daily, hourlyUnavailable, dailyUnavailable := readBucketCosts(t, db)
		if hourly != baselineHourly || daily != baselineDaily || hourlyUnavailable != baselineHourlyUnavailable || dailyUnavailable != baselineDailyUnavailable {
			t.Fatalf("settle pass %d changed buckets: hourly=%v->%v daily=%v->%v unavailable=%d->%d/%d->%d", pass, baselineHourly, hourly, baselineDaily, daily, baselineHourlyUnavailable, hourlyUnavailable, baselineDailyUnavailable, dailyUnavailable)
		}
	}
}

func TestSettlementPendingToUnknownAndAllowedZero(t *testing.T) {
	db := openSettlementDB(t)
	now := time.Date(2026, 12, 16, 12, 0, 0, 0, time.UTC)
	store := NewSnapshotStore(db)
	items := []byte(`[
		{"provider":"openai","model":"gpt-denied","status":"denied","allowed":false},
		{"provider":"openai","model":"gpt-free","status":"allowed_zero","allowed":true,"price":{"input":0,"output":0,"reasoning":0,"cached":0,"cache_read":0,"cache_creation":0}}
	]`)
	if err := store.Replace("sha256:fresh", items, now); err != nil {
		t.Fatalf("seed snapshot: %v", err)
	}
	deniedID := seedSettlementEvent(t, db, "openai", "gpt-denied", CostStatusPending, 0, now.Add(-time.Hour))
	freeID := seedSettlementEvent(t, db, "openai", "gpt-free", CostStatusPending, 0, now.Add(-time.Hour))
	missingID := seedSettlementEvent(t, db, "openai", "gpt-absent", CostStatusPending, 0, now.Add(-time.Hour))
	var events []entities.UsageEvent
	if err := db.Order("id ASC").Find(&events).Error; err != nil {
		t.Fatalf("load events: %v", err)
	}
	seedOverviewForEvents(t, db, events, now)

	settler := NewSettler(SettlerOptions{Store: store, DB: db, Gate: &fakeSettlementGate{}, StaleAfter: 180 * time.Second, Now: func() time.Time { return now }})
	if err := settler.Run(context.Background()); err != nil {
		t.Fatalf("settle: %v", err)
	}
	assertEventStatus := func(id int64, wantStatus string, wantMicro *int64, wantAvailable bool) {
		t.Helper()
		var event entities.UsageEvent
		if err := db.First(&event, id).Error; err != nil {
			t.Fatalf("load event %d: %v", id, err)
		}
		if event.CostStatus == nil || *event.CostStatus != wantStatus {
			t.Fatalf("event %d status = %v, want %q", id, event.CostStatus, wantStatus)
		}
		if wantMicro == nil {
			if event.CostMicroUSD != nil {
				t.Fatalf("event %d must carry no amount, got %d", id, *event.CostMicroUSD)
			}
		} else if event.CostMicroUSD == nil || *event.CostMicroUSD != *wantMicro {
			t.Fatalf("event %d micro = %v, want %d", id, event.CostMicroUSD, *wantMicro)
		}
		if event.CostAvailable == nil || *event.CostAvailable != wantAvailable {
			t.Fatalf("event %d available = %v, want %v", id, event.CostAvailable, wantAvailable)
		}
	}
	assertEventStatus(deniedID, CostStatusUnknown, nil, false)
	zero := int64(0)
	assertEventStatus(freeID, CostStatusFinal, &zero, true)
	assertEventStatus(missingID, CostStatusPending, nil, false)
}

func TestCostEngineStatusMatrix(t *testing.T) {
	fixedNow := time.Date(2026, 12, 16, 12, 0, 0, 0, time.UTC)
	cases := []struct {
		name       string
		items      string
		age        time.Duration
		provider   string
		model      string
		wantStatus string
		wantCost   int64
	}{
		{"fresh priced final", `[{"provider":"anthropic","model":"m","status":"priced","allowed":true,"price":{"input":1000000,"output":1000000,"reasoning":0,"cached":0,"cache_read":0,"cache_creation":0}}]`, 0, "anthropic", "m", CostStatusFinal, 1_000_000},
		{"fresh allowed_zero final", `[{"provider":"anthropic","model":"m","status":"allowed_zero","allowed":true,"price":{"input":0,"output":0,"reasoning":0,"cached":0,"cache_read":0,"cache_creation":0}}]`, 0, "anthropic", "m", CostStatusFinal, 0},
		{"fresh denied unknown", `[{"provider":"anthropic","model":"m","status":"denied","allowed":false}]`, 0, "anthropic", "m", CostStatusUnknown, 0},
		{"fresh disabled unknown", `[{"provider":"anthropic","model":"m","status":"disabled","allowed":false}]`, 0, "anthropic", "m", CostStatusUnknown, 0},
		{"fresh absent pending", `[{"provider":"anthropic","model":"other","status":"priced","allowed":true,"price":{"input":1,"output":1,"reasoning":0,"cached":0,"cache_read":0,"cache_creation":0}}]`, 0, "anthropic", "m", CostStatusPending, 0},
		{"stale priced provisional", `[{"provider":"anthropic","model":"m","status":"priced","allowed":true,"price":{"input":1000000,"output":1000000,"reasoning":0,"cached":0,"cache_read":0,"cache_creation":0}}]`, 181 * time.Second, "anthropic", "m", CostStatusProvisional, 1_000_000},
		{"alias priced final", `[{"provider":"","model":"xhigh","status":"priced","allowed":true,"price":{"input":1000000,"output":0,"reasoning":0,"cached":0,"cache_read":0,"cache_creation":0}}]`, 0, "anthropic", "m", CostStatusFinal, 1_000_000},
		{"alias absent pending", `[{"provider":"","model":"m","status":"priced","allowed":true,"price":{"input":1000000,"output":0,"reasoning":0,"cached":0,"cache_read":0,"cache_creation":0}}]`, 0, "anthropic", "m", CostStatusPending, 0},
		{"stale absent pending", `[{"provider":"anthropic","model":"other","status":"priced","allowed":true,"price":{"input":1,"output":1,"reasoning":0,"cached":0,"cache_read":0,"cache_creation":0}}]`, 181 * time.Second, "anthropic", "m", CostStatusPending, 0},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			store := NewSnapshotStore(openSnapshotDatabase(t))
			if err := store.Replace("sha256:rev", []byte(tc.items), fixedNow.Add(-tc.age)); err != nil {
				t.Fatalf("seed snapshot: %v", err)
			}
			engine := NewCostEngine(store, 180*time.Second)
			engine.now = func() time.Time { return fixedNow }
			event := &entities.UsageEvent{Provider: tc.provider, Model: tc.model, InputTokens: 1_000_000}
			if strings.HasPrefix(tc.name, "alias") {
				alias := "xhigh"
				event.ModelAlias = &alias
			}
			cost, status, revision := engine.CostForEvent(event)
			if status != tc.wantStatus || cost != tc.wantCost || revision != "billed-v1:sha256:rev" {
				t.Fatalf("got cost=%d status=%q revision=%q, want cost=%d status=%q", cost, status, revision, tc.wantCost, tc.wantStatus)
			}
		})
	}
}

func TestLocalPairsUnionsPendingFirstAndMainErrorIgnored(t *testing.T) {
	db := openSettlementDB(t)
	now := time.Date(2026, 12, 16, 12, 0, 0, 0, time.UTC)
	seedSettlementEvent(t, db, "openai", "gpt-final", CostStatusFinal, 100, now)
	seedSettlementEvent(t, db, "anthropic", "claude-pending", CostStatusPending, 0, now)
	seedSettlementEvent(t, db, "anthropic", "claude-prov", CostStatusProvisional, 100, now)

	pairs, err := LocalPairs(context.Background(), db, func(context.Context) ([]coworkerupstream.EffectiveBackendPair, error) {
		return nil, context.DeadlineExceeded
	})
	if err != nil {
		t.Fatalf("main source error must be ignored: %v", err)
	}
	if len(pairs) != 3 {
		t.Fatalf("pairs = %v, want 3", pairs)
	}
	if pairs[0].Model != "claude-prov" || pairs[1].Model != "claude-pending" {
		t.Fatalf("pending/provisional pairs must lead, most recent first: %v", pairs)
	}
	mainPairs, err := LocalPairs(context.Background(), db, func(context.Context) ([]coworkerupstream.EffectiveBackendPair, error) {
		return []coworkerupstream.EffectiveBackendPair{{Model: "gemini"}, {Model: "gpt-final", BackendModel: "gpt-final"}}, nil
	})
	if err != nil {
		t.Fatalf("local pairs: %v", err)
	}
	if len(mainPairs) != 4 || mainPairs[3].Model != "gemini" {
		t.Fatalf("main pairs must union with dedupe: %v", mainPairs)
	}
}

func TestLocalPairsOrdersByStatusThenRecencyWithoutOmissions(t *testing.T) {
	db := openSettlementDB(t)
	now := time.Date(2026, 12, 16, 12, 0, 0, 0, time.UTC)
	at := func(minute int) time.Time { return now.Add(time.Duration(minute) * time.Minute) }
	seedSettlementEvent(t, db, "anthropic", "claude-old", CostStatusFinal, 100, at(1))
	seedSettlementEvent(t, db, "openai", "gpt-pending", CostStatusPending, 0, at(2))
	seedSettlementEvent(t, db, "google", "gemini", CostStatusFinal, 100, at(3))
	seedSettlementEvent(t, db, "anthropic", "claude-prov", CostStatusProvisional, 100, at(4))
	seedSettlementEvent(t, db, "anthropic", "claude-old", CostStatusFinal, 100, at(5))
	seedSettlementEvent(t, db, "anthropic", "", CostStatusFinal, 100, at(6))
	seedSettlementEvent(t, db, "openai", "gpt-pending", CostStatusFinal, 100, at(7))
	seedSettlementEvent(t, db, "xai", "grok", CostStatusUnknown, 0, at(8))

	pairs, err := LocalPairs(context.Background(), db, nil)
	if err != nil {
		t.Fatalf("local pairs: %v", err)
	}
	want := []coworkerupstream.EffectiveBackendPair{
		{Model: "gpt-pending", BackendModel: "gpt-pending"},
		{Model: "claude-prov", BackendModel: "claude-prov"},
		{Model: "grok", BackendModel: "grok"},
		{Model: "claude-old", BackendModel: "claude-old"},
		{Model: "gemini", BackendModel: "gemini"},
	}
	if len(pairs) != len(want) {
		t.Fatalf("pairs = %v, want %v: no omissions or repeats", pairs, want)
	}
	for i := range want {
		if pairs[i] != want[i] {
			t.Fatalf("pairs = %v, want %v", pairs, want)
		}
	}
}

// Settlement also reaches events that have moved to the local archive, and the pair of such an event
// is still quoted. The page limit is 1000, so the archive holds more than one page.
func TestSettlementReachesArchivedEvents(t *testing.T) {
	db := openSettlementDB(t)
	now := time.Date(2026, 12, 16, 12, 0, 0, 0, time.UTC)
	const archived = 1003
	for i := range archived {
		seedSettlementEvent(t, db, "anthropic", "claude-test", CostStatusPending, 0, now.AddDate(0, 0, -100).Add(time.Duration(i)*time.Second))
	}
	currentID := seedSettlementEvent(t, db, "openai", "gpt-current", CostStatusFinal, 2_000_000, now.Add(-time.Hour))
	var events []entities.UsageEvent
	if err := db.Order("id ASC").Find(&events).Error; err != nil {
		t.Fatalf("load events: %v", err)
	}
	seedOverviewForEvents(t, db, events, now)
	archiveSettlementEvents(t, db, "id <> ?", currentID)

	pairs, err := LocalPairs(context.Background(), db, nil)
	if err != nil {
		t.Fatalf("local pairs: %v", err)
	}
	if len(pairs) != 2 || pairs[0].Model != "claude-test" {
		t.Fatalf("pairs = %v, want the pending pair of the archived events first", pairs)
	}

	store := NewSnapshotStore(db)
	if err := store.Replace("sha256:fresh", pricedItemsJSON(t, 4_000_000), now); err != nil {
		t.Fatalf("seed snapshot: %v", err)
	}
	baselineHourly, baselineDaily, baselineHourlyUnavailable, baselineDailyUnavailable := readBucketCosts(t, db)
	settler := NewSettler(SettlerOptions{Store: store, DB: db, Gate: &fakeSettlementGate{}, StaleAfter: 180 * time.Second, Now: func() time.Time { return now }})
	for _, run := range []string{"first run", "repeated run"} {
		if err := settler.Run(context.Background()); err != nil {
			t.Fatalf("%s: %v", run, err)
		}
		hourly, daily, hourlyUnavailable, dailyUnavailable := readBucketCosts(t, db)
		if hourly-baselineHourly != 4*archived || daily-baselineDaily != 4*archived {
			t.Fatalf("%s: buckets rose by %v and %v USD, want %d", run, hourly-baselineHourly, daily-baselineDaily, 4*archived)
		}
		if baselineHourlyUnavailable-hourlyUnavailable != archived || baselineDailyUnavailable-dailyUnavailable != archived {
			t.Fatalf("%s: unavailable counts fell by %d and %d, want %d", run, baselineHourlyUnavailable-hourlyUnavailable, baselineDailyUnavailable-dailyUnavailable, archived)
		}
	}
	var final int64
	if err := db.Model(&entities.UsageEventArchive{}).Where("cost_status = ? AND cost_micro_usd = 4000000 AND cost_usd = 4 AND cost_available = 1", CostStatusFinal).Count(&final).Error; err != nil {
		t.Fatalf("count settled archived events: %v", err)
	}
	if final != archived {
		t.Fatalf("%d archived events are final, want %d", final, archived)
	}
}

// After a first copy the archive holds the highest local ids, which must not put old pairs first.
func TestLocalPairsPutsCurrentEventsBeforeArchivedOnes(t *testing.T) {
	db := openSettlementDB(t)
	now := time.Date(2026, 12, 16, 12, 0, 0, 0, time.UTC)
	seedSettlementEvent(t, db, "openai", "gpt-current", CostStatusFinal, 100, now)
	seedSettlementEvent(t, db, "anthropic", "claude-both", CostStatusFinal, 100, now)
	seedSettlementEvent(t, db, "google", "gemini-archived", CostStatusFinal, 100, now.AddDate(0, 0, -100))
	seedSettlementEvent(t, db, "anthropic", "claude-both", CostStatusFinal, 100, now.AddDate(0, 0, -100))
	seedSettlementEvent(t, db, "xai", "grok-archived", CostStatusPending, 0, now.AddDate(0, 0, -100))
	archiveSettlementEvents(t, db, "timestamp < ?", now.AddDate(0, 0, -90))

	pairs, err := LocalPairs(context.Background(), db, nil)
	if err != nil {
		t.Fatalf("local pairs: %v", err)
	}
	want := []coworkerupstream.EffectiveBackendPair{
		{Model: "grok-archived", BackendModel: "grok-archived"},
		{Model: "claude-both", BackendModel: "claude-both"},
		{Model: "gpt-current", BackendModel: "gpt-current"},
		{Model: "gemini-archived", BackendModel: "gemini-archived"},
	}
	if !slices.Equal(pairs, want) {
		t.Fatalf("pairs = %v, want %v", pairs, want)
	}
}

// archiveSettlementEvents moves the matching events to the local archive table unchanged.
func archiveSettlementEvents(t *testing.T, db *gorm.DB, condition string, value any) {
	t.Helper()
	columns := entities.UsageEventStorageColumns
	if err := db.Exec("INSERT INTO usage_events_archive ("+columns+") SELECT "+columns+" FROM usage_events WHERE "+condition, value).Error; err != nil {
		t.Fatalf("copy events to the archive: %v", err)
	}
	if err := db.Exec("DELETE FROM usage_events WHERE "+condition, value).Error; err != nil {
		t.Fatalf("remove archived events: %v", err)
	}
}

func TestLocalPairsGroupByRequestedName(t *testing.T) {
	db := openSettlementDB(t)
	now := time.Date(2026, 12, 16, 12, 0, 0, 0, time.UTC)
	ids := []int64{
		seedSettlementEvent(t, db, "xai", "upstream-archived", CostStatusFinal, 100, now),
		seedSettlementEvent(t, db, "anthropic", "upstream-a", CostStatusFinal, 100, now.Add(time.Second)),
		seedSettlementEvent(t, db, "openai", "upstream-b", CostStatusFinal, 100, now.Add(2*time.Second)),
		seedSettlementEvent(t, db, "openai", "plain", CostStatusFinal, 100, now.Add(3*time.Second)),
	}
	for i, alias := range []string{"low", "xhigh", " xhigh ", "  "} {
		if err := db.Model(&entities.UsageEvent{}).Where("id = ?", ids[i]).Update("model_alias", alias).Error; err != nil {
			t.Fatalf("set alias: %v", err)
		}
	}
	archiveSettlementEvents(t, db, "model = ?", "upstream-archived")

	pairs, err := LocalPairs(context.Background(), db, nil)
	if err != nil {
		t.Fatalf("local pairs: %v", err)
	}
	want := []coworkerupstream.EffectiveBackendPair{{Model: "plain", BackendModel: "plain"}, {Model: "xhigh", BackendModel: "upstream-b"},
		{Model: "xhigh", BackendModel: "upstream-a"}, {Model: "low", BackendModel: "upstream-archived"}}
	if !slices.Equal(pairs, want) {
		t.Fatalf("pairs = %v, want %v", pairs, want)
	}
}

// Settlement reads stored rows through a column list; a missing column would price one handler
// differently from the insert without any error.
func TestSettlementPricesEveryHandlerAsInsertDoes(t *testing.T) {
	db := openSettlementDB(t)
	now := time.Date(2026, 12, 16, 12, 0, 0, 0, time.UTC)
	store := NewSnapshotStore(db)
	rate := `"price":{"input":1000000,"output":3000000,"reasoning":0,"cached":0,"cache_read":7000000,"cache_creation":11000000,"accounting_mode":"input_excludes_cache"},"tiers":[{"kind":"service","service":"priority","price":{"input":13000000,"output":17000000,"reasoning":0,"cached":0,"cache_read":0,"cache_creation":0}}]`
	items := `[{"provider":"","model":"requested","status":"priced","allowed":true,` + rate + `}]`
	if err := store.Replace("sha256:x", []byte(items), now); err != nil {
		t.Fatalf("seed snapshot: %v", err)
	}
	alias := "requested"
	base := entities.UsageEvent{APIGroupKey: "key-a", Model: "upstream", ModelAlias: &alias, ServiceTier: "priority", Timestamp: now.Add(-time.Hour),
		InputTokens: 1000, OutputTokens: 500, ReasoningTokens: 70, CachedTokens: 200, CacheReadTokens: 200, CacheCreationTokens: 30, TotalTokens: 1500}
	engine := NewCostEngine(store, 180*time.Second)
	engine.now = func() time.Time { return now }
	want := map[int64]int64{}
	for _, executor := range []string{"ClaudeExecutor", "GeminiExecutor", "AntigravityExecutor", "CodexExecutor", "KimiExecutor", "OpenAICompatExecutor", ""} {
		event := base
		event.ExecutorType, event.Provider, event.EventKey = executor, "claude", "handler-"+executor
		cost, _, _ := engine.CostForEvent(&event)
		zero, unavailable, pending := 0.0, false, CostStatusPending
		event.CostUSD, event.CostAvailable, event.CostStatus = &zero, &unavailable, &pending
		if err := db.Create(&event).Error; err != nil {
			t.Fatalf("seed event: %v", err)
		}
		want[event.ID] = cost
	}
	var events []entities.UsageEvent
	if err := db.Find(&events).Error; err != nil {
		t.Fatalf("load events: %v", err)
	}
	seedOverviewForEvents(t, db, events, now)
	settler := NewSettler(SettlerOptions{Store: store, DB: db, Gate: &fakeSettlementGate{}, StaleAfter: 180 * time.Second, Now: func() time.Time { return now }})
	if err := settler.Run(context.Background()); err != nil {
		t.Fatalf("settle: %v", err)
	}
	if err := db.Order("id").Find(&events).Error; err != nil {
		t.Fatalf("load events: %v", err)
	}
	for _, event := range events {
		if event.CostMicroUSD == nil || *event.CostMicroUSD != want[event.ID] || event.PricingRevision == nil || *event.PricingRevision != "billed-v1:sha256:x" {
			t.Errorf("executor %q settled %v (%v), insert price %d", event.ExecutorType, event.CostMicroUSD, event.PricingRevision, want[event.ID])
		}
	}
}
