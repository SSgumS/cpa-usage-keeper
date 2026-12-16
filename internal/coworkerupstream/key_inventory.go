package coworkerupstream

import (
	"context"
	"encoding/base32"
	"fmt"
	"net/http"
	"net/url"
	"strings"
	"time"
)

const (
	keyInventoryPageSize = 100
	keyInventoryMaxPages = 1000
)

// KeyInventoryItem is the allowlisted projection of one credit-manager key:
// only public identity and lifecycle metadata, never key material or policy.
// (ref: DL-007, DL-008)
type KeyInventoryItem struct {
	KeyID        string
	KID          string
	Enabled      bool
	RevokedAt    *time.Time
	ExpiresAt    *time.Time
	KeyCreatedAt time.Time
}

// KeyInventoryFetcher is the minimal surface the inventory runner depends on;
// tests can substitute a fake without HTTP.
type KeyInventoryFetcher interface {
	FetchKeyInventory(ctx context.Context) ([]KeyInventoryItem, error)
}

type keyInventoryWireItem struct {
	ID        string     `json:"id"`
	Kid       string     `json:"kid"`
	Enabled   *bool      `json:"enabled"`
	RevokedAt *time.Time `json:"revoked_at"`
	ExpiresAt *time.Time `json:"expires_at"`
	CreatedAt *time.Time `json:"created_at"`
}

type keyInventoryPage struct {
	Items      []keyInventoryWireItem `json:"items"`
	Page       *int                   `json:"page"`
	PageSize   *int                   `json:"page_size"`
	Total      *int64                 `json:"total"`
	TotalPages *int64                 `json:"total_pages"`
}

var keyInventoryKIDEncoding = base32.StdEncoding.WithPadding(base32.NoPadding)

func wellFormedKID(kid string) bool {
	if len(kid) != 16 {
		return false
	}
	for index := 0; index < len(kid); index++ {
		ch := kid[index]
		if !((ch >= 'a' && ch <= 'z') || (ch >= '2' && ch <= '7')) {
			return false
		}
	}
	decoded, err := keyInventoryKIDEncoding.DecodeString(strings.ToUpper(kid))
	return err == nil && len(decoded) == 10
}

// FetchKeyInventory walks credit-manager keys page_size=100 with the admin
// key and validates the whole round before returning it: every page must be
// 200 with matching page/page_size/total/total_pages echoes, unique ids must
// equal total, and kids must be unique and well-formed. Any torn round fails
// so the caller keeps the last healthy inventory.
// (ref: DL-008)
func (c *Client) FetchKeyInventory(ctx context.Context) ([]KeyInventoryItem, error) {
	items := make([]KeyInventoryItem, 0, keyInventoryPageSize)
	seenIDs := make(map[string]struct{})
	seenKIDs := make(map[string]struct{})
	var expectedTotal, expectedPages int64

	page := 1
	for {
		if page > keyInventoryMaxPages {
			return nil, fmt.Errorf("key inventory exceeded %d pages", keyInventoryMaxPages)
		}
		current, total, totalPages, err := c.fetchKeyInventoryPage(ctx, page)
		if err != nil {
			return nil, err
		}
		if page == 1 {
			expectedTotal, expectedPages = total, totalPages
			if expectedPages > keyInventoryMaxPages {
				return nil, fmt.Errorf("key inventory declared %d pages, above cap %d", expectedPages, keyInventoryMaxPages)
			}
			if expectedTotal == 0 && expectedPages == 0 {
				if len(current) != 0 {
					return nil, fmt.Errorf("key inventory page 1: items present for zero total")
				}
				return items, nil
			}
		} else if total != expectedTotal || totalPages != expectedPages {
			return nil, fmt.Errorf("key inventory page %d: total changed during round", page)
		}
		if len(current) == 0 {
			return nil, fmt.Errorf("key inventory page %d: empty page before completion", page)
		}
		for _, item := range current {
			if _, duplicate := seenIDs[item.KeyID]; duplicate {
				return nil, fmt.Errorf("key inventory page %d: duplicate key id", page)
			}
			if _, duplicate := seenKIDs[item.KID]; duplicate {
				return nil, fmt.Errorf("key inventory page %d: duplicate kid", page)
			}
			seenIDs[item.KeyID] = struct{}{}
			seenKIDs[item.KID] = struct{}{}
			items = append(items, item)
		}
		if int64(page) >= expectedPages {
			break
		}
		page++
	}
	if int64(len(items)) != expectedTotal {
		return nil, fmt.Errorf("key inventory incomplete: received %d of %d items", len(items), expectedTotal)
	}
	if int64(len(seenIDs)) != expectedTotal {
		return nil, fmt.Errorf("key inventory incomplete: unique key ids do not match total")
	}
	return items, nil
}

func (c *Client) fetchKeyInventoryPage(ctx context.Context, page int) ([]KeyInventoryItem, int64, int64, error) {
	query := url.Values{}
	query.Set("page", fmt.Sprintf("%d", page))
	query.Set("page_size", fmt.Sprintf("%d", keyInventoryPageSize))
	payload, status, err := c.doAdmin(ctx, http.MethodGet, "credit-manager/keys", query, nil)
	if err != nil {
		return nil, 0, 0, fmt.Errorf("key inventory page %d request failed: %w", page, err)
	}
	if status != http.StatusOK {
		return nil, 0, 0, fmt.Errorf("key inventory page %d upstream status %d", page, status)
	}
	var decoded keyInventoryPage
	if err := decodeAllowlist(payload, &decoded); err != nil {
		return nil, 0, 0, fmt.Errorf("key inventory page %d: %w", page, err)
	}
	if decoded.Page == nil || decoded.PageSize == nil || decoded.Total == nil || decoded.TotalPages == nil {
		return nil, 0, 0, fmt.Errorf("key inventory page %d: missing pagination echo", page)
	}
	if *decoded.Page != page || *decoded.PageSize != keyInventoryPageSize {
		return nil, 0, 0, fmt.Errorf("key inventory page %d: pagination echo mismatch", page)
	}
	if *decoded.Total < 0 || *decoded.TotalPages < 0 {
		return nil, 0, 0, fmt.Errorf("key inventory page %d: negative pagination count", page)
	}
	expectedPages := (*decoded.Total + keyInventoryPageSize - 1) / keyInventoryPageSize
	if *decoded.TotalPages != expectedPages {
		return nil, 0, 0, fmt.Errorf("key inventory page %d: total_pages disagrees with total", page)
	}
	if decoded.Items == nil {
		return nil, 0, 0, fmt.Errorf("key inventory page %d: missing items", page)
	}
	expectedItems := int64(keyInventoryPageSize)
	if *decoded.Total < int64(page)*keyInventoryPageSize {
		expectedItems = *decoded.Total - int64(page-1)*keyInventoryPageSize
		if expectedItems < 0 {
			expectedItems = 0
		}
	}
	if int64(len(decoded.Items)) != expectedItems {
		return nil, 0, 0, fmt.Errorf("key inventory page %d: item count does not match page slice", page)
	}
	out := make([]KeyInventoryItem, 0, len(decoded.Items))
	for _, item := range decoded.Items {
		projected, err := projectKeyInventoryItem(item)
		if err != nil {
			return nil, 0, 0, fmt.Errorf("key inventory page %d: %w", page, err)
		}
		out = append(out, projected)
	}
	return out, *decoded.Total, *decoded.TotalPages, nil
}

func projectKeyInventoryItem(item keyInventoryWireItem) (KeyInventoryItem, error) {
	if item.ID == "" {
		return KeyInventoryItem{}, fmt.Errorf("item missing id")
	}
	if !wellFormedKID(item.Kid) {
		return KeyInventoryItem{}, fmt.Errorf("item has malformed kid")
	}
	if item.Enabled == nil {
		return KeyInventoryItem{}, fmt.Errorf("item missing enabled")
	}
	if item.CreatedAt == nil || item.CreatedAt.IsZero() {
		return KeyInventoryItem{}, fmt.Errorf("item missing created_at")
	}
	return KeyInventoryItem{
		KeyID:        item.ID,
		KID:          item.Kid,
		Enabled:      *item.Enabled,
		RevokedAt:    item.RevokedAt,
		ExpiresAt:    item.ExpiresAt,
		KeyCreatedAt: *item.CreatedAt,
	}, nil
}
