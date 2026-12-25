package repository

import (
	"path/filepath"
	"strings"
	"testing"
	"time"

	"cpa-usage-keeper/internal/config"
	"cpa-usage-keeper/internal/entities"

	"gorm.io/gorm"
)

func TestCountUsageEventRoutingDistribution(t *testing.T) {
	db, err := OpenDatabase(config.Config{SQLitePath: filepath.Join(t.TempDir(), "routing.db")})
	if err != nil {
		t.Fatalf("open database: %v", err)
	}
	sqlDB, err := db.DB()
	if err != nil {
		t.Fatalf("sql database: %v", err)
	}
	t.Cleanup(func() { _ = sqlDB.Close() })

	end := time.Date(2026, 12, 25, 12, 0, 0, 500_000_000, time.UTC)
	start := end.Add(-7 * 24 * time.Hour)
	seed := func(id int64, owner, alias, model, authIndex string, at time.Time, failed bool) {
		event := entities.UsageEvent{ID: id, APIGroupKey: owner, ModelAlias: &alias, Model: model, AuthIndex: authIndex, Timestamp: at, Failed: failed}
		if err := db.Create(&event).Error; err != nil {
			t.Fatalf("seed %d: %v", id, err)
		}
	}
	seed(1, "me", "low", "m", "a", end, false)
	seed(2, "me", " LOW\t", "m ", "a", start, false)
	seed(3, "me", "high", "m", "b", end.Add(-time.Hour), false)
	seed(4, "me", "low", "m", "a", start.Add(-100*time.Millisecond), false)
	seed(5, "me", "low", "m", "a", end.Add(100*time.Millisecond), false)
	seed(6, "me", "low", "m", "a", end.Add(-time.Hour), true)
	seed(7, "other", "low", "m", "a", end.Add(-time.Hour), false)
	seed(8, "me", "other-alias", "m", "a", end.Add(-time.Hour), false)
	seed(9, "me", "high(8192)", "m", "b", end.Add(-time.Hour), false)
	seed(10, "me", " HIGH (xhigh) ", "m", "b", end.Add(-time.Hour), false)
	seed(11, "me", "high-extra(1)", "m", "b", end.Add(-time.Hour), false)
	seed(12, "me", "high(8192", "m", "b", end.Add(-time.Hour), false)
	seed(13, "me", "prefix/low", "m", "a", end.Add(-time.Hour), false)
	seed(14, "me", "prefix/high(8192)", "m", "b", end.Add(-time.Hour), false)
	seed(15, "me", "prefix/other-alias", "m", "a", end.Add(-time.Hour), false)

	aliases := []string{"low", "med", "high", "xhigh"}
	rows, err := CountUsageEventRoutingDistribution(db, "me", aliases, start, end)
	if err != nil {
		t.Fatalf("count: %v", err)
	}
	got := map[UsageRoutingKey]int64{}
	for _, row := range rows {
		got[row.UsageRoutingKey] += row.Requests
	}
	want := map[UsageRoutingKey]int64{{Alias: "low", AuthIndex: "a", Model: "m"}: 3, {Alias: "high", AuthIndex: "b", Model: "m"}: 4}
	if len(got) != len(want) {
		t.Fatalf("rows = %+v", rows)
	}
	for key, count := range want {
		if got[key] != count {
			t.Fatalf("rows = %+v", rows)
		}
	}

	if _, err := CountUsageEventRoutingDistribution(db, "  ", aliases, start, end); err == nil {
		t.Fatal("an empty owner must fail instead of reading every key")
	}

	statement := db.ToSQL(func(tx *gorm.DB) *gorm.DB {
		var scanned []UsageRoutingRow
		return usageRoutingDistributionQuery(tx, usageEventTimeReads(start, end, true)[0], "me", aliases, start, end).Scan(&scanned)
	})
	var plan []struct{ Detail string }
	if err := db.Raw("EXPLAIN QUERY PLAN " + statement).Scan(&plan).Error; err != nil {
		t.Fatalf("explain %s: %v", statement, err)
	}
	for _, step := range plan {
		if strings.Contains(step.Detail, "idx_usage_events_api_group_key_timestamp") {
			return
		}
	}
	t.Fatalf("owner and time index unused: %+v", plan)
}
