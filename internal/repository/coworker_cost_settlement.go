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

// CoworkerCostCorrection is one stored row rewritten by the one-time formula correction. It applies
// only while the row still has the status, cost and revision the correction read.
type CoworkerCostCorrection struct {
	CoworkerCostSettlement
	// KeepAmount writes the stamp and status and leaves the stored amount.
	KeepAmount   bool
	ReadStatus   *string
	ReadCostUSD  float64
	ReadRevision *string
}

// coworkerCostWrite is one row update: accepts checks the row read inside the transaction and
// restrict repeats that precondition in the conditional UPDATE.
type coworkerCostWrite struct {
	CoworkerCostSettlement
	keepAmount bool
	// skipUnchanged leaves buckets and quota cycles alone when neither the cost nor its
	// availability moves.
	skipUnchanged bool
	accepts       func(old entities.UsageEvent) (bool, error)
	restrict      func(query *gorm.DB) *gorm.DB
}

// ApplyCoworkerCostSettlementBatch reconciles one batch of provisional/pending
// events inside a single writer transaction. Rows that already became final are
// untouched; each conditional UPDATE that matches contributes its cost and
// unavailable-count deltas to the generic overview hourly/daily buckets and
// marks affected quota cycles cost_stale exactly once. (ref: DL-003)
func ApplyCoworkerCostSettlementBatch(ctx context.Context, writer *gorm.DB, items []CoworkerCostSettlement) error {
	writes := make([]coworkerCostWrite, 0, len(items))
	for _, item := range items {
		writes = append(writes, coworkerCostWrite{
			CoworkerCostSettlement: item,
			accepts: func(old entities.UsageEvent) (bool, error) {
				if old.CostStatus == nil || (*old.CostStatus != "provisional" && *old.CostStatus != "pending") {
					return false, nil
				}
				if old.CostUSD == nil || old.CostAvailable == nil || !finiteUsageRecalculationCost(*old.CostUSD) {
					return false, fmt.Errorf("coworker cost settlement event %d old cost is missing or not finite", item.EventID)
				}
				return *old.CostStatus != item.CostStatus || *old.CostUSD != item.CostUSD || *old.CostAvailable != item.CostAvailable, nil
			},
			restrict: func(query *gorm.DB) *gorm.DB {
				return query.Where("COALESCE(cost_status, '') IN ?", []string{"provisional", "pending"})
			},
		})
	}
	_, err := applyCoworkerCostWrites(ctx, writer, writes)
	return err
}

// ApplyCoworkerCostCorrectionBatch writes one page of the formula correction in one transaction, so
// a row's stamp commits together with its bucket deltas. It returns the ids it wrote.
func ApplyCoworkerCostCorrectionBatch(ctx context.Context, writer *gorm.DB, items []CoworkerCostCorrection) ([]int64, error) {
	writes := make([]coworkerCostWrite, 0, len(items))
	for _, item := range items {
		writes = append(writes, coworkerCostWrite{
			CoworkerCostSettlement: item.CoworkerCostSettlement,
			keepAmount:             item.KeepAmount,
			skipUnchanged:          true,
			accepts: func(old entities.UsageEvent) (bool, error) {
				return old.CostUSD != nil && old.CostAvailable != nil && finiteUsageRecalculationCost(*old.CostUSD) &&
					*old.CostUSD == item.ReadCostUSD && equalOptionalString(old.CostStatus, item.ReadStatus) &&
					equalOptionalString(old.PricingRevision, item.ReadRevision), nil
			},
			restrict: func(query *gorm.DB) *gorm.DB {
				return query.Where("cost_status IS ? AND cost_usd = ? AND pricing_revision IS ?", item.ReadStatus, item.ReadCostUSD, item.ReadRevision)
			},
		})
	}
	return applyCoworkerCostWrites(ctx, writer, writes)
}

func equalOptionalString(left, right *string) bool {
	if left == nil || right == nil {
		return left == right
	}
	return *left == *right
}

func applyCoworkerCostWrites(ctx context.Context, writer *gorm.DB, items []coworkerCostWrite) ([]int64, error) {
	if writer == nil {
		return nil, fmt.Errorf("coworker cost settlement writer is nil")
	}
	if ctx == nil {
		ctx = context.Background()
	}
	if len(items) == 0 {
		return nil, nil
	}
	// Coworker quota rows are copies of main; settlement marks them cost_stale without moving updated_at.
	ctx = WithQuotaCycleStampSuppressed(ctx)
	var written []int64
	err := writer.Clauses(dbresolver.Write).WithContext(ctx).Transaction(func(tx *gorm.DB) error {
		written = written[:0]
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
			accepted, err := item.accepts(old.UsageEvent)
			if err != nil {
				return err
			}
			if !accepted {
				continue
			}
			columns := map[string]any{
				"cost_status":      item.CostStatus,
				"pricing_revision": item.PricingRevision,
			}
			if !item.keepAmount {
				columns["cost_micro_usd"] = item.CostMicroUSD
				columns["cost_usd"] = item.CostUSD
				columns["cost_available"] = item.CostAvailable
			}
			result := item.restrict(tx.Table(old.table).Where("id = ?", item.EventID)).UpdateColumns(columns)
			if result.Error != nil {
				return fmt.Errorf("update coworker cost settlement event %d: %w", item.EventID, result.Error)
			}
			if result.RowsAffected != 1 {
				// A concurrent finalization already owned this row; never re-delta.
				continue
			}
			written = append(written, item.EventID)
			if item.keepAmount {
				continue
			}
			// The delta is against the value stored now, not the one the caller read.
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
			if item.skipUnchanged && deltaCost == 0 && unavailableDelta == 0 {
				continue
			}
			changedEventIDs = append(changedEventIDs, item.EventID)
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
	if err != nil {
		return nil, err
	}
	return written, nil
}

// coworkerSettlementRow is a stored event with the local table that holds it.
type coworkerSettlementRow struct {
	entities.UsageEvent
	table string
}

func loadCoworkerSettlementRows(tx *gorm.DB, items []coworkerCostWrite) (map[int64]coworkerSettlementRow, error) {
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
				Select("id, timestamp, api_group_key, model, auth_index, service_tier, reasoning_effort, cost_usd, cost_available, cost_status, pricing_revision").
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
