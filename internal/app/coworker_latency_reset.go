package app

import (
	"context"
	"fmt"

	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/repository"
	"gorm.io/gorm"
)

const (
	coworkerLatencySampleKeySetting = "coworker.latency_sample_key"
	coworkerLatencySampleKeyValue   = `"source_event_id"`
)

// resetCoworkerLatencySamples rebuilds the latency rows of an existing coworker database once.
// Those rows were sampled by the local event id, while main samples by its own id, which the
// coworker keeps in source_event_id. The marker stops the reset from repeating on later starts.
func resetCoworkerLatencySamples(ctx context.Context, db *gorm.DB) error {
	setting, found, err := repository.GetAppSetting(ctx, db, coworkerLatencySampleKeySetting)
	if err != nil {
		return fmt.Errorf("load latency sample key marker: %w", err)
	}
	if found && setting.Value != nil {
		return nil
	}
	value := coworkerLatencySampleKeyValue
	return db.WithContext(ctx).Transaction(func(tx *gorm.DB) error {
		if err := tx.Unscoped().Where("1 = 1").Delete(&entities.UsageLatencyStat{}).Error; err != nil {
			return fmt.Errorf("clear latency stats for sample key rebuild: %w", err)
		}
		if err := tx.Exec(`UPDATE usage_aggregation_checkpoints SET last_aggregated_usage_event_id = 0 WHERE name = ?`, entities.UsageAggregationCheckpointLatency).Error; err != nil {
			return fmt.Errorf("reset latency checkpoint for sample key rebuild: %w", err)
		}
		if _, err := repository.UpsertAppSetting(ctx, tx, entities.AppSetting{
			SettingKey: coworkerLatencySampleKeySetting,
			ValueType:  entities.AppSettingValueTypeJSON,
			Value:      &value,
		}); err != nil {
			return fmt.Errorf("store latency sample key marker: %w", err)
		}
		return nil
	})
}
