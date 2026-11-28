package test

import (
	"path/filepath"
	"testing"

	"cpa-usage-keeper/internal/repository/migration"
	"gorm.io/driver/sqlite"
	"gorm.io/gorm"
)

// The coworker sync state migration must create the cursor, identity, and
// pricing snapshot tables plus the source identity columns on a legacy-shaped
// database, and stay idempotent across repeated runs.
func TestCoworkerSyncStateMigrationCreatesTablesAndColumns(t *testing.T) {
	db, err := gorm.Open(sqlite.Open(filepath.Join(t.TempDir(), "legacy.db")), &gorm.Config{})
	if err != nil {
		t.Fatalf("open database: %v", err)
	}
	closeMigrationTestDatabase(t, db)
	if err := db.Exec("CREATE TABLE usage_events (id INTEGER PRIMARY KEY, event_key TEXT NOT NULL)").Error; err != nil {
		t.Fatalf("create legacy usage_events: %v", err)
	}
	if err := db.Exec("CREATE TABLE usage_events_archive (id INTEGER PRIMARY KEY, event_key TEXT NOT NULL)").Error; err != nil {
		t.Fatalf("create legacy usage_events_archive: %v", err)
	}
	if err := migration.MarkAllAsApplied(db); err != nil {
		t.Fatalf("mark migrations applied: %v", err)
	}
	if err := db.Table("schema_migrations").Where("version = ?", "20261127_coworker_sync_state").Delete(nil).Error; err != nil {
		t.Fatalf("make migration pending: %v", err)
	}

	if err := migration.Run(db); err != nil {
		t.Fatalf("Run returned error: %v", err)
	}
	for _, table := range []string{"coworker_sync_state", "coworker_usage_identities", "coworker_pricing_snapshots"} {
		if !db.Migrator().HasTable(table) {
			t.Fatalf("expected table %s", table)
		}
	}
	for _, column := range []string{"source_event_id", "source_table", "cost_micro_usd", "pricing_revision"} {
		if !db.Migrator().HasColumn("usage_events", column) {
			t.Fatalf("expected usage_events.%s column", column)
		}
		if !db.Migrator().HasColumn("usage_events_archive", column) {
			t.Fatalf("expected usage_events_archive.%s column", column)
		}
	}
	var indexCount int64
	if err := db.Raw(`SELECT COUNT(*) FROM sqlite_master WHERE type='index' AND name='uniq_usage_events_source_event_id'`).Scan(&indexCount).Error; err != nil {
		t.Fatalf("check source_event_id index: %v", err)
	}
	if indexCount != 1 {
		t.Fatalf("uniq_usage_events_source_event_id index missing")
	}

	// Idempotency: a second pending run must succeed without re-creating anything.
	if err := db.Table("schema_migrations").Where("version = ?", "20261127_coworker_sync_state").Delete(nil).Error; err != nil {
		t.Fatalf("re-make migration pending: %v", err)
	}
	if err := migration.Run(db); err != nil {
		t.Fatalf("second Run returned error: %v", err)
	}
}
