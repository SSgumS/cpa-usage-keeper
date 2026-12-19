package repository

import (
	"testing"
	"time"
)

// Regression: repair memory must scale with distinct touched buckets, not with the number
// of changed events. Repeated events inside one bucket must not grow the set.
func TestRollupRepairSetStaysBoundedUnderManyEventsInOneBucket(t *testing.T) {
	set := NewRollupRepairSet()
	base := time.Date(2026, 12, 18, 10, 15, 0, 0, time.UTC)
	if err := set.AddTimestamp(base); err != nil {
		t.Fatalf("add first timestamp: %v", err)
	}
	single := set.Len()
	if single != 8 {
		t.Fatalf("one timestamp touches %d buckets, want 8 (overview hour/day, latency hour/day, four activity grains)", single)
	}
	for i := 0; i < 100000; i++ {
		if err := set.AddTimestamp(base.Add(time.Duration(i) * time.Nanosecond)); err != nil {
			t.Fatalf("add timestamp %d: %v", i, err)
		}
	}
	if set.Len() != single {
		t.Fatalf("set grew to %d buckets under repeated events in one bucket, want %d", set.Len(), single)
	}
}

// Dedup must hold across the same instant expressed in different zones, because repair
// identities are instants after normalization to the storage zone.
func TestRollupRepairSetDedupsSameInstantInDifferentZones(t *testing.T) {
	utc := time.Date(2026, 12, 18, 10, 15, 0, 0, time.UTC)
	tehran := utc.In(time.FixedZone("IRST", 3*3600+1800))
	set := NewRollupRepairSet()
	if err := set.AddTimestamp(utc); err != nil {
		t.Fatalf("add utc: %v", err)
	}
	first := set.Len()
	if err := set.AddTimestamp(tehran); err != nil {
		t.Fatalf("add tehran: %v", err)
	}
	if set.Len() != first {
		t.Fatalf("same instant in another zone added buckets: %d -> %d", first, set.Len())
	}
}
