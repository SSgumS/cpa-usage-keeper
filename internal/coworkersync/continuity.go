package coworkersync

import (
	"context"
	"errors"
	"fmt"

	"cpa-usage-keeper/internal/entities"
	"gorm.io/gorm"
)

// ErrContinuityLost reports that a freshly opened Main source no longer
// continues the event history recorded in the coworker cursors: its ids fell
// below stored progress, or the event at a cursor anchor has a different
// identity. Sync fails closed and never rewrites local rows. Recovery needs the
// correct original source restored, or an operator investigation; no reconcile
// command exists and nothing resets automatically.
var ErrContinuityLost = errors.New("coworker source continuity lost; restore the original source or investigate")

const archiveLane = "usage_events_archive"

// eventLanes are the Main tables whose source ids feed coworker cursors.
var eventLanes = []string{"usage_events", archiveLane}

// laneAvailable reports whether a lane can hold rows in this source. Only the
// archive lane is optional; a failed probe is an error, never an absent lane.
func laneAvailable(ctx context.Context, src *SourceReader, lane string) (bool, error) {
	if lane != archiveLane {
		return true, nil
	}
	return src.HasArchive(ctx)
}

// ensureSourceContinuity probes each source handle once, before any cursor is
// trusted. Replacement, restoration from an older copy, and id reuse all fail
// here instead of silently resuming from stale ids. Moves between active and
// archive keep their ids, so the probe reads ids across both lanes.
func (s *Scheduler) ensureSourceContinuity(ctx context.Context, src *SourceReader) error {
	s.sourceMu.Lock()
	verified := s.verifiedSource == src
	s.sourceMu.Unlock()
	if verified {
		return nil
	}
	if err := s.verifySourceContinuity(ctx, src); err != nil {
		return err
	}
	s.sourceMu.Lock()
	s.verifiedSource = src
	s.sourceMu.Unlock()
	return nil
}

func (s *Scheduler) verifySourceContinuity(ctx context.Context, src *SourceReader) error {
	anchors, storedMax, err := s.storedCursorAnchors()
	if err != nil {
		return err
	}
	if len(anchors) == 0 {
		return nil
	}
	sourceMax, err := sourceMaxEventID(ctx, src)
	if err != nil {
		return err
	}
	if sourceMax < storedMax {
		return fmt.Errorf("%w: source max id %d is below stored cursor %d", ErrContinuityLost, sourceMax, storedMax)
	}
	for _, anchorID := range anchors {
		if err := s.verifyAnchorIdentity(ctx, src, anchorID); err != nil {
			return err
		}
	}
	return nil
}

// storedCursorAnchors returns the distinct positive lane cursors and the highest
// of them. Lanes that never ran have no cursor and cannot contradict the source.
func (s *Scheduler) storedCursorAnchors() ([]int64, int64, error) {
	var anchors []int64
	seen := make(map[int64]bool)
	var storedMax int64
	for _, lane := range eventLanes {
		cursor, found, err := s.state.Cursor(lane)
		if err != nil {
			return nil, 0, err
		}
		if !found || cursor.LastProcessedID <= 0 {
			continue
		}
		if cursor.LastProcessedID > storedMax {
			storedMax = cursor.LastProcessedID
		}
		if !seen[cursor.LastProcessedID] {
			seen[cursor.LastProcessedID] = true
			anchors = append(anchors, cursor.LastProcessedID)
		}
	}
	return anchors, storedMax, nil
}

func sourceMaxEventID(ctx context.Context, src *SourceReader) (int64, error) {
	var maxID int64
	for _, lane := range eventLanes {
		present, err := laneAvailable(ctx, src, lane)
		if err != nil {
			return 0, err
		}
		if !present {
			continue
		}
		laneMax, err := src.ReadMaxID(ctx, lane)
		if err != nil {
			return 0, err
		}
		if laneMax > maxID {
			maxID = laneMax
		}
	}
	return maxID, nil
}

// verifyAnchorIdentity compares the coworker event stored under a cursor id with
// the source row carrying that id. A missing source row is not contrary evidence,
// because retention may prune rows; a present row with a different identity is.
func (s *Scheduler) verifyAnchorIdentity(ctx context.Context, src *SourceReader, anchorID int64) error {
	var stored entities.UsageEvent
	err := s.db.WithContext(ctx).Where("source_event_id = ?", anchorID).First(&stored).Error
	if errors.Is(err, gorm.ErrRecordNotFound) {
		return nil
	}
	if err != nil {
		return fmt.Errorf("load coworker anchor event %d: %w", anchorID, err)
	}
	sourceEvent, found, err := readSourceEventByID(ctx, src, anchorID)
	if err != nil {
		return err
	}
	if !found {
		return nil
	}
	if stored.Timestamp.UTC().Equal(sourceEvent.Timestamp.UTC()) && stored.RequestID == sourceEvent.RequestID {
		return nil
	}
	return fmt.Errorf("%w: source event %d identity differs from stored anchor", ErrContinuityLost, anchorID)
}

func readSourceEventByID(ctx context.Context, src *SourceReader, id int64) (SourceEvent, bool, error) {
	for _, lane := range eventLanes {
		present, err := laneAvailable(ctx, src, lane)
		if err != nil {
			return SourceEvent{}, false, err
		}
		if !present {
			continue
		}
		events, err := src.ReadEventsByIDAfter(ctx, lane, id-1, 1)
		if err != nil {
			return SourceEvent{}, false, err
		}
		if len(events) == 1 && events[0].ID == id {
			return events[0], true, nil
		}
	}
	return SourceEvent{}, false, nil
}
