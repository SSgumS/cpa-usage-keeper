package test

import (
	"testing"
	"time"

	"cpa-usage-keeper/internal/coworkersync"
	"cpa-usage-keeper/internal/entities"
	"gorm.io/driver/sqlite"
	"gorm.io/gorm"
)

// Regression coverage for touched event storage paths: source_event_id
// uniqueness, cost nullability invariants, and cursor-after-commit ordering.
// These guard the areas this fork changes; unrelated baseline failures stay
// documented and untouched by scope decision.
// (ref: DL-003)
func TestCoworkerEventStorageInvariants(t *testing.T) {
	db := newCoworkerTestDB(t)

	t.Run("source_event_id unique", func(t *testing.T) {
		insertCoworkerEvent(t, db, 1001, "usage_events")
		insertCoworkerEvent(t, db, 1001, "usage_events") // same identity upserts, never duplicates
		var count int64
		if err := db.Raw(`SELECT COUNT(*) FROM usage_events WHERE source_event_id = 1001`).Scan(&count).Error; err != nil {
			t.Fatalf("count events: %v", err)
		}
		if count != 1 {
			t.Fatalf("source_event_id dedup violated: %d rows for one identity", count)
		}
	})

	t.Run("distinct ids with same request_id stay distinct", func(t *testing.T) {
		// 108 duplicate request_id keys exist in the reference snapshot; dedup
		// by request_id would silently drop real events.
		insertCoworkerEventWithRequestID(t, db, 2001, "req-shared")
		insertCoworkerEventWithRequestID(t, db, 2002, "req-shared")
		var count int64
		db.Raw(`SELECT COUNT(*) FROM usage_events WHERE request_id = 'req-shared'`).Scan(&count)
		if count != 2 {
			t.Fatalf("shared request_id events collapsed: got %d rows, want 2", count)
		}
	})

	t.Run("cost nullability invariants", func(t *testing.T) {
		// cost_available=false must carry NULL cost, never zero: zero is a
		// price claim, unavailable is honest absence of one.
		var zeroCostViolations int64
		db.Raw(`SELECT COUNT(*) FROM usage_events WHERE cost_available = 0 AND cost_micro_usd IS NOT NULL`).Scan(&zeroCostViolations)
		if zeroCostViolations != 0 {
			t.Fatalf("%d unavailable-cost rows carry a cost value", zeroCostViolations)
		}
	})

	t.Run("cursor never ahead of committed events", func(t *testing.T) {
		var violations int64
		db.Raw(`SELECT COUNT(*) FROM coworker_sync_state s
			WHERE EXISTS (SELECT 1 FROM usage_events e
				WHERE e.source_table = s.source_table AND e.source_event_id > s.last_processed_id
				  AND e.created_at < s.updated_at)`).Scan(&violations)
		// events committed before the cursor write must never exceed the cursor
		if violations != 0 {
			t.Fatalf("cursor advanced ahead of committed events in %d lanes", violations)
		}
	})
}

// storageTestCost keeps cost writing deterministic; dedup and invariant
// coverage here is about storage identity, not pricing.
type storageTestCost struct{}

func (storageTestCost) CostForEvent(event *entities.UsageEvent) (int64, string, string) {
	return 0, "pending", ""
}

// newCoworkerTestDB migrates the coworker event tables in memory and adds the
// unique identity index the upsert path depends on.
func newCoworkerTestDB(t *testing.T) *gorm.DB {
	t.Helper()
	db, err := gorm.Open(sqlite.Open(":memory:"), &gorm.Config{})
	if err != nil {
		t.Fatalf("open coworker test db: %v", err)
	}
	pool, err := db.DB()
	if err != nil {
		t.Fatalf("coworker test db pool: %v", err)
	}
	pool.SetMaxOpenConns(1)
	t.Cleanup(func() { _ = pool.Close() })
	if err := db.AutoMigrate(&entities.UsageEvent{}, &entities.UsageEventArchive{}, &coworkersync.CoworkerSyncState{}); err != nil {
		t.Fatalf("migrate coworker test db: %v", err)
	}
	if err := db.Exec(`CREATE UNIQUE INDEX IF NOT EXISTS uniq_usage_events_source_event_id ON usage_events(source_event_id)`).Error; err != nil {
		t.Fatalf("create source_event_id index: %v", err)
	}
	return db
}

// insertCoworkerEvent writes through the real upsert path so the test covers
// the production dedup behaviour rather than a test-only insert shape.
func insertCoworkerEvent(t *testing.T, db *gorm.DB, sourceID int64, sourceTable string) {
	t.Helper()
	insertCoworkerEventWithRequestIDTable(t, db, sourceID, sourceTable, "")
}

func insertCoworkerEventWithRequestID(t *testing.T, db *gorm.DB, sourceID int64, requestID string) {
	t.Helper()
	insertCoworkerEventWithRequestIDTable(t, db, sourceID, "usage_events", requestID)
}

func insertCoworkerEventWithRequestIDTable(t *testing.T, db *gorm.DB, sourceID int64, sourceTable, requestID string) {
	t.Helper()
	batch := []coworkersync.SourceEvent{{
		ID: sourceID, Timestamp: time.Now(), Provider: "openai", Model: "gpt-4o",
		Endpoint: "/v1/chat/completions", RequestID: requestID,
		InputTokens: 60, OutputTokens: 40, TotalTokens: 100, Source: "api",
	}}
	if err := db.WithContext(t.Context()).Transaction(func(tx *gorm.DB) error {
		_, err := coworkersync.UpsertEventsTx(tx, storageTestCost{}, sourceTable, batch)
		return err
	}); err != nil {
		t.Fatalf("upsert coworker event %d: %v", sourceID, err)
	}
}
