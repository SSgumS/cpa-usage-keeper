package test

import (
	"net/http"
	"strings"
	"testing"
	"time"

	"cpa-usage-keeper/internal/entities"
)

// Comparisons and analysis compositions are keyed by auth index on the stored identity.
// A coworker must see the owner's source pseudonym there, never the identity name.
func TestCoworkerComparisonsAndCompositionsCarryOwnerPseudonyms(t *testing.T) {
	stub := newCoworkerUpstreamStub()
	h := newCoworkerHarness(t, stub, 15*time.Minute)
	h.seedSyncSuccess(t)
	owner := coworkerOwnerGroupKey("kid1")
	seedOwnerOAuthSourceEvent(t, h, owner)
	identity := entities.UsageIdentity{ID: 77, AuthType: entities.UsageIdentityAuthTypeCredential, Identity: "idx-oauth", Name: "account-owner@example.test", Type: "codex"}
	if err := h.db.Create(&identity).Error; err != nil {
		t.Fatalf("seed identity: %v", err)
	}
	runUsageAggregation(t, h)
	cookie := coworkerLoginCookieFor(t, h.router, coworkerTestUserKey)

	comparisons := coworkerGet(t, h.router, "/api/v1/coworker/usage/overview/comparisons?range=7d", cookie)
	if comparisons.Code != http.StatusOK {
		t.Fatalf("comparisons status %d: %s", comparisons.Code, comparisons.Body.String())
	}
	comparisonBody := comparisons.Body.String()
	if strings.Contains(comparisonBody, "account-owner@example.test") || strings.Contains(comparisonBody, "idx-oauth") {
		t.Fatalf("comparisons leak an account name or auth index: %s", comparisonBody)
	}
	if !strings.Contains(comparisonBody, `"credentials":[{`) || !strings.Contains(comparisonBody, `"Source `) {
		t.Fatalf("comparisons must list credentials with source pseudonyms: %s", comparisonBody)
	}

	analysis := coworkerGet(t, h.router, "/api/v1/coworker/usage/analysis?range=7d", cookie)
	if analysis.Code != http.StatusOK {
		t.Fatalf("analysis status %d: %s", analysis.Code, analysis.Body.String())
	}
	analysisBody := analysis.Body.String()
	if strings.Contains(analysisBody, "account-owner@example.test") || strings.Contains(analysisBody, "idx-oauth") {
		t.Fatalf("analysis leaks an account name or auth index: %s", analysisBody)
	}
	if !strings.Contains(analysisBody, `"credentials_composition":[{`) {
		t.Fatalf("analysis must carry the credentials composition: %s", analysisBody)
	}
}
