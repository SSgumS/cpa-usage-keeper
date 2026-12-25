package repository

import (
	"context"
	"fmt"

	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/overview"

	"gorm.io/gorm"
	"gorm.io/plugin/dbresolver"
)

// CoworkerCostSettlement is one reconciled event row produced by the pricing
// settler. Amount/status/revision are computed from a fresh snapshot; the
// repository applies them only while the row is still provisional/pending.
// (ref: DL-003)
type CoworkerCostSettlement struct {
	EventID         int64
	CostMicroUSD    *int64
	CostUSD         float64
	CostAvailable   bool
	CostStatus      string
	PricingRevision *string
}

// ApplyCoworkerCostSettlementBatch reconciles one batch of provisional/pending
// events inside a single writer transaction. Rows that already became final are
// untouched; each conditional UPDATE that matches contributes its cost and
// unavailable-count deltas to the generic overview hourly/daily buckets and
// marks affected quota cycles cost_stale exactly once. (ref: DL-003)
func ApplyCoworkerCostSettlementBatch(ctx context.Context, writer *gorm.DB, items []CoworkerCostSettlement) error {
	if writer == nil {
		return fmt.Errorf("coworker cost settlement writer is nil")
	}
	if ctx == nil {
		ctx = context.Background()
	}
	if len(items) == 0 {
		return nil
	}
	// Coworker quota rows are copies of main; settlement marks them cost_stale without moving updated_at.
	ctx = WithQuotaCycleStampSuppressed(ctx)
	return writer.Clauses(dbresolver.Write).WithContext(ctx).Transaction(func(tx *gorm.DB) error {
		oldRows, err := loadCoworkerSettlementRows(tx, items)
		if err != nil {
			return err
		}
		hourly := make(map[overview.BucketKey]usageCostRecalculationDelta)
		daily := make(map[overview.BucketKey]usageCostRecalculationDelta)
		changedEventIDs := make([]int64, 0, len(items))
		for _, item := range items {
			if item.EventID <= 0 {
				return fmt.Errorf("coworker cost settlement event id must be positive")
			}
			if !finiteUsageRecalculationCost(item.CostUSD) {
				return fmt.Errorf("coworker cost settlement event %d cost is not finite", item.EventID)
			}
			old, exists := oldRows[item.EventID]
			if !exists {
				continue
			}
			if old.CostStatus == nil || (*old.CostStatus != "provisional" && *old.CostStatus != "pending") {
				continue
			}
			if old.CostUSD == nil || old.CostAvailable == nil || !finiteUsageRecalculationCost(*old.CostUSD) {
				return fmt.Errorf("coworker cost settlement event %d old cost is missing or not finite", item.EventID)
			}
			if old.CostStatus != nil && *old.CostStatus == item.CostStatus && *old.CostUSD == item.CostUSD && *old.CostAvailable == item.CostAvailable {
				continue
			}
			result := tx.Table(old.table).
				Where("id = ?", item.EventID).
				Where("COALESCE(cost_status, '') IN ?", []string{"provisional", "pending"}).
				UpdateColumns(map[string]any{
					"cost_micro_usd":   item.CostMicroUSD,
					"cost_usd":         item.CostUSD,
					"cost_available":   item.CostAvailable,
					"cost_status":      item.CostStatus,
					"pricing_revision": item.PricingRevision,
				})
			if result.Error != nil {
				return fmt.Errorf("update coworker cost settlement event %d: %w", item.EventID, result.Error)
			}
			if result.RowsAffected != 1 {
				// A concurrent finalization already owned this row; never re-delta.
				continue
			}
			changedEventIDs = append(changedEventIDs, item.EventID)
			deltaCost := item.CostUSD - *old.CostUSD
			if !finiteUsageRecalculationCost(deltaCost) {
				return fmt.Errorf("coworker cost settlement event %d fee delta is not finite", item.EventID)
			}
			unavailableDelta := int64(0)
			if !item.CostAvailable {
				unavailableDelta++
			}
			if !*old.CostAvailable {
				unavailableDelta--
			}
			event := entities.UsageEvent{
				ID:              old.ID,
				Timestamp:       old.Timestamp,
				APIGroupKey:     old.APIGroupKey,
				Model:           old.Model,
				AuthIndex:       old.AuthIndex,
				ServiceTier:     old.ServiceTier,
				ReasoningEffort: old.ReasoningEffort,
			}
			hourKey, dayKey := overview.BucketKeysForEvent(event)
			if err := addUsageRecalculationDelta(hourly, hourKey, deltaCost, unavailableDelta); err != nil {
				return err
			}
			if err := addUsageRecalculationDelta(daily, dayKey, deltaCost, unavailableDelta); err != nil {
				return err
			}
		}
		for _, grain := range []struct {
			table string
			rows  map[overview.BucketKey]usageCostRecalculationDelta
		}{
			{"usage_overview_hourly_stats", hourly},
			{"usage_overview_daily_stats", daily},
		} {
			for key, delta := range grain.rows {
				if err := addUsageRecalculationBucketFee(tx, grain.table, key, delta); err != nil {
					return err
				}
			}
		}
		return markQuotaCyclesCostStaleInTx(tx, changedEventIDs)
	})
}

// coworkerSettlementRow is a stored event with the local table that holds it.
type coworkerSettlementRow struct {
	entities.UsageEvent
	table string
}

func loadCoworkerSettlementRows(tx *gorm.DB, items []CoworkerCostSettlement) (map[int64]coworkerSettlementRow, error) {
	ids := make([]int64, 0, len(items))
	seen := make(map[int64]struct{}, len(items))
	for _, item := range items {
		if _, exists := seen[item.EventID]; exists {
			return nil, fmt.Errorf("coworker cost settlement event %d repeats in one batch", item.EventID)
		}
		seen[item.EventID] = struct{}{}
		ids = append(ids, item.EventID)
	}
	rows := make(map[int64]coworkerSettlementRow, len(ids))
	for start := 0; start < len(ids); start += usageCostRecalculationIDChunk {
		end := min(start+usageCostRecalculationIDChunk, len(ids))
		for _, table := range CoworkerEventTables {
			var batch []entities.UsageEvent
			if err := tx.Table(table).
				Select("id, timestamp, api_group_key, model, auth_index, service_tier, reasoning_effort, cost_usd, cost_available, cost_status").
				Where("id IN ?", ids[start:end]).
				Find(&batch).Error; err != nil {
				return nil, fmt.Errorf("read coworker cost settlement rows from %s: %w", table, err)
			}
			for _, row := range batch {
				if _, found := rows[row.ID]; !found {
					rows[row.ID] = coworkerSettlementRow{UsageEvent: row, table: table}
				}
			}
		}
	}
	return rows, nil
}
