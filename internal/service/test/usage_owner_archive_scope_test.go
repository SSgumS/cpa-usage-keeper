package test

import (
	"context"
	"fmt"
	"math"
	"testing"
	"time"

	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/pricing"
	"cpa-usage-keeper/internal/service"
	"cpa-usage-keeper/internal/service/dto"
	"gorm.io/gorm"
)

// moveUsageEventToArchive reproduces the retention move: copy the row into the archive
// with identical ID and columns, then remove it from the hot table.
func moveUsageEventToArchive(t *testing.T, db *gorm.DB, id int64) {
	t.Helper()
	copyColumns := fmt.Sprintf("INSERT INTO usage_events_archive (%[1]s) SELECT %[1]s FROM usage_events WHERE id = ?", entities.UsageEventStorageColumns)
	if err := db.Exec(copyColumns, id).Error; err != nil {
		t.Fatalf("copy event %d to archive: %v", id, err)
	}
	if err := db.Exec("DELETE FROM usage_events WHERE id = ?", id).Error; err != nil {
		t.Fatalf("delete event %d from hot table: %v", id, err)
	}
}

func seedOwnerArchiveScopeEvents(t *testing.T, db *gorm.DB, now time.Time) map[string]int64 {
	t.Helper()
	events := []entities.UsageEvent{
		{APIGroupKey: "a", SessionID: "root", Timestamp: now.Add(-30 * time.Minute), Model: "owner-a-model", AuthIndex: "a-credential", CostUSD: new(0.25), CostAvailable: new(true)},
		{APIGroupKey: "a", SessionID: "child", ParentSessionID: new("root"), Timestamp: now.Add(-20 * time.Minute), Model: "owner-a-model", AuthIndex: "a-credential", CostUSD: new(0.5), CostAvailable: new(true)},
		{APIGroupKey: "b", SessionID: "root", Timestamp: now.Add(-25 * time.Minute), Model: "owner-b-model", AuthIndex: "b-credential", CostUSD: new(9.0), CostAvailable: new(true)},
		{APIGroupKey: "b", SessionID: "other", Timestamp: now.Add(-10 * time.Minute), Model: "owner-b-model", AuthIndex: "b-credential", CostUSD: new(9.0), CostAvailable: new(true)},
	}
	if err := db.Create(&events).Error; err != nil {
		t.Fatal(err)
	}
	ids := make(map[string]int64, len(events))
	ids["a-root"], ids["a-child"], ids["b-root"], ids["b-other"] = events[0].ID, events[1].ID, events[2].ID, events[3].ID
	moveUsageEventToArchive(t, db, ids["a-child"])
	moveUsageEventToArchive(t, db, ids["b-other"])
	return ids
}

func ownerLockedFilter(owner string, start, end time.Time) dto.UsageFilter {
	return dto.UsageFilter{StartTime: &start, EndTime: &end, OwnerAPIGroupKey: new(owner)}
}

func TestOwnerLockedEventsIncludeArchivedRowsAcrossPagesAndCount(t *testing.T) {
	db := openUsageServiceTestDatabase(t)
	now := time.Now()
	start, end := now.Add(-time.Hour), now.Add(time.Hour)
	ids := seedOwnerArchiveScopeEvents(t, db, now)
	usage := service.NewUsageService(db, pricing.NewCatalog(pricing.EmptySnapshot()))

	filter := ownerLockedFilter("a", start, end)
	filter.Page, filter.PageSize = 1, 1
	first, err := usage.ListUsageEvents(context.Background(), filter)
	if err != nil {
		t.Fatal(err)
	}
	if first.TotalCount != 2 || first.TotalPages != 2 {
		t.Fatalf("owner a count must include archived child: total=%d pages=%d", first.TotalCount, first.TotalPages)
	}
	filter.Page = 2
	second, err := usage.ListUsageEvents(context.Background(), filter)
	if err != nil {
		t.Fatal(err)
	}
	seen := map[int64]bool{}
	for _, page := range []*dto.UsageEventsPage{first, second} {
		for _, event := range page.Events {
			if event.APIGroupKey != "a" {
				t.Fatalf("owner lock leaked event %+v", event)
			}
			seen[event.ID] = true
		}
	}
	if !seen[ids["a-root"]] || !seen[ids["a-child"]] || len(seen) != 2 {
		t.Fatalf("owner a pages must include hot and archived rows, got %v want %v and %v", seen, ids["a-root"], ids["a-child"])
	}

	cursorFilter := ownerLockedFilter("a", start, end)
	cursorFilter.CursorMode, cursorFilter.PageSize = true, 1
	cursorPage, err := usage.ListUsageEvents(context.Background(), cursorFilter)
	if err != nil {
		t.Fatal(err)
	}
	if len(cursorPage.Events) != 1 || !cursorPage.HasMore || cursorPage.Events[0].ID != ids["a-child"] {
		t.Fatalf("newest-first cursor page must start at archived child: %+v", cursorPage)
	}
	cursorFilter.CursorTimestamp = &cursorPage.Events[0].Timestamp
	cursorFilter.CursorID = cursorPage.Events[0].ID
	cursorNext, err := usage.ListUsageEvents(context.Background(), cursorFilter)
	if err != nil {
		t.Fatal(err)
	}
	if len(cursorNext.Events) != 1 || cursorNext.Events[0].ID != ids["a-root"] || cursorNext.HasMore {
		t.Fatalf("cursor continuation must return hot root after archived child, got %+v", cursorNext.Events)
	}
}

func TestOwnerLockedSessionsIncludeArchivedMembersWithoutCrossOwnerLeak(t *testing.T) {
	db := openUsageServiceTestDatabase(t)
	now := time.Now()
	start, end := now.Add(-time.Hour), now.Add(time.Hour)
	seedOwnerArchiveScopeEvents(t, db, now)
	usage := service.NewUsageService(db, pricing.NewCatalog(pricing.EmptySnapshot())).(service.UsageSessionsProvider)

	page, err := usage.ListUsageSessions(context.Background(), dto.UsageSessionsFilter{Time: ownerLockedFilter("a", start, end)})
	if err != nil {
		t.Fatal(err)
	}
	if len(page.Sessions) != 1 {
		t.Fatalf("owner a sessions=%+v", page.Sessions)
	}
	root := page.Sessions[0]
	if root.APIGroupKey != "a" || root.RootSessionID != "root" || root.TotalCount != 2 || root.SubagentCount != 1 || math.Abs(root.KnownCostUSD-0.75) > 1e-9 {
		t.Fatalf("owner a session must include archived child and exclude owner b: %+v", root)
	}

	otherPage, err := usage.ListUsageSessions(context.Background(), dto.UsageSessionsFilter{Time: ownerLockedFilter("b", start, end)})
	if err != nil {
		t.Fatal(err)
	}
	if len(otherPage.Sessions) != 2 {
		t.Fatalf("owner b sessions=%+v", otherPage.Sessions)
	}
	for _, session := range otherPage.Sessions {
		if session.APIGroupKey != "b" || session.TotalCount != 1 || math.Abs(session.KnownCostUSD-9.0) > 1e-9 {
			t.Fatalf("owner b session must include only its own archived and hot rows: %+v", session)
		}
	}
}

func TestUnlockedAdminEventsAndSessionsKeepHotOnlyScope(t *testing.T) {
	db := openUsageServiceTestDatabase(t)
	now := time.Now()
	start, end := now.Add(-time.Hour), now.Add(time.Hour)
	ids := seedOwnerArchiveScopeEvents(t, db, now)
	usage := service.NewUsageService(db, pricing.NewCatalog(pricing.EmptySnapshot()))

	page, err := usage.ListUsageEvents(context.Background(), dto.UsageFilter{StartTime: &start, EndTime: &end, PageSize: 10})
	if err != nil {
		t.Fatal(err)
	}
	if page.TotalCount != 2 {
		t.Fatalf("admin events must keep hot-only scope, total=%d events=%+v", page.TotalCount, page.Events)
	}
	for _, event := range page.Events {
		if event.ID == ids["a-child"] || event.ID == ids["b-other"] {
			t.Fatalf("admin events must not include archived row %d", event.ID)
		}
	}

	sessions, err := usage.(service.UsageSessionsProvider).ListUsageSessions(context.Background(), dto.UsageSessionsFilter{Time: dto.UsageFilter{StartTime: &start, EndTime: &end}})
	if err != nil {
		t.Fatal(err)
	}
	for _, session := range sessions.Sessions {
		if session.APIGroupKey == "a" && session.RootSessionID == "root" && session.TotalCount != 1 {
			t.Fatalf("admin sessions must keep hot-only scope: %+v", session)
		}
	}
}
