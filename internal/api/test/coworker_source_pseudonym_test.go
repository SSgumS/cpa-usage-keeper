package test

import (
	"net/http"
	"strings"
	"testing"
	"time"

	"cpa-usage-keeper/internal/entities"
)

// Events and sessions show one owner pseudonym per auth_index for OAuth and
// API-key rows alike, matching the source option label, and never a raw name.
func TestCoworkerSourcePseudonymsCoverOAuthAndAPIKey(t *testing.T) {
	stub := newCoworkerUpstreamStub()
	h := newCoworkerHarness(t, stub, 15*time.Minute)
	h.seedSyncSuccess(t)
	owner := coworkerOwnerGroupKey("kid1")
	seedOwnerOAuthSourceEvent(t, h, owner)
	costUSD, available, status := 0.000007, true, "final"
	micro := int64(7)
	apiKeyEvent := entities.UsageEvent{
		ID: 91, Timestamp: time.Now().Add(-2 * time.Minute), APIGroupKey: owner, Model: "m-apikey",
		ResponseModel: "m-apikey", Provider: "anthropic", Endpoint: "/v1/messages", AuthType: "api_key",
		Source: "raw-key-name-xyz", AuthIndex: "idx-apikey", RequestID: "req-apikey-91", SessionID: "sess-apikey",
		TotalTokens: 10, CostUSD: &costUSD, CostMicroUSD: &micro, CostAvailable: &available, CostStatus: &status,
	}
	if err := h.db.Create(&apiKeyEvent).Error; err != nil {
		t.Fatalf("seed api-key event: %v", err)
	}
	cookie := coworkerLoginCookieFor(t, h.router, coworkerTestUserKey)

	options := coworkerGet(t, h.router, "/api/v1/coworker/usage/events/filters/sources", cookie)
	labels := map[string]string{}
	sources, _ := decodeBody(t, options)["sources"].([]any)
	for _, raw := range sources {
		option := raw.(map[string]any)
		labels[option["value"].(string)] = option["label"].(string)
	}

	events := coworkerGet(t, h.router, "/api/v1/coworker/usage/events?range=7d", cookie)
	if events.Code != http.StatusOK {
		t.Fatalf("events status %d: %s", events.Code, events.Body.String())
	}
	body := events.Body.String()
	for _, raw := range []string{"raw-key-name-xyz", "account-owner@example.test"} {
		if strings.Contains(body, raw) {
			t.Fatalf("events leaked raw source name %q", raw)
		}
	}
	items, _ := decodeBody(t, events)["events"].([]any)
	for _, raw := range items {
		event := raw.(map[string]any)
		authIndex, _ := event["auth_index"].(string)
		source, _ := event["source"].(string)
		if !strings.HasPrefix(source, "Source ") || source != labels[authIndex] {
			t.Fatalf("event %v source = %q, want option label %q", event["id"], source, labels[authIndex])
		}
	}

	sessions := coworkerGet(t, h.router, "/api/v1/coworker/usage/sessions?range=7d", cookie)
	if sessions.Code != http.StatusOK {
		t.Fatalf("sessions status %d: %s", sessions.Code, sessions.Body.String())
	}
	for _, raw := range []string{"raw-key-name-xyz", "account-owner@example.test"} {
		if strings.Contains(sessions.Body.String(), raw) {
			t.Fatalf("sessions leaked raw source name %q", raw)
		}
	}
	labelSet := map[string]bool{}
	for _, label := range labels {
		labelSet[label] = true
	}
	for _, rawSession := range decodeBody(t, sessions)["sessions"].([]any) {
		for _, rawSource := range rawSession.(map[string]any)["sources"].([]any) {
			source, _ := rawSource.(map[string]any)["source"].(string)
			if !labelSet[source] {
				t.Fatalf("session source %q is not an owner pseudonym from the source options", source)
			}
		}
	}
}

// A failed owner option lookup must answer with a generic internal error, never
// the database error text.
func TestCoworkerSourceFilterHidesDatabaseErrorText(t *testing.T) {
	stub := newCoworkerUpstreamStub()
	h := newCoworkerHarness(t, stub, 15*time.Minute)
	h.seedSyncSuccess(t)
	cookie := coworkerLoginCookieFor(t, h.router, coworkerTestUserKey)
	if err := h.db.Exec(`DROP TABLE usage_events`).Error; err != nil {
		t.Fatalf("drop usage_events: %v", err)
	}

	resp := coworkerGet(t, h.router, "/api/v1/coworker/usage/events?range=7d&source=anything", cookie)
	if resp.Code != http.StatusInternalServerError {
		t.Fatalf("source filter with failing lookup status %d, want 500: %s", resp.Code, resp.Body.String())
	}
	if strings.Contains(resp.Body.String(), "no such table") {
		t.Fatalf("database error text leaked to coworker: %s", resp.Body.String())
	}
}
