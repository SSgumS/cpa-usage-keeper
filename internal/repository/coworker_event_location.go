package repository

import (
	"context"
	"errors"
	"fmt"

	"cpa-usage-keeper/internal/entities"

	"gorm.io/gorm"
	"gorm.io/plugin/dbresolver"
)

const (
	coworkerCurrentEvents  = "usage_events"
	coworkerArchivedEvents = "usage_events_archive"

	// coworkerArchiveMoveBatch bounds one transaction, so sync does not hold the writer for long.
	coworkerArchiveMoveBatch = 500
)

// CoworkerEventTables are the two local tables that together hold every copied event once.
var CoworkerEventTables = []string{coworkerCurrentEvents, coworkerArchivedEvents}

// PrepareCoworkerEventLocations adds the index that finds an archived event by main's id. It is not a
// migration, because main's own archive table must keep no secondary index. It returns how many of
// main's ids are stored in both local tables; such rows are left alone and only reported.
func PrepareCoworkerEventLocations(ctx context.Context, db *gorm.DB) (int64, error) {
	if db == nil {
		return 0, fmt.Errorf("database is nil")
	}
	if err := db.WithContext(ctx).Exec(`CREATE UNIQUE INDEX IF NOT EXISTS uniq_usage_events_archive_source_event_id
		ON usage_events_archive(source_event_id) WHERE source_event_id IS NOT NULL`).Error; err != nil {
		return 0, fmt.Errorf("index archived events by source id: %w", err)
	}
	var duplicates int64
	if err := db.WithContext(ctx).Table(coworkerArchivedEvents + " AS archived").
		Where("archived.source_event_id IS NOT NULL").
		Where("EXISTS (SELECT 1 FROM usage_events AS stored WHERE stored.source_event_id = archived.source_event_id)").
		Count(&duplicates).Error; err != nil {
		return 0, fmt.Errorf("count events stored in both tables: %w", err)
	}
	return duplicates, nil
}

// LoadCoworkerArchivedEventIDs maps main's ids to local row ids for the events that only the local
// archive holds. An event stored in both tables is left out, so writes keep going to its current row.
func LoadCoworkerArchivedEventIDs(tx *gorm.DB, sourceEventIDs []int64) (map[int64]int64, error) {
	located := make(map[int64]int64)
	for start := 0; start < len(sourceEventIDs); start += sqliteVariableLimit {
		chunk := sourceEventIDs[start:min(start+sqliteVariableLimit, len(sourceEventIDs))]
		var rows []struct {
			ID            int64
			SourceEventID int64
		}
		if err := tx.Table(coworkerArchivedEvents+" AS archived").
			Select("archived.id, archived.source_event_id").
			Where("archived.source_event_id IN ?", chunk).
			Where("NOT EXISTS (SELECT 1 FROM usage_events AS stored WHERE stored.source_event_id = archived.source_event_id)").
			Scan(&rows).Error; err != nil {
			return nil, fmt.Errorf("find events in the local archive: %w", err)
		}
		for _, row := range rows {
			located[row.SourceEventID] = row.ID
		}
	}
	return located, nil
}

// RestoreCoworkerArchivedEvents moves archived rows back to usage_events under the same ids, for
// events that main shows as current again. The caller owns the transaction.
func RestoreCoworkerArchivedEvents(tx *gorm.DB, ids []int64) error {
	for start := 0; start < len(ids); start += sqliteVariableLimit {
		chunk := ids[start:min(start+sqliteVariableLimit, len(ids))]
		if err := moveCoworkerEventRows(tx, coworkerArchivedEvents, coworkerCurrentEvents, chunk); err != nil {
			return err
		}
	}
	return nil
}

// CoworkerArchiveMove reports one pass over the events that wait for the local archive.
type CoworkerArchiveMove struct {
	Moved int64
	// Waiting is true when a labelled event is still above an aggregation position.
	Waiting bool
}

// MoveCoworkerEventsToArchive moves the rows that carry main's archive label from usage_events to
// usage_events_archive with every column unchanged. Aggregation reads only usage_events, so a row
// stays until overview, activity and latency have all counted it. Each batch is its own transaction
// and nothing records progress, so an interrupted pass continues with the rows that are left.
func MoveCoworkerEventsToArchive(ctx context.Context, db *gorm.DB) (CoworkerArchiveMove, error) {
	if db == nil {
		return CoworkerArchiveMove{}, fmt.Errorf("database is nil")
	}
	var move CoworkerArchiveMove
	for {
		if err := ctx.Err(); err != nil {
			return move, err
		}
		moved := 0
		err := db.Clauses(dbresolver.Write).WithContext(ctx).Transaction(func(tx *gorm.DB) error {
			positions, err := LoadUsageAggregationCheckpointSnapshot(ctx, tx)
			if err != nil {
				return err
			}
			counted := min(positions.OverviewCursor, positions.ActivityCursor, positions.LatencyCursor)
			var ids []int64
			if err := movableCoworkerEvents(tx).Where("events.id <= ?", counted).
				Order("events.id ASC").Limit(coworkerArchiveMoveBatch).
				Pluck("events.id", &ids).Error; err != nil {
				return fmt.Errorf("find events to archive: %w", err)
			}
			moved = len(ids)
			if moved > 0 {
				return moveCoworkerEventRows(tx, coworkerCurrentEvents, coworkerArchivedEvents, ids)
			}
			var waiting int64
			if err := movableCoworkerEvents(tx).Where("events.id > ?", counted).
				Limit(1).Pluck("events.id", &waiting).Error; err != nil {
				return fmt.Errorf("find events waiting for aggregation: %w", err)
			}
			move.Waiting = waiting > 0
			return nil
		})
		if err != nil {
			return move, err
		}
		if moved == 0 {
			return move, nil
		}
		move.Moved += int64(moved)
	}
}

// movableCoworkerEvents selects labelled rows. A row whose id or source id the archive already holds
// is skipped: moving it would fail, and one such row would stop every later round.
func movableCoworkerEvents(tx *gorm.DB) *gorm.DB {
	return tx.Table(coworkerCurrentEvents+" AS events").
		Where("events.source_table = ?", coworkerArchivedEvents).
		Where("NOT EXISTS (SELECT 1 FROM usage_events_archive AS stored WHERE stored.id = events.id)").
		Where("NOT EXISTS (SELECT 1 FROM usage_events_archive AS stored WHERE stored.source_event_id = events.source_event_id)")
}

func moveCoworkerEventRows(tx *gorm.DB, from, to string, ids []int64) error {
	columns := entities.UsageEventStorageColumns
	inserted := tx.Exec(fmt.Sprintf("INSERT INTO %s (%s) SELECT %s FROM %s WHERE id IN ?", to, columns, columns, from), ids)
	if inserted.Error != nil {
		return fmt.Errorf("copy events from %s to %s: %w", from, to, inserted.Error)
	}
	deleted := tx.Exec(fmt.Sprintf("DELETE FROM %s WHERE id IN ?", from), ids)
	if deleted.Error != nil {
		return fmt.Errorf("remove moved events from %s: %w", from, deleted.Error)
	}
	want := int64(len(ids))
	if inserted.RowsAffected != want || deleted.RowsAffected != want {
		return fmt.Errorf("move events from %s to %s: copied %d and removed %d of %d", from, to, inserted.RowsAffected, deleted.RowsAffected, want)
	}
	return nil
}

// FindCoworkerEventBySourceID returns the copied event with main's id from either local table.
func FindCoworkerEventBySourceID(ctx context.Context, db *gorm.DB, sourceEventID int64) (entities.UsageEvent, bool, error) {
	for _, table := range CoworkerEventTables {
		var event entities.UsageEvent
		err := db.WithContext(ctx).Table(table).Where("source_event_id = ?", sourceEventID).Take(&event).Error
		if errors.Is(err, gorm.ErrRecordNotFound) {
			continue
		}
		if err != nil {
			return entities.UsageEvent{}, false, fmt.Errorf("load copied event %d: %w", sourceEventID, err)
		}
		return event, true, nil
	}
	return entities.UsageEvent{}, false, nil
}
