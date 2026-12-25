package coworkersync

import (
	"context"
	"database/sql"
	"errors"
	"os"
	"path/filepath"
	"runtime"
	"testing"
	"time"

	"gorm.io/gorm"
)

type seededEvent struct {
	table     string
	id        int64
	requestID string
}

func seedSourceEvents(t *testing.T, db *sql.DB, events []seededEvent) {
	t.Helper()
	// A restored cursor anchor must retain its timestamp even across slow sync rounds.
	base := time.Date(2025, 1, 1, 0, 0, 0, 0, time.UTC)
	for _, event := range events {
		insertSourceEvent(t, db, event.table, event.id, base.Add(time.Duration(event.id)*time.Minute), "model-x", event.requestID)
	}
}

func replaceSourceFile(t *testing.T, scheduler *Scheduler, sourcePath string, sourceDB *sql.DB, withArchive bool, events []seededEvent) {
	t.Helper()
	staging := filepath.Join(filepath.Dir(sourcePath), "replacement.db")
	_, db := createSourceDBAt(t, staging, withArchive)
	seedSourceEvents(t, db, events)
	if err := db.Close(); err != nil {
		t.Fatalf("close replacement database: %v", err)
	}
	if err := sourceDB.Close(); err != nil {
		t.Fatalf("close original database: %v", err)
	}
	// Windows blocks replacement while SQLite holds the file open. Elsewhere
	// keep the reader alive to exercise detection of a changed file identity.
	if runtime.GOOS == "windows" {
		scheduler.dropSource()
	}
	if err := os.Rename(staging, sourcePath); err != nil {
		t.Fatalf("replace source file: %v", err)
	}
}

func newContinuityScheduler(t *testing.T, sourcePath string, db *gorm.DB) *Scheduler {
	t.Helper()
	opener := func(context.Context) (*SourceReader, error) { return OpenSourceReadOnly(sourcePath) }
	scheduler := NewSchedulerWithOpener(opener, db, &fakeCost{}, &recordingCommitter{}, SchedulerOptions{
		Interval:    time.Minute,
		ReadOverlap: 30 * time.Minute,
		StaleAfter:  15 * time.Minute,
		PageSize:    100,
		WorkDir:     t.TempDir(),
	})
	t.Cleanup(func() { _ = scheduler.Close() })
	return scheduler
}

func usageCursorID(t *testing.T, db *gorm.DB) int64 {
	t.Helper()
	cursor, found, err := NewSyncStateStore(db).Cursor("usage_events")
	if err != nil || !found {
		t.Fatalf("load usage_events cursor: found=%v err=%v", found, err)
	}
	return cursor.LastProcessedID
}

func TestSchemaQueryErrorKeepsValidatedFlagAndIsNotSchemaDrift(t *testing.T) {
	sourcePath, _ := createSourceDB(t, false)
	reader, err := OpenSourceReadOnly(sourcePath)
	if err != nil {
		t.Fatalf("open source: %v", err)
	}
	validateSourceForTest(t, reader)
	if err := reader.db.Close(); err != nil {
		t.Fatalf("close handle database: %v", err)
	}
	err = reader.ValidateSourceSchema(context.Background())
	if err == nil {
		t.Fatal("validation on a closed handle passed")
	}
	if errors.Is(err, ErrUnknownSourceSchema) {
		t.Fatalf("query error labelled as unknown schema: %v", err)
	}
	if err := reader.requireEventSchema(); err != nil {
		t.Fatalf("query error cleared a passing schema validation: %v", err)
	}
}

func TestUnchangedSourceRestartPassesContinuityProbe(t *testing.T) {
	sourcePath, sourceDB := createSourceDB(t, true)
	seedSourceEvents(t, sourceDB, []seededEvent{
		{table: "usage_events", id: 1, requestID: "req-1"},
		{table: "usage_events", id: 2, requestID: "req-2"},
		{table: "usage_events", id: 3, requestID: "req-3"},
	})
	db := openTestCoworkerDB(t)
	first := newContinuityScheduler(t, sourcePath, db)
	if err := first.runRound(context.Background()); err != nil {
		t.Fatalf("initial round: %v", err)
	}
	if got := usageCursorID(t, db); got != 3 {
		t.Fatalf("cursor after initial round = %d, want 3", got)
	}

	restarted := newContinuityScheduler(t, sourcePath, db)
	if err := restarted.runRound(context.Background()); err != nil {
		t.Fatalf("restart against unchanged source must pass continuity: %v", err)
	}
}

func TestRegressedReplacementFailsClosedAndPreservesLocalRows(t *testing.T) {
	sourcePath, sourceDB := createSourceDB(t, false)
	seedSourceEvents(t, sourceDB, []seededEvent{
		{table: "usage_events", id: 1, requestID: "req-1"},
		{table: "usage_events", id: 2, requestID: "req-2"},
		{table: "usage_events", id: 3, requestID: "req-3"},
	})
	db := openTestCoworkerDB(t)
	scheduler := newContinuityScheduler(t, sourcePath, db)
	if err := scheduler.runRound(context.Background()); err != nil {
		t.Fatalf("initial round: %v", err)
	}

	replaceSourceFile(t, scheduler, sourcePath, sourceDB, false, []seededEvent{
		{table: "usage_events", id: 1, requestID: "req-1"},
		{table: "usage_events", id: 2, requestID: "req-2"},
	})
	for round := 1; round <= 2; round++ {
		err := scheduler.runRound(context.Background())
		if !errors.Is(err, ErrContinuityLost) {
			t.Fatalf("round %d: expected ErrContinuityLost for regressed source, got %v", round, err)
		}
		if class := scheduler.Status().LastErrorClass; class != ErrorClassContinuityLost {
			t.Fatalf("round %d: error class = %q, want %q", round, class, ErrorClassContinuityLost)
		}
	}
	if got := countCoworkerEvents(t, db); got != 3 {
		t.Fatalf("local rows changed under continuity loss: count=%d, want 3", got)
	}
	if got := usageCursorID(t, db); got != 3 {
		t.Fatalf("cursor advanced under continuity loss: %d, want 3", got)
	}
}

func TestReusedIdentityAtCursorAnchorFailsClosed(t *testing.T) {
	sourcePath, sourceDB := createSourceDB(t, false)
	seedSourceEvents(t, sourceDB, []seededEvent{
		{table: "usage_events", id: 1, requestID: "req-1"},
		{table: "usage_events", id: 2, requestID: "req-2"},
		{table: "usage_events", id: 3, requestID: "req-3"},
	})
	db := openTestCoworkerDB(t)
	scheduler := newContinuityScheduler(t, sourcePath, db)
	if err := scheduler.runRound(context.Background()); err != nil {
		t.Fatalf("initial round: %v", err)
	}

	replaceSourceFile(t, scheduler, sourcePath, sourceDB, false, []seededEvent{
		{table: "usage_events", id: 1, requestID: "req-1"},
		{table: "usage_events", id: 2, requestID: "req-2"},
		{table: "usage_events", id: 3, requestID: "req-reused"},
		{table: "usage_events", id: 4, requestID: "req-4"},
		{table: "usage_events", id: 5, requestID: "req-5"},
	})
	if err := scheduler.runRound(context.Background()); !errors.Is(err, ErrContinuityLost) {
		t.Fatalf("expected ErrContinuityLost for reused anchor id, got %v", err)
	}
	if event := loadCoworkerEvent(t, db, 3); event.RequestID != "req-3" {
		t.Fatalf("reused source id overwrote unrelated event: request_id=%q", event.RequestID)
	}
}

func TestIdenticalRestoreAndArchiveMoveRemainContinuous(t *testing.T) {
	sourcePath, sourceDB := createSourceDB(t, true)
	seedSourceEvents(t, sourceDB, []seededEvent{
		{table: "usage_events", id: 1, requestID: "req-1"},
		{table: "usage_events", id: 2, requestID: "req-2"},
		{table: "usage_events", id: 3, requestID: "req-3"},
	})
	db := openTestCoworkerDB(t)
	scheduler := newContinuityScheduler(t, sourcePath, db)
	if err := scheduler.runRound(context.Background()); err != nil {
		t.Fatalf("initial round: %v", err)
	}

	// Hot-to-archive move keeps id 3; a new row arrives after the restore.
	replaceSourceFile(t, scheduler, sourcePath, sourceDB, true, []seededEvent{
		{table: "usage_events", id: 1, requestID: "req-1"},
		{table: "usage_events", id: 2, requestID: "req-2"},
		{table: "usage_events_archive", id: 3, requestID: "req-3"},
		{table: "usage_events", id: 4, requestID: "req-4"},
	})
	if err := scheduler.runRound(context.Background()); err != nil {
		t.Fatalf("restored copy with archive move must remain continuous: %v", err)
	}
	if got := countCoworkerEvents(t, db); got != 4 {
		t.Fatalf("expected row 4 imported after continuous restore, count=%d", got)
	}
}

func TestHasArchivePropagatesProbeFailureButNotAbsentTable(t *testing.T) {
	withoutArchive, _ := createSourceDB(t, false)
	absentReader, err := OpenSourceReadOnly(withoutArchive)
	if err != nil {
		t.Fatalf("open source without archive: %v", err)
	}
	t.Cleanup(func() { _ = absentReader.Close() })
	hasArchive, err := absentReader.HasArchive(context.Background())
	if err != nil || hasArchive {
		t.Fatalf("absent archive table must report false without error: has=%v err=%v", hasArchive, err)
	}

	sourcePath, _ := createSourceDB(t, true)
	closedReader, err := OpenSourceReadOnly(sourcePath)
	if err != nil {
		t.Fatalf("open source: %v", err)
	}
	if err := closedReader.Close(); err != nil {
		t.Fatalf("close source: %v", err)
	}
	if _, err := closedReader.HasArchive(context.Background()); err == nil {
		t.Fatal("failed archive probe must surface as an error, not as an absent archive")
	}
}
