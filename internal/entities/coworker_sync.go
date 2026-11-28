package entities

import "time"

// CoworkerSyncState 持久化每个来源表的游标、adapter 版本与成功时间戳。
// 游标只能随事件提交事务原子推进，因为提交与游标写入之间的崩溃必须重放而不是跳过。
// 全新数据库由 AutoMigrate 直接建表，与迁移链对存量库的幂等建表保持同一形状。
// (ref: DL-003)
type CoworkerSyncState struct {
	SourceTable     string `gorm:"primaryKey;column:source_table"`
	LastProcessedID int64  `gorm:"column:last_processed_id;not null;default:0"`
	LastSuccessAt   *time.Time
	AdapterVersion  string `gorm:"column:adapter_version"`
	RepairUntilID   int64  `gorm:"column:repair_until_id;not null;default:0"`
	UpdatedAt       time.Time
}

func (CoworkerSyncState) TableName() string {
	return "coworker_sync_state"
}

// CoworkerUsageIdentity 是来源 identity 小表的 coworker 本地副本；
// api_group_key 始终是事件属性，永不是 identity 键。
type CoworkerUsageIdentity struct {
	ID               int64 `gorm:"primaryKey"`
	SourceIdentityID int64 `gorm:"column:source_identity_id;uniqueIndex"`
	Name             string
	AuthType         int64
	Identity         string
	Type             string
	Provider         string
	LookupKey        string
}

func (CoworkerUsageIdentity) TableName() string {
	return "coworker_usage_identities"
}

// CoworkerPricingSnapshot 单行持久化完整的有效定价快照；items 作为整体文档
// 序列化，保证一行永远完整，部分或失败的抓取绝不覆盖上一份完整快照。
// (ref: DL-006)
type CoworkerPricingSnapshot struct {
	ID        int64 `gorm:"primaryKey"`
	Revision  string
	FetchedAt time.Time
	ItemsJSON string `gorm:"column:items_json;type:text"`
}

func (CoworkerPricingSnapshot) TableName() string {
	return "coworker_pricing_snapshots"
}
