package entities

import "time"

// CoworkerKeyInventoryRow mirrors one public credit-manager key identity and
// its lifecycle metadata; raw key material never appears here.
// (ref: DL-007, DL-008)
type CoworkerKeyInventoryRow struct {
	KeyID        string     `gorm:"primaryKey;column:key_id"`
	KID          string     `gorm:"column:kid;uniqueIndex:uniq_coworker_key_inventory_kid"`
	Enabled      bool       `gorm:"column:enabled;not null;default:false"`
	RevokedAt    *time.Time `gorm:"column:revoked_at;serializer:storageTime"`
	ExpiresAt    *time.Time `gorm:"column:expires_at;serializer:storageTime"`
	KeyCreatedAt time.Time  `gorm:"column:key_created_at;serializer:storageTime"`
	RefreshedAt  time.Time  `gorm:"column:refreshed_at;serializer:storageTime"`
}

func (CoworkerKeyInventoryRow) TableName() string {
	return "coworker_key_inventory"
}

// CoworkerKeyInventoryMeta records the single last successful inventory
// replacement and the in-flight refresh marker.
// (ref: DL-008)
type CoworkerKeyInventoryMeta struct {
	ID               int64      `gorm:"primaryKey;autoIncrement:false;check:chk_coworker_key_inventory_meta_singleton,id = 1"`
	LastSuccessAt    *time.Time `gorm:"column:last_success_at;serializer:storageTime"`
	ItemCount        int64      `gorm:"column:item_count;not null;default:0"`
	RefreshStartedAt *time.Time `gorm:"column:refresh_started_at;serializer:storageTime"`
}

func (CoworkerKeyInventoryMeta) TableName() string {
	return "coworker_key_inventory_meta"
}

// CoworkerKeyVerifier binds an offline-login verifier to a kid and the
// credit-manager key id it was earned against; only the encoded argon2id
// string is stored, never raw key material.
// (ref: DL-007)
type CoworkerKeyVerifier struct {
	KID        string    `gorm:"primaryKey;column:kid"`
	KeyID      *string   `gorm:"column:key_id"`
	Verifier   string    `gorm:"column:verifier;type:text"`
	VerifiedAt time.Time `gorm:"column:verified_at;serializer:storageTime"`
	UpdatedAt  time.Time `gorm:"column:updated_at;serializer:storageTime"`
}

func (CoworkerKeyVerifier) TableName() string {
	return "coworker_key_verifiers"
}
