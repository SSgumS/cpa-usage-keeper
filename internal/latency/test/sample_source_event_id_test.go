package test

import (
	"bytes"
	"testing"
	"time"

	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/latency"
)

// A coworker copy of a main event keeps main's id only as source_event_id and gets
// its own local id. Sampling must key on the source id, otherwise the copy keeps a
// different subset of the same requests than main keeps.
func TestLatencySamplesKeyOnSourceEventIDWhenPresent(t *testing.T) {
	now := time.Date(2026, 12, 20, 12, 0, 0, 0, time.UTC)
	const count = 1500
	mainEvents := make([]entities.UsageEvent, 0, count)
	copiedEvents := make([]entities.UsageEvent, 0, count)
	for id := int64(1); id <= count; id++ {
		mainEvents = append(mainEvents, latencyTestEvent(id, nil, now, id))
		sourceID := id
		copiedEvents = append(copiedEvents, latencyTestEvent(id+1_000_000, &sourceID, now, id))
	}

	mainRows, err := latency.BuildRows(mainEvents, now)
	if err != nil {
		t.Fatalf("build main rows: %v", err)
	}
	copiedRows, err := latency.BuildRows(copiedEvents, now)
	if err != nil {
		t.Fatalf("build copied rows: %v", err)
	}
	if len(mainRows) != len(copiedRows) || len(mainRows) == 0 {
		t.Fatalf("row counts main=%d copied=%d, want equal and non-zero", len(mainRows), len(copiedRows))
	}
	for index := range mainRows {
		main, copied := mainRows[index], copiedRows[index]
		if main.BucketType != copied.BucketType || !main.BucketStart.Equal(copied.BucketStart) || main.APIGroupKey != copied.APIGroupKey {
			t.Fatalf("row %d key differs: main=%s/%s copied=%s/%s", index, main.BucketType, main.APIGroupKey, copied.BucketType, copied.APIGroupKey)
		}
		if !bytes.Equal(main.SamplePoints, copied.SamplePoints) {
			t.Fatalf("row %d (%s) sample points differ between main and coworker copy", index, main.BucketType)
		}
	}
}

// latencyTestEvent is a generating, successful event whose latency varies with
// the seed so that the sample priority order is not trivially the id order.
func latencyTestEvent(id int64, sourceEventID *int64, at time.Time, seed int64) entities.UsageEvent {
	generate := true
	ttft := 100 + seed%997
	return entities.UsageEvent{
		ID:            id,
		SourceEventID: sourceEventID,
		Timestamp:     at,
		APIGroupKey:   "group-a",
		Model:         "gpt-test",
		Generate:      &generate,
		TTFTMS:        &ttft,
		LatencyMS:     500 + seed%1301,
	}
}
