package coworkersync

import (
	"errors"
	"time"
)

// RuntimeStatus is the concurrency-safe snapshot of the scheduler's source
// connection and synchronization progress, consumed by coworker freshness
// payloads.
type RuntimeStatus struct {
	StartedAt          time.Time  `json:"started_at"`
	LastAttemptAt      *time.Time `json:"last_attempt_at"`
	SourceAvailable    bool       `json:"source_available"`
	LastErrorClass     string     `json:"last_error_class"`
	FirstSyncCompleted bool       `json:"first_sync_completed"`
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
	return status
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
