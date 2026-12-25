package coworkersync

import (
	"context"
	"fmt"
	"time"

	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/repository"
	"gorm.io/gorm"
)

// RollupGate pauses aggregation for one transaction that rewrites events under buckets the
// aggregation runner may already have counted. The usage aggregation runner implements it.
type RollupGate interface {
	Pause(ctx context.Context) (func(), error)
}

// rollupChangeChunk bounds the IN list used to load existing rows for one batch.
const rollupChangeChunk = 500

// rollupProjectionColumns are the only columns RollupProjectionChanged reads.
const rollupProjectionColumns = "id, source_event_id, timestamp, api_group_key, model, auth_index, service_tier, reasoning_effort, failed, generate, latency_ms, ttft_ms, input_tokens, output_tokens, reasoning_tokens, cached_tokens, cache_read_tokens, cache_creation_tokens, total_tokens"

// rollupPhantomPageSize bounds how many phantom rows one scan step holds in memory.
const rollupPhantomPageSize = 500

// collectRollupChanges records into set the buckets of existing rows whose aggregated
// projection this batch changes. Rows without a previous copy contribute nothing: they sit
// above every aggregation cursor and will be aggregated with their current content.
func collectRollupChanges(db *gorm.DB, table string, batch []SourceEvent, set *repository.RollupRepairSet) error {
	for start := 0; start < len(batch); start += rollupChangeChunk {
		end := min(start+rollupChangeChunk, len(batch))
		chunk := batch[start:end]
		ids := make([]int64, 0, len(chunk))
		for _, source := range chunk {
			ids = append(ids, source.ID)
		}
		previous := make(map[int64]entities.UsageEvent, len(chunk))
		for _, localTable := range repository.CoworkerEventTables {
			var existing []entities.UsageEvent
			if err := db.Table(localTable).Select(rollupProjectionColumns).Where("source_event_id IN ?", ids).Find(&existing).Error; err != nil {
				return fmt.Errorf("load existing %s rows for rollup change check: %w", localTable, err)
			}
			for _, row := range existing {
				if row.SourceEventID == nil {
					continue
				}
				if _, found := previous[*row.SourceEventID]; !found {
					previous[*row.SourceEventID] = row
				}
			}
		}
		for _, source := range chunk {
			old, exists := previous[source.ID]
			if !exists {
				continue
			}
			next := mapSourceEvent(table, source)
			if !repository.RollupProjectionChanged(old, next) {
				continue
			}
			if err := set.AddTimestamp(old.Timestamp); err != nil {
				return err
			}
			if err := set.AddTimestamp(next.Timestamp); err != nil {
				return err
			}
		}
	}
	return nil
}

// forEachPhantomPage streams the rows of one local table that came from sourceTable and that a
// replacement is about to delete, in keyset pages, so
// the phantom set never has to fit in memory at once. Each page is handed to visit before
// the next one is read; the caller must finish visiting before deleting these rows.
func forEachPhantomPage(tx *gorm.DB, localTable, sourceTable string, visit func(phantoms []entities.UsageEvent) error) error {
	var afterID int64
	for {
		var page []entities.UsageEvent
		if err := tx.Table(localTable).Select("id, timestamp").
			Where("source_table = ? AND id > ? AND source_event_id NOT IN (SELECT id FROM reconcile_staged_ids)", sourceTable, afterID).
			Order("id ASC").Limit(rollupPhantomPageSize).
			Find(&page).Error; err != nil {
			return fmt.Errorf("stream phantom rows of %s in %s: %w", sourceTable, localTable, err)
		}
		if len(page) == 0 {
			return nil
		}
		if err := visit(page); err != nil {
			return err
		}
		afterID = page[len(page)-1].ID
		if len(page) < rollupPhantomPageSize {
			return nil
		}
	}
}

// pauseRollups holds the aggregation runner only when rows under counted buckets change.
// Without a runner-backed gate there is no concurrent aggregation to exclude.
func (s *Scheduler) pauseRollups(ctx context.Context, needed bool) (func(), error) {
	if !needed || s.rollupGate == nil {
		return func() {}, nil
	}
	resume, err := s.rollupGate.Pause(ctx)
	if err != nil {
		return nil, fmt.Errorf("pause aggregation for rollup repair: %w", err)
	}
	if resume == nil {
		return func() {}, nil
	}
	return resume, nil
}

// commitBatch upserts one source batch. When the batch changes the aggregated projection of
// rows that already contribute to rollups, the affected buckets are repaired in the same
// transaction while aggregation is paused.
func (s *Scheduler) commitBatch(ctx context.Context, table string, batch []SourceEvent) ([]entities.UsageEvent, error) {
	changed := repository.NewRollupRepairSet()
	if err := collectRollupChanges(s.db.WithContext(ctx), table, batch, changed); err != nil {
		return nil, err
	}
	resume, err := s.pauseRollups(ctx, changed.Len() > 0)
	if err != nil {
		return nil, err
	}
	defer resume()
	var committed []entities.UsageEvent
	err = s.db.WithContext(ctx).Transaction(func(tx *gorm.DB) error {
		inserted, err := UpsertEventsTx(tx, s.cost, table, batch)
		if err != nil {
			return err
		}
		if err := repository.RepairCoworkerRollupBuckets(ctx, tx, changed, time.Now()); err != nil {
			return err
		}
		committed = inserted
		return nil
	})
	if err != nil {
		return nil, err
	}
	if len(committed) > 0 {
		s.roundCommitted = true
		s.archiveMoveDue = s.archiveMoveDue || table == archiveLane
	}
	return committed, nil
}
