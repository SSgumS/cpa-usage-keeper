package api

import (
	"context"
	"errors"
	"net"
	"net/http"
	"slices"
	"sync"
	"time"

	"cpa-usage-keeper/internal/coworkerupstream"
	"github.com/gin-gonic/gin"
	"github.com/sirupsen/logrus"
)

// coworkerPersonalQuota proxies lookup/data with the SESSION's user key; the
// key comes from the bounded memory store, never from any client input.
// (ref: DL-004)
func coworkerPersonalQuota(upstream *coworkerupstream.Client) gin.HandlerFunc {
	return func(c *gin.Context) {
		entry, ok := coworkerKeyEntryFromContext(c)
		if !ok {
			c.JSON(http.StatusUnauthorized, gin.H{"error": "session key unavailable"})
			return
		}
		started := time.Now()
		quota, err := upstream.FetchPersonalQuota(c.Request.Context(), entry.key)
		if err != nil {
			// A browser that left the page cancels the fetch; that is not an upstream failure.
			if !errors.Is(c.Request.Context().Err(), context.Canceled) {
				logPersonalQuotaFailure(err, time.Since(started))
			}
			// upstream failure surfaces as 503 without raw error detail.
			c.JSON(http.StatusServiceUnavailable, gin.H{"error": "personal quota unavailable"})
			return
		}
		c.JSON(http.StatusOK, quota)
	}
}

// logPersonalQuotaFailure records only a classification: decode errors can
// quote raw upstream values, so err itself never reaches the log.
func logPersonalQuotaFailure(err error, elapsed time.Duration) {
	fields := logrus.Fields{"reason": "invalid_response", "elapsed_ms": elapsed.Milliseconds()}
	var statusErr *coworkerupstream.UpstreamStatusError
	var netErr net.Error
	switch {
	case errors.As(err, &statusErr):
		fields["reason"], fields["status"] = "upstream_status", statusErr.Status
	case errors.As(err, &netErr) && netErr.Timeout():
		fields["reason"] = "timeout"
	case errors.As(err, &netErr):
		fields["reason"] = "transport"
	}
	logrus.WithFields(fields).Warn("coworker personal quota unavailable")
}

// ConnectedAccountsCache is the server-side snapshot cache; incomplete fetches
// never replace the previous complete snapshot.
type ConnectedAccountsCache struct {
	// pseudonyms keys every browser-facing label of the cached snapshots; nil refuses the route.
	pseudonyms *coworkerupstream.Pseudonymizer
	// names titles the cards and backends; nil refuses the route.
	names      *CoworkerAccountNames
	mu         sync.RWMutex
	snapshot   *coworkerupstream.ConnectedAccountsPage
	complete   bool
	fetchedAt  time.Time
	staleAfter time.Duration
	// 最近一次抓取尝试的结果必须可见：只展示上一份完整快照会掩盖后续
	// 失败，运维看到的“新鲜但旧”的数据实际上是上游已经不可用的状态。
	lastAttemptAt       time.Time
	lastAttemptComplete bool
	attempted           bool
	// Inventory is tracked independently of quotas: a quota outage never
	// discards the last complete inventory, and vice versa.
	inventory                    *connectedInventorySnapshot
	inventoryAttempted           bool
	inventoryLastAttemptAt       time.Time
	inventoryLastAttemptComplete bool
}

// WithPseudonymizer installs the per-install key used for every label in the snapshots.
func (c *ConnectedAccountsCache) WithPseudonymizer(pseudonyms *coworkerupstream.Pseudonymizer) *ConnectedAccountsCache {
	c.pseudonyms = pseudonyms
	return c
}

// WithAccountNames installs the account names shown on the cards and routing backends.
func (c *ConnectedAccountsCache) WithAccountNames(names *CoworkerAccountNames) *ConnectedAccountsCache {
	c.names = names
	return c
}

// NewConnectedAccountsCache 应用15分钟默认过期阈值；spec 要求阈值可配置，
// 调用方传入非正值时回退到默认。后台刷新 runner 与路由必须共享同一个缓存实例。
func NewConnectedAccountsCache(staleAfter time.Duration) *ConnectedAccountsCache {
	if staleAfter <= 0 {
		staleAfter = 15 * time.Minute
	}
	return &ConnectedAccountsCache{staleAfter: staleAfter}
}

func (c *ConnectedAccountsCache) replaceIfComplete(page coworkerupstream.ConnectedAccountsPage) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.attempted = true
	c.lastAttemptAt = time.Now()
	c.lastAttemptComplete = !page.Incomplete
	if page.Incomplete {
		return
	}
	copy := page
	c.snapshot = &copy
	c.complete = true
	c.fetchedAt = page.FetchedAt
}

// recordFailedAttempt marks a fetch that never produced a page at all; the
// failure must be as visible as an incomplete one.
func (c *ConnectedAccountsCache) recordFailedAttempt() {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.attempted = true
	c.lastAttemptAt = time.Now()
	c.lastAttemptComplete = false
}

// replaceInventoryIfComplete stores a derived inventory snapshot; the caller
// only invokes it after a complete round, so the previous snapshot survives
// every failed refresh.
func (c *ConnectedAccountsCache) replaceInventoryIfComplete(snapshot connectedInventorySnapshot) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.inventoryAttempted = true
	c.inventoryLastAttemptAt = time.Now()
	c.inventoryLastAttemptComplete = !snapshot.modelsIncomplete
	if snapshot.modelsIncomplete && c.inventory != nil && !c.inventory.modelsIncomplete {
		return
	}
	if snapshot.strategyIncomplete && c.inventory != nil && c.inventory.routingStrategy != "" && c.inventory.routingStrategy != "unknown" {
		snapshot.routingStrategy = c.inventory.routingStrategy
	}
	c.inventory = &snapshot
}

func (c *ConnectedAccountsCache) recordFailedInventoryAttempt() {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.inventoryAttempted = true
	c.inventoryLastAttemptAt = time.Now()
	c.inventoryLastAttemptComplete = false
}

type connectedInventoryState struct {
	snapshot            *connectedInventorySnapshot
	attempted           bool
	lastAttemptAt       time.Time
	lastAttemptComplete bool
	stale               bool
}

func (c *ConnectedAccountsCache) currentInventory() connectedInventoryState {
	c.mu.RLock()
	defer c.mu.RUnlock()
	return connectedInventoryState{
		snapshot:            c.inventory,
		attempted:           c.inventoryAttempted,
		lastAttemptAt:       c.inventoryLastAttemptAt,
		lastAttemptComplete: c.inventoryLastAttemptComplete,
		stale:               c.inventory != nil && time.Since(c.inventory.fetchedAt) > c.staleAfter,
	}
}

// connectedAccountItem is the browser-facing row: the existing quota fields
// plus the inventory kind, displayable models and disabled flag.
type connectedAccountItem struct {
	coworkerupstream.ConnectedAccount
	Kind     string   `json:"kind"`
	Models   []string `json:"models"`
	Disabled bool     `json:"disabled,omitempty"`
	// authIndex keys the owner-scoped label in the handler; it is never serialized.
	authIndex string
}

// composeConnectedAccountItems joins quota rows to inventory rows by auth
// index. Quota rows without an inventory match are kept, never dropped.
func composeConnectedAccountItems(quotas []coworkerupstream.ConnectedAccount, inventory *connectedInventorySnapshot, pseudonyms *coworkerupstream.Pseudonymizer) ([]connectedAccountItem, bool) {
	if inventory == nil {
		seen := make(map[string]bool)
		ambiguous := false
		items := make([]connectedAccountItem, 0, len(quotas))
		for _, quota := range quotas {
			if quota.JoinAuthIndex != "" {
				if seen[quota.JoinAuthIndex] {
					ambiguous = true
				}
				seen[quota.JoinAuthIndex] = true
			}
			quota.Provider = safeQuotaOnlyProvider(quota.Provider, pseudonyms)
			items = append(items, connectedAccountItem{ConnectedAccount: quota, Kind: connectedInventoryKindAuth, Models: []string{}, authIndex: quota.JoinAuthIndex})
		}
		return items, ambiguous
	}
	quotaCounts := make(map[string]int)
	inventoryCounts := make(map[string]int)
	for _, quota := range quotas {
		if quota.JoinAuthIndex != "" {
			quotaCounts[quota.JoinAuthIndex]++
		}
	}
	for _, entry := range inventory.entries {
		if entry.AuthIndex != "" {
			inventoryCounts[entry.AuthIndex]++
		}
	}
	ambiguous := false
	for _, count := range quotaCounts {
		if count > 1 {
			ambiguous = true
		}
	}
	for _, count := range inventoryCounts {
		if count > 1 {
			ambiguous = true
		}
	}
	quotaByIndex := make(map[string]int, len(quotas))
	for index, quota := range quotas {
		if quota.JoinAuthIndex != "" {
			quotaByIndex[quota.JoinAuthIndex] = index
		}
	}
	used := make([]bool, len(quotas))
	items := make([]connectedAccountItem, 0, len(inventory.entries)+len(quotas))
	for _, entry := range inventory.entries {
		item := connectedAccountItem{Kind: entry.Kind, Models: entry.Models, Disabled: entry.Disabled, authIndex: entry.AuthIndex}
		if index, matched := quotaByIndex[entry.AuthIndex]; matched && quotaCounts[entry.AuthIndex] == 1 && inventoryCounts[entry.AuthIndex] == 1 && !used[index] {
			used[index] = true
			item.ConnectedAccount = quotas[index]
			item.Provider = entry.Provider
		} else {
			item.ConnectedAccount = coworkerupstream.ConnectedAccount{
				Pseudonym: entry.Pseudonym, Provider: entry.Provider, Status: entry.Status,
				Windows: []coworkerupstream.ConnectedQuotaWindow{},
			}
		}
		if item.Models == nil {
			item.Models = []string{}
		}
		items = append(items, item)
	}
	for index, quota := range quotas {
		if used[index] {
			continue
		}
		quota.Provider = safeQuotaOnlyProvider(quota.Provider, pseudonyms)
		items = append(items, connectedAccountItem{ConnectedAccount: quota, Kind: connectedInventoryKindAuth, Models: []string{}, authIndex: quota.JoinAuthIndex})
	}
	return items, ambiguous
}

// coworkerQuotaProviderTypes are the provider names shown as-is to coworkers, each
// with the brand its accounts are named after. The CPA built-in types come from the
// executor baseline (sdk/cliproxy/service_executors.go), its dispatch cases, the
// constant package, and the OAuth file types the parser maps natively. The last four
// names stay from the earlier allow list; CPA core has no built-in executor for them.
var coworkerQuotaProviderTypes = map[string]string{
	"codex": "Codex", "claude": "Claude", "gemini": "Gemini", "gemini-interactions": "Gemini Interactions",
	"google-ultra": "Google Ultra", "vertex": "Vertex AI", "aistudio": "Google AI Studio",
	"antigravity": "Antigravity", "kimi": "Kimi", "kimi-ai": "Kimi", "kimi.ai": "Kimi", "kimi.com": "Kimi",
	"xai": "xAI", "copilot": "GitHub Copilot", "devin": "Devin", "meta": "Meta",
	"openai-compatibility": coworkerCompatibleBrand, "openai": coworkerCompatibleBrand,
	"anthropic": "Anthropic", "gemini-cli": "Gemini CLI", "qwen": "Qwen", "iflow": "iFlow",
	"kimi-code": "Kimi Code", "vertex-ai": "Vertex AI", "interactions": "Gemini Interactions",
}

func safeQuotaOnlyProvider(provider string, pseudonyms *coworkerupstream.Pseudonymizer) string {
	if _, ok := coworkerQuotaProviderTypes[provider]; ok {
		return provider
	}
	return pseudonyms.Label("provider", provider)
}

type connectedAccountsState struct {
	snapshot            *coworkerupstream.ConnectedAccountsPage
	stale               bool
	attempted           bool
	lastAttemptAt       time.Time
	lastAttemptComplete bool
}

func (c *ConnectedAccountsCache) current() connectedAccountsState {
	c.mu.RLock()
	defer c.mu.RUnlock()
	state := connectedAccountsState{
		attempted:           c.attempted,
		lastAttemptAt:       c.lastAttemptAt,
		lastAttemptComplete: c.lastAttemptComplete,
	}
	if c.snapshot == nil {
		return state
	}
	state.snapshot = c.snapshot
	state.stale = time.Since(c.fetchedAt) > c.staleAfter
	return state
}

// coworkerConnectedAccounts serves the pseudonymized snapshot. Stale state
// defaults to 15 minutes but stays configurable; the incomplete flag is part
// of the payload, never hidden.
// (ref: DL-007)
func coworkerConnectedAccounts(cache *ConnectedAccountsCache) gin.HandlerFunc {
	return func(c *gin.Context) {
		if cache.pseudonyms == nil || cache.names == nil {
			c.JSON(http.StatusServiceUnavailable, gin.H{"error": "connected accounts unavailable"})
			return
		}
		state := cache.current()
		inventoryState := cache.currentInventory()
		refresh := gin.H{"attempted": state.attempted}
		if state.attempted {
			refresh["last_attempt_at"] = state.lastAttemptAt
			refresh["last_attempt_complete"] = state.lastAttemptComplete
		}
		quotasIncomplete := state.snapshot == nil || !state.lastAttemptComplete
		inventoryIncomplete := inventoryState.snapshot == nil || !inventoryState.lastAttemptComplete || inventoryState.snapshot.modelsIncomplete
		if state.snapshot == nil && inventoryState.snapshot == nil {
			c.JSON(http.StatusOK, gin.H{
				"items": []any{}, "incomplete": true, "stale": true,
				"message": "no complete snapshot available yet",
				"refresh": refresh, "quotas_incomplete": true, "inventory_incomplete": true,
			})
			return
		}
		var quotas []coworkerupstream.ConnectedAccount
		if state.snapshot != nil {
			quotas = state.snapshot.Items
		}
		items, ambiguous := composeConnectedAccountItems(quotas, inventoryState.snapshot, cache.pseudonyms)
		// Cards take the same account name as the event and session panels.
		for index := range items {
			items[index].Pseudonym = cache.names.CardName(items[index].authIndex, items[index].Provider)
		}
		slices.SortStableFunc(items, func(left, right connectedAccountItem) int {
			return compareCoworkerNames(left.Pseudonym, right.Pseudonym)
		})
		response := gin.H{
			"items":                items,
			"total":                len(items),
			"incomplete":           state.snapshot == nil || state.snapshot.Incomplete || ambiguous,
			"stale":                state.snapshot == nil || state.stale || inventoryState.stale,
			"refresh":              refresh,
			"quotas_incomplete":    quotasIncomplete,
			"inventory_incomplete": inventoryIncomplete,
			"join_incomplete":      ambiguous,
		}
		if state.snapshot != nil {
			response["fetched_at"] = state.snapshot.FetchedAt
		} else {
			response["fetched_at"] = inventoryState.snapshot.fetchedAt
		}
		if inventoryState.snapshot == nil {
			response["total"] = state.snapshot.Total
		} else {
			response["routing_strategy_incomplete"] = inventoryState.snapshot.strategyIncomplete
			if inventoryState.snapshot.routingStrategy != "" {
				response["routing_strategy"] = inventoryState.snapshot.routingStrategy
			}
			if inventoryState.snapshot.cpaStrategy != "" {
				response["cpa_strategy"] = inventoryState.snapshot.cpaStrategy
			}
			if inventoryState.snapshot.tiers != nil {
				response["tiers"] = inventoryState.snapshot.tiers
			}
		}
		c.JSON(http.StatusOK, response)
	}
}

// coworkerKeyEntryFromContext resolves the session key entry injected by the
// coworker middleware; handlers never re-derive or accept key material.
func coworkerKeyEntryFromContext(c *gin.Context) (coworkerKeyEntry, bool) {
	value, ok := c.Get("coworker.key_entry")
	if !ok {
		return coworkerKeyEntry{}, false
	}
	entry, ok := value.(coworkerKeyEntry)
	return entry, ok
}

// registerCoworkerQuotaRoutes 注册个人额度与连接账户端点；两者都只读，
// 个人额度按会话密钥实时代理，连接账户走服务端快照缓存。
// (ref: DL-007)
func registerCoworkerQuotaRoutes(router gin.IRoutes, providers *CoworkerProviders) {
	router.GET("/quota", coworkerPersonalQuota(providers.Upstream))
	router.GET("/connected-accounts", coworkerConnectedAccounts(providers.AccountsCache))
}

// refreshConnectedAccountsOnce 由后台任务周期调用；不完整的抓取结果
// 永远不替换上一份完整快照。
func refreshConnectedAccountsOnce(ctx context.Context, upstream *coworkerupstream.Client, cache *ConnectedAccountsCache, pageSize, maxPages, maxAccounts int) error {
	page, err := upstream.FetchAuthQuotas(ctx, pageSize, maxPages, maxAccounts)
	if err != nil {
		cache.recordFailedAttempt()
		return err
	}
	cache.replaceIfComplete(page)
	return nil
}

// refreshConnectedInventoryOnce rebuilds the inventory snapshot from one
// complete CPA round. The Credit Manager routing strategy is best-effort: its
// failure omits routing-dependent output but keeps the inventory complete.
func refreshConnectedInventoryOnce(ctx context.Context, source ConnectedInventorySource, upstream *coworkerupstream.Client, cache *ConnectedAccountsCache) error {
	if cache.pseudonyms == nil || cache.names == nil {
		return errors.New("connected inventory requires a pseudonym key and account names")
	}
	inventory, err := source.FetchConnectedInventory(ctx)
	if err != nil {
		cache.recordFailedInventoryAttempt()
		return err
	}
	routingStrategy := ""
	strategyIncomplete := upstream == nil
	if upstream != nil {
		strategy, errStrategy := upstream.FetchRoutingStrategy(ctx)
		if errStrategy != nil {
			strategyIncomplete = true
			logrus.WithError(errStrategy).Warn("connected routing strategy unavailable")
		} else {
			routingStrategy = strategy
		}
	}
	// A new login is named here even while main's database is unreachable.
	if err := cache.names.Ensure(ctx, inventoryAccountRefs(inventory)); err != nil {
		logrus.WithError(err).Warn("connected account naming failed")
	}
	snapshot := buildConnectedInventorySnapshot(inventory, routingStrategy, cache.pseudonyms)
	labelRoutedBackends(snapshot.tiers, cache.names)
	snapshot.strategyIncomplete = strategyIncomplete
	if strategyIncomplete {
		snapshot.routingStrategy = "unknown"
	}
	cache.replaceInventoryIfComplete(snapshot)
	return nil
}
