package coworkersync

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"reflect"
	"testing"
	"time"

	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/poller"
	"cpa-usage-keeper/internal/repository"
	"gorm.io/gorm"
)

// moveSourceEventToArchive mirrors main's archive move: the whole row goes to the archive table with its id.
func moveSourceEventToArchive(t *testing.T, db *sql.DB, id int64) {
	t.Helper()
	if _, err := db.Exec(`INSERT INTO usage_events_archive SELECT * FROM usage_events WHERE id = ?`, id); err != nil {
		t.Fatalf("copy event %d to archive: %v", id, err)
	}
	if _, err := db.Exec(`DELETE FROM usage_events WHERE id = ?`, id); err != nil {
		t.Fatalf("delete event %d from hot table: %v", id, err)
	}
}

// archiveFixture is a coworker with its own aggregation runner over a source that has archived events.
type archiveFixture struct {
	db        *gorm.DB
	source    *sql.DB
	cost      *fakeCost
	runner    *poller.UsageAggregationRunner
	scheduler *Scheduler
}

// newArchiveFixture copies currentIDs from main's current table and archivedIDs from its archive. All
// events are past main's 90-day line, so main can archive any of them. Nothing is aggregated yet.
func newArchiveFixture(t *testing.T, currentIDs, archivedIDs []int64) archiveFixture {
	t.Helper()
	sourcePath, sourceDB := createSourceDB(t, true)
	old := time.Now().UTC().AddDate(0, 0, -120).Truncate(24 * time.Hour)
	for _, id := range currentIDs {
		insertSourceEvent(t, sourceDB, "usage_events", id, old.Add(time.Duration(id)*time.Second), "claude-3-5-sonnet", fmt.Sprintf("req-%d", id))
	}
	for _, id := range archivedIDs {
		insertSourceEvent(t, sourceDB, "usage_events_archive", id, old.Add(time.Duration(id)*time.Second), "claude-3-5-sonnet", fmt.Sprintf("req-%d", id))
	}
	db := openTestCoworkerDB(t)
	if _, err := repository.PrepareCoworkerEventLocations(context.Background(), db); err != nil {
		t.Fatalf("prepare event tables: %v", err)
	}
	fixture := archiveFixture{db: db, source: sourceDB, cost: &fakeCost{cost: 4200, status: "final", revision: "rev-1"}, runner: poller.NewUsageAggregationRunner(db)}
	fixture.scheduler = newTestScheduler(t, sourcePath, db, fixture.cost, fixture.runner, 100)
	if err := fixture.scheduler.initialBackfill(context.Background()); err != nil {
		t.Fatalf("initial backfill: %v", err)
	}
	return fixture
}

func (f archiveFixture) round(t *testing.T) {
	t.Helper()
	if err := f.scheduler.syncOnce(context.Background()); err != nil {
		t.Fatalf("sync round: %v", err)
	}
}

func (f archiveFixture) aggregate(t *testing.T) {
	t.Helper()
	if _, err := f.runner.RunOnce(context.Background()); err != nil {
		t.Fatalf("aggregate: %v", err)
	}
}

// localEvent returns every column of the one local copy of main's event and the table that holds it.
func (f archiveFixture) localEvent(t *testing.T, sourceID int64) (map[string]any, string) {
	t.Helper()
	var found map[string]any
	var location string
	for _, table := range repository.CoworkerEventTables {
		var rows []map[string]any
		if err := f.db.Raw("SELECT "+entities.UsageEventStorageColumns+" FROM "+table+" WHERE source_event_id = ?", sourceID).Scan(&rows).Error; err != nil {
			t.Fatalf("load event %d from %s: %v", sourceID, table, err)
		}
		for _, row := range rows {
			if found != nil {
				t.Fatalf("event %d has more than one local row", sourceID)
			}
			found, location = row, table
		}
	}
	return found, location
}

// requireMoved requires the event in the local archive with every column of before except the label.
func (f archiveFixture) requireMoved(t *testing.T, sourceID int64, before map[string]any) {
	t.Helper()
	after, location := f.localEvent(t, sourceID)
	if location != archiveSourceTable {
		t.Fatalf("event %d is in %q, want the local archive", sourceID, location)
	}
	if after["source_table"] != archiveSourceTable {
		t.Fatalf("event %d label = %v, want %s", sourceID, after["source_table"], archiveSourceTable)
	}
	for column, value := range before {
		if column != "source_table" && !reflect.DeepEqual(value, after[column]) {
			t.Fatalf("event %d column %s changed from %v to %v", sourceID, column, value, after[column])
		}
	}
}

func (f archiveFixture) countRows(t *testing.T, table string) int64 {
	t.Helper()
	var count int64
	if err := f.db.Table(table).Count(&count).Error; err != nil {
		t.Fatalf("count %s: %v", table, err)
	}
	return count
}

// rollups returns every row of the event rollups without the time of the write.
func (f archiveFixture) rollups(t *testing.T) map[string][]map[string]any {
	t.Helper()
	dump := map[string][]map[string]any{}
	for _, table := range []string{"usage_overview_hourly_stats", "usage_overview_daily_stats", "usage_activity_stats", "usage_latency_stats"} {
		rows := upgradeDumpTable(t, f.db, table)
		for _, row := range rows {
			delete(row, "updated_at")
			delete(row, "created_at")
			delete(row, "id")
		}
		dump[table] = rows
	}
	return dump
}

func (f archiveFixture) overviewTotals(t *testing.T) (requests, inputTokens int64) {
	t.Helper()
	if err := f.db.Raw(`SELECT COALESCE(SUM(request_count), 0), COALESCE(SUM(input_tokens), 0) FROM usage_overview_daily_stats`).Row().Scan(&requests, &inputTokens); err != nil {
		t.Fatalf("sum overview: %v", err)
	}
	return requests, inputTokens
}

func idRange(from, to int64) []int64 {
	ids := make([]int64, 0, to-from+1)
	for id := from; id <= to; id++ {
		ids = append(ids, id)
	}
	return ids
}

// An event that main archives moves to the local archive with its id, cost and every other column, also
// when its id is below the archive lane's cursor, which that lane never reads again.
func TestArchivedEventMovesUnchangedToLocalArchive(t *testing.T) {
	f := newArchiveFixture(t, idRange(1, 3), []int64{10})
	f.aggregate(t)
	f.round(t)
	if _, location := f.localEvent(t, 10); location != archiveSourceTable {
		t.Fatalf("event 10 is in %q after its aggregation, want the local archive", location)
	}
	before, location := f.localEvent(t, 2)
	if location != hotSourceTable {
		t.Fatalf("event 2 is in %q before main archives it", location)
	}
	rollups := f.rollups(t)

	f.cost.set(9999, "final", "rev-2")
	priced := f.cost.callsCount
	moveSourceEventToArchive(t, f.source, 2)
	f.round(t)

	f.requireMoved(t, 2, before)
	if f.cost.callsCount != priced {
		t.Fatalf("the move priced an event again")
	}
	if !reflect.DeepEqual(rollups, f.rollups(t)) {
		t.Fatalf("the move changed rollup rows")
	}
	for table, want := range map[string]int64{hotSourceTable: 2, archiveSourceTable: 2} {
		if got := f.countRows(t, table); got != want {
			t.Fatalf("%s holds %d rows, want %d", table, got, want)
		}
		if got, err := f.scheduler.countCopiedRows(table); err != nil || got != want {
			t.Fatalf("reported rows of %s = %d (%v), want %d", table, got, err, want)
		}
	}

	// With no change on main, a round must not touch either event table.
	for _, table := range repository.CoworkerEventTables {
		for _, operation := range []string{"INSERT", "UPDATE", "DELETE"} {
			if err := f.db.Exec(fmt.Sprintf(`CREATE TRIGGER refuse_%[1]s_%[2]s BEFORE %[2]s ON %[1]s BEGIN SELECT RAISE(ABORT, 'unexpected write'); END`, table, operation)).Error; err != nil {
				t.Fatalf("create write guard: %v", err)
			}
		}
	}
	f.round(t)
}

// Every batch is a transaction of its own: a failure keeps the finished batches, rolls the current one
// back completely, and the next round moves the rest.
func TestArchiveMoveContinuesAfterInterruptedBatch(t *testing.T) {
	const events = 620
	f := newArchiveFixture(t, idRange(1, events), []int64{1000})
	f.aggregate(t)
	f.round(t)
	rollups := f.rollups(t)
	for id := int64(1); id <= events; id++ {
		moveSourceEventToArchive(t, f.source, id)
	}
	if err := f.db.Exec(`CREATE TRIGGER fail_second_batch BEFORE DELETE ON usage_events WHEN OLD.source_event_id = 550 BEGIN SELECT RAISE(ABORT, 'interrupted'); END`).Error; err != nil {
		t.Fatalf("create failing trigger: %v", err)
	}
	if err := f.scheduler.syncOnce(context.Background()); err == nil {
		t.Fatalf("round with a failing batch reported no error")
	}
	if archived, current := f.countRows(t, archiveSourceTable), f.countRows(t, hotSourceTable); archived != 501 || current != events-500 {
		t.Fatalf("after the interruption: %d archived and %d current rows, want 501 and %d", archived, current, events-500)
	}
	if err := f.db.Exec(`DROP TRIGGER fail_second_batch`).Error; err != nil {
		t.Fatalf("drop failing trigger: %v", err)
	}
	f.round(t)
	if archived, current := f.countRows(t, archiveSourceTable), f.countRows(t, hotSourceTable); archived != events+1 || current != 0 {
		t.Fatalf("after the next round: %d archived and %d current rows, want %d and 0", archived, current, events+1)
	}
	if !reflect.DeepEqual(rollups, f.rollups(t)) {
		t.Fatalf("the interrupted move changed rollup rows")
	}
}

// A failed read of main changes nothing: moved rows cannot be told from unreadable ones.
func TestArchiveMoveFailedReadChangesNothing(t *testing.T) {
	f := newArchiveFixture(t, []int64{1}, []int64{1000})
	f.aggregate(t)
	before, _ := f.localEvent(t, 1)
	moveSourceEventToArchive(t, f.source, 1)
	reader := f.scheduler.source
	if err := reader.Close(); err != nil {
		t.Fatalf("close source: %v", err)
	}
	if err := f.scheduler.archiveEvents(context.Background(), reader, time.Now()); err == nil {
		t.Fatalf("archiving with an unreadable source returned no error")
	}
	if after, location := f.localEvent(t, 1); location != hotSourceTable || !reflect.DeepEqual(before, after) {
		t.Fatalf("failed read changed event 1 or moved it to %q", location)
	}
	if got := f.countRows(t, archiveSourceTable); got != 0 {
		t.Fatalf("failed read moved %d rows", got)
	}
}

// Aggregation reads only usage_events, so an archived event stays there until all three rollups have it.
func TestArchivedEventWaitsForAggregation(t *testing.T) {
	f := newArchiveFixture(t, idRange(1, 2), idRange(3, 6))
	f.round(t)
	if got := f.countRows(t, archiveSourceTable); got != 0 {
		t.Fatalf("%d events moved before any aggregation", got)
	}
	f.aggregate(t)
	if requests, _ := f.overviewTotals(t); requests != 6 {
		t.Fatalf("overview counts %d requests after a first copy, want 6", requests)
	}
	rollups := f.rollups(t)
	f.round(t)
	if got := f.countRows(t, archiveSourceTable); got != 4 {
		t.Fatalf("%d events moved after aggregation, want 4", got)
	}
	f.aggregate(t)
	if !reflect.DeepEqual(rollups, f.rollups(t)) {
		t.Fatalf("rollup rows differ after the move")
	}
}

func TestArchivedEventWaitsForTheSlowestPosition(t *testing.T) {
	for _, name := range []entities.UsageAggregationCheckpointName{
		entities.UsageAggregationCheckpointOverview, entities.UsageAggregationCheckpointActivity, entities.UsageAggregationCheckpointLatency,
	} {
		t.Run(string(name), func(t *testing.T) {
			f := newArchiveFixture(t, nil, idRange(1, 3))
			f.aggregate(t)
			setPosition := func(sourceID int64) {
				event, _ := f.localEvent(t, sourceID)
				if err := f.db.Exec(`UPDATE usage_aggregation_checkpoints SET last_aggregated_usage_event_id = ? WHERE name = ?`, event["id"], name).Error; err != nil {
					t.Fatalf("set %s position: %v", name, err)
				}
			}
			setPosition(2)
			f.round(t)
			if _, location := f.localEvent(t, 3); location != hotSourceTable {
				t.Fatalf("event above the %s position moved to %q", name, location)
			}
			if got := f.countRows(t, archiveSourceTable); got != 2 {
				t.Fatalf("%d events at or below the %s position moved, want 2", got, name)
			}
			setPosition(3)
			f.round(t)
			if got := f.countRows(t, archiveSourceTable); got != 3 {
				t.Fatalf("%d events moved after the %s position advanced, want 3", got, name)
			}
		})
	}
}

// Every path that reads an archived event again must find its row: no second copy, no new price, no
// second count.
func TestArchivedEventSurvivesEveryReplay(t *testing.T) {
	const window = 200 * 24 * time.Hour
	for name, replay := range map[string]func(t *testing.T, f archiveFixture){
		"overlap replay": func(t *testing.T, f archiveFixture) {
			f.scheduler.readOverlap = window
			f.round(t)
		},
		"repair lookback": func(t *testing.T, f archiveFixture) {
			if err := f.scheduler.repairInterval(context.Background(), window); err != nil {
				t.Fatalf("repair lookback: %v", err)
			}
		},
		"full reconcile": func(t *testing.T, f archiveFixture) { forceCoworkerReconcile(t, f.db, f.scheduler) },
	} {
		t.Run(name, func(t *testing.T) {
			f := newArchiveFixture(t, []int64{1}, []int64{2, 3})
			f.aggregate(t)
			f.round(t)
			before, _ := f.localEvent(t, 2)
			rollups := f.rollups(t)
			f.cost.set(9999, "final", "rev-2")

			replay(t, f)
			f.aggregate(t)
			f.round(t)
			f.requireMoved(t, 2, before)
			if archived, current := f.countRows(t, archiveSourceTable), f.countRows(t, hotSourceTable); archived != 2 || current != 1 {
				t.Fatalf("after the replay: %d archived and %d current rows, want 2 and 1", archived, current)
			}
			if !reflect.DeepEqual(rollups, f.rollups(t)) {
				t.Fatalf("the replay changed rollup rows")
			}

			// A corrected value in main's archive reaches the local archive and its buckets.
			if _, err := f.source.Exec(`UPDATE usage_events_archive SET input_tokens = 700 WHERE id = 2`); err != nil {
				t.Fatalf("correct tokens on main: %v", err)
			}
			if err := f.db.Exec(`DELETE FROM coworker_sync_state WHERE source_table = ?`, repairStateTable).Error; err != nil {
				t.Fatalf("allow a second repair: %v", err)
			}
			replay(t, f)
			before["input_tokens"] = int64(700)
			f.requireMoved(t, 2, before)
			if requests, tokens := f.overviewTotals(t); requests != 3 || tokens != 900 {
				t.Fatalf("overview after the correction: %d requests and %d input tokens, want 3 and 900", requests, tokens)
			}
		})
	}
}

func TestReconcileRemovesArchivedEventMissingOnMain(t *testing.T) {
	f := newArchiveFixture(t, []int64{1}, []int64{2, 3})
	f.aggregate(t)
	f.round(t)
	if _, err := f.source.Exec(`DELETE FROM usage_events_archive WHERE id = 2`); err != nil {
		t.Fatalf("delete archived event on main: %v", err)
	}
	forceCoworkerReconcile(t, f.db, f.scheduler)
	if row, location := f.localEvent(t, 2); row != nil {
		t.Fatalf("event missing on main is still in %q", location)
	}
	if requests, _ := f.overviewTotals(t); requests != 2 {
		t.Fatalf("overview counts %d requests after the deletion, want 2", requests)
	}
}

// Main restored from a backup can show an archived event as current again.
func TestReconcileReturnsEventThatMainShowsAsCurrentAgain(t *testing.T) {
	f := newArchiveFixture(t, []int64{1}, []int64{2, 3})
	f.aggregate(t)
	f.round(t)
	before, _ := f.localEvent(t, 2)
	rollups := f.rollups(t)
	f.cost.set(9999, "final", "rev-2")
	if _, err := f.source.Exec(`INSERT INTO usage_events SELECT * FROM usage_events_archive WHERE id = 2`); err != nil {
		t.Fatalf("restore event on main: %v", err)
	}
	if _, err := f.source.Exec(`DELETE FROM usage_events_archive WHERE id = 2`); err != nil {
		t.Fatalf("remove restored event from main's archive: %v", err)
	}
	forceCoworkerReconcile(t, f.db, f.scheduler)
	f.aggregate(t)
	f.round(t)
	after, location := f.localEvent(t, 2)
	if location != hotSourceTable {
		t.Fatalf("event is in %q, want usage_events", location)
	}
	before["source_table"] = hotSourceTable
	if !reflect.DeepEqual(before, after) {
		t.Fatalf("returning the event changed its row")
	}
	if !reflect.DeepEqual(rollups, f.rollups(t)) {
		t.Fatalf("returning the event changed rollup rows")
	}
}

// An older build can leave one event in both tables. That row stays as it is and does not stop the others.
func TestArchiveMoveSkipsEventStoredInBothTables(t *testing.T) {
	f := newArchiveFixture(t, nil, idRange(1, 3))
	f.aggregate(t)
	columns := entities.UsageEventStorageColumns
	if err := f.db.Exec(fmt.Sprintf(`INSERT INTO usage_events_archive (%[1]s) SELECT %[1]s FROM usage_events WHERE source_event_id = 1`, columns)).Error; err != nil {
		t.Fatalf("store event 1 twice: %v", err)
	}
	if duplicates, err := repository.PrepareCoworkerEventLocations(context.Background(), f.db); err != nil || duplicates != 1 {
		t.Fatalf("duplicate count = %d (%v), want 1", duplicates, err)
	}
	f.round(t)
	if archived, current := f.countRows(t, archiveSourceTable), f.countRows(t, hotSourceTable); archived != 3 || current != 1 {
		t.Fatalf("%d archived and %d current rows, want 3 and 1", archived, current)
	}
	if f.scheduler.archiveMoveDue {
		t.Fatalf("a row that cannot move keeps the scan for waiting rows active")
	}
}

// The cursor anchor can be an archived event; a different event under its id must still stop the sync.
func TestContinuityProbeReadsArchivedAnchor(t *testing.T) {
	f := newArchiveFixture(t, []int64{1}, []int64{2})
	f.aggregate(t)
	f.round(t)
	if _, err := f.source.Exec(`UPDATE usage_events_archive SET request_id = 'another-event' WHERE id = 2`); err != nil {
		t.Fatalf("change anchor identity: %v", err)
	}
	if err := f.scheduler.verifySourceContinuity(context.Background(), f.scheduler.source); !errors.Is(err, ErrContinuityLost) {
		t.Fatalf("probe over an archived anchor = %v, want ErrContinuityLost", err)
	}
}
