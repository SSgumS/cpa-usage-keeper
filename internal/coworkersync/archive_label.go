package coworkersync

import (
	"context"
	"fmt"
	"time"

	"cpa-usage-keeper/internal/repository"
)

const (
	relabelBatchSize   = 500
	hotSourceTable     = "usage_events"
	archiveSourceTable = "usage_events_archive"
)

// archiveEvents makes the local tables follow main's: an event that main holds in its archive moves
// to the local usage_events_archive. The archive label on a row in usage_events means that the row
// still waits for this move.
func (s *Scheduler) archiveEvents(ctx context.Context, src *SourceReader, now time.Time) error {
	if err := s.relabelArchivedEvents(ctx, src, now); err != nil {
		return err
	}
	if !s.archiveMoveDue {
		return nil
	}
	move, err := repository.MoveCoworkerEventsToArchive(ctx, s.db)
	if move.Moved > 0 {
		s.roundCommitted = true
	}
	if err != nil {
		return err
	}
	s.archiveMoveDue = move.Waiting
	return nil
}

// relabelArchivedEvents moves the source_table label of local rows that main has archived.
// The archive lane reads ids above its cursor, and main archives by time, so a moved event can
// have an id below that cursor and would keep the hot label until a full reconcile. Only the
// label changes: row id, cost, pricing revision and rollups stay as they are.
func (s *Scheduler) relabelArchivedEvents(ctx context.Context, src *SourceReader, now time.Time) error {
	// Same date text and comparison as main's archive move, so the local candidates are the rows main would move.
	cutoff := repository.UsageEventsArchiveCutoff(now).Format(time.DateOnly)
	var afterSourceID int64
	for {
		var ids []int64
		if err := s.db.WithContext(ctx).Table("usage_events").
			Where("source_table = ? AND timestamp < ? AND source_event_id > ?", hotSourceTable, cutoff, afterSourceID).
			Order("source_event_id ASC").
			Limit(relabelBatchSize).
			Pluck("source_event_id", &ids).Error; err != nil {
			return fmt.Errorf("load hot events for archive relabel: %w", err)
		}
		if len(ids) == 0 {
			return nil
		}
		afterSourceID = ids[len(ids)-1]
		present, err := src.ReadPresentHotEventIDs(ctx, ids)
		if err != nil {
			return err
		}
		var archived []int64
		for _, id := range ids {
			if !present[id] {
				archived = append(archived, id)
			}
		}
		if len(archived) > 0 {
			if err := s.db.WithContext(ctx).Exec(
				fmt.Sprintf("UPDATE usage_events SET source_table = ? WHERE source_table = ? AND source_event_id IN (%s)", placeholders(len(archived))),
				append([]any{archiveSourceTable, hotSourceTable}, idArgs(archived)...)...,
			).Error; err != nil {
				return fmt.Errorf("relabel archived events: %w", err)
			}
			s.archiveMoveDue = true
		}
		if len(ids) < relabelBatchSize {
			return nil
		}
	}
}
