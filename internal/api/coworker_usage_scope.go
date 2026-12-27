package api

import (
	"cmp"
	"context"
	"fmt"
	"net/http"
	"slices"
	"sort"
	"strings"
	"time"

	"cpa-usage-keeper/internal/coworkersync"
	"cpa-usage-keeper/internal/coworkerupstream"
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

// coworkerScopedUsage wraps the shared usage service. Each read replaces the
// browser-supplied API key with the session owner, so Admin builders run
// unchanged but can only see that owner's rows, and identity-bearing source
// names are replaced by account names before any builder renders them.
type coworkerScopedUsage struct {
	inner      service.UsageProvider
	pseudonyms *coworkerupstream.Pseudonymizer
	names      *CoworkerAccountNames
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
	owner, scoped, err := p.scope(ctx, filter)
	if err != nil {
		return nil, err
	}
	comparisons, ok := p.inner.(service.UsageComparisonProvider)
	if !ok {
		return nil, fmt.Errorf("usage comparisons provider unavailable")
	}
	snapshot, err := comparisons.GetUsageOverviewComparisons(ctx, scoped)
	if err != nil || snapshot == nil || snapshot.Comparisons == nil {
		return snapshot, err
	}
	snapshot.Comparisons.Credentials = coworkerComparisonRows(p.pseudonyms, p.names, owner, snapshot.Comparisons.Credentials)
	snapshot.Comparisons.AIProviders = coworkerComparisonRows(p.pseudonyms, p.names, owner, snapshot.Comparisons.AIProviders)
	return snapshot, nil
}

func (p coworkerScopedUsage) GetUsageActivity(ctx context.Context, filter servicedto.UsageFilter) (*servicedto.UsageActivitySnapshot, error) {
	_, scoped, err := p.scope(ctx, filter)
	if err != nil {
		return nil, err
	}
	return p.inner.GetUsageActivity(ctx, scoped)
}

func (p coworkerScopedUsage) GetUsageOverviewRealtime(ctx context.Context, filter servicedto.UsageFilter) (*servicedto.UsageOverviewRealtime, error) {
	owner, scoped, err := p.scope(ctx, filter)
	if err != nil {
		return nil, err
	}
	realtime, err := p.inner.GetUsageOverviewRealtime(ctx, scoped)
	if err != nil {
		return nil, err
	}
	if realtime != nil {
		realtime.CurrentUsage.Credentials = coworkerRealtimeIdentityItems(p.pseudonyms, p.names, owner, realtime.CurrentUsage.Credentials)
		realtime.CurrentUsage.AIProviders = coworkerRealtimeIdentityItems(p.pseudonyms, p.names, owner, realtime.CurrentUsage.AIProviders)
	}
	return realtime, nil
}

const (
	coworkerRealtimeUnattributedKey   = "__realtime_unattributed__"
	coworkerRealtimeUnattributedLabel = "Unattributed"
)

// coworkerRealtimeIdentityItems projects credential and AI provider rows for a coworker.
// Rows with an auth_index are keyed by the owner token and labeled by account name. Rows without
// one are keyed by a raw source name, which may be an email, so that name is never
// hashed (a hash would let a coworker confirm a guessed address); they fold into one
// Unattributed row with totals preserved. The "Other" aggregate names no identity and
// stays last.
func coworkerRealtimeIdentityItems(pseudonyms *coworkerupstream.Pseudonymizer, names *CoworkerAccountNames, owner string, items []servicedto.RealtimeUsageTopItem) []servicedto.RealtimeUsageTopItem {
	result := make([]servicedto.RealtimeUsageTopItem, 0, len(items))
	var unattributed []servicedto.RealtimeUsageTopItem
	var other *servicedto.RealtimeUsageTopItem
	for _, item := range items {
		switch {
		case item.Unattributed:
			unattributed = append(unattributed, item)
		case item.Key == repodto.RealtimeUsageOtherKey:
			aggregate := item
			other = &aggregate
		default:
			item.Key, item.Label = coworkerAccountKey(pseudonyms, owner, item.Key), names.Name(item.Key)
			result = append(result, item)
		}
	}
	if len(unattributed) > 0 {
		result = append(result, foldCoworkerUnattributedRows(unattributed))
	}
	sort.SliceStable(result, func(i, j int) bool { return result[i].Tokens > result[j].Tokens })
	if other != nil {
		result = append(result, *other)
	}
	return result
}

// foldCoworkerUnattributedRows sums rows into one item. Cost stays unknown when any row's cost is unknown.
func foldCoworkerUnattributedRows(rows []servicedto.RealtimeUsageTopItem) servicedto.RealtimeUsageTopItem {
	folded := servicedto.RealtimeUsageTopItem{Key: coworkerRealtimeUnattributedKey, Label: coworkerRealtimeUnattributedLabel}
	var cost float64
	costKnown := true
	for _, row := range rows {
		folded.Tokens += row.Tokens
		folded.InputTokens += row.InputTokens
		folded.CacheReadTokens += row.CacheReadTokens
		folded.Requests += row.Requests
		folded.Share += row.Share
		if row.CostUSD == nil {
			costKnown = false
		} else {
			cost += *row.CostUSD
		}
	}
	if costKnown {
		folded.CostUSD = &cost
	}
	return folded
}

func (p coworkerScopedUsage) ListUsageEvents(ctx context.Context, filter servicedto.UsageFilter) (*servicedto.UsageEventsPage, error) {
	_, scoped, err := p.scope(ctx, filter)
	if err != nil {
		return nil, err
	}
	page, err := p.inner.ListUsageEvents(ctx, scoped)
	if err != nil {
		return nil, err
	}
	for index := range page.Events {
		page.Events[index].Source = p.names.Name(page.Events[index].AuthIndex)
	}
	return page, nil
}

func (p coworkerScopedUsage) StreamUsageEvents(ctx context.Context, filter servicedto.UsageFilter, emit func(servicedto.UsageEventRecord) error) error {
	_, scoped, err := p.scope(ctx, filter)
	if err != nil {
		return err
	}
	return p.inner.StreamUsageEvents(ctx, scoped, func(record servicedto.UsageEventRecord) error {
		record.Source = p.names.Name(record.AuthIndex)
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
	owner, scoped, err := p.scope(ctx, filter)
	if err != nil {
		return nil, err
	}
	snapshot, err := p.inner.GetAnalysis(ctx, scoped)
	if err != nil || snapshot == nil {
		return snapshot, err
	}
	snapshot.CredentialsComposition = coworkerCompositionItems(p.pseudonyms, p.names, owner, snapshot.CredentialsComposition)
	snapshot.AIProviderComposition = coworkerCompositionItems(p.pseudonyms, p.names, owner, snapshot.AIProviderComposition)
	return snapshot, nil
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
// nested time filter and rename each session source.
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
		page.Sessions[sessionIndex].Sources = coworkerSessionSources(p.pseudonyms, p.names, owner, page.Sessions[sessionIndex].Sources)
	}
	return page, nil
}

// coworkerUnattributedSourceKey is the owner-scoped identity of the merged row
// that replaces every session source without an auth_index.
const coworkerUnattributedSourceKey = "__unattributed_source__"

// coworkerSessionSources rebuilds each source identity for the coworker view. The
// response id is hashed from IdentityKey, which Admin derives from raw source and
// provider names when no auth_index exists, so the key is rebuilt from the owner,
// auth type and auth index only. Sources without an auth index merge into one
// Unattributed source, keeping totals, so no raw name reaches the id.
func coworkerSessionSources(pseudonyms *coworkerupstream.Pseudonymizer, names *CoworkerAccountNames, owner string, sources []servicedto.UsageSessionSource) []servicedto.UsageSessionSource {
	result := make([]servicedto.UsageSessionSource, 0, len(sources))
	var unattributed *servicedto.UsageSessionSource
	for _, source := range sources {
		if strings.TrimSpace(source.AuthIndex) == "" {
			if unattributed == nil {
				unattributed = &servicedto.UsageSessionSource{IdentityKey: owner + "\x00" + coworkerUnattributedSourceKey, Provider: coworkerRealtimeUnattributedLabel, Source: coworkerRealtimeUnattributedLabel}
			}
			unattributed.TotalTokens += source.TotalTokens
			unattributed.RecordCount += source.RecordCount
			continue
		}
		source.IdentityKey = pseudonyms.FilterToken(owner, source.AuthIndex)
		source.Source = names.Name(source.AuthIndex)
		if !strings.EqualFold(strings.TrimSpace(source.AuthType), "oauth") {
			// Admin falls back to the provider name for non-OAuth sources; replace it with the account name.
			source.Provider = source.Source
		}
		result = append(result, source)
	}
	if unattributed != nil {
		result = append(result, *unattributed)
	}
	return result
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
	pseudonyms *coworkerupstream.Pseudonymizer
	names      *CoworkerAccountNames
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
	if deps.pseudonyms == nil {
		panic("coworker usage routes require the pseudonym key")
	}
	if deps.names == nil {
		panic("coworker usage routes require the account names")
	}
	scoped := coworkerScopedUsage{inner: deps.usage, pseudonyms: deps.pseudonyms, names: deps.names}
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
		writeUsageOverviewComparisonsResponse(c, scoped, filter, ownKeys, false, nil)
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
		if err := resolveCoworkerSourceFilter(c.Request.Context(), scoped, &filter); err != nil {
			writeInternalError(c, "resolve coworker source filter failed", err)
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
			Events:     buildCoworkerUsageEventsPayload(rows.Events, apiKeyInfos, scoped.pseudonyms, scoped.names, owner),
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
			label := scoped.names.Name(authIndex)
			sources = append(sources, usageSourceFilterOption{Value: scoped.pseudonyms.FilterToken(owner, authIndex), Label: label, DisplayName: label})
		}
		slices.SortFunc(sources, func(left, right usageSourceFilterOption) int {
			return cmp.Or(compareCoworkerNames(left.Label, right.Label), cmp.Compare(left.Value, right.Value))
		})
		c.JSON(http.StatusOK, gin.H{"sources": sources})
	})
	registerUsageSessionsRoute(router, scoped, nil, ownKeys, usageSessionRelabel{
		sessionID: func(apiGroupKey, rootSessionID string) string {
			return coworkerSessionID(deps.pseudonyms, apiGroupKey, rootSessionID)
		},
		sourceType: func(sourceType string) string {
			return coworkerSessionSourceType(deps.pseudonyms, sourceType)
		},
	})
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

// coworkerUnmatchedSourceFilter names no auth index, so a token that matches none of the owner's accounts filters to an empty list.
const coworkerUnmatchedSourceFilter = "\x00unmatched-source"

// resolveCoworkerSourceFilter maps the owner-scoped source token from the coworker
// filter options back to the auth index it stands for. Only the owner's own accounts
// can be matched, so a foreign or stale token cannot widen the result.
func resolveCoworkerSourceFilter(ctx context.Context, scoped coworkerScopedUsage, filter *servicedto.UsageFilter) error {
	token := strings.TrimSpace(filter.Source)
	if token == "" {
		return nil
	}
	owner, ok := coworkerOwnerFromContext(ctx)
	if !ok {
		return service.ErrOwnerScopeRequired
	}
	options, err := scoped.ListUsageEventOwnerFilterOptions(ctx, servicedto.UsageFilter{})
	if err != nil {
		return err
	}
	filter.Source = ""
	filter.AuthIndex = coworkerUnmatchedSourceFilter
	for _, authIndex := range options.AuthIndexes {
		if scoped.pseudonyms.FilterToken(owner, authIndex) == token {
			filter.AuthIndex = authIndex
			break
		}
	}
	return nil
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
func buildCoworkerUsageEventsPayload(rows []servicedto.UsageEventRecord, apiKeyInfos map[string]analysisAPIKeyInfo, pseudonyms *coworkerupstream.Pseudonymizer, names *CoworkerAccountNames, owner string) []coworkerUsageEventPayload {
	base := buildUsageEventsPayload(rows, usageIdentityResolver{}, apiKeyInfos)
	payload := make([]coworkerUsageEventPayload, 0, len(base))
	for index, event := range base {
		// Coworker reads carry no identity resolver, so a missing identity is unknown, not deleted.
		event.IsDelete = false
		// Every auth type shows the account name; the Admin fallback would show the raw provider.
		event.Source = names.Name(rows[index].AuthIndex)
		event.AuthIndex = ""
		if rows[index].AuthIndex != "" {
			// The raw auth index is a hash of the auth file path, so the browser gets the keyed filter token instead.
			event.AuthIndex = pseudonyms.FilterToken(owner, rows[index].AuthIndex)
		}
		if event.SourceType != "" {
			event.SourceType = safeQuotaOnlyProvider(event.SourceType, pseudonyms)
		}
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
