package test

import (
	"fmt"
	"math"
	"net/http"
	"testing"
	"time"

	"cpa-usage-keeper/internal/entities"
)

func seedOwnedSessionEvent(t *testing.T, h *coworkerHarness, id int64, owner, session, status string, micro *int64, costUSD float64) {
	t.Helper()
	available := micro != nil
	statusValue := status
	event := entities.UsageEvent{
		ID: id, Timestamp: time.Now().Add(-time.Duration(id) * time.Minute), APIGroupKey: owner,
		Model: "m-session", ResponseModel: "m-session", Provider: "anthropic", Endpoint: "/v1/messages",
		AuthType: "api_key", RequestID: fmt.Sprintf("req-session-%d", id), SessionID: session, AuthIndex: "idx-session",
		TotalTokens: 10, CostUSD: &costUSD, CostMicroUSD: micro, CostAvailable: &available, CostStatus: &statusValue,
	}
	if err := h.db.Create(&event).Error; err != nil {
		t.Fatalf("seed %s event %d: %v", status, id, err)
	}
}

func archiveOwnedEvents(t *testing.T, h *coworkerHarness, ids ...int64) {
	t.Helper()
	for _, id := range ids {
		if err := h.db.Exec(`INSERT INTO usage_events_archive SELECT * FROM usage_events WHERE id = ?`, id).Error; err != nil {
			t.Fatalf("archive event %d: %v", id, err)
		}
		if err := h.db.Exec(`DELETE FROM usage_events WHERE id = ?`, id).Error; err != nil {
			t.Fatalf("delete hot event %d: %v", id, err)
		}
	}
}

func sessionByRoot(t *testing.T, body map[string]any, root string) map[string]any {
	t.Helper()
	sessions, _ := body["sessions"].([]any)
	for _, raw := range sessions {
		session := raw.(map[string]any)
		if session["root_session_id"] == root {
			return session
		}
	}
	t.Fatalf("session %q missing from %v", root, body)
	return nil
}

// A mixed owned session spanning hot and archive lanes: known cost sums only
// final and provisional amounts, unpriced counts unknown and pending, and the
// provisional and pending counters are exposed alongside them.
func TestCoworkerSessionCostsMixedAcrossArchiveLane(t *testing.T) {
	stub := newCoworkerUpstreamStub()
	h := newCoworkerHarness(t, stub, 15*time.Minute)
	h.seedSyncSuccess(t)
	owner := coworkerOwnerGroupKey("kid1")
	final, provisional := int64(42), int64(17)
	seedOwnedSessionEvent(t, h, 401, owner, "sess-mixed", "final", &final, 0.000042)
	seedOwnedSessionEvent(t, h, 402, owner, "sess-mixed", "provisional", &provisional, 0.000017)
	seedOwnedSessionEvent(t, h, 403, owner, "sess-mixed", "pending", nil, 0)
	seedOwnedSessionEvent(t, h, 404, owner, "sess-mixed", "unknown", nil, 0)
	archiveOwnedEvents(t, h, 403, 404)
	cookie := coworkerLoginCookieFor(t, h.router, coworkerTestUserKey)

	response := coworkerGet(t, h.router, "/api/v1/coworker/usage/sessions?range=7d", cookie)
	if response.Code != http.StatusOK {
		t.Fatalf("sessions status %d: %s", response.Code, response.Body.String())
	}
	session := sessionByRoot(t, decodeBody(t, response), "sess-mixed")
	if known, _ := session["known_cost_usd"].(float64); math.Abs(known-0.000059) > 1e-9 {
		t.Fatalf("known_cost_usd = %v, want 0.000059 (final + provisional only)", known)
	}
	for key, want := range map[string]float64{"unpriced_count": 2, "cost_provisional_count": 1, "cost_pending_count": 1} {
		if session[key] != want {
			t.Fatalf("%s = %v, want %v", key, session[key], want)
		}
	}
}

// An owned session whose rows are all unknown and archived: no known cost, every
// row unpriced, and the zero provisional and pending counters are omitted.
func TestCoworkerSessionUnknownOnlyArchivedOmitsZeroCounters(t *testing.T) {
	stub := newCoworkerUpstreamStub()
	h := newCoworkerHarness(t, stub, 15*time.Minute)
	h.seedSyncSuccess(t)
	owner := coworkerOwnerGroupKey("kid1")
	seedOwnedSessionEvent(t, h, 411, owner, "sess-unknown", "unknown", nil, 0)
	seedOwnedSessionEvent(t, h, 412, owner, "sess-unknown", "unknown", nil, 0)
	archiveOwnedEvents(t, h, 411, 412)
	cookie := coworkerLoginCookieFor(t, h.router, coworkerTestUserKey)

	response := coworkerGet(t, h.router, "/api/v1/coworker/usage/sessions?range=7d", cookie)
	if response.Code != http.StatusOK {
		t.Fatalf("sessions status %d: %s", response.Code, response.Body.String())
	}
	session := sessionByRoot(t, decodeBody(t, response), "sess-unknown")
	if known, _ := session["known_cost_usd"].(float64); known != 0 {
		t.Fatalf("known_cost_usd = %v, want 0 for unknown-only session", known)
	}
	if session["unpriced_count"] != float64(2) {
		t.Fatalf("unpriced_count = %v, want 2", session["unpriced_count"])
	}
	for _, key := range []string{"cost_provisional_count", "cost_pending_count"} {
		if _, present := session[key]; present {
			t.Fatalf("%s must be omitted when zero", key)
		}
	}
}

// Admin keeps its wire: the new counters never appear in Admin session payloads.
func TestAdminSessionsOmitLockedOnlyCostCounters(t *testing.T) {
	stub := newCoworkerUpstreamStub()
	h := newCoworkerHarness(t, stub, 15*time.Minute)
	h.seedSyncSuccess(t)
	owner := coworkerOwnerGroupKey("kid1")
	final := int64(42)
	seedOwnedSessionEvent(t, h, 421, owner, "sess-admin", "final", &final, 0.000042)
	seedOwnedSessionEvent(t, h, 422, owner, "sess-admin", "pending", nil, 0)
	adminCookie := adminLoginCookieFor(t, h.router)

	response := coworkerGet(t, h.router, "/api/v1/usage/sessions?range=7d", adminCookie)
	if response.Code != http.StatusOK {
		t.Fatalf("admin sessions status %d: %s", response.Code, response.Body.String())
	}
	for _, key := range []string{"cost_provisional_count", "cost_pending_count"} {
		if _, present := sessionByRoot(t, decodeBody(t, response), "sess-admin")[key]; present {
			t.Fatalf("admin session payload must not carry %s", key)
		}
	}
}

// Coworker event rows carry no identity resolver, so an auth_index with no
// matching identity is unknown state: the deletion flag must stay absent.
func TestCoworkerEventsDoNotFlagUnknownIdentityAsDeleted(t *testing.T) {
	stub := newCoworkerUpstreamStub()
	h := newCoworkerHarness(t, stub, 15*time.Minute)
	h.seedSyncSuccess(t)
	owner := coworkerOwnerGroupKey("kid1")
	final := int64(42)
	seedOwnedSessionEvent(t, h, 431, owner, "sess-identity", "final", &final, 0.000042)
	cookie := coworkerLoginCookieFor(t, h.router, coworkerTestUserKey)

	response := coworkerGet(t, h.router, "/api/v1/coworker/usage/events?range=7d", cookie)
	if response.Code != http.StatusOK {
		t.Fatalf("events status %d: %s", response.Code, response.Body.String())
	}
	events, _ := decodeBody(t, response)["events"].([]any)
	if len(events) != 1 {
		t.Fatalf("events = %d, want 1", len(events))
	}
	if _, present := events[0].(map[string]any)["isDelete"]; present {
		t.Fatalf("unknown identity must not be flagged deleted: %v", events[0])
	}
}
