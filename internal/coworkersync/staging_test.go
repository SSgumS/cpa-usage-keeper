package coworkersync

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestStagingRefusedWhenFreeSpaceInsufficient(t *testing.T) {
	sourcePath, sourceDB := createSourceDB(t, false)
	insertSourceEvent(t, sourceDB, "usage_events", 1, time.Now(), "gpt-4o", "req-1")
	reader, err := OpenSourceReadOnly(sourcePath)
	if err != nil {
		t.Fatalf("open source: %v", err)
	}
	defer reader.Close()
	validateSourceForTest(t, reader)

	workDir := t.TempDir()
	originalProbe := freeBytesProbe
	freeBytesProbe = func(string) (uint64, error) { return 0, nil }
	t.Cleanup(func() { freeBytesProbe = originalProbe })

	_, err = NewBackupSnapshot(context.Background(), reader, workDir)
	if err == nil {
		t.Fatal("expected staging refusal on insufficient free space")
	}
	if !errors.Is(err, ErrStaging) {
		t.Fatalf("error = %v, want ErrStaging", err)
	}
	if !strings.Contains(err.Error(), "insufficient free space") {
		t.Fatalf("error = %v, want explicit insufficient free space", err)
	}
	root := stagingRoot(workDir)
	if entries, err := os.ReadDir(root); err == nil && len(entries) != 0 {
		t.Fatalf("staging root left %d entries after refusal, want none", len(entries))
	}
}

func TestBackfillRefusedWhenFreeSpaceInsufficientLeavesNoStaging(t *testing.T) {
	sourcePath, sourceDB := createSourceDB(t, false)
	insertSourceEvent(t, sourceDB, "usage_events", 1, time.Now(), "gpt-4o", "req-1")
	workDir := t.TempDir()
	originalProbe := freeBytesProbe
	freeBytesProbe = func(string) (uint64, error) { return 1, nil }
	t.Cleanup(func() { freeBytesProbe = originalProbe })

	db := openTestCoworkerDB(t)
	scheduler := newTestScheduler(t, sourcePath, db, &fakeCost{status: "pending"}, nil, 100)
	scheduler.workDir = workDir
	if err := scheduler.initialBackfill(context.Background()); !errors.Is(err, ErrStaging) {
		t.Fatalf("initialBackfill err = %v, want ErrStaging", err)
	}
	if got := countCoworkerEvents(t, db); got != 0 {
		t.Fatalf("backfill imported %d rows despite staging refusal, want 0", got)
	}
	root := stagingRoot(workDir)
	if entries, err := os.ReadDir(root); err == nil && len(entries) != 0 {
		t.Fatalf("staging dir content left behind after refusal: %v", entries)
	}
}

func TestCleanupRemovesOnlyMarkedStagingDirectories(t *testing.T) {
	workDir := t.TempDir()
	root := stagingRoot(workDir)
	if err := os.MkdirAll(root, 0o700); err != nil {
		t.Fatalf("create staging root: %v", err)
	}
	marked := filepath.Join(root, "backfill-marked")
	if err := os.MkdirAll(marked, 0o700); err != nil {
		t.Fatalf("create marked dir: %v", err)
	}
	if err := os.WriteFile(filepath.Join(marked, stagingMarkerName), []byte(stagingMarkerContent+"\n"), 0o600); err != nil {
		t.Fatalf("write marker: %v", err)
	}
	if err := os.WriteFile(filepath.Join(marked, "main-copy.db"), []byte("stale"), 0o600); err != nil {
		t.Fatalf("write stale copy: %v", err)
	}
	foreign := filepath.Join(root, "foreign-dir")
	if err := os.MkdirAll(foreign, 0o700); err != nil {
		t.Fatalf("create foreign dir: %v", err)
	}
	if err := os.WriteFile(filepath.Join(foreign, "user-data.txt"), []byte("keep me"), 0o600); err != nil {
		t.Fatalf("write foreign file: %v", err)
	}
	wrongMarker := filepath.Join(root, "wrong-marker")
	if err := os.MkdirAll(wrongMarker, 0o700); err != nil {
		t.Fatalf("create wrong marker dir: %v", err)
	}
	if err := os.WriteFile(filepath.Join(wrongMarker, stagingMarkerName), []byte("not-ours"), 0o600); err != nil {
		t.Fatalf("write wrong marker: %v", err)
	}
	looseFile := filepath.Join(root, "loose.txt")
	if err := os.WriteFile(looseFile, []byte("x"), 0o600); err != nil {
		t.Fatalf("write loose file: %v", err)
	}

	if err := CleanupAbandonedStaging(workDir); err != nil {
		t.Fatalf("cleanup: %v", err)
	}
	if _, err := os.Stat(marked); !os.IsNotExist(err) {
		t.Fatalf("marked staging dir was not removed (err=%v)", err)
	}
	if _, err := os.Stat(filepath.Join(foreign, "user-data.txt")); err != nil {
		t.Fatalf("foreign dir was touched: %v", err)
	}
	if _, err := os.Stat(wrongMarker); err != nil {
		t.Fatalf("dir with foreign marker removed: %v", err)
	}
	if _, err := os.Stat(looseFile); err != nil {
		t.Fatalf("loose file in staging root removed: %v", err)
	}
}

func TestRunCleansStaleMarkedStagingAtStartupOnly(t *testing.T) {
	sourcePath, sourceDB := createSourceDB(t, false)
	insertSourceEvent(t, sourceDB, "usage_events", 1, time.Now(), "gpt-4o", "req-1")
	workDir := t.TempDir()
	root := stagingRoot(workDir)
	marked := filepath.Join(root, "backfill-stale")
	if err := os.MkdirAll(marked, 0o700); err != nil {
		t.Fatalf("create stale dir: %v", err)
	}
	if err := os.WriteFile(filepath.Join(marked, stagingMarkerName), []byte(stagingMarkerContent), 0o600); err != nil {
		t.Fatalf("write marker: %v", err)
	}
	foreign := filepath.Join(workDir, "tmp", "other-service")
	if err := os.MkdirAll(foreign, 0o700); err != nil {
		t.Fatalf("create foreign sibling: %v", err)
	}

	db := openTestCoworkerDB(t)
	scheduler := NewSchedulerWithOpener(func(ctx context.Context) (*SourceReader, error) {
		return OpenSourceReadOnly(sourcePath)
	}, db, &fakeCost{status: "pending"}, nil, SchedulerOptions{
		Interval:           20 * time.Millisecond,
		ReadOverlap:        30 * time.Minute,
		StaleAfter:         15 * time.Minute,
		PageSize:           100,
		WorkDir:            workDir,
		MainSQLitePath:     sourcePath,
		CoworkerSQLitePath: filepath.Join(t.TempDir(), "coworker.db"),
	})
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	done := make(chan error, 1)
	go func() { done <- scheduler.Run(ctx) }()
	t.Cleanup(func() {
		cancel()
		<-done
		_ = scheduler.Close()
	})
	waitForStatus(t, scheduler, 5*time.Second, func(s RuntimeStatus) bool { return s.FirstSyncCompleted })
	if _, err := os.Stat(marked); !os.IsNotExist(err) {
		t.Fatalf("stale marked staging not cleaned at startup: %v", err)
	}
	if _, err := os.Stat(foreign); err != nil {
		t.Fatalf("foreign sibling removed: %v", err)
	}
}

func TestNewBackupSnapshotStagesUnderWorkDirAndCleansOnClose(t *testing.T) {
	sourcePath, sourceDB := createSourceDB(t, false)
	insertSourceEvent(t, sourceDB, "usage_events", 1, time.Now(), "gpt-4o", "req-1")
	reader, err := OpenSourceReadOnly(sourcePath)
	if err != nil {
		t.Fatalf("open source: %v", err)
	}
	defer reader.Close()
	validateSourceForTest(t, reader)
	workDir := t.TempDir()
	snapshot, err := NewBackupSnapshot(context.Background(), reader, workDir)
	if err != nil {
		t.Fatalf("NewBackupSnapshot: %v", err)
	}
	root := stagingRoot(workDir)
	rel, err := filepath.Rel(root, snapshot.Path)
	if err != nil || strings.HasPrefix(rel, "..") {
		t.Fatalf("snapshot path %s not under staging root %s", snapshot.Path, root)
	}
	if _, err := os.Stat(filepath.Join(filepath.Dir(snapshot.Path), stagingMarkerName)); err != nil {
		t.Fatalf("marker missing in staging dir: %v", err)
	}
	stagedDir := filepath.Dir(snapshot.Path)
	if err := os.Chmod(workDir, 0o700); err != nil {
		t.Fatalf("chmod workdir: %v", err)
	}
	snapshot.Close()
	if _, err := os.Stat(stagedDir); !os.IsNotExist(err) {
		t.Fatalf("staging dir left after Close: %v", err)
	}
}

func TestReconcileStagingCleanedOnError(t *testing.T) {
	sourcePath, sourceDB := createSourceDB(t, false)
	now := time.Now()
	for id := int64(1); id <= 3; id++ {
		insertSourceEvent(t, sourceDB, "usage_events", id, now, "gpt-4o", fmt.Sprintf("req-%d", id))
	}
	workDir := t.TempDir()
	db := openTestCoworkerDB(t)
	scheduler := newTestScheduler(t, sourcePath, db, &fakeCost{status: "pending"}, nil, 100)
	scheduler.workDir = workDir
	if err := scheduler.syncOnce(context.Background()); err != nil {
		t.Fatalf("initial sync: %v", err)
	}
	// Force adapter version mismatch so reconcile runs; poison the commit to
	// make replacement fail after staging already produced a copy.
	if _, err := sourceDB.Exec(`UPDATE usage_events SET model = 'poison-model' WHERE id = 1`); err != nil {
		t.Fatalf("mark source row poison: %v", err)
	}
	if err := db.Exec(`CREATE TRIGGER poison_reconcile BEFORE INSERT ON usage_events WHEN NEW.model = 'poison-model' BEGIN SELECT RAISE(ABORT, 'induced poison'); END`).Error; err != nil {
		t.Fatalf("create trigger: %v", err)
	}
	if err := scheduler.reconcileAffectedTables(context.Background()); err == nil {
		t.Fatal("expected poisoned reconcile to fail")
	}
	entries, err := os.ReadDir(stagingRoot(workDir))
	if err == nil && len(entries) != 0 {
		t.Fatalf("reconcile left staging entries: %v", entries)
	}
}

func TestReadDistinctProviderModelsZeroLimitReturnsAllPairs(t *testing.T) {
	sourcePath, sourceDB := createSourceDB(t, false)
	now := time.Now()
	const pairs = 1005
	for i := 0; i < pairs; i++ {
		insertSourceEvent(t, sourceDB, "usage_events", int64(i+1), now.Add(-time.Duration(i)*time.Second), fmt.Sprintf("model-%04d", i), fmt.Sprintf("req-%d", i))
	}
	reader, err := OpenSourceReadOnly(sourcePath)
	if err != nil {
		t.Fatalf("open source: %v", err)
	}
	defer reader.Close()
	validateSourceForTest(t, reader)
	all, err := reader.ReadDistinctProviderModels(context.Background(), 0)
	if err != nil {
		t.Fatalf("read distinct: %v", err)
	}
	if len(all) != pairs {
		t.Fatalf("limit<=0 returned %d pairs, want all %d", len(all), pairs)
	}
	capped, err := reader.ReadDistinctProviderModels(context.Background(), 10)
	if err != nil {
		t.Fatalf("read distinct capped: %v", err)
	}
	if len(capped) != 10 {
		t.Fatalf("positive limit returned %d pairs, want 10", len(capped))
	}
}
