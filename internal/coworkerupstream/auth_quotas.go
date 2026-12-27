package coworkerupstream

import (
	"context"
	"fmt"
	"net/http"
	"net/url"
	"time"
)

// ConnectedAccount is the pseudonymized quota view. Pseudonymization happens
// inside this adapter before data leaves it: identifiers, indices, names,
// emails, file paths, base_urls, credentials, raw errors, warmup detail, and
// aggregate local pool usage never cross the boundary.
// (ref: DL-007)
type ConnectedAccount struct {
	Pseudonym     string                 `json:"pseudonym"`
	Provider      string                 `json:"provider"`
	Status        string                 `json:"status"`
	Plan          string                 `json:"plan,omitempty"`
	Windows       []ConnectedQuotaWindow `json:"windows"`
	LastSuccessAt *time.Time             `json:"last_success_at,omitempty"`
	// JoinAuthIndex is the server-side join key against the CPA inventory. It is
	// never serialized, so it cannot reach the browser.
	JoinAuthIndex string `json:"-"`
}

type ConnectedQuotaWindow struct {
	ID        string     `json:"id"`
	Label     string     `json:"label"`
	Unit      string     `json:"unit"`
	Used      *float64   `json:"used,omitempty"`
	Remaining *float64   `json:"remaining,omitempty"`
	Limit     *float64   `json:"limit,omitempty"`
	UsedRatio *float64   `json:"used_ratio,omitempty"`
	ResetsAt  *time.Time `json:"resets_at,omitempty"`
	Partial   bool       `json:"partial,omitempty"`
	// DurationSeconds and Scope let the browser label a window without showing
	// its raw id.
	DurationSeconds *int64 `json:"duration_seconds,omitempty"`
	Scope           string `json:"scope,omitempty"`
}

// ConnectedAccountsPage is one allowlisted page plus completeness metadata;
// caps and errors are visibly incomplete, never silently truncated.
type ConnectedAccountsPage struct {
	Items      []ConnectedAccount
	Page       int
	TotalPages int
	Total      int
	Incomplete bool
	FetchedAt  time.Time
}

// authQuotasWindow mirrors the upstream window contract exactly. Most fields
// are decode-only audit surface (additive upstream fields are ignored), and
// pool-local usage detail and predictions are never copied out of the adapter —
// only the viewer-safe subset crosses.
type authQuotasWindow struct {
	ID                     string     `json:"id"`
	Label                  string     `json:"label"`
	Scope                  string     `json:"scope"`
	ScopeID                string     `json:"scope_id,omitempty"`
	Mode                   string     `json:"mode"`
	Unit                   string     `json:"unit"`
	Currency               string     `json:"currency,omitempty"`
	Used                   *float64   `json:"used,omitempty"`
	Remaining              *float64   `json:"remaining,omitempty"`
	Limit                  *float64   `json:"limit,omitempty"`
	UsedRatio              *float64   `json:"used_ratio,omitempty"`
	RemainingRatio         *float64   `json:"remaining_ratio,omitempty"`
	ResetsAt               *time.Time `json:"resets_at,omitempty"`
	DurationSeconds        *int64     `json:"duration_seconds,omitempty"`
	CycleStartAt           *time.Time `json:"cycle_start_at,omitempty"`
	CycleStartSource       string     `json:"cycle_start_source,omitempty"`
	Partial                bool       `json:"partial,omitempty"`
	LocalAttributionStatus string     `json:"local_attribution_status"`
	LocalUsage             *struct {
		RequestCount          int64 `json:"request_count"`
		InputTokens           int64 `json:"input_tokens"`
		OutputTokens          int64 `json:"output_tokens"`
		ReasoningTokens       int64 `json:"reasoning_tokens"`
		CachedTokens          int64 `json:"cached_tokens"`
		CacheReadTokens       int64 `json:"cache_read_tokens"`
		CacheCreationTokens   int64 `json:"cache_creation_tokens"`
		TotalTokens           int64 `json:"total_tokens"`
		EstimatedCostMicroUSD int64 `json:"estimated_cost_micro_usd"`
	} `json:"local_usage,omitempty"`
	AverageTokensPerRequest    *float64   `json:"average_tokens_per_request,omitempty"`
	EstimatedRemainingRequests *int64     `json:"estimated_remaining_requests,omitempty"`
	PredictionAvailable        bool       `json:"prediction_available"`
	BaselineUsed               *float64   `json:"baseline_used,omitempty"`
	ObservedUsed               *float64   `json:"observed_used,omitempty"`
	ScheduledResetAt           *time.Time `json:"scheduled_resets_at,omitempty"`
	EndReason                  string     `json:"end_reason,omitempty"`
	Approximate                bool       `json:"approximate,omitempty"`
	// HistorySource 是重建窗口的溯源标记，只参与严格解码，不越过适配器边界。
	HistorySource string `json:"history_source,omitempty"`
}

// authQuotasItem is one upstream account row. display_name, error detail,
// warmup and concurrency internals exist here only so the typed
// decode mirrors the real contract; they never leave the adapter boundary.
type authQuotasItem struct {
	AuthID                string     `json:"auth_id"`
	AuthIndex             string     `json:"auth_index"`
	Provider              string     `json:"provider"`
	DisplayName           string     `json:"display_name"`
	Status                string     `json:"status"`
	Plan                  string     `json:"plan,omitempty"`
	LastAttemptAt         *time.Time `json:"last_attempt_at,omitempty"`
	LastSuccessAt         *time.Time `json:"last_success_at,omitempty"`
	LastErrorAt           *time.Time `json:"last_error_at,omitempty"`
	Error                 string     `json:"error,omitempty"`
	ResetCredits          *float64   `json:"reset_credits,omitempty"`
	MaxConcurrentRequests int64      `json:"max_concurrent_requests"`
	ActiveRequests        int64      `json:"active_requests"`
	Warmup                *struct {
		ID             string     `json:"id"`
		Provider       string     `json:"provider"`
		AuthID         string     `json:"auth_id"`
		AuthIndex      string     `json:"auth_index"`
		Model          string     `json:"model"`
		ScheduleKey    string     `json:"schedule_key"`
		Status         string     `json:"status"`
		StartedAt      time.Time  `json:"started_at"`
		CompletedAt    *time.Time `json:"completed_at,omitempty"`
		InputTokens    int64      `json:"input_tokens"`
		OutputTokens   int64      `json:"output_tokens"`
		WindowObserved bool       `json:"window_observed"`
		ErrorCode      string     `json:"error_code,omitempty"`
	} `json:"warmup,omitempty"`
	Windows []authQuotasWindow `json:"windows"`
}

// authQuotasResponse is the typed upstream decode shape, mirroring the real
// credit-manager contract including the providers list.
type authQuotasResponse struct {
	Items      []authQuotasItem `json:"items"`
	Page       int              `json:"page"`
	PageSize   int              `json:"page_size"`
	Total      int              `json:"total"`
	TotalPages int              `json:"total_pages"`
	Providers  []string         `json:"providers"`
}

// FetchAuthQuotas walks pages with the admin key and NO q parameter — user
// input never reaches the upstream query because the adapter is allowlist-only.
// Pagination caps: page_size=24, at most 84 pages / 2000 accounts; hitting a
// cap or any error marks the result incomplete, and an incomplete fetch never
// replaces the previous complete snapshot downstream.
// (ref: DL-007)
func (c *Client) FetchAuthQuotas(ctx context.Context, pageSize, maxPages, maxAccounts int) (ConnectedAccountsPage, error) {
	if c.pseudonyms == nil {
		return ConnectedAccountsPage{Items: []ConnectedAccount{}, Incomplete: true, FetchedAt: time.Now()}, fmt.Errorf("connected accounts require a pseudonym key")
	}
	if pageSize <= 0 {
		pageSize = 24
	}
	if maxPages <= 0 {
		maxPages = 84
	}
	if maxAccounts <= 0 {
		maxAccounts = 2000
	}
	result := ConnectedAccountsPage{Items: []ConnectedAccount{}, FetchedAt: time.Now()}
	for page := 1; page <= maxPages; page++ {
		query := url.Values{}
		query.Set("page", fmt.Sprintf("%d", page))
		query.Set("page_size", fmt.Sprintf("%d", pageSize))
		payload, status, err := c.doAdmin(ctx, http.MethodGet, "credit-manager/auth-quotas", query, nil)
		if err != nil {
			result.Incomplete = true
			return result, fmt.Errorf("auth-quotas page %d failed: %w", page, err)
		}
		if status != http.StatusOK {
			result.Incomplete = true
			return result, fmt.Errorf("auth-quotas page %d upstream status %d", page, status)
		}
		var decoded authQuotasResponse
		if err := decodeAllowlist(payload, &decoded); err != nil {
			result.Incomplete = true
			return result, err
		}
		if err := validateAuthQuotasEnvelope(decoded, page, pageSize); err != nil {
			result.Incomplete = true
			return result, fmt.Errorf("auth-quotas page %d: %w", page, err)
		}
		for _, item := range decoded.Items {
			if len(result.Items) >= maxAccounts {
				result.Incomplete = true
				break
			}
			result.Items = append(result.Items, pseudonymize(item, c.pseudonyms))
		}
		result.Page = decoded.Page
		result.TotalPages = decoded.TotalPages
		result.Total = decoded.Total
		if decoded.Total > maxAccounts || decoded.TotalPages > maxPages {
			result.Incomplete = true
		}
		if page >= decoded.TotalPages {
			break
		}
	}
	return result, nil
}

// validateAuthQuotasEnvelope proves a 200 body is a real auth-quotas page
// before it can count as complete: an error envelope or an unrelated object
// such as {"error":"x"} or {"data":[]} decodes to zero values and would
// otherwise read as a legitimately empty account list and replace a good
// snapshot. A genuine empty result still passes: items is a present empty
// array, page=1, total=0, total_pages=1 (credit-manager clamps total_pages to
// at least 1).
func validateAuthQuotasEnvelope(decoded authQuotasResponse, requestedPage, requestedPageSize int) error {
	if decoded.Items == nil {
		return fmt.Errorf("auth-quotas response missing items array")
	}
	if decoded.PageSize < 1 {
		return fmt.Errorf("auth-quotas response has no positive page_size")
	}
	if decoded.Page != requestedPage {
		return fmt.Errorf("auth-quotas response page %d does not match requested page %d", decoded.Page, requestedPage)
	}
	if decoded.Total < 0 || decoded.TotalPages < 1 || decoded.Page > decoded.TotalPages {
		return fmt.Errorf("auth-quotas response pagination is incoherent")
	}
	if len(decoded.Items) > decoded.PageSize || len(decoded.Items) > decoded.Total {
		return fmt.Errorf("auth-quotas response carries more items than its pagination allows")
	}
	return nil
}

// pseudonymize labels one upstream account with the keyed pseudonym, so the
// label cannot be confirmed from a guessed auth id or auth index.
func pseudonymize(item authQuotasItem, pseudonyms *Pseudonymizer) ConnectedAccount {
	out := ConnectedAccount{
		Pseudonym:     pseudonyms.Account(item.AuthID, item.AuthIndex),
		Provider:      item.Provider,
		Status:        item.Status,
		Plan:          item.Plan,
		LastSuccessAt: item.LastSuccessAt,
		Windows:       make([]ConnectedQuotaWindow, 0, len(item.Windows)),
		JoinAuthIndex: item.AuthIndex,
	}
	for _, window := range coworkerWindows(item.Windows, time.Now()) {
		out.Windows = append(out.Windows, ConnectedQuotaWindow{
			ID: window.ID, Label: window.Label, Unit: window.Unit,
			Used: window.Used, Remaining: window.Remaining, Limit: window.Limit,
			UsedRatio: window.UsedRatio, ResetsAt: window.ResetsAt, Partial: window.Partial,
			DurationSeconds: window.DurationSeconds, Scope: safeWindowScope(window.Scope),
		})
	}
	return out
}

// retiredWindowIDs are codename windows that must never reach the browser.
var retiredWindowIDs = map[string]struct{}{
	"seven_day_omelette": {},
	"iguana_necktie":     {},
}

// coworkerWindows keeps, per window id, the windows a viewer should see: every
// current window (no reset, or a reset after now), or, when none is current,
// the newest ended non-partial cycle. Credit Manager returns ended cycles as
// history for its own week picker; shown beside a current window they read as
// extra limits. Input order is preserved.
func coworkerWindows(windows []authQuotasWindow, now time.Time) []authQuotasWindow {
	visible := make([]authQuotasWindow, 0, len(windows))
	for _, window := range windows {
		if _, retired := retiredWindowIDs[window.ID]; !retired {
			visible = append(visible, window)
		}
	}
	hasCurrent := make(map[string]bool, len(visible))
	for _, window := range visible {
		if isCurrentWindow(window, now) {
			hasCurrent[window.ID] = true
		}
	}
	newestEnded := make(map[string]int, len(visible))
	for index, window := range visible {
		if hasCurrent[window.ID] || window.Partial || isCurrentWindow(window, now) {
			continue
		}
		best, seen := newestEnded[window.ID]
		if !seen || window.ResetsAt.After(*visible[best].ResetsAt) {
			newestEnded[window.ID] = index
		}
	}
	out := make([]authQuotasWindow, 0, len(visible))
	for index, window := range visible {
		if isCurrentWindow(window, now) {
			out = append(out, window)
			continue
		}
		if chosen, seen := newestEnded[window.ID]; seen && chosen == index {
			out = append(out, window)
		}
	}
	return out
}

func isCurrentWindow(window authQuotasWindow, now time.Time) bool {
	return window.ResetsAt == nil || window.ResetsAt.After(now)
}

// safeWindowScope passes only the scopes credit-manager defines, so upstream free
// text cannot cross the boundary through this field.
func safeWindowScope(scope string) string {
	switch scope {
	case "account", "model", "model_pool", "product":
		return scope
	default:
		return ""
	}
}
