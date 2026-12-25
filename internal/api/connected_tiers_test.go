package api

import (
	"encoding/json"
	"fmt"
	"math"
	"reflect"
	"testing"

	"cpa-usage-keeper/internal/cpa"
)

func tierInt(value int) *int { return &value }

func tierLogin(index, provider string, models ...string) cpa.InventoryAuth {
	return cpa.InventoryAuth{ID: index + ".json", AuthIndex: index, Provider: provider, Models: models}
}

func oauthAlias(channel, name, alias string) cpa.InventoryOAuthAlias {
	return cpa.InventoryOAuthAlias{Channel: channel, Name: name, Alias: alias}
}

func tierRow(provider, model string, state connectedBackendState, reason connectedBackendReason, share float64, priority *int, accounts int) connectedRoutedBackend {
	return connectedRoutedBackend{
		Provider: provider, Model: model, State: state, Reason: reason, Share: share,
		Standby: state == connectedBackendStandby, Priority: priority, Accounts: accounts,
	}
}

func routedBackends(t *testing.T, inventory cpa.ConnectedInventory, alias string) []connectedRoutedBackend {
	t.Helper()
	for _, tier := range computeRoutedTiers(inventory) {
		if tier.Alias == alias {
			for index := range tier.Backends {
				tier.Backends[index].identities = nil
			}
			return tier.Backends
		}
	}
	t.Fatalf("tier %q missing", alias)
	return nil
}

func TestComputeRoutedTiers(t *testing.T) {
	zero := tierInt(0)
	disabled := tierLogin("d", "claude")
	disabled.Disabled = true
	unweighted := tierLogin("z", "claude", "low")
	unweighted.Weight = zero
	unregistered := tierLogin("u", "claude")
	claudeLow := []cpa.InventoryOAuthAlias{oauthAlias("claude", "sonnet", "low")}
	unavailable := func(reason connectedBackendReason, accounts int) []connectedRoutedBackend {
		return []connectedRoutedBackend{tierRow("claude", "sonnet", connectedBackendUnavailable, reason, 0, tierInt(0), accounts)}
	}
	heavy := tierLogin("h", "claude", "low")
	heavy.Weight = tierInt(3)
	backup := tierLogin("b", "codex", "low")
	backup.Priority = tierInt(-1)
	sameBackup := tierLogin("s", "claude", "low")
	sameBackup.Priority = tierInt(-1)

	cases := []struct {
		name      string
		inventory cpa.ConnectedInventory
		want      []connectedRoutedBackend
	}{
		{
			name:      "nothing configured",
			inventory: cpa.ConnectedInventory{},
			want:      []connectedRoutedBackend{},
		},
		{
			name:      "channel without login",
			inventory: cpa.ConnectedInventory{OAuthAliases: claudeLow},
			want:      []connectedRoutedBackend{tierRow("claude", "sonnet", connectedBackendUnavailable, connectedReasonNoLogin, 0, nil, 0)},
		},
		{
			name:      "all disabled",
			inventory: cpa.ConnectedInventory{OAuthAliases: claudeLow, Auths: []cpa.InventoryAuth{disabled}},
			want:      unavailable(connectedReasonDisabled, 1),
		},
		{
			name:      "zero weight outranks disabled",
			inventory: cpa.ConnectedInventory{OAuthAliases: claudeLow, Auths: []cpa.InventoryAuth{disabled, unweighted}},
			want:      unavailable(connectedReasonZeroWeight, 2),
		},
		{
			name:      "not registered outranks zero weight",
			inventory: cpa.ConnectedInventory{OAuthAliases: claudeLow, Auths: []cpa.InventoryAuth{disabled, unweighted, unregistered}},
			want:      unavailable(connectedReasonNotRegistered, 3),
		},
		{
			name: "weight shares, standby, and one credential counted once",
			inventory: cpa.ConnectedInventory{
				OAuthAliases: []cpa.InventoryOAuthAlias{oauthAlias("claude", "sonnet", "low"), oauthAlias("codex", "gpt", "low"), oauthAlias("devin", "swe", " LOW ")},
				Auths:        []cpa.InventoryAuth{heavy, heavy, tierLogin("v", "devin", "low"), backup},
			},
			want: []connectedRoutedBackend{
				tierRow("claude", "sonnet", connectedBackendActive, "", 0.75, tierInt(0), 1),
				tierRow("devin", "swe", connectedBackendActive, "", 0.25, tierInt(0), 1),
				tierRow("codex", "gpt", connectedBackendStandby, "", 0, tierInt(-1), 1),
			},
		},
		{
			name:      "active and standby levels of one target merge into active",
			inventory: cpa.ConnectedInventory{OAuthAliases: claudeLow, Auths: []cpa.InventoryAuth{heavy, sameBackup}},
			want:      []connectedRoutedBackend{tierRow("claude", "sonnet", connectedBackendActive, "", 1, tierInt(0), 1)},
		},
		{
			name: "the first configured oauth target wins and later ones are shadowed",
			inventory: cpa.ConnectedInventory{
				OAuthAliases: []cpa.InventoryOAuthAlias{
					oauthAlias("claude", "", "low"), oauthAlias("claude", "low", "low"),
					oauthAlias("claude", "sonnet", "Low"), oauthAlias("Claude", "opus", "LOW"), oauthAlias("claude", "SONNET", "low"),
				},
				Auths: []cpa.InventoryAuth{heavy},
			},
			want: []connectedRoutedBackend{
				tierRow("claude", "sonnet", connectedBackendActive, "", 1, tierInt(0), 1),
				tierRow("claude", "low", connectedBackendUnavailable, connectedReasonShadowed, 0, tierInt(0), 1),
				tierRow("claude", "opus", connectedBackendUnavailable, connectedReasonShadowed, 0, tierInt(0), 1),
			},
		},
		{
			name:      "shadowed target of a channel without login",
			inventory: cpa.ConnectedInventory{OAuthAliases: []cpa.InventoryOAuthAlias{oauthAlias("claude", "a", "low"), oauthAlias("claude", "b", "low")}},
			want: []connectedRoutedBackend{
				tierRow("claude", "a", connectedBackendUnavailable, connectedReasonNoLogin, 0, nil, 0),
				tierRow("claude", "b", connectedBackendUnavailable, connectedReasonShadowed, 0, nil, 0),
			},
		},
		{
			name: "an api key group also takes the first named target",
			inventory: cpa.ConnectedInventory{ProviderGroups: []cpa.InventoryProviderGroup{{
				Type: "claude", AuthIndex: "g",
				Models: []cpa.InventoryModelAlias{{Alias: "low"}, {Name: "a", Alias: "low"}, {Name: "b", Alias: "low"}},
			}}},
			want: []connectedRoutedBackend{
				tierRow("claude", "a", connectedBackendActive, "", 1, tierInt(0), 1),
				tierRow("claude", "b", connectedBackendUnavailable, connectedReasonShadowed, 0, tierInt(0), 1),
			},
		},
		{
			name: "keys override priority, models and exclusions",
			inventory: cpa.ConnectedInventory{ProviderGroups: []cpa.InventoryProviderGroup{{
				Type: "claude", Priority: tierInt(1), ExcludedModels: []string{"LO*"},
				Models: []cpa.InventoryModelAlias{{Name: "group-model", Alias: "low"}},
				Keys: []cpa.InventoryProviderKey{
					{AuthIndex: "inherits"},
					{AuthIndex: "own-models", ExcludedModels: []string{}, Priority: tierInt(5), Models: []cpa.InventoryModelAlias{{Name: "key-model", Alias: "low"}}},
					{AuthIndex: "standby", ExcludedModels: []string{"other"}, Priority: tierInt(0)},
					{AuthIndex: "no-tier", Models: []cpa.InventoryModelAlias{}},
				},
			}}},
			want: []connectedRoutedBackend{
				tierRow("claude", "key-model", connectedBackendActive, "", 1, tierInt(5), 1),
				tierRow("claude", "group-model", connectedBackendStandby, "", 0, tierInt(0), 1),
			},
		},
		{
			name: "excluded keys are unavailable",
			inventory: cpa.ConnectedInventory{ProviderGroups: []cpa.InventoryProviderGroup{{
				Type: "claude", Models: []cpa.InventoryModelAlias{{Name: "m", Alias: "low"}},
				Keys: []cpa.InventoryProviderKey{{AuthIndex: "a", ExcludedModels: []string{"*"}}, {AuthIndex: "b", Weight: zero}},
			}}},
			want: []connectedRoutedBackend{tierRow("claude", "m", connectedBackendUnavailable, connectedReasonNotRegistered, 0, tierInt(0), 2)},
		},
		{
			name: "openai compatibility ignores exclusions and key overrides",
			inventory: cpa.ConnectedInventory{ProviderGroups: []cpa.InventoryProviderGroup{{
				Type: "openai-compatibility", ExcludedModels: []string{"*"},
				Models: []cpa.InventoryModelAlias{{Name: "a", Alias: "low"}, {Name: "A", Alias: "low"}},
				Keys:   []cpa.InventoryProviderKey{{AuthIndex: "k", Priority: tierInt(9), Models: []cpa.InventoryModelAlias{}}},
			}}},
			want: []connectedRoutedBackend{tierRow("", "a", connectedBackendActive, "", 1, tierInt(0), 1)},
		},
		{
			name:      "registered alias without a configured target",
			inventory: cpa.ConnectedInventory{Auths: []cpa.InventoryAuth{heavy, disabled}},
			want:      []connectedRoutedBackend{tierRow("claude", "", connectedBackendActive, "", 1, tierInt(0), 1)},
		},
		{
			name: "unnamed group model keeps the rest of the tier",
			inventory: cpa.ConnectedInventory{
				OAuthAliases:   claudeLow,
				Auths:          []cpa.InventoryAuth{heavy},
				ProviderGroups: []cpa.InventoryProviderGroup{{Type: "gemini", AuthIndex: "g", Models: []cpa.InventoryModelAlias{{Alias: "low"}}}},
			},
			want: []connectedRoutedBackend{
				tierRow("claude", "sonnet", connectedBackendActive, "", 0.75, tierInt(0), 1),
				tierRow("gemini", "", connectedBackendActive, "", 0.25, tierInt(0), 1),
			},
		},
		{
			name: "openai compatible key splits its weight",
			inventory: cpa.ConnectedInventory{ProviderGroups: []cpa.InventoryProviderGroup{{
				Type: "openai-compatibility", Priority: tierInt(2),
				Keys:   []cpa.InventoryProviderKey{{AuthIndex: "k"}},
				Models: []cpa.InventoryModelAlias{{Name: "b", Alias: "low"}, {Name: "a", Alias: "low"}, {Name: "a", Alias: "low"}},
			}}},
			want: []connectedRoutedBackend{
				tierRow("", "a", connectedBackendActive, "", 0.5, tierInt(2), 1),
				tierRow("", "b", connectedBackendActive, "", 0.5, tierInt(2), 1),
			},
		},
		{
			name: "disabled and zero weight groups stay listed",
			inventory: cpa.ConnectedInventory{ProviderGroups: []cpa.InventoryProviderGroup{
				{Type: "codex", Disabled: true, AuthIndex: "off", Models: []cpa.InventoryModelAlias{{Name: "gpt", Alias: "low"}}},
				{Type: "gemini", Keys: []cpa.InventoryProviderKey{{AuthIndex: "w", Weight: zero}}, Models: []cpa.InventoryModelAlias{{Name: "pro", Alias: "low"}}},
			}},
			want: []connectedRoutedBackend{
				tierRow("codex", "gpt", connectedBackendUnavailable, connectedReasonDisabled, 0, tierInt(0), 1),
				tierRow("gemini", "pro", connectedBackendUnavailable, connectedReasonZeroWeight, 0, tierInt(0), 1),
			},
		},
		{
			name: "a keyless provider group has no credential",
			inventory: cpa.ConnectedInventory{ProviderGroups: []cpa.InventoryProviderGroup{
				{Type: "gemini", Models: []cpa.InventoryModelAlias{{Name: "pro", Alias: "low"}}},
			}},
			want: []connectedRoutedBackend{tierRow("gemini", "pro", connectedBackendUnavailable, connectedReasonNoLogin, 0, tierInt(0), 0)},
		},
		{
			name: "a keyless openai compatible group still routes",
			inventory: cpa.ConnectedInventory{ProviderGroups: []cpa.InventoryProviderGroup{
				{Type: "openai-compatibility", AuthIndex: "k", Models: []cpa.InventoryModelAlias{{Name: "a", Alias: "low"}}},
			}},
			want: []connectedRoutedBackend{tierRow("", "a", connectedBackendActive, "", 1, tierInt(0), 1)},
		},
		{
			name:      "a zero weight native login is listed beside its alias",
			inventory: cpa.ConnectedInventory{Auths: []cpa.InventoryAuth{unweighted}},
			want:      []connectedRoutedBackend{tierRow("claude", "", connectedBackendUnavailable, connectedReasonZeroWeight, 0, tierInt(0), 1)},
		},
		{
			name: "a group model named as the tier alias is listed under its name",
			inventory: cpa.ConnectedInventory{ProviderGroups: []cpa.InventoryProviderGroup{
				{Type: "codex", Keys: []cpa.InventoryProviderKey{{AuthIndex: "k"}}, Models: []cpa.InventoryModelAlias{{Name: "low"}}},
			}},
			want: []connectedRoutedBackend{tierRow("codex", "low", connectedBackendActive, "", 1, tierInt(0), 1)},
		},
		{
			name:      "login model matching ignores case as CPA does",
			inventory: cpa.ConnectedInventory{Auths: []cpa.InventoryAuth{tierLogin("c", "claude", "Low")}},
			want:      []connectedRoutedBackend{tierRow("claude", "", connectedBackendActive, "", 1, tierInt(0), 1)},
		},
		{
			name: "the same key at two priorities counts each claim at its own priority",
			inventory: cpa.ConnectedInventory{ProviderGroups: []cpa.InventoryProviderGroup{
				{Type: "claude", Priority: tierInt(0), Keys: []cpa.InventoryProviderKey{{AuthIndex: "k"}}, Models: []cpa.InventoryModelAlias{{Name: "model-a", Alias: "low"}}},
				{Type: "claude", Priority: tierInt(10), Keys: []cpa.InventoryProviderKey{{AuthIndex: "k"}}, Models: []cpa.InventoryModelAlias{{Name: "model-b", Alias: "low"}}},
			}},
			want: []connectedRoutedBackend{
				tierRow("claude", "model-b", connectedBackendActive, "", 1, tierInt(10), 1),
				tierRow("claude", "model-a", connectedBackendStandby, "", 0, tierInt(0), 1),
			},
		},
		{
			name: "the same target at the same priority from two groups counts once",
			inventory: cpa.ConnectedInventory{ProviderGroups: []cpa.InventoryProviderGroup{
				{Type: "codex", Keys: []cpa.InventoryProviderKey{{AuthIndex: "same"}}, Models: []cpa.InventoryModelAlias{{Name: "a", Alias: "low"}}},
				{Type: "codex", Keys: []cpa.InventoryProviderKey{{AuthIndex: "same"}}, Models: []cpa.InventoryModelAlias{{Name: "a", Alias: "low"}}},
			}},
			want: []connectedRoutedBackend{tierRow("codex", "a", connectedBackendActive, "", 1, tierInt(0), 1)},
		},
		{
			name: "an openai compatible key shared by two groups counts each claim at its own priority",
			inventory: cpa.ConnectedInventory{ProviderGroups: []cpa.InventoryProviderGroup{
				{Type: "openai-compatibility", Priority: tierInt(0), Keys: []cpa.InventoryProviderKey{{AuthIndex: "k"}}, Models: []cpa.InventoryModelAlias{{Name: "a", Alias: "low"}}},
				{Type: "openai-compatibility", Priority: tierInt(10), Keys: []cpa.InventoryProviderKey{{AuthIndex: "k"}}, Models: []cpa.InventoryModelAlias{{Name: "b", Alias: "low"}}},
			}},
			want: []connectedRoutedBackend{
				tierRow("", "b", connectedBackendActive, "", 1, tierInt(10), 1),
				tierRow("", "a", connectedBackendStandby, "", 0, tierInt(0), 1),
			},
		},
		{
			name: "a repeated key does not hide its second configured target",
			inventory: cpa.ConnectedInventory{ProviderGroups: []cpa.InventoryProviderGroup{
				{Type: "codex", AuthIndex: "same", Models: []cpa.InventoryModelAlias{{Name: "a", Alias: "low"}}},
				{Type: "codex", AuthIndex: "same", Models: []cpa.InventoryModelAlias{{Name: "b", Alias: "low"}}},
			}},
			want: []connectedRoutedBackend{
				tierRow("codex", "a", connectedBackendActive, "", 0.5, tierInt(0), 1),
				tierRow("codex", "b", connectedBackendActive, "", 0.5, tierInt(0), 1),
			},
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got := routedBackends(t, tc.inventory, "low")
			// Group labels for OpenAI compatibility are opaque; blank them for comparison.
			for i := range got {
				if len(tc.want) > i && tc.want[i].Provider == "" {
					got[i].Provider = ""
				}
			}
			if !reflect.DeepEqual(got, tc.want) {
				t.Fatalf("backends\n got %s\nwant %s", describeBackends(got), describeBackends(tc.want))
			}
		})
	}
}

func describeBackends(backends []connectedRoutedBackend) string {
	encoded, err := json.Marshal(backends)
	if err != nil {
		return err.Error()
	}
	return string(encoded)
}

func TestComputeRoutedTiersOwnerShapedSetup(t *testing.T) {
	var aliases []cpa.InventoryOAuthAlias
	add := func(channel string, tiers ...string) {
		for _, tier := range tiers {
			aliases = append(aliases, oauthAlias(channel, channel+"-"+tier, tier))
		}
	}
	add("antigravity", "med", "high", "xhigh")
	add("claude", "low", "med", "high", "xhigh")
	add("codex", "low", "med", "high", "xhigh")
	add("devin", "low", "med")
	inventory := cpa.ConnectedInventory{
		OAuthAliases: aliases,
		Auths: []cpa.InventoryAuth{
			tierLogin("ag", "antigravity", "med", "high", "xhigh"),
			tierLogin("c1", "claude", "low", "med", "high", "xhigh"),
			tierLogin("c2", "claude", "low", "med", "high", "xhigh"),
			tierLogin("d1", "devin", "low", "med"),
			tierLogin("d2", "devin", "low", "med"),
		},
		ProviderGroups: []cpa.InventoryProviderGroup{{
			Type: "openai-compatibility", Disabled: true, Keys: []cpa.InventoryProviderKey{{AuthIndex: "oc"}},
			Models: []cpa.InventoryModelAlias{{Name: "oc-low", Alias: "low"}, {Name: "oc-med", Alias: "med"}},
		}},
	}

	tiers := computeRoutedTiers(inventory)
	wantCounts := map[string]int{"low": 4, "med": 5, "high": 3, "xhigh": 3}
	if len(tiers) != 4 {
		t.Fatalf("tiers = %d", len(tiers))
	}
	for i, alias := range []string{"low", "med", "high", "xhigh"} {
		tier := tiers[i]
		if tier.Alias != alias || len(tier.Backends) != wantCounts[alias] {
			t.Fatalf("tier %d = %s %s", i, tier.Alias, describeBackends(tier.Backends))
		}
		total := 0.0
		codexSeen := false
		for _, backend := range tier.Backends {
			total += backend.Share
			if backend.Provider == "codex" {
				codexSeen = backend.Reason == connectedReasonNoLogin && backend.Share == 0 && backend.Accounts == 0 && backend.Priority == nil
			}
		}
		if !codexSeen || math.Abs(total-1) > 1e-9 {
			t.Fatalf("%s: %s", alias, describeBackends(tier.Backends))
		}
	}
}

func TestMergeRoutedBackends(t *testing.T) {
	input := []connectedRoutedBackend{
		tierRow("vertex", "kept", connectedBackendActive, "", 0.4, tierInt(0), 1),
		tierRow("vertex", "", connectedBackendActive, "", 0.3, tierInt(0), 1),
		tierRow("vertex", "", connectedBackendActive, "", 0.3, tierInt(2), 2),
		tierRow("vertex", "", connectedBackendStandby, "", 0, tierInt(-1), 1),
		tierRow("vertex", "", connectedBackendUnavailable, connectedReasonDisabled, 0, nil, 1),
		tierRow("vertex", "", connectedBackendUnavailable, connectedReasonShadowed, 0, nil, 1),
		tierRow("vertex", "", connectedBackendUnavailable, connectedReasonDisabled, 0, tierInt(1), 1),
	}
	for index := range input {
		input[index].identities = map[string]struct{}{}
		for account := range input[index].Accounts {
			input[index].identities[fmt.Sprintf("%d-%d", index, account)] = struct{}{}
		}
	}
	got := mergeRoutedBackends(input)
	for index := range got {
		got[index].identities = nil
	}
	want := []connectedRoutedBackend{
		tierRow("vertex", "", connectedBackendActive, "", 0.6, tierInt(2), 3),
		tierRow("vertex", "kept", connectedBackendActive, "", 0.4, tierInt(0), 1),
		tierRow("vertex", "", connectedBackendStandby, "", 0, tierInt(-1), 1),
		tierRow("vertex", "", connectedBackendUnavailable, connectedReasonDisabled, 0, tierInt(1), 2),
		tierRow("vertex", "", connectedBackendUnavailable, connectedReasonShadowed, 0, nil, 1),
	}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("merged\n got %s\nwant %s", describeBackends(got), describeBackends(want))
	}
}

func TestMergeRoutedBackendsCountsASharedLoginOnce(t *testing.T) {
	inventory := weightedInventory(cpa.InventoryProviderGroup{
		Type:   connectedOpenAICompatibilityType,
		Models: []cpa.InventoryModelAlias{{Name: "a", Alias: "low"}, {Name: "b", Alias: "low"}},
		Keys:   []cpa.InventoryProviderKey{{AuthIndex: "k1"}, {AuthIndex: "k2"}},
	})
	backends := computeRoutedTiers(inventory)[0].Backends
	for index := range backends {
		backends[index].Model = ""
	}
	got := mergeRoutedBackends(backends)
	if len(got) != 1 || got[0].Accounts != 2 {
		t.Fatalf("got %s, want one row with 2 accounts", describeBackends(got))
	}
}

func TestMergeRoutedBackendsNeverExceedsAFullShare(t *testing.T) {
	var rows []connectedRoutedBackend
	for _, weight := range []float64{12, 10, 3, 1} {
		rows = append(rows, tierRow("vertex", "", connectedBackendActive, "", weight/26, tierInt(0), 1))
	}
	if got := mergeRoutedBackends(rows); len(got) != 1 || got[0].Share > 1 {
		t.Fatalf("merged share = %v, want at most 1", got[0].Share)
	}
}
