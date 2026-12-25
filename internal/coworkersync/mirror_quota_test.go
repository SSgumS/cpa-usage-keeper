package coworkersync

import (
	"context"
	"errors"
	"math"
	"testing"
	"time"

	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/repository"
	"cpa-usage-keeper/internal/timeutil"
	"gorm.io/gorm"
)

func closeTestGormDB(t *testing.T, db *gorm.DB) {
	t.Helper()
	sqlDB, err := db.DB()
	if err != nil {
		t.Errorf("get database handle: %v", err)
		return
	}
	if err := sqlDB.Close(); err != nil {
		t.Errorf("close database: %v", err)
	}
}

func (f *mirrorFixture) seedCycle(id int64, windowStart, resetAt time.Time, boundaryVersion int64) {
	f.t.Helper()
	now := f.clock.Now()
	if err := f.main.Create(&entities.QuotaCycle{ID: id, Provider: "codex", AuthIndex: "idx-1", QuotaKey: "primary",
		WindowSeconds: 18000, ResetAtSource: entities.QuotaResetAtSourceAbsolute, WindowStartedAt: windowStart,
		ResetAt: resetAt, FirstObservedAt: windowStart, LastObservedAt: now, BoundaryVersion: boundaryVersion,
		CreatedAt: now, UpdatedAt: now}).Error; err != nil {
		f.t.Fatalf("seed main cycle %d: %v", id, err)
	}
}

func (f *mirrorFixture) seedSegment(id, cycleID int64, percent int, first, last time.Time) {
	f.t.Helper()
	now := f.clock.Now()
	if err := f.main.Create(&entities.QuotaPercentSegment{ID: id, CycleID: cycleID, RemainingPercent: percent,
		FirstObservedAt: first, LastObservedAt: last, ObservationCount: 1, CreatedAt: now, UpdatedAt: now}).Error; err != nil {
		f.t.Fatalf("seed main segment %d: %v", id, err)
	}
}

func (f *mirrorFixture) seedError(id int64, body string) {
	f.t.Helper()
	now := f.clock.Now()
	if err := f.main.Create(&entities.ErrorEvent{ID: id, Timestamp: now, ReceivedAt: now, Provider: "codex",
		Model: "gpt-test", AuthID: "auth-1", AuthIndex: "idx-1", StatusCode: 429, Body: body, Retryable: true,
		AuthStatus: "active"}).Error; err != nil {
		f.t.Fatalf("seed main error event %d: %v", id, err)
	}
}

// aggregate drives the coworker aggregation runner the way its loop would.
func (f *mirrorFixture) aggregate() {
	f.t.Helper()
	for i := 0; i < 12; i++ {
		if _, err := f.runner.RunOnce(context.Background()); err != nil {
			f.t.Fatalf("aggregate: %v", err)
		}
	}
}

func loadCoworkerCycle(t *testing.T, db *gorm.DB, id int64) entities.QuotaCycle {
	t.Helper()
	var cycle entities.QuotaCycle
	if err := db.First(&cycle, id).Error; err != nil {
		t.Fatalf("load coworker cycle %d: %v", id, err)
	}
	return cycle
}

func (f *mirrorFixture) storedTime(at time.Time) string {
	return timeutil.FormatSortableStorageTime(at)
}

func TestMirrorQuotaTotalsEqualSyncedEventsWithCMCost(t *testing.T) {
	f := newMirrorFixture(t)
	now := f.clock.Now()
	windowStart := now.Add(-2 * time.Hour)
	f.seedCycle(1, windowStart, now.Add(3*time.Hour), 1)
	f.seedSegment(1, 1, 90, windowStart, now.Add(-10*time.Minute))
	insertMainEvent(t, f, 1, now.Add(-90*time.Minute), "idx-1")
	insertMainEvent(t, f, 2, now.Add(-30*time.Minute), "idx-1")

	f.round()
	f.aggregate()

	var synced struct {
		Requests   int64
		CostMicros int64
	}
	if err := f.coworker.Raw(`SELECT COUNT(*) AS requests, COALESCE(SUM(cost_micro_usd), 0) AS cost_micros FROM usage_events WHERE auth_index = 'idx-1'`).Scan(&synced).Error; err != nil {
		t.Fatalf("sum synced events: %v", err)
	}
	cycle := loadCoworkerCycle(t, f.coworker, 1)
	if synced.Requests != 2 || synced.CostMicros == 0 {
		t.Fatalf("synced events = %+v, want 2 priced events", synced)
	}
	if cycle.Requests != synced.Requests || !cycle.UsageReady {
		t.Fatalf("cycle requests = %d ready=%v, want %d ready", cycle.Requests, cycle.UsageReady, synced.Requests)
	}
	if math.Abs(cycle.CostUSD-float64(synced.CostMicros)/1e6) > 1e-9 {
		t.Fatalf("cycle cost = %v, want CM cost sum %v", cycle.CostUSD, float64(synced.CostMicros)/1e6)
	}
}

func TestMirrorTailCorrectionAndNewSegmentMarkCycleDirty(t *testing.T) {
	f := newMirrorFixture(t)
	now := f.clock.Now()
	windowStart := now.Add(-2 * time.Hour)
	f.seedCycle(1, windowStart, now.Add(3*time.Hour), 1)
	f.seedSegment(1, 1, 90, windowStart, now.Add(-10*time.Minute))
	f.round()
	f.aggregate()
	before := loadCoworkerCycle(t, f.coworker, 1)
	if before.Dirty {
		t.Fatal("cycle still dirty after aggregation")
	}

	f.mustExecMain(`UPDATE quota_percent_segments SET last_observed_at = ? WHERE id = 1`, f.storedTime(now.Add(-5*time.Minute)))
	f.mustExecMain(`UPDATE quota_cycles SET last_observed_at = ? WHERE id = 1`, f.storedTime(now.Add(-5*time.Minute)))
	f.seedSegment(2, 1, 80, now.Add(-5*time.Minute), now.Add(-5*time.Minute))
	f.mustExecMain(`UPDATE quota_cycles SET last_observed_at = ? WHERE id = 1`, f.storedTime(now.Add(-4*time.Minute)))
	f.round()

	after := loadCoworkerCycle(t, f.coworker, 1)
	if !after.Dirty || after.DirtyVersion != before.DirtyVersion+1 {
		t.Fatalf("dirty=%v dirty_version=%d, want dirty with version %d", after.Dirty, after.DirtyVersion, before.DirtyVersion+1)
	}
	assertTableMirrors(t, f, "quota_percent_segments", quotaSegmentHeaderColumns)
	assertTableMirrors(t, f, "quota_cycles", quotaCycleHeaderColumns)
}

func TestMirrorPlanChangeCopiesWithoutRecalculation(t *testing.T) {
	f := newMirrorFixture(t)
	now := f.clock.Now()
	f.seedCycle(1, now.Add(-2*time.Hour), now.Add(3*time.Hour), 1)
	f.seedSegment(1, 1, 90, now.Add(-2*time.Hour), now.Add(-10*time.Minute))
	f.round()
	f.aggregate()
	before := loadCoworkerCycle(t, f.coworker, 1)

	f.mustExecMain(`UPDATE quota_cycles SET subscription_plan = 'plus', subscription_plan_mixed = 1 WHERE id = 1`)
	f.round()

	after := loadCoworkerCycle(t, f.coworker, 1)
	if after.Dirty || after.DirtyVersion != before.DirtyVersion {
		t.Fatalf("plan change marked cycle dirty=%v version=%d", after.Dirty, after.DirtyVersion)
	}
	assertTableMirrors(t, f, "quota_cycles", quotaCycleHeaderColumns)
}

func TestMirrorBoundaryChangeMarksDirtyAndDeletionRemovesCycleWithSegments(t *testing.T) {
	f := newMirrorFixture(t)
	now := f.clock.Now()
	f.seedCycle(1, now.Add(-2*time.Hour), now.Add(3*time.Hour), 1)
	f.seedSegment(1, 1, 90, now.Add(-2*time.Hour), now.Add(-10*time.Minute))
	f.round()
	f.aggregate()
	before := loadCoworkerCycle(t, f.coworker, 1)

	f.mustExecMain(`UPDATE quota_cycles SET reset_at = ?, boundary_version = 2 WHERE id = 1`, f.storedTime(now.Add(4*time.Hour)))
	f.round()
	boundary := loadCoworkerCycle(t, f.coworker, 1)
	if !boundary.Dirty || boundary.DirtyVersion != before.DirtyVersion+1 || boundary.BoundaryVersion != 2 {
		t.Fatalf("boundary change: dirty=%v dirty_version=%d boundary_version=%d", boundary.Dirty, boundary.DirtyVersion, boundary.BoundaryVersion)
	}
	assertTableMirrors(t, f, "quota_cycles", quotaCycleHeaderColumns)

	f.mustExecMain(`DELETE FROM quota_percent_segments WHERE cycle_id = 1`)
	f.mustExecMain(`DELETE FROM quota_cycles WHERE id = 1`)
	f.round()
	var cycles, segments int64
	f.coworker.Model(&entities.QuotaCycle{}).Count(&cycles)
	f.coworker.Model(&entities.QuotaPercentSegment{}).Count(&segments)
	if cycles != 0 || segments != 0 {
		t.Fatalf("after deletion cycles=%d segments=%d, want 0 and 0", cycles, segments)
	}
}

func TestMirrorUnchangedCycleIsNotRecalculated(t *testing.T) {
	f := newMirrorFixture(t)
	now := f.clock.Now()
	f.seedCycle(1, now.Add(-2*time.Hour), now.Add(3*time.Hour), 1)
	f.seedSegment(1, 1, 90, now.Add(-2*time.Hour), now.Add(-10*time.Minute))
	f.round()
	f.aggregate()
	before := loadCoworkerCycle(t, f.coworker, 1)

	f.round()

	after := loadCoworkerCycle(t, f.coworker, 1)
	if after.Dirty || after.DirtyVersion != before.DirtyVersion {
		t.Fatalf("unchanged cycle dirty=%v version=%d, want clean version %d", after.Dirty, after.DirtyVersion, before.DirtyVersion)
	}
	if rows := f.lane(laneQuotaCycles).RowsWritten; rows != 0 {
		t.Fatalf("unchanged quota lane wrote %d rows", rows)
	}
}

func TestMirrorOldCycleKeepsMainCountsWithoutCost(t *testing.T) {
	f := newMirrorFixture(t)
	now := f.clock.Now()
	oldStart := now.AddDate(0, 0, -100)
	f.seedCycle(1, oldStart, oldStart.Add(5*time.Hour), 1)
	f.mustExecMain(`UPDATE quota_cycles SET requests = 9, input_tokens = 40, total_tokens = 50, usage_ready = 1, cost_usd = 4.2 WHERE id = 1`)
	f.seedSegment(1, 1, 90, oldStart, oldStart.Add(time.Hour))
	f.mustExecMain(`UPDATE quota_percent_segments SET transition_requests = 4, transition_usage_ready = 1, transition_cost_usd = 1.0 WHERE id = 1`)

	f.round()

	cycle := loadCoworkerCycle(t, f.coworker, 1)
	if cycle.Requests != 9 || cycle.InputTokens != 40 || !cycle.UsageReady {
		t.Fatalf("old cycle copy requests=%d input=%d ready=%v, want main counts", cycle.Requests, cycle.InputTokens, cycle.UsageReady)
	}
	if cycle.CostUSD != 0 || cycle.UnavailableCostCount != 9 {
		t.Fatalf("old cycle cost=%v unavailable=%d, want cost 0 and unavailable 9", cycle.CostUSD, cycle.UnavailableCostCount)
	}
	var segment entities.QuotaPercentSegment
	if err := f.coworker.First(&segment, 1).Error; err != nil {
		t.Fatalf("load old segment: %v", err)
	}
	if segment.TransitionRequests != 4 || segment.TransitionCostUSD != 0 || segment.TransitionUnavailableCostCount != 4 {
		t.Fatalf("old segment transition = %+v, want requests kept and cost unavailable", segment)
	}

	f.seedSegment(2, 1, 80, oldStart.Add(2*time.Hour), oldStart.Add(3*time.Hour))
	f.mustExecMain(`UPDATE quota_cycles SET last_observed_at = ? WHERE id = 1`, f.storedTime(now.Add(-time.Minute)))
	f.round()

	cycle = loadCoworkerCycle(t, f.coworker, 1)
	if cycle.Dirty || cycle.Requests != 9 || cycle.CostUSD != 0 {
		t.Fatalf("old cycle after change dirty=%v requests=%d cost=%v, want clean local totals", cycle.Dirty, cycle.Requests, cycle.CostUSD)
	}
	assertTableMirrors(t, f, "quota_percent_segments", quotaSegmentHeaderColumns)
}

func TestMirrorChangeDuringRecalculationIsNotLost(t *testing.T) {
	f := newMirrorFixture(t)
	now := f.clock.Now()
	f.seedCycle(1, now.Add(-2*time.Hour), now.Add(3*time.Hour), 1)
	f.seedSegment(1, 1, 90, now.Add(-2*time.Hour), now.Add(-10*time.Minute))
	f.round()
	running := loadCoworkerCycle(t, f.coworker, 1)
	computed, err := repository.ComputeQuotaCyclePersistedUsage(context.Background(), f.coworker, running, now, 0)
	if err != nil {
		t.Fatalf("compute running recalculation: %v", err)
	}

	f.seedSegment(2, 1, 80, now.Add(-5*time.Minute), now.Add(-5*time.Minute))
	f.mustExecMain(`UPDATE quota_cycles SET last_observed_at = ? WHERE id = 1`, f.storedTime(now.Add(-4*time.Minute)))
	f.round()
	if _, err := repository.ApplyComputedQuotaCycleUsage(context.Background(), f.coworker, computed, now, false); err != nil {
		t.Fatalf("apply running recalculation: %v", err)
	}

	after := loadCoworkerCycle(t, f.coworker, 1)
	if !after.Dirty {
		t.Fatal("segment change during running recalculation was cleared")
	}
}

func TestMirrorErrorEventsAppendAndReloadAfterMainReset(t *testing.T) {
	f := newMirrorFixture(t)
	f.seedError(1, "rate limited")
	f.seedError(2, "quota exhausted")
	f.round()
	assertTableMirrors(t, f, "error_events", errorEventColumns)

	f.seedError(3, "third")
	f.round()
	assertTableMirrors(t, f, "error_events", errorEventColumns)

	f.mustExecMain(`DELETE FROM error_events`)
	f.seedError(1, "after reset")
	f.round()
	assertTableMirrors(t, f, "error_events", errorEventColumns)
	if lane := f.lane(laneErrorEvents); lane.State != LaneStateOK {
		t.Fatalf("error events lane after reload = %+v, want ok", lane)
	}
}

// A failed page after a good one must not leave a success stamp behind: the admin
// status reads last_success_at from the table row, so a stamp written per page
// would show the lane fresh while its copy is still incomplete.
func TestMirrorErrorEventsSuccessWaitsForLastPage(t *testing.T) {
	f := newMirrorFixture(t)
	for id := int64(1); id <= mirrorErrorEventPageSize+100; id++ {
		f.seedError(id, "rate limited")
	}
	if err := f.coworker.Exec(`CREATE TRIGGER fail_error_page BEFORE INSERT ON error_events
		WHEN NEW.id > 500 BEGIN SELECT RAISE(ABORT, 'injected page failure'); END`).Error; err != nil {
		t.Fatalf("install page failure: %v", err)
	}
	f.round()
	if lane := f.lane(laneErrorEvents); lane.State != LaneStateError {
		t.Fatalf("error events lane after failed second page = %+v, want error", lane)
	}
	if stamp := storedLaneSuccess(t, f, laneErrorEvents); stamp != nil {
		t.Fatalf("stored last_success_at after failed second page = %v, want none", *stamp)
	}

	if err := f.coworker.Exec(`DROP TRIGGER fail_error_page`).Error; err != nil {
		t.Fatalf("remove page failure: %v", err)
	}
	f.round()
	if lane := f.lane(laneErrorEvents); lane.State != LaneStateOK {
		t.Fatalf("error events lane after recovery = %+v, want ok", lane)
	}
	if stamp := storedLaneSuccess(t, f, laneErrorEvents); stamp == nil {
		t.Fatal("stored last_success_at after complete copy is empty, want a stamp")
	}
	assertTableMirrors(t, f, "error_events", errorEventColumns)
}

// installQuotaWriteProbe counts every insert, update and delete on the quota mirror
// tables, so a test can assert that a round wrote nothing.
func installQuotaWriteProbe(t *testing.T, f *mirrorFixture) func() int64 {
	t.Helper()
	statements := []string{
		`CREATE TABLE quota_write_probe (n INTEGER NOT NULL)`,
		`INSERT INTO quota_write_probe (n) VALUES (0)`,
		`CREATE TRIGGER quota_write_probe_cycles_insert AFTER INSERT ON quota_cycles BEGIN UPDATE quota_write_probe SET n = n + 1; END`,
		`CREATE TRIGGER quota_write_probe_cycles_update AFTER UPDATE ON quota_cycles BEGIN UPDATE quota_write_probe SET n = n + 1; END`,
		`CREATE TRIGGER quota_write_probe_cycles_delete AFTER DELETE ON quota_cycles BEGIN UPDATE quota_write_probe SET n = n + 1; END`,
		`CREATE TRIGGER quota_write_probe_segments_insert AFTER INSERT ON quota_percent_segments BEGIN UPDATE quota_write_probe SET n = n + 1; END`,
		`CREATE TRIGGER quota_write_probe_segments_update AFTER UPDATE ON quota_percent_segments BEGIN UPDATE quota_write_probe SET n = n + 1; END`,
		`CREATE TRIGGER quota_write_probe_segments_delete AFTER DELETE ON quota_percent_segments BEGIN UPDATE quota_write_probe SET n = n + 1; END`,
	}
	for _, statement := range statements {
		if err := f.coworker.Exec(statement).Error; err != nil {
			t.Fatalf("install quota write probe: %v", err)
		}
	}
	return func() int64 {
		var n int64
		if err := f.coworker.Raw(`SELECT n FROM quota_write_probe`).Scan(&n).Error; err != nil {
			t.Fatalf("read quota write probe: %v", err)
		}
		return n
	}
}

// Main corrects a segment in place: the remaining percent changes while the
// observation times stay put, and only the cycle's updated_at moves. The copy must
// follow that correction, then a repeated round must write nothing.
func TestSegmentCorrectionWithUnchangedObservationFollowsCycleUpdatedAt(t *testing.T) {
	f := newMirrorFixture(t)
	now := f.clock.Now()
	windowStart := now.Add(-2 * time.Hour)
	f.seedCycle(1, windowStart, now.Add(3*time.Hour), 1)
	f.seedSegment(1, 1, 70, windowStart, now.Add(-time.Hour))
	f.round()

	f.mustExecMain(`UPDATE quota_percent_segments SET remaining_percent = 65 WHERE id = 1`)
	f.mustExecMain(`UPDATE quota_cycles SET updated_at = ? WHERE id = 1`, f.storedTime(now.Add(time.Minute)))
	f.round()
	assertTableMirrors(t, f, "quota_percent_segments", quotaSegmentHeaderColumns)

	writes := installQuotaWriteProbe(t, f)
	before := writes()
	f.round()
	if got := writes() - before; got != 0 {
		t.Fatalf("repeated round wrote %d quota rows, want 0", got)
	}
}

// Beta09 ran its own quota service, so a coworker copy can hold a segment id that
// main uses under another cycle. Main moves segment 1 to cycle 2, where the local
// copy already holds a different segment with the same (cycle_id, remaining_percent).
// The copy must follow main's cycle, drop the clashing row, and mark both cycles dirty.
func TestMirrorMovedSegmentWithOverlappingIDFollowsMainCycle(t *testing.T) {
	f := newMirrorFixture(t)
	now := f.clock.Now()
	windowStart := now.Add(-2 * time.Hour)
	f.seedCycle(1, windowStart, now.Add(3*time.Hour), 1)
	f.seedCycle(2, windowStart, now.Add(4*time.Hour), 1)
	f.round()
	f.aggregate()

	if err := f.coworker.Create(&entities.QuotaPercentSegment{ID: 1, CycleID: 1, RemainingPercent: 60,
		FirstObservedAt: now.Add(-time.Hour), LastObservedAt: now.Add(-time.Hour), ObservationCount: 1,
		CreatedAt: now, UpdatedAt: now}).Error; err != nil {
		t.Fatalf("seed local segment 1: %v", err)
	}
	if err := f.coworker.Create(&entities.QuotaPercentSegment{ID: 5, CycleID: 2, RemainingPercent: 70,
		FirstObservedAt: now.Add(-time.Hour), LastObservedAt: now.Add(-time.Hour), ObservationCount: 1,
		CreatedAt: now, UpdatedAt: now}).Error; err != nil {
		t.Fatalf("seed local clashing segment 5: %v", err)
	}
	f.seedSegment(1, 2, 70, windowStart, now)
	f.mustExecMain(`UPDATE quota_cycles SET last_observed_at = ? WHERE id = 2`, f.storedTime(now.Add(-time.Minute)))

	f.round()

	assertTableMirrors(t, f, "quota_percent_segments", quotaSegmentHeaderColumns)
	assertTableMirrors(t, f, "quota_cycles", quotaCycleHeaderColumns)
	for _, id := range []int64{1, 2} {
		if cycle := loadCoworkerCycle(t, f.coworker, id); !cycle.Dirty {
			t.Fatalf("cycle %d not marked dirty after its segment membership changed", id)
		}
	}
}

// Beta09 ran its own quota service, so its cycle and segment ids can match main's
// rows while holding unrelated counts and cost. The first quota copy replaces every
// local cycle and segment in one transaction: main's rows win and no local cost
// survives. A later round or restart must not repeat the replacement.
func TestBeta09QuotaCollisionsReplacedOnceWithMainRows(t *testing.T) {
	f := newMirrorFixture(t)
	now := f.clock.Now()
	oldWindow := now.AddDate(0, 0, -100)
	hotWindow := now.Add(-2 * time.Hour)
	f.seedCycle(1, oldWindow, oldWindow.Add(5*time.Hour), 1)
	f.seedCycle(2, hotWindow, now.Add(4*time.Hour), 1)
	f.mustExecMain(`UPDATE quota_cycles SET requests = 9, total_tokens = 50 WHERE id = 1`)
	f.seedSegment(2, 2, 70, hotWindow, now)

	localAt := now.Add(-time.Hour)
	for _, cycle := range []entities.QuotaCycle{
		{ID: 1, Provider: "claude", AuthIndex: "local-1", QuotaKey: "primary", WindowSeconds: 18000,
			ResetAtSource: entities.QuotaResetAtSourceAbsolute, WindowStartedAt: oldWindow.Add(-time.Hour), ResetAt: oldWindow.Add(time.Hour),
			FirstObservedAt: localAt, LastObservedAt: localAt, Requests: 777, TotalTokens: 12345, CostUSD: 99, CreatedAt: localAt, UpdatedAt: localAt},
		{ID: 2, Provider: "claude", AuthIndex: "local-2", QuotaKey: "primary", WindowSeconds: 18000,
			ResetAtSource: entities.QuotaResetAtSourceAbsolute, WindowStartedAt: hotWindow, ResetAt: now.Add(9 * time.Hour),
			FirstObservedAt: localAt, LastObservedAt: localAt, Requests: 777, TotalTokens: 12345, CostUSD: 99, CreatedAt: localAt, UpdatedAt: localAt},
		{ID: 9, Provider: "gemini", AuthIndex: "local-9", QuotaKey: "primary", WindowSeconds: 18000,
			ResetAtSource: entities.QuotaResetAtSourceAbsolute, WindowStartedAt: hotWindow, ResetAt: now.Add(7 * time.Hour),
			FirstObservedAt: localAt, LastObservedAt: localAt, Requests: 5, CreatedAt: localAt, UpdatedAt: localAt},
	} {
		if err := f.coworker.Create(&cycle).Error; err != nil {
			t.Fatalf("seed local cycle %d: %v", cycle.ID, err)
		}
	}
	for _, segment := range []entities.QuotaPercentSegment{
		{ID: 1, CycleID: 1, RemainingPercent: 60, TransitionRequests: 777, FirstObservedAt: localAt, LastObservedAt: localAt, ObservationCount: 1, CreatedAt: localAt, UpdatedAt: localAt},
		{ID: 2, CycleID: 2, RemainingPercent: 40, TransitionRequests: 777, FirstObservedAt: localAt, LastObservedAt: localAt, ObservationCount: 1, CreatedAt: localAt, UpdatedAt: localAt},
	} {
		if err := f.coworker.Create(&segment).Error; err != nil {
			t.Fatalf("seed local segment %d: %v", segment.ID, err)
		}
	}

	f.round()
	f.aggregate()

	assertTableMirrors(t, f, "quota_cycles", joinColumns(quotaCycleHeaderColumns, []string{"created_at"}))
	assertTableMirrors(t, f, "quota_percent_segments", quotaSegmentHeaderColumns)
	if cycle := loadCoworkerCycle(t, f.coworker, 1); cycle.CostUSD != 0 || cycle.Requests != 9 || cycle.TotalTokens != 50 {
		t.Fatalf("cycle 1 cost=%v requests=%d tokens=%d, want cost 0 and main's 9 requests and 50 tokens", cycle.CostUSD, cycle.Requests, cycle.TotalTokens)
	}
	if cycle := loadCoworkerCycle(t, f.coworker, 2); cycle.Requests != 0 || cycle.TotalTokens != 0 {
		t.Fatalf("hot cycle 2 requests=%d tokens=%d, want totals recalculated from local events (none)", cycle.Requests, cycle.TotalTokens)
	}
	var localOnly int64
	if err := f.coworker.Model(&entities.QuotaCycle{}).Where("id = ?", 9).Count(&localOnly).Error; err != nil {
		t.Fatalf("count local-only cycle: %v", err)
	}
	if localOnly != 0 {
		t.Fatal("local-only cycle 9 survived the first quota copy")
	}

	// A second replacement would reset this sentinel to main's unavailable-cost state.
	if err := f.coworker.Model(&entities.QuotaCycle{}).Where("id = ?", 1).Update("cost_usd", 42).Error; err != nil {
		t.Fatalf("mark cycle 1 cost: %v", err)
	}
	f.round()
	restarted := f.newScheduler(time.Minute)
	if err := restarted.runRound(context.Background()); err != nil {
		t.Fatalf("round after restart: %v", err)
	}
	if cycle := loadCoworkerCycle(t, f.coworker, 1); cycle.CostUSD != 42 {
		t.Fatalf("cycle 1 cost = %v after later round and restart, want 42: the replacement ran again", cycle.CostUSD)
	}
}

// Beta09 error events can share main's ids and hold rows main never had. The first
// copy must leave only main's rows.
func TestBeta09ErrorEventRowsReplacedOnFirstCopy(t *testing.T) {
	f := newMirrorFixture(t)
	now := f.clock.Now()
	f.seedError(1, "main-body")
	for _, row := range []entities.ErrorEvent{
		{ID: 1, Timestamp: now, ReceivedAt: now, Provider: "claude", Model: "local-model", AuthID: "local", AuthIndex: "local", StatusCode: 500, Body: "local-body", AuthStatus: "active"},
		{ID: 50, Timestamp: now, ReceivedAt: now, Provider: "claude", Model: "local-only", AuthID: "local", AuthIndex: "local", StatusCode: 500, Body: "local-only-body", AuthStatus: "active"},
	} {
		if err := f.coworker.Create(&row).Error; err != nil {
			t.Fatalf("seed local error event %d: %v", row.ID, err)
		}
	}

	f.round()

	assertTableMirrors(t, f, "error_events", errorEventColumns)
}

// Every column a mirror table holds on the coworker side is either copied from main
// or derived locally. A column in neither would keep a beta09 value when a row collides
// with main's id, so the coverage is checked against the live schema.
func TestMirroredTablesHoldOnlyCopiedOrDerivedColumns(t *testing.T) {
	f := newMirrorFixture(t)
	copied := map[string][]string{
		"cpa_api_keys":           cpaAPIKeyColumns,
		"usage_identities":       usageIdentityColumns,
		"error_events":           errorEventColumns,
		"quota_cycles":           quotaCycleColumns,
		"quota_percent_segments": quotaSegmentColumns,
	}
	derived := map[string][]string{
		"quota_cycles":           joinColumns(quotaCycleCounterColumns, []string{"usage_ready", "cost_stale", "dirty", "dirty_version"}),
		"quota_percent_segments": joinColumns(quotaSegmentTransitionCounters, []string{"transition_usage_ready", "transition_cost_usd", "transition_unavailable_cost_count"}),
	}
	for table, columns := range copied {
		allowed := make(map[string]bool)
		for _, column := range joinColumns(columns, derived[table]) {
			allowed[column] = true
		}
		rows, err := f.coworker.Raw(`SELECT name FROM pragma_table_info(?)`, table).Rows()
		if err != nil {
			t.Fatalf("inspect %s columns: %v", table, err)
		}
		var extra []string
		for rows.Next() {
			var name string
			if err := rows.Scan(&name); err != nil {
				t.Fatalf("scan %s column: %v", table, err)
			}
			if !allowed[name] {
				extra = append(extra, name)
			}
		}
		rows.Close()
		if len(extra) > 0 {
			t.Fatalf("%s holds columns neither copied nor derived: %v", table, extra)
		}
	}
}

func storedLaneSuccess(t *testing.T, f *mirrorFixture, lane string) *time.Time {
	t.Helper()
	var state CoworkerSyncState
	if err := f.coworker.Where("source_table = ?", lane).First(&state).Error; err != nil {
		if errors.Is(err, gorm.ErrRecordNotFound) {
			return nil
		}
		t.Fatalf("load stored state for %s: %v", lane, err)
	}
	return state.LastSuccessAt
}
