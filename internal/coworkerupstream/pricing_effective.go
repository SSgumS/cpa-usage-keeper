package coworkerupstream

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/url"
)

// Effective pricing types project the credit-manager contract; additive
// upstream fields are dropped at decode, while malformed or incoherent required
// fields must fail the sync round, never degrade into a partial snapshot.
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
	if response.Items == nil {
		return EffectiveResponse{}, fmt.Errorf("effective pricing response missing items")
	}
	if err := requireExplicitRates(payload); err != nil {
		return EffectiveResponse{}, err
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
	if item.Model == "" {
		return fmt.Errorf("effective item missing model")
	}
	switch item.Status {
	case "priced", "allowed_zero", "default_priced":
		if item.Price == nil {
			return fmt.Errorf("effective item %s status %s missing price", item.Model, item.Status)
		}
		if !item.Allowed {
			return fmt.Errorf("effective item %s status %s must be allowed", item.Model, item.Status)
		}
		if err := validatePriceDimensions(item.Model, *item.Price); err != nil {
			return err
		}
		if item.Status == "allowed_zero" && *item.Price != (EffectivePriceDimensions{}) {
			return fmt.Errorf("effective item %s status allowed_zero must carry an all-zero price", item.Model)
		}
		for _, tier := range item.Tiers {
			if err := validatePriceDimensions(item.Model, tier.Price); err != nil {
				return err
			}
		}
	case "disabled", "denied":
		if item.Price != nil {
			return fmt.Errorf("effective item %s status %s must not carry a price", item.Model, item.Status)
		}
		if item.Allowed {
			return fmt.Errorf("effective item %s status %s must not be allowed", item.Model, item.Status)
		}
	default:
		return fmt.Errorf("effective item %s has unknown status %q", item.Model, item.Status)
	}
	if item.Status == "default_priced" && item.RuleID != nil {
		return fmt.Errorf("default_priced item %s must carry rule_id null", item.Model)
	}
	return nil
}

// requiredRateKeys are always emitted by credit-manager (no omitempty). A
// missing or null key would decode to 0 and silently read as an explicit free
// rate, so presence is checked on the raw wire shape; per_image is optional.
var requiredRateKeys = []string{"input", "output", "reasoning", "cached", "cache_read", "cache_creation"}

func requireExplicitRates(payload []byte) error {
	type wirePrice = map[string]json.RawMessage
	var wire struct {
		Items []struct {
			Model string    `json:"model"`
			Price wirePrice `json:"price"`
			Tiers []struct {
				Price wirePrice `json:"price"`
			} `json:"tiers"`
		} `json:"items"`
	}
	if err := json.Unmarshal(payload, &wire); err != nil {
		return fmt.Errorf("upstream response shape drifted: %w", err)
	}
	check := func(model string, price wirePrice) error {
		for _, key := range requiredRateKeys {
			raw, present := price[key]
			if !present || string(raw) == "null" {
				return fmt.Errorf("effective item %s price missing explicit %s rate", model, key)
			}
		}
		return nil
	}
	for _, item := range wire.Items {
		if item.Price != nil {
			if err := check(item.Model, item.Price); err != nil {
				return err
			}
		}
		for _, tier := range item.Tiers {
			if err := check(item.Model, tier.Price); err != nil {
				return err
			}
		}
	}
	return nil
}

func validatePriceDimensions(model string, price EffectivePriceDimensions) error {
	switch price.BillingMode {
	case "", "token", "per_image":
	default:
		return fmt.Errorf("effective item %s has unknown billing_mode %q", model, price.BillingMode)
	}
	switch price.AccountingMode {
	case "", "input_excludes_cache", "input_includes_cache":
	default:
		return fmt.Errorf("effective item %s has unknown accounting_mode %q", model, price.AccountingMode)
	}
	for _, rate := range []int64{price.Input, price.Output, price.Reasoning, price.Cached, price.CacheRead, price.CacheCreation, price.PerImage} {
		if rate < 0 {
			return fmt.Errorf("effective item %s carries a negative micro-USD rate", model)
		}
	}
	return nil
}
