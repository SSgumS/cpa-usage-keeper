package migration

import (
	"fmt"

	"cpa-usage-keeper/internal/entities"

	"gorm.io/gorm"
)

// addCoworkerSyncStateMigration creates the coworker sync state tables and
// extends the coworker event schema with source identity columns. Cost stays
// in integer micro-USD with the pricing revision beside it, because immutable
// event cost history must never depend on float rounding or later rule edits.
// coworker_pricing_snapshots belongs to the same migration because snapshot
// persistence and insertion-time pricing share one atomic availability boundary:
// without the table every event insert would degrade to cost_available=false.
// (ref: DL-003, DL-005)
func addCoworkerSyncStateMigration(tx *gorm.DB) error {
	if tx == nil {
		return fmt.Errorf("database is nil")
	}

	if !tx.Migrator().HasTable("coworker_sync_state") {
		if err := tx.Exec(`CREATE TABLE coworker_sync_state (
			source_table TEXT PRIMARY KEY,
			last_processed_id INTEGER NOT NULL DEFAULT 0,
			last_success_at DATETIME,
			adapter_version TEXT NOT NULL DEFAULT '',
			repair_until_id INTEGER NOT NULL DEFAULT 0,
			updated_at DATETIME
		)`).Error; err != nil {
			return fmt.Errorf("create coworker_sync_state: %w", err)
		}
	}

	if !tx.Migrator().HasTable("coworker_usage_identities") {
		if err := tx.Exec(`CREATE TABLE coworker_usage_identities (
			id INTEGER PRIMARY KEY AUTOINCREMENT,
			source_identity_id INTEGER NOT NULL,
			name TEXT NOT NULL DEFAULT '',
			auth_type INTEGER NOT NULL DEFAULT 0,
			identity TEXT NOT NULL DEFAULT '',
			type TEXT NOT NULL DEFAULT '',
			provider TEXT NOT NULL DEFAULT '',
			lookup_key TEXT NOT NULL DEFAULT ''
		)`).Error; err != nil {
			return fmt.Errorf("create coworker_usage_identities: %w", err)
		}
		if err := tx.Exec(`CREATE UNIQUE INDEX IF NOT EXISTS uniq_coworker_usage_identities_source
			ON coworker_usage_identities (source_identity_id)`).Error; err != nil {
			return fmt.Errorf("create coworker identity source index: %w", err)
		}
	}

	if !tx.Migrator().HasTable("coworker_pricing_snapshots") {
		if err := tx.Exec(`CREATE TABLE coworker_pricing_snapshots (
			id INTEGER PRIMARY KEY,
			revision TEXT NOT NULL DEFAULT '',
			fetched_at DATETIME,
			items_json TEXT
		)`).Error; err != nil {
			return fmt.Errorf("create coworker_pricing_snapshots: %w", err)
		}
	}

	for _, eventTable := range []struct {
		model any
		name  string
	}{
		{&entities.UsageEvent{}, "usage_events"},
		{&entities.UsageEventArchive{}, "usage_events_archive"},
	} {
		if !tx.Migrator().HasTable(eventTable.model) {
			continue
		}
		for _, column := range []string{"SourceEventID", "SourceTable", "CostMicroUSD", "PricingRevision"} {
			if tx.Migrator().HasColumn(eventTable.model, column) {
				continue
			}
			if err := tx.Migrator().AddColumn(eventTable.model, column); err != nil {
				return fmt.Errorf("add %s.%s column: %w", eventTable.name, column, err)
			}
		}
	}
	if tx.Migrator().HasTable(&entities.UsageEvent{}) && !tx.Migrator().HasIndex(&entities.UsageEvent{}, "uniq_usage_events_source_event_id") {
		// source_event_id is the sole dedup identity; the unique index is
		// what makes overlap-window replays converge instead of duplicate.
		if err := tx.Exec(`CREATE UNIQUE INDEX IF NOT EXISTS uniq_usage_events_source_event_id
			ON usage_events (source_event_id) WHERE source_event_id IS NOT NULL`).Error; err != nil {
			return fmt.Errorf("create source_event_id unique index: %w", err)
		}
	}
	return nil
}
