package coworkersync

import (
	"context"
	"errors"
	"fmt"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"
)

func waitForStatus(t *testing.T, scheduler *Scheduler, timeout time.Duration, predicate func(RuntimeStatus) bool) RuntimeStatus {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for {
		status := scheduler.Status()
		if predicate(status) {
			return status
		}
		if time.Now().After(deadline) {
			status = scheduler.Status()
			t.Fatalf("timed out waiting for scheduler status; last=%+v", status)
		}
		time.Sleep(10 * time.Millisecond)
	}
}

func TestRunStartsWithoutMainAndBackfillsAfterFileAppears(t *testing.T) {
	dir := t.TempDir()
	sourcePath := filepath.Join(dir, "main.db")
	coworkerPath := filepath.Join(dir, "coworker.db")
	db := openTestCoworkerDB(t)
	workDir := t.TempDir()

	scheduler := NewSchedulerWithOpener(func(ctx context.Context) (*SourceReader, error) {
		return OpenSourceReadOnly(sourcePath)
	}, db, &fakeCost{cost: 100, status: "final", revision: "rev-1"}, nil, SchedulerOptions{
		Interval:           20 * time.Millisecond,
		ReadOverlap:        30 * time.Minute,
		StaleAfter:         15 * time.Minute,
		PageSize:           100,
		WorkDir:            workDir,
		MainSQLitePath:     sourcePath,
		CoworkerSQLitePath: coworkerPath,
	})

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	done := make(chan error, 1)
	go func() { done <- scheduler.Run(ctx) }()
	t.Cleanup(func() {
		cancel()
		select {
		case <-done:
		case <-time.After(2 * time.Second):
			t.Fatal("scheduler did not stop")
		}
		_ = scheduler.Close()
	})

	status := waitForStatus(t, scheduler, 2*time.Second, func(s RuntimeStatus) bool {
		return !s.SourceAvailable && s.LastAttemptAt != nil && s.LastErrorClass != ""
	})
	if status.FirstSyncCompleted {
		t.Fatal("first sync must not be completed while Main is missing")
	}
	select {
	case err := <-done:
		t.Fatalf("scheduler exited on missing Main: %v", err)
	default:
	}
	if status.LastErrorClass != ErrorClassSourceUnavailable {
		t.Fatalf("last_error_class = %q, want %q", status.LastErrorClass, ErrorClassSourceUnavailable)
	}

	_, sourceDB := createSourceDBAt(t, sourcePath, false)
	now := time.Now()
	for id := int64(1); id <= 3; id++ {
		insertSourceEvent(t, sourceDB, "usage_events", id, now.Add(-time.Duration(id)*time.Minute), "claude-3-5-sonnet", fmt.Sprintf("req-%d", id))
	}

	status = waitForStatus(t, scheduler, 5*time.Second, func(s RuntimeStatus) bool {
		return s.SourceAvailable && s.FirstSyncCompleted
	})
	if status.LastErrorClass != "" {
		t.Fatalf("last_error_class after recovery = %q, want empty", status.LastErrorClass)
	}
	if status.StartedAt.IsZero() {
		t.Fatal("started_at must be recorded")
	}
	if got := countCoworkerEvents(t, db); got != 3 {
		t.Fatalf("event count after Main appears = %d, want 3", got)
	}
}

func TestOutageRecoveryImportsEveryRowExactlyOnce(t *testing.T) {
	dir := t.TempDir()
	sourcePath := filepath.Join(dir, "main.db")
	coworkerPath := filepath.Join(dir, "coworker.db")
	_, sourceDB := createSourceDBAt(t, sourcePath, false)
	now := time.Now()
	for id := int64(1); id <= 3; id++ {
		insertSourceEvent(t, sourceDB, "usage_events", id, now.Add(-time.Hour), "claude-3-5-sonnet", fmt.Sprintf("req-%d", id))
	}

	db := openTestCoworkerDB(t)
	var outage atomic.Bool
	scheduler := NewSchedulerWithOpener(func(ctx context.Context) (*SourceReader, error) {
		if outage.Load() {
			return nil, fmt.Errorf("unable to open database file")
		}
		return OpenSourceReadOnly(sourcePath)
	}, db, &fakeCost{cost: 100, status: "final", revision: "rev-1"}, nil, SchedulerOptions{
		Interval:           20 * time.Millisecond,
		ReadOverlap:        30 * time.Minute,
		StaleAfter:         15 * time.Minute,
		PageSize:           100,
		WorkDir:            t.TempDir(),
		MainSQLitePath:     sourcePath,
		CoworkerSQLitePath: coworkerPath,
	})

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	done := make(chan error, 1)
	go func() { done <- scheduler.Run(ctx) }()
	t.Cleanup(func() {
		cancel()
		select {
		case <-done:
		case <-time.After(2 * time.Second):
			t.Fatal("scheduler did not stop")
		}
		_ = scheduler.Close()
	})

	waitForStatus(t, scheduler, 5*time.Second, func(s RuntimeStatus) bool { return s.FirstSyncCompleted })
	if got := countCoworkerEvents(t, db); got != 3 {
		t.Fatalf("pre-outage count = %d, want 3", got)
	}

	// Simulate a multi-hour outage: Main becomes unavailable, its handle is
	// dropped, and many rows (including late arrivals inside the 30m replay
	// window) accumulate while the scheduler keeps retrying.
	outage.Store(true)
	scheduler.dropSource()
	if _, err := scheduler.DistinctProviderModels(context.Background()); !errors.Is(err, ErrSourceUnavailable) {
		t.Fatalf("DistinctProviderModels during outage err = %v, want ErrSourceUnavailable", err)
	}
	waitForStatus(t, scheduler, 3*time.Second, func(s RuntimeStatus) bool { return !s.SourceAvailable })

	base := time.Now().Add(-4 * time.Hour)
	for i := 0; i < 40; i++ {
		id := int64(100 + i)
		insertSourceEvent(t, sourceDB, "usage_events", id, base.Add(time.Duration(i)*time.Minute), "claude-3-5-sonnet", fmt.Sprintf("req-old-%d", id))
	}
	// Late rows inside the 30 minute window with higher ids and inverted timestamps.
	late := time.Now().Add(-10 * time.Minute)
	for i := 0; i < 5; i++ {
		id := int64(200 + i)
		insertSourceEvent(t, sourceDB, "usage_events", id, late.Add(-time.Duration(i)*time.Minute), "claude-3-5-sonnet", fmt.Sprintf("req-late-%d", id))
	}

	outage.Store(false)
	waitForStatus(t, scheduler, 5*time.Second, func(s RuntimeStatus) bool {
		return s.SourceAvailable && countCoworkerEvents(t, db) == 48
	})

	var count, distinct int64
	_ = db.Raw(`SELECT COUNT(*) FROM usage_events`).Scan(&count).Error
	_ = db.Raw(`SELECT COUNT(DISTINCT source_event_id) FROM usage_events`).Scan(&distinct).Error
	if count != 48 || distinct != 48 {
		t.Fatalf("recovered rows count=%d distinct_source_event_id=%d, want 48/48 exactly once", count, distinct)
	}
	for id := int64(200); id < 205; id++ {
		_ = loadCoworkerEvent(t, db, id)
	}
}

func TestSameFileRejectedOnEachOpen(t *testing.T) {
	dir := t.TempDir()
	sourcePath, _ := createSourceDBAt(t, filepath.Join(dir, "main.db"), false)
	// Coworker path aliases the same file through a relative-looking link.
	alias := filepath.Join(dir, ".", "main.db")
	db := openTestCoworkerDB(t)
	var opens atomic.Int32
	scheduler := NewSchedulerWithOpener(func(ctx context.Context) (*SourceReader, error) {
		opens.Add(1)
		return OpenSourceReadOnly(sourcePath)
	}, db, &fakeCost{}, nil, SchedulerOptions{
		Interval:           20 * time.Millisecond,
		ReadOverlap:        30 * time.Minute,
		WorkDir:            t.TempDir(),
		MainSQLitePath:     sourcePath,
		CoworkerSQLitePath: alias,
	})
	_, err := scheduler.ensureSource(context.Background())
	if !errors.Is(err, ErrSameFile) {
		t.Fatalf("ensureSource err = %v, want ErrSameFile", err)
	}
	if opens.Load() != 0 {
		t.Fatalf("opener called %d times despite same-file guard", opens.Load())
	}
	status := scheduler.Status()
	if status.SourceAvailable || status.LastErrorClass != ErrorClassSameFile {
		t.Fatalf("status after same-file rejection = %+v", status)
	}
}

func TestPricingFailureDoesNotBlockStartupBackfill(t *testing.T) {
	sourcePath, sourceDB := createSourceDB(t, false)
	now := time.Now()
	for id := int64(1); id <= 3; id++ {
		insertSourceEvent(t, sourceDB, "usage_events", id, now, "claude-3-5-sonnet", fmt.Sprintf("req-%d", id))
	}
	db := openTestCoworkerDB(t)
	warmupCalls := 0
	scheduler := NewSchedulerWithOpener(func(ctx context.Context) (*SourceReader, error) {
		return OpenSourceReadOnly(sourcePath)
	}, db, &fakeCost{cost: 100, status: "final", revision: "rev-1"}, nil, SchedulerOptions{
		Interval:           20 * time.Millisecond,
		ReadOverlap:        30 * time.Minute,
		StaleAfter:         15 * time.Minute,
		PageSize:           100,
		WorkDir:            t.TempDir(),
		MainSQLitePath:     sourcePath,
		CoworkerSQLitePath: filepath.Join(t.TempDir(), "coworker.db"),
		WarmupPricing: func(ctx context.Context) error {
			warmupCalls++
			return errors.New("credit-manager unavailable")
		},
		PricingWarmupTimeout: time.Second,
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

	status := waitForStatus(t, scheduler, 5*time.Second, func(s RuntimeStatus) bool { return s.FirstSyncCompleted })
	if !status.SourceAvailable {
		t.Fatalf("source should be available; status=%+v", status)
	}
	if got := countCoworkerEvents(t, db); got != 3 {
		t.Fatalf("backfill after pricing failure imported %d rows, want 3", got)
	}
	if warmupCalls != 1 {
		t.Fatalf("warmup called %d times, want single bounded attempt", warmupCalls)
	}
}

func TestPricingWarmupBlockedStopsAtTimeoutAndContinues(t *testing.T) {
	sourcePath, sourceDB := createSourceDB(t, false)
	insertSourceEvent(t, sourceDB, "usage_events", 1, time.Now(), "claude-3-5-sonnet", "req-1")
	db := openTestCoworkerDB(t)
	scheduler := NewSchedulerWithOpener(func(ctx context.Context) (*SourceReader, error) {
		return OpenSourceReadOnly(sourcePath)
	}, db, &fakeCost{cost: 100, status: "final", revision: "rev-1"}, nil, SchedulerOptions{
		Interval:           20 * time.Millisecond,
		ReadOverlap:        30 * time.Minute,
		StaleAfter:         15 * time.Minute,
		PageSize:           100,
		WorkDir:            t.TempDir(),
		MainSQLitePath:     sourcePath,
		CoworkerSQLitePath: filepath.Join(t.TempDir(), "coworker.db"),
		WarmupPricing: func(ctx context.Context) error {
			<-ctx.Done()
			return ctx.Err()
		},
		PricingWarmupTimeout: 50 * time.Millisecond,
	})
	ctx := context.Background()
	start := time.Now()
	if err := scheduler.runRound(ctx); err != nil {
		t.Fatalf("runRound with blocked pricing: %v", err)
	}
	if elapsed := time.Since(start); elapsed > 2*time.Second {
		t.Fatalf("startup blocked %v on pricing warmup", elapsed)
	}
	if got := countCoworkerEvents(t, db); got != 1 {
		t.Fatalf("event count = %d, want 1", got)
	}
	_ = scheduler.Close()
}

func TestDistinctProviderModelsReturnsUnavailableWhenClosed(t *testing.T) {
	sourcePath, sourceDB := createSourceDB(t, false)
	insertSourceEvent(t, sourceDB, "usage_events", 1, time.Now(), "gpt-x", "req-1")
	db := openTestCoworkerDB(t)
	scheduler := newTestScheduler(t, sourcePath, db, &fakeCost{}, nil, 100)
	pairs, err := scheduler.DistinctProviderModels(context.Background())
	if err != nil {
		t.Fatalf("DistinctProviderModels: %v", err)
	}
	if len(pairs) != 1 || pairs[0].Model != "gpt-x" {
		t.Fatalf("pairs = %+v, want one gpt-x pair", pairs)
	}
	if err := scheduler.Close(); err != nil {
		t.Fatalf("Close: %v", err)
	}
	if _, err := scheduler.DistinctProviderModels(context.Background()); !errors.Is(err, ErrSourceUnavailable) {
		t.Fatalf("DistinctProviderModels after close err = %v, want ErrSourceUnavailable", err)
	}
}
