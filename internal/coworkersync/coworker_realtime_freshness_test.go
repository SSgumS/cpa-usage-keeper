package coworkersync

import (
	"context"
	"reflect"
	"testing"
	"time"

	"cpa-usage-keeper/internal/poller"
	"cpa-usage-keeper/internal/repository"
	"cpa-usage-keeper/internal/service"
	servicedto "cpa-usage-keeper/internal/service/dto"
	"gorm.io/gorm"
)

// newCachedReadScheduler wires the shared recent cache as the app does: every
// successful round reloads its events and its credential health.
func newCachedReadScheduler(t *testing.T, sourcePath string, db *gorm.DB, runner *poller.UsageAggregationRunner) (*Scheduler, *repository.UsageRecentEventCache) {
	t.Helper()
	cache, err := repository.NewUsageRecentEventCache(db, repository.UsageRecentEventCacheOptions{})
	if err != nil {
		t.Fatalf("open recent cache: %v", err)
	}
	t.Cleanup(cache.Close)
	reader, err := OpenSourceReadOnly(sourcePath)
	if err != nil {
		t.Fatalf("open source read-only: %v", err)
	}
	t.Cleanup(func() { reader.Close() })
	return NewScheduler(reader, db, &fakeCost{cost: 100, status: "final", revision: "rev-1"}, runner, SchedulerOptions{
		Interval: time.Minute, ReadOverlap: 30 * time.Minute, StaleAfter: 15 * time.Minute, PageSize: 100, WorkDir: t.TempDir(),
		AfterRound: func() {
			if err := cache.ReloadStoredCostEvents(context.Background(), db); err != nil {
				t.Errorf("reload recent events: %v", err)
			}
			if err := cache.ReloadCredentialHealth(db); err != nil {
				t.Errorf("reload credential health: %v", err)
			}
		},
	}), cache
}

func realtimeModelSpeed(t *testing.T, svc service.UsageProvider) servicedto.RealtimeModelSpeed {
	t.Helper()
	realtime, err := svc.GetUsageOverviewRealtime(context.Background(), servicedto.UsageFilter{RealtimeWindow: "1h"})
	if err != nil {
		t.Fatalf("realtime: %v", err)
	}
	return realtime.ModelSpeed
}

func TestCoworkerRealtimeModelSpeedStaysEqualOverRepeatedRounds(t *testing.T) {
	sourcePath, sourceDB := createSourceDB(t, false)
	now := time.Now()
	insertSourceEvent(t, sourceDB, "usage_events", 1, now.Add(-5*time.Minute), "claude-3-5-sonnet", "req-1")
	insertSourceEvent(t, sourceDB, "usage_events", 2, now.Add(-4*time.Minute), "claude-3-5-sonnet", "req-2")
	db := openCoworkerReadDB(t)
	scheduler, cache := newCachedReadScheduler(t, sourcePath, db, poller.NewUsageAggregationRunner(db))
	svc := newCoworkerReadService(t, db, cache)

	if err := scheduler.runRound(context.Background()); err != nil {
		t.Fatalf("first round: %v", err)
	}
	first := realtimeModelSpeed(t, svc)
	if !first.Available || len(first.Series) != 1 || first.Series[0].SpeedSampleCount != 2 {
		t.Fatalf("model speed after a round = %+v, want one model with 2 samples", first)
	}
	if err := scheduler.runRound(context.Background()); err != nil {
		t.Fatalf("second round: %v", err)
	}
	if second := realtimeModelSpeed(t, svc); !second.Available || !reflect.DeepEqual(first.Series, second.Series) {
		t.Fatalf("model speed changed over the same events: %+v, then %+v", first.Series, second.Series)
	}
}

func TestCoworkerCredentialHealthFollowsEachRound(t *testing.T) {
	sourcePath, sourceDB := createSourceDB(t, false)
	now := time.Now()
	insertSourceEvent(t, sourceDB, "usage_events", 1, now.Add(-2*time.Hour), "claude-3-5-sonnet", "req-1")
	db := openCoworkerReadDB(t)
	scheduler, cache := newCachedReadScheduler(t, sourcePath, db, poller.NewUsageAggregationRunner(db))
	health := func() (int64, int64) {
		t.Helper()
		var stored struct{ AuthType, AuthIndex string }
		if err := db.Table("usage_events").Select("auth_type, auth_index").Limit(1).Scan(&stored).Error; err != nil {
			t.Fatalf("load credential of the synced event: %v", err)
		}
		snapshot, ok := cache.CredentialHealth(stored.AuthType, stored.AuthIndex, time.Now())
		if !ok {
			t.Fatal("credential health is unavailable")
		}
		return snapshot.TotalSuccess, snapshot.TotalFailure
	}

	if err := scheduler.runRound(context.Background()); err != nil {
		t.Fatalf("first round: %v", err)
	}
	if success, failure := health(); success != 1 || failure != 0 {
		t.Fatalf("health after first round = %d/%d, want 1/0", success, failure)
	}
	insertSourceEvent(t, sourceDB, "usage_events", 2, now.Add(-time.Minute), "claude-3-5-sonnet", "req-2")
	if _, err := sourceDB.Exec(`UPDATE usage_events SET failed = 1 WHERE id = 2`); err != nil {
		t.Fatalf("mark failed: %v", err)
	}
	for round := 0; round < 2; round++ {
		if err := scheduler.runRound(context.Background()); err != nil {
			t.Fatalf("later round: %v", err)
		}
		if success, failure := health(); success != 1 || failure != 1 {
			t.Fatalf("health after a later round = %d/%d, want 1/1", success, failure)
		}
	}
}

// Each round reloads the recent cache, so realtime must reflect rows synced after
// startup on the very next read instead of a stale startup projection.
func TestCoworkerRealtimeIncludesRowsSyncedAfterStartup(t *testing.T) {
	sourcePath, sourceDB := createSourceDB(t, false)
	now := time.Now()
	insertSourceEvent(t, sourceDB, "usage_events", 1, now.Add(-5*time.Minute), "claude-3-5-sonnet", "req-1")
	if _, err := sourceDB.Exec(`UPDATE usage_events SET api_group_key = 'key-a'`); err != nil {
		t.Fatalf("seed owner: %v", err)
	}

	db := openCoworkerReadDB(t)
	runner := poller.NewUsageAggregationRunner(db)
	scheduler, cache := newCachedReadScheduler(t, sourcePath, db, runner)
	ctx := context.Background()
	if err := scheduler.runRound(ctx); err != nil {
		t.Fatalf("first sync: %v", err)
	}
	if _, err := runner.RunOnce(ctx); err != nil {
		t.Fatalf("first aggregation: %v", err)
	}
	svc := newCoworkerReadService(t, db, cache)
	if got := realtimeRequestsForOwner(t, svc, "key-a"); got != 1 {
		t.Fatalf("realtime after first sync = %d, want 1", got)
	}

	insertSourceEvent(t, sourceDB, "usage_events", 2, now.Add(-time.Minute), "claude-3-5-sonnet", "req-2")
	if _, err := sourceDB.Exec(`UPDATE usage_events SET api_group_key = 'key-a' WHERE id = 2`); err != nil {
		t.Fatalf("seed late owner: %v", err)
	}
	if err := scheduler.runRound(ctx); err != nil {
		t.Fatalf("incremental sync: %v", err)
	}
	if _, err := runner.RunOnce(ctx); err != nil {
		t.Fatalf("incremental aggregation: %v", err)
	}
	if got := realtimeRequestsForOwner(t, svc, "key-a"); got != 2 {
		t.Fatalf("realtime after incremental sync = %d, want 2 (latest synced row missing)", got)
	}
}
