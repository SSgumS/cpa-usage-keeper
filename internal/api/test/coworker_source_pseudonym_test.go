package test

import (
	"context"
	"net/http"
	"strings"
	"testing"
	"time"
	"unsafe"

	"cpa-usage-keeper/internal/cpa"
	"cpa-usage-keeper/internal/entities"
)

// Events, sessions and filter options show one account name per auth_index for
// OAuth and API-key rows alike, the same for every coworker, never a raw name.
func TestCoworkerAccountNamesCoverOAuthAndAPIKey(t *testing.T) {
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
	otherEvent := apiKeyEvent
	otherEvent.ID, otherEvent.APIGroupKey, otherEvent.RequestID, otherEvent.SessionID = 92, coworkerOwnerGroupKey("kid2"), "req-other-92", "sess-other"
	if err := h.db.Create(&otherEvent).Error; err != nil {
		t.Fatalf("seed other owner event: %v", err)
	}
	for _, identity := range []entities.UsageIdentity{
		{ID: 1, AuthType: entities.UsageIdentityAuthTypeCredential, Identity: "idx-oauth", Name: "account-owner@example.test", Type: "codex"},
		{ID: 2, AuthType: entities.UsageIdentityAuthTypeAIProvider, Identity: "idx-apikey", Name: "raw-key-name-xyz", Type: "claude"},
	} {
		if err := h.db.Create(&identity).Error; err != nil {
			t.Fatalf("seed identity: %v", err)
		}
	}
	h.nameAccounts(t)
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
		if source != labels[authIndex] {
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
				t.Fatalf("session source %q is not a name from the source options", source)
			}
		}
	}
	if !labelSet["Codex 1"] || !labelSet["Claude 1"] || len(labelSet) != 2 {
		t.Fatalf("option labels = %v", labels)
	}
	// The card title and the realtime panel use the same name.
	inventory := fixedInventorySource{Auths: []cpa.InventoryAuth{{ID: "oauth.json", AuthIndex: "idx-oauth", Name: "oauth.json", Provider: "codex"}}}
	if err := refreshCoworkerInventoryCache(context.Background(), inventory, nil, unsafe.Pointer(h.providers.AccountsCache)); err != nil {
		t.Fatalf("refresh inventory: %v", err)
	}
	if cards := coworkerGet(t, h.router, "/api/v1/coworker/connected-accounts", cookie).Body.String(); !strings.Contains(cards, `"pseudonym":"Codex 1"`) {
		t.Fatalf("card title differs from the request list: %s", cards)
	}
	realtime := coworkerGet(t, h.router, "/api/v1/coworker/usage/overview/realtime?range=7d", cookie)
	if items := realtimeCredentialItems(t, realtime); !realtimeHasLabel(items, "Codex 1") {
		t.Fatalf("realtime rows = %v", items)
	}

	otherCookie := coworkerLoginCookieFor(t, h.router, coworkerTestOtherKey)
	otherSources, _ := decodeBody(t, coworkerGet(t, h.router, "/api/v1/coworker/usage/events/filters/sources", otherCookie))["sources"].([]any)
	if len(otherSources) != 1 {
		t.Fatalf("other coworker sources = %v", otherSources)
	}
	other := otherSources[0].(map[string]any)
	token := other["value"].(string)
	if _, shared := labels[token]; shared || other["label"] != "Claude 1" {
		t.Fatalf("other coworker option = %v, want the same name under its own token", other)
	}
	// The filter token is the one used before names existed, so it keeps working.
	filtered, _ := decodeBody(t, coworkerGet(t, h.router, "/api/v1/coworker/usage/events?range=7d&source="+token, otherCookie))["events"].([]any)
	if len(filtered) != 1 || filtered[0].(map[string]any)["source"] != "Claude 1" {
		t.Fatalf("filtered events = %v", filtered)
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
