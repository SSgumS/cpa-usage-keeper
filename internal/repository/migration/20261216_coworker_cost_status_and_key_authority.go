package migration

import (
	"fmt"

	"cpa-usage-keeper/internal/entities"
	"gorm.io/gorm"
)

// addCoworkerCostStatusAndKeyAuthorityMigration 为事件表追加可空 cost_status 列，
// 并创建 coworker 密钥清单与本地校验串表；只增不删，重复执行保持幂等。
// (ref: DL-001, DL-007, DL-008)
func addCoworkerCostStatusAndKeyAuthorityMigration(tx *gorm.DB) error {
	if tx == nil {
		return fmt.Errorf("database is nil")
	}

	for _, table := range []struct {
		model any
		name  string
	}{
		{&entities.UsageEvent{}, "usage_events"},
		{&entities.UsageEventArchive{}, "usage_events_archive"},
	} {
		if !tx.Migrator().HasTable(table.model) {
			continue
		}
		if tx.Migrator().HasColumn(table.model, "cost_status") {
			continue
		}
		if err := tx.Migrator().AddColumn(table.model, "CostStatus"); err != nil {
			return fmt.Errorf("add %s.cost_status column: %w", table.name, err)
		}
	}

	if !tx.Migrator().HasTable("coworker_key_inventory") {
		if err := tx.Exec(`CREATE TABLE coworker_key_inventory (
			key_id TEXT PRIMARY KEY,
			kid TEXT NOT NULL,
			enabled INTEGER NOT NULL DEFAULT 0,
			revoked_at DATETIME,
			expires_at DATETIME,
			key_created_at DATETIME,
			refreshed_at DATETIME
		)`).Error; err != nil {
			return fmt.Errorf("create coworker_key_inventory: %w", err)
		}
		if err := tx.Exec(`CREATE UNIQUE INDEX IF NOT EXISTS uniq_coworker_key_inventory_kid
			ON coworker_key_inventory (kid)`).Error; err != nil {
			return fmt.Errorf("create coworker_key_inventory kid index: %w", err)
		}
	}

	if !tx.Migrator().HasTable("coworker_key_inventory_meta") {
		if err := tx.Exec(`CREATE TABLE coworker_key_inventory_meta (
			id INTEGER PRIMARY KEY,
			last_success_at DATETIME,
			item_count INTEGER NOT NULL DEFAULT 0,
			refresh_started_at DATETIME
		)`).Error; err != nil {
			return fmt.Errorf("create coworker_key_inventory_meta: %w", err)
		}
	}

	if !tx.Migrator().HasTable("coworker_key_verifiers") {
		if err := tx.Exec(`CREATE TABLE coworker_key_verifiers (
			kid TEXT PRIMARY KEY,
			key_id TEXT,
			verifier TEXT NOT NULL DEFAULT '',
			verified_at DATETIME,
			updated_at DATETIME
		)`).Error; err != nil {
			return fmt.Errorf("create coworker_key_verifiers: %w", err)
		}
	}
	return nil
}
