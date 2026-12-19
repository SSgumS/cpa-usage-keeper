package coworkersync

import (
	"context"
	"testing"
	"time"

	"cpa-usage-keeper/internal/timeutil"
)

// Guard: an in-window replay must move owner and timestamp to the source values
// while keeping insertion-time cost history untouched.
func TestReplayRewritesOwnerAndTimestampInWindowWithoutRepricing(t *testing.T) {
	sourcePath, sourceDB := createSourceDB(t, false)
	now := time.Now()
	insertSourceEvent(t, sourceDB, "usage_events", 1, now.Add(-5*time.Minute), "claude-3-5-sonnet", "req-1")

	db := openTestCoworkerDB(t)
	cost := &fakeCost{cost: 100, status: "final", revision: "rev-1"}
	scheduler := newTestScheduler(t, sourcePath, db, cost, nil, 100)
	ctx := context.Background()
	if err := scheduler.syncOnce(ctx); err != nil {
		t.Fatalf("first sync: %v", err)
	}

	movedAt := now.Add(-10 * time.Minute)
	if _, err := sourceDB.Exec(`UPDATE usage_events SET api_group_key = 'key-b', timestamp = ? WHERE id = 1`,
		timeutil.FormatStorageTime(movedAt)); err != nil {
		t.Fatalf("move source event owner: %v", err)
	}
	cost.set(999, "final", "rev-2")
	if err := scheduler.syncOnce(ctx); err != nil {
		t.Fatalf("replay sync: %v", err)
	}

	replayed := loadCoworkerEvent(t, db, 1)
	if replayed.APIGroupKey != "key-b" {
		t.Fatalf("replayed api_group_key = %q, want key-b", replayed.APIGroupKey)
	}
	if !replayed.Timestamp.Truncate(time.Second).Equal(movedAt.Truncate(time.Second)) {
		t.Fatalf("replayed timestamp = %v, want %v", replayed.Timestamp, movedAt)
	}
	if replayed.CostMicroUSD == nil || *replayed.CostMicroUSD != 100 || replayed.PricingRevision == nil || *replayed.PricingRevision != "rev-1" {
		t.Fatalf("replay repriced immutable cost: micro=%v revision=%v", replayed.CostMicroUSD, replayed.PricingRevision)
	}
}
