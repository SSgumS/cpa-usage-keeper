package test

import (
	"testing"
	"time"

	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/repository"
	repodto "cpa-usage-keeper/internal/repository/dto"
)

// Coverage must count exactly the rows the overview counts at fractional
// boundaries, in both the inclusive and the exclusive end contract.
func TestCostCoverageMatchesOverviewAtFractionalBoundaries(t *testing.T) {
	db := openAPITestDatabase(t)
	if err := db.AutoMigrate(&entities.UsageEvent{}, &entities.UsageEventArchive{}); err != nil {
		t.Fatalf("migrate: %v", err)
	}
	owner := "owner-boundary"
	base := time.Date(2026, 12, 18, 10, 0, 0, 0, time.UTC)
	offsets := []time.Duration{-time.Millisecond, 0, 500 * time.Millisecond, 999 * time.Millisecond, time.Second}
	costUSD, available, status := 0.0, false, "unknown"
	for index, offset := range offsets {
		event := entities.UsageEvent{
			ID: int64(index + 1), Timestamp: base.Add(offset), APIGroupKey: owner, Model: "m-boundary",
			ResponseModel: "m-boundary", Provider: "anthropic", Endpoint: "/v1/messages", AuthType: "api_key",
			RequestID: "req-boundary", SessionID: "sess-boundary", AuthIndex: "idx-boundary", TotalTokens: 1,
			CostUSD: &costUSD, CostAvailable: &available, CostStatus: &status,
		}
		if err := db.Create(&event).Error; err != nil {
			t.Fatalf("seed boundary event %d: %v", event.ID, err)
		}
	}
	// Archive one fractional row so the hot-plus-archive union is exercised at the edge.
	if err := db.Exec(`INSERT INTO usage_events_archive SELECT * FROM usage_events WHERE id = 3`).Error; err != nil {
		t.Fatalf("archive boundary event: %v", err)
	}
	if err := db.Exec(`DELETE FROM usage_events WHERE id = 3`).Error; err != nil {
		t.Fatalf("delete archived boundary event: %v", err)
	}

	start, end := base, base.Add(time.Second)
	now := base.Add(time.Hour)
	for _, exclusive := range []bool{false, true} {
		coverage, err := repository.CountUsageEventCostCoverage(db, repodto.UsageQueryFilter{
			APIGroupKey: owner, StartTime: &start, EndTime: &end, EndExclusive: exclusive,
		})
		if err != nil {
			t.Fatalf("coverage exclusive=%v: %v", exclusive, err)
		}
		overview, err := repository.BuildUsageOverviewWithFilterAndRecentCache(db, repodto.UsageQueryFilter{
			Range: "custom", StartTime: &start, EndTime: &end, EndExclusive: exclusive, APIGroupKey: owner, IncludeArchive: true, QueryNow: &now,
		}, nil)
		if err != nil {
			t.Fatalf("overview exclusive=%v: %v", exclusive, err)
		}
		want := int64(4)
		if exclusive {
			want = 3
		}
		if coverage.Requests != want {
			t.Fatalf("exclusive=%v coverage requests = %d, want %d", exclusive, coverage.Requests, want)
		}
		if overview.Usage.TotalRequests != coverage.Requests {
			t.Fatalf("exclusive=%v overview requests = %d, coverage = %d; must agree", exclusive, overview.Usage.TotalRequests, coverage.Requests)
		}
	}
}
