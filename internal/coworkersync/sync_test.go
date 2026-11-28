package coworkersync

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/timeutil"
	_ "github.com/mattn/go-sqlite3"
	"gorm.io/driver/sqlite"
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
	path := filepath.Join(t.TempDir(), "main.db")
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

func openTestCoworkerDB(t *testing.T) *gorm.DB {
	t.Helper()
	path := filepath.Join(t.TempDir(), "coworker.db")
	db, err := gorm.Open(sqlite.Open(path), &gorm.Config{})
	if err != nil {
		t.Fatalf("open coworker db: %v", err)
	}
	sqlDB, err := db.DB()
	if err != nil {
		t.Fatalf("load coworker sql db: %v", err)
	}
	t.Cleanup(func() {
		if err := sqlDB.Close(); err != nil {
			t.Errorf("close coworker db: %v", err)
		}
	})
	if err := db.AutoMigrate(
		&entities.UsageEvent{},
		&entities.CoworkerSyncState{},
		&entities.CoworkerUsageIdentity{},
		&entities.CoworkerPricingSnapshot{},
	); err != nil {
		t.Fatalf("automigrate coworker schema: %v", err)
	}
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
	available  bool
	revision   string
	callsCount int
}

func (f *fakeCost) CostForEvent(event *entities.UsageEvent) (int64, bool, string) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.callsCount++
	return f.cost, f.available, f.revision
}

func (f *fakeCost) set(cost int64, available bool, revision string) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.cost, f.available, f.revision = cost, available, revision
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
	return NewScheduler(reader, db, cost, committer, SchedulerOptions{
		Interval:    time.Minute,
		ReadOverlap: 30 * time.Minute,
		StaleAfter:  15 * time.Minute,
		PageSize:    pageSize,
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
	cost := &fakeCost{cost: 4200, available: true, revision: "rev-1"}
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
func TestIdentityRefreshReflectsDeletions(t *testing.T) {
	sourcePath, sourceDB := createSourceDB(t, false)
	insertSourceIdentity(t, sourceDB, 1, "alpha")
	insertSourceIdentity(t, sourceDB, 2, "beta")

	db := openTestCoworkerDB(t)
	scheduler := newTestScheduler(t, sourcePath, db, &fakeCost{available: false}, nil, 100)
	ctx := context.Background()

	if err := scheduler.syncOnce(ctx); err != nil {
		t.Fatalf("sync once: %v", err)
	}
	var count int64
	if err := db.Table("coworker_usage_identities").Count(&count).Error; err != nil {
		t.Fatalf("count identities: %v", err)
	}
	if count != 2 {
		t.Fatalf("identity count = %d, want 2", count)
	}

	if _, err := sourceDB.Exec(`DELETE FROM usage_identities WHERE id = 2`); err != nil {
		t.Fatalf("delete source identity: %v", err)
	}
	if err := scheduler.syncOnce(ctx); err != nil {
		t.Fatalf("second sync: %v", err)
	}
	if err := db.Table("coworker_usage_identities").Count(&count).Error; err != nil {
		t.Fatalf("recount identities: %v", err)
	}
	if count != 1 {
		t.Fatalf("identity count after deletion = %d, want 1", count)
	}
	var remaining []string
	if err := db.Table("coworker_usage_identities").Pluck("name", &remaining).Error; err != nil {
		t.Fatalf("load remaining identity: %v", err)
	}
	if len(remaining) != 1 || remaining[0] != "alpha" {
		t.Fatalf("remaining identities = %v, want [alpha]", remaining)
	}
}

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
	scheduler := newTestScheduler(t, sourcePath, db, &fakeCost{cost: 100, available: true, revision: "rev-1"}, nil, 100)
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
	cost := &fakeCost{cost: 100, available: true, revision: "rev-1"}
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
	cost.set(999, true, "rev-2")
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
	scheduler := newTestScheduler(t, sourcePath, db, &fakeCost{available: false}, nil, 100)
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
	scheduler := newTestScheduler(t, sourcePath, db, &fakeCost{cost: 100, available: true, revision: "rev-1"}, committer, 100)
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
	scheduler := newTestScheduler(t, sourcePath, db, &fakeCost{cost: 100, available: true, revision: "rev-1"}, nil, 100)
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
	scheduler := newTestScheduler(t, sourcePath, db, &fakeCost{cost: 100, available: true, revision: "rev-1"}, nil, 100)
	ctx := context.Background()
	if err := scheduler.syncOnce(ctx); err != nil {
		t.Fatalf("initial sync: %v", err)
	}
	before := loadCoworkerEvent(t, db, 1)

	// A poisoned row inside the staged copy aborts the replacement transaction.
	insertSourceEvent(t, sourceDB, "usage_events", 4, now, "poison-model", "req-4")
	snapshot, err := NewBackupSnapshot(ctx, scheduler.source)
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
	cost := &fakeCost{cost: 100, available: true, revision: "rev-1"}
	scheduler := newTestScheduler(t, sourcePath, db, cost, nil, 100)
	ctx := context.Background()
	if err := scheduler.syncOnce(ctx); err != nil {
		t.Fatalf("initial sync: %v", err)
	}

	cost.set(999, true, "rev-2")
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
	cost := &fakeCost{cost: 100, available: true, revision: "rev-1"}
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
	scheduler := newTestScheduler(t, sourcePath, db, &fakeCost{available: false}, nil, 100)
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
	scheduler := newTestScheduler(t, sourcePath, db, &fakeCost{cost: 100, available: true, revision: "rev-1"}, nil, 1)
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
	scheduler := newTestScheduler(t, sourcePath, db, &fakeCost{cost: 100, available: true, revision: "rev-1"}, nil, 100)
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
	cost := &fakeCost{cost: 100, available: true, revision: "rev-1"}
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
	cost.set(999, true, "rev-2")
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
	scheduler := newTestScheduler(t, sourcePath, db, &fakeCost{cost: 100, available: true, revision: "rev-1"}, nil, 100)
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
	scheduler := newTestScheduler(t, sourcePath, db, &fakeCost{cost: 100, available: true, revision: "rev-1"}, nil, 100)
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
	scheduler := newTestScheduler(t, sourcePath, db, &fakeCost{cost: 100, available: true, revision: "rev-1"}, nil, 1)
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

// A transient warmup failure must not kill the scheduler: the retry helper
// returns only on success or context cancellation.
func TestWarmupPricingRetriesUntilSuccess(t *testing.T) {
	attempts := 0
	err := warmUpPricingWithRetry(context.Background(), func(context.Context) error {
		attempts++
		if attempts < 3 {
			return errors.New("credit-manager briefly unavailable")
		}
		return nil
	})
	if err != nil {
		t.Fatalf("expected warmup to succeed after retries, got %v", err)
	}
	if attempts != 3 {
		t.Fatalf("attempts = %d, want 3", attempts)
	}
}

func TestWarmupPricingRetryStopsOnContextCancel(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if err := warmUpPricingWithRetry(ctx, func(context.Context) error {
		return errors.New("still unavailable")
	}); err == nil {
		t.Fatal("expected cancellation to end the retry loop with an error")
	}
}
