package api

import (
	"context"
	"fmt"
	"net/http"
	"strings"
	"time"

	"cpa-usage-keeper/internal/coworkersync"
	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/repository"
	repodto "cpa-usage-keeper/internal/repository/dto"
	"cpa-usage-keeper/internal/service"
	servicedto "cpa-usage-keeper/internal/service/dto"
	"cpa-usage-keeper/internal/timeutil"
	"github.com/gin-gonic/gin"
	"gorm.io/gorm"
)

type coworkerOwnerContextKey struct{}

// coworkerOwnerContextMiddleware copies the session-derived owner into the
// request context. Every shared Admin builder reads the owner from there, so no
// handler can be reached without a server-resolved scope.
func coworkerOwnerContextMiddleware() gin.HandlerFunc {
	return func(c *gin.Context) {
		ownerKey, ok := coworkerOwnerFilter(c)
		if !ok {
			c.AbortWithStatusJSON(http.StatusUnauthorized, gin.H{"error": "ownership unresolved"})
			return
		}
		c.Request = c.Request.WithContext(context.WithValue(c.Request.Context(), coworkerOwnerContextKey{}, ownerKey))
		c.Next()
	}
}

func coworkerOwnerFromContext(ctx context.Context) (string, bool) {
	if ctx == nil {
		return "", false
	}
	owner, _ := ctx.Value(coworkerOwnerContextKey{}).(string)
	owner = strings.TrimSpace(owner)
	return owner, owner != ""
}

// coworkerSourcePseudonym replaces account names and credential labels with an
// owner-specific opaque label. The auth_index value itself stays the filter key.
func coworkerSourcePseudonym(owner, authIndex string) string {
	if strings.TrimSpace(authIndex) == "" {
		return ""
	}
	return "Source " + usageSessionOpaqueID(owner + "\x00" + authIndex)[:8]
}

// coworkerScopedUsage wraps the shared usage service. Each read replaces the
// browser-supplied API key with the session owner, so Admin builders run
// unchanged but can only see that owner's rows, and identity-bearing source
// names are pseudonymized before any builder renders them.
type coworkerScopedUsage struct {
	inner service.UsageProvider
}

var _ service.UsageProvider = coworkerScopedUsage{}

func (p coworkerScopedUsage) scope(ctx context.Context, filter servicedto.UsageFilter) (string, servicedto.UsageFilter, error) {
	owner, ok := coworkerOwnerFromContext(ctx)
	if !ok {
		return "", servicedto.UsageFilter{}, service.ErrOwnerScopeRequired
	}
	filter.APIKeyID = ""
	filter.OwnerAPIGroupKey = &owner
	return owner, filter, nil
}

func (p coworkerScopedUsage) GetUsageOverview(ctx context.Context, filter servicedto.UsageFilter) (*servicedto.UsageOverviewSnapshot, error) {
	_, scoped, err := p.scope(ctx, filter)
	if err != nil {
		return nil, err
	}
	return p.inner.GetUsageOverview(ctx, scoped)
}

func (p coworkerScopedUsage) GetUsageOverviewComparisons(ctx context.Context, filter servicedto.UsageFilter) (*servicedto.UsageOverviewSnapshot, error) {
	_, scoped, err := p.scope(ctx, filter)
	if err != nil {
		return nil, err
	}
	comparisons, ok := p.inner.(service.UsageComparisonProvider)
	if !ok {
		return nil, fmt.Errorf("usage comparisons provider unavailable")
	}
	return comparisons.GetUsageOverviewComparisons(ctx, scoped)
}

func (p coworkerScopedUsage) GetUsageActivity(ctx context.Context, filter servicedto.UsageFilter) (*servicedto.UsageActivitySnapshot, error) {
	_, scoped, err := p.scope(ctx, filter)
	if err != nil {
		return nil, err
	}
	return p.inner.GetUsageActivity(ctx, scoped)
}

func (p coworkerScopedUsage) GetUsageOverviewRealtime(ctx context.Context, filter servicedto.UsageFilter) (*servicedto.UsageOverviewRealtime, error) {
	_, scoped, err := p.scope(ctx, filter)
	if err != nil {
		return nil, err
	}
	return p.inner.GetUsageOverviewRealtime(ctx, scoped)
}

func (p coworkerScopedUsage) ListUsageEvents(ctx context.Context, filter servicedto.UsageFilter) (*servicedto.UsageEventsPage, error) {
	owner, scoped, err := p.scope(ctx, filter)
	if err != nil {
		return nil, err
	}
	page, err := p.inner.ListUsageEvents(ctx, scoped)
	if err != nil {
		return nil, err
	}
	for index := range page.Events {
		page.Events[index].Source = coworkerSourcePseudonym(owner, page.Events[index].AuthIndex)
	}
	return page, nil
}

func (p coworkerScopedUsage) StreamUsageEvents(ctx context.Context, filter servicedto.UsageFilter, emit func(servicedto.UsageEventRecord) error) error {
	owner, scoped, err := p.scope(ctx, filter)
	if err != nil {
		return err
	}
	return p.inner.StreamUsageEvents(ctx, scoped, func(record servicedto.UsageEventRecord) error {
		record.Source = coworkerSourcePseudonym(owner, record.AuthIndex)
		return emit(record)
	})
}

func (p coworkerScopedUsage) ListUsageEventFilterOptions(ctx context.Context, filter servicedto.UsageFilter) (*servicedto.UsageEventFilterOptions, error) {
	_, scoped, err := p.scope(ctx, filter)
	if err != nil {
		return nil, err
	}
	return p.inner.ListUsageEventFilterOptions(ctx, scoped)
}

func (p coworkerScopedUsage) ListUsageEventOwnerFilterOptions(ctx context.Context, filter servicedto.UsageFilter) (*servicedto.UsageEventOwnerFilterOptions, error) {
	_, scoped, err := p.scope(ctx, filter)
	if err != nil {
		return nil, err
	}
	options, ok := p.inner.(service.UsageEventOwnerFilterOptionsProvider)
	if !ok {
		return nil, fmt.Errorf("usage owner filter options provider unavailable")
	}
	return options.ListUsageEventOwnerFilterOptions(ctx, scoped)
}

func (p coworkerScopedUsage) GetAnalysis(ctx context.Context, filter servicedto.UsageFilter) (*servicedto.AnalysisSnapshot, error) {
	_, scoped, err := p.scope(ctx, filter)
	if err != nil {
		return nil, err
	}
	return p.inner.GetAnalysis(ctx, scoped)
}

func (p coworkerScopedUsage) GetAnalysisLatency(ctx context.Context, filter servicedto.UsageFilter) (*servicedto.AnalysisLatencyDiagnostics, error) {
	_, scoped, err := p.scope(ctx, filter)
	if err != nil {
		return nil, err
	}
	return p.inner.GetAnalysisLatency(ctx, scoped)
}

// ListUsageSessions is exposed to the Admin sessions builder through the
// UsageSessionsProvider assertion, so it must carry the owner lock on the
// nested time filter and pseudonymize each session source.
func (p coworkerScopedUsage) ListUsageSessions(ctx context.Context, filter servicedto.UsageSessionsFilter) (*servicedto.UsageSessionsPage, error) {
	owner, scopedTime, err := p.scope(ctx, filter.Time)
	if err != nil {
		return nil, err
	}
	filter.Time = scopedTime
	sessions, ok := p.inner.(service.UsageSessionsProvider)
	if !ok {
		return nil, fmt.Errorf("usage sessions provider unavailable")
	}
	page, err := sessions.ListUsageSessions(ctx, filter)
	if err != nil {
		return nil, err
	}
	for sessionIndex := range page.Sessions {
		for sourceIndex := range page.Sessions[sessionIndex].Sources {
			source := &page.Sessions[sessionIndex].Sources[sourceIndex]
			source.Source = coworkerSourcePseudonym(owner, source.AuthIndex)
			if !strings.EqualFold(strings.TrimSpace(source.AuthType), "oauth") {
				// Admin falls back to the provider name for non-OAuth sources; replace it with the pseudonym.
				source.Provider = source.Source
			}
		}
	}
	return page, nil
}

// coworkerOwnKeyProvider exposes only the local CPA key whose group equals the
// session owner. Its ID is zeroed so no row ID reaches a response; labels come
// from alias or display name.
type coworkerOwnKeyProvider struct {
	service.CPAAPIKeyProvider
}

func (p coworkerOwnKeyProvider) ListCPAAPIKeys(ctx context.Context) ([]entities.CPAAPIKey, error) {
	owner, ok := coworkerOwnerFromContext(ctx)
	if !ok {
		return nil, service.ErrOwnerScopeRequired
	}
	rows, err := p.CPAAPIKeyProvider.ListCPAAPIKeys(ctx)
	if err != nil {
		return nil, err
	}
	owned := make([]entities.CPAAPIKey, 0, 1)
	for _, row := range rows {
		if row.APIKey != owner {
			continue
		}
		row.ID = 0
		owned = append(owned, row)
	}
	return owned, nil
}

// coworkerUsageDeps groups the collaborators needed by the scoped usage routes.
type coworkerUsageDeps struct {
	db         *gorm.DB
	usage      service.UsageProvider
	keys       service.CPAAPIKeyProvider
	stateStore *coworkersync.SyncStateStore
	staleAfter time.Duration
	syncStatus func() CoworkerSyncStatus
}

// registerCoworkerScopedUsageRoutes mounts Admin's shared builders on the
// coworker group. Admin routes that carry global identity, subscription, request
// log or export surfaces are deliberately not reused.
func registerCoworkerScopedUsageRoutes(router gin.IRoutes, deps coworkerUsageDeps) {
	if deps.usage == nil {
		return
	}
	scoped := coworkerScopedUsage{inner: deps.usage}
	var ownKeys service.CPAAPIKeyProvider
	if deps.keys != nil {
		ownKeys = coworkerOwnKeyProvider{CPAAPIKeyProvider: deps.keys}
	}

	router.GET("/usage/overview", func(c *gin.Context) {
		filter, err := parseKeyUsageOverviewTimeFilterQuery(c.Request, timeutil.NormalizeStorageTime(time.Now()))
		if err != nil {
			writeUsageFilterParseError(c, err)
			return
		}
		writeUsageOverviewResponse(c, scoped, filter)
	})
	router.GET("/usage/overview/comparisons", func(c *gin.Context) {
		filter, err := parseKeyUsageOverviewTimeFilterQuery(c.Request, timeutil.NormalizeStorageTime(time.Now()))
		if err != nil {
			writeUsageFilterParseError(c, err)
			return
		}
		writeUsageOverviewComparisonsResponse(c, scoped, filter, ownKeys, true, nil)
	})
	router.GET("/usage/overview/realtime", func(c *gin.Context) {
		filter, err := parseKeyUsageRealtimeFilterQuery(c.Request, timeutil.NormalizeStorageTime(time.Now()))
		if err != nil {
			writeUsageFilterParseError(c, err)
			return
		}
		writeUsageOverviewRealtimeResponse(c, scoped, ownKeys, filter)
	})
	router.GET("/usage/activity", func(c *gin.Context) {
		filter, err := parseUsageActivityFilterQueryWithClientAPIKey(c.Request, time.Now(), false)
		if err != nil {
			writeUsageFilterParseError(c, err)
			return
		}
		writeUsageActivityResponse(c, scoped, filter)
	})
	router.GET("/usage/analysis", func(c *gin.Context) {
		filter, err := parseKeyUsageAnalysisTimeFilterQuery(c.Request, timeutil.NormalizeStorageTime(time.Now()))
		if err != nil {
			writeUsageFilterParseError(c, err)
			return
		}
		analysis, err := scoped.GetAnalysis(c.Request.Context(), filter)
		if err != nil {
			writeInternalError(c, "get analysis failed", err)
			return
		}
		apiKeyInfos, err := loadCPAAPIKeyInfos(c, ownKeys)
		if err != nil {
			return
		}
		payload := buildAnalysisPayload(analysis, apiKeyInfos)
		// 来源身份与凭据组成属于管理员视图，Coworker 视图直接清空。
		payload.CredentialsComposition = []analysisCompositionItem{}
		payload.AIProviderComposition = []analysisCompositionItem{}
		c.JSON(http.StatusOK, payload)
	})
	router.GET("/usage/analysis/latency", func(c *gin.Context) {
		filter, err := parseKeyUsageAnalysisTimeFilterQuery(c.Request, timeutil.NormalizeStorageTime(time.Now()))
		if err != nil {
			writeUsageFilterParseError(c, err)
			return
		}
		latency, err := scoped.GetAnalysisLatency(c.Request.Context(), filter)
		if err != nil {
			writeInternalError(c, "get analysis latency failed", err)
			return
		}
		if latency == nil {
			c.JSON(http.StatusOK, emptyAnalysisLatencyDiagnosticsResponse())
			return
		}
		c.JSON(http.StatusOK, buildAnalysisLatencyDiagnosticsPayload(*latency))
	})
	router.GET("/usage/events", func(c *gin.Context) {
		filter, err := parseUsageFilterQuery(c.Request, timeutil.NormalizeStorageTime(time.Now()))
		if err != nil {
			writeUsageFilterParseError(c, err)
			return
		}
		if err := applyUsageEventsSourceFilter(&filter); err != nil {
			c.JSON(http.StatusBadRequest, gin.H{"error": err.Error()})
			return
		}
		rows, err := scoped.ListUsageEvents(c.Request.Context(), filter)
		if err != nil {
			writeInternalError(c, "list usage events failed", err)
			return
		}
		apiKeyInfos, err := loadCPAAPIKeyInfos(c, ownKeys)
		if err != nil {
			return
		}
		nextCursor := ""
		if filter.CursorMode && rows.HasMore && len(rows.Events) > 0 {
			lastEvent := rows.Events[len(rows.Events)-1]
			nextCursor = encodeUsageEventsCursor(lastEvent.Timestamp, lastEvent.ID)
		}
		owner, _ := coworkerOwnerFromContext(c.Request.Context())
		c.JSON(http.StatusOK, coworkerUsageEventsResponse{
			Events:     buildCoworkerUsageEventsPayload(rows.Events, apiKeyInfos, owner),
			TotalCount: rows.TotalCount,
			Page:       rows.Page,
			PageSize:   rows.PageSize,
			TotalPages: rows.TotalPages,
			NextCursor: nextCursor,
			HasMore:    rows.HasMore,
		})
	})
	router.GET("/usage/events/filters/models", func(c *gin.Context) {
		filter, err := coworkerOptionalWindowFilter(c.Request, timeutil.NormalizeStorageTime(time.Now()))
		if err != nil {
			writeUsageFilterParseError(c, err)
			return
		}
		options, err := scoped.ListUsageEventOwnerFilterOptions(c.Request.Context(), filter)
		if err != nil {
			writeInternalError(c, "list usage event model filter options failed", err)
			return
		}
		c.JSON(http.StatusOK, gin.H{"models": options.Models})
	})
	router.GET("/usage/events/filters/sources", func(c *gin.Context) {
		filter, err := coworkerOptionalWindowFilter(c.Request, timeutil.NormalizeStorageTime(time.Now()))
		if err != nil {
			writeUsageFilterParseError(c, err)
			return
		}
		options, err := scoped.ListUsageEventOwnerFilterOptions(c.Request.Context(), filter)
		if err != nil {
			writeInternalError(c, "list usage event source filter options failed", err)
			return
		}
		sources := make([]usageSourceFilterOption, 0, len(options.AuthIndexes))
		owner, _ := coworkerOwnerFromContext(c.Request.Context())
		for _, authIndex := range options.AuthIndexes {
			label := coworkerSourcePseudonym(owner, authIndex)
			sources = append(sources, usageSourceFilterOption{Value: authIndex, Label: label, DisplayName: label})
		}
		c.JSON(http.StatusOK, gin.H{"sources": sources})
	})
	registerUsageSessionsRoute(router, scoped, nil, ownKeys)
	router.GET("/usage/cost-coverage", func(c *gin.Context) {
		owner, ok := coworkerOwnerFromContext(c.Request.Context())
		if !ok {
			c.JSON(http.StatusUnauthorized, gin.H{"error": "ownership unresolved"})
			return
		}
		filter, err := parseKeyUsageOverviewTimeFilterQuery(c.Request, timeutil.NormalizeStorageTime(time.Now()))
		if err != nil {
			writeUsageFilterParseError(c, err)
			return
		}
		coverage, err := coworkerCostCoverage(deps.db, owner, filter)
		if err != nil {
			writeInternalError(c, "load cost coverage failed", err)
			return
		}
		payload := coworkerFreshnessPayload(deps.stateStore, deps.staleAfter, coworkerSyncStatus(deps.syncStatus))
		payload["requests"] = coverage.Requests
		payload["cost_covered"] = coverage.CostCovered
		payload["cost_unknown_count"] = coverage.CostUnknownCount
		payload["cost_provisional_count"] = coverage.CostProvisionalCount
		payload["cost_pending_count"] = coverage.CostPendingCount
		c.JSON(http.StatusOK, payload)
	})
}

// coworkerCostCoverage delegates to the repository helper so coverage uses the same
// instant boundaries and hot-plus-archive lanes as the owner-scoped reads.
func coworkerCostCoverage(db *gorm.DB, owner string, filter servicedto.UsageFilter) (*repository.UsageCostCoverageRecord, error) {
	return repository.CountUsageEventCostCoverage(db, repodto.UsageQueryFilter{
		APIGroupKey:  owner,
		StartTime:    filter.StartTime,
		EndTime:      filter.EndTime,
		EndExclusive: filter.EndExclusive,
	})
}

// coworkerOptionalWindowFilter matches Admin's option endpoints: the UI sends no
// range for these lists, so the owner's full history is the candidate set. A
// range, when supplied, narrows the same way it does for the Admin page.
func coworkerOptionalWindowFilter(req *http.Request, anchor time.Time) (servicedto.UsageFilter, error) {
	if req == nil || strings.TrimSpace(req.URL.Query().Get("range")) == "" {
		return servicedto.UsageFilter{}, nil
	}
	return parseUsageEventsTimeFilterQuery(req, anchor)
}

// coworkerUsageEventPayload keeps Admin's event shape and shadows cost_usd: the
// coworker view never renders a float for unknown or pending costs, only the
// exact micro-USD amount for final and provisional rows.
type coworkerUsageEventPayload struct {
	usageEventPayload
	CostUSD      *float64 `json:"cost_usd,omitempty"`
	CostStatus   string   `json:"cost_status"`
	CostMicroUSD *int64   `json:"cost_micro_usd,omitempty"`
}

type coworkerUsageEventsResponse struct {
	Events     []coworkerUsageEventPayload `json:"events"`
	TotalCount int64                       `json:"total_count"`
	Page       int                         `json:"page"`
	PageSize   int                         `json:"page_size"`
	TotalPages int                         `json:"total_pages"`
	NextCursor string                      `json:"next_cursor,omitempty"`
	HasMore    bool                        `json:"has_more"`
}

// buildCoworkerUsageEventsPayload reuses Admin's event builder for every shared
// field and only adds the coworker cost contract on top, preserving row order.
func buildCoworkerUsageEventsPayload(rows []servicedto.UsageEventRecord, apiKeyInfos map[string]analysisAPIKeyInfo, owner string) []coworkerUsageEventPayload {
	base := buildUsageEventsPayload(rows, usageIdentityResolver{}, apiKeyInfos)
	payload := make([]coworkerUsageEventPayload, 0, len(base))
	for index, event := range base {
		// Coworker reads carry no identity resolver, so a missing identity is unknown, not deleted.
		event.IsDelete = false
		// Every auth type shows the owner pseudonym; the Admin fallback would show the raw provider.
		event.Source = coworkerSourcePseudonym(owner, rows[index].AuthIndex)
		item := coworkerUsageEventPayload{usageEventPayload: event, CostStatus: rows[index].CostStatus}
		if rows[index].CostStatus == "final" || rows[index].CostStatus == "provisional" {
			amount := rows[index].CostUSD
			item.CostUSD = &amount
			item.CostMicroUSD = rows[index].CostMicroUSD
		}
		payload = append(payload, item)
	}
	return payload
}
