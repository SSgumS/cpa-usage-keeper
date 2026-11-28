package api

import (
	"fmt"
	"net/http"
	"strconv"
	"strings"
	"time"

	"cpa-usage-keeper/internal/auth"
	"cpa-usage-keeper/internal/coworkersync"
	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/helper"
	"github.com/gin-gonic/gin"
	"gorm.io/gorm"
)

// coworkerCreditManagerSource is the exact upstream source namespace; event
// ownership joins always use it with the session-derived principal.
const coworkerCreditManagerSource = "plugin:credit-manager:credit-manager"

// coworkerOwnerFilter derives the ownership predicate from the session
// server-side BEFORE every read. Client-supplied filters can narrow but never
// widen ownership; there is no parameter that changes the owner.
// (ref: DL-008)
func coworkerOwnerFilter(c *gin.Context) (string, bool) {
	principal, _ := c.Get("coworker.principal")
	value, _ := principal.(string)
	if strings.TrimSpace(value) == "" {
		return "", false
	}
	return helper.PluginAPIKeyGroupKey(coworkerCreditManagerSource, value), true
}

// coworkerEventView carries every structured field of the user's own event;
// raw request/response bodies do not exist in the keeper database and
// request-log routes stay 404 for coworkers regardless. Absent source values
// stay absent (null/omitted) — the view never fabricates. cost_micro_usd is
// exposed only when cost_available is true, so the UI can distinguish unknown
// cost from a true zero.
// (ref: DL-008)
type coworkerEventView struct {
	ID                   int64     `json:"id"`
	Timestamp            time.Time `json:"timestamp"`
	EventKey             string    `json:"event_key"`
	Model                string    `json:"model"`
	ModelAlias           *string   `json:"model_alias,omitempty"`
	ResponseModel        string    `json:"response_model"`
	Provider             string    `json:"provider"`
	Endpoint             string    `json:"endpoint"`
	IsNativeKey          *bool     `json:"is_native_key,omitempty"`
	AccessProvider       *string   `json:"access_provider,omitempty"`
	Failed               bool      `json:"failed"`
	StatusCode           *int      `json:"status_code,omitempty"`
	LatencyMS            int64     `json:"latency_ms"`
	TTFTMS               *int64    `json:"ttft_ms,omitempty"`
	InputTokens          int64     `json:"input_tokens"`
	OutputTokens         int64     `json:"output_tokens"`
	ReasoningTokens      int64     `json:"reasoning_tokens"`
	CachedTokens         int64     `json:"cached_tokens"`
	CacheReadTokens      int64     `json:"cache_read_tokens"`
	CacheCreationTokens  int64     `json:"cache_creation_tokens"`
	TotalTokens          int64     `json:"total_tokens"`
	CostMicroUSD         *int64    `json:"cost_micro_usd,omitempty"`
	CostAvailable        bool      `json:"cost_available"`
	ServiceTier          string    `json:"service_tier"`
	EffectiveServiceTier string    `json:"effective_service_tier"`
	ResponseServiceTier  string    `json:"response_service_tier"`
	ReasoningEffort      string    `json:"reasoning_effort"`
	ClientIP             *string   `json:"client_ip,omitempty"`
	XForwardedFor        *string   `json:"x_forwarded_for,omitempty"`
	UserAgent            *string   `json:"user_agent,omitempty"`
	RequestID            string    `json:"request_id"`
	ExecutionID          *string   `json:"execution_id,omitempty"`
	TraceID              *string   `json:"trace_id,omitempty"`
	AuthIndex            string    `json:"auth_index"`
	SessionID            string    `json:"session_id"`
	ParentSessionID      *string   `json:"parent_session_id,omitempty"`
	NodeKind             *string   `json:"node_kind,omitempty"`
	IsFork               *bool     `json:"is_fork,omitempty"`
	IsCompaction         *bool     `json:"is_compaction,omitempty"`
	Stream               *bool     `json:"stream,omitempty"`
	Generate             *bool     `json:"generate,omitempty"`
	ExecutorType         string    `json:"executor_type"`
}

func coworkerEventToView(event entities.UsageEvent) coworkerEventView {
	view := coworkerEventView{
		ID: event.ID, Timestamp: event.Timestamp, EventKey: event.EventKey, Model: event.Model, ModelAlias: event.ModelAlias,
		ResponseModel: event.ResponseModel, Provider: event.Provider, Endpoint: event.Endpoint,
		IsNativeKey: event.IsNativeKey, AccessProvider: event.AccessProvider,
		Failed: event.Failed, StatusCode: event.StatusCode, LatencyMS: event.LatencyMS, TTFTMS: event.TTFTMS,
		InputTokens: event.InputTokens, OutputTokens: event.OutputTokens, ReasoningTokens: event.ReasoningTokens,
		CachedTokens: event.CachedTokens, CacheReadTokens: event.CacheReadTokens, CacheCreationTokens: event.CacheCreationTokens,
		TotalTokens: event.TotalTokens,
		ServiceTier: event.ServiceTier, EffectiveServiceTier: event.EffectiveServiceTier, ResponseServiceTier: event.ResponseServiceTier,
		ReasoningEffort: event.ReasoningEffort,
		ClientIP: event.ClientIP, XForwardedFor: event.XForwardedFor, UserAgent: event.UserAgent,
		RequestID: event.RequestID, ExecutionID: event.ExecutionID, TraceID: event.TraceID, AuthIndex: event.AuthIndex,
		SessionID: event.SessionID, ParentSessionID: event.ParentSessionID, NodeKind: event.NodeKind,
		IsFork: event.IsFork, IsCompaction: event.IsCompaction,
		Stream: event.Stream, Generate: event.Generate, ExecutorType: event.ExecutorType,
	}
	if event.CostAvailable != nil {
		view.CostAvailable = *event.CostAvailable
	}
	// cost_available=false 表示诚实的未知费用：金额必须缺席，绝不能把
	// unknown 渲染成真实零费用。
	if view.CostAvailable {
		view.CostMicroUSD = event.CostMicroUSD
	}
	return view
}

// coworkerEventsScope unions the hot table with the archive so rows moved out
// by retention maintenance never vanish from coworker views. Both tables share
// the same storage columns; ownership filtering applies outside the union, so
// it covers both lanes identically.
func coworkerEventsScope(db *gorm.DB) *gorm.DB {
	columns := entities.UsageEventStorageColumns
	union := fmt.Sprintf("(SELECT %s FROM usage_events UNION ALL SELECT %s FROM usage_events_archive) AS usage_events", columns, columns)
	return db.Table(union)
}

// coworkerSyncFreshness embeds real last_success_at plus stale state in every
// data response; honesty about freshness is part of the contract.
func coworkerFreshnessPayload(store *coworkersync.SyncStateStore, staleAfter time.Duration) gin.H {
	freshness, err := store.Freshness(staleAfter, time.Now())
	if err != nil {
		return gin.H{"sync": gin.H{"error": "freshness unavailable", "stale": true}}
	}
	stale := len(freshness) == 0
	for _, lane := range freshness {
		if lane.Stale {
			stale = true
		}
	}
	return gin.H{"sync": gin.H{"lanes": freshness, "stale": stale}}
}

// registerCoworkerUsageRoutes wires polling-only JSON endpoints; SSE and
// WebSocket registrations are deliberately absent for the coworker surface.
func registerCoworkerUsageRoutes(router gin.IRoutes, db *gorm.DB, stateStore *coworkersync.SyncStateStore, staleAfter time.Duration) {
	router.GET("/events", coworkerListEvents(db, stateStore, staleAfter))
	router.GET("/overview", coworkerOverview(db, stateStore, staleAfter))
	router.GET("/realtime", coworkerRealtime(db, stateStore, staleAfter))
	router.GET("/analysis", coworkerAnalysis(db, stateStore, staleAfter))
}

func coworkerListEvents(db *gorm.DB, stateStore *coworkersync.SyncStateStore, staleAfter time.Duration) gin.HandlerFunc {
	return func(c *gin.Context) {
		ownerKey, ok := coworkerOwnerFilter(c)
		if !ok {
			c.JSON(http.StatusUnauthorized, gin.H{"error": "ownership unresolved"})
			return
		}
		page, pageSize := coworkerPagination(c, 50, 200)
		query := coworkerEventsScope(db).Where("api_group_key = ?", ownerKey)
		if since := strings.TrimSpace(c.Query("since")); since != "" {
			if parsed, err := time.Parse(time.RFC3339, since); err == nil {
				query = query.Where("timestamp >= ?", parsed)
			}
		}
		var total int64
		if err := query.Count(&total).Error; err != nil {
			c.JSON(http.StatusInternalServerError, gin.H{"error": "events unavailable"})
			return
		}
		var events []entities.UsageEvent
		if err := query.Order("timestamp desc, id desc").Offset((page - 1) * pageSize).Limit(pageSize).Find(&events).Error; err != nil {
			c.JSON(http.StatusInternalServerError, gin.H{"error": "events unavailable"})
			return
		}
		views := make([]coworkerEventView, 0, len(events))
		for _, event := range events {
			views = append(views, coworkerEventToView(event))
		}
		payload := coworkerFreshnessPayload(stateStore, staleAfter)
		payload["items"] = views
		payload["page"] = page
		payload["page_size"] = pageSize
		payload["total"] = total
		c.JSON(http.StatusOK, payload)
	}
}

// coworkerOverview aggregates only the owner's events; no other identity,
// credential, or aggregate pool data is reachable through these rollups.
func coworkerOverview(db *gorm.DB, stateStore *coworkersync.SyncStateStore, staleAfter time.Duration) gin.HandlerFunc {
	return func(c *gin.Context) {
		ownerKey, ok := coworkerOwnerFilter(c)
		if !ok {
			c.JSON(http.StatusUnauthorized, gin.H{"error": "ownership unresolved"})
			return
		}
		// cost 覆盖度必须随总额一起暴露：cost_available=false 的行在 SUM 里表现
		// 为零，缺了这两个计数，部分计价的历史会被误读成"完整又便宜"的总额。
		type rollup struct {
			Requests         int64 `json:"requests"`
			InputTokens      int64 `json:"input_tokens"`
			OutputTokens     int64 `json:"output_tokens"`
			TotalTokens      int64 `json:"total_tokens"`
			CostMicroUSD     int64 `json:"cost_micro_usd"`
			Failed           int64 `json:"failed"`
			CostCovered      int64 `json:"cost_covered"`
			CostUnknownCount int64 `json:"cost_unknown_count"`
		}
		var summary rollup
		err := coworkerEventsScope(db).
			Select(`COUNT(*) AS requests,
				COALESCE(SUM(input_tokens),0) AS input_tokens,
				COALESCE(SUM(output_tokens),0) AS output_tokens,
				COALESCE(SUM(total_tokens),0) AS total_tokens,
				COALESCE(SUM(cost_micro_usd),0) AS cost_micro_usd,
				COALESCE(SUM(CASE WHEN failed THEN 1 ELSE 0 END),0) AS failed,
				COALESCE(SUM(CASE WHEN cost_available THEN 1 ELSE 0 END),0) AS cost_covered,
				COALESCE(SUM(CASE WHEN cost_available THEN 0 ELSE 1 END),0) AS cost_unknown_count`).
			Where("api_group_key = ?", ownerKey).Scan(&summary).Error
		if err != nil {
			c.JSON(http.StatusInternalServerError, gin.H{"error": "overview unavailable"})
			return
		}
		payload := coworkerFreshnessPayload(stateStore, staleAfter)
		payload["summary"] = summary
		c.JSON(http.StatusOK, payload)
	}
}

// coworkerRealtime serves the most recent owner events for the polling loop;
// the client polls — no SSE or WebSocket upgrade path exists.
func coworkerRealtime(db *gorm.DB, stateStore *coworkersync.SyncStateStore, staleAfter time.Duration) gin.HandlerFunc {
	return func(c *gin.Context) {
		ownerKey, ok := coworkerOwnerFilter(c)
		if !ok {
			c.JSON(http.StatusUnauthorized, gin.H{"error": "ownership unresolved"})
			return
		}
		var events []entities.UsageEvent
		if err := coworkerEventsScope(db).Where("api_group_key = ?", ownerKey).
			Order("timestamp desc, id desc").Limit(50).Find(&events).Error; err != nil {
			c.JSON(http.StatusInternalServerError, gin.H{"error": "realtime unavailable"})
			return
		}
		views := make([]coworkerEventView, 0, len(events))
		for _, event := range events {
			views = append(views, coworkerEventToView(event))
		}
		payload := coworkerFreshnessPayload(stateStore, staleAfter)
		payload["items"] = views
		payload["served_at"] = time.Now()
		c.JSON(http.StatusOK, payload)
	}
}

// coworkerAnalysis groups owner events by model and day for the analysis tab.
// The day bucket comes from the stored timestamp prefix: both storage families
// ("2006-01-02 15:04:05..." and RFC3339) carry the calendar date in the first
// ten characters, so substr never misparses mixed-format rows.
func coworkerAnalysis(db *gorm.DB, stateStore *coworkersync.SyncStateStore, staleAfter time.Duration) gin.HandlerFunc {
	return func(c *gin.Context) {
		ownerKey, ok := coworkerOwnerFilter(c)
		if !ok {
			c.JSON(http.StatusUnauthorized, gin.H{"error": "ownership unresolved"})
			return
		}
		type modelDayRow struct {
			Model            string `json:"model"`
			Day              string `json:"day"`
			Requests         int64  `json:"requests"`
			TotalTokens      int64  `json:"total_tokens"`
			CostMicroUSD     int64  `json:"cost_micro_usd"`
			CostCovered      int64  `json:"cost_covered"`
			CostUnknownCount int64  `json:"cost_unknown_count"`
		}
		// 非 nil 空切片：零用量 key 也拿到 []，前端不会在 .length 上崩。
		byModelDay := make([]modelDayRow, 0)
		if err := coworkerEventsScope(db).
			Select(`model, substr(timestamp, 1, 10) AS day, COUNT(*) AS requests, COALESCE(SUM(total_tokens),0) AS total_tokens, COALESCE(SUM(cost_micro_usd),0) AS cost_micro_usd, COALESCE(SUM(CASE WHEN cost_available THEN 1 ELSE 0 END),0) AS cost_covered, COALESCE(SUM(CASE WHEN cost_available THEN 0 ELSE 1 END),0) AS cost_unknown_count`).
			Where("api_group_key = ?", ownerKey).
			Group("model, substr(timestamp, 1, 10)").Order("day desc, total_tokens desc").Scan(&byModelDay).Error; err != nil {
			c.JSON(http.StatusInternalServerError, gin.H{"error": "analysis unavailable"})
			return
		}
		payload := coworkerFreshnessPayload(stateStore, staleAfter)
		payload["by_model"] = byModelDay
		c.JSON(http.StatusOK, payload)
	}
}

func coworkerPagination(c *gin.Context, defaultSize, maxSize int) (int, int) {
	page, _ := strconv.Atoi(c.DefaultQuery("page", "1"))
	if page < 1 {
		page = 1
	}
	pageSize, _ := strconv.Atoi(c.DefaultQuery("page_size", strconv.Itoa(defaultSize)))
	if pageSize < 1 {
		pageSize = defaultSize
	}
	if pageSize > maxSize {
		pageSize = maxSize
	}
	return page, pageSize
}

var _ = auth.RoleCoworker // role enforced by middleware; ownership enforced here
