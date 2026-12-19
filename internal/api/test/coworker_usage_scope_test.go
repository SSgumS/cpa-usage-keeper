package test

import (
	"net/http"
	"strings"
	"testing"
	"time"

	"cpa-usage-keeper/internal/entities"
)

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
	if !strings.Contains(body, "Source ") {
		t.Fatal("owner oauth source must be pseudonymized, not dropped")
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
	if !strings.Contains(sourceBody, "idx-oauth") || !strings.Contains(sourceBody, "Source ") {
		t.Fatalf("source options must carry auth_index values with pseudonym labels: %s", sourceBody)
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
