package coworkerupstream

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/url"
	"time"
)

// KeyValidation is the minimal revocation answer; quota detail is a separate
// concern fetched by the balance endpoints through the typed allowlist.
type KeyValidation struct {
	Valid bool
}

// KeyRevalidator is the minimal surface auth wiring depends on; the interface
// boundary keeps the API package free of upstream transport detail and lets
// tests substitute a fake without HTTP.
type KeyRevalidator interface {
	RevalidateKey(ctx context.Context, userKey string) (KeyValidation, error)
}

// lookupProbeResponse is the typed allowlist shape for the revalidation
// probe. Only key presence matters; recent_usage content never leaves this
// adapter. The shape mirrors exactly the upstream recent_only contract —
// recent_usage plus recent_pagination; the pagination echo check below fails
// closed when the envelope is not a real probe response.
type lookupProbeResponse struct {
	RecentUsage      []json.RawMessage `json:"recent_usage"`
	RecentPagination struct {
		Page       int   `json:"page"`
		PageSize   int   `json:"page_size"`
		Total      int64 `json:"total"`
		TotalPages int64 `json:"total_pages"`
	} `json:"recent_pagination"`
}

// RevalidateKey probes lookup/data?recent_only=1&page_size=1 with the user
// key. Zero usage and zero balance are valid states — the probe succeeds
// whenever the key itself is accepted upstream. Errors classify into invalid
// key (401/403) versus upstream failure (everything else); callers treat them
// as 401 versus 503.
// (ref: DL-004)
func (c *Client) RevalidateKey(ctx context.Context, userKey string) (KeyValidation, error) {
	query := url.Values{}
	query.Set("recent_only", "1")
	query.Set("page_size", "1")
	payload, status, err := c.doWithUserKey(ctx, http.MethodGet, c.resourceURL("lookup/data"), query, nil, userKey)
	if err != nil {
		return KeyValidation{}, fmt.Errorf("revalidation probe failed: %w", err)
	}
	switch status {
	case http.StatusOK:
		var probe lookupProbeResponse
		if err := decodeAllowlist(payload, &probe); err != nil {
			return KeyValidation{}, fmt.Errorf("revalidation probe shape drifted: %w", err)
		}
		// 空对象 {} 也能通过严格解码得到零值结构，但那不是真实探针信封：
		// 上游 recent_only 响应永远携带分页回显，缺失即视为契约变化，绝不续期。
		if probe.RecentPagination.PageSize != 1 || probe.RecentPagination.Page < 1 {
			return KeyValidation{}, fmt.Errorf("revalidation probe envelope missing pagination echo")
		}
		return KeyValidation{Valid: true}, nil
	case http.StatusUnauthorized, http.StatusForbidden:
		return KeyValidation{Valid: false}, nil
	default:
		return KeyValidation{}, fmt.Errorf("revalidation upstream status %d", status)
	}
}

// PersonalQuota is the typed allowlist view coworkers receive. Pointer
// fields preserve the zero-versus-null contract: zero means unlimited, null
// means unknown. recent_usage and raw upstream errors never cross this
// boundary; FetchedAt is the only locally added field.
type PersonalQuota struct {
	QuotaMicroUSD         *int64                    `json:"quota_micro_usd"`
	DailyQuotaMicroUSD    *int64                    `json:"daily_quota_micro_usd"`
	WeeklyQuotaMicroUSD   *int64                    `json:"weekly_quota_micro_usd"`
	MonthlyQuotaMicroUSD  *int64                    `json:"monthly_quota_micro_usd"`
	SettledSpendMicroUSD  int64                     `json:"settled_spend_micro_usd"`
	HeldAmountMicroUSD    int64                     `json:"held_amount_micro_usd"`
	RemainingMicroUSD     *int64                    `json:"remaining_micro_usd"`
	MaxConcurrentRequests int64                     `json:"max_concurrent_requests"`
	AllowedModels         []string                  `json:"allowed_models"`
	ModelTokenLimits      []PersonalModelTokenLimit `json:"model_token_limits"`
	UnmatchedModelsMode   string                    `json:"unmatched_models_mode"`
	ExpiresAt             *time.Time                `json:"expires_at"`
	// UsageSummary 与 ModelTokenUsage 是 keys 自身用量的事实区：spec 要求
	// 个人额度视图覆盖周期消耗与分模型 token 用量，它们来自同一 key 的
	// lookup/data 自服务响应，绝不携带任何池或他人信息。
	UsageSummary    *PersonalUsageSummary     `json:"usage_summary,omitempty"`
	ModelTokenUsage []PersonalModelTokenUsage `json:"model_token_usage,omitempty"`
	Overview        *PersonalOverview         `json:"overview,omitempty"`
	FetchedAt       time.Time                 `json:"fetched_at"`
}

// PersonalUsageSummary mirrors lookupUsageSummaryView exactly: the caller-key
// usage totals for the active filter window.
type PersonalUsageSummary struct {
	RequestCount        int64 `json:"request_count"`
	InputTokens         int64 `json:"input_tokens"`
	OutputTokens        int64 `json:"output_tokens"`
	ReasoningTokens     int64 `json:"reasoning_tokens"`
	CachedTokens        int64 `json:"cached_tokens"`
	CacheReadTokens     int64 `json:"cache_read_tokens"`
	CacheCreationTokens int64 `json:"cache_creation_tokens"`
	TotalTokens         int64 `json:"total_tokens"`
	CostMicroUSD        int64 `json:"cost_micro_usd"`
}

// PersonalModelTokenUsage mirrors one modelTokenUsageViews row: per-model
// configured limits (shape preserved as upstream emits) plus consumed tokens.
type PersonalModelTokenUsage struct {
	Model       string                  `json:"model"`
	Total       PersonalPeriodTokenView `json:"total"`
	Daily       PersonalPeriodTokenView `json:"daily"`
	Weekly      PersonalPeriodTokenView `json:"weekly"`
	Monthly     PersonalPeriodTokenView `json:"monthly"`
	TotalUsed   int64                   `json:"total_used"`
	DailyUsed   int64                   `json:"daily_used"`
	WeeklyUsed  int64                   `json:"weekly_used"`
	MonthlyUsed int64                   `json:"monthly_used"`
}

// PersonalPeriodTokenView is the typed projection of upstream's per-period
// token limit view. It replaces opaque `any` values so nested fields added
// upstream can never be relayed to coworkers.
type PersonalPeriodTokenView struct {
	Tokens    int64  `json:"tokens"`
	Mode      string `json:"mode"`
	Unlimited bool   `json:"unlimited"`
	Available bool   `json:"available"`
}

// PersonalModelTokenLimit mirrors one modelTokenLimitViews row.
type PersonalModelTokenLimit struct {
	Model   string                  `json:"model"`
	Total   PersonalPeriodTokenView `json:"total"`
	Daily   PersonalPeriodTokenView `json:"daily"`
	Weekly  PersonalPeriodTokenView `json:"weekly"`
	Monthly PersonalPeriodTokenView `json:"monthly"`
}

func validPeriodTokenView(view PersonalPeriodTokenView) bool {
	return view.Tokens >= 0 && (view.Mode == "unlimited" || view.Mode == "available")
}

func validatePersonalTokenViews(limits []PersonalModelTokenLimit, usage []PersonalModelTokenUsage) error {
	for _, item := range limits {
		for _, view := range []PersonalPeriodTokenView{item.Total, item.Daily, item.Weekly, item.Monthly} {
			if !validPeriodTokenView(view) {
				return fmt.Errorf("personal quota model_token_limits row is malformed")
			}
		}
	}
	for _, item := range usage {
		for _, view := range []PersonalPeriodTokenView{item.Total, item.Daily, item.Weekly, item.Monthly} {
			if !validPeriodTokenView(view) {
				return fmt.Errorf("personal quota model_token_usage row is malformed")
			}
		}
	}
	return nil
}

// PersonalOverview mirrors lookupOverviewView exactly: lifetime totals plus
// per-period spend and currently active reservations for the caller key.
type PersonalOverview struct {
	RequestCount       int64 `json:"request_count"`
	CostMicroUSD       int64 `json:"cost_micro_usd"`
	InputTokens        int64 `json:"input_tokens"`
	OutputTokens       int64 `json:"output_tokens"`
	ActiveReservations int64 `json:"active_reservations"`
	DailyMicroUSD      int64 `json:"daily_micro_usd"`
	WeeklyMicroUSD     int64 `json:"weekly_micro_usd"`
	MonthlyMicroUSD    int64 `json:"monthly_micro_usd"`
}

// personalQuotaAllowlist mirrors exactly the lookup/data key section the spec
// permits; additive fields are dropped at decode and never projected. The
// upstream key section only exists on the full lookup response, so the
// allowlist also names the sibling top-level sections as opaque raw payloads:
// their content never crosses the adapter boundary.
type personalQuotaAllowlist struct {
	Key *struct {
		// Label 与 Fingerprint 必须出现在解码形状里——严格解码拒绝任何未列出的
		// 上游字段——但它们永不复制出适配器，因为只有 quota 字段越过边界。
		Label                 string                    `json:"label"`
		Fingerprint           string                    `json:"fingerprint"`
		QuotaMicroUSD         *int64                    `json:"quota_micro_usd"`
		DailyQuotaMicroUSD    *int64                    `json:"daily_quota_micro_usd"`
		WeeklyQuotaMicroUSD   *int64                    `json:"weekly_quota_micro_usd"`
		MonthlyQuotaMicroUSD  *int64                    `json:"monthly_quota_micro_usd"`
		SettledSpendMicroUSD  int64                     `json:"settled_spend_micro_usd"`
		HeldAmountMicroUSD    int64                     `json:"held_amount_micro_usd"`
		RemainingMicroUSD     *int64                    `json:"remaining_micro_usd"`
		MaxConcurrentRequests int64                     `json:"max_concurrent_requests"`
		AllowedModels         []string                  `json:"allowed_models"`
		ModelTokenLimits      []PersonalModelTokenLimit `json:"model_token_limits"`
		UnmatchedModelsMode   string                    `json:"unmatched_models_mode"`
		ExpiresAt             *time.Time                `json:"expires_at"`
	} `json:"key"`
	Overview *PersonalOverview `json:"overview"`
	// ModelTokenUsage 与 UsageSummary 必须按真实契约解码而不是 RawMessage：
	// RawMessage 只验证"是合法 JSON"，字段拼错也不会失败，契约漂移就会静默
	// 变成空视图。它们是 owner 自身的用量事实，允许越过边界。
	ModelTokenUsage  []PersonalModelTokenUsage `json:"model_token_usage"`
	ByModel          json.RawMessage           `json:"by_model"`
	DailyTrend       json.RawMessage           `json:"daily_trend"`
	UsageSummary     *PersonalUsageSummary     `json:"usage_summary"`
	RecentUsage      json.RawMessage           `json:"recent_usage"`
	RecentPagination json.RawMessage           `json:"recent_pagination"`
}

// FetchPersonalQuota reads lookup/data with the session's user key and
// decodes the typed allowlist. Any wrong-typed or missing required field, or
// non-200 status, is an error; callers surface it as 503 without raw upstream detail.
func (c *Client) FetchPersonalQuota(ctx context.Context, userKey string) (*PersonalQuota, error) {
	query := url.Values{}
	query.Set("page_size", "1")
	payload, status, err := c.doWithUserKey(ctx, http.MethodGet, c.resourceURL("lookup/data"), query, nil, userKey)
	if err != nil {
		return nil, fmt.Errorf("personal quota fetch failed: %w", err)
	}
	if status != http.StatusOK {
		return nil, fmt.Errorf("personal quota upstream status %d", status)
	}
	var decoded personalQuotaAllowlist
	if err := decodeAllowlist(payload, &decoded); err != nil {
		return nil, err
	}
	// A body without a key section would otherwise project all-zero quotas,
	// and zero means unlimited; unavailable must never read as known-zero.
	if decoded.Key == nil {
		return nil, fmt.Errorf("personal quota response missing key section")
	}
	if err := validatePersonalTokenViews(decoded.Key.ModelTokenLimits, decoded.ModelTokenUsage); err != nil {
		return nil, err
	}
	return &PersonalQuota{
		QuotaMicroUSD:         decoded.Key.QuotaMicroUSD,
		DailyQuotaMicroUSD:    decoded.Key.DailyQuotaMicroUSD,
		WeeklyQuotaMicroUSD:   decoded.Key.WeeklyQuotaMicroUSD,
		MonthlyQuotaMicroUSD:  decoded.Key.MonthlyQuotaMicroUSD,
		SettledSpendMicroUSD:  decoded.Key.SettledSpendMicroUSD,
		HeldAmountMicroUSD:    decoded.Key.HeldAmountMicroUSD,
		RemainingMicroUSD:     decoded.Key.RemainingMicroUSD,
		MaxConcurrentRequests: decoded.Key.MaxConcurrentRequests,
		AllowedModels:         decoded.Key.AllowedModels,
		ModelTokenLimits:      decoded.Key.ModelTokenLimits,
		UnmatchedModelsMode:   decoded.Key.UnmatchedModelsMode,
		ExpiresAt:             decoded.Key.ExpiresAt,
		UsageSummary:          decoded.UsageSummary,
		ModelTokenUsage:       decoded.ModelTokenUsage,
		Overview:              decoded.Overview,
		FetchedAt:             time.Now().UTC(),
	}, nil
}
