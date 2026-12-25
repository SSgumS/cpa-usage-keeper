package test

import (
	"context"
	"encoding/json"
	"errors"
	"strings"
	"testing"
	"time"

	"cpa-usage-keeper/internal/cpa/dto/apicall"
	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/quota"
	"cpa-usage-keeper/internal/timeutil"

	"gorm.io/gorm"
)

const (
	syncedQuotaFiveHourSeconds int64 = 5 * 60 * 60
	syncedQuotaWeekSeconds     int64 = 7 * 24 * 60 * 60
)

var syncedQuotaNow = time.Date(2026, 12, 25, 12, 0, 0, 0, time.UTC)

type countingManagementClient struct {
	calls int
}

func (c *countingManagementClient) CallManagementAPI(context.Context, apicall.Request) (*apicall.Response, error) {
	c.calls++
	return nil, errors.New("upstream call is not allowed in the synced quota path")
}

func (c *countingManagementClient) ResetQuota(context.Context, string) error {
	c.calls++
	return errors.New("upstream reset is not allowed in the synced quota path")
}

type syncedQuotaCycleSeed struct {
	provider       string
	authIndex      string
	quotaKey       string
	windowSeconds  int64
	resetAt        time.Time
	lastObservedAt time.Time
}

func seedSyncedQuotaCycle(t *testing.T, db *gorm.DB, seed syncedQuotaCycleSeed) entities.QuotaCycle {
	t.Helper()
	started := seed.resetAt.Add(-time.Duration(seed.windowSeconds) * time.Second)
	cycle := entities.QuotaCycle{
		Provider:        seed.provider,
		AuthIndex:       seed.authIndex,
		QuotaKey:        seed.quotaKey,
		WindowSeconds:   seed.windowSeconds,
		ResetAtSource:   entities.QuotaResetAtSourceAbsolute,
		WindowStartedAt: started,
		ResetAt:         seed.resetAt,
		FirstObservedAt: started.Add(time.Minute),
		LastObservedAt:  seed.lastObservedAt,
		CreatedAt:       started,
		UpdatedAt:       seed.lastObservedAt,
	}
	if err := db.Create(&cycle).Error; err != nil {
		t.Fatalf("seed synced quota cycle: %v", err)
	}
	return cycle
}

func seedSyncedQuotaSegment(t *testing.T, db *gorm.DB, cycleID int64, remainingPercent int, observedAt time.Time) {
	t.Helper()
	segment := entities.QuotaPercentSegment{
		CycleID:          cycleID,
		RemainingPercent: remainingPercent,
		FirstObservedAt:  observedAt,
		LastObservedAt:   observedAt,
		ObservationCount: 1,
		CreatedAt:        observedAt,
		UpdatedAt:        observedAt,
	}
	if err := db.Create(&segment).Error; err != nil {
		t.Fatalf("seed synced quota segment: %v", err)
	}
}

func syncedQuotaRequest(authIndexes ...string) quota.CacheRequest {
	return quota.CacheRequest{AuthIndexes: authIndexes}
}

func TestGetSyncedCachedQuotaReturnsEachSupportedProviderWindow(t *testing.T) {
	cases := []struct {
		name          string
		provider      string
		quotaKey      string
		label         string
		windowSeconds int64
	}{
		{name: "codex primary", provider: "codex", quotaKey: "rate_limit.primary_window", label: "5h", windowSeconds: syncedQuotaFiveHourSeconds},
		{name: "claude five hour", provider: "claude", quotaKey: "five_hour", label: "5h", windowSeconds: syncedQuotaFiveHourSeconds},
		{name: "claude seven day", provider: "claude", quotaKey: "seven_day", label: "Weekly", windowSeconds: syncedQuotaWeekSeconds},
		{name: "antigravity gemini five hour", provider: "antigravity", quotaKey: "bucket.antigravity-gemini-models.5h", label: "5h", windowSeconds: syncedQuotaFiveHourSeconds},
		{name: "xai weekly billing", provider: "xai", quotaKey: "billing.weekly", label: "Weekly", windowSeconds: syncedQuotaWeekSeconds},
		{name: "zcode five hour", provider: "zcode", quotaKey: "five_hour", label: "5h", windowSeconds: syncedQuotaFiveHourSeconds},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			db := openQuotaTestDB(t)
			authIndex := "auth-" + tc.provider
			seedUsageIdentity(t, db, entities.UsageIdentity{AuthType: entities.UsageIdentityAuthTypeCredential, Identity: authIndex, Type: tc.provider})
			resetAt := syncedQuotaNow.Add(time.Hour)
			lastObserved := syncedQuotaNow.Add(-10 * time.Minute)
			cycle := seedSyncedQuotaCycle(t, db, syncedQuotaCycleSeed{provider: tc.provider, authIndex: authIndex, quotaKey: tc.quotaKey, windowSeconds: tc.windowSeconds, resetAt: resetAt, lastObservedAt: lastObserved})
			seedSyncedQuotaSegment(t, db, cycle.ID, 40, lastObserved)

			response, err := quota.GetSyncedCachedQuota(context.Background(), db, syncedQuotaRequest(authIndex), syncedQuotaNow)
			if err != nil {
				t.Fatalf("GetSyncedCachedQuota returned error: %v", err)
			}
			if len(response.Items) != 1 {
				t.Fatalf("items = %d, want 1", len(response.Items))
			}
			item := response.Items[0]
			if item.Status != quota.RefreshTaskStatusCompleted || item.Quota == nil || item.Quota.ID != authIndex {
				t.Fatalf("item = %+v, want completed quota for %s", item, authIndex)
			}
			if item.RefreshedAt == nil || !item.RefreshedAt.Equal(lastObserved) {
				t.Fatalf("refreshed_at = %v, want last observed %v", item.RefreshedAt, lastObserved)
			}
			if len(item.Quota.Quota) != 1 {
				t.Fatalf("rows = %d, want 1", len(item.Quota.Quota))
			}
			row := item.Quota.Quota[0]
			if row.Key != tc.quotaKey || row.Label != tc.label {
				t.Fatalf("row key/label = %q/%q, want %q/%q", row.Key, row.Label, tc.quotaKey, tc.label)
			}
			if row.UsedPercent == nil || *row.UsedPercent != 60 {
				t.Fatalf("usedPercent = %v, want 60 for 40%% left", row.UsedPercent)
			}
			if row.LimitReached == nil || *row.LimitReached {
				t.Fatalf("limitReached = %v, want false with 40%% left", row.LimitReached)
			}
			if row.Window == nil || row.Window.Seconds == nil || *row.Window.Seconds != tc.windowSeconds {
				t.Fatalf("window = %+v, want %d seconds", row.Window, tc.windowSeconds)
			}
			if row.ResetAt != timeutil.FormatStorageTime(resetAt) {
				t.Fatalf("resetAt = %q, want %q", row.ResetAt, timeutil.FormatStorageTime(resetAt))
			}
		})
	}
}

func TestGetSyncedCachedQuotaOrdersCodexWindowsByProviderSpec(t *testing.T) {
	db := openQuotaTestDB(t)
	seedUsageIdentity(t, db, entities.UsageIdentity{AuthType: entities.UsageIdentityAuthTypeCredential, Identity: "auth-codex", Type: "codex"})
	lastObserved := syncedQuotaNow.Add(-10 * time.Minute)
	secondary := seedSyncedQuotaCycle(t, db, syncedQuotaCycleSeed{provider: "codex", authIndex: "auth-codex", quotaKey: "rate_limit.secondary_window", windowSeconds: syncedQuotaWeekSeconds, resetAt: syncedQuotaNow.Add(2 * time.Hour), lastObservedAt: lastObserved})
	seedSyncedQuotaSegment(t, db, secondary.ID, 80, lastObserved)
	primary := seedSyncedQuotaCycle(t, db, syncedQuotaCycleSeed{provider: "codex", authIndex: "auth-codex", quotaKey: "rate_limit.primary_window", windowSeconds: syncedQuotaFiveHourSeconds, resetAt: syncedQuotaNow.Add(time.Hour), lastObservedAt: lastObserved})
	seedSyncedQuotaSegment(t, db, primary.ID, 10, lastObserved)

	response, err := quota.GetSyncedCachedQuota(context.Background(), db, syncedQuotaRequest("auth-codex"), syncedQuotaNow)
	if err != nil || len(response.Items) != 1 {
		t.Fatalf("GetSyncedCachedQuota = %d items, err=%v; want 1", len(response.Items), err)
	}
	rows := response.Items[0].Quota.Quota
	if len(rows) != 2 || rows[0].Key != "rate_limit.primary_window" || rows[1].Key != "rate_limit.secondary_window" {
		t.Fatalf("row keys = %+v, want primary then secondary", rows)
	}
}

func TestGetSyncedCachedQuotaUsesLatestSegmentForPercentAndLimit(t *testing.T) {
	cases := []struct {
		name        string
		earlier     int
		latest      int
		wantUsed    float64
		wantReached bool
	}{
		{name: "latest partly used", earlier: 0, latest: 25, wantUsed: 75, wantReached: false},
		{name: "latest exhausted", earlier: 90, latest: 0, wantUsed: 100, wantReached: true},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			db := openQuotaTestDB(t)
			seedUsageIdentity(t, db, entities.UsageIdentity{AuthType: entities.UsageIdentityAuthTypeCredential, Identity: "auth-claude", Type: "claude"})
			latestAt := syncedQuotaNow.Add(-5 * time.Minute)
			cycle := seedSyncedQuotaCycle(t, db, syncedQuotaCycleSeed{provider: "claude", authIndex: "auth-claude", quotaKey: "five_hour", windowSeconds: syncedQuotaFiveHourSeconds, resetAt: syncedQuotaNow.Add(time.Hour), lastObservedAt: latestAt})
			seedSyncedQuotaSegment(t, db, cycle.ID, tc.earlier, syncedQuotaNow.Add(-30*time.Minute))
			seedSyncedQuotaSegment(t, db, cycle.ID, tc.latest, latestAt)

			response, err := quota.GetSyncedCachedQuota(context.Background(), db, syncedQuotaRequest("auth-claude"), syncedQuotaNow)
			if err != nil || len(response.Items) != 1 || len(response.Items[0].Quota.Quota) != 1 {
				t.Fatalf("GetSyncedCachedQuota = %+v, err=%v; want one row", response, err)
			}
			row := response.Items[0].Quota.Quota[0]
			if row.UsedPercent == nil || *row.UsedPercent != tc.wantUsed {
				t.Fatalf("usedPercent = %v, want %v", row.UsedPercent, tc.wantUsed)
			}
			if row.LimitReached == nil || *row.LimitReached != tc.wantReached {
				t.Fatalf("limitReached = %v, want %v", row.LimitReached, tc.wantReached)
			}
		})
	}
}

func TestGetSyncedCachedQuotaOmitsExpiredWindow(t *testing.T) {
	db := openQuotaTestDB(t)
	seedUsageIdentity(t, db, entities.UsageIdentity{AuthType: entities.UsageIdentityAuthTypeCredential, Identity: "auth-claude", Type: "claude"})
	expiredReset := syncedQuotaNow.Add(-time.Minute)
	cycle := seedSyncedQuotaCycle(t, db, syncedQuotaCycleSeed{provider: "claude", authIndex: "auth-claude", quotaKey: "five_hour", windowSeconds: syncedQuotaFiveHourSeconds, resetAt: expiredReset, lastObservedAt: syncedQuotaNow.Add(-2 * time.Hour)})
	seedSyncedQuotaSegment(t, db, cycle.ID, 30, syncedQuotaNow.Add(-2*time.Hour))

	response, err := quota.GetSyncedCachedQuota(context.Background(), db, syncedQuotaRequest("auth-claude"), syncedQuotaNow)
	if err != nil {
		t.Fatalf("GetSyncedCachedQuota returned error: %v", err)
	}
	if len(response.Items) != 0 {
		t.Fatalf("items = %+v, want none for expired window", response.Items)
	}
}

func TestGetSyncedCachedQuotaOmitsDeletedAccount(t *testing.T) {
	db := openQuotaTestDB(t)
	seedUsageIdentity(t, db, entities.UsageIdentity{AuthType: entities.UsageIdentityAuthTypeCredential, Identity: "auth-deleted", Type: "codex", IsDeleted: true})
	lastObserved := syncedQuotaNow.Add(-10 * time.Minute)
	cycle := seedSyncedQuotaCycle(t, db, syncedQuotaCycleSeed{provider: "codex", authIndex: "auth-deleted", quotaKey: "rate_limit.primary_window", windowSeconds: syncedQuotaFiveHourSeconds, resetAt: syncedQuotaNow.Add(time.Hour), lastObservedAt: lastObserved})
	seedSyncedQuotaSegment(t, db, cycle.ID, 50, lastObserved)

	response, err := quota.GetSyncedCachedQuota(context.Background(), db, syncedQuotaRequest("auth-deleted"), syncedQuotaNow)
	if err != nil {
		t.Fatalf("GetSyncedCachedQuota returned error: %v", err)
	}
	if len(response.Items) != 0 {
		t.Fatalf("items = %+v, want none for deleted account", response.Items)
	}
}

func TestGetSyncedCachedQuotaOmitsUnsupportedProvider(t *testing.T) {
	db := openQuotaTestDB(t)
	seedUsageIdentity(t, db, entities.UsageIdentity{AuthType: entities.UsageIdentityAuthTypeCredential, Identity: "auth-openai", Type: "openai"})
	lastObserved := syncedQuotaNow.Add(-10 * time.Minute)
	cycle := seedSyncedQuotaCycle(t, db, syncedQuotaCycleSeed{provider: "openai", authIndex: "auth-openai", quotaKey: "rate_limit.primary_window", windowSeconds: syncedQuotaFiveHourSeconds, resetAt: syncedQuotaNow.Add(time.Hour), lastObservedAt: lastObserved})
	seedSyncedQuotaSegment(t, db, cycle.ID, 50, lastObserved)

	response, err := quota.GetSyncedCachedQuota(context.Background(), db, syncedQuotaRequest("auth-openai"), syncedQuotaNow)
	if err != nil {
		t.Fatalf("GetSyncedCachedQuota returned error: %v", err)
	}
	if len(response.Items) != 0 {
		t.Fatalf("items = %+v, want none for unsupported provider", response.Items)
	}
}

func TestGetSyncedCachedQuotaOmitsAccountWithoutObservedOpenCycle(t *testing.T) {
	db := openQuotaTestDB(t)
	seedUsageIdentity(t, db, entities.UsageIdentity{AuthType: entities.UsageIdentityAuthTypeCredential, Identity: "auth-unobserved", Type: "codex"})
	seedSyncedQuotaCycle(t, db, syncedQuotaCycleSeed{provider: "codex", authIndex: "auth-unobserved", quotaKey: "rate_limit.primary_window", windowSeconds: syncedQuotaFiveHourSeconds, resetAt: syncedQuotaNow.Add(time.Hour), lastObservedAt: syncedQuotaNow.Add(-10 * time.Minute)})

	response, err := quota.GetSyncedCachedQuota(context.Background(), db, syncedQuotaRequest("auth-unobserved", "auth-never-synced"), syncedQuotaNow)
	if err != nil {
		t.Fatalf("GetSyncedCachedQuota returned error: %v", err)
	}
	if len(response.Items) != 0 {
		t.Fatalf("items = %+v, want none without a segment or identity", response.Items)
	}
}

func TestGetSyncedCachedQuotaNeverCallsUpstream(t *testing.T) {
	db := openQuotaTestDB(t)
	seedUsageIdentity(t, db, entities.UsageIdentity{AuthType: entities.UsageIdentityAuthTypeCredential, Identity: "auth-codex", Type: "codex"})
	lastObserved := syncedQuotaNow.Add(-10 * time.Minute)
	cycle := seedSyncedQuotaCycle(t, db, syncedQuotaCycleSeed{provider: "codex", authIndex: "auth-codex", quotaKey: "rate_limit.primary_window", windowSeconds: syncedQuotaFiveHourSeconds, resetAt: syncedQuotaNow.Add(time.Hour), lastObservedAt: lastObserved})
	seedSyncedQuotaSegment(t, db, cycle.ID, 50, lastObserved)
	upstream := &countingManagementClient{}
	quota.NewService(db, upstream)

	response, err := quota.GetSyncedCachedQuota(context.Background(), db, syncedQuotaRequest("auth-codex"), syncedQuotaNow)
	if err != nil || len(response.Items) != 1 {
		t.Fatalf("GetSyncedCachedQuota = %d items, err=%v; want 1", len(response.Items), err)
	}
	if upstream.calls != 0 {
		t.Fatalf("upstream calls = %d, want 0", upstream.calls)
	}
}

func TestGetSyncedCachedQuotaRejectsEmptyRequestAndNilDatabase(t *testing.T) {
	db := openQuotaTestDB(t)
	if _, err := quota.GetSyncedCachedQuota(context.Background(), db, quota.CacheRequest{}, syncedQuotaNow); !errors.Is(err, quota.ErrValidation) {
		t.Fatalf("empty request error = %v, want ErrValidation", err)
	}
	if _, err := quota.GetSyncedCachedQuota(context.Background(), nil, syncedQuotaRequest("auth-codex"), syncedQuotaNow); err == nil {
		t.Fatal("nil database returned no error")
	}
}

func TestGetSyncedCachedQuotaJSONKeepsCardContract(t *testing.T) {
	db := openQuotaTestDB(t)
	fileName := "codex-user.json"
	planned := "plus"
	seedUsageIdentity(t, db, entities.UsageIdentity{AuthType: entities.UsageIdentityAuthTypeCredential, Identity: "auth-codex", Type: "codex", FileName: &fileName, SubscriptionPlan: &planned})
	lastObserved := syncedQuotaNow.Add(-10 * time.Minute)
	cycle := seedSyncedQuotaCycle(t, db, syncedQuotaCycleSeed{provider: "codex", authIndex: "auth-codex", quotaKey: "rate_limit.primary_window", windowSeconds: syncedQuotaFiveHourSeconds, resetAt: syncedQuotaNow.Add(time.Hour), lastObservedAt: lastObserved})
	seedSyncedQuotaSegment(t, db, cycle.ID, 0, lastObserved)

	response, err := quota.GetSyncedCachedQuota(context.Background(), db, syncedQuotaRequest("auth-codex"), syncedQuotaNow)
	if err != nil || len(response.Items) != 1 {
		t.Fatalf("GetSyncedCachedQuota = %d items, err=%v; want 1", len(response.Items), err)
	}
	encoded, err := json.Marshal(response)
	if err != nil {
		t.Fatalf("marshal response: %v", err)
	}
	var decoded struct {
		Items []map[string]any `json:"items"`
	}
	if err := json.Unmarshal(encoded, &decoded); err != nil {
		t.Fatalf("unmarshal response: %v", err)
	}
	item := decoded.Items[0]
	requireJSONKeys(t, item, "auth_index", "status", "refreshed_at", "file_name", "quota")
	quotaObject := item["quota"].(map[string]any)
	requireJSONKeys(t, quotaObject, "id", "quota", "subscription")
	subscription := quotaObject["subscription"].(map[string]any)
	requireJSONKeys(t, subscription, "provider", "plan")
	row := quotaObject["quota"].([]any)[0].(map[string]any)
	requireJSONKeys(t, row, "key", "label", "usedPercent", "limitReached", "window", "resetAt")
	if row["limitReached"] != true || row["usedPercent"] != float64(100) {
		t.Fatalf("row = %+v, want exhausted window", row)
	}
	if subscription["plan"] != "plus" {
		t.Fatalf("subscription plan = %v, want plus", subscription["plan"])
	}
}

func TestSyncedServiceServesCardsFromQuotaCyclesWithoutUpstream(t *testing.T) {
	db := openQuotaTestDB(t)
	seedUsageIdentity(t, db, entities.UsageIdentity{AuthType: entities.UsageIdentityAuthTypeCredential, Identity: "auth-codex", Type: "codex", Provider: "codex"})
	observedAt := time.Now().UTC().Truncate(time.Second).Add(-time.Minute)
	cycle := seedSyncedQuotaCycle(t, db, syncedQuotaCycleSeed{provider: "codex", authIndex: "auth-codex", quotaKey: "rate_limit.primary_window", windowSeconds: syncedQuotaFiveHourSeconds, resetAt: observedAt.Add(time.Hour), lastObservedAt: observedAt})
	seedSyncedQuotaSegment(t, db, cycle.ID, 25, observedAt)
	service := quota.NewSyncedService(db)
	t.Cleanup(service.StopRefreshTasks)

	response, err := service.GetCachedQuota(context.Background(), syncedQuotaRequest("auth-codex"))
	if err != nil || len(response.Items) != 1 {
		t.Fatalf("GetCachedQuota = %d items, err=%v; want 1 card from quota_cycles", len(response.Items), err)
	}
	row := response.Items[0].Quota.Quota[0]
	if row.UsedPercent == nil || *row.UsedPercent != 75 {
		t.Fatalf("usedPercent = %v, want 75", row.UsedPercent)
	}

	refresh, err := service.Refresh(context.Background(), quota.RefreshRequest{AuthIndexes: []string{"auth-codex"}})
	if err != nil || refresh.Accepted != 0 {
		t.Fatalf("Refresh accepted %d tasks, err=%v; want none", refresh.Accepted, err)
	}
	if _, err := service.Check(context.Background(), quota.CheckRequest{AuthIndex: "auth-codex"}); !errors.Is(err, quota.ErrUnsupportedType) {
		t.Fatalf("Check error = %v, want ErrUnsupportedType without an upstream", err)
	}
}

func TestSyncedServiceRejectsHeaderAndHistoryObservations(t *testing.T) {
	db := openQuotaTestDB(t)
	snapshot := []*quota.UsageHeaderSnapshot{{AuthIndex: "auth-codex", ObservedAt: time.Now()}}

	live := quota.NewService(db, &countingManagementClient{})
	t.Cleanup(live.StopRefreshTasks)
	if !live.TryAppendUsageHeaderSnapshots(snapshot) {
		t.Fatal("live service rejected a header snapshot")
	}

	synced := quota.NewSyncedService(db)
	if synced.TryAppendUsageHeaderSnapshots(snapshot) {
		t.Fatal("synced service accepted a header snapshot; main owns quota observations")
	}
	stopped := make(chan struct{})
	go func() {
		synced.StopRefreshTasks()
		synced.StopRefreshTasks()
		close(stopped)
	}()
	select {
	case <-stopped:
	case <-time.After(5 * time.Second):
		t.Fatal("StopRefreshTasks blocked without background workers")
	}
}

func TestSyncedServiceReportsInspectionUnavailable(t *testing.T) {
	db := openQuotaTestDB(t)
	seedUsageIdentity(t, db, entities.UsageIdentity{AuthType: entities.UsageIdentityAuthTypeCredential, Identity: "auth-codex", Type: "codex"})
	synced := quota.NewSyncedService(db)
	t.Cleanup(synced.StopRefreshTasks)
	for name, read := range map[string]func(context.Context) (quota.InspectionStatus, error){"get": synced.GetInspectionStatus, "start": synced.StartInspection} {
		status, err := read(context.Background())
		if err != nil {
			t.Fatalf("%s inspection: %v", name, err)
		}
		if status.Available == nil || *status.Available || status.Total != 0 || status.Results == nil || len(status.Results) != 0 {
			t.Fatalf("%s inspection = %+v, want an empty unavailable result", name, status)
		}
	}

	live := quota.NewService(db, &countingManagementClient{})
	t.Cleanup(live.StopRefreshTasks)
	status, err := live.GetInspectionStatus(context.Background())
	if err != nil {
		t.Fatalf("live inspection: %v", err)
	}
	encoded, err := json.Marshal(status)
	if err != nil {
		t.Fatalf("marshal live inspection: %v", err)
	}
	if status.Total != 1 || strings.Contains(string(encoded), `"available"`) {
		t.Fatalf("main inspection answer changed: %s", encoded)
	}
}

func requireJSONKeys(t *testing.T, object map[string]any, keys ...string) {
	t.Helper()
	for _, key := range keys {
		if _, ok := object[key]; !ok {
			t.Fatalf("JSON object missing %q: %+v", key, object)
		}
	}
}
