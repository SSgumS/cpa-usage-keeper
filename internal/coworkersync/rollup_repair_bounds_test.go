package coworkersync

import (
	"testing"
	"time"

	"cpa-usage-keeper/internal/entities"
	"gorm.io/gorm"
)

// Regression: phantom rows stream in bounded keyset pages instead of loading as one list.
func TestForEachPhantomPageStreamsBoundedPages(t *testing.T) {
	db := openTestCoworkerDB(t)
	base := time.Date(2026, 12, 18, 10, 0, 0, 0, time.UTC)
	const phantoms = 1200
	rows := make([]entities.UsageEvent, 0, phantoms)
	for i := 0; i < phantoms; i++ {
		sourceID := int64(i + 1)
		rows = append(rows, entities.UsageEvent{
			SourceEventID: &sourceID,
			SourceTable:   "usage_events",
			EventKey:      "phantom-" + time.Duration(i).String(),
			Timestamp:     base.Add(time.Duration(i) * time.Second),
		})
	}
	if err := db.CreateInBatches(rows, 200).Error; err != nil {
		t.Fatalf("seed phantom rows: %v", err)
	}

	var pageSizes []int
	total := 0
	err := db.Transaction(func(tx *gorm.DB) error {
		if err := tx.Exec(`CREATE TEMP TABLE reconcile_staged_ids (id INTEGER PRIMARY KEY)`).Error; err != nil {
			return err
		}
		defer tx.Exec(`DROP TABLE reconcile_staged_ids`)
		return forEachPhantomPage(tx, "usage_events", "usage_events", func(page []entities.UsageEvent) error {
			pageSizes = append(pageSizes, len(page))
			total += len(page)
			return nil
		})
	})
	if err != nil {
		t.Fatalf("stream phantom pages: %v", err)
	}
	if total != phantoms {
		t.Fatalf("streamed %d phantom rows, want %d", total, phantoms)
	}
	if len(pageSizes) < 2 {
		t.Fatalf("phantoms arrived in %d page(s), want multiple bounded pages", len(pageSizes))
	}
	for _, size := range pageSizes {
		if size > rollupPhantomPageSize {
			t.Fatalf("page of %d rows exceeds bound %d", size, rollupPhantomPageSize)
		}
	}
}
