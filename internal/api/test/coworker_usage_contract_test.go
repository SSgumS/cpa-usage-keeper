package test

import (
	"net/http"
	"testing"
	"time"

	keeperapi "cpa-usage-keeper/internal/api"
	"cpa-usage-keeper/internal/entities"
)

// ensureCostStatusColumnSimulatesPostMigrationSchema adds the additive column
// on the test database when the migration milestone has not landed yet, so the
// API contract is verified regardless of arrival order.
func ensureCostStatusColumnSimulatesPostMigrationSchema(t *testing.T, h *coworkerHarness) {
	t.Helper()
	for _, table := range []string{"usage_events", "usage_events_archive"} {
		if h.db.Migrator().HasColumn(table, "cost_status") {
			continue
		}
		if err := h.db.Exec("ALTER TABLE " + table + " ADD COLUMN cost_status TEXT").Error; err != nil {
			t.Fatalf("add cost_status to %s: %v", table, err)
		}
	}
}

func seedCostStatusEvent(t *testing.T, h *coworkerHarness, id int64, model string, status *string, costAvailable *bool, costMicro int64) {
	t.Helper()
	event := entities.UsageEvent{
		ID: id, Timestamp: time.Date(2026, 12, 1, 10, 0, 0, 0, time.UTC), APIGroupKey: coworkerOwnerGroupKey("kid1"),
		Model: model, ResponseModel: model, Provider: "anthropic", Endpoint: "/v1/messages", AuthType: "api_key",
		RequestID: "req-cost-" + model, SessionID: "sess", AuthIndex: "idx-1",
		InputTokens: 10, OutputTokens: 5, TotalTokens: 15,
		CostAvailable: costAvailable, CostMicroUSD: &costMicro,
	}
	if err := h.db.Create(&event).Error; err != nil {
		t.Fatalf("seed cost event %d: %v", id, err)
	}
	if status == nil {
		return
	}
	if err := h.db.Table("usage_events").Where("id = ?", id).Update("cost_status", *status).Error; err != nil {
		t.Fatalf("set cost status %d: %v", id, err)
	}
}

func stringPtr(value string) *string { return &value }
func boolPtr(value bool) *bool       { return &value }

func TestCoworkerCostStatusValuesAndCountersForMixedRows(t *testing.T) {
	stub := newCoworkerUpstreamStub()
	h := newCoworkerHarness(t, stub, 15*time.Minute)
	ensureCostStatusColumnSimulatesPostMigrationSchema(t, h)
	h.seedSyncSuccess(t)

	// final, provisional, unknown, pending, plus legacy NULL rows deriving from cost_available.
	seedCostStatusEvent(t, h, 1, "m-final", stringPtr("final"), boolPtr(true), 100)
	seedCostStatusEvent(t, h, 2, "m-provisional", stringPtr("provisional"), boolPtr(true), 300)
	seedCostStatusEvent(t, h, 3, "m-unknown", stringPtr("unknown"), boolPtr(false), 0)
	seedCostStatusEvent(t, h, 4, "m-pending", stringPtr("pending"), boolPtr(false), 0)
	seedCostStatusEvent(t, h, 5, "m-legacy-available", nil, boolPtr(true), 50)
	seedCostStatusEvent(t, h, 6, "m-legacy-unknown", nil, boolPtr(false), 0)

	cookie := coworkerLoginCookieFor(t, h.router, coworkerTestUserKey)

	events := coworkerGet(t, h.router, "/api/v1/coworker/events?page_size=200", cookie)
	if events.Code != http.StatusOK {
		t.Fatalf("events status %d: %s", events.Code, events.Body.String())
	}
	items := decodeBody(t, events)["items"].([]any)
	wantStatus := map[string]string{
		"m-final": "final", "m-provisional": "provisional", "m-unknown": "unknown",
		"m-pending": "pending", "m-legacy-available": "final", "m-legacy-unknown": "unknown",
	}
	amountPresent := map[string]bool{
		"m-final": true, "m-provisional": true, "m-unknown": false,
		"m-pending": false, "m-legacy-available": true, "m-legacy-unknown": false,
	}
	if len(items) != len(wantStatus) {
		t.Fatalf("events items len %d, want %d", len(items), len(wantStatus))
	}
	for _, raw := range items {
		item := raw.(map[string]any)
		model := item["model"].(string)
		if status := item["cost_status"]; status != wantStatus[model] {
			t.Fatalf("%s cost_status = %v, want %s", model, status, wantStatus[model])
		}
		_, hasAmount := item["cost_micro_usd"]
		if hasAmount != amountPresent[model] {
			t.Fatalf("%s cost_micro_usd present=%v, want %v", model, hasAmount, amountPresent[model])
		}
	}

	// Realtime must carry the same status contract.
	realtime := coworkerGet(t, h.router, "/api/v1/coworker/realtime", cookie)
	if realtime.Code != http.StatusOK {
		t.Fatalf("realtime status %d: %s", realtime.Code, realtime.Body.String())
	}
	for _, raw := range decodeBody(t, realtime)["items"].([]any) {
		item := raw.(map[string]any)
		if item["cost_status"] != wantStatus[item["model"].(string)] {
			t.Fatalf("realtime %s cost_status = %v", item["model"], item["cost_status"])
		}
	}

	overview := coworkerGet(t, h.router, "/api/v1/coworker/overview", cookie)
	if overview.Code != http.StatusOK {
		t.Fatalf("overview status %d: %s", overview.Code, overview.Body.String())
	}
	summary := decodeBody(t, overview)["summary"].(map[string]any)
	checks := map[string]float64{
		"requests": 6, "cost_micro_usd": 450,
		"cost_covered": 3, "cost_unknown_count": 3,
		"cost_provisional_count": 1, "cost_pending_count": 1,
	}
	for field, want := range checks {
		if got := summary[field].(float64); got != want {
			t.Fatalf("overview %s = %v, want %v (summary=%v)", field, got, want, summary)
		}
	}

	analysis := coworkerGet(t, h.router, "/api/v1/coworker/analysis", cookie)
	if analysis.Code != http.StatusOK {
		t.Fatalf("analysis status %d: %s", analysis.Code, analysis.Body.String())
	}
	rows := decodeBody(t, analysis)["by_model"].([]any)
	if len(rows) != len(wantStatus) {
		t.Fatalf("analysis rows = %d, want %d (one per model)", len(rows), len(wantStatus))
	}
	analysisTotals := map[string]float64{}
	for _, raw := range rows {
		row := raw.(map[string]any)
		for _, field := range []string{"requests", "cost_micro_usd", "cost_covered", "cost_unknown_count", "cost_provisional_count", "cost_pending_count"} {
			analysisTotals[field] += row[field].(float64)
		}
	}
	analysisChecks := map[string]float64{
		"requests": 6, "cost_micro_usd": 450, "cost_covered": 3,
		"cost_unknown_count": 3, "cost_provisional_count": 1, "cost_pending_count": 1,
	}
	for field, want := range analysisChecks {
		if got := analysisTotals[field]; got != want {
			t.Fatalf("analysis %s total = %v, want %v", field, got, want)
		}
	}
}

func decodeSync(t *testing.T, responseBody map[string]any) map[string]any {
	t.Helper()
	syncPayload, ok := responseBody["sync"].(map[string]any)
	if !ok {
		t.Fatalf("response misses sync payload: %v", responseBody)
	}
	return syncPayload
}

func TestCoworkerFreshnessStates(t *testing.T) {
	stub := newCoworkerUpstreamStub()
	h := newCoworkerHarness(t, stub, 15*time.Minute)
	cookie := coworkerLoginCookieFor(t, h.router, coworkerTestUserKey)

	t.Run("awaiting first sync with no attempt yet", func(t *testing.T) {
		h.providers.SyncStatus = func() keeperapi.CoworkerSyncStatus {
			return keeperapi.CoworkerSyncStatus{StartedAt: time.Now()}
		}
		body := decodeBody(t, coworkerGet(t, h.router, "/api/v1/coworker/overview", cookie))
		syncPayload := decodeSync(t, body)
		if syncPayload["state"] != "awaiting_first_sync" {
			t.Fatalf("state = %v, want awaiting_first_sync", syncPayload["state"])
		}
		if syncPayload["source_available"] != false {
			t.Fatalf("source_available = %v, want false", syncPayload["source_available"])
		}
		if value, exists := syncPayload["last_attempt_at"]; !exists || value != nil {
			t.Fatalf("last_attempt_at must be null before any attempt, got %v", value)
		}
		if syncPayload["stale"] != false {
			t.Fatalf("stale must be false within threshold, got %v", syncPayload["stale"])
		}
	})

	t.Run("awaiting first sync past threshold warns stale", func(t *testing.T) {
		h.providers.SyncStatus = func() keeperapi.CoworkerSyncStatus {
			return keeperapi.CoworkerSyncStatus{StartedAt: time.Now().Add(-20 * time.Minute)}
		}
		body := decodeBody(t, coworkerGet(t, h.router, "/api/v1/coworker/overview", cookie))
		syncPayload := decodeSync(t, body)
		if syncPayload["state"] != "awaiting_first_sync" {
			t.Fatalf("state = %v, want awaiting_first_sync", syncPayload["state"])
		}
		if syncPayload["stale"] != true {
			t.Fatalf("stale warning must turn on after threshold without first sync, got %v", syncPayload["stale"])
		}
	})

	t.Run("fresh after successful sync with attempt timestamp", func(t *testing.T) {
		h.seedSyncSuccess(t)
		attempt := time.Now().Add(-time.Minute)
		h.providers.SyncStatus = func() keeperapi.CoworkerSyncStatus {
			return keeperapi.CoworkerSyncStatus{
				StartedAt: time.Now().Add(-time.Hour), LastAttemptAt: &attempt,
				SourceAvailable: true, FirstSyncCompleted: true,
			}
		}
		body := decodeBody(t, coworkerGet(t, h.router, "/api/v1/coworker/events", cookie))
		syncPayload := decodeSync(t, body)
		if syncPayload["state"] != "fresh" {
			t.Fatalf("state = %v, want fresh", syncPayload["state"])
		}
		if syncPayload["source_available"] != true {
			t.Fatalf("source_available = %v, want true", syncPayload["source_available"])
		}
		if syncPayload["last_attempt_at"] == nil {
			t.Fatal("last_attempt_at must surface the real attempt time")
		}
		if syncPayload["stale"] != false {
			t.Fatalf("fresh sync must not be stale, got %v", syncPayload["stale"])
		}
	})

	t.Run("stale when last success is older than threshold", func(t *testing.T) {
		old := time.Now().Add(-time.Hour)
		if err := h.db.Table("coworker_sync_state").Where("source_table = ?", "usage_events").Update("last_success_at", old).Error; err != nil {
			t.Fatalf("age sync state: %v", err)
		}
		body := decodeBody(t, coworkerGet(t, h.router, "/api/v1/coworker/analysis", cookie))
		syncPayload := decodeSync(t, body)
		if syncPayload["state"] != "stale" {
			t.Fatalf("state = %v, want stale", syncPayload["state"])
		}
		if syncPayload["stale"] != true {
			t.Fatalf("stale = %v, want true", syncPayload["stale"])
		}
	})
}
