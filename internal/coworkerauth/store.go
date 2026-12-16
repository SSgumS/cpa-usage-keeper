package coworkerauth

import (
	"fmt"
	"time"

	"cpa-usage-keeper/internal/auth"
	"cpa-usage-keeper/internal/entities"
	"gorm.io/gorm"
	"gorm.io/gorm/clause"
)

// Store is the GORM access layer for the local key inventory, its refresh
// meta row, and the argon2id verifiers bound to credit-manager key ids.
// (ref: DL-007, DL-008)
type Store struct {
	db *gorm.DB
}

func NewStore(db *gorm.DB) *Store {
	if db == nil {
		return nil
	}
	return &Store{db: db}
}

func (s *Store) ready() error {
	if s == nil || s.db == nil {
		return fmt.Errorf("coworker authority store is not configured")
	}
	return nil
}

// ReplaceInventory atomically swaps the full inventory table and records the
// successful round in the singleton meta row. Any failure rolls the whole
// transaction back so the last healthy inventory stays in place.
// (ref: DL-008)
func (s *Store) ReplaceInventory(rows []entities.CoworkerKeyInventoryRow, refreshStartedAt, now time.Time) error {
	if err := s.ready(); err != nil {
		return err
	}
	return s.db.Transaction(func(tx *gorm.DB) error {
		if err := tx.Where("1 = 1").Delete(&entities.CoworkerKeyInventoryRow{}).Error; err != nil {
			return fmt.Errorf("clear key inventory: %w", err)
		}
		if len(rows) > 0 {
			if err := tx.Create(&rows).Error; err != nil {
				return fmt.Errorf("insert key inventory: %w", err)
			}
		}
		started := refreshStartedAt
		successAt := now
		meta := entities.CoworkerKeyInventoryMeta{
			ID:               1,
			LastSuccessAt:    &successAt,
			ItemCount:        int64(len(rows)),
			RefreshStartedAt: &started,
		}
		if err := tx.Clauses(clause.OnConflict{
			Columns:   []clause.Column{{Name: "id"}},
			UpdateAll: true,
		}).Create(&meta).Error; err != nil {
			return fmt.Errorf("update key inventory meta: %w", err)
		}
		return nil
	})
}

func (s *Store) Lookup(kid string) (entities.CoworkerKeyInventoryRow, bool, error) {
	if err := s.ready(); err != nil {
		return entities.CoworkerKeyInventoryRow{}, false, err
	}
	if kid == "" {
		return entities.CoworkerKeyInventoryRow{}, false, nil
	}
	var row entities.CoworkerKeyInventoryRow
	if err := s.db.Where("kid = ?", kid).First(&row).Error; err != nil {
		if err == gorm.ErrRecordNotFound {
			return entities.CoworkerKeyInventoryRow{}, false, nil
		}
		return entities.CoworkerKeyInventoryRow{}, false, err
	}
	return row, true, nil
}

// ListInventory returns the committed inventory so a refresh can classify each
// key's transition against the previous complete round.
func (s *Store) ListInventory() ([]entities.CoworkerKeyInventoryRow, error) {
	if err := s.ready(); err != nil {
		return nil, err
	}
	var rows []entities.CoworkerKeyInventoryRow
	if err := s.db.Find(&rows).Error; err != nil {
		return nil, fmt.Errorf("list key inventory: %w", err)
	}
	return rows, nil
}

// OutstandingKIDs lists kids that still hold a verifier or a persisted coworker
// session. Refreshes revoke these until they drain, so a fully revoked kid
// stops costing deletes on every round. Kids may repeat across the two sources.
func (s *Store) OutstandingKIDs() ([]string, error) {
	if err := s.ready(); err != nil {
		return nil, err
	}
	var verifierKIDs []string
	if err := s.db.Model(&entities.CoworkerKeyVerifier{}).Distinct("kid").Pluck("kid", &verifierKIDs).Error; err != nil {
		return nil, fmt.Errorf("list verifier kids: %w", err)
	}
	var sessionKIDs []string
	if err := s.db.Model(&entities.AuthSession{}).
		Where("role = ? AND coworker_kid IS NOT NULL AND coworker_kid <> ''", string(auth.RoleCoworker)).
		Distinct("coworker_kid").Pluck("coworker_kid", &sessionKIDs).Error; err != nil {
		return nil, fmt.Errorf("list coworker session kids: %w", err)
	}
	return append(verifierKIDs, sessionKIDs...), nil
}

func (s *Store) GetVerifier(kid string) (entities.CoworkerKeyVerifier, bool, error) {
	if err := s.ready(); err != nil {
		return entities.CoworkerKeyVerifier{}, false, err
	}
	if kid == "" {
		return entities.CoworkerKeyVerifier{}, false, nil
	}
	var row entities.CoworkerKeyVerifier
	if err := s.db.Where("kid = ?", kid).First(&row).Error; err != nil {
		if err == gorm.ErrRecordNotFound {
			return entities.CoworkerKeyVerifier{}, false, nil
		}
		return entities.CoworkerKeyVerifier{}, false, err
	}
	return row, true, nil
}

func (s *Store) UpsertVerifier(kid, keyID, verifier string, verifiedAt time.Time) error {
	if err := s.ready(); err != nil {
		return err
	}
	if kid == "" || verifier == "" {
		return fmt.Errorf("verifier requires kid and encoded value")
	}
	row := entities.CoworkerKeyVerifier{
		KID:        kid,
		Verifier:   verifier,
		VerifiedAt: verifiedAt,
		UpdatedAt:  verifiedAt,
	}
	if keyID != "" {
		binding := keyID
		row.KeyID = &binding
	}
	return s.db.Clauses(clause.OnConflict{
		Columns:   []clause.Column{{Name: "kid"}},
		UpdateAll: true,
	}).Create(&row).Error
}

// BindPending binds unbound verifiers to the inventory key id only when the
// inventory row existed at or before the verifier's verification time.
// (ref: DL-007, DL-008)
func (s *Store) BindPending(now time.Time) (int64, error) {
	if err := s.ready(); err != nil {
		return 0, err
	}
	var pending []entities.CoworkerKeyVerifier
	if err := s.db.Where("key_id IS NULL").Find(&pending).Error; err != nil {
		return 0, fmt.Errorf("list pending verifiers: %w", err)
	}
	var bound int64
	for _, verifier := range pending {
		row, ok, err := s.Lookup(verifier.KID)
		if err != nil {
			return bound, err
		}
		if !ok || row.KeyCreatedAt.After(verifier.VerifiedAt) {
			continue
		}
		keyID := row.KeyID
		result := s.db.Model(&entities.CoworkerKeyVerifier{}).
			Where("kid = ? AND key_id IS NULL", verifier.KID).
			Updates(map[string]any{"key_id": keyID, "updated_at": now})
		if result.Error != nil {
			return bound, fmt.Errorf("bind verifier: %w", result.Error)
		}
		bound += result.RowsAffected
	}
	return bound, nil
}

func (s *Store) DeleteVerifier(kid string) error {
	if err := s.ready(); err != nil {
		return err
	}
	if kid == "" {
		return nil
	}
	return s.db.Where("kid = ?", kid).Delete(&entities.CoworkerKeyVerifier{}).Error
}
