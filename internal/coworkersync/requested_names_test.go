package coworkersync

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"cpa-usage-keeper/internal/config"
	"cpa-usage-keeper/internal/coworkerpricing"
	"cpa-usage-keeper/internal/coworkerupstream"
	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/overview"
	"cpa-usage-keeper/internal/repository"
	"gorm.io/gorm"
)

func TestReadDistinctRequestedPairsUsesAliasAcrossBothTables(t *testing.T) {
	sourcePath, sourceDB := createSourceDB(t, true)
	now := time.Now()
	insertSourceEvent(t, sourceDB, "usage_events_archive", 1, now, "upstream-archived", "req-1")
	insertSourceEvent(t, sourceDB, "usage_events", 2, now, "upstream-a", "req-2")
	insertSourceEvent(t, sourceDB, "usage_events", 3, now, "upstream-b", "req-3")
	insertSourceEvent(t, sourceDB, "usage_events", 4, now, "plain", "req-4")
	for _, statement := range []string{
		`UPDATE usage_events_archive SET model_alias = 'low' WHERE id = 1`,
		`UPDATE usage_events SET model_alias = ' xhigh ' WHERE id IN (2, 3)`,
		`UPDATE usage_events SET model_alias = '  ' WHERE id = 4`,
	} {
		if _, err := sourceDB.Exec(statement); err != nil {
			t.Fatalf("set alias: %v", err)
		}
	}
	reader, err := OpenSourceReadOnly(sourcePath)
	if err != nil {
		t.Fatalf("open source: %v", err)
	}
	defer reader.Close()
	validateSourceForTest(t, reader)
	names, err := reader.ReadDistinctRequestedPairs(context.Background(), 0)
	if err != nil {
		t.Fatalf("read names: %v", err)
	}
	want := []coworkerupstream.EffectiveBackendPair{{Model: "plain", BackendModel: "plain"}, {Model: "xhigh", BackendModel: "upstream-b"},
		{Model: "xhigh", BackendModel: "upstream-a"}, {Model: "low", BackendModel: "upstream-archived"}}
	if !slices.Equal(names, want) {
		t.Fatalf("names = %v, want %v", names, want)
	}
}

// model_alias is optional in the source contract.
func TestReadDistinctRequestedPairsWithoutAliasColumn(t *testing.T) {
	sourcePath, sourceDB := createSourceDB(t, false)
	insertSourceEvent(t, sourceDB, "usage_events", 1, time.Now(), "upstream-a", "req-1")
	if _, err := sourceDB.Exec(`ALTER TABLE usage_events DROP COLUMN model_alias`); err != nil {
		t.Fatalf("drop alias: %v", err)
	}
	reader, err := OpenSourceReadOnly(sourcePath)
	if err != nil {
		t.Fatalf("open source: %v", err)
	}
	defer reader.Close()
	validateSourceForTest(t, reader)
	names, err := reader.ReadDistinctRequestedPairs(context.Background(), 0)
	if err != nil || !slices.Equal(names, []coworkerupstream.EffectiveBackendPair{{Model: "upstream-a", BackendModel: "upstream-a"}}) {
		t.Fatalf("names = %v err = %v, want upstream-a", names, err)
	}
}

type idleGate struct{}

func (idleGate) Pause(context.Context) (func(), error)          { return func() {}, nil }
func (idleGate) CatchUpOverviewTo(context.Context, int64) error { return nil }

// upgradeFixture is a coworker database that already finished its backfill and holds a snapshot
// without the requested name of the next main event, as one written by the previous version does.
type upgradeFixture struct {
	db        *gorm.DB
	scheduler *Scheduler
	runner    *coworkerpricing.SyncRunner
	warmups   atomic.Int64
	down      atomic.Bool
}

func newUpgradeFixture(t *testing.T) *upgradeFixture {
	t.Helper()
	sourcePath, sourceDB := createSourceDB(t, false)
	insertSourceEvent(t, sourceDB, "usage_events", 1, time.Now(), "claude-up", "req-1")
	cfg := config.Config{SQLitePath: filepath.Join(t.TempDir(), "coworker.db")}
	db, err := repository.OpenDatabase(cfg)
	if err != nil {
		t.Fatalf("open coworker db: %v", err)
	}
	// The engine reads inside the commit transaction. The app routes that read to its reader pool,
	// which this handle stands in for.
	reader, err := repository.OpenReadDatabase(cfg)
	if err != nil {
		t.Fatalf("open reader: %v", err)
	}
	t.Cleanup(func() {
		for _, handle := range []*gorm.DB{reader, db} {
			if sqlDB, err := handle.DB(); err == nil {
				_ = sqlDB.Close()
			}
		}
	})
	f := &upgradeFixture{db: db}
	if err := newTestScheduler(t, sourcePath, f.db, &fakeCost{cost: 1, revision: "old"}, nil, 100).RunRound(context.Background()); err != nil {
		t.Fatalf("previous version round: %v", err)
	}
	store := coworkerpricing.NewSnapshotStore(f.db)
	old := []byte(`[{"provider":"anthropic","model":"claude-up","status":"priced","allowed":true,"price":{"input":1,"output":1,"reasoning":0,"cached":0,"cache_read":0,"cache_creation":0}}]`)
	if err := store.Replace("sha256:old", old, time.Now()); err != nil {
		t.Fatalf("seed old snapshot: %v", err)
	}
	insertSourceEvent(t, sourceDB, "usage_events", 2, time.Now(), "claude-up", "req-2")
	if _, err := sourceDB.Exec(`UPDATE usage_events SET model_alias = 'xhigh' WHERE id = 2`); err != nil {
		t.Fatalf("set alias: %v", err)
	}
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if f.down.Load() {
			w.WriteHeader(http.StatusBadGateway)
			return
		}
		var body struct {
			Items   []coworkerupstream.EffectivePair        `json:"items"`
			Resolve []coworkerupstream.EffectiveBackendPair `json:"resolve"`
		}
		_ = json.NewDecoder(r.Body).Decode(&body)
		parts := make([]string, 0, len(body.Items))
		for _, pair := range body.Items {
			name, _ := json.Marshal(pair.Model)
			parts = append(parts, `{"provider":"`+pair.Provider+`","model":`+string(name)+`,"status":"priced","allowed":true,"rule_id":"r","price":{"input":1000000,"output":0,"reasoning":0,"cached":0,"cache_read":0,"cache_creation":0}}`)
		}
		resolved := make([]string, 0, len(body.Resolve))
		for _, pair := range body.Resolve {
			encoded, _ := json.Marshal(pair)
			resolved = append(resolved, strings.TrimSuffix(string(encoded), "}")+`,"segments":[{"status":"priced","basis":"requested","rule_id":"r","priced_model":"m","price":{"input":1000000,"output":0,"reasoning":0,"cached":0,"cache_read":0,"cache_creation":0}}]}`)
		}
		_, _ = io.WriteString(w, `{"revision":"sha256:new","items":[`+strings.Join(parts, ",")+`],"resolved":[`+strings.Join(resolved, ",")+`]}`)
	}))
	t.Cleanup(server.Close)
	f.runner = coworkerpricing.NewSyncRunner(coworkerupstream.NewClient(server.URL, "test-admin-key", 5*time.Second, false), store, time.Minute)
	settler := coworkerpricing.NewSettler(coworkerpricing.SettlerOptions{Store: store, DB: f.db, Gate: idleGate{}, StaleAfter: 3 * time.Minute})
	f.runner.SetSettlement(settler.Run)
	f.scheduler = NewSchedulerWithOpener(func(context.Context) (*SourceReader, error) { return OpenSourceReadOnly(sourcePath) },
		f.db, coworkerpricing.NewCostEngine(coworkerpricing.NewSnapshotStore(reader), 3*time.Minute), nil, SchedulerOptions{
			Interval: time.Minute, ReadOverlap: 30 * time.Minute, StaleAfter: 15 * time.Minute, PageSize: 100,
			WorkDir: t.TempDir(), MainSQLitePath: sourcePath,
			WarmupPricing: func(ctx context.Context) error {
				f.warmups.Add(1)
				return f.runner.RefreshNow(ctx)
			},
			PricingCovers: f.runner.SnapshotCoversLocalNames,
		})
	t.Cleanup(func() { _ = f.scheduler.Close() })
	f.runner.SetMainPairs(f.scheduler.DistinctRequestedPairs)
	return f
}

func TestUpgradeWarmupPricesTheFirstRound(t *testing.T) {
	f := newUpgradeFixture(t)
	if err := f.scheduler.RunRound(context.Background()); err != nil {
		t.Fatalf("round: %v", err)
	}
	row := loadCoworkerEvent(t, f.db, 2)
	if f.warmups.Load() != 1 || row.CostStatus == nil || *row.CostStatus != "final" || row.PricingRevision == nil || *row.PricingRevision != "billed-v1:sha256:new" {
		t.Fatalf("warmups = %d status = %v revision = %v, want one warmup and a final row", f.warmups.Load(), row.CostStatus, row.PricingRevision)
	}
	if !f.runner.SnapshotCoversLocalNames(context.Background()) {
		t.Fatalf("the refreshed snapshot must cover the local and main names")
	}
}

func TestUpgradeWithPricingDownLeavesPendingThenFinal(t *testing.T) {
	f := newUpgradeFixture(t)
	f.down.Store(true)
	if err := f.scheduler.RunRound(context.Background()); err != nil {
		t.Fatalf("round: %v", err)
	}
	if row := loadCoworkerEvent(t, f.db, 2); row.CostStatus == nil || *row.CostStatus != "pending" {
		t.Fatalf("status = %v, want pending while pricing is down", row.CostStatus)
	}
	f.down.Store(false)
	// The stub rows carry no overview bucket, so settlement runs against the rows' own buckets.
	seedOverviewBuckets(t, f.db)
	if err := f.runner.RefreshNow(context.Background()); err != nil {
		t.Fatalf("refresh: %v", err)
	}
	if row := loadCoworkerEvent(t, f.db, 2); row.CostStatus == nil || *row.CostStatus != "final" {
		t.Fatalf("status = %v, want final after recovery", row.CostStatus)
	}
}

func TestCoveringSnapshotSkipsTheWarmup(t *testing.T) {
	f := newUpgradeFixture(t)
	if err := f.runner.RefreshNow(context.Background()); err != nil {
		t.Fatalf("refresh: %v", err)
	}
	// Main is not open yet in that refresh, so cover its names before the round.
	if _, err := f.scheduler.ensureSource(context.Background()); err != nil {
		t.Fatalf("open source: %v", err)
	}
	if err := f.runner.RefreshNow(context.Background()); err != nil {
		t.Fatalf("refresh: %v", err)
	}
	if err := f.scheduler.RunRound(context.Background()); err != nil {
		t.Fatalf("round: %v", err)
	}
	if f.warmups.Load() != 0 {
		t.Fatalf("warmups = %d, want none for a covering snapshot", f.warmups.Load())
	}
}

func seedOverviewBuckets(t *testing.T, db *gorm.DB) {
	t.Helper()
	var events []entities.UsageEvent
	if err := db.Order("id ASC").Find(&events).Error; err != nil {
		t.Fatalf("load events: %v", err)
	}
	hourly, daily, maxID, err := overview.BuildRows(events)
	if err != nil {
		t.Fatalf("build overview rows: %v", err)
	}
	if err := repository.ApplyUsageOverviewAggregationPage(context.Background(), db, 0, maxID, hourly, daily, time.Now()); err != nil {
		t.Fatalf("apply overview: %v", err)
	}
}
