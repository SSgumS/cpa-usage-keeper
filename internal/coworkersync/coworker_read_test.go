package coworkersync

import (
	"context"
	"path/filepath"
	"testing"
	"time"

	"cpa-usage-keeper/internal/config"
	"cpa-usage-keeper/internal/poller"
	"cpa-usage-keeper/internal/pricing"
	"cpa-usage-keeper/internal/repository"
	"cpa-usage-keeper/internal/service"
	servicedto "cpa-usage-keeper/internal/service/dto"
	"gorm.io/gorm"
)

func openCoworkerReadDB(t *testing.T) *gorm.DB {
	t.Helper()
	db, err := repository.OpenDatabase(config.Config{SQLitePath: filepath.Join(t.TempDir(), "coworker.db")})
	if err != nil {
		t.Fatalf("open coworker read database: %v", err)
	}
	t.Cleanup(func() {
		if sqlDB, err := db.DB(); err == nil {
			_ = sqlDB.Close()
		}
	})
	return db
}

func newCoworkerReadService(t *testing.T, db *gorm.DB, recent *repository.UsageRecentEventCache) service.UsageProvider {
	t.Helper()
	snapshot, err := repository.LoadPricingSnapshot(context.Background(), db)
	if err != nil {
		t.Fatalf("load pricing snapshot: %v", err)
	}
	return service.NewUsageServiceWithOptions(db, service.UsageServiceOptions{RecentUsage: recent, PricingCatalog: pricing.NewCatalog(snapshot)})
}

// completeHourWindow is a past hour fully closed before the query, so overview
// totals are served from hourly rollups rather than the raw boundary path.
func completeHourWindow() (time.Time, time.Time) {
	start := time.Now().UTC().Truncate(time.Hour).Add(-3 * time.Hour)
	return start, start.Add(time.Hour)
}

func overviewRequestsForOwner(t *testing.T, svc service.UsageProvider, owner string) int64 {
	t.Helper()
	start, end := completeHourWindow()
	snapshot, err := svc.GetUsageOverview(context.Background(), servicedto.UsageFilter{
		Range: "custom", StartTime: &start, EndTime: &end, EndExclusive: true, OwnerAPIGroupKey: &owner,
	})
	if err != nil {
		t.Fatalf("overview for owner %s: %v", owner, err)
	}
	return snapshot.Usage.TotalRequests
}

func realtimeRequestsForOwner(t *testing.T, svc service.UsageProvider, owner string) int64 {
	t.Helper()
	realtime, err := svc.GetUsageOverviewRealtime(context.Background(), servicedto.UsageFilter{RealtimeWindow: "1h", OwnerAPIGroupKey: &owner})
	if err != nil {
		t.Fatalf("realtime for owner %s: %v", owner, err)
	}
	var total int64
	for _, item := range realtime.CurrentUsage.APIKeys {
		total += item.Requests
	}
	return total
}

// Baseline: rollup-backed overview totals match synced rows once the aggregation
// runner has caught up, before any source-side change.
func TestCoworkerOverviewRollupsMatchSyncedEvents(t *testing.T) {
	sourcePath, sourceDB := createSourceDB(t, false)
	hourStart, _ := completeHourWindow()
	insertSourceEvent(t, sourceDB, "usage_events", 1, hourStart.Add(10*time.Minute), "claude-3-5-sonnet", "req-1")
	insertSourceEvent(t, sourceDB, "usage_events", 2, hourStart.Add(20*time.Minute), "claude-3-5-sonnet", "req-2")
	if _, err := sourceDB.Exec(`UPDATE usage_events SET api_group_key = 'key-a'`); err != nil {
		t.Fatalf("seed owner: %v", err)
	}

	db := openCoworkerReadDB(t)
	runner := poller.NewUsageAggregationRunner(db)
	scheduler := newTestScheduler(t, sourcePath, db, &fakeCost{cost: 100, status: "final", revision: "rev-1"}, runner, 100)
	ctx := context.Background()
	if err := scheduler.syncOnce(ctx); err != nil {
		t.Fatalf("sync: %v", err)
	}
	if _, err := runner.RunOnce(ctx); err != nil {
		t.Fatalf("aggregation: %v", err)
	}

	svc := newCoworkerReadService(t, db, nil)
	if got := overviewRequestsForOwner(t, svc, "key-a"); got != 2 {
		t.Fatalf("overview requests for key-a = %d, want 2", got)
	}
	if got := overviewRequestsForOwner(t, svc, "key-b"); got != 0 {
		t.Fatalf("overview requests for key-b = %d, want 0", got)
	}
}

// Coworker installs do not feed the startup-loaded recent cache from sync, so
// realtime reads must use the database path. This pins that fallback behavior.
func TestCoworkerRealtimeReadsUseDatabaseWithoutRecentCache(t *testing.T) {
	sourcePath, sourceDB := createSourceDB(t, false)
	now := time.Now()
	insertSourceEvent(t, sourceDB, "usage_events", 1, now.Add(-5*time.Minute), "claude-3-5-sonnet", "req-1")
	insertSourceEvent(t, sourceDB, "usage_events", 2, now.Add(-4*time.Minute), "claude-3-5-sonnet", "req-2")
	if _, err := sourceDB.Exec(`UPDATE usage_events SET api_group_key = 'key-a'`); err != nil {
		t.Fatalf("seed owner: %v", err)
	}

	db := openCoworkerReadDB(t)
	runner := poller.NewUsageAggregationRunner(db)
	scheduler := newTestScheduler(t, sourcePath, db, &fakeCost{cost: 100, status: "final", revision: "rev-1"}, runner, 100)
	ctx := context.Background()
	if err := scheduler.syncOnce(ctx); err != nil {
		t.Fatalf("sync: %v", err)
	}
	if _, err := runner.RunOnce(ctx); err != nil {
		t.Fatalf("aggregation: %v", err)
	}

	svc := newCoworkerReadService(t, db, nil)
	if got := realtimeRequestsForOwner(t, svc, "key-a"); got != 2 {
		t.Fatalf("realtime requests for key-a = %d, want 2 from database fallback", got)
	}
}
