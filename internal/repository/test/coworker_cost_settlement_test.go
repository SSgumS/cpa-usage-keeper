package test

import (
	"context"
	"path/filepath"
	"testing"
	"time"

	"cpa-usage-keeper/internal/config"
	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/overview"
	"cpa-usage-keeper/internal/repository"
	"gorm.io/gorm"
)

func openCostSettlementDB(t *testing.T) *gorm.DB {
	t.Helper()
	db, err := repository.OpenDatabase(config.Config{SQLitePath: filepath.Join(t.TempDir(), "cost-settlement.db")})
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

func seedCostSettlementEvent(t *testing.T, db *gorm.DB, key, status string, costUSD float64, at time.Time) int64 {
	t.Helper()
	available := status == "final" || status == "provisional"
	event := entities.UsageEvent{
		EventKey:      key,
		APIGroupKey:   "key-a",
		Provider:      "anthropic",
		Model:         "claude-test",
		Timestamp:     at,
		InputTokens:   1_000_000,
		TotalTokens:   1_000_000,
		CostUSD:       &costUSD,
		CostAvailable: &available,
		CostStatus:    &status,
	}
	if available {
		micro := int64(costUSD * 1_000_000)
		event.CostMicroUSD = &micro
	}
	if err := db.Create(&event).Error; err != nil {
		t.Fatalf("seed event %s: %v", key, err)
	}
	return event.ID
}

func sumCostSettlementBuckets(t *testing.T, db *gorm.DB) (hourlyCost, dailyCost float64, hourlyUnavailable, dailyUnavailable int64) {
	t.Helper()
	var hourly []entities.UsageOverviewHourlyStat
	if err := db.Find(&hourly).Error; err != nil {
		t.Fatalf("load hourly buckets: %v", err)
	}
	for _, row := range hourly {
		hourlyCost += *row.CostUSD
		hourlyUnavailable += *row.UnavailableCostCount
	}
	var daily []entities.UsageOverviewDailyStat
	if err := db.Find(&daily).Error; err != nil {
		t.Fatalf("load daily buckets: %v", err)
	}
	for _, row := range daily {
		dailyCost += *row.CostUSD
		dailyUnavailable += *row.UnavailableCostCount
	}
	return hourlyCost, dailyCost, hourlyUnavailable, dailyUnavailable
}

// Settlement applies the real old-to-new delta of each still-reconcilable row
// to both overview grains exactly once; final rows and replays are no-ops.
// (ref: DL-003)
func TestApplyCoworkerCostSettlementBatchAppliesDeltaOnce(t *testing.T) {
	db := openCostSettlementDB(t)
	now := time.Date(2026, 12, 16, 12, 0, 0, 0, time.UTC)
	provisionalID := seedCostSettlementEvent(t, db, "provisional", "provisional", 3, now.Add(-time.Hour))
	pendingID := seedCostSettlementEvent(t, db, "pending", "pending", 0, now.Add(-2*time.Hour))
	finalID := seedCostSettlementEvent(t, db, "final", "final", 2, now.Add(-3*time.Hour))

	var events []entities.UsageEvent
	if err := db.Order("id ASC").Find(&events).Error; err != nil {
		t.Fatalf("load events: %v", err)
	}
	hourly, daily, maxID, err := overview.BuildRows(events)
	if err != nil {
		t.Fatalf("build overview rows: %v", err)
	}
	if err := repository.ApplyUsageOverviewAggregationPage(context.Background(), db, 0, maxID, hourly, daily, now); err != nil {
		t.Fatalf("apply overview: %v", err)
	}
	baseHourly, baseDaily, baseHourlyUnavailable, baseDailyUnavailable := sumCostSettlementBuckets(t, db)
	if baseHourly != 5 || baseDaily != 5 || baseHourlyUnavailable != 1 || baseDailyUnavailable != 1 {
		t.Fatalf("baseline buckets = %v/%v unavailable %d/%d, want 5/5 and 1/1", baseHourly, baseDaily, baseHourlyUnavailable, baseDailyUnavailable)
	}

	four := int64(4_000_000)
	ten := int64(10_000_000)
	revision := "sha256:fresh"
	batch := []repository.CoworkerCostSettlement{
		{EventID: provisionalID, CostMicroUSD: &four, CostUSD: 4, CostAvailable: true, CostStatus: "final", PricingRevision: &revision},
		{EventID: pendingID, CostStatus: "unknown", PricingRevision: &revision},
		{EventID: finalID, CostMicroUSD: &ten, CostUSD: 10, CostAvailable: true, CostStatus: "final", PricingRevision: &revision},
	}
	for round := 1; round <= 2; round++ {
		if err := repository.ApplyCoworkerCostSettlementBatch(context.Background(), db, batch); err != nil {
			t.Fatalf("settlement round %d: %v", round, err)
		}
		gotHourly, gotDaily, gotHourlyUnavailable, gotDailyUnavailable := sumCostSettlementBuckets(t, db)
		if gotHourly != baseHourly+1 || gotDaily != baseDaily+1 || gotHourlyUnavailable != 1 || gotDailyUnavailable != 1 {
			t.Fatalf("round %d buckets = %v/%v unavailable %d/%d, want +1 USD and unchanged unavailable count", round, gotHourly, gotDaily, gotHourlyUnavailable, gotDailyUnavailable)
		}
	}

	assertRow := func(id int64, wantStatus string, wantUSD float64, wantMicro *int64) {
		t.Helper()
		var row entities.UsageEvent
		if err := db.First(&row, id).Error; err != nil {
			t.Fatalf("load event %d: %v", id, err)
		}
		if row.CostStatus == nil || *row.CostStatus != wantStatus || row.CostUSD == nil || *row.CostUSD != wantUSD {
			t.Fatalf("event %d = status %v usd %v, want %s %v", id, row.CostStatus, row.CostUSD, wantStatus, wantUSD)
		}
		if (wantMicro == nil) != (row.CostMicroUSD == nil) || (wantMicro != nil && *wantMicro != *row.CostMicroUSD) {
			t.Fatalf("event %d micro = %v, want %v", id, row.CostMicroUSD, wantMicro)
		}
	}
	two := int64(2_000_000)
	assertRow(provisionalID, "final", 4, &four)
	assertRow(pendingID, "unknown", 0, nil)
	assertRow(finalID, "final", 2, &two)
}

func TestApplyCoworkerCostSettlementBatchRejectsRepeatedEvent(t *testing.T) {
	db := openCostSettlementDB(t)
	id := seedCostSettlementEvent(t, db, "pending", "pending", 0, time.Date(2026, 12, 16, 11, 0, 0, 0, time.UTC))
	batch := []repository.CoworkerCostSettlement{
		{EventID: id, CostStatus: "unknown"},
		{EventID: id, CostStatus: "unknown"},
	}
	if err := repository.ApplyCoworkerCostSettlementBatch(context.Background(), db, batch); err == nil {
		t.Fatalf("repeated event id in one batch must fail the whole transaction")
	}
	var row entities.UsageEvent
	if err := db.First(&row, id).Error; err != nil {
		t.Fatalf("load event: %v", err)
	}
	if row.CostStatus == nil || *row.CostStatus != "pending" {
		t.Fatalf("rejected batch must leave the row pending, got %v", row.CostStatus)
	}
}
