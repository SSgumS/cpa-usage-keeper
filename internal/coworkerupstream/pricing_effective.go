package coworkerupstream

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/url"
)

// Effective pricing types mirror the credit-manager contract exactly; the
// allowlist decoder rejects unknown fields because contract drift must fail
// the sync round, never degrade into a partial snapshot.
type EffectivePair struct {
	Provider string `json:"provider"`
	Model    string `json:"model"`
}

type EffectivePriceDimensions struct {
	Input          int64  `json:"input"`
	Output         int64  `json:"output"`
	Reasoning      int64  `json:"reasoning"`
	Cached         int64  `json:"cached"`
	CacheRead      int64  `json:"cache_read"`
	CacheCreation  int64  `json:"cache_creation"`
	AccountingMode string `json:"accounting_mode,omitempty"`
	BillingMode    string `json:"billing_mode,omitempty"`
	PerImage       int64  `json:"per_image,omitempty"`
}

type EffectiveTier struct {
	Kind      string                   `json:"kind"`
	Label     string                   `json:"label,omitempty"`
	Threshold int64                    `json:"threshold,omitempty"`
	Service   string                   `json:"service,omitempty"`
	Price     EffectivePriceDimensions `json:"price"`
}

type EffectiveItem struct {
	Provider string                    `json:"provider"`
	Model    string                    `json:"model"`
	Status   string                    `json:"status"`
	Allowed  bool                      `json:"allowed"`
	RuleID   *string                   `json:"rule_id"`
	Price    *EffectivePriceDimensions `json:"price,omitempty"`
	Tiers    []EffectiveTier           `json:"tiers,omitempty"`
}

type EffectiveResponse struct {
	Revision string          `json:"revision"`
	Items    []EffectiveItem `json:"items"`
}

// FetchEffectivePricing POSTs the pair set to pricing/effective. Any error,
// non-200 status, or malformed body is a hard failure: the caller retains the
// previous complete snapshot and never accepts a partial one.
// (ref: DL-005, DL-006)
func (c *Client) FetchEffectivePricing(ctx context.Context, pairs []EffectivePair) (EffectiveResponse, error) {
	if len(pairs) > 1000 {
		return EffectiveResponse{}, fmt.Errorf("at most 1000 provider/model pairs per effective pricing request")
	}
	body, err := json.Marshal(map[string]any{"items": pairs})
	if err != nil {
		return EffectiveResponse{}, fmt.Errorf("encode effective pricing request: %w", err)
	}
	payload, status, err := c.doAdmin(ctx, http.MethodPost, "credit-manager/pricing/effective", url.Values{}, body)
	if err != nil {
		return EffectiveResponse{}, err
	}
	if status != http.StatusOK {
		// Raw upstream error bodies never propagate: they can carry internal
		// detail, and the sync contract only needs the failure class.
		return EffectiveResponse{}, fmt.Errorf("effective pricing upstream status %d", status)
	}
	var response EffectiveResponse
	if err := decodeAllowlist(payload, &response); err != nil {
		return EffectiveResponse{}, err
	}
	if response.Revision == "" || len(response.Revision) < len("sha256:") {
		return EffectiveResponse{}, fmt.Errorf("effective pricing response missing revision")
	}
	for _, item := range response.Items {
		if err := validateEffectiveItem(item); err != nil {
			return EffectiveResponse{}, err
		}
	}
	return response, nil
}

// validateEffectiveItem enforces the contract invariants: disabled winners
// carry no price, default pricing carries no rule id, unknown statuses fail.
func validateEffectiveItem(item EffectiveItem) error {
	switch item.Status {
	case "priced", "allowed_zero", "default_priced":
		if item.Price == nil {
			return fmt.Errorf("effective item %s status %s missing price", item.Model, item.Status)
		}
	case "disabled", "denied":
		if item.Price != nil {
			return fmt.Errorf("effective item %s status %s must not carry a price", item.Model, item.Status)
		}
	default:
		return fmt.Errorf("effective item %s has unknown status %q", item.Model, item.Status)
	}
	if item.Status == "default_priced" && item.RuleID != nil {
		return fmt.Errorf("default_priced item %s must carry rule_id null", item.Model)
	}
	return nil
}
