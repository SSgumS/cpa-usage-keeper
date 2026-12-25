package coworkersync

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"

	"cpa-usage-keeper/internal/config"
	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/poller"
	"cpa-usage-keeper/internal/repository"
	"gorm.io/gorm"
)

type fakeClock struct {
	mu  sync.Mutex
	now time.Time
}

func (c *fakeClock) Now() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.now
}

func (c *fakeClock) Advance(d time.Duration) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.now = c.now.Add(d)
}

// mirrorFixture pairs a database produced by the repository's own migrations
// (the main side) with a coworker database opened the same way.
type mirrorFixture struct {
	t         *testing.T
	mainPath  string
	main      *gorm.DB
	coworker  *gorm.DB
	clock     *fakeClock
	cost      *fakeCost
	runner    *poller.UsageAggregationRunner
	scheduler *Scheduler
}

func newMirrorFixture(t *testing.T) *mirrorFixture {
	t.Helper()
	mainPath := filepath.Join(t.TempDir(), "main.db")
	main, err := repository.OpenDatabase(config.Config{SQLitePath: mainPath})
	if err != nil {
		t.Fatalf("open migrated main database: %v", err)
	}
	t.Cleanup(func() { closeTestGormDB(t, main) })
	fixture := &mirrorFixture{
		t:        t,
		mainPath: mainPath,
		main:     main,
		coworker: openTestCoworkerDB(t),
		clock:    &fakeClock{now: time.Now().UTC().Truncate(time.Second)},
		cost:     &fakeCost{cost: 1500},
	}
	fixture.runner = poller.NewUsageAggregationRunnerWithOptions(fixture.coworker, poller.UsageAggregationRunnerOptions{
		NowFunc:                   fixture.clock.Now,
		DisableIdentityStatistics: true,
	})
	fixture.scheduler = fixture.newScheduler(time.Minute)
	return fixture
}

func (f *mirrorFixture) newScheduler(interval time.Duration) *Scheduler {
	f.t.Helper()
	reader, err := OpenSourceReadOnly(f.mainPath)
	if err != nil {
		f.t.Fatalf("open source read-only: %v", err)
	}
	f.t.Cleanup(func() { reader.Close() })
	return NewScheduler(reader, f.coworker, f.cost, f.runner, SchedulerOptions{
		Interval:    interval,
		ReadOverlap: 30 * time.Minute,
		StaleAfter:  15 * time.Minute,
		PageSize:    100,
		WorkDir:     f.t.TempDir(),
		Clock:       f.clock.Now,
	})
}

func (f *mirrorFixture) round() {
	f.t.Helper()
	if err := f.scheduler.runRound(context.Background()); err != nil {
		f.t.Fatalf("round failed: %v", err)
	}
}

func (f *mirrorFixture) lane(name string) LaneStatus {
	f.t.Helper()
	for _, lane := range f.scheduler.Status().Lanes {
		if lane.Name == name {
			return lane
		}
	}
	f.t.Fatalf("lane %s missing from status", name)
	return LaneStatus{}
}

func (f *mirrorFixture) seedKey(id int64, apiKey, alias string) {
	f.t.Helper()
	now := f.clock.Now()
	if err := f.main.Create(&entities.CPAAPIKey{ID: id, APIKey: apiKey, DisplayKey: apiKey, KeyAlias: alias,
		SourceType: entities.CPAAPIKeySourcePlugin, AccessProvider: "cpa", CreatedAt: now, UpdatedAt: now}).Error; err != nil {
		f.t.Fatalf("seed main key %d: %v", id, err)
	}
}

func (f *mirrorFixture) seedIdentity(id int64, identity, name string) {
	f.t.Helper()
	now := f.clock.Now()
	if err := f.main.Create(&entities.UsageIdentity{ID: id, Name: name, AuthType: entities.UsageIdentityAuthTypeCredential,
		AuthTypeName: "credential", Identity: identity, Type: "oauth", Provider: "codex", LookupKey: identity,
		TotalRequests: 7, SuccessCount: 6, FailureCount: 1, CreatedAt: now, UpdatedAt: now}).Error; err != nil {
		f.t.Fatalf("seed main identity %d: %v", id, err)
	}
}

func (f *mirrorFixture) mustExecMain(query string, args ...any) {
	f.t.Helper()
	if err := f.main.Exec(query, args...).Error; err != nil {
		f.t.Fatalf("main exec %q: %v", query, err)
	}
}

// rawRows reads every listed column as stored: "+column" stops the driver from
// converting date text, so equal rows compare byte for byte.
func rawRows(t *testing.T, db *gorm.DB, table string, columns []string) [][]any {
	t.Helper()
	selectList := make([]string, len(columns))
	for i, column := range columns {
		selectList[i] = "+" + column
	}
	rows, err := db.Raw(fmt.Sprintf("SELECT %s FROM %s ORDER BY id", strings.Join(selectList, ", "), table)).Rows()
	if err != nil {
		t.Fatalf("read %s: %v", table, err)
	}
	defer rows.Close()
	var out [][]any
	for rows.Next() {
		values := make([]any, len(columns))
		pointers := make([]any, len(columns))
		for i := range values {
			pointers[i] = &values[i]
		}
		if err := rows.Scan(pointers...); err != nil {
			t.Fatalf("scan %s: %v", table, err)
		}
		for i, value := range values {
			if bytes, ok := value.([]byte); ok {
				values[i] = string(bytes)
			}
		}
		out = append(out, values)
	}
	if err := rows.Err(); err != nil {
		t.Fatalf("iterate %s: %v", table, err)
	}
	return out
}

// assertTableMirrors compares row counts and raw values only; failure output
// never prints values, because real fixtures hold real names.
func assertTableMirrors(t *testing.T, f *mirrorFixture, table string, columns []string) {
	t.Helper()
	mainRows := rawRows(t, f.main, table, columns)
	coworkerRows := rawRows(t, f.coworker, table, columns)
	if len(mainRows) != len(coworkerRows) {
		t.Fatalf("%s row count: coworker %d, main %d", table, len(coworkerRows), len(mainRows))
	}
	if !reflect.DeepEqual(mainRows, coworkerRows) {
		t.Fatalf("%s rows differ from main (%d rows)", table, len(mainRows))
	}
}

func TestMirrorCopiesKeysAndIdentitiesEqualMainAfterOneRound(t *testing.T) {
	f := newMirrorFixture(t)
	f.seedKey(1, "key-one", "first alias")
	f.seedKey(2, "key-two", "")
	f.seedIdentity(1, "alpha", "Alpha")
	f.seedIdentity(2, "beta", "Beta")

	f.round()

	assertTableMirrors(t, f, "cpa_api_keys", cpaAPIKeyColumns)
	assertTableMirrors(t, f, "usage_identities", usageIdentityColumns)
}

func TestMirrorRenameAliasDeletionAndRemovalPropagate(t *testing.T) {
	f := newMirrorFixture(t)
	f.seedKey(1, "key-one", "first")
	f.seedKey(2, "key-two", "second")
	f.seedIdentity(1, "alpha", "Alpha")
	f.seedIdentity(2, "beta", "Beta")
	f.round()

	f.mustExecMain(`UPDATE cpa_api_keys SET key_alias = 'renamed' WHERE id = 1`)
	f.mustExecMain(`UPDATE usage_identities SET name = 'Beta renamed', is_deleted = 1 WHERE id = 2`)
	f.mustExecMain(`DELETE FROM cpa_api_keys WHERE id = 2`)
	f.round()

	assertTableMirrors(t, f, "cpa_api_keys", cpaAPIKeyColumns)
	assertTableMirrors(t, f, "usage_identities", usageIdentityColumns)
	var localKeys int64
	f.coworker.Model(&entities.CPAAPIKey{}).Count(&localKeys)
	if localKeys != 1 {
		t.Fatalf("local key count after removal = %d, want 1", localKeys)
	}
}

func TestMirrorReplacesLocalRowsClashingOnIDOrUniqueValue(t *testing.T) {
	f := newMirrorFixture(t)
	f.seedKey(1, "key-one", "one")
	f.seedKey(2, "key-two", "two")
	f.seedIdentity(1, "alpha", "Alpha")
	f.seedIdentity(2, "beta", "Beta")

	now := f.clock.Now()
	if err := f.coworker.Create(&entities.CPAAPIKey{ID: 1, APIKey: "stale-on-id", SourceType: "native", CreatedAt: now, UpdatedAt: now}).Error; err != nil {
		t.Fatalf("seed clashing local key by id: %v", err)
	}
	if err := f.coworker.Create(&entities.CPAAPIKey{ID: 99, APIKey: "key-two", SourceType: "native", CreatedAt: now, UpdatedAt: now}).Error; err != nil {
		t.Fatalf("seed clashing local key by value: %v", err)
	}
	if err := f.coworker.Create(&entities.UsageIdentity{ID: 1, Name: "old", AuthType: entities.UsageIdentityAuthTypeCredential, Identity: "gamma", CreatedAt: now, UpdatedAt: now}).Error; err != nil {
		t.Fatalf("seed clashing local identity by id: %v", err)
	}
	if err := f.coworker.Create(&entities.UsageIdentity{ID: 50, Name: "old", AuthType: entities.UsageIdentityAuthTypeCredential, Identity: "alpha", CreatedAt: now, UpdatedAt: now}).Error; err != nil {
		t.Fatalf("seed clashing local identity by value: %v", err)
	}

	f.round()

	assertTableMirrors(t, f, "cpa_api_keys", cpaAPIKeyColumns)
	assertTableMirrors(t, f, "usage_identities", usageIdentityColumns)
}

func TestMirrorSecondRoundWritesNothing(t *testing.T) {
	f := newMirrorFixture(t)
	f.seedKey(1, "key-one", "one")
	f.seedIdentity(1, "alpha", "Alpha")
	f.round()

	f.round()

	for _, name := range []string{laneCPAAPIKeys, laneUsageIdentities, laneQuotaCycles, laneErrorEvents} {
		if rows := f.lane(name).RowsWritten; rows != 0 {
			t.Fatalf("lane %s wrote %d rows on an unchanged round", name, rows)
		}
	}
}

func TestMirrorDatesNullAndFractionsAreByteEqual(t *testing.T) {
	f := newMirrorFixture(t)
	synced := time.Date(2026, 12, 20, 9, 30, 15, 123456789, time.FixedZone("UTC+2", 2*3600))
	if err := f.main.Create(&entities.CPAAPIKey{ID: 1, APIKey: "key-one", SourceType: "plugin", LastSyncedAt: &synced,
		CreatedAt: synced, UpdatedAt: synced}).Error; err != nil {
		t.Fatalf("seed key with fractional date: %v", err)
	}
	f.seedKey(2, "key-two", "")
	periodEnd := time.Date(2026, 12, 31, 23, 59, 59, 500000000, time.UTC)
	f.seedIdentity(1, "alpha", "Alpha")
	f.mustExecMain(`UPDATE usage_identities SET subscription_billing_period_end = ?, stats_reset_at = NULL WHERE id = 1`, periodEnd.Format(time.RFC3339Nano))

	f.round()

	assertTableMirrors(t, f, "cpa_api_keys", cpaAPIKeyColumns)
	assertTableMirrors(t, f, "usage_identities", usageIdentityColumns)
}

func TestMirrorBrokenLaneLeavesOtherLanesAndEventsRunning(t *testing.T) {
	f := newMirrorFixture(t)
	f.seedKey(1, "key-one", "one")
	f.seedIdentity(1, "alpha", "Alpha")
	f.round()

	f.mustExecMain(`ALTER TABLE cpa_api_keys DROP COLUMN key_alias`)
	f.seedIdentity(2, "beta", "Beta")
	insertMainEvent(t, f, 1, f.clock.Now().Add(-time.Minute), "idx-1")
	f.round()

	keys := f.lane(laneCPAAPIKeys)
	if keys.State != LaneStateError || keys.ErrorClass != ErrorClassSourceSchema {
		t.Fatalf("keys lane = %+v, want error with source_schema class", keys)
	}
	assertTableMirrors(t, f, "usage_identities", usageIdentityColumns)
	var events int64
	f.coworker.Table("usage_events").Count(&events)
	if events != 1 {
		t.Fatalf("coworker events = %d, want 1 while keys lane is broken", events)
	}
	var keyCount int64
	f.coworker.Model(&entities.CPAAPIKey{}).Count(&keyCount)
	if keyCount != 1 {
		t.Fatalf("broken lane changed local keys: count %d, want last good copy of 1", keyCount)
	}
}

func TestMirrorRunsWhenStartupEventImportFails(t *testing.T) {
	f := newMirrorFixture(t)
	f.seedKey(1, "key-one", "one")
	insertMainEvent(t, f, 1, f.clock.Now().Add(-time.Minute), "idx-1")
	workDir := f.scheduler.workDir
	blocked := filepath.Join(t.TempDir(), "not-a-directory")
	if err := os.WriteFile(blocked, nil, 0o600); err != nil {
		t.Fatalf("create blocking file: %v", err)
	}
	f.scheduler.workDir = blocked

	if err := f.scheduler.runRound(context.Background()); !errors.Is(err, ErrStaging) {
		t.Fatalf("startup round error = %v, want ErrStaging", err)
	}
	assertTableMirrors(t, f, "cpa_api_keys", cpaAPIKeyColumns)
	if keys := f.lane(laneCPAAPIKeys); keys.State != LaneStateOK {
		t.Fatalf("keys lane = %+v, want ok while the event import fails", keys)
	}
	if events := countCoworkerEvents(t, f.coworker); events != 0 {
		t.Fatalf("coworker events = %d after a failed import, want 0", events)
	}

	f.scheduler.workDir = workDir
	f.round()
	if events := countCoworkerEvents(t, f.coworker); events != 1 {
		t.Fatalf("coworker events = %d after the retried import, want 1", events)
	}
}

func TestMirrorIsSkippedWhenContinuityIsLost(t *testing.T) {
	f := newMirrorFixture(t)
	f.seedKey(1, "key-one", "one")
	insertMainEvent(t, f, 5, f.clock.Now().Add(-time.Minute), "idx-1")
	f.round()
	f.mustExecMain(`DELETE FROM usage_events`)
	f.mustExecMain(`DELETE FROM cpa_api_keys`)
	if err := f.newScheduler(time.Minute).runRound(context.Background()); !errors.Is(err, ErrContinuityLost) {
		t.Fatalf("round error = %v, want ErrContinuityLost", err)
	}
	var keys int64
	f.coworker.Model(&entities.CPAAPIKey{}).Count(&keys)
	if keys != 1 {
		t.Fatalf("local keys = %d, want the last good copy of 1", keys)
	}
}

func TestMirrorIsSkippedWhenContinuityIsLostUnderEventSchemaDrift(t *testing.T) {
	f := newMirrorFixture(t)
	f.seedKey(1, "key-one", "one")
	insertMainEvent(t, f, 5, f.clock.Now().Add(-time.Minute), "idx-1")
	f.round()
	f.mustExecMain(`ALTER TABLE usage_events RENAME COLUMN output_tokens TO output_tokens_renamed`)
	f.mustExecMain(`DELETE FROM usage_events`)
	f.mustExecMain(`DELETE FROM cpa_api_keys`)
	if err := f.newScheduler(time.Minute).runRound(context.Background()); !errors.Is(err, ErrContinuityLost) {
		t.Fatalf("round error = %v, want ErrContinuityLost", err)
	}
	var keys int64
	f.coworker.Model(&entities.CPAAPIKey{}).Count(&keys)
	if keys != 1 {
		t.Fatalf("local keys = %d, want the last good copy of 1", keys)
	}
}

func TestMirrorIsSkippedWhenAnchorIdentityChangesUnderEventSchemaDrift(t *testing.T) {
	f := newMirrorFixture(t)
	f.seedKey(1, "key-one", "one")
	insertMainEvent(t, f, 5, f.clock.Now().Add(-time.Minute), "idx-1")
	f.round()
	f.mustExecMain(`ALTER TABLE usage_events RENAME COLUMN output_tokens TO output_tokens_renamed`)
	f.mustExecMain(`UPDATE usage_events SET request_id = 'req-reused' WHERE id = 5`)
	f.mustExecMain(`DELETE FROM cpa_api_keys`)
	if err := f.newScheduler(time.Minute).runRound(context.Background()); !errors.Is(err, ErrContinuityLost) {
		t.Fatalf("round error = %v, want ErrContinuityLost", err)
	}
	var keys int64
	f.coworker.Model(&entities.CPAAPIKey{}).Count(&keys)
	if keys != 1 {
		t.Fatalf("local keys = %d, want the last good copy of 1", keys)
	}
}

func TestMirrorEmptiesRetiredIdentityMapping(t *testing.T) {
	f := newMirrorFixture(t)
	if err := f.coworker.Create(&entities.CoworkerUsageIdentity{SourceIdentityID: 1, Name: "old"}).Error; err != nil {
		t.Fatalf("seed retired mapping: %v", err)
	}
	f.round()
	var rows int64
	if err := f.coworker.Table("coworker_usage_identities").Count(&rows).Error; err != nil {
		t.Fatalf("count retired mapping: %v", err)
	}
	if rows != 0 {
		t.Fatalf("retired table coworker_usage_identities holds %d rows, want 0", rows)
	}
}

func TestMirrorEmptyMainTableEmptiesCopyButFailedReadKeepsIt(t *testing.T) {
	f := newMirrorFixture(t)
	f.seedKey(1, "key-one", "one")
	f.seedKey(2, "key-two", "two")
	f.round()

	f.mustExecMain(`ALTER TABLE cpa_api_keys RENAME TO cpa_api_keys_moved`)
	f.round()
	var keyCount int64
	f.coworker.Model(&entities.CPAAPIKey{}).Count(&keyCount)
	if keyCount != 2 {
		t.Fatalf("failed read changed local keys: count %d, want 2", keyCount)
	}

	f.mustExecMain(`ALTER TABLE cpa_api_keys_moved RENAME TO cpa_api_keys`)
	f.mustExecMain(`DELETE FROM cpa_api_keys`)
	f.round()
	f.coworker.Model(&entities.CPAAPIKey{}).Count(&keyCount)
	if keyCount != 0 {
		t.Fatalf("empty main table left %d local keys, want 0", keyCount)
	}
	if lane := f.lane(laneCPAAPIKeys); lane.State != LaneStateOK {
		t.Fatalf("empty table lane state = %s, want ok", lane.State)
	}
}

func TestMirrorAdapterVersionUnchangedWithoutReconcileOnBeta09Database(t *testing.T) {
	const beta09AdapterVersion = "2026-11-29.hardened-two-scan"
	if AdapterVersion != beta09AdapterVersion {
		t.Fatalf("AdapterVersion = %q, must stay %q", AdapterVersion, beta09AdapterVersion)
	}
	f := newMirrorFixture(t)
	f.seedKey(1, "key-one", "one")
	now := f.clock.Now()
	for _, table := range []string{"usage_events", "usage_events_archive"} {
		if err := f.coworker.Create(&CoworkerSyncState{SourceTable: table, LastProcessedID: 0, LastSuccessAt: &now,
			AdapterVersion: beta09AdapterVersion, UpdatedAt: now}).Error; err != nil {
			t.Fatalf("seed beta09 lane state %s: %v", table, err)
		}
	}

	f.round()

	needsReconcile, err := NewSyncStateStore(f.coworker).NeedsReconcile()
	if err != nil {
		t.Fatalf("check reconcile: %v", err)
	}
	if needsReconcile {
		t.Fatal("beta09 database must not need reconcile after mirror lanes were added")
	}
	assertTableMirrors(t, f, "cpa_api_keys", cpaAPIKeyColumns)
}

func insertMainEvent(t *testing.T, f *mirrorFixture, id int64, timestamp time.Time, authIndex string) {
	t.Helper()
	if err := f.main.Create(&entities.UsageEvent{ID: id, Timestamp: timestamp, CreatedAt: timestamp, Provider: "codex",
		Endpoint: "/v1/responses", AuthType: "oauth", RequestID: fmt.Sprintf("req-%d", id), AuthIndex: authIndex,
		Model: "gpt-test", ResponseModel: "gpt-test", InputTokens: 10, OutputTokens: 5, TotalTokens: 15, Source: "test"}).Error; err != nil {
		t.Fatalf("insert main event %d: %v", id, err)
	}
}

func TestIdentityStatisticsJobIsSkippedWhenDisabled(t *testing.T) {
	f := newMirrorFixture(t)
	f.seedIdentity(1, "idx-1", "Alpha")
	insertMainEvent(t, f, 1, f.clock.Now().Add(-time.Minute), "idx-1")
	f.round()

	f.aggregate()
	if total := identityTotalRequests(t, f.coworker, 1); total != 7 {
		t.Fatalf("disabled runner changed identity stats: total_requests %d, want the copied 7", total)
	}

	enabled := poller.NewUsageAggregationRunnerWithOptions(f.coworker, poller.UsageAggregationRunnerOptions{NowFunc: f.clock.Now})
	for i := 0; i < 12; i++ {
		if _, err := enabled.RunOnce(context.Background()); err != nil {
			t.Fatalf("run enabled aggregation: %v", err)
		}
	}
	if total := identityTotalRequests(t, f.coworker, 1); total != 8 {
		t.Fatalf("enabled runner identity total_requests %d, want 8", total)
	}
}

func identityTotalRequests(t *testing.T, db *gorm.DB, id int64) int64 {
	t.Helper()
	var identity entities.UsageIdentity
	if err := db.First(&identity, id).Error; err != nil {
		t.Fatalf("load identity %d: %v", id, err)
	}
	return identity.TotalRequests
}

func (f *mirrorFixture) adminTables(scheduler *Scheduler) (AdminFreshness, map[string]TableFreshness) {
	f.t.Helper()
	status := scheduler.Status()
	freshness, err := NewSyncStateStore(f.coworker).AdminFreshness(15*time.Minute, f.clock.Now(), status.StartedAt, status.EventErrorClass, status.Lanes)
	if err != nil {
		f.t.Fatalf("admin freshness: %v", err)
	}
	byName := make(map[string]TableFreshness, len(freshness.Tables))
	for _, table := range freshness.Tables {
		byName[table.Name] = table
	}
	return freshness, byName
}

func TestAdminFreshnessNamesOneBrokenTableAndSurvivesRestart(t *testing.T) {
	f := newMirrorFixture(t)
	f.seedKey(1, "sk-one", "one")
	f.round()
	f.mustExecMain(`ALTER TABLE cpa_api_keys DROP COLUMN key_alias`)
	f.round()

	freshness, tables := f.adminTables(f.scheduler)
	if !freshness.EventsSynced || freshness.Stale {
		t.Fatalf("freshness = %+v, want synced and not stale", freshness)
	}
	for name, table := range tables {
		wantState, wantClass := TableStateFresh, ""
		if name == laneCPAAPIKeys {
			wantState, wantClass = TableStateFailed, ErrorClassSourceSchema
		}
		if table.State != wantState || table.ErrorClass != wantClass || table.LastSuccessAt == nil {
			t.Fatalf("table = %+v, want state %s class %q with its last success", table, wantState, wantClass)
		}
	}

	_, restarted := f.adminTables(f.newScheduler(time.Minute))
	if table := restarted[laneUsageIdentities]; table.State != TableStateFresh || table.LastSuccessAt == nil {
		t.Fatalf("restart must keep the stored success time, got %+v", table)
	}
}

func TestAdminFreshnessBlamesEventTablesUntilTheirSyncRecovers(t *testing.T) {
	f := newMirrorFixture(t)
	f.round()
	f.mustExecMain(`ALTER TABLE usage_events RENAME COLUMN request_id TO request_id_moved`)
	if err := f.scheduler.runRound(context.Background()); err == nil {
		t.Fatal("round must fail on an unexpected event schema")
	}
	_, tables := f.adminTables(f.scheduler)
	if table := tables["usage_events"]; table.State != TableStateFailed || table.ErrorClass != ErrorClassSourceSchema {
		t.Fatalf("usage_events = %+v, want failed with source_schema", table)
	}
	if table := tables[laneCPAAPIKeys]; table.State != TableStateFresh {
		t.Fatalf("cpa_api_keys = %+v, want fresh", table)
	}

	f.mustExecMain(`ALTER TABLE usage_events RENAME COLUMN request_id_moved TO request_id`)
	f.round()
	if _, tables = f.adminTables(f.scheduler); tables["usage_events"].State != TableStateFresh {
		t.Fatalf("usage_events = %+v, want fresh after recovery", tables["usage_events"])
	}
}
