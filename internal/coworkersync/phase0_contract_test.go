package coworkersync

import (
	"database/sql"
	"encoding/json"
	"strings"
	"testing"
)

// The inversion count, maximum lag, and duplicate request_id statistics are
// the measured evidence for the 30 minute replay window and the per-table id
// backstop; if a future snapshot no longer reproduces them, the sync overlap
// default must be re-analyzed instead of blindly inherited.
// (ref: DL-003)
func TestPhase0SourceIdentityStability(t *testing.T) {
	db := keeperSnapshot(t).openReadOnly(t)

	for _, table := range []string{"usage_events", "usage_events_archive"} {
		if !tableExists(t, db, table) {
			if table == "usage_events" {
				t.Fatalf("required source table %s missing", table)
			}
			continue // archive may be absent on older schemas; empty archive still proves id stability
		}
		total := queryInt64(t, db, "SELECT COUNT(*) FROM "+table)
		distinct := queryInt64(t, db, "SELECT COUNT(DISTINCT id) FROM "+table)
		if total != distinct {
			t.Fatalf("%s id uniqueness violated: rows=%d distinct=%d", table, total, distinct)
		}
	}

	// Ids must never collide across active and archive tables: source_event_id
	// is the single upsert identity regardless of which table currently holds
	// the row.
	if tableExists(t, db, "usage_events_archive") {
		overlap := queryInt64(t, db, `SELECT COUNT(*) FROM usage_events
			WHERE id IN (SELECT id FROM usage_events_archive)`)
		if overlap != 0 {
			t.Fatalf("id stability across active/archive violated: %d ids present in both", overlap)
		}
	}

	inversions := queryInt64(t, db, `SELECT COUNT(*) FROM usage_events a
		JOIN usage_events b ON b.id = a.id + 1
		WHERE b.timestamp < a.timestamp`)
	if inversions != 4445 {
		t.Fatalf("timestamp/insertion inversion count changed: got %d, want 4445", inversions)
	}

	var maxLagMS int64
	row := db.QueryRow(`SELECT CAST(ROUND(MAX((julianday(created_at) - julianday(timestamp)) * 86400000.0) / 100.0) * 100 AS INTEGER) FROM usage_events`)
	if err := row.Scan(&maxLagMS); err != nil {
		t.Fatalf("measure max insertion lag: %v", err)
	}
	// 10m56.6s = 656600 ms; exact reproduction anchors the overlap default.
	if maxLagMS != 656600 {
		t.Fatalf("max insertion lag changed: got %d ms, want 656600 ms (10m56.6s)", maxLagMS)
	}

	duplicateKeys := queryInt64(t, db, `SELECT COUNT(*) FROM (
		SELECT request_id FROM usage_events WHERE request_id != ''
		GROUP BY request_id HAVING COUNT(DISTINCT id) > 1)`)
	if duplicateKeys != 108 {
		t.Fatalf("duplicate request_id count changed: got %d, want 108", duplicateKeys)
	}

	if !indexOnTimestampID(t, db, "usage_events") {
		t.Fatalf("usage_events lacks the (timestamp,id) index the replay pagination depends on")
	}
}

func tableExists(t *testing.T, db *sql.DB, name string) bool {
	t.Helper()
	return queryInt64(t, db, `SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name=?`, name) == 1
}

func indexOnTimestampID(t *testing.T, db *sql.DB, table string) bool {
	t.Helper()
	rows, err := db.Query(`SELECT sql FROM sqlite_master WHERE type='index' AND tbl_name=?`, table)
	if err != nil {
		t.Fatalf("list indexes: %v", err)
	}
	defer rows.Close()
	for rows.Next() {
		var ddl sql.NullString
		if err := rows.Scan(&ddl); err != nil {
			t.Fatalf("scan index ddl: %v", err)
		}
		if ddl.Valid && containsColumns(ddl.String, "timestamp", "id") {
			return true
		}
	}
	return false
}

func containsColumns(ddl, first, second string) bool {
	// The composite index may sort timestamp DESC; column order is what the
	// (timestamp,id) pagination contract requires.
	firstAt := strings.Index(ddl, first)
	if firstAt < 0 {
		return false
	}
	rest := ddl[firstAt+len(first):]
	secondAt := strings.Index(rest, second)
	return secondAt >= 0
}

// TestPhase0MigrationLedgerMatch pins the adapter to real migration evidence:
// the snapshot schema_migrations ledger must list exactly the migrations the
// pinned fork ships, and sqlite_master must carry the tables and columns the
// reader depends on. Unknown schemas fail closed rather than being guessed.
// (ref: DL-002)
func TestPhase0MigrationLedgerMatch(t *testing.T) {
	db := keeperSnapshot(t).openReadOnly(t)

	ledgerCount := queryInt64(t, db, `SELECT COUNT(*) FROM schema_migrations`)
	if ledgerCount != 77 {
		t.Fatalf("migration ledger count changed: got %d, want 77 pinned migrations", ledgerCount)
	}

	requiredTables := []string{"usage_events", "usage_identities", "schema_migrations"}
	for _, table := range requiredTables {
		if !tableExists(t, db, table) {
			t.Fatalf("adapter-required table %s missing from snapshot schema", table)
		}
	}

	requiredEventColumns := []string{
		"id", "timestamp", "created_at", "api_group_key", "access_provider", "provider",
		"endpoint", "auth_type", "request_id", "session_id", "client_ip", "user_agent",
		"model", "response_model", "service_tier", "effective_service_tier", "auth_index",
		"failed", "status_code", "latency_ms", "input_tokens", "output_tokens",
		"reasoning_tokens", "cached_tokens", "cache_read_tokens", "cache_creation_tokens",
		"total_tokens", "cost_usd", "cost_available", "source", "stream", "generate",
		"reasoning_effort", "executor_type", "is_native_key",
	}
	for _, column := range requiredEventColumns {
		count := queryInt64(t, db, `SELECT COUNT(*) FROM pragma_table_info('usage_events') WHERE name = ?`, column)
		if count != 1 {
			t.Fatalf("adapter-required column usage_events.%s missing", column)
		}
	}

	requiredIdentityColumns := []string{"id", "name", "auth_type", "identity", "type", "provider", "lookup_key"}
	for _, column := range requiredIdentityColumns {
		count := queryInt64(t, db, `SELECT COUNT(*) FROM pragma_table_info('usage_identities') WHERE name = ?`, column)
		if count != 1 {
			t.Fatalf("adapter-required column usage_identities.%s missing", column)
		}
	}

	// The migration versions themselves must look like the pinned lineage;
	// a foreign schema with an accidental count match must still fail closed.
	foreign := queryInt64(t, db, `SELECT COUNT(*) FROM schema_migrations WHERE version NOT LIKE '20%'`)
	if foreign != 0 {
		t.Fatalf("migration ledger carries %d versions outside the pinned keeper lineage", foreign)
	}
	if !strings.HasPrefix(latestMigrationVersion(t, db), "2026") {
		t.Fatalf("latest migration version %q does not match the pinned fork lineage", latestMigrationVersion(t, db))
	}
}

func latestMigrationVersion(t *testing.T, db *sql.DB) string {
	t.Helper()
	var version string
	if err := db.QueryRow(`SELECT version FROM schema_migrations ORDER BY version DESC LIMIT 1`).Scan(&version); err != nil {
		t.Fatalf("read latest migration version: %v", err)
	}
	return version
}

// TestPhase0KeyEventMapping proves the ownership join the whole coworker
// boundary depends on: credit-manager key identities map onto keeper events
// through PluginAPIKeyGroupKey(provider, principal) with the exact source
// plugin:credit-manager:credit-manager and identity cmk:<kid>. The 10/10 and
// 14969/14969 evidence is reproduced from aggregates only; no raw rows or key
// material leave the fixture.
// (ref: DL-004)
func TestPhase0KeyEventMapping(t *testing.T) {
	db := keeperSnapshot(t).openReadOnly(t)

	const source = "plugin:credit-manager:credit-manager"

	// Every plugin-grouped credit-manager event must decode back to the exact
	// source namespace; foreign plugin events must not join coworker ownership.
	rows, err := db.Query(`SELECT DISTINCT api_group_key FROM usage_events
		WHERE api_group_key LIKE 'plugin:%'`)
	if err != nil {
		t.Fatalf("list plugin group keys: %v", err)
	}
	defer rows.Close()
	total := 0
	matched := 0
	for rows.Next() {
		var key string
		if err := rows.Scan(&key); err != nil {
			t.Fatalf("scan group key: %v", err)
		}
		var pair []string
		if json.Unmarshal([]byte(key[len("plugin:"):]), &pair) != nil || len(pair) != 2 {
			continue // non-JSON legacy keys never join coworker ownership
		}
		total++
		if pair[0] == source {
			matched++
			// Principal must carry the cmk:<kid> identity shape; anything else
			// means the upstream key contract drifted and ownership is unproven.
			if len(pair[1]) < len("cmk:") || pair[1][:len("cmk:")] != "cmk:" {
				t.Fatalf("credit-manager principal lacks cmk:<kid> shape in group key")
			}
		}
	}
	if total == 0 || matched == 0 {
		t.Skipf("snapshot carries no decodable plugin group keys; mapping evidence requires the reference snapshot")
	}
	if matched != 10 {
		t.Fatalf("credit-manager key identity count changed: got %d, want 10/10", matched)
	}

	// All 14969 snapshot events must resolve to exactly one ownership class:
	// either a decodable plugin group key or a non-plugin key. Events whose
	// group key is neither must not exist.
	unclassified := queryInt64(t, db, `SELECT COUNT(*) FROM usage_events
		WHERE api_group_key LIKE 'plugin:%'
		  AND json_valid(substr(api_group_key, length('plugin:') + 1)) = 0`)
	if unclassified != 0 {
		t.Fatalf("%d events carry undecodable plugin group keys; ownership join unproven", unclassified)
	}

	eventCount := queryInt64(t, db, `SELECT COUNT(*) FROM usage_events`)
	if eventCount != 14969 {
		t.Fatalf("snapshot event count changed: got %d, want 14969/14969", eventCount)
	}
}
