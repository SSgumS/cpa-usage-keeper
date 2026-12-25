package quota

import (
	"context"
	"fmt"
	"slices"
	"strings"
	"time"

	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/repository"
	repositorydto "cpa-usage-keeper/internal/repository/dto"
	"cpa-usage-keeper/internal/timeutil"

	"gorm.io/gorm"
)

// GetSyncedCachedQuota 从同步到本地的限额周期和最新百分比段组装额度卡片。
// 它只读本地表，不接收上游客户端；已删除凭证、不支持的渠道和没有未过期观测周期的凭证都不返回条目。
func GetSyncedCachedQuota(ctx context.Context, db *gorm.DB, request CacheRequest, now time.Time) (CacheResponse, error) {
	if len(request.AuthIndexes) == 0 {
		return CacheResponse{}, fmt.Errorf("%w: auth_indexes are required", ErrValidation)
	}
	if db == nil {
		return CacheResponse{}, fmt.Errorf("get synced cached quota: database is nil")
	}
	if ctx == nil {
		ctx = context.Background()
	}
	authIndexes := uniqueRequestedAuthIndexes(request.AuthIndexes)
	identities, err := repository.ListActiveCredentialUsageIdentitiesByAuthIndexes(ctx, db, authIndexes)
	if err != nil {
		return CacheResponse{}, fmt.Errorf("get synced cached quota identities: %w", err)
	}
	identityByAuthIndex := make(map[string]entities.UsageIdentity, len(identities))
	for _, identity := range identities {
		if _, supported := repositorydto.LookupQuotaHistoryProvider(identity.Type); supported {
			identityByAuthIndex[identity.Identity] = identity
		}
	}
	if len(identityByAuthIndex) == 0 {
		return CacheResponse{Items: []CachedQuotaItem{}}, nil
	}

	cycles, err := loadOpenSyncedQuotaCycles(ctx, db, identityByAuthIndex, now)
	if err != nil {
		return CacheResponse{}, err
	}
	latestSegments, err := loadLatestSyncedQuotaSegments(ctx, db, cycles)
	if err != nil {
		return CacheResponse{}, err
	}

	windowsByAuthIndex := make(map[string][]syncedQuotaWindow, len(identityByAuthIndex))
	for _, cycle := range cycles {
		identity := identityByAuthIndex[cycle.AuthIndex]
		provider := normalizeIdentityType(identity.Type)
		if cycle.Provider != provider {
			continue
		}
		spec, ok := repositorydto.QuotaWindowSpecByKey(provider, cycle.QuotaKey)
		segment, observed := latestSegments[cycle.ID]
		if !ok || !observed {
			continue
		}
		windowsByAuthIndex[cycle.AuthIndex] = append(windowsByAuthIndex[cycle.AuthIndex], syncedQuotaWindow{
			order:      spec.Order,
			resetAt:    cycle.ResetAt,
			observedAt: cycle.LastObservedAt,
			row:        syncedQuotaRow(cycle, spec, segment),
		})
	}

	response := CacheResponse{Items: make([]CachedQuotaItem, 0, len(windowsByAuthIndex))}
	for _, authIndex := range authIndexes {
		identity, ok := identityByAuthIndex[authIndex]
		windows := windowsByAuthIndex[authIndex]
		if !ok || len(windows) == 0 {
			continue
		}
		response.Items = append(response.Items, syncedCachedQuotaItem(authIndex, identity, windows))
	}
	return response, nil
}

type syncedQuotaWindow struct {
	order      int
	resetAt    time.Time
	observedAt time.Time
	row        QuotaRow
}

func uniqueRequestedAuthIndexes(authIndexes []string) []string {
	result := make([]string, 0, len(authIndexes))
	seen := make(map[string]struct{}, len(authIndexes))
	for _, rawAuthIndex := range authIndexes {
		authIndex := strings.TrimSpace(rawAuthIndex)
		if authIndex == "" {
			continue
		}
		if _, ok := seen[authIndex]; ok {
			continue
		}
		seen[authIndex] = struct{}{}
		result = append(result, authIndex)
	}
	return result
}

func loadOpenSyncedQuotaCycles(ctx context.Context, db *gorm.DB, identityByAuthIndex map[string]entities.UsageIdentity, now time.Time) ([]entities.QuotaCycle, error) {
	authIndexes := make([]string, 0, len(identityByAuthIndex))
	for authIndex := range identityByAuthIndex {
		authIndexes = append(authIndexes, authIndex)
	}
	var cycles []entities.QuotaCycle
	if err := db.WithContext(ctx).
		Where("auth_index IN ? AND reset_at > ?", authIndexes, timeutil.FormatSortableStorageTime(now)).
		Order("id").
		Find(&cycles).Error; err != nil {
		return nil, fmt.Errorf("load open synced quota cycles: %w", err)
	}
	return cycles, nil
}

// loadLatestSyncedQuotaSegments 按周期返回最后观察时间最新的百分比段，即当前剩余量。
func loadLatestSyncedQuotaSegments(ctx context.Context, db *gorm.DB, cycles []entities.QuotaCycle) (map[int64]entities.QuotaPercentSegment, error) {
	latest := make(map[int64]entities.QuotaPercentSegment, len(cycles))
	if len(cycles) == 0 {
		return latest, nil
	}
	cycleIDs := make([]int64, 0, len(cycles))
	for _, cycle := range cycles {
		cycleIDs = append(cycleIDs, cycle.ID)
	}
	var segments []entities.QuotaPercentSegment
	if err := db.WithContext(ctx).Where("cycle_id IN ?", cycleIDs).Find(&segments).Error; err != nil {
		return nil, fmt.Errorf("load synced quota percent segments: %w", err)
	}
	for _, segment := range segments {
		current, ok := latest[segment.CycleID]
		if !ok || segment.LastObservedAt.After(current.LastObservedAt) || (segment.LastObservedAt.Equal(current.LastObservedAt) && segment.ID > current.ID) {
			latest[segment.CycleID] = segment
		}
	}
	return latest, nil
}

func syncedQuotaRow(cycle entities.QuotaCycle, spec repositorydto.QuotaWindowSpec, segment entities.QuotaPercentSegment) QuotaRow {
	row := QuotaRow{
		Key:          cycle.QuotaKey,
		Label:        syncedQuotaWindowLabel(cycle.WindowSeconds),
		Scope:        "window",
		GroupKey:     spec.GroupKey,
		GroupLabel:   spec.GroupLabel,
		UsedPercent:  floatPtr(float64(100 - segment.RemainingPercent)),
		LimitReached: boolPtr(segment.RemainingPercent == 0),
		Window:       &QuotaWindow{Seconds: intPtr(cycle.WindowSeconds)},
		ResetAt:      timeutil.FormatStorageTime(cycle.ResetAt),
	}
	if spec.GroupKey != "" {
		row.Scope = "quota_group"
	}
	return row
}

func syncedQuotaWindowLabel(windowSeconds int64) string {
	switch windowSeconds {
	case quotaWindowFiveHourSeconds:
		return "5h"
	case quotaWindowSevenDaySeconds:
		return "Weekly"
	case quotaWindowThirtyDaySeconds, quotaWindowAverageMonthSeconds:
		return "Monthly"
	}
	return ""
}

func syncedCachedQuotaItem(authIndex string, identity entities.UsageIdentity, windows []syncedQuotaWindow) CachedQuotaItem {
	slices.SortStableFunc(windows, func(a, b syncedQuotaWindow) int {
		if a.order != b.order {
			return a.order - b.order
		}
		return a.resetAt.Compare(b.resetAt)
	})
	rows := make([]QuotaRow, 0, len(windows))
	refreshedAt := windows[0].observedAt
	for _, window := range windows {
		rows = append(rows, window.row)
		if window.observedAt.After(refreshedAt) {
			refreshedAt = window.observedAt
		}
	}
	provider := normalizeIdentityType(identity.Type)
	check := &CheckResponse{ID: authIndex, Quota: rows}
	if plan := repository.UsageIdentitySubscriptionPlan(identity, provider); plan != "" {
		check.Subscription = &SubscriptionInfo{Provider: provider, Plan: plan}
	}
	return CachedQuotaItem{
		AuthIndex:   authIndex,
		FileName:    identity.FileName,
		Status:      RefreshTaskStatusCompleted,
		Quota:       check,
		RefreshedAt: &refreshedAt,
	}
}
