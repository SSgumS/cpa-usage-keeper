package api

import (
	"testing"

	"cpa-usage-keeper/internal/cpa"
)

func TestConnectedModelGuard(t *testing.T) {
	inventory := cpa.ConnectedInventory{
		Auths: []cpa.InventoryAuth{
			{ID: "alice-work", AuthIndex: "Index-One", Name: "john.doe.json", Provider: "claude", Models: []string{"vendor/registered", "alice-work/claude-opus"}},
			{ID: "dir/Bob-Home.json", AuthIndex: "idx-2", Provider: "codex"},
		},
		ProviderGroups: []cpa.InventoryProviderGroup{
			{Type: "openai-compatibility", Name: "AcmeCorp", AuthIndex: "group-index", Keys: []cpa.InventoryProviderKey{{AuthIndex: "key-index"}},
				Models: []cpa.InventoryModelAlias{{Name: "acmecorp/model-x", Alias: "low"}, {Name: "meta/llama", Alias: "med"}}},
			{Type: "openai-compatibility", Name: "Big Team/eu"},
			{Type: "claude", Keys: []cpa.InventoryProviderKey{{Models: []cpa.InventoryModelAlias{{Name: "key/model", Alias: "low"}}}}},
		},
		OAuthAliases: []cpa.InventoryOAuthAlias{{Channel: "claude", Name: "org/configured", Alias: "high"}},
	}
	guard := newConnectedModelGuard(inventory)

	for input, want := range map[string]string{
		"claude-opus":            "claude-opus",
		"model(8192)":            "model(8192)",
		"vendor/registered":      "vendor/registered",
		"org/configured":         "org/configured",
		"meta/llama":             "meta/llama",
		"acmecorp/model-x":       "model-x",
		"ACMECORP/unlisted":      "unlisted",
		"Big Team/eu/model-y":    "model-y",
		"AcmeCorp/meta/llama":    "meta/llama",
		"acmecorp/other/model":   "",
		"acmecorp/john.doe":      "",
		"acmecorp/acmecorp":      "",
		"acmecorp":               "",
		"customname/model":       "",
		"alice-work/claude-opus": "",
		"Alice-Work":             "",
		"john.doe/gpt":           "",
		"John.Doe.json":          "",
		"john.doe":               "",
		"bob-home":               "",
		"x/BOB-HOME.json":        "",
		"index-one":              "",
		"vendor/IDX-2":           "",
		"group-index":            "",
		"key-index":              "",
		"sk-secret":              "",
		"user@example.com":       "",
		"":                       "",
	} {
		if got := guard.safeModel(input); got != want {
			t.Errorf("safeModel(%q) = %q, want %q", input, got, want)
		}
	}
}

func TestZeroConnectedModelGuardFailsClosedForQualifiedModels(t *testing.T) {
	var guard connectedModelGuard
	if got := guard.safeModel("vendor/registered"); got != "" {
		t.Fatalf("qualified model = %q, want empty without an inventory", got)
	}
	if got := guard.safeModel("claude-opus"); got != "claude-opus" {
		t.Fatalf("unqualified model = %q", got)
	}
}
