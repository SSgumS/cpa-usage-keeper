package test

import (
	"net/http"
	"slices"
	"strings"
	"testing"
	"time"

	"cpa-usage-keeper/internal/entities"
)

// Comparisons and analysis compositions are keyed by auth index on the stored identity.
// A coworker must see the account name there, never the identity name.
func TestCoworkerComparisonsAndCompositionsCarryAccountNames(t *testing.T) {
	stub := newCoworkerUpstreamStub()
	h := newCoworkerHarness(t, stub, 15*time.Minute)
	h.seedSyncSuccess(t)
	owner := coworkerOwnerGroupKey("kid1")
	seedOwnerOAuthSourceEvent(t, h, owner)
	identity := entities.UsageIdentity{ID: 77, AuthType: entities.UsageIdentityAuthTypeCredential, Identity: "idx-oauth", Name: "account-owner@example.test", Type: "codex"}
	if err := h.db.Create(&identity).Error; err != nil {
		t.Fatalf("seed identity: %v", err)
	}
	second := entities.UsageEvent{ID: 93, Timestamp: time.Now().Add(-time.Minute), APIGroupKey: owner, Model: "m-oauth", Provider: "codex", AuthType: "oauth", AuthIndex: "idx-oauth-2", TotalTokens: 20}
	cost, costUSD, available := int64(7), 0.000007, true
	second.CostUSD, second.CostMicroUSD, second.CostAvailable = &costUSD, &cost, &available
	if err := h.db.Create(&second).Error; err != nil {
		t.Fatalf("seed second event: %v", err)
	}
	other := entities.UsageIdentity{ID: 78, AuthType: entities.UsageIdentityAuthTypeCredential, Identity: "idx-oauth-2", Name: "second-owner@example.test", Type: "codex"}
	if err := h.db.Create(&other).Error; err != nil {
		t.Fatalf("seed second identity: %v", err)
	}
	runUsageAggregation(t, h)
	cookie := coworkerLoginCookieFor(t, h.router, coworkerTestUserKey)

	// Before the accounts are named, two of them still give two rows with their own totals.
	for _, want := range [][]string{{"New account", "New account"}, {"Codex 1", "Codex 2"}} {
		for target, field := range map[string]string{
			"/api/v1/coworker/usage/overview/comparisons?range=7d": "credentials",
			"/api/v1/coworker/usage/analysis?range=7d":             "credentials_composition",
		} {
			response := coworkerGet(t, h.router, target, cookie)
			if response.Code != http.StatusOK {
				t.Fatalf("%s status %d: %s", target, response.Code, response.Body.String())
			}
			body := response.Body.String()
			for _, forbidden := range []string{"example.test", "idx-oauth", "Source "} {
				if strings.Contains(body, forbidden) {
					t.Fatalf("%s leaks %q: %s", target, forbidden, body)
				}
			}
			payload := decodeBody(t, response)
			if nested, ok := payload["comparisons"].(map[string]any); ok {
				payload = nested
			}
			rows, _ := payload[field].([]any)
			var labels []string
			keys := map[any]bool{}
			tokens := 0.0
			for _, raw := range rows {
				row := raw.(map[string]any)
				labels = append(labels, row["label"].(string))
				keys[row["key"]] = true
				value, _ := row["total_tokens"].(float64)
				tokens += value
			}
			slices.Sort(labels)
			if !slices.Equal(labels, want) || len(keys) != 2 || tokens != 30 {
				t.Fatalf("%s rows: labels %v keys %d tokens %v, want %v: %s", target, labels, len(keys), tokens, want, body)
			}
		}
		h.nameAccounts(t)
	}
}
