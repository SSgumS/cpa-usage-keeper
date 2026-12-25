package api

import (
	"strings"
	"testing"

	"cpa-usage-keeper/internal/cpa"
)

func TestKeylessCompatGroupContributesDefaultWeightShare(t *testing.T) {
	inventory := weightedInventory(
		cpa.InventoryProviderGroup{
			Type:   connectedOpenAICompatibilityType,
			Name:   "team-a",
			Models: []cpa.InventoryModelAlias{{Name: "m-compat", Alias: "low"}},
		},
		cpa.InventoryProviderGroup{
			Type:   "claude",
			Models: []cpa.InventoryModelAlias{{Name: "m-claude", Alias: "low"}},
			Keys:   []cpa.InventoryProviderKey{{AuthIndex: "k1"}},
		},
	)

	backends := tierBackendsFor(t, buildTestConnectedSnapshot(inventory, connectedRoutingStrategyCPANative), "low")

	if len(backends) != 2 {
		t.Fatalf("backends = %+v, want keyless compat and keyed claude", backends)
	}
	for _, backend := range backends {
		if backend.Share != 0.5 || backend.Standby {
			t.Fatalf("backend %+v, want default weight 1 share 0.5", backend)
		}
	}
}

func TestDistinctCompatGroupsServingSameModelKeepSeparateLabels(t *testing.T) {
	inventory := weightedInventory(
		cpa.InventoryProviderGroup{
			Type: connectedOpenAICompatibilityType, Name: "team-a",
			Models: []cpa.InventoryModelAlias{{Name: "shared-model", Alias: "med"}},
			Keys:   []cpa.InventoryProviderKey{{AuthIndex: "k1"}},
		},
		cpa.InventoryProviderGroup{
			Type: connectedOpenAICompatibilityType, Name: "team-b",
			Models: []cpa.InventoryModelAlias{{Name: "shared-model", Alias: "med"}},
			Keys:   []cpa.InventoryProviderKey{{AuthIndex: "k2"}},
		},
	)

	backends := tierBackendsFor(t, buildTestConnectedSnapshot(inventory, connectedRoutingStrategyCPANative), "med")

	if len(backends) != 2 {
		t.Fatalf("backends = %+v, want two distinct compat providers", backends)
	}
	if backends[0].Provider == backends[1].Provider {
		t.Fatalf("providers = %q and %q, want distinct labels", backends[0].Provider, backends[1].Provider)
	}
	for _, backend := range backends {
		if !strings.HasPrefix(backend.Provider, "openai-compatibility/acct-") || strings.Contains(backend.Provider, "team-") || backend.Model != "shared-model" {
			t.Fatalf("provider leaked group name or lost model: %+v", backend)
		}
	}
	before := providerGroupLabels(inventory.ProviderGroups)
	inventory.ProviderGroups[0], inventory.ProviderGroups[1] = inventory.ProviderGroups[1], inventory.ProviderGroups[0]
	after := providerGroupLabels(inventory.ProviderGroups)
	if before[0] != after[1] || before[1] != after[0] {
		t.Fatalf("labels changed on reorder: %v %v", before, after)
	}
}

func TestUnsafeCompatNameFallsBackToStablePseudonym(t *testing.T) {
	groups := []cpa.InventoryProviderGroup{{
		Type: connectedOpenAICompatibilityType, Name: "ops@example.invalid",
	}}

	first := keyedProviderGroupLabels(groups, testConnectedPseudonyms)
	second := keyedProviderGroupLabels(groups, testConnectedPseudonyms)

	if first[0] != second[0] {
		t.Fatalf("label %q != %q, want stable pseudonym", first[0], second[0])
	}
	if strings.Contains(first[0], "@") || strings.Contains(first[0], "example") {
		t.Fatalf("label %q leaks the untrusted name", first[0])
	}
	if !strings.HasPrefix(first[0], connectedOpenAICompatibilityType+"/acct-") {
		t.Fatalf("label %q, want openai-compatibility/acct- prefix", first[0])
	}
}

func TestRegisteredAliasIDReplacesBareIDWithoutInflatingCount(t *testing.T) {
	auth := cpa.InventoryAuth{
		Provider: "claude",
		Models:   []string{"high", "sonnet"},
	}
	aliases := []cpa.InventoryOAuthAlias{
		{Channel: "claude", Name: "sonnet", Alias: "high"},
		{Channel: "claude", Name: "sonnet", Alias: "high"},
	}

	display := authDisplayModels(auth, aliases)

	want := []string{"high → sonnet", "sonnet"}
	if len(display) != len(want) {
		t.Fatalf("display = %+v, want %+v (one entry per registered ID)", display, want)
	}
	for index := range want {
		if display[index] != want[index] {
			t.Fatalf("display = %+v, want %+v", display, want)
		}
	}
}

func TestMissingKeyIndicesCountWeightsAndGetDistinctPseudonyms(t *testing.T) {
	inventory := weightedInventory(
		cpa.InventoryProviderGroup{Type: connectedOpenAICompatibilityType, Name: "private", Models: []cpa.InventoryModelAlias{{Name: "model-a", Alias: "low"}}, Keys: []cpa.InventoryProviderKey{{Weight: intPointer(1)}, {Weight: intPointer(3)}}},
		cpa.InventoryProviderGroup{Type: "claude", Models: []cpa.InventoryModelAlias{{Name: "model-b", Alias: "low"}}, Keys: []cpa.InventoryProviderKey{{AuthIndex: "other", Weight: intPointer(4)}}},
	)
	snapshot := buildTestConnectedSnapshot(inventory, "")
	if len(snapshot.entries) != 3 || snapshot.entries[0].Pseudonym == snapshot.entries[1].Pseudonym || snapshot.entries[0].AuthIndex != "" || snapshot.entries[1].AuthIndex != "" {
		t.Fatalf("entries=%+v", snapshot.entries)
	}
	backends := tierBackendsFor(t, snapshot, "low")
	if len(backends) != 2 || backends[0].Share != 0.5 || backends[1].Share != 0.5 {
		t.Fatalf("backends=%+v", backends)
	}
}

func TestKeylessGroupsWithoutIndicesHaveDistinctPseudonyms(t *testing.T) {
	inventory := weightedInventory(cpa.InventoryProviderGroup{Type: "claude"}, cpa.InventoryProviderGroup{Type: "claude"})
	snapshot := buildTestConnectedSnapshot(inventory, "")
	if snapshot.entries[0].Pseudonym == snapshot.entries[1].Pseudonym {
		t.Fatalf("entries=%+v", snapshot.entries)
	}
}

func TestCompatibleLabelDoesNotDependOnGroupName(t *testing.T) {
	group := cpa.InventoryProviderGroup{Type: connectedOpenAICompatibilityType, Name: "private-a", Keys: []cpa.InventoryProviderKey{{AuthIndex: "b"}, {AuthIndex: "a"}}}
	first := providerGroupLabels([]cpa.InventoryProviderGroup{group})[0]
	group.Name = "private-b"
	group.Keys[0], group.Keys[1] = group.Keys[1], group.Keys[0]
	second := providerGroupLabels([]cpa.InventoryProviderGroup{group})[0]
	if first != second {
		t.Fatalf("labels differ: %q %q", first, second)
	}
}

func TestIndexedGroupAndKeyRemainStableWhenSiblingAdded(t *testing.T) {
	group := cpa.InventoryProviderGroup{Type: connectedOpenAICompatibilityType, AuthIndex: "group-index", Keys: []cpa.InventoryProviderKey{{AuthIndex: "key-one"}}}
	before := buildTestConnectedSnapshot(weightedInventory(group), "")
	group.Keys = append(group.Keys, cpa.InventoryProviderKey{AuthIndex: "key-two"})
	after := buildTestConnectedSnapshot(weightedInventory(group), "")
	if before.entries[0].Provider != after.entries[0].Provider || before.entries[0].Pseudonym != after.entries[0].Pseudonym {
		t.Fatalf("indexed group changed: %+v %+v", before.entries, after.entries)
	}
	group.AuthIndex = ""
	group.Keys = group.Keys[:1]
	before = buildTestConnectedSnapshot(weightedInventory(group), "")
	group.Keys = append(group.Keys, cpa.InventoryProviderKey{AuthIndex: "key-two"})
	after = buildTestConnectedSnapshot(weightedInventory(group), "")
	if before.entries[0].Pseudonym != after.entries[0].Pseudonym {
		t.Fatalf("indexed key changed: %+v %+v", before.entries, after.entries)
	}
}
