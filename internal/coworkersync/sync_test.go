package coworkersync

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"cpa-usage-keeper/internal/config"
	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/repository"
	"cpa-usage-keeper/internal/timeutil"
	_ "github.com/mattn/go-sqlite3"
	"github.com/sirupsen/logrus"
	logtest "github.com/sirupsen/logrus/hooks/test"
	"gorm.io/gorm"
)

// The schema here mirrors exactly the pinned source lineage the adapter
// validates: usage_events with the required column set, usage_identities, and
// a migration ledger carrying at least 77 pinned versions.
const sourceEventColumns = `(
	id INTEGER PRIMARY KEY,
	timestamp TEXT, created_at TEXT, api_group_key TEXT, access_provider TEXT, provider TEXT,
	endpoint TEXT, auth_type TEXT, request_id TEXT, session_id TEXT, client_ip TEXT, user_agent TEXT,
	model TEXT, response_model TEXT, service_tier TEXT, effective_service_tier TEXT, auth_index TEXT,
	failed INTEGER, status_code INTEGER, latency_ms INTEGER, input_tokens INTEGER, output_tokens INTEGER,
	reasoning_tokens INTEGER, cached_tokens INTEGER, cache_read_tokens INTEGER, cache_creation_tokens INTEGER,
	total_tokens INTEGER, cost_usd REAL, cost_available INTEGER, source TEXT, stream INTEGER, generate INTEGER,
	reasoning_effort TEXT, executor_type TEXT, is_native_key INTEGER,
	event_key TEXT, execution_id TEXT, trace_id TEXT, parent_session_id TEXT, node_kind TEXT,
	is_fork INTEGER, is_compaction INTEGER, x_forwarded_for TEXT, model_alias TEXT,
	response_service_tier TEXT, ttft_ms INTEGER
)`

// legacySourceEventColumns pins the pre-extension column set: sources at the
// older lineage must still sync, with absent structured fields surfacing as
// absence rather than breaking the read.
const legacySourceEventColumns = `(
	id INTEGER PRIMARY KEY,
	timestamp TEXT, created_at TEXT, api_group_key TEXT, access_provider TEXT, provider TEXT,
	endpoint TEXT, auth_type TEXT, request_id TEXT, session_id TEXT, client_ip TEXT, user_agent TEXT,
	model TEXT, response_model TEXT, service_tier TEXT, effective_service_tier TEXT, auth_index TEXT,
	failed INTEGER, status_code INTEGER, latency_ms INTEGER, input_tokens INTEGER, output_tokens INTEGER,
	reasoning_tokens INTEGER, cached_tokens INTEGER, cache_read_tokens INTEGER, cache_creation_tokens INTEGER,
	total_tokens INTEGER, cost_usd REAL, cost_available INTEGER, source TEXT, stream INTEGER, generate INTEGER,
	reasoning_effort TEXT, executor_type TEXT, is_native_key INTEGER
)`

func createSourceDB(t *testing.T, withArchive bool) (string, *sql.DB) {
	t.Helper()
	return createSourceDBWithSchema(t, withArchive, sourceEventColumns)
}

func createSourceDBWithSchema(t *testing.T, withArchive bool, eventColumns string) (string, *sql.DB) {
	t.Helper()
	return createSourceDBAt(t, filepath.Join(t.TempDir(), "main.db"), withArchive)
}

func createSourceDBAt(t *testing.T, path string, withArchive bool) (string, *sql.DB) {
	t.Helper()
	return createSourceDBWithSchemaAt(t, path, withArchive, sourceEventColumns)
}

func createSourceDBWithSchemaAt(t *testing.T, path string, withArchive bool, eventColumns string) (string, *sql.DB) {
	t.Helper()
	db, err := sql.Open("sqlite3", fmt.Sprintf("file:%s", path))
	if err != nil {
		t.Fatalf("open source db: %v", err)
	}
	t.Cleanup(func() { db.Close() })
	statements := []string{
		`CREATE TABLE usage_events ` + eventColumns,
		`CREATE INDEX idx_usage_events_timestamp_id ON usage_events (timestamp, id)`,
		`CREATE TABLE usage_identities (id INTEGER PRIMARY KEY, name TEXT, auth_type INTEGER, identity TEXT, type TEXT, provider TEXT, lookup_key TEXT)`,
		`CREATE TABLE schema_migrations (version TEXT PRIMARY KEY, applied_at DATETIME NOT NULL)`,
	}
	if withArchive {
		statements = append(statements,
			`CREATE TABLE usage_events_archive `+eventColumns,
			`CREATE INDEX idx_usage_events_archive_timestamp_id ON usage_events_archive (timestamp, id)`,
		)
	}
	for _, statement := range statements {
		if _, err := db.Exec(statement); err != nil {
			t.Fatalf("create source schema: %v", err)
		}
	}
	for i := 0; i < 77; i++ {
		if _, err := db.Exec(`INSERT INTO schema_migrations (version, applied_at) VALUES (?, ?)`,
			fmt.Sprintf("2026%05d_pinned", i), time.Now()); err != nil {
			t.Fatalf("seed migration ledger: %v", err)
		}
	}
	return path, db
}

func insertSourceEvent(t *testing.T, db *sql.DB, table string, id int64, ts time.Time, model string, requestID string) {
	t.Helper()
	stored := timeutil.FormatStorageTime(ts)
	_, err := db.Exec(fmt.Sprintf(`INSERT INTO %s (
		id, timestamp, created_at, api_group_key, provider, endpoint, auth_type, request_id,
		session_id, model, response_model, service_tier, effective_service_tier, auth_index,
		failed, latency_ms, input_tokens, output_tokens, reasoning_tokens, cached_tokens,
		cache_read_tokens, cache_creation_tokens, total_tokens, source
	) VALUES (?, ?, ?, '', 'anthropic', '/v1/messages', 'api_key', ?, '', ?, ?, '', '', 'idx-1', 0, 120, 100, 50, 0, 0, 0, 0, 150, 'test')`, table),
		id, stored, stored, requestID, model, model)
	if err != nil {
		t.Fatalf("insert source event %d: %v", id, err)
	}
}

func insertSourceIdentity(t *testing.T, db *sql.DB, id int64, name string) {
	t.Helper()
	if _, err := db.Exec(`INSERT INTO usage_identities (id, name, auth_type, identity, type, provider, lookup_key) VALUES (?, ?, 1, ?, 'api_key', 'anthropic', ?)`,
		id, name, name, name); err != nil {
		t.Fatalf("insert source identity %d: %v", id, err)
	}
}

// openTestCoworkerDB opens the production schema, including the aggregation checkpoints and
// rollup tables that rollup repair reads and writes during sync.
func openTestCoworkerDB(t *testing.T) *gorm.DB {
	t.Helper()
	path := filepath.Join(t.TempDir(), "coworker.db")
	db, err := repository.OpenDatabase(config.Config{SQLitePath: path})
	if err != nil {
		t.Fatalf("open coworker db: %v", err)
	}
	t.Cleanup(func() {
		if sqlDB, err := db.DB(); err == nil {
			if err := sqlDB.Close(); err != nil {
				t.Errorf("close coworker db: %v", err)
			}
		}
	})
	return db
}

func countCoworkerEvents(t *testing.T, db *gorm.DB) int64 {
	t.Helper()
	var count int64
	if err := db.Table("usage_events").Count(&count).Error; err != nil {
		t.Fatalf("count coworker events: %v", err)
	}
	return count
}

func loadCoworkerEvent(t *testing.T, db *gorm.DB, sourceEventID int64) entities.UsageEvent {
	t.Helper()
	var event entities.UsageEvent
	if err := db.Where("source_event_id = ?", sourceEventID).First(&event).Error; err != nil {
		t.Fatalf("load coworker event source_event_id=%d: %v", sourceEventID, err)
	}
	return event
}

type fakeCost struct {
	mu         sync.Mutex
	cost       int64
	status     string
	revision   string
	callsCount int
}

func (f *fakeCost) CostForEvent(event *entities.UsageEvent) (int64, string, string) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.callsCount++
	status := f.status
	if status == "" {
		if f.cost > 0 {
			status = "final"
		} else {
			status = "pending"
		}
	}
	return f.cost, status, f.revision
}

func (f *fakeCost) set(cost int64, status, revision string) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.cost, f.status, f.revision = cost, status, revision
}

type recordingCommitter struct {
	mu      sync.Mutex
	batches [][]entities.UsageEvent
}

func (c *recordingCommitter) NotifyUsageEventsCommitted(events []entities.UsageEvent) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.batches = append(c.batches, append([]entities.UsageEvent(nil), events...))
}

func (c *recordingCommitter) totalEvents() int {
	c.mu.Lock()
	defer c.mu.Unlock()
	total := 0
	for _, batch := range c.batches {
		total += len(batch)
	}
	return total
}

func newTestScheduler(t *testing.T, sourcePath string, db *gorm.DB, cost CostCalculator, committer UsageEventsCommitter, pageSize int) *Scheduler {
	t.Helper()
	reader, err := OpenSourceReadOnly(sourcePath)
	if err != nil {
		t.Fatalf("open source read-only: %v", err)
	}
	t.Cleanup(func() { reader.Close() })
	validateSourceForTest(t, reader)
	return NewScheduler(reader, db, cost, committer, SchedulerOptions{
		Interval:    time.Minute,
		ReadOverlap: 30 * time.Minute,
		StaleAfter:  15 * time.Minute,
		PageSize:    pageSize,
		WorkDir:     t.TempDir(),
	})
}

func TestSchedulerCloseReleasesSource(t *testing.T) {
	sourcePath, _ := createSourceDB(t, false)
	scheduler := newTestScheduler(t, sourcePath, openTestCoworkerDB(t), &fakeCost{}, nil, 100)
	reader := scheduler.source

	if err := scheduler.Close(); err != nil {
		t.Fatalf("Close returned error: %v", err)
	}
	if scheduler.source != nil {
		t.Fatal("expected scheduler source to be released")
	}
	if err := reader.db.Ping(); err == nil {
		t.Fatal("expected source database ping to fail after close")
	}
	if err := scheduler.Close(); err != nil {
		t.Fatalf("second Close returned error: %v", err)
	}
}

// Integration: initial backfill through the staged backup copy converges with
// the source, and steady incremental rounds pick up newly appended rows exactly.
func TestBackfillThenIncrementalConverges(t *testing.T) {
	sourcePath, sourceDB := createSourceDB(t, true)
	now := time.Now()
	for id := int64(1); id <= 12; id++ {
		insertSourceEvent(t, sourceDB, "usage_events", id, now.Add(-time.Duration(id)*time.Minute), "claude-3-5-sonnet", fmt.Sprintf("req-%d", id))
	}
	for id := int64(101); id <= 103; id++ {
		insertSourceEvent(t, sourceDB, "usage_events_archive", id, now.Add(-48*time.Hour), "claude-3-5-sonnet", fmt.Sprintf("req-%d", id))
	}

	db := openTestCoworkerDB(t)
	cost := &fakeCost{cost: 4200, status: "final", revision: "rev-1"}
	committer := &recordingCommitter{}
	scheduler := newTestScheduler(t, sourcePath, db, cost, committer, 5)
	ctx := context.Background()

	if err := scheduler.initialBackfill(ctx); err != nil {
		t.Fatalf("initial backfill: %v", err)
	}
	if got := countCoworkerEvents(t, db); got != 15 {
		t.Fatalf("backfill copied %d events, want 15", got)
	}
	cursor, found, err := scheduler.state.Cursor("usage_events")
	if err != nil || !found {
		t.Fatalf("usage_events cursor missing after backfill: %v", err)
	}
	if cursor.LastProcessedID != 12 {
		t.Fatalf("usage_events cursor = %d, want 12", cursor.LastProcessedID)
	}
	event := loadCoworkerEvent(t, db, 7)
	if event.CostMicroUSD == nil || *event.CostMicroUSD != 4200 {
		t.Fatalf("backfill event cost not priced at insertion: %+v", event.CostMicroUSD)
	}
	if event.PricingRevision == nil || *event.PricingRevision != "rev-1" {
		t.Fatalf("backfill event pricing revision missing: %+v", event.PricingRevision)
	}
	if event.CostAvailable == nil || !*event.CostAvailable {
		t.Fatalf("backfill event cost_available must be true")
	}
	if committer.totalEvents() == 0 {
		t.Fatalf("backfill commits never notified the aggregation runner")
	}
	// The aggregation runner watermarks by auto-increment row id; notified
	// events must carry real ids, not zero-valued copies.
	maxNotified := int64(0)
	for _, batch := range committer.batches {
		for _, notified := range batch {
			if notified.ID > maxNotified {
				maxNotified = notified.ID
			}
		}
	}
	if maxNotified == 0 {
		t.Fatalf("notified events carry no auto-increment ids; rollup watermark cannot advance")
	}

	for id := int64(13); id <= 15; id++ {
		insertSourceEvent(t, sourceDB, "usage_events", id, now, "claude-3-5-sonnet", fmt.Sprintf("req-%d", id))
	}
	if err := scheduler.syncOnce(ctx); err != nil {
		t.Fatalf("incremental sync: %v", err)
	}
	if got := countCoworkerEvents(t, db); got != 18 {
		t.Fatalf("after incremental got %d events, want 18", got)
	}
	var distinct int64
	if err := db.Table("usage_events").Distinct("source_event_id").Count(&distinct).Error; err != nil {
		t.Fatalf("count distinct source ids: %v", err)
	}
	if distinct != 18 {
		t.Fatalf("distinct source_event_id = %d, want 18 (duplicates inserted)", distinct)
	}
}

// Integration: identity mapping is a full refresh each round, so source-side
// deletions disappear from the coworker copy on the next run.

// Edge: late rows arrive with higher ids but older in-window timestamps;
// repeated rounds must converge exactly once per source_event_id even when
// request_id collides across distinct events.
func TestLateEventsDeduplicateBySourceEventID(t *testing.T) {
	sourcePath, sourceDB := createSourceDB(t, false)
	now := time.Now()
	for id := int64(1); id <= 3; id++ {
		insertSourceEvent(t, sourceDB, "usage_events", id, now.Add(-time.Duration(id)*time.Minute), "claude-3-5-sonnet", fmt.Sprintf("req-%d", id))
	}

	db := openTestCoworkerDB(t)
	scheduler := newTestScheduler(t, sourcePath, db, &fakeCost{cost: 100, status: "final", revision: "rev-1"}, nil, 100)
	ctx := context.Background()

	if err := scheduler.syncOnce(ctx); err != nil {
		t.Fatalf("first sync: %v", err)
	}
	// Late arrival: higher id, older in-window timestamp, and a request_id
	// shared with event 1 — distinct source id means a distinct event.
	insertSourceEvent(t, sourceDB, "usage_events", 4, now.Add(-10*time.Minute), "claude-3-5-sonnet", "req-1")
	for round := 0; round < 3; round++ {
		if err := scheduler.syncOnce(ctx); err != nil {
			t.Fatalf("sync round %d: %v", round, err)
		}
	}
	if got := countCoworkerEvents(t, db); got != 4 {
		t.Fatalf("event count = %d, want 4 (replay duplicated rows)", got)
	}
	var sharedRequestRows int64
	if err := db.Table("usage_events").Where("request_id = ?", "req-1").Count(&sharedRequestRows).Error; err != nil {
		t.Fatalf("count shared request rows: %v", err)
	}
	if sharedRequestRows != 2 {
		t.Fatalf("rows sharing request_id = %d, want 2 (request_id must never deduplicate)", sharedRequestRows)
	}
}

// Edge: replayed overlap rows must never rewrite insertion-time pricing even
// after the pricing revision moves forward.
func TestReplayNeverRewritesImmutableCost(t *testing.T) {
	sourcePath, sourceDB := createSourceDB(t, false)
	now := time.Now()
	insertSourceEvent(t, sourceDB, "usage_events", 1, now.Add(-5*time.Minute), "claude-3-5-sonnet", "req-1")

	db := openTestCoworkerDB(t)
	cost := &fakeCost{cost: 100, status: "final", revision: "rev-1"}
	scheduler := newTestScheduler(t, sourcePath, db, cost, nil, 100)
	ctx := context.Background()

	if err := scheduler.syncOnce(ctx); err != nil {
		t.Fatalf("first sync: %v", err)
	}
	first := loadCoworkerEvent(t, db, 1)
	if first.CostMicroUSD == nil || *first.CostMicroUSD != 100 {
		t.Fatalf("initial cost = %v, want 100", first.CostMicroUSD)
	}

	// Pricing revision moves forward before the replay window re-reads the row.
	cost.set(999, "final", "rev-2")
	if err := scheduler.syncOnce(ctx); err != nil {
		t.Fatalf("replay sync: %v", err)
	}
	replayed := loadCoworkerEvent(t, db, 1)
	if replayed.CostMicroUSD == nil || *replayed.CostMicroUSD != 100 {
		t.Fatalf("replayed cost = %v, want immutable 100", replayed.CostMicroUSD)
	}
	if replayed.PricingRevision == nil || *replayed.PricingRevision != "rev-1" {
		t.Fatalf("replayed pricing revision = %v, want immutable rev-1", replayed.PricingRevision)
	}
}

// Edge: installations without the archive table skip that lane cleanly.
func TestAbsentArchiveTolerated(t *testing.T) {
	sourcePath, sourceDB := createSourceDB(t, false)
	insertSourceEvent(t, sourceDB, "usage_events", 1, time.Now(), "claude-3-5-sonnet", "req-1")

	db := openTestCoworkerDB(t)
	scheduler := newTestScheduler(t, sourcePath, db, &fakeCost{status: "pending"}, nil, 100)
	if err := scheduler.syncOnce(context.Background()); err != nil {
		t.Fatalf("sync without archive table: %v", err)
	}
	if got := countCoworkerEvents(t, db); got != 1 {
		t.Fatalf("event count = %d, want 1", got)
	}
}

// Edge: a stored adapter version from a previous generation forces reconcile;
// afterwards the lane carries the current version and incremental sync resumes.
func TestAdapterVersionChangeTriggersReconcile(t *testing.T) {
	sourcePath, sourceDB := createSourceDB(t, true)
	now := time.Now()
	for id := int64(1); id <= 4; id++ {
		insertSourceEvent(t, sourceDB, "usage_events", id, now.Add(-time.Duration(id)*time.Minute), "claude-3-5-sonnet", fmt.Sprintf("req-%d", id))
	}

	db := openTestCoworkerDB(t)
	committer := &recordingCommitter{}
	scheduler := newTestScheduler(t, sourcePath, db, &fakeCost{cost: 100, status: "final", revision: "rev-1"}, committer, 100)
	ctx := context.Background()

	if err := scheduler.syncOnce(ctx); err != nil {
		t.Fatalf("initial sync: %v", err)
	}
	if err := db.Exec(`UPDATE coworker_sync_state SET adapter_version = '2025-01-01.retired'`).Error; err != nil {
		t.Fatalf("downgrade adapter version: %v", err)
	}
	needs, err := scheduler.state.NeedsReconcile()
	if err != nil {
		t.Fatalf("check reconcile state: %v", err)
	}
	if !needs {
		t.Fatalf("stale adapter version must demand reconcile")
	}
	if err := scheduler.reconcileAffectedTables(ctx); err != nil {
		t.Fatalf("reconcile: %v", err)
	}
	needs, err = scheduler.state.NeedsReconcile()
	if err != nil {
		t.Fatalf("recheck reconcile state: %v", err)
	}
	if needs {
		t.Fatalf("adapter version must be current after reconcile")
	}
	if got := countCoworkerEvents(t, db); got != 4 {
		t.Fatalf("event count after reconcile = %d, want 4", got)
	}
	if committer.totalEvents() == 0 {
		t.Fatalf("reconcile replacement never notified the aggregation runner")
	}

	insertSourceEvent(t, sourceDB, "usage_events", 5, now, "claude-3-5-sonnet", "req-5")
	if err := scheduler.syncOnce(ctx); err != nil {
		t.Fatalf("incremental after reconcile: %v", err)
	}
	if got := countCoworkerEvents(t, db); got != 5 {
		t.Fatalf("event count after resume = %d, want 5", got)
	}
}

// Error: a failure inside the event transaction rolls rows and cursor back
// together — the on-disk cursor must never advance past uncommitted data.
func TestMidTransactionFailureLeavesCursorAndDataConsistent(t *testing.T) {
	sourcePath, sourceDB := createSourceDB(t, false)
	now := time.Now()
	insertSourceEvent(t, sourceDB, "usage_events", 1, now, "claude-3-5-sonnet", "req-1")
	insertSourceEvent(t, sourceDB, "usage_events", 2, now, "poison-model", "req-2")

	db := openTestCoworkerDB(t)
	if err := db.Exec(`CREATE TRIGGER poison_insert BEFORE INSERT ON usage_events
		WHEN NEW.model = 'poison-model'
		BEGIN SELECT RAISE(ABORT, 'induced poison failure'); END`).Error; err != nil {
		t.Fatalf("create poison trigger: %v", err)
	}
	scheduler := newTestScheduler(t, sourcePath, db, &fakeCost{cost: 100, status: "final", revision: "rev-1"}, nil, 100)
	ctx := context.Background()

	batch, err := scheduler.source.ReadEventsAfter(ctx, "usage_events", 0, time.Time{}, "", 0, 100)
	if err != nil {
		t.Fatalf("read source batch: %v", err)
	}
	if len(batch) != 2 {
		t.Fatalf("batch len = %d, want 2", len(batch))
	}
	if err := db.WithContext(ctx).Transaction(func(tx *gorm.DB) error {
		_, err := UpsertEventsTx(tx, scheduler.cost, "usage_events", batch)
		return err
	}); err == nil {
		t.Fatalf("poisoned batch must fail")
	}
	if got := countCoworkerEvents(t, db); got != 0 {
		t.Fatalf("rows after failed transaction = %d, want 0 (rollback leaked rows)", got)
	}
	if _, found, err := scheduler.state.Cursor("usage_events"); err != nil || found {
		t.Fatalf("cursor advanced past uncommitted data: found=%v err=%v", found, err)
	}

	if err := db.Exec(`DROP TRIGGER poison_insert`).Error; err != nil {
		t.Fatalf("drop poison trigger: %v", err)
	}
	if err := scheduler.syncOnce(ctx); err != nil {
		t.Fatalf("sync after recovery: %v", err)
	}
	if got := countCoworkerEvents(t, db); got != 2 {
		t.Fatalf("event count after recovery = %d, want 2", got)
	}
}

// Error: when the staged replacement fails mid-transaction the live rows must
// survive untouched — repair never leaves a partially replaced lane behind.
func TestFailedReplacementLeavesLiveRowsUntouched(t *testing.T) {
	sourcePath, sourceDB := createSourceDB(t, false)
	now := time.Now()
	for id := int64(1); id <= 3; id++ {
		insertSourceEvent(t, sourceDB, "usage_events", id, now.Add(-time.Duration(id)*time.Minute), "claude-3-5-sonnet", fmt.Sprintf("req-%d", id))
	}

	db := openTestCoworkerDB(t)
	scheduler := newTestScheduler(t, sourcePath, db, &fakeCost{cost: 100, status: "final", revision: "rev-1"}, nil, 100)
	ctx := context.Background()
	if err := scheduler.syncOnce(ctx); err != nil {
		t.Fatalf("initial sync: %v", err)
	}
	before := loadCoworkerEvent(t, db, 1)

	// A poisoned row inside the staged copy aborts the replacement transaction.
	insertSourceEvent(t, sourceDB, "usage_events", 4, now, "poison-model", "req-4")
	snapshot, err := NewBackupSnapshot(ctx, scheduler.source, t.TempDir())
	if err != nil {
		t.Fatalf("stage snapshot: %v", err)
	}
	defer snapshot.Close()
	staged, err := snapshot.OpenStagedCopy()
	if err != nil {
		t.Fatalf("open staged copy: %v", err)
	}
	defer staged.Close()
	if err := db.Exec(`CREATE TRIGGER poison_insert BEFORE INSERT ON usage_events
		WHEN NEW.model = 'poison-model'
		BEGIN SELECT RAISE(ABORT, 'induced poison failure'); END`).Error; err != nil {
		t.Fatalf("create poison trigger: %v", err)
	}
	if err := scheduler.replaceTablesFromStaged(ctx, staged, []string{"usage_events"}); err == nil {
		t.Fatalf("poisoned replacement must fail")
	}
	if got := countCoworkerEvents(t, db); got != 3 {
		t.Fatalf("live rows after aborted replacement = %d, want 3 untouched", got)
	}
	after := loadCoworkerEvent(t, db, 1)
	if after.CostMicroUSD == nil || before.CostMicroUSD == nil || *after.CostMicroUSD != *before.CostMicroUSD {
		t.Fatalf("aborted replacement rewrote live row cost")
	}
	if after.ID != before.ID {
		t.Fatalf("aborted replacement replaced live row ids: before=%d after=%d", before.ID, after.ID)
	}
}

// Repair replaces only the selected lookback interval: rows outside the window
// are untouched, and rows inside keep their immutable insertion-time pricing —
// repair upserts, it never reinserts.
func TestRepairLookbackReplacesOnlySelectedInterval(t *testing.T) {
	sourcePath, sourceDB := createSourceDB(t, false)
	now := time.Now()
	insertSourceEvent(t, sourceDB, "usage_events", 1, now.Add(-2*time.Hour), "claude-3-5-sonnet", "req-1")
	insertSourceEvent(t, sourceDB, "usage_events", 2, now.Add(-2*time.Hour), "claude-3-5-sonnet", "req-2")
	insertSourceEvent(t, sourceDB, "usage_events", 3, now.Add(-5*time.Minute), "claude-3-5-sonnet", "req-3")

	db := openTestCoworkerDB(t)
	cost := &fakeCost{cost: 100, status: "final", revision: "rev-1"}
	scheduler := newTestScheduler(t, sourcePath, db, cost, nil, 100)
	ctx := context.Background()
	if err := scheduler.syncOnce(ctx); err != nil {
		t.Fatalf("initial sync: %v", err)
	}

	cost.set(999, "final", "rev-2")
	if err := scheduler.repairInterval(ctx, 30*time.Minute); err != nil {
		t.Fatalf("repair interval: %v", err)
	}
	for _, id := range []int64{1, 2} {
		row := loadCoworkerEvent(t, db, id)
		if row.CostMicroUSD == nil || *row.CostMicroUSD != 100 {
			t.Fatalf("row %d outside repair window repriced to %v; interval replacement must be selective", id, row.CostMicroUSD)
		}
	}
	// 插入时费用历史不可变：修复窗口内的既有行重放也必须保留原计价，
	// 只有窗口内首次出现的新行才按当前快照计价。
	repaired := loadCoworkerEvent(t, db, 3)
	if repaired.CostMicroUSD == nil || *repaired.CostMicroUSD != 100 {
		t.Fatalf("row inside repair window cost = %v, want immutable 100 — repair must never reprice history", repaired.CostMicroUSD)
	}
	if repaired.PricingRevision == nil || *repaired.PricingRevision != "rev-1" {
		t.Fatalf("row inside repair window revision = %v, want immutable rev-1", repaired.PricingRevision)
	}
	if got := countCoworkerEvents(t, db); got != 3 {
		t.Fatalf("event count after repair = %d, want 3", got)
	}
}

// One-shot contract: the same configured window must not rerun on restart —
// repair is an operator-initiated bounded recovery, not a periodic rewrite.
// Changing the window is the explicit signal authorizing a new run.
func TestRepairLookbackRunsOnlyOncePerConfiguredWindow(t *testing.T) {
	sourcePath, sourceDB := createSourceDB(t, false)
	insertSourceEvent(t, sourceDB, "usage_events", 1, time.Now().Add(-5*time.Minute), "claude-3-5-sonnet", "req-1")

	db := openTestCoworkerDB(t)
	cost := &fakeCost{cost: 100, status: "final", revision: "rev-1"}
	scheduler := newTestScheduler(t, sourcePath, db, cost, nil, 100)
	ctx := context.Background()
	if err := scheduler.syncOnce(ctx); err != nil {
		t.Fatalf("initial sync: %v", err)
	}

	if err := scheduler.repairInterval(ctx, 30*time.Minute); err != nil {
		t.Fatalf("first repair: %v", err)
	}
	cost.mu.Lock()
	cost.callsCount = 0
	cost.mu.Unlock()

	if err := scheduler.repairInterval(ctx, 30*time.Minute); err != nil {
		t.Fatalf("second repair: %v", err)
	}
	if got := cost.callsCount; got != 0 {
		t.Fatalf("same window reran repair: cost calculator called %d times, want 0", got)
	}

	// 运维改窗口即授权新的一次性修复。
	if err := scheduler.repairInterval(ctx, time.Hour); err != nil {
		t.Fatalf("changed-window repair: %v", err)
	}
	if got := cost.callsCount; got == 0 {
		t.Fatal("changed window must authorize a new one-shot repair")
	}
}

// Error: unknown source schema fails closed before any data flows.
func TestUnknownSourceSchemaFailsClosed(t *testing.T) {
	path := filepath.Join(t.TempDir(), "foreign.db")
	db, err := sql.Open("sqlite3", fmt.Sprintf("file:%s", path))
	if err != nil {
		t.Fatalf("open foreign db: %v", err)
	}
	if _, err := db.Exec(`CREATE TABLE usage_events (id INTEGER PRIMARY KEY)`); err != nil {
		t.Fatalf("create foreign schema: %v", err)
	}
	db.Close()
	if _, err := OpenSourceReadOnly(path); err == nil {
		t.Fatalf("foreign schema must fail closed")
	} else if !errors.Is(err, ErrUnknownSourceSchema) {
		t.Fatalf("error = %v, want ErrUnknownSourceSchema", err)
	}
}

// Freshness exposes real last_success_at and derives stale state from the
// configured threshold, before and after it lapses.
func TestSyncStateFreshnessReflectsRealSuccess(t *testing.T) {
	sourcePath, sourceDB := createSourceDB(t, false)
	insertSourceEvent(t, sourceDB, "usage_events", 1, time.Now(), "claude-3-5-sonnet", "req-1")

	db := openTestCoworkerDB(t)
	scheduler := newTestScheduler(t, sourcePath, db, &fakeCost{status: "pending"}, nil, 100)
	if err := scheduler.syncOnce(context.Background()); err != nil {
		t.Fatalf("sync once: %v", err)
	}
	store := NewSyncStateStore(db)
	now := time.Now()
	fresh, err := store.Freshness(15*time.Minute, now)
	if err != nil {
		t.Fatalf("load freshness: %v", err)
	}
	if len(fresh) == 0 {
		t.Fatalf("freshness rows missing after successful sync")
	}
	for _, row := range fresh {
		if row.LastSuccessAt == nil {
			t.Fatalf("lane %s missing real last_success_at", row.SourceTable)
		}
		if row.Stale {
			t.Fatalf("lane %s marked stale inside threshold", row.SourceTable)
		}
	}
	stale, err := store.Freshness(15*time.Minute, now.Add(20*time.Minute))
	if err != nil {
		t.Fatalf("reload freshness: %v", err)
	}
	for _, row := range stale {
		if !row.Stale {
			t.Fatalf("lane %s must be stale after SYNC_STALE_AFTER lapses", row.SourceTable)
		}
	}
}

// Regression: with a frozen per-round id floor, a row whose id is small but
// whose timestamp sorts after a larger-id row must still be read. The previous
// implementation raised the id floor per page, so once the large-id/older-
// timestamp row was committed, the small-id/later-timestamp row matched neither
// the id backstop nor the overlap window — a permanent skip.
func TestInvertedInsertionOrderNeverSkipsEvents(t *testing.T) {
	sourcePath, sourceDB := createSourceDB(t, false)
	now := time.Now()
	for id := int64(1); id <= 3; id++ {
		insertSourceEvent(t, sourceDB, "usage_events", id, now.Add(-4*time.Hour).Add(time.Duration(id)*time.Minute), "claude-3-5-sonnet", fmt.Sprintf("req-%d", id))
	}

	db := openTestCoworkerDB(t)
	scheduler := newTestScheduler(t, sourcePath, db, &fakeCost{cost: 100, status: "final", revision: "rev-1"}, nil, 1)
	ctx := context.Background()
	if err := scheduler.syncOnce(ctx); err != nil {
		t.Fatalf("first sync: %v", err)
	}

	// Inversion: id=5 carries the OLDER timestamp (3h ago), id=4 the newer one
	// (2h ago). Both are outside the 30 minute overlap window, so only the id
	// backstop can ever reach them — exactly the lane the defect destroyed.
	insertSourceEvent(t, sourceDB, "usage_events", 5, now.Add(-3*time.Hour), "claude-3-5-sonnet", "req-5")
	insertSourceEvent(t, sourceDB, "usage_events", 4, now.Add(-2*time.Hour), "claude-3-5-sonnet", "req-4")

	if err := scheduler.syncOnce(ctx); err != nil {
		t.Fatalf("inversion sync: %v", err)
	}
	if got := countCoworkerEvents(t, db); got != 5 {
		t.Fatalf("event count = %d, want 5 — inverted rows must never be skipped", got)
	}
}

// Freshness contract: a valid round that reads zero rows must still refresh
// last_success_at, or an idle lane falsely ages into stale.
func TestZeroRowRoundRefreshesSuccessTimestamp(t *testing.T) {
	sourcePath, sourceDB := createSourceDB(t, false)
	insertSourceEvent(t, sourceDB, "usage_events", 1, time.Now(), "claude-3-5-sonnet", "req-1")

	db := openTestCoworkerDB(t)
	scheduler := newTestScheduler(t, sourcePath, db, &fakeCost{cost: 100, status: "final", revision: "rev-1"}, nil, 100)
	ctx := context.Background()
	if err := scheduler.syncOnce(ctx); err != nil {
		t.Fatalf("first sync: %v", err)
	}
	store := NewSyncStateStore(db)
	first, found, err := store.Cursor("usage_events")
	if err != nil || !found {
		t.Fatalf("cursor missing after first sync: %v", err)
	}

	time.Sleep(20 * time.Millisecond)
	if err := scheduler.syncOnce(ctx); err != nil {
		t.Fatalf("zero-row sync: %v", err)
	}
	second, _, err := store.Cursor("usage_events")
	if err != nil {
		t.Fatalf("cursor read: %v", err)
	}
	if second.LastSuccessAt == nil || first.LastSuccessAt == nil {
		t.Fatal("last_success_at must be recorded")
	}
	if !second.LastSuccessAt.After(*first.LastSuccessAt) {
		t.Fatalf("zero-row round must refresh last_success_at: first=%v second=%v", first.LastSuccessAt, second.LastSuccessAt)
	}
	if second.LastProcessedID != first.LastProcessedID {
		t.Fatalf("zero-row round must not move the id floor: first=%d second=%d", first.LastProcessedID, second.LastProcessedID)
	}
}

// Regression for the QC-confirmed blocker: an event the source archives (hot
// → archive lane move, id preserved) must survive reconcile with its original
// cost, pricing revision, AND row id. The previous per-lane phantom delete
// removed it as a phantom of the hot lane and reinserted it from the archive
// lane freshly priced — rewriting immutable cost history and re-aggregating
// it above the watermark.
func TestReconcilePreservesLaneMovedEventCostAndRowID(t *testing.T) {
	sourcePath, sourceDB := createSourceDB(t, true)
	now := time.Now()
	insertSourceEvent(t, sourceDB, "usage_events", 1, now.Add(-time.Hour), "claude-3-5-sonnet", "req-1")

	db := openTestCoworkerDB(t)
	cost := &fakeCost{cost: 100, status: "final", revision: "rev-1"}
	scheduler := newTestScheduler(t, sourcePath, db, cost, nil, 100)
	ctx := context.Background()
	if err := scheduler.syncOnce(ctx); err != nil {
		t.Fatalf("initial sync: %v", err)
	}
	before := loadCoworkerEvent(t, db, 1)
	if before.CostMicroUSD == nil || *before.CostMicroUSD != 100 {
		t.Fatalf("setup cost = %v, want 100", before.CostMicroUSD)
	}

	// Lane move in the source: hot → archive, same id.
	if _, err := sourceDB.Exec(`INSERT INTO usage_events_archive SELECT * FROM usage_events WHERE id = 1`); err != nil {
		t.Fatalf("archive source event: %v", err)
	}
	if _, err := sourceDB.Exec(`DELETE FROM usage_events WHERE id = 1`); err != nil {
		t.Fatalf("delete hot source event: %v", err)
	}

	// Pricing moves forward; reconcile must never apply it retroactively.
	cost.set(999, "final", "rev-2")
	if err := scheduler.reconcileAffectedTables(ctx); err != nil {
		t.Fatalf("reconcile: %v", err)
	}

	after := loadCoworkerEvent(t, db, 1)
	if after.CostMicroUSD == nil || *after.CostMicroUSD != 100 {
		t.Fatalf("lane-moved cost after reconcile = %v, want immutable 100", after.CostMicroUSD)
	}
	if after.PricingRevision == nil || *after.PricingRevision != "rev-1" {
		t.Fatalf("lane-moved revision after reconcile = %v, want rev-1", after.PricingRevision)
	}
	if after.ID != before.ID {
		t.Fatalf("lane-moved row id changed: before=%d after=%d — re-aggregation risk", before.ID, after.ID)
	}
	if after.SourceTable != "usage_events_archive" {
		t.Fatalf("source_table must follow the lane move, got %q", after.SourceTable)
	}
}

// The full structured field chain must survive source → sync → coworker DB:
// every column the spec lists for viewer Request Events has to arrive intact,
// not just the token aggregates.
func TestExtendedFieldsSurviveSyncEndToEnd(t *testing.T) {
	sourcePath, sourceDB := createSourceDB(t, false)
	now := time.Now()
	stored := timeutil.FormatStorageTime(now.Add(-time.Minute))
	_, err := sourceDB.Exec(`INSERT INTO usage_events (
		id, timestamp, created_at, api_group_key, provider, endpoint, auth_type, request_id,
		session_id, model, response_model, service_tier, effective_service_tier, auth_index,
		failed, status_code, latency_ms, input_tokens, output_tokens, reasoning_tokens,
		cached_tokens, cache_read_tokens, cache_creation_tokens, total_tokens, source,
		event_key, execution_id, trace_id, parent_session_id, node_kind, is_fork,
		is_compaction, x_forwarded_for, model_alias, response_service_tier, ttft_ms
	) VALUES (?, ?, ?, 'cmk:kid1', 'anthropic', '/v1/messages', 'api_key', 'req-x',
		'sess-1', 'claude-3-5-sonnet', 'claude-3-5-sonnet-20250101', 'auto', 'default', 'idx-7',
		0, 200, 1500, 100, 50, 10, 5, 3, 2, 165, 'api',
		'evt-key-1', 'exec-1', 'trace-1', 'parent-1', 'child', 1, 0,
		'203.0.113.9, 10.0.0.1', 'claude-sonnet-alias', 'scale', 640)`,
		int64(1), stored, stored)
	if err != nil {
		t.Fatalf("insert extended source event: %v", err)
	}

	db := openTestCoworkerDB(t)
	scheduler := newTestScheduler(t, sourcePath, db, &fakeCost{cost: 100, status: "final", revision: "rev-1"}, nil, 100)
	if err := scheduler.syncOnce(context.Background()); err != nil {
		t.Fatalf("sync: %v", err)
	}

	event := loadCoworkerEvent(t, db, 1)
	assertStr := func(label string, got *string, want string) {
		t.Helper()
		if got == nil || *got != want {
			t.Fatalf("%s = %v, want %q", label, got, want)
		}
	}
	if event.EventKey != "evt-key-1" {
		t.Fatalf("event_key = %q, want evt-key-1", event.EventKey)
	}
	assertStr("execution_id", event.ExecutionID, "exec-1")
	assertStr("trace_id", event.TraceID, "trace-1")
	assertStr("parent_session_id", event.ParentSessionID, "parent-1")
	assertStr("node_kind", event.NodeKind, "child")
	assertStr("x_forwarded_for", event.XForwardedFor, "203.0.113.9, 10.0.0.1")
	assertStr("model_alias", event.ModelAlias, "claude-sonnet-alias")
	if event.ResponseServiceTier != "scale" {
		t.Fatalf("response_service_tier = %q, want scale", event.ResponseServiceTier)
	}
	if event.TTFTMS == nil || *event.TTFTMS != 640 {
		t.Fatalf("ttft_ms = %v, want 640", event.TTFTMS)
	}
	if event.IsFork == nil || !*event.IsFork {
		t.Fatalf("is_fork = %v, want true", event.IsFork)
	}
	if event.IsCompaction == nil || *event.IsCompaction {
		t.Fatalf("is_compaction = %v, want false", event.IsCompaction)
	}
}

// Sources on the older lineage lack the extended columns entirely; they must
// still sync, with the absent fields surfacing as absence instead of failing
// the read or fabricating zero values.
func TestLegacySourceSchemaSyncsWithAbsentExtendedFields(t *testing.T) {
	sourcePath, sourceDB := createSourceDBWithSchema(t, false, legacySourceEventColumns)
	insertSourceEvent(t, sourceDB, "usage_events", 1, time.Now().Add(-time.Minute), "claude-3-5-sonnet", "req-legacy")

	db := openTestCoworkerDB(t)
	scheduler := newTestScheduler(t, sourcePath, db, &fakeCost{cost: 100, status: "final", revision: "rev-1"}, nil, 100)
	if err := scheduler.syncOnce(context.Background()); err != nil {
		t.Fatalf("legacy schema sync: %v", err)
	}

	event := loadCoworkerEvent(t, db, 1)
	for _, absent := range []*string{
		event.ExecutionID, event.TraceID, event.ParentSessionID, event.NodeKind,
		event.XForwardedFor, event.ModelAlias,
	} {
		if absent != nil && *absent != "" {
			t.Fatalf("absent legacy field fabricated a value: %q", *absent)
		}
	}
	if event.TTFTMS != nil {
		t.Fatalf("absent legacy ttft_ms fabricated a value: %d", *event.TTFTMS)
	}
	if event.Model != "claude-3-5-sonnet" {
		t.Fatalf("core field lost: model = %q", event.Model)
	}
}

// Extreme inversion: rows carrying timestamps far outside the overlap window
// with HIGH ids must still sync, because the id backstop scan is ordered by id
// and cannot skip them — the architect's live-scan skip scenario. With the old
// merged single-scan design these rows were permanent losses.
func TestExtremeInvertedTimestampsNeverEscapeBackstop(t *testing.T) {
	sourcePath, sourceDB := createSourceDB(t, false)
	now := time.Now()
	for id := int64(1); id <= 3; id++ {
		insertSourceEvent(t, sourceDB, "usage_events", id, now.Add(-time.Duration(id)*time.Minute), "claude-3-5-sonnet", fmt.Sprintf("req-%d", id))
	}

	db := openTestCoworkerDB(t)
	scheduler := newTestScheduler(t, sourcePath, db, &fakeCost{cost: 100, status: "final", revision: "rev-1"}, nil, 1)
	ctx := context.Background()
	if err := scheduler.syncOnce(ctx); err != nil {
		t.Fatalf("first sync: %v", err)
	}

	// id=4 carries a 30-day-old timestamp — far outside any overlap window,
	// simulating a severely delayed ingestion or batch replay. id=5 is fresh.
	insertSourceEvent(t, sourceDB, "usage_events", 4, now.Add(-30*24*time.Hour), "claude-3-5-sonnet", "req-ancient")
	insertSourceEvent(t, sourceDB, "usage_events", 5, now, "claude-3-5-sonnet", "req-fresh")

	if err := scheduler.syncOnce(ctx); err != nil {
		t.Fatalf("inversion sync: %v", err)
	}
	if got := countCoworkerEvents(t, db); got != 5 {
		t.Fatalf("event count = %d, want 5 — id-ordered backstop is structurally lossless", got)
	}
	event := loadCoworkerEvent(t, db, 4)
	if event.RequestID != "req-ancient" {
		t.Fatalf("ancient-timestamp row missing or wrong: %q", event.RequestID)
	}
}

func syncRoundLogEntries(hook *logtest.Hook) []*logrus.Entry {
	var out []*logrus.Entry
	for _, entry := range hook.AllEntries() {
		if entry.Message == syncRoundLogMessage {
			out = append(out, entry)
		}
	}
	return out
}

func TestRoundLogsFirstSuccessRecoveryAndEveryTenMinutes(t *testing.T) {
	hook := logtest.NewGlobal()
	t.Cleanup(func() { logrus.StandardLogger().ReplaceHooks(make(logrus.LevelHooks)) })
	f := newMirrorFixture(t)
	ctx := context.Background()
	f.seedKey(1, "key-one", "one")

	f.round()
	if got := len(syncRoundLogEntries(hook)); got != 1 {
		t.Fatalf("first success logged %d lines, want 1", got)
	}
	f.clock.Advance(time.Minute)
	f.round()
	f.clock.Advance(9 * time.Minute)
	f.round()
	if got := len(syncRoundLogEntries(hook)); got != 2 {
		t.Fatalf("after ten minutes logged %d lines, want 2", got)
	}

	f.mustExecMain(`ALTER TABLE usage_events DROP COLUMN source`)
	f.clock.Advance(time.Minute)
	if err := f.scheduler.runRound(ctx); err == nil {
		t.Fatal("round with broken event schema succeeded")
	}
	f.mustExecMain(`ALTER TABLE usage_events ADD COLUMN source TEXT`)
	f.clock.Advance(time.Minute)
	f.round()
	entries := syncRoundLogEntries(hook)
	if len(entries) != 3 {
		t.Fatalf("recovery logged %d lines total, want 3", len(entries))
	}
	for _, entry := range entries {
		if entry.Level != logrus.InfoLevel {
			t.Fatalf("sync line level = %s, want info", entry.Level)
		}
	}

	f.clock.Advance(time.Minute)
	f.round()
	if got := len(syncRoundLogEntries(hook)); got != 3 {
		t.Fatalf("steady round inside interval logged a line: total %d", got)
	}
}

func lastSyncRoundEntry(t *testing.T, hook *logtest.Hook) *logrus.Entry {
	t.Helper()
	entries := syncRoundLogEntries(hook)
	if len(entries) == 0 {
		t.Fatal("no sync round line was logged")
	}
	return entries[len(entries)-1]
}

func TestRoundLogLineCarriesCountsAgeDurationAndResult(t *testing.T) {
	hook := logtest.NewGlobal()
	t.Cleanup(func() { logrus.StandardLogger().ReplaceHooks(make(logrus.LevelHooks)) })
	f := newMirrorFixture(t)
	now := f.clock.Now()
	f.seedKey(1, "secret-key-one", "secret-alias-one")
	f.seedKey(2, "secret-key-two", "secret-alias-two")
	f.seedIdentity(1, "secret-identity", "secret-name")
	f.seedCycle(1, now.Add(-time.Hour), now.Add(4*time.Hour), 1)
	f.seedSegment(1, 1, 90, now.Add(-time.Hour), now.Add(-30*time.Minute))
	f.seedSegment(2, 1, 80, now.Add(-30*time.Minute), now)
	f.seedError(1, "secret-body")
	insertMainEvent(t, f, 1, now.Add(-10*time.Minute), "secret-identity")
	insertMainEvent(t, f, 2, now.Add(-90*time.Second), "secret-identity")
	insertMainEvent(t, f, 3, now.Add(-time.Hour), "secret-identity")
	f.mustExecMain(`INSERT INTO usage_events_archive SELECT * FROM usage_events WHERE id = 3`)
	f.mustExecMain(`DELETE FROM usage_events WHERE id = 3`)
	f.scheduler.afterRound = func() { f.clock.Advance(1500 * time.Millisecond) }

	f.round()

	entry := lastSyncRoundEntry(t, hook)
	want := map[string]any{
		"result":                      "ok",
		"error_class":                 "",
		"duration_ms":                 int64(1500),
		"newest_event_age_seconds":    91.5,
		"rows_usage_events":           int64(2),
		"rows_usage_events_archive":   int64(1),
		"rows_cpa_api_keys":           int64(2),
		"rows_usage_identities":       int64(1),
		"rows_quota_cycles":           int64(1),
		"rows_quota_percent_segments": int64(2),
		"rows_error_events":           int64(1),
	}
	for field, value := range want {
		if entry.Data[field] != value {
			t.Errorf("%s = %v, want %v", field, entry.Data[field], value)
		}
	}
	if tables, ok := entry.Data["tables_in_error"].([]string); !ok || len(tables) != 0 {
		t.Errorf("tables_in_error = %v, want none", entry.Data["tables_in_error"])
	}
	if len(entry.Data) != len(want)+1 {
		t.Errorf("sync line has %d fields, want %d", len(entry.Data), len(want)+1)
	}
	if line, err := entry.String(); err != nil || strings.Contains(line, "secret") {
		t.Errorf("sync line must carry counts only (err=%v)", err)
	}
}

func TestRoundLogResultNamesFailedTables(t *testing.T) {
	hook := logtest.NewGlobal()
	t.Cleanup(func() { logrus.StandardLogger().ReplaceHooks(make(logrus.LevelHooks)) })
	f := newMirrorFixture(t)
	f.round()

	f.mustExecMain(`ALTER TABLE cpa_api_keys DROP COLUMN key_alias`)
	f.clock.Advance(10 * time.Minute)
	f.round()
	entry := lastSyncRoundEntry(t, hook)
	if entry.Data["result"] != "partial" || !reflect.DeepEqual(entry.Data["tables_in_error"], []string{"cpa_api_keys"}) {
		t.Fatalf("lane failure logged result=%v tables=%v, want partial [cpa_api_keys]", entry.Data["result"], entry.Data["tables_in_error"])
	}

	f.mustExecMain(`ALTER TABLE usage_events DROP COLUMN source`)
	f.clock.Advance(10 * time.Minute)
	if err := f.scheduler.runRound(context.Background()); err == nil {
		t.Fatal("round with broken event schema succeeded")
	}
	entry = lastSyncRoundEntry(t, hook)
	wantTables := []string{"usage_events", "usage_events_archive", "cpa_api_keys"}
	if entry.Data["result"] != "failed" || entry.Data["error_class"] != ErrorClassSourceSchema || !reflect.DeepEqual(entry.Data["tables_in_error"], wantTables) {
		t.Fatalf("event failure logged result=%v class=%v tables=%v, want failed source_schema %v", entry.Data["result"], entry.Data["error_class"], entry.Data["tables_in_error"], wantTables)
	}
}

func TestAfterRoundCallbackRunsOnlyAfterSuccessfulRound(t *testing.T) {
	f := newMirrorFixture(t)
	ctx := context.Background()
	calls := 0
	reader, err := OpenSourceReadOnly(f.mainPath)
	if err != nil {
		t.Fatalf("open source read-only: %v", err)
	}
	t.Cleanup(func() { reader.Close() })
	scheduler := NewScheduler(reader, f.coworker, f.cost, f.runner, SchedulerOptions{
		Interval: time.Minute, ReadOverlap: 30 * time.Minute, StaleAfter: 15 * time.Minute, PageSize: 100,
		WorkDir: t.TempDir(), Clock: f.clock.Now, AfterRound: func() { calls++ },
	})

	if err := scheduler.runRound(ctx); err != nil {
		t.Fatalf("first round: %v", err)
	}
	if calls != 1 {
		t.Fatalf("callback calls after success = %d, want 1", calls)
	}
	f.mustExecMain(`ALTER TABLE usage_events DROP COLUMN source`)
	if err := scheduler.runRound(ctx); err == nil {
		t.Fatal("round with broken event schema succeeded")
	}
	if calls != 1 {
		t.Fatalf("callback ran after failed round: calls %d, want 1", calls)
	}
}

// A round that commits one batch and then fails must still refresh the read
// state, or the committed rows stay out of the recent-event cache until a later
// successful round.
func TestAfterRoundCallbackRunsWhenFailedRoundCommittedEvents(t *testing.T) {
	f := newMirrorFixture(t)
	now := f.clock.Now()
	insertMainEvent(t, f, 1, now.Add(-30*time.Minute), "auth-1")
	insertMainEvent(t, f, 2, now.Add(-29*time.Minute), "auth-1")
	calls := 0
	f.scheduler.afterRound = func() { calls++ }
	f.scheduler.pageSize = 2
	f.round()
	if calls != 1 {
		t.Fatalf("callback calls after first successful round = %d, want 1", calls)
	}

	insertMainEvent(t, f, 3, now.Add(-28*time.Minute), "auth-1")
	insertMainEvent(t, f, 4, now.Add(-27*time.Minute), "auth-1")
	insertMainEvent(t, f, 5, now.Add(-26*time.Minute), "auth-1")
	if err := f.coworker.Exec(`CREATE TRIGGER fail_fifth_event BEFORE INSERT ON usage_events
		WHEN NEW.source_event_id = 5 BEGIN SELECT RAISE(ABORT, 'injected batch failure'); END`).Error; err != nil {
		t.Fatalf("create failing trigger: %v", err)
	}
	if err := f.scheduler.runRound(context.Background()); err == nil {
		t.Fatal("round with injected batch failure succeeded")
	}

	var committed int64
	if err := f.coworker.Model(&entities.UsageEvent{}).Where("source_event_id IN ?", []int64{3, 4}).Count(&committed).Error; err != nil {
		t.Fatalf("count committed events: %v", err)
	}
	if committed != 2 {
		t.Fatalf("committed batch rows = %d, want 2", committed)
	}
	if calls != 2 {
		t.Fatalf("callback calls after failed round with committed rows = %d, want 2", calls)
	}
}

// A restart reopens main after an event column changed. The reopen must succeed,
// the copy lanes must keep syncing, and the status must name the event tables.
func TestRestartAfterEventSchemaChangeKeepsCopyLanesAndNamesEventTables(t *testing.T) {
	f := newMirrorFixture(t)
	now := f.clock.Now()
	insertMainEvent(t, f, 1, now.Add(-10*time.Minute), "auth-1")
	f.seedKey(1, "key-one", "alias-one")
	f.round()

	f.mustExecMain(`ALTER TABLE usage_events DROP COLUMN source`)
	f.seedKey(2, "key-two", "alias-two")

	restarted := NewSchedulerWithOpener(func(context.Context) (*SourceReader, error) {
		return OpenSourceReadOnly(f.mainPath)
	}, f.coworker, f.cost, f.runner, SchedulerOptions{
		Interval: time.Minute, ReadOverlap: 30 * time.Minute, StaleAfter: 15 * time.Minute, PageSize: 100,
		WorkDir: t.TempDir(), Clock: f.clock.Now,
	})
	t.Cleanup(func() { _ = restarted.Close() })
	if err := restarted.runRound(context.Background()); !errors.Is(err, ErrUnknownSourceSchema) {
		t.Fatalf("round after event schema change = %v, want ErrUnknownSourceSchema", err)
	}

	var keys int64
	if err := f.coworker.Table("cpa_api_keys").Count(&keys).Error; err != nil {
		t.Fatalf("count copied API keys: %v", err)
	}
	if keys != 2 {
		t.Fatalf("copied API keys after event schema change = %d, want 2", keys)
	}
	status := restarted.Status()
	if !status.SourceAvailable || status.EventErrorClass != ErrorClassSourceSchema {
		t.Fatalf("status source_available=%t event_error_class=%q, want true and %q", status.SourceAvailable, status.EventErrorClass, ErrorClassSourceSchema)
	}
	namesUsageEvents := false
	for _, name := range restarted.failedEventTables() {
		if name == "usage_events" {
			namesUsageEvents = true
		}
	}
	if !namesUsageEvents {
		t.Fatalf("failed event tables %v do not name usage_events", restarted.failedEventTables())
	}
}

func TestRenamedRequiredEventColumnKeepsCopyLanesAndNamesEventTables(t *testing.T) {
	for _, table := range []string{"usage_events", "usage_events_archive"} {
		for _, column := range requiredSourceColumns["usage_events"] {
			t.Run(table+"."+column, func(t *testing.T) {
				f := newMirrorFixture(t)
				now := f.clock.Now()
				insertMainEvent(t, f, 1, now.Add(-10*time.Minute), "auth-1")
				insertMainEvent(t, f, 2, now.Add(-9*time.Minute), "auth-2")
				f.mustExecMain(`INSERT INTO usage_events_archive SELECT * FROM usage_events WHERE id = 2`)
				f.mustExecMain(`DELETE FROM usage_events WHERE id = 2`)
				f.seedKey(1, "key-one", "alias-one")
				f.round()

				f.mustExecMain(fmt.Sprintf(`ALTER TABLE %s RENAME COLUMN %s TO %s_renamed`, table, column, column))
				f.seedKey(2, "key-two", "alias-two")

				restarted := NewSchedulerWithOpener(func(context.Context) (*SourceReader, error) {
					return OpenSourceReadOnly(f.mainPath)
				}, f.coworker, f.cost, f.runner, SchedulerOptions{
					Interval: time.Minute, ReadOverlap: 30 * time.Minute, StaleAfter: 15 * time.Minute, PageSize: 100,
					WorkDir: t.TempDir(), Clock: f.clock.Now,
				})
				t.Cleanup(func() { _ = restarted.Close() })
				if err := restarted.runRound(context.Background()); !errors.Is(err, ErrUnknownSourceSchema) {
					t.Fatalf("round after renaming %s.%s = %v, want ErrUnknownSourceSchema", table, column, err)
				}

				var keys int64
				if err := f.coworker.Table("cpa_api_keys").Count(&keys).Error; err != nil {
					t.Fatalf("count copied API keys: %v", err)
				}
				if keys != 2 {
					t.Fatalf("copied API keys after renaming %s.%s = %d, want 2", table, column, keys)
				}
				status := restarted.Status()
				if !status.SourceAvailable || status.EventErrorClass != ErrorClassSourceSchema {
					t.Fatalf("status source_available=%t event_error_class=%q after renaming %s.%s, want true and %q",
						status.SourceAvailable, status.EventErrorClass, table, column, ErrorClassSourceSchema)
				}
				names := restarted.failedEventTables()
				if !slices.Contains(names, "usage_events") {
					t.Fatalf("failed event tables %v after renaming %s.%s do not name usage_events", names, table, column)
				}
				if table == archiveLane && !slices.Contains(names, archiveLane) {
					t.Fatalf("failed event tables %v after renaming %s.%s do not name %s", names, table, column, archiveLane)
				}
			})
		}
	}
}

func localOutputTokens(t *testing.T, f *mirrorFixture, sourceEventID int64) int64 {
	t.Helper()
	var tokens int64
	if err := f.coworker.Raw(`SELECT output_tokens FROM usage_events WHERE source_event_id = ?`, sourceEventID).Scan(&tokens).Error; err != nil {
		t.Fatalf("read local output_tokens for source event %d: %v", sourceEventID, err)
	}
	return tokens
}

// validateSourceForTest runs the round's schema check on a handle a test opens
// directly, because every event read requires that check to have passed first.
func validateSourceForTest(t *testing.T, reader *SourceReader) {
	t.Helper()
	if err := reader.ValidateSourceSchema(context.Background()); err != nil {
		t.Fatalf("validate source schema: %v", err)
	}
}

func restartWithOpener(t *testing.T, f *mirrorFixture, repairLookback time.Duration) *Scheduler {
	t.Helper()
	restarted := NewSchedulerWithOpener(func(context.Context) (*SourceReader, error) {
		return OpenSourceReadOnly(f.mainPath)
	}, f.coworker, f.cost, f.runner, SchedulerOptions{
		Interval: time.Minute, ReadOverlap: 30 * time.Minute, StaleAfter: 15 * time.Minute, PageSize: 100,
		RepairLookback: repairLookback, WorkDir: t.TempDir(), Clock: f.clock.Now,
	})
	t.Cleanup(func() { _ = restarted.Close() })
	return restarted
}

func TestEventColumnMissingBeforeFirstRoundStoresNothing(t *testing.T) {
	for _, table := range []string{"usage_events", archiveLane} {
		t.Run(table, func(t *testing.T) {
			f := newMirrorFixture(t)
			now := f.clock.Now()
			insertMainEvent(t, f, 1, now.Add(-10*time.Minute), "auth-1")
			insertMainEvent(t, f, 2, now.Add(-9*time.Minute), "auth-2")
			f.mustExecMain(`INSERT INTO usage_events_archive SELECT * FROM usage_events WHERE id = 1`)
			f.mustExecMain(`DELETE FROM usage_events WHERE id = 1`)
			f.mustExecMain(fmt.Sprintf(`ALTER TABLE %s RENAME COLUMN output_tokens TO output_tokens_renamed`, table))
			f.seedKey(1, "key-one", "alias-one")

			if err := f.scheduler.runRound(context.Background()); !errors.Is(err, ErrUnknownSourceSchema) {
				t.Fatalf("first round after renaming %s.output_tokens = %v, want ErrUnknownSourceSchema", table, err)
			}
			var events int64
			if err := f.coworker.Table("usage_events").Count(&events).Error; err != nil {
				t.Fatalf("count local events: %v", err)
			}
			if events != 0 {
				t.Fatalf("local events after %s.output_tokens rename = %d, want 0", table, events)
			}
			for _, lane := range eventLanes {
				if _, found, err := f.scheduler.state.Cursor(lane); err != nil || found {
					t.Fatalf("cursor %s after %s schema drift found=%t err=%v, want none", lane, table, found, err)
				}
			}
			var keys int64
			if err := f.coworker.Table("cpa_api_keys").Count(&keys).Error; err != nil {
				t.Fatalf("count copied API keys: %v", err)
			}
			if keys != 1 {
				t.Fatalf("copied API keys after %s schema drift = %d, want 1", table, keys)
			}
		})
	}
}

func TestEventColumnDriftBeforeRepairLookbackKeepsGoodRows(t *testing.T) {
	f := newMirrorFixture(t)
	now := f.clock.Now()
	insertMainEvent(t, f, 1, now.Add(-10*time.Minute), "auth-1")
	f.seedKey(1, "key-one", "alias-one")
	f.round()
	if got := localOutputTokens(t, f, 1); got != 5 {
		t.Fatalf("local output_tokens before drift = %d, want 5", got)
	}

	f.mustExecMain(`ALTER TABLE usage_events RENAME COLUMN output_tokens TO output_tokens_renamed`)
	f.seedKey(2, "key-two", "alias-two")
	restarted := restartWithOpener(t, f, time.Hour)
	if err := restarted.runRound(context.Background()); !errors.Is(err, ErrUnknownSourceSchema) {
		t.Fatalf("restart round after output_tokens rename = %v, want ErrUnknownSourceSchema", err)
	}

	if got := localOutputTokens(t, f, 1); got != 5 {
		t.Fatalf("local output_tokens after repair-lookback restart = %d, want 5 untouched", got)
	}
	var keys int64
	if err := f.coworker.Table("cpa_api_keys").Count(&keys).Error; err != nil {
		t.Fatalf("count copied API keys: %v", err)
	}
	if keys != 2 {
		t.Fatalf("copied API keys after schema drift = %d, want 2", keys)
	}
}

func TestArchiveOnlyColumnDriftKeepsEventRowsAndCopyLanes(t *testing.T) {
	f := newMirrorFixture(t)
	now := f.clock.Now()
	insertMainEvent(t, f, 1, now.Add(-10*time.Minute), "auth-1")
	insertMainEvent(t, f, 2, now.Add(-9*time.Minute), "auth-2")
	f.mustExecMain(`INSERT INTO usage_events_archive SELECT * FROM usage_events WHERE id = 2`)
	f.mustExecMain(`DELETE FROM usage_events WHERE id = 2`)
	f.seedKey(1, "key-one", "alias-one")
	f.round()

	f.mustExecMain(`ALTER TABLE usage_events_archive RENAME COLUMN output_tokens TO output_tokens_renamed`)
	insertMainEvent(t, f, 3, now.Add(-8*time.Minute), "auth-3")
	f.mustExecMain(`INSERT INTO usage_events_archive SELECT * FROM usage_events WHERE id = 3`)
	f.mustExecMain(`DELETE FROM usage_events WHERE id = 3`)
	f.seedKey(2, "key-two", "alias-two")

	restarted := restartWithOpener(t, f, time.Hour)
	if err := restarted.runRound(context.Background()); !errors.Is(err, ErrUnknownSourceSchema) {
		t.Fatalf("round after archive output_tokens rename = %v, want ErrUnknownSourceSchema", err)
	}
	for _, id := range []int64{1, 2} {
		if got := localOutputTokens(t, f, id); got != 5 {
			t.Fatalf("local output_tokens for event %d after archive drift = %d, want 5 untouched", id, got)
		}
	}
	var archivedCopies int64
	if err := f.coworker.Table("usage_events").Where("source_event_id = ?", 3).Count(&archivedCopies).Error; err != nil {
		t.Fatalf("count copied archive event 3: %v", err)
	}
	if archivedCopies != 0 {
		t.Fatalf("archive event 3 copied with drifted archive schema = %d rows, want 0", archivedCopies)
	}
	var keys int64
	if err := f.coworker.Table("cpa_api_keys").Count(&keys).Error; err != nil {
		t.Fatalf("count copied API keys: %v", err)
	}
	if keys != 2 {
		t.Fatalf("copied API keys after archive drift = %d, want 2", keys)
	}
}
