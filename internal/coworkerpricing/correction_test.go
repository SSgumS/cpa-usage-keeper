package coworkerpricing

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"testing"
	"time"

	"cpa-usage-keeper/internal/coworkerupstream"
	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/overview"
	"cpa-usage-keeper/internal/repository"
	"gorm.io/gorm"
)

var correctionNow = time.Date(2026, 12, 16, 12, 0, 0, 0, time.UTC)

// Rates make a corrected row differ from every seeded amount: input 4 USD per million tokens.
const correctionItems = `[
	{"model":"priced","backend_model":"priced","segments":[{"status":"priced","basis":"requested","priced_model":"priced","price":{"input":4000000,"output":0,"reasoning":0,"cached":0,"cache_read":0,"cache_creation":0}}]},
	{"model":"free","backend_model":"free","segments":[{"status":"unpriced","basis":"none"}]},
	{"model":"off","backend_model":"off","segments":[{"status":"priced","basis":"requested","priced_model":"off","price":{"input":0,"output":0,"reasoning":0,"cached":0,"cache_read":0,"cache_creation":0,"billing_mode":"per_image","per_image":40000}}]}]`

type correctionRow struct {
	model    string
	backend  string // set: model is stored as the alias of a request served by backend
	status   string // empty stores NULL
	usd      float64
	revision string // empty stores NULL
	archived bool

	wantUSD      float64
	wantStatus   string
	wantRevision string
}

const (
	stamped = "billed-v1:sha256:now"
	kept    = "billed-v1-kept:sha256:now"
)

func correctionMatrix() []correctionRow {
	return []correctionRow{
		{model: "priced", status: "final", usd: 9, revision: "sha256:old", wantUSD: 4, wantStatus: "final", wantRevision: stamped},
		{model: "priced", status: "unknown", wantUSD: 4, wantStatus: "final", wantRevision: stamped},
		{model: "priced", usd: 9, wantUSD: 4, wantStatus: "final", wantRevision: stamped},
		{model: "priced", status: "final", usd: 9, archived: true, wantUSD: 4, wantStatus: "final", wantRevision: stamped},
		{model: "priced", status: "final", usd: 4, wantUSD: 4, wantStatus: "final", wantRevision: stamped},
		{model: "off", status: "final", usd: 7, wantUSD: 7, wantStatus: "final", wantRevision: kept},
		{model: "off", status: "unknown", wantStatus: "unknown", wantRevision: stamped},
		{model: "off", usd: 7, wantUSD: 7, wantStatus: "final", wantRevision: kept},
		{model: "free", status: "final", usd: 3, wantStatus: "final", wantRevision: stamped},
		{model: "", status: "final", usd: 2, wantUSD: 2, wantStatus: "final", wantRevision: kept},
		{model: "not-asked", status: "final", usd: 5, wantUSD: 5, wantStatus: "final"},
		{model: "priced", status: "provisional", usd: 6, wantUSD: 6, wantStatus: "provisional"},
		{model: "priced", status: "pending", wantStatus: "pending"},
		{model: "priced", status: "final", usd: 8, revision: "billed-v1:sha256:older", wantUSD: 8, wantStatus: "final", wantRevision: "billed-v1:sha256:older"},
	}
}

type correctionFixture struct {
	db    *gorm.DB
	store *SnapshotStore
	gate  *fakeSettlementGate
	ids   []int64
	rows  []correctionRow
}

func seedCorrectionRow(t *testing.T, db *gorm.DB, key string, row correctionRow, at time.Time) int64 {
	t.Helper()
	usd, available := row.usd, row.status == "final" || row.status == "provisional" || (row.status == "" && row.usd != 0)
	event := entities.UsageEvent{EventKey: key, APIGroupKey: "key-a", Provider: "claude", Model: row.model, AuthType: "oauth", AuthIndex: "idx",
		Timestamp: at, InputTokens: 1_000_000, TotalTokens: 1_000_000, CostUSD: &usd, CostAvailable: &available}
	if row.backend != "" {
		event.Model, event.ModelAlias = row.backend, &row.model
	}
	if row.status != "" {
		event.CostStatus = &row.status
	}
	if row.revision != "" {
		event.PricingRevision = &row.revision
	}
	if available {
		micro := int64(math.Round(usd * 1_000_000))
		event.CostMicroUSD = &micro
	}
	if err := db.Create(&event).Error; err != nil {
		t.Fatalf("seed event: %v", err)
	}
	return event.ID
}

// newCorrectionFixture stores the rows with their overview buckets, one quota cycle over all of
// them and a fresh snapshot.
func newCorrectionFixture(t *testing.T, rows []correctionRow) *correctionFixture {
	t.Helper()
	f := &correctionFixture{db: openSettlementDB(t), gate: &fakeSettlementGate{}, rows: rows}
	f.store = NewSnapshotStore(f.db)
	if err := f.store.Replace("sha256:now", []byte(correctionItems), correctionNow); err != nil {
		t.Fatalf("seed snapshot: %v", err)
	}
	for i, row := range rows {
		f.ids = append(f.ids, seedCorrectionRow(t, f.db, fmt.Sprintf("row-%d", i), row, correctionNow.Add(-time.Duration(len(rows)-i)*time.Minute)))
	}
	var events []entities.UsageEvent
	if err := f.db.Order("id ASC").Find(&events).Error; err != nil {
		t.Fatalf("load events: %v", err)
	}
	seedOverviewForEvents(t, f.db, events, correctionNow)
	cycle := entities.QuotaCycle{Provider: "claude", AuthIndex: "idx", QuotaKey: "weekly", WindowSeconds: 604800, ResetAtSource: "absolute",
		WindowStartedAt: correctionNow.Add(-24 * time.Hour), ResetAt: correctionNow.Add(6 * 24 * time.Hour),
		FirstObservedAt: correctionNow.Add(-24 * time.Hour), LastObservedAt: correctionNow}
	if err := f.db.Create(&cycle).Error; err != nil {
		t.Fatalf("seed quota cycle: %v", err)
	}
	if _, err := repository.RecomputeAndPersistQuotaCycles(context.Background(), f.db, []entities.QuotaCycle{cycle}, correctionNow, 0, false); err != nil {
		t.Fatalf("compute quota cycle: %v", err)
	}
	for i, row := range rows {
		if row.archived {
			archiveSettlementEvents(t, f.db, "id = ?", f.ids[i])
		}
	}
	return f
}

func (f *correctionFixture) corrector(adjust ...func(*CorrectorOptions)) *Corrector {
	options := CorrectorOptions{Store: f.store, DB: f.db, Gate: f.gate, StaleAfter: 180 * time.Second, Now: func() time.Time { return correctionNow }}
	for _, change := range adjust {
		change(&options)
	}
	return NewCorrector(options)
}

func (f *correctionFixture) row(t *testing.T, id int64) entities.UsageEvent {
	t.Helper()
	for _, table := range repository.CoworkerEventTables {
		var events []entities.UsageEvent
		if err := f.db.Table(table).Where("id = ?", id).Find(&events).Error; err != nil {
			t.Fatalf("load row: %v", err)
		}
		if len(events) == 1 {
			return events[0]
		}
	}
	t.Fatalf("row %d is missing", id)
	return entities.UsageEvent{}
}

func (f *correctionFixture) assertRows(t *testing.T) {
	t.Helper()
	for i, want := range f.rows {
		got := f.row(t, f.ids[i])
		status, revision := "", ""
		if got.CostStatus != nil {
			status = *got.CostStatus
		}
		if got.PricingRevision != nil {
			revision = *got.PricingRevision
		}
		if *got.CostUSD != want.wantUSD || status != want.wantStatus || revision != want.wantRevision {
			t.Errorf("row %d (%q %q) = %v %q %q, want %v %q %q", i, want.model, want.status, *got.CostUSD, status, revision, want.wantUSD, want.wantStatus, want.wantRevision)
		}
	}
}

// assertSums checks that both bucket grains and the quota cycle equal the sum of the events.
func (f *correctionFixture) assertSums(t *testing.T) {
	t.Helper()
	var total, current float64
	var unavailable int64
	for _, table := range repository.CoworkerEventTables {
		var events []entities.UsageEvent
		if err := f.db.Table(table).Find(&events).Error; err != nil {
			t.Fatalf("load events: %v", err)
		}
		for _, event := range events {
			total += *event.CostUSD
			if table == currentEventTable {
				current += *event.CostUSD
			}
			if !*event.CostAvailable {
				unavailable++
			}
		}
	}
	hourly, daily, hourlyUnavailable, dailyUnavailable := readBucketCosts(t, f.db)
	if math.Abs(hourly-total) > 1e-9 || math.Abs(daily-total) > 1e-9 || hourlyUnavailable != unavailable || dailyUnavailable != unavailable {
		t.Errorf("buckets = %v/%v unavailable %d/%d, events sum to %v and %d", hourly, daily, hourlyUnavailable, dailyUnavailable, total, unavailable)
	}
	var cycle entities.QuotaCycle
	if err := f.db.First(&cycle).Error; err != nil {
		t.Fatalf("load cycle: %v", err)
	}
	if cycle.CostStale || math.Abs(cycle.CostUSD-current) > 1e-9 {
		t.Errorf("cycle cost = %v stale=%v, current events sum to %v", cycle.CostUSD, cycle.CostStale, current)
	}
}

// countEventUpdates counts row updates of both event tables from this call on.
func countEventUpdates(t *testing.T, db *gorm.DB) *int {
	t.Helper()
	count := new(int)
	name := "test:count_updates_" + t.Name()
	if err := db.Callback().Update().After("gorm:update").Register(name, func(tx *gorm.DB) {
		if tx.Statement.Table == "usage_events" || tx.Statement.Table == "usage_events_archive" {
			*count++
		}
	}); err != nil {
		t.Fatalf("register callback: %v", err)
	}
	return count
}

func TestCorrectionMatrixBucketsAndSecondRun(t *testing.T) {
	f := newCorrectionFixture(t, correctionMatrix())
	if err := f.corrector().Run(context.Background()); err != nil {
		t.Fatalf("correct: %v", err)
	}
	f.assertRows(t)
	f.assertSums(t)
	f.assertResumed(t)
	updates := countEventUpdates(t, f.db)
	if err := f.corrector().Run(context.Background()); err != nil {
		t.Fatalf("second run: %v", err)
	}
	if *updates != 0 {
		t.Fatalf("second run wrote %d rows", *updates)
	}
}

func TestCorrectionExcludesRowsWithoutStoredCost(t *testing.T) {
	f := newCorrectionFixture(t, []correctionRow{{model: "priced", status: "final", usd: 9}})
	if err := f.db.Exec("UPDATE usage_events SET cost_usd = NULL").Error; err != nil {
		t.Fatalf("clear cost: %v", err)
	}
	updates := countEventUpdates(t, f.db)
	corrector := f.corrector()
	if err := corrector.Run(context.Background()); err != nil {
		t.Fatalf("correct: %v", err)
	}
	if *updates != 0 || !corrector.done {
		t.Fatalf("updates = %d done = %v, want the row left alone", *updates, corrector.done)
	}
}

func manyRows(count int) []correctionRow {
	rows := make([]correctionRow, count)
	for i := range rows {
		rows[i] = correctionRow{model: "priced", status: "final", usd: 9, archived: i%4 == 0, wantUSD: 4, wantStatus: "final", wantRevision: stamped}
	}
	return rows
}

func smallSlices(c *Corrector) *Corrector {
	c.pageSize, c.pagesPerSlice = 2, 1
	return c
}

// Stopping the process after any slice and starting again gives the same totals.
func TestCorrectionResumesAfterEveryPage(t *testing.T) {
	for stopAfter := 1; stopAfter <= 5; stopAfter++ {
		f := newCorrectionFixture(t, manyRows(9))
		ctx, cancel := context.WithCancel(context.Background())
		slices := 0
		interrupted := smallSlices(f.corrector(func(o *CorrectorOptions) {
			o.AfterSlice = func() {
				if slices++; slices == stopAfter {
					cancel()
				}
			}
		}))
		if err := interrupted.Run(ctx); stopAfter < 5 && !errors.Is(err, context.Canceled) {
			t.Fatalf("stop after %d: err = %v, want canceled", stopAfter, err)
		}
		cancel()
		if err := smallSlices(f.corrector()).Run(context.Background()); err != nil {
			t.Fatalf("stop after %d: rerun: %v", stopAfter, err)
		}
		f.assertRows(t)
		f.assertSums(t)
	}
}

func TestCorrectionFinishesQuotaCyclesAfterAFailedRecompute(t *testing.T) {
	f := newCorrectionFixture(t, manyRows(3))
	failing := true
	if err := f.db.Callback().Query().Before("gorm:query").Register("test:fail_recompute", func(tx *gorm.DB) {
		if failing && tx.Statement.Table == "quota_percent_segments" {
			_ = tx.AddError(errors.New("stopped before the quota recompute"))
		}
	}); err != nil {
		t.Fatalf("register callback: %v", err)
	}
	if err := f.corrector().Run(context.Background()); err == nil {
		t.Fatalf("want the recompute failure")
	}
	failing = false
	if err := f.corrector().Run(context.Background()); err != nil {
		t.Fatalf("rerun: %v", err)
	}
	f.assertRows(t)
	f.assertSums(t)
}

func TestCorrectionSurvivesArchiveMoveAndRollupRepairBetweenPages(t *testing.T) {
	f := newCorrectionFixture(t, manyRows(9))
	slices := 0
	corrector := smallSlices(f.corrector(func(o *CorrectorOptions) {
		o.AfterSlice = func() {
			if slices++; slices != 1 {
				return
			}
			// One corrected row and one uncorrected row move, then their hour is rebuilt from events.
			moved := []int64{f.ids[7], f.ids[2]}
			archiveSettlementEvents(t, f.db, "id IN ?", moved)
			set := repository.NewRollupRepairSet()
			for _, id := range moved {
				if err := set.AddTimestamp(f.row(t, id).Timestamp); err != nil {
					t.Fatalf("add repair: %v", err)
				}
			}
			if err := f.db.Transaction(func(tx *gorm.DB) error {
				return repository.RepairCoworkerRollupBuckets(context.Background(), tx, set, correctionNow)
			}); err != nil {
				t.Fatalf("repair rollups: %v", err)
			}
		}
	}))
	if err := corrector.Run(context.Background()); err != nil {
		t.Fatalf("correct: %v", err)
	}
	f.assertRows(t)
	// The cycle reads current rows only, so rows archived mid-pass are outside its sum.
	f.assertSums(t)
}

type heldGate struct{ fakeSettlementGate }

func (*heldGate) Pause(context.Context) (func(), error) {
	return nil, errors.New("usage aggregation already paused")
}

func TestCorrectionWaitsWhenAggregationIsAlreadyPaused(t *testing.T) {
	f := newCorrectionFixture(t, manyRows(3))
	updates := countEventUpdates(t, f.db)
	corrector := f.corrector(func(o *CorrectorOptions) { o.Gate = &heldGate{} })
	if err := corrector.Run(context.Background()); err != nil || *updates != 0 || corrector.done {
		t.Fatalf("err = %v updates = %d done = %v, want nothing yet", err, *updates, corrector.done)
	}
}

func TestCorrectionStopsOnAStaleSnapshot(t *testing.T) {
	f := newCorrectionFixture(t, manyRows(6))
	now := correctionNow
	corrector := smallSlices(f.corrector(func(o *CorrectorOptions) {
		o.Now = func() time.Time { return now }
		o.AfterSlice = func() { now = correctionNow.Add(181 * time.Second) }
	}))
	updates := countEventUpdates(t, f.db)
	if err := corrector.Run(context.Background()); err != nil || *updates != 2 {
		t.Fatalf("err = %v updates = %d, want one page", err, *updates)
	}
	f.assertResumed(t)
}

func TestCorrectionTimeLimitResumesOnTheNextRun(t *testing.T) {
	f := newCorrectionFixture(t, manyRows(6))
	clock := correctionNow
	corrector := smallSlices(f.corrector(func(o *CorrectorOptions) {
		// Every clock read passes 25 seconds; the limit is 60.
		o.Now = func() time.Time { clock = clock.Add(25 * time.Second); return clock }
		o.StaleAfter = 24 * time.Hour
	}))
	updates := countEventUpdates(t, f.db)
	if err := corrector.Run(context.Background()); err != nil || *updates == 0 || *updates >= 6 {
		t.Fatalf("err = %v updates = %d, want a partial pass", err, *updates)
	}
	for range 6 {
		if err := corrector.Run(context.Background()); err != nil {
			t.Fatalf("next run: %v", err)
		}
	}
	f.assertRows(t)
	f.assertSums(t)
}

// Rows inserted without a stamp after a finished pass, as beta11 does after a rollback, are the
// only ones the next start changes.
func TestCorrectionPicksUpRowsWrittenAfterARollback(t *testing.T) {
	f := newCorrectionFixture(t, manyRows(3))
	if err := f.corrector().Run(context.Background()); err != nil {
		t.Fatalf("first pass: %v", err)
	}
	id := seedCorrectionRow(t, f.db, "rollback", correctionRow{model: "priced", status: "final", usd: 9}, correctionNow.Add(-time.Second))
	var events []entities.UsageEvent
	if err := f.db.Where("id = ?", id).Find(&events).Error; err != nil {
		t.Fatalf("load: %v", err)
	}
	hourly, daily, maxID, err := overview.BuildRows(events)
	if err != nil {
		t.Fatalf("build overview rows: %v", err)
	}
	if err := repository.ApplyUsageOverviewAggregationPage(context.Background(), f.db, f.ids[len(f.ids)-1], maxID, hourly, daily, correctionNow); err != nil {
		t.Fatalf("apply overview: %v", err)
	}
	updates := countEventUpdates(t, f.db)
	if err := f.corrector().Run(context.Background()); err != nil || *updates != 1 {
		t.Fatalf("err = %v updates = %d, want only the new row", err, *updates)
	}
	if got := f.row(t, id); *got.CostUSD != 4 {
		t.Fatalf("new row = %v, want 4", *got.CostUSD)
	}
}

func TestCorrectionContinuesPastAMissingBucket(t *testing.T) {
	rows := manyRows(6)
	for i := range rows {
		rows[i].archived = false
	}
	f := newCorrectionFixture(t, rows)
	// Move the newest row to an hour that has no bucket, so its page rolls back.
	if err := f.db.Model(&entities.UsageEvent{}).Where("id = ?", f.ids[5]).Update("timestamp", correctionNow.Add(-72*time.Hour)).Error; err != nil {
		t.Fatalf("move row: %v", err)
	}
	corrector := smallSlices(f.corrector())
	if err := corrector.Run(context.Background()); err != nil {
		t.Fatalf("correct: %v", err)
	}
	for i, id := range f.ids {
		want := 4.0
		if i >= 4 {
			want = 9
		}
		if got := f.row(t, id); *got.CostUSD != want {
			t.Errorf("row %d = %v, want %v", i, *got.CostUSD, want)
		}
	}
	if corrector.done {
		t.Fatalf("a failed page must be retried")
	}
}

// A row that changed between the read and the write is left for the next refresh.
func TestCorrectionSkipsARowChangedSinceItWasRead(t *testing.T) {
	f := newCorrectionFixture(t, []correctionRow{{model: "priced", status: "final", usd: 9}})
	var read entities.UsageEvent
	if err := f.db.First(&read, f.ids[0]).Error; err != nil {
		t.Fatalf("load: %v", err)
	}
	var items []coworkerupstream.EffectiveItem
	if err := json.Unmarshal([]byte(correctionItems), &items); err != nil {
		t.Fatalf("decode items: %v", err)
	}
	write, _, ok := correctionFor(&read, items, "sha256:now")
	if !ok {
		t.Fatalf("row must be writable")
	}
	if err := f.db.Exec("UPDATE usage_events SET cost_usd = 1").Error; err != nil {
		t.Fatalf("change row: %v", err)
	}
	written, err := repository.ApplyCoworkerCostCorrectionBatch(context.Background(), f.db, []repository.CoworkerCostCorrection{write})
	if err != nil || len(written) != 0 {
		t.Fatalf("written = %v err = %v, want the row skipped", written, err)
	}
}

// assertResumed checks that every aggregation pause was released.
func (f *correctionFixture) assertResumed(t *testing.T) {
	t.Helper()
	if f.gate.paused == 0 || f.gate.resumed != f.gate.paused {
		t.Errorf("gate paused %d and resumed %d times", f.gate.paused, f.gate.resumed)
	}
}

func TestCorrectionResumesAggregationAfterAnError(t *testing.T) {
	f := newCorrectionFixture(t, manyRows(3))
	f.gate.catchErr = errors.New("catch-up failed")
	if err := f.corrector().Run(context.Background()); err == nil {
		t.Fatalf("want the catch-up failure")
	}
	f.assertResumed(t)
}

// aggregatingGate adds the rows above the overview cursor to the buckets, as the runner does.
type aggregatingGate struct {
	fakeSettlementGate
	t      *testing.T
	db     *gorm.DB
	cursor int64
}

func (g *aggregatingGate) CatchUpOverviewTo(_ context.Context, target int64) error {
	var events []entities.UsageEvent
	if err := g.db.Where("id > ? AND id <= ?", g.cursor, target).Order("id").Find(&events).Error; err != nil || len(events) == 0 {
		return err
	}
	hourly, daily, maxID, err := overview.BuildRows(events)
	if err != nil {
		return err
	}
	if err := repository.ApplyUsageOverviewAggregationPage(context.Background(), g.db, g.cursor, maxID, hourly, daily, correctionNow); err != nil {
		return err
	}
	g.cursor = maxID
	return nil
}

// A row that aggregation has not reached must be in the buckets before its cost delta is applied,
// or its cost ends up counted wrongly.
func TestCorrectionCatchesUpBeforeApplyingDeltas(t *testing.T) {
	f := newCorrectionFixture(t, manyRows(3))
	gate := &aggregatingGate{t: t, db: f.db, cursor: f.ids[len(f.ids)-1]}
	seedCorrectionRow(t, f.db, "above-cursor", correctionRow{model: "priced", status: "final", usd: 9}, correctionNow.Add(-time.Second))
	if err := f.corrector(func(o *CorrectorOptions) { o.Gate = gate }).Run(context.Background()); err != nil {
		t.Fatalf("correct: %v", err)
	}
	// Ordinary aggregation reaches whatever the correction left behind.
	var target int64
	if err := f.db.Model(&entities.UsageEvent{}).Select("MAX(id)").Scan(&target).Error; err != nil {
		t.Fatalf("load target: %v", err)
	}
	if err := gate.CatchUpOverviewTo(context.Background(), target); err != nil {
		t.Fatalf("aggregate: %v", err)
	}
	hourly, daily, _, _ := readBucketCosts(t, f.db)
	if math.Abs(hourly-16) > 1e-9 || math.Abs(daily-16) > 1e-9 {
		t.Fatalf("buckets = %v/%v, want the four rows at 4 USD each", hourly, daily)
	}
}
