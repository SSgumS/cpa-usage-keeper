package coworkersync

import (
	"database/sql"
	"errors"
	"slices"
	"time"

	"cpa-usage-keeper/internal/repository"
	"cpa-usage-keeper/internal/timeutil"
	"github.com/sirupsen/logrus"
)

// syncRoundLogMessage is the Info line written at first success, recovery and
// every syncReportInterval.
const syncRoundLogMessage = "coworker sync round"

const syncReportInterval = 10 * time.Minute

// reportedRowTables are counted in each summary line; only counts are logged.
var reportedRowTables = []string{
	"usage_events", archiveLane,
	"cpa_api_keys", "usage_identities", "quota_cycles", "quota_percent_segments", "error_events",
}

// Results of a summary line. A partial round copied events but at least one
// mirrored table failed.
const (
	syncResultOK      = "ok"
	syncResultPartial = "partial"
	syncResultFailed  = "failed"
)

// syncReport remembers the last summary line and whether the previous round was
// healthy, so the line appears at first success, at recovery and then on the
// interval.
type syncReport struct {
	everHealthy  bool
	wasUnhealthy bool
	lastLoggedAt time.Time
}

// reportRound writes the summary line when one is due. A round is healthy when
// the event lanes and every mirror lane succeeded.
func (s *Scheduler) reportRound(startedAt time.Time, eventErr error) {
	now := s.now()
	failed := s.failedLaneNames()
	healthy := eventErr == nil && len(failed) == 0
	firstSuccess := healthy && !s.report.everHealthy
	recovered := healthy && s.report.wasUnhealthy
	due := s.report.lastLoggedAt.IsZero() || now.Sub(s.report.lastLoggedAt) >= syncReportInterval
	s.report.everHealthy = s.report.everHealthy || healthy
	s.report.wasUnhealthy = !healthy
	if !firstSuccess && !recovered && !due {
		return
	}
	s.report.lastLoggedAt = now

	result, errorClass := syncResultOK, ""
	switch {
	case eventErr != nil:
		result, errorClass = syncResultFailed, classifyLaneError(eventErr)
		if errors.Is(eventErr, ErrContinuityLost) {
			errorClass = ErrorClassContinuityLost
		}
	case len(failed) > 0:
		result = syncResultPartial
	}
	fields := logrus.Fields{
		"result":                   result,
		"error_class":              errorClass,
		"duration_ms":              now.Sub(startedAt).Milliseconds(),
		"tables_in_error":          append(s.failedEventTables(), failed...),
		"newest_event_age_seconds": s.newestEventAgeSeconds(now),
	}
	for _, table := range reportedRowTables {
		count, err := s.countCopiedRows(table)
		if err != nil {
			logrus.WithError(err).WithField("table", table).Warn("coworker sync row count failed")
			continue
		}
		fields["rows_"+table] = count
	}
	logrus.WithFields(fields).Info(syncRoundLogMessage)
}

// countCopiedRows counts the local copies of one of main's tables. An event is counted under the main
// table that holds it, which its label names, also while it waits in usage_events for the local archive.
func (s *Scheduler) countCopiedRows(table string) (int64, error) {
	var total int64
	if !slices.Contains(eventLanes, table) {
		err := s.db.Table(table).Count(&total).Error
		return total, err
	}
	for _, localTable := range repository.CoworkerEventTables {
		var count int64
		if err := s.db.Table(localTable).Where("source_table = ?", table).Count(&count).Error; err != nil {
			return 0, err
		}
		total += count
	}
	return total, nil
}

// failedEventTables names the event tables when their pass failed: they are
// copied in one pass that stops at the first error. A missing source is not a
// table fault and names none.
func (s *Scheduler) failedEventTables() []string {
	if s.Status().EventErrorClass == "" {
		return nil
	}
	tables := []string{"usage_events"}
	// Main may have no archive table; its cursor exists only after a copy.
	if _, copied, err := s.state.Cursor(archiveLane); err == nil && copied {
		tables = append(tables, archiveLane)
	}
	return tables
}

// newestEventAgeSeconds is -1 when the coworker holds no events yet.
func (s *Scheduler) newestEventAgeSeconds(now time.Time) float64 {
	var stored string
	err := s.db.Raw(`SELECT +timestamp FROM usage_events ORDER BY timestamp DESC LIMIT 1`).Row().Scan(&stored)
	if errors.Is(err, sql.ErrNoRows) {
		return -1
	}
	if err != nil {
		logrus.WithError(err).Warn("coworker sync newest event lookup failed")
		return -1
	}
	newest, err := timeutil.ParseStorageTime(stored)
	if err != nil {
		logrus.WithError(err).Warn("coworker sync newest event timestamp unreadable")
		return -1
	}
	return now.Sub(newest).Seconds()
}
