package entities

import (
	"encoding/json"
	"time"
)

// UsageEvent 是落库后的单条 usage 请求事件实体。
type UsageEvent struct {
	ID                   int64 `gorm:"primaryKey;index:idx_usage_events_timestamp_id,sort:desc,priority:2;index:idx_usage_events_auth_type_auth_index_id,priority:3;index:idx_usage_events_auth_index_timestamp_id,priority:3;index:idx_usage_events_session_lookup,priority:4"`
	EventKey             string
	APIGroupKey          string    `gorm:"index:idx_usage_events_api_group_key_timestamp,priority:1;index:idx_usage_events_session_lookup,priority:1;index:idx_usage_events_session_parent,priority:1"`
	IsNativeKey          *bool     `gorm:"column:is_native_key"`
	AccessProvider       *string   `gorm:"column:access_provider"`
	Provider             string    `gorm:"column:provider"`
	Endpoint             string    `gorm:"column:endpoint"`
	AuthType             string    `gorm:"column:auth_type;index:idx_usage_events_auth_type_auth_index_id,priority:1"`
	RequestID            string    `gorm:"column:request_id"`
	ExecutionID          *string   `gorm:"column:execution_id"`
	TraceID              *string   `gorm:"column:trace_id"`
	SessionID            string    `gorm:"column:session_id;index:idx_usage_events_session_lookup,priority:2;index:idx_usage_events_session_parent,priority:3"`
	ParentSessionID      *string   `gorm:"column:parent_session_id;index:idx_usage_events_session_parent,priority:2"`
	NodeKind             *string   `gorm:"column:node_kind"`
	IsFork               *bool     `gorm:"column:is_fork"`
	IsCompaction         *bool     `gorm:"column:is_compaction"`
	ClientIP             *string   `gorm:"column:client_ip"`
	XForwardedFor        *string   `gorm:"column:x_forwarded_for"`
	UserAgent            *string   `gorm:"column:user_agent"`
	Model                string    `gorm:"index:idx_usage_events_model"`
	ModelAlias           *string   `gorm:"column:model_alias"`
	ResponseModel        string    `gorm:"column:response_model;not null;default:''"`
	ReasoningEffort      string    `gorm:"column:reasoning_effort;not null;default:''"`
	ServiceTier          string    `gorm:"column:service_tier;not null;default:''"`
	EffectiveServiceTier string    `gorm:"column:effective_service_tier;not null;default:''"`
	ResponseServiceTier  string    `gorm:"column:response_service_tier;not null;default:''"`
	ExecutorType         string    `gorm:"column:executor_type;not null;default:''"`
	Timestamp            time.Time `gorm:"serializer:storageTime;index:idx_usage_events_timestamp_id,sort:desc,priority:1;index:idx_usage_events_auth_index_timestamp_id,priority:2;index:idx_usage_events_api_group_key_timestamp,priority:2;index:idx_usage_events_session_lookup,priority:3"`
	Source               string
	AuthIndex            string `gorm:"index:idx_usage_events_auth_index;index:idx_usage_events_auth_type_auth_index_id,priority:2;index:idx_usage_events_auth_index_timestamp_id,priority:1"`
	Failed               bool
	StatusCode           *int  `gorm:"column:status_code"`
	Generate             *bool `gorm:"column:generate;not null;default:true"`
	Stream               *bool `gorm:"column:stream"`
	LatencyMS            int64
	TTFTMS               *int64 `gorm:"column:ttft_ms"`
	InputTokens          int64
	OutputTokens         int64
	ReasoningTokens      int64
	CachedTokens         int64
	CacheReadTokens      int64 `gorm:"not null;default:0"`
	CacheReadPresent     bool  `gorm:"-" json:"-"` // 仅在 Redis 入库归一化期间区分 CPA canonical zero 与旧 payload。
	CacheCreationTokens  int64 `gorm:"not null;default:0"`
	TotalTokens          int64
	// CPA accounting 只供本次入站归一化使用；原始消息由 inbox 保留，不新增存储列或 API 字段。
	AccountingVersion json.RawMessage `gorm:"-" json:"-"`
	TokenBreakdown    json.RawMessage `gorm:"-" json:"-"`
	// 费用回填前保持 NULL；正常入库必须同时明确金额与可用性。
	CostUSD       *float64 `gorm:"column:cost_usd;type:real"`
	CostAvailable *bool    `gorm:"column:cost_available;type:boolean"`
	// CostStatus 取值 final/unknown/provisional/pending；NULL 表示历史行，按 cost_available 推导。
	CostStatus *string   `gorm:"column:cost_status"`
	CreatedAt  time.Time `gorm:"serializer:storageTime"`

	// 以下列把 coworker 事件绑定到主库身份与插入时定价：历史费用不可变，
	// pricing revision 只影响之后插入的事件。(ref: DL-003, DL-005, DL-006)
	// SourceEventID 是主库行 id，也是唯一的去重身份；request_id/event_key 永不参与去重。
	// SQLite 唯一索引本来就把 NULL 视为互不相同，所以全列唯一索引与迁移里的部分索引语义等价。
	SourceEventID *int64 `gorm:"column:source_event_id;uniqueIndex:uniq_usage_events_source_event_id"`
	// SourceTable 只是位置元数据：active/archive 之间移动不改变事件身份。
	SourceTable string `gorm:"column:source_table;not null;default:''"`
	// CostMicroUSD 用整数 micro-USD 固定事件插入时的精确费用，历史永不重写。
	CostMicroUSD *int64 `gorm:"column:cost_micro_usd"`
	// PricingRevision 记录计价时的有效定价指纹，供审计与展示陈旧价格。
	PricingRevision *string `gorm:"column:pricing_revision"`
	// 缺失缓存写入分档与上游明确报告零量不同；历史行保持 NULL。
	CacheCreationShortTokens *int64 `gorm:"column:cache_creation_short_tokens"`
	CacheCreationLongTokens  *int64 `gorm:"column:cache_creation_long_tokens"`
}
