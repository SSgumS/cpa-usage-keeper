package app

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"cpa-usage-keeper/internal/repository"
)

// The beta09 fixture holds latency rows sampled by local id. The first start of the new code must
// clear them once, rebuild them from source ids, and leave them alone on the next start.
func TestBeta09FixtureLatencyRowsRebuildOnceOnUpgrade(t *testing.T) {
	sourceDir := strings.TrimSpace(os.Getenv("BETA09_UPGRADE_DIR"))
	if sourceDir == "" {
		t.Skip("BETA09_UPGRADE_DIR not set: the beta09 fixture was not built")
	}
	data, err := os.ReadFile(filepath.Join(sourceDir, "coworker-beta09.db"))
	if err != nil {
		t.Fatalf("read beta09 fixture: %v", err)
	}
	path := filepath.Join(t.TempDir(), "coworker-beta09.db")
	if err := os.WriteFile(path, data, 0o600); err != nil {
		t.Fatalf("copy beta09 fixture: %v", err)
	}
	ctx := context.Background()
	db := openCoworkerPseudonymTestDB(t, path)
	now := time.Date(2026, 12, 20, 14, 0, 0, 0, time.UTC)
	before := countLatencyStats(t, db)
	if before == 0 {
		t.Fatalf("beta09 fixture has no latency rows to rebuild")
	}
	if err := resetCoworkerLatencySamples(ctx, db); err != nil {
		t.Fatalf("first start reset: %v", err)
	}
	assertLatencyStatsCount(t, db, 0)
	if err := repository.AggregateUsageLatencyStats(ctx, db, now); err != nil {
		t.Fatalf("rebuild latency after reset: %v", err)
	}
	rebuilt := countLatencyStats(t, db)
	if rebuilt == 0 {
		t.Fatalf("latency rows were not rebuilt after the upgrade reset")
	}
	if err := resetCoworkerLatencySamples(ctx, db); err != nil {
		t.Fatalf("second start reset: %v", err)
	}
	if got := countLatencyStats(t, db); got != rebuilt {
		t.Fatalf("second start changed latency rows from %d to %d", rebuilt, got)
	}
}
