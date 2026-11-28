package coworkerupstream

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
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

// authQuotasResponse is the strict upstream decode shape. Fields needed for
// pseudonymization are read here but never re-exported.
type authQuotasResponse struct {
	Items []struct {
		AuthID        string     `json:"auth_id"`
		AuthIndex     string     `json:"auth_index"`
		Provider      string     `json:"provider"`
		Status        string     `json:"status"`
		Plan          string     `json:"plan,omitempty"`
		LastSuccessAt *time.Time `json:"last_success_at,omitempty"`
		Windows       []struct {
			ID        string     `json:"id"`
			Label     string     `json:"label"`
			Unit      string     `json:"unit"`
			Used      *float64   `json:"used,omitempty"`
			Remaining *float64   `json:"remaining,omitempty"`
			Limit     *float64   `json:"limit,omitempty"`
			UsedRatio *float64   `json:"used_ratio,omitempty"`
			ResetsAt  *time.Time `json:"resets_at,omitempty"`
			Partial   bool       `json:"partial,omitempty"`
		} `json:"windows"`
	} `json:"items"`
	Page       int `json:"page"`
	PageSize   int `json:"page_size"`
	Total      int `json:"total"`
	TotalPages int `json:"total_pages"`
}

// FetchAuthQuotas walks pages with the admin key and NO q parameter — user
// input never reaches the upstream query because the adapter is allowlist-only.
// Pagination caps: page_size=24, at most 84 pages / 2000 accounts; hitting a
// cap or any error marks the result incomplete, and an incomplete fetch never
// replaces the previous complete snapshot downstream.
// (ref: DL-007)
func (c *Client) FetchAuthQuotas(ctx context.Context, pageSize, maxPages, maxAccounts int) (ConnectedAccountsPage, error) {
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
		for _, item := range decoded.Items {
			if len(result.Items) >= maxAccounts {
				result.Incomplete = true
				break
			}
			result.Items = append(result.Items, pseudonymize(item))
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

// pseudonymize derives a stable pseudonym from the upstream identity without
// exposing any part of it; the hash is not reversible and carries no index,
// name, email, or path information.
func pseudonymize(item struct {
	AuthID        string     `json:"auth_id"`
	AuthIndex     string     `json:"auth_index"`
	Provider      string     `json:"provider"`
	Status        string     `json:"status"`
	Plan          string     `json:"plan,omitempty"`
	LastSuccessAt *time.Time `json:"last_success_at,omitempty"`
	Windows       []struct {
		ID        string     `json:"id"`
		Label     string     `json:"label"`
		Unit      string     `json:"unit"`
		Used      *float64   `json:"used,omitempty"`
		Remaining *float64   `json:"remaining,omitempty"`
		Limit     *float64   `json:"limit,omitempty"`
		UsedRatio *float64   `json:"used_ratio,omitempty"`
		ResetsAt  *time.Time `json:"resets_at,omitempty"`
		Partial   bool       `json:"partial,omitempty"`
	} `json:"windows"`
}) ConnectedAccount {
	sum := sha256.Sum256([]byte(item.AuthID + "|" + item.AuthIndex))
	out := ConnectedAccount{
		Pseudonym:     "acct-" + hex.EncodeToString(sum[:])[:10],
		Provider:      item.Provider,
		Status:        item.Status,
		Plan:          item.Plan,
		LastSuccessAt: item.LastSuccessAt,
		Windows:       make([]ConnectedQuotaWindow, 0, len(item.Windows)),
	}
	for _, window := range item.Windows {
		out.Windows = append(out.Windows, ConnectedQuotaWindow{
			ID: window.ID, Label: window.Label, Unit: window.Unit,
			Used: window.Used, Remaining: window.Remaining, Limit: window.Limit,
			UsedRatio: window.UsedRatio, ResetsAt: window.ResetsAt, Partial: window.Partial,
		})
	}
	return out
}
