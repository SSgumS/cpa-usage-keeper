package test

import (
	"bytes"
	"context"
	"testing"
	"time"

	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/repository"

	"gorm.io/gorm"
)

// A coworker copy keeps main's id only in source_event_id and has its own local id. Both the
// batch aggregation and the whole-row bucket repair must sample by the source id, or the
// same bucket holds two different sample sets and the latency route fails.
func TestCoworkerLatencySamplesMatchMainAfterBatchAndBucketRepair(t *testing.T) {
	now := time.Date(2026, 12, 20, 12, 0, 0, 0, time.Local)
	const count = 1500
	mainDB := openTestDatabase(t)
	copyDB := openTestDatabase(t)

	mainEvents := make([]entities.UsageEvent, 0, count)
	copiedEvents := make([]entities.UsageEvent, 0, count)
	for id := int64(1); id <= count; id++ {
		at := now.Add(-time.Duration(id) * time.Second)
		mainEvents = append(mainEvents, validLatencyEvent(id, "group-a", at, 100+id%997, 500+id%1301))
		copied := validLatencyEvent(id+1_000_000, "group-a", at, 100+id%997, 500+id%1301)
		sourceID := id
		copied.SourceEventID = &sourceID
		copiedEvents = append(copiedEvents, copied)
	}
	if _, _, err := repository.InsertUsageEvents(mainDB, mainEvents); err != nil {
		t.Fatalf("seed main events: %v", err)
	}
	if _, _, err := repository.InsertUsageEvents(copyDB, copiedEvents); err != nil {
		t.Fatalf("seed copied events: %v", err)
	}
	ctx := context.Background()
	if err := repository.AggregateUsageLatencyStats(ctx, mainDB, now); err != nil {
		t.Fatalf("aggregate main latency: %v", err)
	}
	if err := repository.AggregateUsageLatencyStats(ctx, copyDB, now); err != nil {
		t.Fatalf("aggregate copied latency: %v", err)
	}
	assertLatencyRowsEqual(t, loadLatencyRowsForTest(t, mainDB), loadLatencyRowsForTest(t, copyDB), "after batch aggregation")

	repairs := repository.NewRollupRepairSet()
	if err := repairs.AddTimestamp(now.Add(-time.Minute)); err != nil {
		t.Fatalf("add repair timestamp: %v", err)
	}
	if err := copyDB.Transaction(func(tx *gorm.DB) error {
		return repository.RepairCoworkerRollupBuckets(ctx, tx, repairs, now)
	}); err != nil {
		t.Fatalf("repair copied bucket: %v", err)
	}
	assertLatencyRowsEqual(t, loadLatencyRowsForTest(t, mainDB), loadLatencyRowsForTest(t, copyDB), "after bucket repair")
}

func loadLatencyRowsForTest(t *testing.T, db *gorm.DB) []entities.UsageLatencyStat {
	t.Helper()
	var rows []entities.UsageLatencyStat
	if err := db.Order("bucket_type asc, bucket_start asc, api_group_key asc").Find(&rows).Error; err != nil {
		t.Fatalf("load latency rows: %v", err)
	}
	return rows
}

func assertLatencyRowsEqual(t *testing.T, want, got []entities.UsageLatencyStat, stage string) {
	t.Helper()
	if len(want) == 0 || len(want) != len(got) {
		t.Fatalf("%s: row counts main=%d copied=%d, want equal and non-zero", stage, len(want), len(got))
	}
	for index := range want {
		if want[index].BucketType != got[index].BucketType || !want[index].BucketStart.Equal(got[index].BucketStart) || want[index].APIGroupKey != got[index].APIGroupKey {
			t.Fatalf("%s: row %d key differs", stage, index)
		}
		if want[index].SampleCount != got[index].SampleCount {
			t.Fatalf("%s: row %d sample count main=%d copied=%d", stage, index, want[index].SampleCount, got[index].SampleCount)
		}
		if !bytes.Equal(want[index].SamplePoints, got[index].SamplePoints) {
			t.Fatalf("%s: row %d (%s) sample points differ between main and coworker copy", stage, index, want[index].BucketType)
		}
	}
}
