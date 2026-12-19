package coworkersync

import (
	"context"
	"testing"
	"time"

	"cpa-usage-keeper/internal/poller"
)

// Coworker installs pass no recent cache to reads, so realtime must reflect rows synced
// after startup on the very next read instead of a stale startup projection.
func TestCoworkerRealtimeIncludesRowsSyncedAfterStartup(t *testing.T) {
	sourcePath, sourceDB := createSourceDB(t, false)
	now := time.Now()
	insertSourceEvent(t, sourceDB, "usage_events", 1, now.Add(-5*time.Minute), "claude-3-5-sonnet", "req-1")
	if _, err := sourceDB.Exec(`UPDATE usage_events SET api_group_key = 'key-a'`); err != nil {
		t.Fatalf("seed owner: %v", err)
	}

	db := openCoworkerReadDB(t)
	runner := poller.NewUsageAggregationRunner(db)
	scheduler := newTestScheduler(t, sourcePath, db, &fakeCost{cost: 100, status: "final", revision: "rev-1"}, runner, 100)
	ctx := context.Background()
	if err := scheduler.syncOnce(ctx); err != nil {
		t.Fatalf("first sync: %v", err)
	}
	if _, err := runner.RunOnce(ctx); err != nil {
		t.Fatalf("first aggregation: %v", err)
	}
	svc := newCoworkerReadService(t, db, nil)
	if got := realtimeRequestsForOwner(t, svc, "key-a"); got != 1 {
		t.Fatalf("realtime after first sync = %d, want 1", got)
	}

	insertSourceEvent(t, sourceDB, "usage_events", 2, now.Add(-time.Minute), "claude-3-5-sonnet", "req-2")
	if _, err := sourceDB.Exec(`UPDATE usage_events SET api_group_key = 'key-a' WHERE id = 2`); err != nil {
		t.Fatalf("seed late owner: %v", err)
	}
	if err := scheduler.syncOnce(ctx); err != nil {
		t.Fatalf("incremental sync: %v", err)
	}
	if _, err := runner.RunOnce(ctx); err != nil {
		t.Fatalf("incremental aggregation: %v", err)
	}
	if got := realtimeRequestsForOwner(t, svc, "key-a"); got != 2 {
		t.Fatalf("realtime after incremental sync = %d, want 2 (latest synced row missing)", got)
	}
}
