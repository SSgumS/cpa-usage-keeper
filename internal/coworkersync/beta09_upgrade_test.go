package coworkersync

import (
	"cmp"
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"
	"time"

	"cpa-usage-keeper/internal/config"
	"cpa-usage-keeper/internal/repository"
	repodto "cpa-usage-keeper/internal/repository/dto"
	"gorm.io/gorm"
)

// The fixture is written by the beta09 release code (tag v2.2.3-coworker-beta09). This test
// opens a copy of it with the new code and requires that event ids, costs, rollups, sessions and
// sync state are unchanged, that archived events only change table, and that the round does not
// re-import or reconcile the events.
const beta09UpgradeDirEnv = "BETA09_UPGRADE_DIR"

func copyBeta09Fixture(t *testing.T, sourceDir, name string) string {
	t.Helper()
	target := filepath.Join(t.TempDir(), name)
	data, err := os.ReadFile(filepath.Join(sourceDir, name))
	if err != nil {
		t.Fatalf("read fixture %s: %v", name, err)
	}
	if err := os.WriteFile(target, data, 0o600); err != nil {
		t.Fatalf("copy fixture %s: %v", name, err)
	}
	return target
}

func upgradeDumpTable(t *testing.T, db *gorm.DB, table string) []map[string]any {
	t.Helper()
	rows, err := db.Raw("SELECT * FROM " + table + " ORDER BY rowid").Rows()
	if err != nil {
		t.Fatalf("dump %s: %v", table, err)
	}
	defer rows.Close()
	columns, err := rows.Columns()
	if err != nil {
		t.Fatalf("columns %s: %v", table, err)
	}
	var out []map[string]any
	for rows.Next() {
		values := make([]any, len(columns))
		pointers := make([]any, len(columns))
		for i := range values {
			pointers[i] = &values[i]
		}
		if err := rows.Scan(pointers...); err != nil {
			t.Fatalf("scan %s: %v", table, err)
		}
		row := make(map[string]any, len(columns))
		for i, column := range columns {
			switch typed := values[i].(type) {
			case []byte:
				row[column] = string(typed)
			case time.Time:
				row[column] = typed.UTC().Format(time.RFC3339Nano)
			default:
				row[column] = typed
			}
		}
		out = append(out, row)
	}
	if err := rows.Err(); err != nil {
		t.Fatalf("iterate %s: %v", table, err)
	}
	return out
}

// jsonRoundTrip makes numbers comparable with the decoded fixture.
func jsonRoundTrip(t *testing.T, value any) any {
	t.Helper()
	data, err := json.Marshal(value)
	if err != nil {
		t.Fatalf("encode value: %v", err)
	}
	var decoded any
	if err := json.Unmarshal(data, &decoded); err != nil {
		t.Fatalf("decode value: %v", err)
	}
	return decoded
}

func TestBeta09UpgradeKeepsEventsRollupsSessionsAndSyncState(t *testing.T) {
	sourceDir := strings.TrimSpace(os.Getenv(beta09UpgradeDirEnv))
	if sourceDir == "" {
		t.Skipf("%s not set: the beta09 fixture was not built", beta09UpgradeDirEnv)
	}
	expectedData, err := os.ReadFile(filepath.Join(sourceDir, "beta09-expected.json"))
	if err != nil {
		t.Fatalf("read beta09 expectations: %v", err)
	}
	var expected map[string]any
	if err := json.Unmarshal(expectedData, &expected); err != nil {
		t.Fatalf("decode beta09 expectations: %v", err)
	}

	mainPath := copyBeta09Fixture(t, sourceDir, "main.db")
	coworkerPath := copyBeta09Fixture(t, sourceDir, "coworker-beta09.db")
	db, err := repository.OpenDatabase(config.Config{SQLitePath: coworkerPath})
	if err != nil {
		t.Fatalf("open beta09 database with the new code: %v", err)
	}
	ctx := context.Background()

	assertSame := func(stage, table string, want any, rows []map[string]any) {
		t.Helper()
		if got := jsonRoundTrip(t, rows); !reflect.DeepEqual(want, got) {
			t.Fatalf("%s: %s changed", stage, table)
		}
	}
	assertSame("after open", "usage_events", expected["usage_events"], upgradeDumpTable(t, db, "usage_events"))
	assertSame("after open", "usage_overview_hourly_stats", expected["usage_overview_hourly_stats"], upgradeDumpTable(t, db, "usage_overview_hourly_stats"))

	sessionsWithArchive := func() any {
		page, err := repository.ListUsageSessionsWithFilter(db, repodto.UsageSessionQuery{
			StartTime: time.Date(2026, 12, 18, 12, 0, 0, 0, time.UTC), EndTime: time.Date(2026, 12, 21, 13, 0, 0, 0, time.UTC),
			IncludeArchive: true,
		})
		if err != nil {
			t.Fatalf("sessions after open: %v", err)
		}
		return jsonRoundTrip(t, page)
	}
	if got := sessionsWithArchive(); !reflect.DeepEqual(expected["sessions"], got) {
		t.Fatalf("after open: sessions changed")
	}

	reader, err := OpenSourceReadOnly(mainPath)
	if err != nil {
		t.Fatalf("open main copy: %v", err)
	}
	defer reader.Close()
	scheduler := NewScheduler(reader, db, &fakeCost{cost: 4200, status: "final", revision: "rev-1"}, &recordingCommitter{}, SchedulerOptions{
		Interval: time.Minute, ReadOverlap: 30 * time.Minute, StaleAfter: 15 * time.Minute, PageSize: 5, WorkDir: t.TempDir(),
	})
	needsBefore, err := scheduler.state.NeedsReconcile()
	if err != nil {
		t.Fatalf("read reconcile state: %v", err)
	}
	if needsBefore {
		t.Fatalf("beta09 database reports a pending reconcile; the upgrade would re-import events")
	}

	// The production round: startup check, event lanes, then the mirror stage.
	if err := scheduler.runRoundStages(ctx); err != nil {
		t.Fatalf("first round on the upgraded database: %v", err)
	}
	needsAfter, err := scheduler.state.NeedsReconcile()
	if err != nil {
		t.Fatalf("read reconcile state after round: %v", err)
	}
	if needsAfter {
		t.Fatalf("first round left a pending reconcile")
	}
	// beta09 had counted every event already, so the first round moves the labelled ones.
	current, archived := upgradeDumpTable(t, db, hotSourceTable), upgradeDumpTable(t, db, archiveSourceTable)
	if len(archived) == 0 {
		t.Fatalf("first round moved no archived event")
	}
	for _, row := range archived {
		if row["source_table"] != archiveSourceTable {
			t.Fatalf("first round moved an event with label %v", row["source_table"])
		}
	}
	events := append(current, archived...)
	slices.SortFunc(events, func(a, b map[string]any) int { return cmp.Compare(a["id"].(int64), b["id"].(int64)) })
	assertSame("after round", "events of both tables", expected["usage_events"], events)
	assertSame("after round", "usage_overview_hourly_stats", expected["usage_overview_hourly_stats"], upgradeDumpTable(t, db, "usage_overview_hourly_stats"))
	if got := sessionsWithArchive(); !reflect.DeepEqual(expected["sessions"], got) {
		t.Fatalf("after round: sessions changed")
	}

	wantState := expected["coworker_sync_state"].([]any)
	gotState := jsonRoundTrip(t, upgradeDumpTable(t, db, "coworker_sync_state")).([]any)
	for _, want := range wantState {
		if !containsSyncStateRow(gotState, want) {
			t.Fatalf("sync state row from beta09 is missing or changed: %v", want)
		}
	}
	if err := scheduler.LastError(); err != "" {
		t.Fatalf("round reported an error: %s", err)
	}
}

// containsSyncStateRow compares every column except the time columns, which the round advances.
func containsSyncStateRow(rows []any, want any) bool {
	wantRow := want.(map[string]any)
	for _, candidate := range rows {
		row := candidate.(map[string]any)
		match := true
		for column, value := range wantRow {
			if strings.HasSuffix(column, "_at") || strings.HasSuffix(column, "_time") {
				continue
			}
			if !reflect.DeepEqual(row[column], value) {
				match = false
				break
			}
		}
		if match {
			return true
		}
	}
	return false
}
