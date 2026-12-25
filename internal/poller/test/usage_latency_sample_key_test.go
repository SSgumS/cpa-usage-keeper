package poller_test

import (
	"bytes"
	"context"
	"fmt"
	"testing"
	"time"

	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/poller"
	"cpa-usage-keeper/internal/repository"

	"gorm.io/gorm"
)

// A fresh coworker database has all three cursors equal, so the runner's shared turn builds the
// latency rows. The copy keeps main's id only in source_event_id, and its latency samples must
// keep main's ids, or the same bucket holds different requests on the two instances.
func TestUsageAggregationRunnerSharedTurnSamplesLatencyBySourceEventID(t *testing.T) {
	now := time.Date(2026, 7, 26, 12, 30, 0, 0, time.UTC)
	mainDB := openUsageAggregationRunnerDatabase(t)
	copyDB := openUsageAggregationRunnerDatabase(t)
	if _, _, err := repository.InsertUsageEvents(mainDB, latencyRunnerEvents(now, false)); err != nil {
		t.Fatalf("insert main events: %v", err)
	}
	if _, _, err := repository.InsertUsageEvents(copyDB, latencyRunnerEvents(now, true)); err != nil {
		t.Fatalf("insert copied events: %v", err)
	}

	for _, db := range []*gorm.DB{mainDB, copyDB} {
		runner := newUsageAggregationRunnerAt(db, now, 10*time.Millisecond)
		result, err := runner.RunOnce(context.Background())
		if err != nil {
			t.Fatalf("run shared rollups turn: %v", err)
		}
		if result.Kind != poller.UsageAggregationKindRollups || !result.Processed {
			t.Fatalf("expected the shared rollups turn to process the page, got %+v", result)
		}
		var maxID int64
		if err := db.Model(&entities.UsageEvent{}).Select("COALESCE(MAX(id), 0)").Scan(&maxID).Error; err != nil {
			t.Fatalf("read max event id: %v", err)
		}
		assertUsageAggregationCheckpointValue(t, db, entities.UsageAggregationCheckpointLatency, maxID)
	}

	mainRows := loadLatencyRowsForRunnerTest(t, mainDB)
	copyRows := loadLatencyRowsForRunnerTest(t, copyDB)
	if len(mainRows) == 0 || len(mainRows) != len(copyRows) {
		t.Fatalf("latency row counts main=%d copied=%d, want equal and non-zero", len(mainRows), len(copyRows))
	}
	for index := range mainRows {
		if mainRows[index].BucketType != copyRows[index].BucketType || !mainRows[index].BucketStart.Equal(copyRows[index].BucketStart) {
			t.Fatalf("latency row %d key differs", index)
		}
		if !bytes.Equal(mainRows[index].SamplePoints, copyRows[index].SamplePoints) {
			t.Fatalf("latency row %d (%s) sample points differ between main and the coworker copy", index, mainRows[index].BucketType)
		}
	}
}

// latencyRunnerEvents returns three generating events. The copy uses ids offset from main's and
// keeps main's id in source_event_id, as the coworker sync does.
func latencyRunnerEvents(now time.Time, copied bool) []entities.UsageEvent {
	generate := true
	events := make([]entities.UsageEvent, 0, 3)
	for index := int64(1); index <= 3; index++ {
		ttftMS := 100 + index*7
		event := entities.UsageEvent{
			ID:          index,
			EventKey:    fmt.Sprintf("latency-sample-%d", index),
			APIGroupKey: "provider-a",
			Model:       "model-a",
			Timestamp:   now.Add(-time.Duration(index) * time.Minute),
			Generate:    &generate,
			TTFTMS:      &ttftMS,
			LatencyMS:   900 + index*11,
			TotalTokens: 10,
		}
		if copied {
			sourceID := index
			event.ID = index + 1000
			event.SourceEventID = &sourceID
		}
		events = append(events, event)
	}
	return priceRunnerFixtureEvents(events)
}

func loadLatencyRowsForRunnerTest(t *testing.T, db *gorm.DB) []entities.UsageLatencyStat {
	t.Helper()
	var rows []entities.UsageLatencyStat
	if err := db.Order("bucket_type asc, bucket_start asc, api_group_key asc").Find(&rows).Error; err != nil {
		t.Fatalf("load latency rows: %v", err)
	}
	return rows
}
