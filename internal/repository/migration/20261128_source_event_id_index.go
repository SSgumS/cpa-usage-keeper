package migration

import (
	"fmt"

	"gorm.io/gorm"
)

// replacePartialSourceEventIDIndexMigration drops the partial unique index on
// usage_events.source_event_id and recreates it without a WHERE predicate.
//
// SQLite's upsert inference requires the ON CONFLICT target to match a plain
// unique constraint; against a partial index `ON CONFLICT(source_event_id)`
// fails with "does not match any PRIMARY KEY or UNIQUE constraint", so every
// coworker event upsert errors on a database created by the original partial
// index. Dropping the predicate is safe because SQLite already treats NULLs as
// distinct in unique indexes, so rows without a source id stay exempt without
// a WHERE clause.
func replacePartialSourceEventIDIndexMigration(tx *gorm.DB) error {
	if tx == nil {
		return fmt.Errorf("database is nil")
	}
	if !tx.Migrator().HasTable("usage_events") {
		return nil
	}
	if !tx.Migrator().HasColumn("usage_events", "source_event_id") {
		return nil
	}
	if err := tx.Exec(`DROP INDEX IF EXISTS uniq_usage_events_source_event_id`).Error; err != nil {
		return fmt.Errorf("drop partial source_event_id unique index: %w", err)
	}
	if err := tx.Exec(`CREATE UNIQUE INDEX IF NOT EXISTS uniq_usage_events_source_event_id
		ON usage_events (source_event_id)`).Error; err != nil {
		return fmt.Errorf("create source_event_id unique index: %w", err)
	}
	return nil
}
