package coworkersync

import (
	"context"
	"database/sql"
	"fmt"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/repository"
	_ "github.com/mattn/go-sqlite3"
	"gorm.io/driver/sqlite"
	"gorm.io/gorm"
)

// TestBackfillAndBusyCycleLoad proves the accepted-risk budget: full quota
// cycle recomputation during backfill AND on a busy active cycle must stay
// inside budgets while the scheduler keeps its 60 second cadence. Budgets are
// explicit because silent regression here is what makes quota aggregation
// fall behind live traffic.
// (ref: DL-009)
func TestBackfillAndBusyCycleLoad(t *testing.T) {
	if testing.Short() {
		t.Skip("load validation runs in the hardening gate, not the fast suite")
	}
	const (
		referenceEvents = 14969 // reference snapshot scale
		backfillBudget  = 5 * time.Minute
		cycleBudget     = 30 * time.Second
		maxIterLatency  = 90 * time.Second // scheduler responsiveness bound
	)

	env := newLoadTestEnv(t, referenceEvents) // synthetic events; no snapshot rows

	start := time.Now()
	if err := env.runBackfill(context.Background()); err != nil {
		t.Fatalf("backfill failed: %v", err)
	}
	backfillElapsed := time.Since(start)
	t.Logf("load measurement: reference backfill events=%d elapsed=%v budget=%v", referenceEvents, backfillElapsed, backfillBudget)
	if backfillElapsed > backfillBudget {
		t.Fatalf("backfill exceeded budget: %v > %v", backfillElapsed, backfillBudget)
	}

	// Quota-cycle recomputation over the backfilled set must finish inside the
	// cycle budget; quota history depends on per-cycle full recomputation.
	start = time.Now()
	if err := env.recomputeQuotaCycles(context.Background()); err != nil {
		t.Fatalf("backfill quota-cycle recompute failed: %v", err)
	}
	backfillCycleElapsed := time.Since(start)
	t.Logf("load measurement: backfill quota-cycle recompute elapsed=%v budget=%v", backfillCycleElapsed, cycleBudget)
	if backfillCycleElapsed > cycleBudget {
		t.Fatalf("backfill quota-cycle recompute exceeded budget: %v > %v", backfillCycleElapsed, cycleBudget)
	}

	// Busy active cycle: paced incremental commits while recompute runs.
	stop := env.startPacedCommits(context.Background(), 50, 100*time.Millisecond)
	defer stop()
	start = time.Now()
	if err := env.recomputeQuotaCycles(context.Background()); err != nil {
		t.Fatalf("busy-cycle quota recompute failed: %v", err)
	}
	busyCycleElapsed := time.Since(start)
	t.Logf("load measurement: busy-cycle quota recompute elapsed=%v budget=%v", busyCycleElapsed, cycleBudget)
	if busyCycleElapsed > cycleBudget {
		t.Fatalf("busy-cycle quota recompute exceeded budget: %v > %v", busyCycleElapsed, cycleBudget)
	}

	start = time.Now()
	if err := env.runOneSyncIteration(context.Background()); err != nil {
		t.Fatalf("sync iteration failed under load: %v", err)
	}
	iterationElapsed := time.Since(start)
	t.Logf("load measurement: sync iteration under load elapsed=%v budget=%v", iterationElapsed, maxIterLatency)
	if iterationElapsed > maxIterLatency {
		t.Fatalf("sync iteration unresponsive under load: %v > %v", iterationElapsed, maxIterLatency)
	}
}

// loadTestCost is a fixed-price CostCalculator; the load test measures sync
// and recomputation throughput, not pricing accuracy.
type loadTestCost struct{}

func (loadTestCost) CostForEvent(event *entities.UsageEvent) (int64, string, string) {
	return 1000, "final", "load-test-revision"
}

type loadTestCommitter struct {
	mu    sync.Mutex
	count int
}

func (c *loadTestCommitter) NotifyUsageEventsCommitted(events []entities.UsageEvent) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.count += len(events)
}

type loadTestEnv struct {
	sourceDB  *sql.DB
	db        *gorm.DB
	scheduler *Scheduler
	committer *loadTestCommitter
	nextID    int64
	mu        sync.Mutex
}

// newLoadTestEnv builds a synthetic two-database world: a source SQLite with
// the pinned column set plus migration ledger evidence, and an in-memory
// coworker database. Every row is synthetic; snapshot data never enters tests.
func newLoadTestEnv(t *testing.T, events int) *loadTestEnv {
	t.Helper()

	sourcePath := filepath.Join(t.TempDir(), "source.db")
	sourceDB, err := sql.Open("sqlite3", sourcePath)
	if err != nil {
		t.Fatalf("open synthetic source: %v", err)
	}
	sourceDB.SetMaxOpenConns(1)
	t.Cleanup(func() { _ = sourceDB.Close() })

	statements := []string{
		`CREATE TABLE usage_events (
			id INTEGER PRIMARY KEY, timestamp TEXT, created_at TEXT, api_group_key TEXT,
			access_provider TEXT, provider TEXT, endpoint TEXT, auth_type TEXT, request_id TEXT,
			session_id TEXT, client_ip TEXT, user_agent TEXT, model TEXT, response_model TEXT,
			service_tier TEXT, effective_service_tier TEXT, auth_index TEXT, failed INTEGER,
			status_code INTEGER, latency_ms INTEGER, input_tokens INTEGER, output_tokens INTEGER,
			reasoning_tokens INTEGER, cached_tokens INTEGER, cache_read_tokens INTEGER,
			cache_creation_tokens INTEGER, total_tokens INTEGER, cost_usd REAL, cost_available INTEGER,
			source TEXT, stream INTEGER, generate INTEGER, reasoning_effort TEXT, executor_type TEXT,
			is_native_key INTEGER
		)`,
		`CREATE TABLE usage_identities (
			id INTEGER PRIMARY KEY, name TEXT, auth_type INTEGER, identity TEXT,
			type TEXT, provider TEXT, lookup_key TEXT
		)`,
		`CREATE TABLE schema_migrations (version TEXT)`,
	}
	for _, statement := range statements {
		if _, err := sourceDB.Exec(statement); err != nil {
			t.Fatalf("create synthetic source schema: %v", err)
		}
	}
	// The schema gate demands the pinned migration lineage depth; the versions
	// themselves are synthetic placeholders, not copied ledger rows.
	for i := 0; i < 77; i++ {
		if _, err := sourceDB.Exec(`INSERT INTO schema_migrations (version) VALUES (?)`, fmt.Sprintf("v%03d", i)); err != nil {
			t.Fatalf("seed migration ledger: %v", err)
		}
	}

	// 配额周期重算按 auth_type=oauth AND auth_index AND provider 过滤事件
	// (quota_history_aggregation.go)；夹具若用 api-key/空 auth_index，重算聚合到
	// 零行，30 秒预算就会空洞通过。所以合成事件必须落在被测周期同一个过滤维度里。
	base := time.Now().Add(-2 * time.Hour)
	seed, err := sourceDB.Begin()
	if err != nil {
		t.Fatalf("begin synthetic seed: %v", err)
	}
	for i := 1; i <= events; i++ {
		ts := base.Add(time.Duration(i) * time.Second).UTC().Format("2006-01-02 15:04:05")
		_, err := seed.Exec(`INSERT INTO usage_events (
			id, timestamp, created_at, api_group_key, provider, endpoint, auth_type,
			request_id, session_id, model, response_model, service_tier, effective_service_tier,
			auth_index, failed, latency_ms, input_tokens, output_tokens, reasoning_tokens,
			cached_tokens, cache_read_tokens, cache_creation_tokens, total_tokens, source
		) VALUES (?, ?, ?, ?, ?, ?, ?, ?, '', ?, ?, '', '', ?, 0, 0, ?, ?, 0, 0, 0, 0, ?, ?)`,
			i, ts, ts, "cmk:loadtest", "openai", "/v1/chat/completions", "oauth",
			fmt.Sprintf("req-%d", i), "gpt-4o", "gpt-4o", "0", 60, 40, 100, "api")
		if err != nil {
			t.Fatalf("seed synthetic event %d: %v", i, err)
		}
	}
	if err := seed.Commit(); err != nil {
		t.Fatalf("commit synthetic seed: %v", err)
	}

	coworkerDB, err := gorm.Open(sqlite.Open(":memory:"), &gorm.Config{})
	if err != nil {
		t.Fatalf("open coworker test db: %v", err)
	}
	pool, err := coworkerDB.DB()
	if err != nil {
		t.Fatalf("coworker test db pool: %v", err)
	}
	pool.SetMaxOpenConns(1)
	t.Cleanup(func() { _ = pool.Close() })
	if err := coworkerDB.AutoMigrate(&entities.UsageEvent{}, &entities.UsageEventArchive{}, &entities.UsageAggregationCheckpoint{}, &CoworkerSyncState{}, &entities.CoworkerUsageIdentity{}, &entities.QuotaCycle{}, &entities.QuotaPercentSegment{}); err != nil {
		t.Fatalf("migrate coworker test db: %v", err)
	}
	// ON CONFLICT upsert needs the unique identity index; migrations create it
	// in production, the test creates it directly.
	if err := coworkerDB.Exec(`CREATE UNIQUE INDEX IF NOT EXISTS uniq_usage_events_source_event_id ON usage_events(source_event_id)`).Error; err != nil {
		t.Fatalf("create source_event_id index: %v", err)
	}

	// One synthetic active cycle gives recomputation real work at reference scale.
	now := time.Now()
	cycle := entities.QuotaCycle{
		Provider: "openai", AuthIndex: "0", QuotaKey: "primary", WindowSeconds: 86400,
		ResetAtSource:   entities.QuotaResetAtSourceAbsolute,
		WindowStartedAt: now.Add(-12 * time.Hour), ResetAt: now.Add(12 * time.Hour),
		FirstObservedAt: now.Add(-12 * time.Hour), LastObservedAt: now,
		Dirty: true,
	}
	if err := coworkerDB.Create(&cycle).Error; err != nil {
		t.Fatalf("seed synthetic quota cycle: %v", err)
	}

	committer := &loadTestCommitter{}
	source := &SourceReader{db: sourceDB}
	validateSourceForTest(t, source)
	scheduler := NewScheduler(source, coworkerDB, loadTestCost{}, committer, SchedulerOptions{
		Interval:    time.Second,
		ReadOverlap: 30 * time.Minute,
		StaleAfter:  15 * time.Minute,
		PageSize:    500,
		WorkDir:     t.TempDir(),
	})
	return &loadTestEnv{sourceDB: sourceDB, db: coworkerDB, scheduler: scheduler, committer: committer, nextID: 1 << 40}
}

func (env *loadTestEnv) runBackfill(ctx context.Context) error {
	return env.scheduler.initialBackfill(ctx)
}

// recomputeQuotaCycles drives the incumbent per-cycle full recomputation entry
// point over every stored cycle, exactly what quota history relies on after
// NotifyUsageEventsCommitted wakes aggregation.
func (env *loadTestEnv) recomputeQuotaCycles(ctx context.Context) error {
	var cycles []entities.QuotaCycle
	if err := env.db.WithContext(ctx).Find(&cycles).Error; err != nil {
		return fmt.Errorf("load quota cycles: %w", err)
	}
	_, err := repository.RecomputeAndPersistQuotaCycles(ctx, env.db, cycles, time.Now(), 0, false)
	return err
}

// startPacedCommits writes paced incremental batches through the real upsert
// path, emulating a busy active cycle competing with quota recomputation.
func (env *loadTestEnv) startPacedCommits(ctx context.Context, batchSize int, interval time.Duration) func() {
	done := make(chan struct{})
	go func() {
		for {
			select {
			case <-done:
				return
			default:
			}
			env.mu.Lock()
			first := env.nextID
			env.nextID += int64(batchSize)
			env.mu.Unlock()
			batch := make([]SourceEvent, 0, batchSize)
			for i := 0; i < batchSize; i++ {
				id := first + int64(i)
				batch = append(batch, SourceEvent{
					ID: id, Timestamp: time.Now(), APIGroupKey: "cmk:loadtest",
					Provider: "openai", Model: "gpt-4o", Endpoint: "/v1/chat/completions",
					AuthType: "oauth", AuthIndex: "0",
					RequestID:   fmt.Sprintf("req-paced-%d", id),
					InputTokens: 60, OutputTokens: 40, TotalTokens: 100, Source: "api",
				})
			}
			var inserted []entities.UsageEvent
			err := env.db.WithContext(ctx).Transaction(func(tx *gorm.DB) error {
				rows, err := UpsertEventsTx(tx, loadTestCost{}, "usage_events", batch)
				if err != nil {
					return err
				}
				inserted = rows
				return nil
			})
			if err == nil {
				if env.committer != nil && len(inserted) > 0 {
					env.committer.NotifyUsageEventsCommitted(inserted)
				}
				time.Sleep(interval)
			}
		}
	}()
	return func() { close(done) }
}

func (env *loadTestEnv) runOneSyncIteration(ctx context.Context) error {
	return env.scheduler.syncOnce(ctx)
}

// Edge: a crash or cancellation after a paced backfill page commits but before
// the lane cursor exists must replay committed ids through the upsert path.
// Replaying is safe; skipping is not, because rows below a half-advanced cursor
// would otherwise be stranded outside the overlap window.
func TestInterruptedBackfillResumesWithoutDuplicates(t *testing.T) {
	sourcePath, sourceDB := createSourceDB(t, false)
	now := time.Now()
	for id := int64(1); id <= 12; id++ {
		insertSourceEvent(t, sourceDB, "usage_events", id, now, "claude-3-5-sonnet", fmt.Sprintf("req-interrupted-%d", id))
	}

	db := openTestCoworkerDB(t)
	ctx, cancel := context.WithCancel(context.Background())
	committer := &cancelAfterFirstBackfillCommit{cancel: cancel}
	scheduler := newTestScheduler(t, sourcePath, db, &fakeCost{cost: 100, status: "final", revision: "rev-1"}, committer, 5)

	if err := scheduler.initialBackfill(ctx); err == nil {
		t.Fatal("interrupted backfill unexpectedly completed")
	}
	if _, found, err := scheduler.state.Cursor("usage_events"); err != nil || found {
		t.Fatalf("interrupted backfill cursor found=%v err=%v, want absent completion marker", found, err)
	}
	if got := countCoworkerEvents(t, db); got != 5 {
		t.Fatalf("interrupted backfill committed %d rows, want first paced page of 5", got)
	}

	if err := scheduler.initialBackfill(context.Background()); err != nil {
		t.Fatalf("resume interrupted backfill: %v", err)
	}
	if got := countCoworkerEvents(t, db); got != 12 {
		t.Fatalf("resumed backfill rows = %d, want 12 without duplicates", got)
	}
	var distinct int64
	if err := db.Raw(`SELECT COUNT(DISTINCT source_event_id) FROM usage_events`).Scan(&distinct).Error; err != nil {
		t.Fatalf("count distinct source ids: %v", err)
	}
	if distinct != 12 {
		t.Fatalf("resumed backfill distinct source ids = %d, want 12", distinct)
	}
}

type cancelAfterFirstBackfillCommit struct {
	cancel context.CancelFunc
	calls  int
}

func (c *cancelAfterFirstBackfillCommit) NotifyUsageEventsCommitted(events []entities.UsageEvent) {
	c.calls++
	if c.calls == 1 {
		c.cancel()
	}
}
