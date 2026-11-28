package test

import (
	"path/filepath"
	"testing"

	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/repository/migration"
	"gorm.io/driver/sqlite"
	"gorm.io/gorm"
)

// TestSourceEventIDIndexIsNotPartial pins the upsert-inference contract:
// SQLite requires ON CONFLICT targets to match a plain unique index. The
// original partial index (WHERE source_event_id IS NOT NULL) made every
// coworker upsert fail with "does not match any PRIMARY KEY or UNIQUE
// constraint" on databases built by the migration chain — a defect that unit
// tests missed because AutoMigrate creates a full index instead.
func TestSourceEventIDIndexIsNotPartial(t *testing.T) {
	db, err := gorm.Open(sqlite.Open(filepath.Join(t.TempDir(), "index.db")), &gorm.Config{})
	if err != nil {
		t.Fatalf("open database: %v", err)
	}
	closeMigrationTestDatabase(t, db)

	// Legacy shape: the table exists, and the original migration-created index
	// is the partial form this migration must replace.
	if err := db.Exec(`CREATE TABLE usage_events (
		id INTEGER PRIMARY KEY, event_key TEXT NOT NULL, source_event_id INTEGER, source_table TEXT,
		model TEXT, total_tokens INTEGER NOT NULL DEFAULT 0)`).Error; err != nil {
		t.Fatalf("create legacy usage_events: %v", err)
	}
	if err := db.Exec(`CREATE UNIQUE INDEX uniq_usage_events_source_event_id
		ON usage_events (source_event_id) WHERE source_event_id IS NOT NULL`).Error; err != nil {
		t.Fatalf("create partial index: %v", err)
	}
	if err := migration.MarkAllAsApplied(db); err != nil {
		t.Fatalf("mark migrations applied: %v", err)
	}
	if err := db.Table("schema_migrations").Where("version = ?", "20261128_source_event_id_index").Delete(nil).Error; err != nil {
		t.Fatalf("make migration pending: %v", err)
	}

	if err := migration.Run(db); err != nil {
		t.Fatalf("Run returned error: %v", err)
	}

	var sqlText string
	if err := db.Raw(`SELECT sql FROM sqlite_master WHERE type = 'index' AND name = 'uniq_usage_events_source_event_id'`).Row().Scan(&sqlText); err != nil {
		t.Fatalf("read index sql: %v", err)
	}
	if containsWhereClause(sqlText) {
		t.Fatalf("index must not be partial — bare ON CONFLICT cannot infer it: %s", sqlText)
	}

	// The real proof: the upsert shape gorm generates must insert once and
	// conflict-update afterwards.
	if err := db.Exec(`INSERT INTO usage_events (source_event_id, event_key, model) VALUES (42, 'k42', 'm')
		ON CONFLICT(source_event_id) DO UPDATE SET model = 'm2'`).Error; err != nil {
		t.Fatalf("bare upsert must succeed against migrated index: %v", err)
	}
	if err := db.Exec(`INSERT INTO usage_events (source_event_id, event_key, model) VALUES (42, 'k42', 'm')
		ON CONFLICT(source_event_id) DO UPDATE SET model = 'm3'`).Error; err != nil {
		t.Fatalf("bare upsert conflict path must succeed: %v", err)
	}
	var count int64
	if err := db.Model(&entities.UsageEvent{}).Where("source_event_id = ?", 42).Count(&count).Error; err != nil {
		t.Fatalf("count upserted rows: %v", err)
	}
	if count != 1 {
		t.Fatalf("upsert must not duplicate: got %d rows for source_event_id 42", count)
	}

	if err := db.Table("schema_migrations").Where("version = ?", "20261128_source_event_id_index").Delete(nil).Error; err != nil {
		t.Fatalf("re-make migration pending: %v", err)
	}
	if err := migration.Run(db); err != nil {
		t.Fatalf("idempotent rerun failed: %v", err)
	}
}

func containsWhereClause(sqlText string) bool {
	for i := 0; i+5 <= len(sqlText); i++ {
		if sqlText[i:i+5] == "WHERE" || sqlText[i:i+5] == "where" {
			return true
		}
	}
	return false
}
