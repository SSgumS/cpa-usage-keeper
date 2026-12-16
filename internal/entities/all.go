package entities

// All 返回需要 AutoMigrate 的核心数据库实体列表。
func All() []any {
	return []any{
		&UsageEvent{},
		&UsageEventArchive{},
		&ErrorEvent{},
		&RedisUsageInbox{},
		&ModelPriceSetting{},
		&ModelPriceRule{},
		&PricingState{},
		&PricingMigrationState{},
		&UsageIdentity{},
		&CPAAPIKey{},
		&UsageOverviewHourlyStat{},
		&UsageOverviewDailyStat{},
		// 全局聚合只注册一张通用 checkpoint 表；旧类型仅供历史 migration 编译。
		&UsageAggregationCheckpoint{},
		// Activity 统计必须随全新数据库直接创建。
		&UsageActivityStat{},
		// Latency hour/day 共用一张可合并聚合表。
		&UsageLatencyStat{},
		&AuthSession{},
		&AppSetting{},
		// 通用额度周期必须先于百分比子表注册，确保全新数据库创建真实外键。
		&QuotaCycle{},
		&QuotaPercentSegment{},
		// coworker 安装是全新独立数据库：同步状态、identity 副本与定价快照表必须
		// 随 AutoMigrate 直接创建，因为全新库的 migration 版本在建表后立即整体标记完成。
		&CoworkerSyncState{},
		&CoworkerUsageIdentity{},
		&CoworkerPricingSnapshot{},
		// 密钥权威表保存 CM 公共 key 元数据与本地 argon2id 校验串，绝不落原始密钥。
		&CoworkerKeyInventoryRow{},
		&CoworkerKeyInventoryMeta{},
		&CoworkerKeyVerifier{},
	}
}
