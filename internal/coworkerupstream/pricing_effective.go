package coworkerupstream

import (
	"context"
	"encoding/json"
	"fmt"
	"math"
	"net/http"
	"net/url"
	"strings"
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
	// Set only on the pair items of a stored snapshot, which follow the name items: a reader that
	// knows names only takes the first match.
	BackendModel string           `json:"backend_model,omitempty"`
	Segments     []PricingSegment `json:"segments,omitempty"`
}

type EffectiveResponse struct {
	Revision string          `json:"revision"`
	Items    []EffectiveItem `json:"items"`
	// Resolved is nil when credit-manager does not resolve backend pricing.
	Resolved []ResolvedPair `json:"resolved"`
}

// EffectiveBackendPair is a requested name and the model that served it.
type EffectiveBackendPair struct {
	Model        string `json:"model"`
	BackendModel string `json:"backend_model"`
}

type ResolvedPair struct {
	Model        string           `json:"model"`
	BackendModel string           `json:"backend_model"`
	Segments     []PricingSegment `json:"segments"`
}

// PricingSegment statuses and bases of the resolve contract.
const (
	SegmentPriced   = "priced"
	SegmentUnpriced = "unpriced"
	SegmentRuleLost = "rule_lost"

	BasisRequested = "requested"
	BasisBackend   = "backend"
	BasisDefault   = "default"
	BasisNone      = "none"
)

// PricingSegment is one stretch of time with a constant price for a pair. It covers times before
// UntilUnixMS; the last segment has none.
type PricingSegment struct {
	UntilUnixMS *int64                    `json:"until_unix_ms,omitempty"`
	Status      string                    `json:"status"`
	Basis       string                    `json:"basis"`
	RuleID      *string                   `json:"rule_id"`
	PricedModel string                    `json:"priced_model,omitempty"`
	Price       *EffectivePriceDimensions `json:"price,omitempty"`
	Tiers       []EffectiveTier           `json:"tiers,omitempty"`
}

// FetchEffectivePricing POSTs the pair set to pricing/effective. Any error,
// non-200 status, or malformed body is a hard failure: the caller retains the
// previous complete snapshot and never accepts a partial one.
// (ref: DL-005, DL-006)
func (c *Client) FetchEffectivePricing(ctx context.Context, pairs []EffectivePair) (EffectiveResponse, error) {
	return c.fetchPricing(ctx, pairs, nil)
}

// fetchPricing also asks to resolve backend pairs when resolve is not nil.
func (c *Client) fetchPricing(ctx context.Context, pairs []EffectivePair, resolve []EffectiveBackendPair) (EffectiveResponse, error) {
	if len(pairs) > 1000 || len(resolve) > 1000 {
		return EffectiveResponse{}, fmt.Errorf("at most 1000 provider/model pairs per effective pricing request")
	}
	request := map[string]any{"items": pairs}
	if resolve != nil {
		request["resolve"] = resolve
	}
	body, err := json.Marshal(request)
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
	for i, item := range response.Items {
		if err := validateEffectiveItem(item); err != nil {
			return EffectiveResponse{}, err
		}
		response.Items[i].BackendModel, response.Items[i].Segments = "", nil
	}
	if resolve == nil {
		response.Resolved = nil
	}
	for _, pair := range response.Resolved {
		if err := validateResolvedPair(pair); err != nil {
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

func validateResolvedPair(pair ResolvedPair) error {
	if pair.Model == "" || len(pair.Segments) == 0 {
		return fmt.Errorf("resolved pair %q needs a model and segments", pair.Model)
	}
	previous := int64(math.MinInt64)
	for i, segment := range pair.Segments {
		last := i == len(pair.Segments)-1
		if last != (segment.UntilUnixMS == nil) {
			return fmt.Errorf("resolved pair %s: only the last segment is open", pair.Model)
		}
		if !last {
			if *segment.UntilUnixMS <= previous {
				return fmt.Errorf("resolved pair %s: segment times must rise", pair.Model)
			}
			previous = *segment.UntilUnixMS
		}
		switch segment.Status {
		case SegmentPriced:
			if segment.Price == nil || segment.PricedModel == "" {
				return fmt.Errorf("resolved pair %s: priced segment needs a price and a priced model", pair.Model)
			}
			switch segment.Basis {
			case BasisRequested, BasisBackend, BasisDefault:
			default:
				return fmt.Errorf("resolved pair %s: priced segment has basis %q", pair.Model, segment.Basis)
			}
			if err := validatePriceDimensions(pair.Model, *segment.Price); err != nil {
				return err
			}
			for _, tier := range segment.Tiers {
				if err := validatePriceDimensions(pair.Model, tier.Price); err != nil {
					return err
				}
			}
		case SegmentUnpriced, SegmentRuleLost:
			if segment.Price != nil || len(segment.Tiers) > 0 || segment.Basis != BasisNone {
				return fmt.Errorf("resolved pair %s: %s segment must carry basis none and no price", pair.Model, segment.Status)
			}
		default:
			return fmt.Errorf("resolved pair %s has unknown status %q", pair.Model, segment.Status)
		}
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
		Resolved []struct {
			Model    string `json:"model"`
			Segments []struct {
				Price wirePrice `json:"price"`
				Tiers []struct {
					Price wirePrice `json:"price"`
				} `json:"tiers"`
			} `json:"segments"`
		} `json:"resolved"`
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
	for _, pair := range wire.Resolved {
		for _, segment := range pair.Segments {
			if segment.Price != nil {
				if err := check(pair.Model, segment.Price); err != nil {
					return err
				}
			}
			for _, tier := range segment.Tiers {
				if err := check(pair.Model, tier.Price); err != nil {
					return err
				}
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

// effectivePricingBatchSize is the credit-manager per-request pair cap; larger
// pair sets are split so older models are never dropped by truncation.
const effectivePricingBatchSize = 1000

// FetchEffectivePricingBatched resolves every requested pair by name. See FetchPricingBatched.
func (c *Client) FetchEffectivePricingBatched(ctx context.Context, pairs []EffectivePair) (EffectiveResponse, error) {
	return c.FetchPricingBatched(ctx, pairs, nil)
}

// FetchPricingBatched asks for names, and for backend pairs when resolve is not nil, across batches
// of at most 1000 each. Every batch must report the same revision and answer each entry exactly
// once; a revision drift retries the whole round once so a mixed-revision snapshot can never be
// assembled. (ref: DL-004)
func (c *Client) FetchPricingBatched(ctx context.Context, pairs []EffectivePair, resolve []EffectiveBackendPair) (EffectiveResponse, error) {
	unique := dedupeEffectivePairs(pairs)
	if resolve != nil {
		resolve = dedupeBackendPairs(resolve)
	}
	for attempt := 0; attempt < 2; attempt++ {
		response, drifted, err := c.fetchEffectivePricingRound(ctx, unique, resolve)
		if err != nil {
			return EffectiveResponse{}, err
		}
		if !drifted {
			return response, nil
		}
	}
	return EffectiveResponse{}, fmt.Errorf("effective pricing revision drifted across batches after retry")
}

func (c *Client) fetchEffectivePricingRound(ctx context.Context, pairs []EffectivePair, resolve []EffectiveBackendPair) (EffectiveResponse, bool, error) {
	merged := EffectiveResponse{Items: []EffectiveItem{}}
	// Empty input still resolves the current revision through one call.
	for start := 0; start == 0 || start < len(pairs) || start < len(resolve); start += effectivePricingBatchSize {
		names := batchOf(pairs, start)
		var asked []EffectiveBackendPair
		if resolve != nil {
			asked = batchOf(resolve, start)
		}
		response, err := c.fetchPricing(ctx, names, asked)
		if err != nil {
			return EffectiveResponse{}, false, err
		}
		if start == 0 {
			merged.Revision = response.Revision
			if response.Resolved != nil {
				merged.Resolved = []ResolvedPair{}
			}
		} else if response.Revision != merged.Revision {
			return EffectiveResponse{}, true, nil
		}
		if err := validateEffectiveBatchCoverage(names, response.Items); err != nil {
			return EffectiveResponse{}, false, err
		}
		if (response.Resolved != nil) != (merged.Resolved != nil) {
			return EffectiveResponse{}, false, fmt.Errorf("effective pricing batches disagree on resolving backend pairs")
		}
		if response.Resolved != nil {
			if err := validateResolvedCoverage(asked, response.Resolved); err != nil {
				return EffectiveResponse{}, false, err
			}
			merged.Resolved = append(merged.Resolved, response.Resolved...)
		}
		merged.Items = append(merged.Items, response.Items...)
	}
	return merged, false, nil
}

// batchOf returns the batch that begins at start; it is empty, not nil, past the end.
func batchOf[T any](all []T, start int) []T {
	if start >= len(all) {
		return []T{}
	}
	return all[start:min(start+effectivePricingBatchSize, len(all))]
}

func dedupeBackendPairs(pairs []EffectiveBackendPair) []EffectiveBackendPair {
	seen := make(map[EffectiveBackendPair]struct{}, len(pairs))
	out := make([]EffectiveBackendPair, 0, len(pairs))
	for _, pair := range pairs {
		pair.Model, pair.BackendModel = strings.TrimSpace(pair.Model), strings.TrimSpace(pair.BackendModel)
		if pair.Model == "" {
			continue
		}
		if _, exists := seen[pair]; exists {
			continue
		}
		seen[pair] = struct{}{}
		out = append(out, pair)
	}
	return out
}

func validateResolvedCoverage(requested []EffectiveBackendPair, resolved []ResolvedPair) error {
	remaining := make(map[EffectiveBackendPair]bool, len(requested))
	for _, pair := range requested {
		remaining[pair] = true
	}
	for _, pair := range resolved {
		key := EffectiveBackendPair{Model: pair.Model, BackendModel: pair.BackendModel}
		if !remaining[key] {
			return fmt.Errorf("effective pricing response carried an unexpected or repeated pair for %q", pair.Model)
		}
		delete(remaining, key)
	}
	if len(remaining) > 0 {
		return fmt.Errorf("effective pricing response missing %d resolved pairs", len(remaining))
	}
	return nil
}

func dedupeEffectivePairs(pairs []EffectivePair) []EffectivePair {
	seen := make(map[string]struct{}, len(pairs))
	out := make([]EffectivePair, 0, len(pairs))
	for _, pair := range pairs {
		// credit-manager trims both names before it answers and rejects a blank model, so send
		// what it will echo: one odd name must not fail the whole round.
		normalized := EffectivePair{Provider: strings.TrimSpace(pair.Provider), Model: strings.TrimSpace(pair.Model)}
		if normalized.Model == "" {
			continue
		}
		key := effectivePairKey(normalized.Provider, normalized.Model)
		if _, exists := seen[key]; exists {
			continue
		}
		seen[key] = struct{}{}
		out = append(out, normalized)
	}
	return out
}

// validateEffectiveBatchCoverage requires each requested pair to be answered
// exactly once, with no extra items; provider compares trimmed and model
// compares exactly, matching credit-manager's projection.
func validateEffectiveBatchCoverage(requested []EffectivePair, items []EffectiveItem) error {
	remaining := make(map[string]struct{}, len(requested))
	for _, pair := range requested {
		remaining[effectivePairKey(pair.Provider, pair.Model)] = struct{}{}
	}
	seen := make(map[string]struct{}, len(items))
	for _, item := range items {
		key := effectivePairKey(item.Provider, item.Model)
		if _, requestedKey := remaining[key]; !requestedKey {
			return fmt.Errorf("effective pricing response carried unexpected item %q", item.Model)
		}
		if _, duplicate := seen[key]; duplicate {
			return fmt.Errorf("effective pricing response repeated item %q", item.Model)
		}
		seen[key] = struct{}{}
	}
	if len(seen) != len(remaining) {
		return fmt.Errorf("effective pricing response missing %d requested pairs", len(remaining)-len(seen))
	}
	return nil
}

func effectivePairKey(provider, model string) string {
	return strings.TrimSpace(provider) + "\x00" + model
}
