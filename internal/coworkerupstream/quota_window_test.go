package coworkerupstream

import (
	"encoding/json"
	"strings"
	"testing"
)

func TestQuotaWindowCarriesDurationAndAllowlistedScope(t *testing.T) {
	duration := int64(18000)
	pseudonyms, err := NewPseudonymizer([]byte(strings.Repeat("w", 32)))
	if err != nil {
		t.Fatal(err)
	}
	account := pseudonymize(authQuotasItem{Windows: []authQuotasWindow{
		{ID: "five_hour", Scope: "account", DurationSeconds: &duration},
		{ID: "a", Scope: "model"},
		{ID: "b", Scope: "model_pool", ScopeID: "private-scope-id"},
		{ID: "c", Scope: "product"},
		{ID: "d", Scope: "someone@example.com"},
	}}, pseudonyms)
	for i, want := range []string{"account", "model", "model_pool", "product", ""} {
		if account.Windows[i].Scope != want {
			t.Fatalf("window %d scope = %q, want %q", i, account.Windows[i].Scope, want)
		}
	}
	if account.Windows[0].DurationSeconds == nil || *account.Windows[0].DurationSeconds != duration || account.Windows[1].DurationSeconds != nil {
		t.Fatalf("durations = %+v", account.Windows)
	}
	encoded, err := json.Marshal(account)
	if err != nil {
		t.Fatal(err)
	}
	if body := string(encoded); !strings.Contains(body, `"duration_seconds":18000`) || strings.Contains(body, "scope_id") || strings.Contains(body, "private-scope-id") || strings.Contains(body, "example.com") {
		t.Fatalf("body = %s", body)
	}
}
