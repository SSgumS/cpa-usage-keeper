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
// concern fetched by the balance endpoints through the strict allowlist.
type KeyValidation struct {
	Valid bool
}

// KeyRevalidator is the minimal surface auth wiring depends on; the interface
// boundary keeps the API package free of upstream transport detail and lets
// tests substitute a fake without HTTP.
type KeyRevalidator interface {
	RevalidateKey(ctx context.Context, userKey string) (KeyValidation, error)
}

// lookupProbeResponse is the strict allowlist shape for the revalidation
// probe. Only key presence matters; recent_usage content never leaves this
// adapter. The shape mirrors exactly the upstream recent_only contract —
// recent_usage plus recent_pagination — because strict decoding rejects any
// top-level field outside the allowlist, so a shape upstream never emits
// would fail closed on every probe.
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
		return KeyValidation{Valid: true}, nil
	case http.StatusUnauthorized, http.StatusForbidden:
		return KeyValidation{Valid: false}, nil
	default:
		return KeyValidation{}, fmt.Errorf("revalidation upstream status %d", status)
	}
}

// PersonalQuota is the strict allowlist view coworkers receive. Pointer
// fields preserve the zero-versus-null contract: zero means unlimited, null
// means unknown. recent_usage and raw upstream errors never cross this
// boundary; FetchedAt is the only locally added field.
type PersonalQuota struct {
	QuotaMicroUSD         *int64     `json:"quota_micro_usd"`
	DailyQuotaMicroUSD    *int64     `json:"daily_quota_micro_usd"`
	WeeklyQuotaMicroUSD   *int64     `json:"weekly_quota_micro_usd"`
	MonthlyQuotaMicroUSD  *int64     `json:"monthly_quota_micro_usd"`
	SettledSpendMicroUSD  int64      `json:"settled_spend_micro_usd"`
	HeldAmountMicroUSD    int64      `json:"held_amount_micro_usd"`
	RemainingMicroUSD     *int64     `json:"remaining_micro_usd"`
	MaxConcurrentRequests int64      `json:"max_concurrent_requests"`
	AllowedModels         []string   `json:"allowed_models"`
	ModelTokenLimits      any        `json:"model_token_limits"`
	UnmatchedModelsMode   string     `json:"unmatched_models_mode"`
	ExpiresAt             *time.Time `json:"expires_at"`
	FetchedAt             time.Time  `json:"fetched_at"`
}

// personalQuotaAllowlist mirrors exactly the lookup/data key section the spec
// permits; unknown fields fail the decode rather than leaking forward. The
// upstream key section only exists on the full lookup response, so the
// allowlist also names the sibling top-level sections as opaque raw payloads:
// their content never crosses the adapter boundary, but strict decoding still
// fails closed when upstream adds a top-level field nobody audited.
type personalQuotaAllowlist struct {
	Key struct {
		// Label 与 Fingerprint 必须出现在解码形状里——严格解码拒绝任何未列出的
		// 上游字段——但它们永不复制出适配器，因为只有 quota 字段越过边界。
		Label                 string     `json:"label"`
		Fingerprint           string     `json:"fingerprint"`
		QuotaMicroUSD         *int64     `json:"quota_micro_usd"`
		DailyQuotaMicroUSD    *int64     `json:"daily_quota_micro_usd"`
		WeeklyQuotaMicroUSD   *int64     `json:"weekly_quota_micro_usd"`
		MonthlyQuotaMicroUSD  *int64     `json:"monthly_quota_micro_usd"`
		SettledSpendMicroUSD  int64      `json:"settled_spend_micro_usd"`
		HeldAmountMicroUSD    int64      `json:"held_amount_micro_usd"`
		RemainingMicroUSD     *int64     `json:"remaining_micro_usd"`
		MaxConcurrentRequests int64      `json:"max_concurrent_requests"`
		AllowedModels         []string   `json:"allowed_models"`
		ModelTokenLimits      any        `json:"model_token_limits"`
		UnmatchedModelsMode   string     `json:"unmatched_models_mode"`
		ExpiresAt             *time.Time `json:"expires_at"`
	} `json:"key"`
	Overview         json.RawMessage `json:"overview"`
	ModelTokenUsage  json.RawMessage `json:"model_token_usage"`
	ByModel          json.RawMessage `json:"by_model"`
	DailyTrend       json.RawMessage `json:"daily_trend"`
	UsageSummary     json.RawMessage `json:"usage_summary"`
	RecentUsage      json.RawMessage `json:"recent_usage"`
	RecentPagination json.RawMessage `json:"recent_pagination"`
}

// FetchPersonalQuota reads lookup/data with the session's user key and
// strict-decodes the allowlist. Any shape drift or non-200 status is an
// error; callers surface it as 503 without raw upstream detail.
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
		FetchedAt:             time.Now().UTC(),
	}, nil
}
