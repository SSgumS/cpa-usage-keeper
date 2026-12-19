package coworkersync

import (
	"context"
	"database/sql"
	"fmt"
	"testing"
	"time"

	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/poller"
	"cpa-usage-keeper/internal/repository"
	repodto "cpa-usage-keeper/internal/repository/dto"
	"cpa-usage-keeper/internal/service"
	servicedto "cpa-usage-keeper/internal/service/dto"
	"gorm.io/gorm"
)

// rollupReadWindow spans the complete hour with margin on both sides. Latency buckets are
// wall-clock hours in the storage zone, so in half-hour zones such as Asia/Tehran they start
// up to 30 minutes before the UTC-aligned hour that Overview uses, and a window of exactly
// one UTC hour would exclude them. The window ends at the complete hour, so it stays closed.
func rollupReadWindow(hourStart time.Time) (time.Time, time.Time) {
	return hourStart.Add(-2 * time.Hour), hourStart.Add(3 * time.Hour)
}

type ownerRollupTotals struct {
	Overview      int64
	ActivityShort int64
	ActivityDaily int64
	LatencyPoints int64
}

func seedLatencySourceEvent(t *testing.T, sourceDB *sql.DB, id int64, timestamp time.Time, owner string) {
	t.Helper()
	insertSourceEvent(t, sourceDB, "usage_events", id, timestamp, "claude-3-5-sonnet", fmt.Sprintf("req-%d", id))
	if _, err := sourceDB.Exec(`UPDATE usage_events SET api_group_key = ?, generate = 1, ttft_ms = 50, latency_ms = 500 WHERE id = ?`, owner, id); err != nil {
		t.Fatalf("seed latency fields for event %d: %v", id, err)
	}
}

func overviewRequestsBetween(t *testing.T, svc service.UsageProvider, owner string, start, end time.Time) int64 {
	t.Helper()
	snapshot, err := svc.GetUsageOverview(context.Background(), servicedto.UsageFilter{
		Range: "custom", StartTime: &start, EndTime: &end, EndExclusive: true, OwnerAPIGroupKey: &owner,
	})
	if err != nil {
		t.Fatalf("overview for owner %s: %v", owner, err)
	}
	return snapshot.Usage.TotalRequests
}

func activityRequestsForOwner(t *testing.T, db *gorm.DB, owner string, grain entities.UsageActivityGrain) int64 {
	t.Helper()
	var total int64
	if err := db.Model(&entities.UsageActivityStat{}).
		Select("COALESCE(SUM(success_count + failure_count), 0)").
		Where("grain = ? AND api_group_key = ?", grain, owner).
		Scan(&total).Error; err != nil {
		t.Fatalf("sum activity %s for owner %s: %v", grain, owner, err)
	}
	return total
}

func latencyPointsForOwner(t *testing.T, db *gorm.DB, owner string, start, end time.Time) int64 {
	t.Helper()
	record, err := repository.BuildAnalysisLatencyDiagnosticsWithFilter(db, repodto.UsageQueryFilter{
		StartTime: &start, EndTime: &end, APIGroupKey: owner,
	})
	if err != nil {
		t.Fatalf("latency diagnostics for owner %s: %v", owner, err)
	}
	return record.TotalPoints
}

func readOwnerRollupTotals(t *testing.T, db *gorm.DB, svc service.UsageProvider, owner string, start, end time.Time) ownerRollupTotals {
	t.Helper()
	return ownerRollupTotals{
		Overview:      overviewRequestsBetween(t, svc, owner, start, end),
		ActivityShort: activityRequestsForOwner(t, db, owner, entities.UsageActivityGrainShort),
		ActivityDaily: activityRequestsForOwner(t, db, owner, entities.UsageActivityGrainDaily),
		LatencyPoints: latencyPointsForOwner(t, db, owner, start, end),
	}
}

func requireOwnerRollupTotals(t *testing.T, owner string, got, want ownerRollupTotals) {
	t.Helper()
	if got != want {
		t.Fatalf("rollup totals for %s = %+v, want %+v", owner, got, want)
	}
}

// In-window replay: an owner change inside the replay window must reach every rollup
// that counts the row (activity short/daily, latency, overview) without double counting.
func TestCoworkerRollupsFollowInWindowOwnerReplay(t *testing.T) {
	sourcePath, sourceDB := createSourceDB(t, false)
	now := time.Now()
	seedLatencySourceEvent(t, sourceDB, 1, now.Add(-5*time.Minute), "key-a")
	seedLatencySourceEvent(t, sourceDB, 2, now.Add(-4*time.Minute), "key-a")

	db := openCoworkerReadDB(t)
	runner := poller.NewUsageAggregationRunner(db)
	scheduler := newTestScheduler(t, sourcePath, db, &fakeCost{cost: 100, status: "final", revision: "rev-1"}, runner, 100)
	if scheduler.rollupGate == nil {
		t.Fatal("aggregation runner must gate rollup repair")
	}
	ctx := context.Background()
	if err := scheduler.syncOnce(ctx); err != nil {
		t.Fatalf("first sync: %v", err)
	}
	if _, err := runner.RunOnce(ctx); err != nil {
		t.Fatalf("first aggregation: %v", err)
	}
	svc := newCoworkerReadService(t, db, nil)
	windowStart, windowEnd := now.Add(-2*time.Hour), now.Add(2*time.Hour)
	requireOwnerRollupTotals(t, "key-a before replay", readOwnerRollupTotals(t, db, svc, "key-a", windowStart, windowEnd),
		ownerRollupTotals{Overview: 2, ActivityShort: 2, ActivityDaily: 2, LatencyPoints: 2})

	if _, err := sourceDB.Exec(`UPDATE usage_events SET api_group_key = 'key-b' WHERE id = 1`); err != nil {
		t.Fatalf("move owner: %v", err)
	}
	if err := scheduler.syncOnce(ctx); err != nil {
		t.Fatalf("replay sync: %v", err)
	}
	if _, err := runner.RunOnce(ctx); err != nil {
		t.Fatalf("replay aggregation: %v", err)
	}
	requireOwnerRollupTotals(t, "key-a after replay", readOwnerRollupTotals(t, db, svc, "key-a", windowStart, windowEnd),
		ownerRollupTotals{Overview: 1, ActivityShort: 1, ActivityDaily: 1, LatencyPoints: 1})
	requireOwnerRollupTotals(t, "key-b after replay", readOwnerRollupTotals(t, db, svc, "key-b", windowStart, windowEnd),
		ownerRollupTotals{Overview: 1, ActivityShort: 1, ActivityDaily: 1, LatencyPoints: 1})
}

// Complete-hour owner move: replay never re-reads rows older than the overlap window, so the
// move reaches the coworker copy through reconcile. Hour-bucket rollups must follow it.
func TestCoworkerRollupsFollowReconcileOwnerMoveInCompleteHour(t *testing.T) {
	sourcePath, sourceDB := createSourceDB(t, false)
	hourStart, _ := completeHourWindow()
	readStart, readEnd := rollupReadWindow(hourStart)
	seedLatencySourceEvent(t, sourceDB, 1, hourStart.Add(10*time.Minute), "key-a")
	seedLatencySourceEvent(t, sourceDB, 2, hourStart.Add(20*time.Minute), "key-a")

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
	requireOwnerRollupTotals(t, "key-a before move", readOwnerRollupTotals(t, db, svc, "key-a", readStart, readEnd),
		ownerRollupTotals{Overview: 2, ActivityShort: 2, ActivityDaily: 2, LatencyPoints: 2})

	if _, err := sourceDB.Exec(`UPDATE usage_events SET api_group_key = 'key-b' WHERE id = 1`); err != nil {
		t.Fatalf("move owner: %v", err)
	}
	forceCoworkerReconcile(t, db, scheduler)
	if _, err := runner.RunOnce(ctx); err != nil {
		t.Fatalf("post-reconcile aggregation: %v", err)
	}
	requireOwnerRollupTotals(t, "key-a after move", readOwnerRollupTotals(t, db, svc, "key-a", readStart, readEnd),
		ownerRollupTotals{Overview: 1, ActivityShort: 1, ActivityDaily: 1, LatencyPoints: 1})
	requireOwnerRollupTotals(t, "key-b after move", readOwnerRollupTotals(t, db, svc, "key-b", readStart, readEnd),
		ownerRollupTotals{Overview: 1, ActivityShort: 1, ActivityDaily: 1, LatencyPoints: 1})
}

// Complete-hour deletion: a row removed at the source is a phantom until reconcile; its
// contribution must leave every rollup that counted it.
func TestCoworkerRollupsDropDeletedRowsAfterReconcile(t *testing.T) {
	sourcePath, sourceDB := createSourceDB(t, false)
	hourStart, _ := completeHourWindow()
	readStart, readEnd := rollupReadWindow(hourStart)
	seedLatencySourceEvent(t, sourceDB, 1, hourStart.Add(10*time.Minute), "key-b")
	seedLatencySourceEvent(t, sourceDB, 2, hourStart.Add(20*time.Minute), "key-b")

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
	requireOwnerRollupTotals(t, "key-b before delete", readOwnerRollupTotals(t, db, svc, "key-b", readStart, readEnd),
		ownerRollupTotals{Overview: 2, ActivityShort: 2, ActivityDaily: 2, LatencyPoints: 2})

	if _, err := sourceDB.Exec(`DELETE FROM usage_events WHERE id = 1`); err != nil {
		t.Fatalf("delete source event: %v", err)
	}
	forceCoworkerReconcile(t, db, scheduler)
	if _, err := runner.RunOnce(ctx); err != nil {
		t.Fatalf("post-reconcile aggregation: %v", err)
	}
	if got := countCoworkerEvents(t, db); got != 1 {
		t.Fatalf("coworker event rows after reconcile = %d, want 1", got)
	}
	requireOwnerRollupTotals(t, "key-b after delete", readOwnerRollupTotals(t, db, svc, "key-b", readStart, readEnd),
		ownerRollupTotals{Overview: 1, ActivityShort: 1, ActivityDaily: 1, LatencyPoints: 1})
}

// Archive lane: a counted row moved to the source archive must keep contributing when a later
// correction rebuilds the same bucket, so the repair reads the archive lane as well as the hot table.
func TestCoworkerRollupsKeepArchivedRowsWhenRepairingSameBucket(t *testing.T) {
	sourcePath, sourceDB := createSourceDB(t, true)
	hourStart, _ := completeHourWindow()
	readStart, readEnd := rollupReadWindow(hourStart)
	seedLatencySourceEvent(t, sourceDB, 1, hourStart.Add(10*time.Minute), "key-a")
	seedLatencySourceEvent(t, sourceDB, 2, hourStart.Add(20*time.Minute), "key-a")

	db := openCoworkerReadDB(t)
	runner := poller.NewUsageAggregationRunner(db)
	// fakeCost reports micro-dollars, so each event costs exactly 1 USD.
	scheduler := newTestScheduler(t, sourcePath, db, &fakeCost{cost: 1_000_000, status: "final", revision: "rev-1"}, runner, 100)
	ctx := context.Background()
	if err := scheduler.syncOnce(ctx); err != nil {
		t.Fatalf("first sync: %v", err)
	}
	if _, err := runner.RunOnce(ctx); err != nil {
		t.Fatalf("first aggregation: %v", err)
	}
	svc := newCoworkerReadService(t, db, nil)
	requireOwnerRollupTotals(t, "key-a before archive", readOwnerRollupTotals(t, db, svc, "key-a", readStart, readEnd),
		ownerRollupTotals{Overview: 2, ActivityShort: 2, ActivityDaily: 2, LatencyPoints: 2})

	archiveCoworkerEvent(t, db, 1)
	if _, err := sourceDB.Exec(`UPDATE usage_events SET api_group_key = 'key-b' WHERE id = 2`); err != nil {
		t.Fatalf("move owner of event 2: %v", err)
	}
	forceCoworkerReconcile(t, db, scheduler)
	if _, err := runner.RunOnce(ctx); err != nil {
		t.Fatalf("post-reconcile aggregation: %v", err)
	}

	var archivedRows int64
	if err := db.Table("usage_events_archive").Where("source_event_id = ?", 1).Count(&archivedRows).Error; err != nil {
		t.Fatalf("count archived coworker rows: %v", err)
	}
	if archivedRows != 1 {
		t.Fatalf("coworker archive rows for source event 1 = %d, want 1", archivedRows)
	}
	requireOwnerRollupTotals(t, "key-a after correction", readOwnerRollupTotals(t, db, svc, "key-a", readStart, readEnd),
		ownerRollupTotals{Overview: 1, ActivityShort: 1, ActivityDaily: 1, LatencyPoints: 1})
	requireOwnerRollupTotals(t, "key-b after correction", readOwnerRollupTotals(t, db, svc, "key-b", readStart, readEnd),
		ownerRollupTotals{Overview: 1, ActivityShort: 1, ActivityDaily: 1, LatencyPoints: 1})
	for owner, want := range map[string]float64{"key-a": 1, "key-b": 1} {
		var cost float64
		if err := db.Model(&entities.UsageOverviewHourlyStat{}).Select("COALESCE(SUM(cost_usd), 0)").Where("api_group_key = ?", owner).Scan(&cost).Error; err != nil {
			t.Fatalf("sum overview cost for %s: %v", owner, err)
		}
		if cost != want {
			t.Fatalf("overview cost for %s = %v, want %v", owner, cost, want)
		}
	}
}

// archiveCoworkerEvent moves one hot coworker row into the local archive with its ID intact,
// the same shape the retention archive produces for rows every aggregation has already counted.
func archiveCoworkerEvent(t *testing.T, db *gorm.DB, id int64) {
	t.Helper()
	columns := entities.UsageEventStorageColumns
	if err := db.Exec(fmt.Sprintf(`INSERT INTO usage_events_archive (%[1]s) SELECT %[1]s FROM usage_events WHERE id = ?`, columns), id).Error; err != nil {
		t.Fatalf("copy event %d to local archive: %v", id, err)
	}
	if err := db.Exec(`DELETE FROM usage_events WHERE id = ?`, id).Error; err != nil {
		t.Fatalf("remove event %d from local hot lane: %v", id, err)
	}
}

// forceCoworkerReconcile marks the adapter version stale so the next reconcile replaces
// every lane from a staged snapshot, the same path a real adapter upgrade takes.
func forceCoworkerReconcile(t *testing.T, db *gorm.DB, scheduler *Scheduler) {
	t.Helper()
	if err := db.Exec(`UPDATE coworker_sync_state SET adapter_version = '2025-01-01.retired'`).Error; err != nil {
		t.Fatalf("force reconcile: %v", err)
	}
	if err := scheduler.reconcileAffectedTables(context.Background()); err != nil {
		t.Fatalf("reconcile: %v", err)
	}
}
