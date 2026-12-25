package test

import (
	"fmt"
	"testing"
	"time"

	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/repository"
)

// Coworker sync writes bypass the append path, so the 5 h health buckets must come from a reload.
func TestUsageRecentEventCacheReloadCredentialHealthPicksUpRowsWrittenAfterStartup(t *testing.T) {
	withRepositoryTestLocation(t, "UTC")
	db := openTestDatabase(t)
	base := time.Date(2026, 9, 23, 12, 0, 0, 0, time.UTC)
	now := func() time.Time { return base }
	cache, err := repository.NewUsageRecentEventCache(db, repository.UsageRecentEventCacheOptions{Now: now})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(cache.Close)

	for index := 0; index < 3; index++ {
		event := entities.UsageEvent{EventKey: fmt.Sprintf("sync-%d", index), APIGroupKey: "key", Model: "model", AuthType: "oauth", AuthIndex: "auth-b", Timestamp: base.Add(-time.Duration(index+1) * time.Minute), Failed: true}
		if err := db.Create(&event).Error; err != nil {
			t.Fatal(err)
		}
	}
	if before, _ := cache.CredentialHealth("oauth", "auth-b", base); before.TotalFailure != 0 {
		t.Fatalf("health visible before reload: %+v", before)
	}

	if err := cache.ReloadCredentialHealth(db); err != nil {
		t.Fatalf("ReloadCredentialHealth: %v", err)
	}
	after, ok := cache.CredentialHealth("oauth", "auth-b", base)
	if !ok || after.TotalFailure != 3 {
		t.Fatalf("health after reload = %+v ok=%t, want 3 failures", after, ok)
	}
}

func TestUsageRecentEventCacheReloadCredentialHealthRejectsNilDatabase(t *testing.T) {
	cache, err := repository.NewUsageRecentEventCache(openTestDatabase(t), repository.UsageRecentEventCacheOptions{})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(cache.Close)
	if err := cache.ReloadCredentialHealth(nil); err == nil {
		t.Fatal("ReloadCredentialHealth accepted a nil database")
	}
}
