package coworkerpricing

import (
	"encoding/json"
	"fmt"
	"time"

	"cpa-usage-keeper/internal/entities"
	"gorm.io/gorm"
	"gorm.io/gorm/clause"
)

// SnapshotStore persists exactly one effective pricing snapshot. Replacement
// is all-or-nothing: a partial or invalid candidate never overwrites the last
// complete snapshot, because cost honesty beats freshness.
// (ref: DL-006)
type SnapshotStore struct {
	db *gorm.DB
}

func NewSnapshotStore(db *gorm.DB) *SnapshotStore {
	return &SnapshotStore{db: db}
}

// DB exposes the snapshot database so callers can read local pricing pairs
// without a separate dependency.
func (s *SnapshotStore) DB() *gorm.DB {
	return s.db
}

// PricingSnapshotRow is the single-row persistence form; items are the full
// per-model dimensions serialized as one document so a row is always complete.
// The concrete type lives in entities so fresh coworker databases receive the
// table through AutoMigrate; the migration chain covers pre-existing databases.
type PricingSnapshotRow = entities.CoworkerPricingSnapshot

// Replace stores a complete valid snapshot atomically. The caller must have
// validated completeness already; this layer enforces shape non-emptiness as
// a last defense.
func (s *SnapshotStore) Replace(revision string, itemsJSON []byte, fetchedAt time.Time) error {
	if revision == "" {
		return fmt.Errorf("pricing snapshot revision is required")
	}
	if len(itemsJSON) == 0 {
		return fmt.Errorf("pricing snapshot items are required")
	}
	row := PricingSnapshotRow{ID: 1, Revision: revision, FetchedAt: fetchedAt, ItemsJSON: string(itemsJSON)}
	return s.db.Clauses(clause.OnConflict{
		Columns:   []clause.Column{{Name: "id"}},
		UpdateAll: true,
	}).Create(&row).Error
}

// Snapshot is the read model for the cost engine and freshness APIs.
type Snapshot struct {
	Revision  string
	FetchedAt time.Time
	ItemsJSON json.RawMessage
}

func (s *SnapshotStore) Current() (Snapshot, bool, error) {
	var row PricingSnapshotRow
	err := s.db.First(&row, 1).Error
	if err != nil {
		if err == gorm.ErrRecordNotFound {
			return Snapshot{}, false, nil
		}
		return Snapshot{}, false, fmt.Errorf("load pricing snapshot: %w", err)
	}
	return Snapshot{Revision: row.Revision, FetchedAt: row.FetchedAt, ItemsJSON: json.RawMessage(row.ItemsJSON)}, true, nil
}

// Age exposes snapshot staleness; the 180 second pricing threshold is
// independent from sync staleness and enforced by the cost engine.
func (s Snapshot) Age(now time.Time) time.Duration {
	return now.Sub(s.FetchedAt)
}

// Fresh returns the current snapshot only when it is no older than staleAfter;
// it is the shared freshness gate for insertion-time pricing and settlement.
// (ref: DL-002)
func (s *SnapshotStore) Fresh(now time.Time, staleAfter time.Duration) (Snapshot, bool, error) {
	snapshot, found, err := s.Current()
	if err != nil || !found {
		return snapshot, false, err
	}
	if snapshot.Age(now) > staleAfter {
		return snapshot, false, nil
	}
	return snapshot, true, nil
}
