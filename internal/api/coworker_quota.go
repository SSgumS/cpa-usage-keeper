package api

import (
	"context"
	"net/http"
	"sync"
	"time"

	"cpa-usage-keeper/internal/coworkerupstream"
	"github.com/gin-gonic/gin"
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
		quota, err := upstream.FetchPersonalQuota(c.Request.Context(), entry.key)
		if err != nil {
			// upstream failure surfaces as 503 without raw error detail.
			c.JSON(http.StatusServiceUnavailable, gin.H{"error": "personal quota unavailable"})
			return
		}
		c.JSON(http.StatusOK, quota)
	}
}

// ConnectedAccountsCache is the server-side snapshot cache; incomplete fetches
// never replace the previous complete snapshot.
type ConnectedAccountsCache struct {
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
		state := cache.current()
		refresh := gin.H{"attempted": state.attempted}
		if state.attempted {
			refresh["last_attempt_at"] = state.lastAttemptAt
			refresh["last_attempt_complete"] = state.lastAttemptComplete
		}
		if state.snapshot == nil {
			c.JSON(http.StatusOK, gin.H{
				"items": []any{}, "incomplete": true, "stale": true,
				"message": "no complete snapshot available yet",
				"refresh": refresh,
			})
			return
		}
		c.JSON(http.StatusOK, gin.H{
			"items":      state.snapshot.Items,
			"total":      state.snapshot.Total,
			"incomplete": state.snapshot.Incomplete,
			"stale":      state.stale,
			"fetched_at": state.snapshot.FetchedAt,
			"refresh":    refresh,
		})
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
