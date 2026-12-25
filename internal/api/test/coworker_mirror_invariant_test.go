package test

import (
	"context"
	"fmt"
	"net/http"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"cpa-usage-keeper/internal/config"
	"cpa-usage-keeper/internal/coworkersync"
	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/poller"
	"cpa-usage-keeper/internal/repository"
	"gorm.io/gorm"
)

// mirrorCopiedTables are the coworker tables copied from main. After the first copy,
// no row of these tables may be written again while main is unchanged.
var mirrorCopiedTables = []string{"usage_events", "cpa_api_keys", "usage_identities", "error_events", "quota_cycles", "quota_percent_segments"}

// mirrorDerivedColumns are the only columns of copied tables a coworker may rewrite:
// quota totals and flags that its own aggregation recomputes from copied events.
// quota_percent_segments transition_* columns are exempt as well (see mirrorColumnExempt).
var mirrorDerivedColumns = map[string][]string{
	"quota_cycles": {
		"requests", "successful_requests", "failed_requests", "input_tokens", "output_tokens",
		"reasoning_tokens", "cache_read_tokens", "cache_creation_tokens", "total_tokens",
		"unavailable_cost_count", "cost_usd", "usage_ready", "cost_stale", "dirty", "dirty_version",
	},
}

type mirrorInvariantCost struct{}

func (mirrorInvariantCost) CostForEvent(event *entities.UsageEvent) (int64, string, string) {
	return 1000, "final", "invariant-revision"
}

type mirrorWriteCount struct {
	Tbl    string
	Writes int64
}

func mirrorColumnExempt(table, column string) bool {
	if table == "quota_percent_segments" && strings.HasPrefix(column, "transition_") {
		return true
	}
	for _, derived := range mirrorDerivedColumns[table] {
		if derived == column {
			return true
		}
	}
	return false
}

func mustMirrorExec(t *testing.T, db *gorm.DB, statement string, args ...any) {
	t.Helper()
	if err := db.Exec(statement, args...).Error; err != nil {
		t.Fatalf("exec %q: %v", statement, err)
	}
}

// installMirrorWriteProbe counts inserts, deletes and non-derived updates on every copied table.
func installMirrorWriteProbe(t *testing.T, db *gorm.DB) {
	t.Helper()
	mustMirrorExec(t, db, `CREATE TABLE mirror_write_probe (tbl TEXT PRIMARY KEY, writes INTEGER NOT NULL)`)
	for _, table := range mirrorCopiedTables {
		mustMirrorExec(t, db, `INSERT INTO mirror_write_probe (tbl, writes) VALUES (?, 0)`, table)
		bump := fmt.Sprintf(`BEGIN UPDATE mirror_write_probe SET writes = writes + 1 WHERE tbl = '%s'; END`, table)
		mustMirrorExec(t, db, fmt.Sprintf(`CREATE TRIGGER mirror_probe_%s_insert AFTER INSERT ON "%s" %s`, table, table, bump))
		mustMirrorExec(t, db, fmt.Sprintf(`CREATE TRIGGER mirror_probe_%s_delete AFTER DELETE ON "%s" %s`, table, table, bump))

		var columns []string
		if err := db.Raw(`SELECT name FROM pragma_table_info(?)`, table).Scan(&columns).Error; err != nil {
			t.Fatalf("list columns of %s: %v", table, err)
		}
		var watched []string
		for _, column := range columns {
			if !mirrorColumnExempt(table, column) {
				watched = append(watched, `"`+column+`"`)
			}
		}
		if len(watched) > 0 {
			mustMirrorExec(t, db, fmt.Sprintf(`CREATE TRIGGER mirror_probe_%s_update AFTER UPDATE OF %s ON "%s" %s`,
				table, strings.Join(watched, ", "), table, bump))
		}
	}
}

func assertMirrorWrites(t *testing.T, db *gorm.DB, phase string) {
	t.Helper()
	var writes []mirrorWriteCount
	if err := db.Raw(`SELECT tbl, writes FROM mirror_write_probe WHERE writes > 0 ORDER BY tbl`).Scan(&writes).Error; err != nil {
		t.Fatalf("read write probe: %v", err)
	}
	for _, write := range writes {
		t.Errorf("%s: %d writes to copied table %s", phase, write.Writes, write.Tbl)
	}
}

func seedMirrorInvariantMain(t *testing.T, path string) {
	t.Helper()
	mainDB, err := repository.OpenDatabase(config.Config{SQLitePath: path})
	if err != nil {
		t.Fatalf("open main database: %v", err)
	}
	sqlDB, err := mainDB.DB()
	if err != nil {
		t.Fatalf("main sql handle: %v", err)
	}
	t.Cleanup(func() { _ = sqlDB.Close() })

	now := time.Now().UTC()
	periodEnd := now.AddDate(0, -1, 0)
	var events []entities.UsageEvent
	for id := int64(1); id <= 3; id++ {
		events = append(events, entities.UsageEvent{
			ID: id, Timestamp: now.Add(-time.Duration(id) * time.Hour), APIGroupKey: "invariant-key",
			Model: "gpt-invariant", ResponseModel: "gpt-invariant", Provider: "codex", Endpoint: "/v1/responses",
			AuthType: "api_key", RequestID: fmt.Sprintf("req-invariant-%d", id), SessionID: "sess-invariant",
			AuthIndex: "idx-1", InputTokens: 10, OutputTokens: 5, TotalTokens: 15,
		})
	}
	identities := []entities.UsageIdentity{
		{
			ID: 1, AuthType: entities.UsageIdentityAuthTypeCredential, Identity: "auth-1", Name: "Due", Type: "codex",
			SubscriptionBillingAutoRenew:     ptrOf(true),
			SubscriptionBillingInterval:      ptrOf("month"),
			SubscriptionBillingIntervalCount: ptrOf(1),
			SubscriptionBillingAnchorDay:     ptrOf(periodEnd.Day()),
			SubscriptionBillingPeriodEnd:     &periodEnd,
		},
		{ID: 2, AuthType: entities.UsageIdentityAuthTypeCredential, Identity: "auth-2", Name: "Plain", Type: "codex"},
	}
	cycle := entities.QuotaCycle{
		ID: 1, Provider: "codex", AuthIndex: "idx-1", QuotaKey: "primary", WindowSeconds: 18000,
		ResetAtSource: entities.QuotaResetAtSourceAbsolute, WindowStartedAt: now.Add(-time.Hour),
		ResetAt: now.Add(4 * time.Hour), FirstObservedAt: now.Add(-time.Hour), LastObservedAt: now,
		BoundaryVersion: 1, CreatedAt: now, UpdatedAt: now,
	}
	segment := entities.QuotaPercentSegment{
		ID: 1, CycleID: 1, RemainingPercent: 90, FirstObservedAt: now.Add(-time.Hour), LastObservedAt: now,
		ObservationCount: 1, CreatedAt: now, UpdatedAt: now,
	}
	errorEvent := entities.ErrorEvent{
		ID: 1, Timestamp: now, ReceivedAt: now, Provider: "codex", Model: "gpt-invariant", AuthID: "auth-1",
		AuthIndex: "idx-1", StatusCode: 429, Body: "rate limited", Retryable: true, AuthStatus: "active",
	}
	key := entities.CPAAPIKey{ID: 1, APIKey: "sk-cpa-invariant", DisplayKey: "sk-...ant"}
	for _, row := range []any{&events, &identities, &cycle, &segment, &errorEvent, &key} {
		if err := mainDB.Create(row).Error; err != nil {
			t.Fatalf("seed main %T: %v", row, err)
		}
	}
}

func aggregateMirror(t *testing.T, runner *poller.UsageAggregationRunner) {
	t.Helper()
	if _, err := runner.RunOnce(context.Background()); err != nil {
		t.Fatalf("aggregation run: %v", err)
	}
}

func sweepAdminGETs(t *testing.T, engine http.Handler, routes []string, admin *http.Cookie) {
	t.Helper()
	sortVariants := []string{"", "priority", "total_requests", "total_tokens", "last_used_at", "subscription_period_end"}
	for _, route := range routes {
		for _, sortVariant := range sortVariants {
			path := route
			if sortVariant != "" {
				path += "?sort=" + sortVariant
			}
			mirrorRequest(t, engine, http.MethodGet, path, admin)
		}
	}
}

// TestCoworkerMirrorWritesNoCopiedRowsAcrossReadsAndRounds drives every admin GET of a coworker
// install over a database holding main's quota history, overdue auto-renew identity, keys and error
// events, and counts writes to copied tables between sync and aggregation phases.
func TestCoworkerMirrorWritesNoCopiedRowsAcrossReadsAndRounds(t *testing.T) {
	harness, engine := newMirrorAdminHarness(t)
	admin := adminLoginCookieFor(t, harness.router)

	mainPath := filepath.Join(t.TempDir(), "main.db")
	seedMirrorInvariantMain(t, mainPath)
	reader, err := coworkersync.OpenSourceReadOnly(mainPath)
	if err != nil {
		t.Fatalf("open source read-only: %v", err)
	}
	t.Cleanup(func() { _ = reader.Close() })

	runner := poller.NewUsageAggregationRunnerWithOptions(harness.db, poller.UsageAggregationRunnerOptions{
		DisableIdentityStatistics: true,
		ReadOnlyMirror:            true,
	})
	scheduler := coworkersync.NewScheduler(reader, harness.db, mirrorInvariantCost{}, runner, coworkersync.SchedulerOptions{
		Interval:    time.Hour,
		ReadOverlap: 30 * time.Minute,
		StaleAfter:  15 * time.Minute,
		PageSize:    100,
		WorkDir:     t.TempDir(),
	})
	t.Cleanup(func() { _ = scheduler.Close() })

	if err := scheduler.RunRound(context.Background()); err != nil {
		t.Fatalf("round 1: %v", err)
	}
	aggregateMirror(t, runner)
	installMirrorWriteProbe(t, harness.db)

	var adminGETs []string
	for _, route := range engine.Routes() {
		if route.Method != http.MethodGet || routesOutsideAdmin[route.Method+" "+route.Path] || strings.HasPrefix(route.Path, "/api/v1/coworker/") {
			continue
		}
		// The live stream never ends on its own and writes nothing.
		if route.Path == "/api/v1/usage/events/live" {
			continue
		}
		adminGETs = append(adminGETs, route.Path)
	}
	sweepAdminGETs(t, engine, adminGETs, admin)
	assertMirrorWrites(t, harness.db, "admin GET sweep")

	aggregateMirror(t, runner)
	assertMirrorWrites(t, harness.db, "aggregation after sweep")

	if err := scheduler.RunRound(context.Background()); err != nil {
		t.Fatalf("round 2: %v", err)
	}
	assertMirrorWrites(t, harness.db, "round 2 with main unchanged")
}
