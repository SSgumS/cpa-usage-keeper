package app

import (
	"fmt"
	"testing"
	"time"

	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/repository"
	"cpa-usage-keeper/internal/service"
)

// After a successful sync round, the cached credential health is reloaded and live streams wake.
func TestRefreshCoworkerReadStateReloadsHealthAndWakesLiveStreams(t *testing.T) {
	db := openCoworkerPseudonymTestDB(t, t.TempDir()+"/read-state.db")
	base := time.Date(2026, 9, 23, 12, 0, 0, 0, time.UTC)
	cache, err := repository.NewUsageRecentEventCache(db, repository.UsageRecentEventCacheOptions{Now: func() time.Time { return base }})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(cache.Close)
	live := service.NewUsageEventsNotifier()
	signal, unsubscribe := live.Subscribe()
	t.Cleanup(unsubscribe)

	// Priced events, as a synced round stores them; the recent-event reload rejects incomplete fees.
	costUSD, costAvailable := 0.5, true
	for index := 0; index < 2; index++ {
		event := entities.UsageEvent{EventKey: fmt.Sprintf("round-%d", index), APIGroupKey: "key", Model: "model", AuthType: "oauth", AuthIndex: "auth-c", Timestamp: base.Add(-time.Minute), Failed: true, CostUSD: &costUSD, CostAvailable: &costAvailable}
		if err := db.Create(&event).Error; err != nil {
			t.Fatal(err)
		}
	}

	if err := refreshCoworkerReadState(db, cache, live); err != nil {
		t.Fatalf("refreshCoworkerReadState: %v", err)
	}
	health, ok := cache.CredentialHealth("oauth", "auth-c", base)
	if !ok || health.TotalFailure != 2 {
		t.Fatalf("health after round = %+v ok=%t, want 2 failures", health, ok)
	}
	select {
	case <-signal:
	case <-time.After(time.Second):
		t.Fatal("live stream was not woken after the round")
	}
}
