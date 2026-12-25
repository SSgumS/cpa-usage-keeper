package app

import (
	"context"
	"path/filepath"
	"reflect"
	"testing"
	"time"

	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/poller"
	"cpa-usage-keeper/internal/repository"
	"gorm.io/gorm"
)

// The reset clears latency rows sampled by local id once, then the aggregation rebuilds them by
// source id. A later start must not clear them again.
func TestResetCoworkerLatencySamplesRunsOnceAndRebuildsFromSourceIDs(t *testing.T) {
	ctx := context.Background()
	db := openCoworkerPseudonymTestDB(t, filepath.Join(t.TempDir(), "coworker.db"))
	now := time.Date(2026, 12, 20, 12, 0, 0, 0, time.Local)
	generate := true
	events := make([]entities.UsageEvent, 0, 3)
	for index := int64(1); index <= 3; index++ {
		ttft := 100 * index
		sourceID := index
		events = append(events, entities.UsageEvent{
			ID:            1000 + index,
			SourceEventID: &sourceID,
			APIGroupKey:   "group-a",
			Timestamp:     now.Add(-time.Duration(index) * time.Minute),
			Generate:      &generate,
			TTFTMS:        &ttft,
			LatencyMS:     500 + index,
		})
	}
	if _, _, err := repository.InsertUsageEvents(db, events); err != nil {
		t.Fatalf("seed coworker events: %v", err)
	}
	if err := repository.AggregateUsageLatencyStats(ctx, db, now); err != nil {
		t.Fatalf("aggregate before reset: %v", err)
	}

	if err := resetCoworkerLatencySamples(ctx, db); err != nil {
		t.Fatalf("first reset: %v", err)
	}
	assertLatencyStatsCount(t, db, 0)
	checkpoints, err := repository.LoadUsageAggregationCheckpointSnapshot(ctx, db)
	if err != nil {
		t.Fatalf("load checkpoints: %v", err)
	}
	if checkpoints.LatencyCursor != 0 {
		t.Fatalf("latency cursor after reset = %d, want 0", checkpoints.LatencyCursor)
	}
	if _, found, err := repository.GetAppSetting(ctx, db, coworkerLatencySampleKeySetting); err != nil || !found {
		t.Fatalf("reset marker missing: found=%v err=%v", found, err)
	}

	if err := repository.AggregateUsageLatencyStats(ctx, db, now); err != nil {
		t.Fatalf("aggregate after reset: %v", err)
	}
	rebuilt := countLatencyStats(t, db)
	if rebuilt == 0 {
		t.Fatalf("latency rows were not rebuilt after reset")
	}

	if err := resetCoworkerLatencySamples(ctx, db); err != nil {
		t.Fatalf("second start reset: %v", err)
	}
	if got := countLatencyStats(t, db); got != rebuilt {
		t.Fatalf("second start changed latency rows from %d to %d, want no reset", rebuilt, got)
	}
}

// An upgraded database can need the latency rebuild and hold events with the archive label at the same
// start. The labelled events must stay readable until the rebuild has counted them.
func TestLatencyRebuildFinishesBeforeArchivedEventsMove(t *testing.T) {
	ctx := context.Background()
	now := time.Now().Truncate(time.Second)
	rebuild := func(name string, labelled bool) []entities.UsageLatencyStat {
		db := openCoworkerPseudonymTestDB(t, filepath.Join(t.TempDir(), name))
		events := make([]entities.UsageEvent, 0, 6)
		for index := int64(1); index <= 6; index++ {
			ttft, sourceID, generate, cost, available := 100*index, index, true, 0.5, true
			event := entities.UsageEvent{
				ID: 1000 + index, SourceEventID: &sourceID, SourceTable: "usage_events", APIGroupKey: "group-a",
				Timestamp: now.Add(-time.Duration(index) * time.Minute), Generate: &generate, TTFTMS: &ttft, LatencyMS: 500 + index,
				CostUSD: &cost, CostAvailable: &available,
			}
			if labelled && index%2 == 0 {
				event.SourceTable = "usage_events_archive"
			}
			events = append(events, event)
		}
		if _, _, err := repository.InsertUsageEvents(db, events); err != nil {
			t.Fatalf("seed events: %v", err)
		}
		if _, err := poller.NewUsageAggregationRunner(db).RunOnce(ctx); err != nil {
			t.Fatalf("aggregate before the upgrade: %v", err)
		}
		if err := resetCoworkerLatencySamples(ctx, db); err != nil {
			t.Fatalf("reset latency: %v", err)
		}
		move, err := repository.MoveCoworkerEventsToArchive(ctx, db)
		if err != nil || move.Moved != 0 || move.Waiting != labelled {
			t.Fatalf("move before the rebuild = %+v (%v), want nothing moved", move, err)
		}
		runner := poller.NewUsageAggregationRunner(db)
		if _, err := runner.RunOnce(ctx); err != nil {
			t.Fatalf("rebuild latency: %v", err)
		}
		if move, err = repository.MoveCoworkerEventsToArchive(ctx, db); err != nil || (move.Moved == 3) != labelled || move.Waiting {
			t.Fatalf("move after the rebuild = %+v (%v)", move, err)
		}
		if _, err := runner.RunOnce(ctx); err != nil {
			t.Fatalf("aggregate after the move: %v", err)
		}
		var rows []entities.UsageLatencyStat
		if err := db.Order("id ASC").Find(&rows).Error; err != nil {
			t.Fatalf("load latency rows: %v", err)
		}
		for index := range rows {
			rows[index].CreatedAt, rows[index].UpdatedAt = time.Time{}, time.Time{}
		}
		return rows
	}
	want := rebuild("current.db", false)
	if len(want) == 0 {
		t.Fatalf("no latency rows to compare")
	}
	if got := rebuild("archived.db", true); !reflect.DeepEqual(want, got) {
		t.Fatalf("latency rows of a database with archived events differ")
	}
}

func assertLatencyStatsCount(t *testing.T, db *gorm.DB, want int64) {
	t.Helper()
	if got := countLatencyStats(t, db); got != want {
		t.Fatalf("latency rows = %d, want %d", got, want)
	}
}

func countLatencyStats(t *testing.T, db *gorm.DB) int64 {
	t.Helper()
	var count int64
	if err := db.Model(&entities.UsageLatencyStat{}).Count(&count).Error; err != nil {
		t.Fatalf("count latency rows: %v", err)
	}
	return count
}
