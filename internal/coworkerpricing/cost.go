package coworkerpricing

import (
	"encoding/json"
	"math"
	"strings"
	"time"

	"cpa-usage-keeper/internal/coworkerupstream"
	"cpa-usage-keeper/internal/entities"
)

// CostEngine prices events from the effective contract only. The arithmetic
// mirrors money.CostFor/CostForTiered exactly — per-class ceil rounding in
// micro-USD — and the shared cost vectors in credit-manager are the oracle
// both sides are tested against. Raw rulebook interpretation never happens
// here; the contract arrives pre-resolved from credit-manager.
// (ref: DL-005)
type CostEngine struct {
	store      *SnapshotStore
	staleAfter time.Duration
	now        func() time.Time
}

func NewCostEngine(store *SnapshotStore, staleAfter time.Duration) *CostEngine {
	return &CostEngine{store: store, staleAfter: staleAfter, now: time.Now}
}

// Cost status values are the four persisted states; NULL on legacy rows is
// derived from cost_available by readers. final and provisional carry an
// amount (cost_available=true); unknown and pending carry none.
// (ref: DL-001)
const (
	CostStatusFinal       = "final"
	CostStatusUnknown     = "unknown"
	CostStatusProvisional = "provisional"
	CostStatusPending     = "pending"
)

// CostForEvent computes insertion-time cost and cost status. A fresh snapshot
// containing the pair yields final or unknown; a fresh snapshot lacking the
// pair yields pending; a stale snapshot with a usable prior rate yields
// provisional at that rate; everything else stays pending so it can be
// reconciled after recovery. (ref: DL-002)
func (e *CostEngine) CostForEvent(event *entities.UsageEvent) (int64, string, string) {
	snapshot, found, err := e.store.Current()
	if err != nil || !found {
		return 0, CostStatusPending, ""
	}
	cost, status := e.costForSnapshot(event, snapshot, e.now())
	return cost, status, snapshot.Revision
}

// costForSnapshot resolves one event against an already-loaded snapshot,
// applying the DL-002 matrix given snapshot age.
func (e *CostEngine) costForSnapshot(event *entities.UsageEvent, snapshot Snapshot, now time.Time) (int64, string) {
	var items []coworkerupstream.EffectiveItem
	if err := json.Unmarshal(snapshot.ItemsJSON, &items); err != nil {
		return 0, CostStatusPending
	}
	item, ok := findEffectiveItem(items, event.Provider, event.Model)
	if snapshot.Age(now) > e.staleAfter {
		if !ok {
			return 0, CostStatusPending
		}
		cost, usable := usableRateCost(event, item, tokenUsageOf(event))
		if !usable {
			return 0, CostStatusPending
		}
		return cost, CostStatusProvisional
	}
	if !ok {
		// Absence from a valid fresh answer means the pair was not asked yet.
		return 0, CostStatusPending
	}
	cost, usable := usableRateCost(event, item, tokenUsageOf(event))
	if !usable {
		return 0, CostStatusUnknown
	}
	return cost, CostStatusFinal
}

// usableRateCost returns a priced amount for an allowed item with an explicit
// non-per-image price; per-image and arithmetic overflow are not honestly
// priceable from the coworker event stream.
func usableRateCost(event *entities.UsageEvent, item coworkerupstream.EffectiveItem, usage tokenUsage) (int64, bool) {
	if !item.Allowed || item.Price == nil {
		return 0, false
	}
	if item.Price.BillingMode == billingPerImage {
		return 0, false
	}
	switch item.Status {
	case "priced", "default_priced", "allowed_zero":
	default:
		return 0, false
	}
	price := selectTieredPrice(*item.Price, item.Tiers, usage, event.EffectiveServiceTier)
	cost, overflow := costMicroUSD(usage, price, event.Model, event.Provider)
	if overflow {
		return 0, false
	}
	return cost, true
}

func findEffectiveItem(items []coworkerupstream.EffectiveItem, provider, model string) (coworkerupstream.EffectiveItem, bool) {
	provider = strings.TrimSpace(provider)
	for _, item := range items {
		if item.Model == model && strings.TrimSpace(item.Provider) == provider {
			return item, true
		}
	}
	// Empty provider in the event matches the initial-settlement path meaning:
	// contract pairs with empty provider apply.
	for _, item := range items {
		if item.Model == model && strings.TrimSpace(item.Provider) == "" {
			return item, true
		}
	}
	return coworkerupstream.EffectiveItem{}, false
}

type tokenUsage struct {
	input, output, cached, cacheRead, cacheCreation, images int64
}

func tokenUsageOf(event *entities.UsageEvent) tokenUsage {
	return tokenUsage{
		input:         event.InputTokens,
		output:        event.OutputTokens,
		cached:        event.CachedTokens,
		cacheRead:     event.CacheReadTokens,
		cacheCreation: event.CacheCreationTokens,
	}
}

const (
	accountingInputExcludesCache = "input_excludes_cache"
	accountingInputIncludesCache = "input_includes_cache"
	billingPerImage              = "per_image"
	tokensPerMTok                = 1_000_000
)

// selectTieredPrice mirrors money.SelectPrice: a matching service tier wins,
// otherwise the highest matching context threshold, otherwise the base card.
func selectTieredPrice(base coworkerupstream.EffectivePriceDimensions, tiers []coworkerupstream.EffectiveTier, usage tokenUsage, serviceTier string) coworkerupstream.EffectivePriceDimensions {
	if base.BillingMode == billingPerImage || len(tiers) == 0 {
		return base
	}
	if service := normalizeServiceTier(serviceTier); service != "" {
		for _, tier := range tiers {
			if tier.Kind != "service" {
				continue
			}
			if serviceMatches(tier.Service, service) {
				return overlayRates(base, tier.Price)
			}
		}
	}
	tokens := contextTokens(usage, base.AccountingMode)
	var best *coworkerupstream.EffectiveTier
	for i := range tiers {
		tier := &tiers[i]
		if tier.Kind != "context" || tier.Threshold <= 0 || tokens < tier.Threshold {
			continue
		}
		if best == nil || tier.Threshold > best.Threshold {
			best = tier
		}
	}
	if best != nil {
		return overlayRates(base, best.Price)
	}
	return base
}

// costMicroUSD mirrors money.CostFor/Cost exactly: the accounting mode is
// resolved from the explicit contract value or the model/provider identity
// (Anthropic excludes cache from input, everyone else includes it), cache
// read falls back to the cached counter and price, and every class rounds
// upward so positive priced usage is never free.
func costMicroUSD(usage tokenUsage, price coworkerupstream.EffectivePriceDimensions, model, provider string) (cost int64, overflow bool) {
	// 负值是上游数据畸形或契约漂移的证据：money.Cost 对它直接报错、结算
	// 视为计价失败，这里同样拒绝产出数字——填进 mulDivCeil 反而会捏造出
	// 一个正的 micro-USD 并被标记为可用。
	if hasNegativeValue(usage, price) {
		return 0, true
	}
	if price.BillingMode == billingPerImage {
		images := usage.images
		if images <= 0 {
			images = 1
		}
		if price.PerImage == 0 {
			// Zero per-image price is a legitimate free price, matching
			// money.costPerImage: cost zero with cost_available=true.
			return 0, false
		}
		if price.PerImage > math.MaxInt64/images {
			return 0, true
		}
		return images * price.PerImage, false
	}

	mode := resolveAccountingMode(price.AccountingMode, model, provider)
	cacheRead := usage.cacheRead
	if cacheRead == 0 {
		cacheRead = usage.cached
	}
	billableInput := usage.input
	if mode == accountingInputIncludesCache {
		cacheTokens := saturatingAdd(cacheRead, usage.cacheCreation)
		if billableInput > cacheTokens {
			billableInput -= cacheTokens
		} else {
			billableInput = 0
		}
	}
	cacheReadPrice := price.CacheRead
	if cacheReadPrice == 0 {
		cacheReadPrice = price.Cached
	}
	pairs := []struct {
		tokens int64
		price  int64
	}{
		{billableInput, price.Input},
		{usage.output, price.Output},
		{cacheRead, cacheReadPrice},
		{usage.cacheCreation, price.CacheCreation},
	}
	var total int64
	for _, pair := range pairs {
		part, overflow := mulDivCeil(pair.tokens, pair.price, tokensPerMTok)
		if overflow {
			return 0, true
		}
		if part > math.MaxInt64-total {
			return 0, true
		}
		total += part
	}
	return total, false
}

func mulDivCeil(a, b, divisor int64) (int64, bool) {
	if a == 0 || b == 0 {
		return 0, false
	}
	quotient, remainder := a/divisor, a%divisor
	if quotient > math.MaxInt64/b {
		return 0, true
	}
	result := quotient * b
	if remainder > math.MaxInt64/b {
		return 0, true
	}
	fraction := remainder * b
	add := fraction / divisor
	if fraction%divisor != 0 {
		add++
	}
	if add > math.MaxInt64-result {
		return 0, true
	}
	return result + add, false
}

// hasNegativeValue mirrors the money validation contract: any negative
// token counter or price dimension makes the input unpriceable.
func hasNegativeValue(usage tokenUsage, price coworkerupstream.EffectivePriceDimensions) bool {
	if usage.input < 0 || usage.output < 0 || usage.cached < 0 || usage.cacheRead < 0 || usage.cacheCreation < 0 || usage.images < 0 {
		return true
	}
	return price.Input < 0 || price.Output < 0 || price.Reasoning < 0 || price.Cached < 0 ||
		price.CacheRead < 0 || price.CacheCreation < 0 || price.PerImage < 0
}

func saturatingAdd(left, right int64) int64 {
	if left > math.MaxInt64-right {
		return math.MaxInt64
	}
	return left + right
}

// contextTokens mirrors money.ContextTokens: the mode resolution there uses
// empty model/provider, so an unset mode behaves as includes-cache.
func contextTokens(usage tokenUsage, accountingMode string) int64 {
	cacheRead := usage.cacheRead
	if cacheRead == 0 {
		cacheRead = usage.cached
	}
	if resolveAccountingMode(accountingMode, "", "") == accountingInputExcludesCache {
		return saturatingAdd(usage.input, saturatingAdd(cacheRead, usage.cacheCreation))
	}
	if usage.input > 0 {
		return usage.input
	}
	return saturatingAdd(cacheRead, usage.cacheCreation)
}

// defaultAccountingMode mirrors money.DefaultAccountingMode: Anthropic and
// Claude identities exclude cache from input; every other provider includes
// cache in input.
func defaultAccountingMode(model, provider string) string {
	provider = strings.ToLower(strings.TrimSpace(provider))
	model = strings.ToLower(strings.TrimSpace(model))
	if provider == "anthropic" || provider == "claude" || strings.Contains(model, "claude") || strings.Contains(model, "anthropic") {
		return accountingInputExcludesCache
	}
	return accountingInputIncludesCache
}

// resolveAccountingMode mirrors money.ResolveAccountingMode: an explicit
// contract mode wins; empty resolves from the model/provider identity.
func resolveAccountingMode(mode, model, provider string) string {
	switch strings.TrimSpace(mode) {
	case accountingInputExcludesCache, accountingInputIncludesCache:
		return strings.TrimSpace(mode)
	default:
		return defaultAccountingMode(model, provider)
	}
}

func normalizeServiceTier(value string) string {
	value = strings.ToLower(strings.TrimSpace(value))
	value = strings.ReplaceAll(value, "_", "-")
	value = strings.ReplaceAll(value, " ", "-")
	switch value {
	case "", "default", "auto", "standard", "on-demand", "scale":
		return ""
	case "prio":
		return "priority"
	default:
		return value
	}
}

func serviceMatches(configured, actual string) bool {
	actual = normalizeServiceTier(actual)
	if actual == "" {
		return false
	}
	for _, part := range strings.Split(configured, ",") {
		if normalizeServiceTier(part) == actual {
			return true
		}
	}
	return false
}

func overlayRates(base, overlay coworkerupstream.EffectivePriceDimensions) coworkerupstream.EffectivePriceDimensions {
	out := base
	if overlay.Input != 0 {
		out.Input = overlay.Input
	}
	if overlay.Output != 0 {
		out.Output = overlay.Output
	}
	if overlay.Reasoning != 0 {
		out.Reasoning = overlay.Reasoning
	}
	if overlay.Cached != 0 {
		out.Cached = overlay.Cached
	}
	if overlay.CacheRead != 0 {
		out.CacheRead = overlay.CacheRead
	}
	if overlay.CacheCreation != 0 {
		out.CacheCreation = overlay.CacheCreation
	}
	return out
}
