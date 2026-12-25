package test

import (
	"fmt"
	"math"
	"reflect"
	"sort"
	"strings"
	"testing"
	"time"

	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/repository"
	"cpa-usage-keeper/internal/repository/dto"
	"cpa-usage-keeper/internal/timeutil"
	"gorm.io/gorm"
)

func sessionAt(value string) time.Time {
	at, err := time.Parse(time.RFC3339Nano, value)
	if err != nil {
		panic(err)
	}
	return timeutil.NormalizeStorageTime(at)
}
func sessionEvent(api, id, parent, at string) entities.UsageEvent {
	e := entities.UsageEvent{APIGroupKey: api, SessionID: id, Timestamp: sessionAt(at), CostUSD: new(float64), CostAvailable: new(true), AuthType: "auth_files", AuthIndex: "credential-1", Model: "gpt-5", TotalTokens: 10}
	if parent != "" {
		e.ParentSessionID = &parent
	}
	return e
}
func insertSessionEvents(t testing.TB, db *gorm.DB, events ...entities.UsageEvent) int64 {
	t.Helper()
	if err := db.Create(&events).Error; err != nil {
		t.Fatal(err)
	}
	return events[len(events)-1].ID
}
func sessionFilter(upper int64) dto.UsageSessionQuery {
	return dto.UsageSessionQuery{StartTime: sessionAt("2026-11-10T00:00:00Z"), EndTime: sessionAt("2026-11-11T00:00:00Z"), EndExclusive: true, UpperEventID: upper}
}

func TestUsageSessionMembership(t *testing.T) {
	db := openTestDatabase(t)
	upper := insertSessionEvents(t, db,
		sessionEvent("a", "root", "", "2026-11-10T00:00:00Z"),
		sessionEvent("a", "root", "", "2026-11-09T00:00:00Z"),
		sessionEvent("a", "child", "root", "2026-11-01T00:00:00Z"),
		sessionEvent("a", "child", "root", "2026-11-12T00:00:00Z"),
		sessionEvent("a", "fork", "child", "2026-11-12T01:00:00Z"),
		sessionEvent("a", "sibling", "root", "2026-11-12T00:00:00Z"),
		sessionEvent("a", "old-root", "", "2026-11-09T00:00:00Z"),
		sessionEvent("a", "active-child", "old-root", "2026-11-10T00:00:00Z"),
		sessionEvent("a", "orphan", "missing", "2026-11-10T00:00:00Z"),
		sessionEvent("a", "not-root", "", "2026-11-10T00:00:00Z"),
		sessionEvent("a", "not-root", "missing", "2026-11-09T00:00:00Z"),
		sessionEvent("a", "", "", "2026-11-10T00:00:00Z"),
		sessionEvent("b", "root", "", "2026-11-10T00:00:00.5Z"),
		sessionEvent("b", "child", "root", "2026-11-10T00:00:00Z"),
		sessionEvent("a", "end-exclusive", "", "2026-11-11T00:00:00Z"),
	)
	insertSessionEvents(t, db, sessionEvent("a", "late-child", "root", "2026-11-10T00:00:00Z"), sessionEvent("a", "root", "new-parent", "2026-11-10T00:00:00Z"))
	for _, api := range []string{"", "a", "b"} {
		filter := sessionFilter(upper)
		filter.APIGroupKey = api
		groups, err := repository.ResolveUsageSessionMembership(db, filter)
		if err != nil {
			t.Fatal(err)
		}
		got := map[string][]string{}
		for _, group := range groups {
			sort.Strings(group.SessionIDs)
			got[group.APIGroupKey+":"+group.RootSessionID] = group.SessionIDs
		}
		want := map[string][]string{}
		if api != "b" {
			want["a:root"] = []string{"child", "fork", "root", "sibling"}
		}
		if api != "a" {
			want["b:root"] = []string{"child", "root"}
		}
		if !reflect.DeepEqual(got, want) {
			t.Fatalf("key=%s got %v want %v", api, got, want)
		}
	}
}

func sessionMembersByRoot(groups []dto.UsageSessionMembers) map[string][]string {
	got := make(map[string][]string, len(groups))
	for _, group := range groups {
		members := append([]string(nil), group.SessionIDs...)
		sort.Strings(members)
		got[group.APIGroupKey+":"+group.RootSessionID] = members
	}
	return got
}

func resolveSessionMembersByRoot(t *testing.T, db *gorm.DB, filter dto.UsageSessionQuery) map[string][]string {
	t.Helper()
	groups, err := repository.ResolveUsageSessionMembership(db, filter)
	if err != nil {
		t.Fatal(err)
	}
	return sessionMembersByRoot(groups)
}

func sessionPagesAfter(t testing.TB, db *gorm.DB, filter dto.UsageSessionQuery, first *dto.UsageSessionsPageRecord) []dto.UsageSessionRecord {
	t.Helper()
	var rest []dto.UsageSessionRecord
	for page := first; page.HasMore; {
		if len(page.Sessions) == 0 {
			t.Fatal("page reports more rows without sessions")
		}
		last := page.Sessions[len(page.Sessions)-1]
		filter.UpperEventID = page.UpperEventID
		filter.AfterTimestamp = &last.LatestActivity
		filter.AfterEventID = last.LatestEventID
		next, err := repository.ListUsageSessionsWithFilter(db, filter)
		if err != nil {
			t.Fatal(err)
		}
		rest = append(rest, next.Sessions...)
		page = next
	}
	return rest
}

func listAllSessions(t testing.TB, db *gorm.DB, filter dto.UsageSessionQuery) []dto.UsageSessionRecord {
	t.Helper()
	first, err := repository.ListUsageSessionsWithFilter(db, filter)
	if err != nil {
		t.Fatal(err)
	}
	return append(first.Sessions, sessionPagesAfter(t, db, filter, first)...)
}

func sessionSummaries(sessions []dto.UsageSessionRecord) []string {
	out := make([]string, 0, len(sessions))
	for _, s := range sessions {
		out = append(out, fmt.Sprintf("%s:%d:%d:%.2f:%d", s.RootSessionID, s.SubagentCount, s.Metrics.TotalCount, s.Metrics.KnownCostUSD, s.Metrics.TotalTokens))
	}
	return out
}

func countSessionConflictQueries(queries []string) int {
	count := 0
	for _, query := range queries {
		if strings.Contains(query, "session_id, parent_session_id, timestamp, id") {
			count++
		}
	}
	return count
}

func insertConflictingRootRing(t testing.TB, db *gorm.DB, roots int) []entities.UsageEvent {
	t.Helper()
	var events []entities.UsageEvent
	for i := range roots {
		root := fmt.Sprint("root-", i)
		next := fmt.Sprint("root-", (i+1)%roots)
		child := fmt.Sprint("child-", i)
		events = append(events,
			sessionEvent("a", root, "", "2026-11-10T00:00:00Z"),
			sessionEvent("a", child, root, "2026-11-10T08:00:00Z"),
			sessionEvent("a", child, root, "2026-11-10T08:30:00Z"),
			sessionEvent("a", child, next, "2026-11-10T09:00:00Z"))
	}
	for i := range events {
		events[i].CostUSD = new(0.5)
	}
	insertSessionEvents(t, db, events...)
	return events
}

func TestUsageSessionConflictingParentsUseEarliest(t *testing.T) {
	for _, other := range []string{"root", "other-root", "missing", "child"} {
		t.Run(other, func(t *testing.T) {
			db := openTestDatabase(t)
			upper := insertSessionEvents(t, db,
				sessionEvent("a", "root", "", "2026-11-10T00:00:00Z"),
				sessionEvent("a", "other-root", "", "2026-11-10T00:00:00Z"),
				sessionEvent("a", "child", "root", "2026-11-10T00:00:00Z"),
				sessionEvent("a", "child", other, "2026-11-10T01:00:00Z"))
			got := resolveSessionMembersByRoot(t, db, sessionFilter(upper))
			want := map[string][]string{"a:root": {"child", "root"}, "a:other-root": {"other-root"}}
			if !reflect.DeepEqual(got, want) {
				t.Fatalf("parent %s got %v want %v", other, got, want)
			}
		})
	}
}

func TestUsageSessionConflictingParentsSameTreeCountsOnce(t *testing.T) {
	db := openTestDatabase(t)
	upper := insertSessionEvents(t, db,
		sessionEvent("a", "root", "", "2026-11-10T00:00:00Z"),
		sessionEvent("a", "sibling", "root", "2026-11-10T00:00:00Z"),
		sessionEvent("a", "child", "root", "2026-11-10T01:00:00Z"),
		sessionEvent("a", "child", "sibling", "2026-11-10T02:00:00Z"))
	got := resolveSessionMembersByRoot(t, db, sessionFilter(upper))
	if want := map[string][]string{"a:root": {"child", "root", "sibling"}}; !reflect.DeepEqual(got, want) {
		t.Fatalf("got %v want %v", got, want)
	}
	sessions := listAllSessions(t, db, sessionFilter(upper))
	if len(sessions) != 1 || sessions[0].SubagentCount != 2 || sessions[0].Metrics.TotalCount != 4 {
		t.Fatalf("sessions=%+v", sessions)
	}
}

func TestUsageSessionConflictingParentsDifferentTreesUseEarlierParent(t *testing.T) {
	assertWinner := func(t *testing.T, db *gorm.DB, upper int64, winner string) {
		t.Helper()
		got := resolveSessionMembersByRoot(t, db, sessionFilter(upper))
		want := map[string][]string{"a:root-a": {"root-a"}, "a:root-b": {"root-b"}}
		winnerKey := "a:" + winner
		want[winnerKey] = append(want[winnerKey], "child")
		sort.Strings(want[winnerKey])
		if !reflect.DeepEqual(got, want) {
			t.Fatalf("got %v want %v", got, want)
		}
	}
	t.Run("forward", func(t *testing.T) {
		db := openTestDatabase(t)
		upper := insertSessionEvents(t, db,
			sessionEvent("a", "root-a", "", "2026-11-10T00:00:00Z"),
			sessionEvent("a", "root-b", "", "2026-11-10T00:00:00Z"),
			sessionEvent("a", "child", "root-a", "2026-11-10T08:00:00Z"),
			sessionEvent("a", "child", "root-b", "2026-11-10T09:00:00Z"))
		assertWinner(t, db, upper, "root-a")
	})
	t.Run("reverse insertion order", func(t *testing.T) {
		db := openTestDatabase(t)
		upper := insertSessionEvents(t, db,
			sessionEvent("a", "root-a", "", "2026-11-10T00:00:00Z"),
			sessionEvent("a", "root-b", "", "2026-11-10T00:00:00Z"),
			sessionEvent("a", "child", "root-b", "2026-11-10T09:00:00Z"),
			sessionEvent("a", "child", "root-a", "2026-11-10T08:00:00Z"))
		assertWinner(t, db, upper, "root-a")
	})
	t.Run("different offsets", func(t *testing.T) {
		db := openTestDatabase(t)
		upper := insertSessionEvents(t, db,
			sessionEvent("a", "root-a", "", "2026-11-10T00:00:00Z"),
			sessionEvent("a", "root-b", "", "2026-11-10T00:00:00Z"),
			sessionEvent("a", "child", "root-a", "2026-11-10T08:00:00Z"),
			sessionEvent("a", "child", "root-b", "2026-11-10T09:00:00Z"))
		// 10:00+02:00 is 08:00Z, earlier than 09:00Z; text order would pick root-b.
		if err := db.Exec("UPDATE usage_events SET timestamp = ? WHERE session_id = ? AND parent_session_id = ?", "2026-11-10T10:00:00+02:00", "child", "root-a").Error; err != nil {
			t.Fatal(err)
		}
		assertWinner(t, db, upper, "root-a")
	})
}

func TestUsageSessionConflictingParentsRangeIndependent(t *testing.T) {
	db := openTestDatabase(t)
	upper := insertSessionEvents(t, db,
		sessionEvent("a", "root-a", "", "2026-11-01T00:00:00Z"),
		sessionEvent("a", "root-b", "", "2026-11-10T00:00:00Z"),
		sessionEvent("a", "child", "root-a", "2026-11-01T08:00:00Z"),
		sessionEvent("a", "child", "root-b", "2026-11-10T09:00:00Z"))
	got := resolveSessionMembersByRoot(t, db, sessionFilter(upper))
	if want := map[string][]string{"a:root-b": {"root-b"}}; !reflect.DeepEqual(got, want) {
		t.Fatalf("got %v want %v", got, want)
	}
}

func TestUsageSessionConflictingParentsEarliestParentWithoutEvents(t *testing.T) {
	db := openTestDatabase(t)
	upper := insertSessionEvents(t, db,
		sessionEvent("a", "root", "", "2026-11-10T00:00:00Z"),
		sessionEvent("a", "child", "missing", "2026-11-10T08:00:00Z"),
		sessionEvent("a", "child", "root", "2026-11-10T09:00:00Z"))
	got := resolveSessionMembersByRoot(t, db, sessionFilter(upper))
	if want := map[string][]string{"a:root": {"child", "root"}}; !reflect.DeepEqual(got, want) {
		t.Fatalf("got %v want %v", got, want)
	}
}

func TestUsageSessionConflictingParentsBatchBoundaryAndGrandchild(t *testing.T) {
	db := openTestDatabase(t)
	insertSessionEvents(t, db,
		sessionEvent("a", "root-a", "", "2026-11-10T00:00:00Z"),
		sessionEvent("a", "root-b", "", "2026-11-10T00:00:00Z"),
		sessionEvent("a", "extra", "root-b", "2026-11-10T07:00:00Z"),
		sessionEvent("a", "extra", "root-a", "2026-11-10T09:00:00Z"))
	wantA := []string{"root-a", "grandchild"}
	var upper int64
	for i := range 450 {
		child := fmt.Sprint("child-", i)
		upper = insertSessionEvents(t, db,
			sessionEvent("a", child, "root-a", "2026-11-10T08:00:00Z"),
			sessionEvent("a", child, "root-b", "2026-11-10T09:00:00Z"))
		wantA = append(wantA, child)
	}
	upper = insertSessionEvents(t, db, sessionEvent("a", "grandchild", "child-0", "2026-11-10T10:00:00Z"))
	got := resolveSessionMembersByRoot(t, db, sessionFilter(upper))
	sort.Strings(wantA)
	want := map[string][]string{"a:root-a": wantA, "a:root-b": {"extra", "root-b"}}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("got %d root-a members, want %d; root-b=%v", len(got["a:root-a"]), len(wantA), got["a:root-b"])
	}
}

func TestUsageSessionConflictingParentsLoopCreatedByChoice(t *testing.T) {
	db := openTestDatabase(t)
	upper := insertSessionEvents(t, db,
		sessionEvent("a", "root-a", "", "2026-11-10T00:00:00Z"),
		sessionEvent("a", "x", "root-a", "2026-11-10T10:00:00Z"),
		sessionEvent("a", "x", "y", "2026-11-10T09:00:00Z"),
		sessionEvent("a", "y", "x", "2026-11-10T08:00:00Z"))
	got := resolveSessionMembersByRoot(t, db, sessionFilter(upper))
	if want := map[string][]string{"a:root-a": {"root-a"}}; !reflect.DeepEqual(got, want) {
		t.Fatalf("got %v want %v", got, want)
	}
	sessions := listAllSessions(t, db, sessionFilter(upper))
	if len(sessions) != 1 || sessions[0].Metrics.TotalCount != 1 {
		t.Fatalf("sessions=%+v", sessions)
	}
}

func TestUsageSessionConflictingParentsPagesAndTotals(t *testing.T) {
	db := openTestDatabase(t)
	events := insertConflictingRootRing(t, db, 12)
	first, err := repository.ListUsageSessionsWithFilter(db, sessionFilter(0))
	if err != nil {
		t.Fatal(err)
	}
	if first.TotalCount != 12 || len(first.Sessions) != 10 || !first.HasMore {
		t.Fatalf("first page total=%d rows=%d hasMore=%v", first.TotalCount, len(first.Sessions), first.HasMore)
	}
	sessions := append(first.Sessions, sessionPagesAfter(t, db, sessionFilter(0), first)...)
	seen := map[string]bool{}
	var count, tokens int64
	var cost float64
	for _, s := range sessions {
		if seen[s.RootSessionID] {
			t.Fatalf("root %s listed twice", s.RootSessionID)
		}
		seen[s.RootSessionID] = true
		count += s.Metrics.TotalCount
		tokens += s.Metrics.TotalTokens
		cost += s.Metrics.KnownCostUSD
	}
	var wantCount, wantTokens int64
	var wantCost float64
	for _, e := range events {
		wantCount++
		wantTokens += int64(e.TotalTokens)
		wantCost += *e.CostUSD
	}
	if len(seen) != 12 || count != wantCount || tokens != wantTokens || math.Abs(cost-wantCost) > 1e-9 {
		t.Fatalf("roots=%d count=%d/%d tokens=%d/%d cost=%f/%f", len(seen), count, wantCount, tokens, wantTokens, cost, wantCost)
	}
}

func TestUsageSessionConflictingParentsLaterEventsDoNotChangePages(t *testing.T) {
	db := openTestDatabase(t)
	insertConflictingRootRing(t, db, 12)
	before := listAllSessions(t, db, sessionFilter(0))
	first, err := repository.ListUsageSessionsWithFilter(db, sessionFilter(0))
	if err != nil {
		t.Fatal(err)
	}
	insertSessionEvents(t, db,
		sessionEvent("a", "child-0", "third", "2026-11-10T12:00:00Z"),
		sessionEvent("a", "third", "", "2026-11-10T12:00:00Z"))
	after := append(first.Sessions, sessionPagesAfter(t, db, sessionFilter(0), first)...)
	if !reflect.DeepEqual(sessionSummaries(before), sessionSummaries(after)) {
		t.Fatalf("pages changed after newer events:\nbefore=%v\nafter=%v", sessionSummaries(before), sessionSummaries(after))
	}
}

func TestUsageSessionConflictingParentsOwnerUsesArchivedEarliest(t *testing.T) {
	db := openTestDatabase(t)
	insertSessionEvents(t, db,
		sessionEvent("a", "root-a", "", "2026-11-10T00:00:00Z"),
		sessionEvent("a", "root-b", "", "2026-11-10T00:00:00Z"),
		sessionEvent("a", "child", "root-b", "2026-11-10T09:00:00Z"),
		sessionEvent("b", "other-root", "", "2026-11-10T00:00:00Z"),
		sessionEvent("b", "child", "other-root", "2026-11-10T06:00:00Z"))
	// 归档行的 ID 高于热表，最早父关系只能通过时间顺序选出。
	if err := db.Exec(`INSERT INTO usage_events_archive (id,event_key,api_group_key,session_id,parent_session_id,timestamp,model,auth_type,auth_index,total_tokens,cost_usd,cost_available) VALUES (500,'archived-child-a','a','child','root-a','2026-11-10T07:00:00Z','gpt-5','auth_files','credential-1',10,0,1)`).Error; err != nil {
		t.Fatal(err)
	}
	filter := sessionFilter(0)
	filter.APIGroupKey = "a"
	filter.IncludeArchive = true
	filter.OwnerLocked = true
	got := map[string][2]int64{}
	for _, s := range listAllSessions(t, db, filter) {
		got[s.RootSessionID] = [2]int64{s.SubagentCount, s.Metrics.TotalCount}
	}
	want := map[string][2]int64{"root-a": {1, 3}, "root-b": {0, 1}}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("got %v want %v", got, want)
	}
}

func TestUsageSessionWithoutConflictSkipsConflictQueries(t *testing.T) {
	db := openTestDatabase(t)
	queries := captureOverviewDataQueries(t, db, "session_conflict")
	upper := insertSessionEvents(t, db,
		sessionEvent("a", "root", "", "2026-11-10T00:00:00Z"),
		sessionEvent("a", "child", "root", "2026-11-10T08:00:00Z"),
		sessionEvent("a", "child", "root", "2026-11-10T09:00:00Z"))
	resolveSessionMembersByRoot(t, db, sessionFilter(upper))
	if n := countSessionConflictQueries(*queries); n != 0 {
		t.Fatalf("conflict queries without conflict: %d", n)
	}
	*queries = nil
	upper = insertSessionEvents(t, db,
		sessionEvent("a", "other", "", "2026-11-10T00:00:00Z"),
		sessionEvent("a", "child", "other", "2026-11-10T10:00:00Z"))
	resolveSessionMembersByRoot(t, db, sessionFilter(upper))
	if n := countSessionConflictQueries(*queries); n == 0 {
		t.Fatal("capture did not see the conflict query; the no-conflict count is not trustworthy")
	}
}

func TestUsageSessionDeepChainHasNoDepthLimit(t *testing.T) {
	db := openTestDatabase(t)
	events := []entities.UsageEvent{sessionEvent("a", "s0", "", "2026-11-10T00:00:00Z")}
	for i := 1; i <= 150; i++ {
		events = append(events, sessionEvent("a", fmt.Sprint("s", i), fmt.Sprint("s", i-1), "2026-11-01T00:00:00Z"))
	}
	upper := insertSessionEvents(t, db, events...)
	groups, err := repository.ResolveUsageSessionMembership(db, sessionFilter(upper))
	if err != nil {
		t.Fatal(err)
	}
	if len(groups) != 1 || len(groups[0].SessionIDs) != 151 {
		t.Fatalf("members=%v", groups)
	}
}

func TestUsageSessionRootFractionalTimeBoundaries(t *testing.T) {
	db := openTestDatabase(t)
	upper := insertSessionEvents(t, db, sessionEvent("a", "whole", "", "2026-11-10T00:00:00Z"), sessionEvent("a", "fraction", "", "2026-11-10T00:00:00.5Z"))
	f := sessionFilter(upper)
	f.StartTime = sessionAt("2026-11-10T00:00:00.25Z")
	f.EndTime = sessionAt("2026-11-10T00:00:00.75Z")
	groups, err := repository.ResolveUsageSessionMembership(db, f)
	if err != nil {
		t.Fatal(err)
	}
	if len(groups) != 1 || groups[0].RootSessionID != "fraction" {
		t.Fatalf("groups=%v", groups)
	}
}
