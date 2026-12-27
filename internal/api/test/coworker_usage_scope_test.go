package test

import (
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"cpa-usage-keeper/internal/entities"
)

// Realtime rows with no auth_index are keyed by their raw source name, which can
// be an email. The coworker view must merge them into one "Unattributed" row
// (totals preserved, no hash of the name, so a guessed address cannot be
// confirmed), while Admin keeps the source names.
func TestCoworkerRealtimeUnattributedRowsMergeAndKeepAdminTotals(t *testing.T) {
	stub := newCoworkerUpstreamStub()
	h := newCoworkerHarness(t, stub, 15*time.Minute)
	h.seedSyncSuccess(t)
	seedUnattributedRealtimeRows(t, h, coworkerOwnerGroupKey("kid1"))
	cookie := coworkerLoginCookieFor(t, h.router, coworkerTestUserKey)

	coworkerResponse := coworkerGet(t, h.router, "/api/v1/coworker/usage/overview/realtime?range=7d", cookie)
	if coworkerResponse.Code != http.StatusOK {
		t.Fatalf("coworker realtime status %d: %s", coworkerResponse.Code, coworkerResponse.Body.String())
	}
	for _, raw := range []string{"guess-one@example.test", "guess-two@example.test", "attributed-source@example.test"} {
		if strings.Contains(coworkerResponse.Body.String(), raw) {
			t.Fatalf("coworker realtime leaks source %q: %s", raw, coworkerResponse.Body.String())
		}
	}
	coworkerCredentials := realtimeCredentialItems(t, coworkerResponse)
	unattributed := 0
	for _, item := range coworkerCredentials {
		if item["label"] == "Unattributed" {
			unattributed++
			if requests, _ := item["requests"].(float64); requests != 2 {
				t.Fatalf("Unattributed requests = %v, want 2 merged rows", requests)
			}
		}
	}
	if unattributed != 1 {
		t.Fatalf("Unattributed rows = %d, want exactly one merged row: %v", unattributed, coworkerCredentials)
	}

	adminResponse := coworkerGet(t, h.router, "/api/v1/usage/overview/realtime?range=7d", adminLoginCookieFor(t, h.router))
	if adminResponse.Code != http.StatusOK {
		t.Fatalf("admin realtime status %d: %s", adminResponse.Code, adminResponse.Body.String())
	}
	adminCredentials := realtimeCredentialItems(t, adminResponse)
	if !realtimeHasLabel(adminCredentials, "guess-one@example.test") {
		t.Fatalf("admin realtime must keep source labels: %v", adminCredentials)
	}
	for _, field := range []string{"requests", "tokens"} {
		if got, want := sumRealtimeItems(coworkerCredentials, field), sumRealtimeItems(adminCredentials, field); got != want {
			t.Fatalf("coworker credential %s total = %v, admin total = %v", field, got, want)
		}
	}
}

func seedUnattributedRealtimeRows(t *testing.T, h *coworkerHarness, owner string) {
	t.Helper()
	costUSD, costMicro, available := 0.000001, int64(1), true
	rows := []entities.UsageEvent{
		{ID: 301, Source: "guess-one@example.test", AuthIndex: ""},
		{ID: 302, Source: "guess-two@example.test", AuthIndex: ""},
		{ID: 303, Source: "attributed-source@example.test", AuthIndex: "idx-attributed-realtime"},
	}
	for _, row := range rows {
		row.Timestamp = time.Now().Add(-3 * time.Minute)
		row.APIGroupKey, row.Model, row.ResponseModel = owner, "m-unattributed", "m-unattributed"
		row.Provider, row.Endpoint, row.AuthType = "codex", "/v1/responses", "oauth"
		row.RequestID, row.SessionID = fmt.Sprintf("req-unattributed-%d", row.ID), "sess-unattributed"
		row.InputTokens, row.OutputTokens, row.TotalTokens = 4, 6, 10
		row.CostUSD, row.CostMicroUSD, row.CostAvailable = &costUSD, &costMicro, &available
		if err := h.db.Create(&row).Error; err != nil {
			t.Fatalf("seed unattributed realtime row %d: %v", row.ID, err)
		}
	}
}

func realtimeCredentialItems(t *testing.T, response *httptest.ResponseRecorder) []map[string]any {
	t.Helper()
	current, _ := decodeBody(t, response)["current_usage"].(map[string]any)
	raw, _ := current["credentials"].([]any)
	items := make([]map[string]any, 0, len(raw))
	for _, entry := range raw {
		items = append(items, entry.(map[string]any))
	}
	return items
}

func realtimeHasLabel(items []map[string]any, label string) bool {
	for _, item := range items {
		if item["label"] == label {
			return true
		}
	}
	return false
}

func sumRealtimeItems(items []map[string]any, field string) float64 {
	total := 0.0
	for _, item := range items {
		value, _ := item[field].(float64)
		total += value
	}
	return total
}

// Session sources without an auth_index are keyed by raw name in the repository.
// The coworker view must merge them into one "Unattributed" source per session
// (totals preserved), and no source id may hash a raw name or provider, so a
// guessed address cannot be confirmed. Admin keeps each source name.
func TestCoworkerSessionSourcesMergeUnattributedAndHideNameDerivedIDs(t *testing.T) {
	stub := newCoworkerUpstreamStub()
	h := newCoworkerHarness(t, stub, 15*time.Minute)
	h.seedSyncSuccess(t)
	owner := coworkerOwnerGroupKey("kid1")
	seedUnattributedRealtimeRows(t, h, owner)
	cookie := coworkerLoginCookieFor(t, h.router, coworkerTestUserKey)

	coworkerResponse := coworkerGet(t, h.router, "/api/v1/coworker/usage/sessions?range=7d", cookie)
	if coworkerResponse.Code != http.StatusOK {
		t.Fatalf("coworker sessions status %d: %s", coworkerResponse.Code, coworkerResponse.Body.String())
	}
	body := coworkerResponse.Body.String()
	for _, raw := range []string{"guess-one@example.test", "guess-two@example.test", "attributed-source@example.test"} {
		if strings.Contains(body, raw) {
			t.Fatalf("coworker sessions leak source %q: %s", raw, body)
		}
	}
	for _, needle := range nameDerivedHashNeedles(owner, []string{"guess-one@example.test", "guess-two@example.test", "attributed-source@example.test"}, []string{"codex"}) {
		if strings.Contains(body, needle) {
			t.Fatalf("coworker sessions carry a hash of a raw source name (%s): %s", needle, body)
		}
	}

	coworkerSources := sessionSourcesByRoot(t, coworkerResponse, unattributedSessionRoot)
	unattributed := sessionSourcesWithLabel(coworkerSources, "Unattributed")
	if len(unattributed) != 1 {
		t.Fatalf("Unattributed sources = %d, want exactly one merged source: %v", len(unattributed), coworkerSources)
	}
	if tokens := unattributed[0]["total_tokens"]; tokens != float64(20) {
		t.Fatalf("Unattributed total_tokens = %v, want 20 from two merged rows", tokens)
	}
	if len(coworkerSources) != 2 {
		t.Fatalf("session sources = %d, want the merged Unattributed row plus the attributed row: %v", len(coworkerSources), coworkerSources)
	}
	seenIDs := map[string]bool{}
	for _, source := range coworkerSources {
		id, _ := source["id"].(string)
		if seenIDs[id] {
			t.Fatalf("duplicate source id %q in one session: %v", id, coworkerSources)
		}
		seenIDs[id] = true
	}

	adminResponse := coworkerGet(t, h.router, "/api/v1/usage/sessions?range=7d", adminLoginCookieFor(t, h.router))
	if adminResponse.Code != http.StatusOK {
		t.Fatalf("admin sessions status %d: %s", adminResponse.Code, adminResponse.Body.String())
	}
	adminSources := sessionSourcesByRoot(t, adminResponse, unattributedSessionRoot)
	if len(sessionSourcesWithLabel(adminSources, "guess-one@example.test")) != 1 {
		t.Fatalf("admin sessions must keep source labels: %v", adminSources)
	}
	for _, field := range []string{"total_tokens", "record_count"} {
		if got, want := sumSessionSources(coworkerSources, field), sumSessionSources(adminSources, field); got != want {
			t.Fatalf("coworker session %s total = %v, admin total = %v", field, got, want)
		}
	}
}

const unattributedSessionRoot = "sess-unattributed"

func sessionSourcesByRoot(t *testing.T, response *httptest.ResponseRecorder, root string) []map[string]any {
	t.Helper()
	for _, raw := range decodeBody(t, response)["sessions"].([]any) {
		session := raw.(map[string]any)
		if session["root_session_id"] != root {
			continue
		}
		items := session["sources"].([]any)
		sources := make([]map[string]any, 0, len(items))
		for _, entry := range items {
			sources = append(sources, entry.(map[string]any))
		}
		return sources
	}
	t.Fatalf("session %q not found in response: %s", root, response.Body.String())
	return nil
}

func sessionSourcesWithLabel(sources []map[string]any, label string) []map[string]any {
	var matched []map[string]any
	for _, source := range sources {
		if source["source"] == label {
			matched = append(matched, source)
		}
	}
	return matched
}

func sumSessionSources(sources []map[string]any, field string) float64 {
	total := 0.0
	for _, source := range sources {
		value, _ := source[field].(float64)
		total += value
	}
	return total
}

func seedOwnerOAuthSourceEvent(t *testing.T, h *coworkerHarness, owner string) {
	t.Helper()
	cost := int64(7)
	costUSD := 0.000007
	available := true
	event := entities.UsageEvent{
		ID: 90, Timestamp: time.Now().Add(-time.Minute), APIGroupKey: owner,
		Model: "m-oauth", ResponseModel: "m-oauth", Provider: "codex", Endpoint: "/v1/responses",
		AuthType: "oauth", Source: "account-owner@example.test", AuthIndex: "idx-oauth",
		RequestID: "req-oauth-90", SessionID: "sess-oauth", TotalTokens: 10,
		CostUSD: &costUSD, CostMicroUSD: &cost, CostAvailable: &available,
	}
	if err := h.db.Create(&event).Error; err != nil {
		t.Fatalf("seed oauth event: %v", err)
	}
}

func TestCoworkerScopedUsageReadsIgnoreForgedFiltersAndOtherOwners(t *testing.T) {
	stub := newCoworkerUpstreamStub()
	h := newCoworkerHarness(t, stub, 15*time.Minute)
	h.seedSyncSuccess(t)
	seedOwnershipEvents(t, h)
	// Move one owner row into the previous complete local hour so rollups must ingest it; the others stay realtime.
	now := time.Now().In(time.Local)
	currentHourStart := time.Date(now.Year(), now.Month(), now.Day(), now.Hour(), 0, 0, 0, time.Local)
	previousHour := currentHourStart.Add(-30 * time.Minute)
	if err := h.db.Model(&entities.UsageEvent{}).Where("id = ?", 1).Update("timestamp", previousHour).Error; err != nil {
		t.Fatalf("move owner event into previous complete hour: %v", err)
	}
	runUsageAggregation(t, h)
	cookie := coworkerLoginCookieFor(t, h.router, coworkerTestUserKey)

	for _, target := range []string{
		"/api/v1/coworker/usage/overview?range=7d&api_key_id=2",
		"/api/v1/coworker/usage/overview/realtime?range=7d&api_key_id=2",
		"/api/v1/coworker/usage/analysis?range=7d&api_key_id=2",
		"/api/v1/coworker/usage/activity?range=7d&api_key_id=2",
		"/api/v1/coworker/usage/events?range=7d&api_key_id=2",
		"/api/v1/coworker/usage/sessions?range=7d&api_key_id=2",
	} {
		response := coworkerGet(t, h.router, target, cookie)
		if response.Code != http.StatusOK {
			t.Fatalf("%s status %d: %s", target, response.Code, response.Body.String())
		}
		body := response.Body.String()
		if strings.Contains(body, "other-user-model-marker") || strings.Contains(body, "unrelated-marker-model") {
			t.Fatalf("%s leaked another owner's rows: %s", target, body)
		}
	}

	overview := coworkerGet(t, h.router, "/api/v1/coworker/usage/overview?range=7d&api_key_id=2", cookie)
	usage := decodeBody(t, overview)["usage"].(map[string]any)
	if total := usage["total_requests"].(float64); total != 3 {
		t.Fatalf("overview total_requests = %v, want 3 owner-only requests", total)
	}
}

func TestCoworkerScopedEventsPseudonymizeSourcesAndHideOtherOwners(t *testing.T) {
	stub := newCoworkerUpstreamStub()
	h := newCoworkerHarness(t, stub, 15*time.Minute)
	h.seedSyncSuccess(t)
	seedOwnershipEvents(t, h)
	owner := coworkerOwnerGroupKey("kid1")
	seedOwnerOAuthSourceEvent(t, h, owner)
	cookie := coworkerLoginCookieFor(t, h.router, coworkerTestUserKey)

	response := coworkerGet(t, h.router, "/api/v1/coworker/usage/events?range=7d", cookie)
	if response.Code != http.StatusOK {
		t.Fatalf("events status %d: %s", response.Code, response.Body.String())
	}
	body := response.Body.String()
	if strings.Contains(body, "account-owner@example.test") {
		t.Fatal("oauth account name leaked through events")
	}
	if !strings.Contains(body, `"source":"New account"`) {
		t.Fatal("owner oauth source must be renamed, not dropped")
	}
	if strings.Contains(body, "other-user-model-marker") {
		t.Fatal("events leaked another owner's rows")
	}
	if total := decodeBody(t, response)["total_count"].(float64); total != 4 {
		t.Fatalf("events total_count = %v, want 4 owner-only events", total)
	}
}

func TestCoworkerScopedOptionsStatusAndCoverageAreOwnerOnly(t *testing.T) {
	stub := newCoworkerUpstreamStub()
	h := newCoworkerHarness(t, stub, 15*time.Minute)
	h.seedSyncSuccess(t)
	seedOwnershipEvents(t, h)
	owner := coworkerOwnerGroupKey("kid1")
	seedOwnerOAuthSourceEvent(t, h, owner)
	cookie := coworkerLoginCookieFor(t, h.router, coworkerTestUserKey)

	models := coworkerGet(t, h.router, "/api/v1/coworker/usage/events/filters/models", cookie)
	if models.Code != http.StatusOK {
		t.Fatalf("model options status %d: %s", models.Code, models.Body.String())
	}
	modelBody := models.Body.String()
	if !strings.Contains(modelBody, "m-a") || !strings.Contains(modelBody, "m-b") {
		t.Fatalf("owner model options missing owner models: %s", modelBody)
	}
	if strings.Contains(modelBody, "other-user-model-marker") || strings.Contains(modelBody, "unrelated-marker-model") {
		t.Fatalf("model options leaked other owner models: %s", modelBody)
	}

	sources := coworkerGet(t, h.router, "/api/v1/coworker/usage/events/filters/sources?range=7d", cookie)
	if sources.Code != http.StatusOK {
		t.Fatalf("source options status %d: %s", sources.Code, sources.Body.String())
	}
	sourceBody := sources.Body.String()
	if strings.Contains(sourceBody, "account-owner@example.test") {
		t.Fatalf("source options leaked an account name: %s", sourceBody)
	}
	if strings.Contains(sourceBody, "idx-oauth") {
		t.Fatalf("source options carry a raw auth index: %s", sourceBody)
	}
	if !strings.Contains(sourceBody, "\"value\":\"src-") || !strings.Contains(sourceBody, `"label":"New account"`) {
		t.Fatalf("source options must carry keyed filter tokens with account names: %s", sourceBody)
	}

	coverage := coworkerGet(t, h.router, "/api/v1/coworker/usage/cost-coverage?range=7d", cookie)
	if coverage.Code != http.StatusOK {
		t.Fatalf("cost coverage status %d: %s", coverage.Code, coverage.Body.String())
	}
	if requests := decodeBody(t, coverage)["requests"].(float64); requests != 4 {
		t.Fatalf("cost coverage requests = %v, want 4 owner events", requests)
	}

	status := coworkerGet(t, h.router, "/api/v1/coworker/usage/status?range=7d", cookie)
	if status.Code != http.StatusOK {
		t.Fatalf("status %d: %s", status.Code, status.Body.String())
	}
	statusBody := decodeBody(t, status)
	if _, ok := statusBody["timezone"]; !ok {
		t.Fatal("status must include timezone")
	}
	if _, ok := statusBody["sync"]; !ok {
		t.Fatal("status must include sync")
	}
	if _, ok := statusBody["key_label"]; ok {
		t.Fatal("status must omit key_label when no local key row matches the owner")
	}
}

func TestCoworkerScopedUsageZeroHistoryReturnsEmptyDashboard(t *testing.T) {
	stub := newCoworkerUpstreamStub()
	h := newCoworkerHarness(t, stub, 15*time.Minute)
	h.seedSyncSuccess(t)
	h.seedEvent(t, 4, coworkerOwnerGroupKey("kid2"), "other-user-model-marker", 999, 999)
	cookie := coworkerLoginCookieFor(t, h.router, coworkerTestUserKey)

	overview := coworkerGet(t, h.router, "/api/v1/coworker/usage/overview?range=7d", cookie)
	if overview.Code != http.StatusOK {
		t.Fatalf("zero-history overview status %d: %s", overview.Code, overview.Body.String())
	}
	if total := decodeBody(t, overview)["usage"].(map[string]any)["total_requests"].(float64); total != 0 {
		t.Fatalf("zero-history total_requests = %v, want 0", total)
	}
	for _, target := range []string{"/api/v1/coworker/usage/sessions?range=7d", "/api/v1/coworker/usage/events/filters/sources?range=7d"} {
		response := coworkerGet(t, h.router, target, cookie)
		if response.Code != http.StatusOK {
			t.Fatalf("%s zero-history status %d: %s", target, response.Code, response.Body.String())
		}
		if strings.Contains(response.Body.String(), "other-user-model-marker") {
			t.Fatalf("%s leaked another owner's rows", target)
		}
	}
}
