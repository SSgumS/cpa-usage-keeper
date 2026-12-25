package coworkersync

import (
	"errors"
	"time"
)

// RuntimeStatus is the concurrency-safe snapshot of the scheduler's source
// connection and synchronization progress, consumed by coworker freshness
// payloads and the admin sync state.
type RuntimeStatus struct {
	StartedAt          time.Time    `json:"started_at"`
	LastAttemptAt      *time.Time   `json:"last_attempt_at"`
	SourceAvailable    bool         `json:"source_available"`
	LastErrorClass     string       `json:"last_error_class"`
	EventErrorClass    string       `json:"event_error_class"`
	FirstSyncCompleted bool         `json:"first_sync_completed"`
	Lanes              []LaneStatus `json:"lanes"`
}

// Lane states reported in LaneStatus.State.
const (
	LaneStatePending = "pending"
	LaneStateOK      = "ok"
	LaneStateError   = "error"
)

// LaneStatus is the state of one mirrored table. ErrorClass carries a class
// only, never the raw error text.
type LaneStatus struct {
	Name          string     `json:"name"`
	State         string     `json:"state"`
	ErrorClass    string     `json:"error_class"`
	LastSuccessAt *time.Time `json:"last_success_at"`
	RowsWritten   int64      `json:"rows_written"`
}

// Error classes surfaced through RuntimeStatus.LastErrorClass.
const (
	ErrorClassSourceUnavailable = "source_unavailable"
	ErrorClassSourceIO          = "source_io"
	ErrorClassSourceSchema      = "source_schema"
	ErrorClassContinuityLost    = "continuity_lost"
	ErrorClassSameFile          = "same_file"
	ErrorClassStaging           = "staging"
	ErrorClassSync              = "sync"
	ErrorClassPricing           = "pricing"
)

// ErrSourceUnavailable reports that Main SQLite is not currently open or the
// scheduler has been closed.
var ErrSourceUnavailable = errors.New("coworker source is unavailable")

func newLaneStatuses() []LaneStatus {
	lanes := make([]LaneStatus, 0, len(mirrorLaneNames))
	for _, name := range mirrorLaneNames {
		lanes = append(lanes, LaneStatus{Name: name, State: LaneStatePending})
	}
	return lanes
}

func (s *Scheduler) Status() RuntimeStatus {
	if s == nil {
		return RuntimeStatus{}
	}
	s.statusMu.RLock()
	defer s.statusMu.RUnlock()
	status := s.status
	if status.LastAttemptAt != nil {
		attempt := *status.LastAttemptAt
		status.LastAttemptAt = &attempt
	}
	status.Lanes = make([]LaneStatus, len(s.status.Lanes))
	for i, lane := range s.status.Lanes {
		if lane.LastSuccessAt != nil {
			success := *lane.LastSuccessAt
			lane.LastSuccessAt = &success
		}
		status.Lanes[i] = lane
	}
	return status
}

func (s *Scheduler) laneStatus(name string) LaneStatus {
	s.statusMu.RLock()
	defer s.statusMu.RUnlock()
	for _, lane := range s.status.Lanes {
		if lane.Name == name {
			return lane
		}
	}
	return LaneStatus{Name: name}
}

// recordLane stores one lane pass. A failed pass keeps the last success time.
func (s *Scheduler) recordLane(name string, rows int64, err error, now time.Time) {
	s.statusMu.Lock()
	defer s.statusMu.Unlock()
	for i := range s.status.Lanes {
		lane := &s.status.Lanes[i]
		if lane.Name != name {
			continue
		}
		lane.RowsWritten = rows
		if err != nil {
			lane.State = LaneStateError
			lane.ErrorClass = classifyLaneError(err)
			return
		}
		success := now
		lane.State = LaneStateOK
		lane.ErrorClass = ""
		lane.LastSuccessAt = &success
		return
	}
}

// recordEventRound stores the event tables' result of a finished round. Unlike
// LastErrorClass it survives into the next attempt. A missing source is not a
// table fault, so it leaves the class empty.
func (s *Scheduler) recordEventRound(err error) {
	s.statusMu.Lock()
	defer s.statusMu.Unlock()
	switch {
	case err == nil || !s.status.SourceAvailable:
		s.status.EventErrorClass = ""
	case errors.Is(err, ErrContinuityLost):
		s.status.EventErrorClass = ErrorClassContinuityLost
	default:
		s.status.EventErrorClass = classifyLaneError(err)
	}
}

func (s *Scheduler) failedLaneNames() []string {
	s.statusMu.RLock()
	defer s.statusMu.RUnlock()
	var failed []string
	for _, lane := range s.status.Lanes {
		if lane.State == LaneStateError {
			failed = append(failed, lane.Name)
		}
	}
	return failed
}

func classifyLaneError(err error) string {
	if class := classifySourceError(err); class != "" {
		return class
	}
	return ErrorClassSync
}

func (s *Scheduler) markStarted(now time.Time) {
	s.statusMu.Lock()
	defer s.statusMu.Unlock()
	s.status.StartedAt = now
}

func (s *Scheduler) recordSourceAttempt(available bool, class string, now time.Time) {
	s.statusMu.Lock()
	defer s.statusMu.Unlock()
	s.status.LastAttemptAt = &now
	s.status.SourceAvailable = available
	if available {
		s.status.LastErrorClass = ""
	} else if class != "" {
		s.status.LastErrorClass = class
	}
}

func (s *Scheduler) setErrorClass(class string) {
	s.statusMu.Lock()
	defer s.statusMu.Unlock()
	s.status.LastErrorClass = class
}

func (s *Scheduler) markSyncSuccess() {
	s.statusMu.Lock()
	defer s.statusMu.Unlock()
	s.status.LastErrorClass = ""
	s.status.FirstSyncCompleted = true
}

func (s *Scheduler) markFirstSyncCompleted() {
	s.statusMu.Lock()
	defer s.statusMu.Unlock()
	s.status.FirstSyncCompleted = true
}
