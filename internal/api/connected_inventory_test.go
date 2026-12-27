package api

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/gin-gonic/gin"

	"cpa-usage-keeper/internal/coworkerupstream"
	"cpa-usage-keeper/internal/cpa"
)

func intPointer(value int) *int { return &value }

var testConnectedPseudonyms = mustTestPseudonymizer()

func mustTestPseudonymizer() *coworkerupstream.Pseudonymizer {
	pseudonyms, err := coworkerupstream.NewPseudonymizer([]byte(strings.Repeat("t", 32)))
	if err != nil {
		panic(err)
	}
	return pseudonyms
}

func composeTestConnectedAccounts(quotas []coworkerupstream.ConnectedAccount, inventory *connectedInventorySnapshot) ([]connectedAccountItem, bool) {
	return composeConnectedAccountItems(quotas, inventory, testConnectedPseudonyms)
}

func buildTestConnectedSnapshot(inventory cpa.ConnectedInventory, routingStrategy string) connectedInventorySnapshot {
	return buildConnectedInventorySnapshot(inventory, routingStrategy, testConnectedPseudonyms)
}

func weightedInventory(groups ...cpa.InventoryProviderGroup) cpa.ConnectedInventory {
	return cpa.ConnectedInventory{ProviderGroups: groups, CPAStrategy: connectedCPAWeightedRoundRobin}
}

func tierBackendsFor(t *testing.T, snapshot connectedInventorySnapshot, alias string) []connectedRoutedBackend {
	t.Helper()
	if snapshot.tiers == nil {
		t.Fatalf("tiers omitted, want alias %q computed", alias)
	}
	for _, tier := range snapshot.tiers {
		if tier.Alias == alias {
			return tier.Backends
		}
	}
	t.Fatalf("alias %q missing from tiers", alias)
	return nil
}

func TestCompatibleCredentialWeightSplitsAcrossDistinctTargets(t *testing.T) {
	inventory := weightedInventory(cpa.InventoryProviderGroup{
		Type: connectedOpenAICompatibilityType,
		Models: []cpa.InventoryModelAlias{
			{Name: "model-a", Alias: "low"},
			{Name: "model-b", Alias: "low"},
			{Name: "model-a", Alias: "low"},
		},
		Keys: []cpa.InventoryProviderKey{{AuthIndex: "k1", Weight: intPointer(10)}},
	})

	snapshot := buildTestConnectedSnapshot(inventory, connectedRoutingStrategyCPANative)
	backends := tierBackendsFor(t, snapshot, "low")

	if len(backends) != 2 {
		t.Fatalf("backends = %+v, want two distinct targets", backends)
	}
	for _, backend := range backends {
		if backend.Share != 0.5 || backend.Standby {
			t.Fatalf("backend %+v, want share 0.5 and not standby", backend)
		}
	}
}

func TestLowerPriorityTargetsAreStandbyWithZeroShare(t *testing.T) {
	inventory := weightedInventory(
		cpa.InventoryProviderGroup{
			Type: "claude", Priority: intPointer(5),
			Models: []cpa.InventoryModelAlias{{Name: "m1", Alias: "med"}},
			Keys:   []cpa.InventoryProviderKey{{AuthIndex: "k1", Weight: intPointer(1)}},
		},
		cpa.InventoryProviderGroup{
			Type:   "codex",
			Models: []cpa.InventoryModelAlias{{Name: "m2", Alias: "med"}},
			Keys:   []cpa.InventoryProviderKey{{AuthIndex: "k2", Weight: intPointer(3)}},
		},
	)

	backends := tierBackendsFor(t, buildTestConnectedSnapshot(inventory, connectedRoutingStrategyCPANative), "med")

	if len(backends) != 2 {
		t.Fatalf("backends = %+v, want active and standby", backends)
	}
	if backends[0].Provider != "claude" || backends[0].Share != 1 || backends[0].Standby {
		t.Fatalf("active backend = %+v, want claude share 1", backends[0])
	}
	if backends[1].Provider != "codex" || backends[1].Share != 0 || !backends[1].Standby {
		t.Fatalf("standby backend = %+v, want codex share 0 standby", backends[1])
	}
}

func TestNegativePriorityGroupIsStillEligibleWhenHighest(t *testing.T) {
	inventory := weightedInventory(
		cpa.InventoryProviderGroup{
			Type: "claude", Priority: intPointer(-3),
			Models: []cpa.InventoryModelAlias{{Name: "m1", Alias: "high"}},
			Keys:   []cpa.InventoryProviderKey{{AuthIndex: "k1"}},
		},
		cpa.InventoryProviderGroup{
			Type: "codex", Priority: intPointer(-7),
			Models: []cpa.InventoryModelAlias{{Name: "m2", Alias: "high"}},
			Keys:   []cpa.InventoryProviderKey{{AuthIndex: "k2"}},
		},
	)

	backends := tierBackendsFor(t, buildTestConnectedSnapshot(inventory, connectedRoutingStrategyCPANative), "high")

	if backends[0].Provider != "claude" || backends[0].Share != 1 || backends[0].Standby {
		t.Fatalf("active = %+v, want claude at -3 as highest priority", backends[0])
	}
}

func TestTiersComputedWhenRoutingStrategyIsNotCPANative(t *testing.T) {
	inventory := weightedInventory(cpa.InventoryProviderGroup{
		Type:   "claude",
		Models: []cpa.InventoryModelAlias{{Name: "m1", Alias: "low"}},
		Keys:   []cpa.InventoryProviderKey{{AuthIndex: "k1"}},
	})

	snapshot := buildTestConnectedSnapshot(inventory, "round-robin")

	if len(tierBackendsFor(t, snapshot, "low")) != 1 {
		t.Fatalf("tiers = %+v, want configured shares", snapshot.tiers)
	}
}

func TestOtherTiersSurviveUndeterminableAlias(t *testing.T) {
	inventory := weightedInventory(cpa.InventoryProviderGroup{
		Type: "claude",
		Models: []cpa.InventoryModelAlias{
			{Name: "m1", Alias: "high"},
			{Name: "m2", Alias: "high"},
		},
		Keys: []cpa.InventoryProviderKey{{AuthIndex: "k1"}},
	})

	snapshot := buildTestConnectedSnapshot(inventory, connectedRoutingStrategyCPANative)

	if high := tierBackendsFor(t, snapshot, "high"); len(high) != 2 || high[0].Model != "m1" || high[0].Share != 1 || high[1].Reason != connectedReasonShadowed {
		t.Fatalf("high = %+v, want unresolved target", high)
	}
}

func TestAbsentProviderSectionsStillProduceEmptyTiers(t *testing.T) {
	snapshot := buildTestConnectedSnapshot(weightedInventory(), connectedRoutingStrategyCPANative)

	if len(snapshot.tiers) != len(connectedTierAliases) {
		t.Fatalf("tiers = %+v, want one entry per alias even with no providers", snapshot.tiers)
	}
	for _, tier := range snapshot.tiers {
		if tier.Backends == nil || len(tier.Backends) != 0 {
			t.Fatalf("tier %q backends = %+v, want empty", tier.Alias, tier.Backends)
		}
	}
}

func TestQuotaRowsJoinByAuthIndexAndUnmatchedQuotasAreKept(t *testing.T) {
	inventory := cpa.ConnectedInventory{
		Auths: []cpa.InventoryAuth{
			{ID: "a-1", AuthIndex: "idx-1", Provider: "claude", Status: "active", Models: []string{"m1"}},
			{ID: "a-2", AuthIndex: "idx-2", Provider: "codex", Status: "active", Disabled: true},
		},
	}
	snapshot := buildTestConnectedSnapshot(inventory, "")
	quotas := []coworkerupstream.ConnectedAccount{
		{Pseudonym: "acct-quota-1", Provider: "claude", Status: "ok", JoinAuthIndex: "idx-1"},
		{Pseudonym: "acct-orphan", Provider: "gemini", Status: "ok", JoinAuthIndex: "idx-9"},
	}

	items, ambiguous := composeTestConnectedAccounts(quotas, &snapshot)
	if ambiguous {
		t.Fatal("unexpected ambiguous join")
	}

	if len(items) != 3 {
		t.Fatalf("items = %d, want inventory rows plus the unmatched quota row", len(items))
	}
	if items[0].Pseudonym != "acct-quota-1" || items[0].Status != "ok" {
		t.Fatalf("matched row = %+v, want quota fields joined by auth index", items[0].ConnectedAccount)
	}
	if !items[1].Disabled || items[1].Kind != connectedInventoryKindAuth {
		t.Fatalf("disabled inventory row = %+v, want disabled auth kind", items[1])
	}
	if items[2].Pseudonym != "acct-orphan" {
		t.Fatalf("orphan quota row = %+v, want kept", items[2].ConnectedAccount)
	}
}

func TestOAuthAliasRegistrationAndUnresolvedTarget(t *testing.T) {
	inventory := cpa.ConnectedInventory{
		Auths: []cpa.InventoryAuth{{ID: "one", Provider: "claude", Models: []string{"low", "high"}}},
		OAuthAliases: []cpa.InventoryOAuthAlias{
			{Channel: "claude", Alias: "low", Name: "sonnet"},
			{Channel: "claude", Alias: "high"},
			{Channel: "claude", Alias: "med", Name: "other"},
		},
	}
	snapshot := buildTestConnectedSnapshot(inventory, "")
	low := tierBackendsFor(t, snapshot, "low")
	high := tierBackendsFor(t, snapshot, "high")
	if len(low) != 1 || low[0].Model != "sonnet" || len(high) != 1 || high[0].Model != "" {
		t.Fatalf("unexpected registered alias shares: %+v", snapshot.tiers)
	}
	med := tierBackendsFor(t, snapshot, "med")
	if len(med) != 1 || med[0].State != connectedBackendUnavailable || med[0].Reason != connectedReasonNotRegistered || med[0].Share != 0 {
		t.Fatalf("med = %+v, want the unregistered target listed", med)
	}
}

func TestRegisteredAliasWithoutMappingIsUnresolved(t *testing.T) {
	inventory := cpa.ConnectedInventory{Auths: []cpa.InventoryAuth{{ID: "id-one", Provider: "claude", Models: []string{"low", "devin/model-s"}}}}
	low := tierBackendsFor(t, buildTestConnectedSnapshot(inventory, ""), "low")
	if len(low) != 1 || low[0].Model != "" {
		t.Fatalf("low = %+v", low)
	}
}

func TestInventoryLabelsRejectPrivateAndUnsafeValues(t *testing.T) {
	inventory := cpa.ConnectedInventory{Auths: []cpa.InventoryAuth{{ID: "private-name", AuthIndex: "private-index", Name: "credential.json", Provider: "https://bad.example", Status: "error leaked", Models: []string{"private-name", "sk-secret", "user@example.com", "/etc/passwd", "org/model(medium)"}}}}
	snapshot := buildTestConnectedSnapshot(inventory, "https://secret")
	entry := snapshot.entries[0]
	if entry.Provider == "https://bad.example" || entry.Status != "unknown" || snapshot.routingStrategy != "unknown" || len(entry.Models) != 1 || entry.Models[0] != "org/model(medium)" {
		t.Fatalf("unsafe projection: %+v", snapshot)
	}
}

func TestIncompleteModelsOmitShares(t *testing.T) {
	snapshot := buildTestConnectedSnapshot(cpa.ConnectedInventory{ModelsIncomplete: true}, "")
	if snapshot.tiers != nil || !snapshot.modelsIncomplete {
		t.Fatalf("snapshot = %+v", snapshot)
	}
}

func TestIncompleteInventoryRetainsCompleteSnapshot(t *testing.T) {
	cache := newTestAccountsCache(t)
	complete := connectedInventorySnapshot{fetchedAt: time.Now().Add(-2 * time.Minute), entries: []connectedInventoryEntry{{Provider: "original"}}}
	partial := connectedInventorySnapshot{fetchedAt: time.Now(), modelsIncomplete: true, entries: []connectedInventoryEntry{{Provider: "partial"}}}
	cache.replaceInventoryIfComplete(complete)
	cache.replaceInventoryIfComplete(partial)
	state := cache.currentInventory()
	if state.lastAttemptComplete || !state.stale || state.snapshot.entries[0].Provider != "original" {
		t.Fatalf("state = %+v, snapshot = %+v", state, state.snapshot)
	}
	cold := newTestAccountsCache(t)
	cold.replaceInventoryIfComplete(partial)
	if state := cold.currentInventory(); state.snapshot == nil || state.lastAttemptComplete {
		t.Fatalf("cold state = %+v", state)
	}
}

func TestDuplicateJoinIndicesRemainUnjoined(t *testing.T) {
	for _, tc := range []struct {
		name    string
		entries []connectedInventoryEntry
		quotas  []coworkerupstream.ConnectedAccount
		count   int
	}{
		{"quotas", []connectedInventoryEntry{{Kind: connectedInventoryKindAuth, AuthIndex: "x", Pseudonym: "inventory"}}, []coworkerupstream.ConnectedAccount{{JoinAuthIndex: "x", Pseudonym: "quota1"}, {JoinAuthIndex: "x", Pseudonym: "quota2"}}, 3},
		{"inventory", []connectedInventoryEntry{{Kind: connectedInventoryKindAuth, AuthIndex: "x", Pseudonym: "inventory1"}, {Kind: connectedInventoryKindAuth, AuthIndex: "x", Pseudonym: "inventory2"}}, []coworkerupstream.ConnectedAccount{{JoinAuthIndex: "x", Pseudonym: "quota"}}, 3},
	} {
		t.Run(tc.name, func(t *testing.T) {
			items, ambiguous := composeTestConnectedAccounts(tc.quotas, &connectedInventorySnapshot{entries: tc.entries})
			if !ambiguous || len(items) != tc.count || items[0].Pseudonym != tc.entries[0].Pseudonym {
				t.Fatalf("items=%+v ambiguous=%v", items, ambiguous)
			}
		})
	}
}

func TestConnectedResponseReportsStaleInventoryAndAmbiguousJoin(t *testing.T) {
	cache := newTestAccountsCache(t)
	cache.replaceIfComplete(coworkerupstream.ConnectedAccountsPage{FetchedAt: time.Now(), Items: []coworkerupstream.ConnectedAccount{{JoinAuthIndex: "x"}, {JoinAuthIndex: "x"}}})
	cache.replaceInventoryIfComplete(connectedInventorySnapshot{fetchedAt: time.Now().Add(-2 * time.Minute), entries: []connectedInventoryEntry{{Kind: connectedInventoryKindAuth, AuthIndex: "x"}}, strategyIncomplete: true, routingStrategy: "unknown"})
	response := httptest.NewRecorder()
	ctx, _ := gin.CreateTestContext(response)
	ctx.Request = httptest.NewRequest(http.MethodGet, "/api/v1/coworker/connected-accounts", nil)
	coworkerConnectedAccounts(cache)(ctx)
	var body map[string]any
	if err := json.Unmarshal(response.Body.Bytes(), &body); err != nil {
		t.Fatal(err)
	}
	if body["stale"] != true || body["incomplete"] != true || body["join_incomplete"] != true || body["routing_strategy_incomplete"] != true || body["routing_strategy"] != "unknown" {
		t.Fatalf("body = %+v", body)
	}
}

func TestFailedStrategyKeepsPriorValueWithoutDiscardingCards(t *testing.T) {
	cache := newTestAccountsCache(t)
	cache.replaceInventoryIfComplete(connectedInventorySnapshot{routingStrategy: "cpa-native"})
	cache.replaceInventoryIfComplete(connectedInventorySnapshot{routingStrategy: "unknown", strategyIncomplete: true, entries: []connectedInventoryEntry{{Provider: "new"}}})
	state := cache.currentInventory()
	if !state.lastAttemptComplete || !state.snapshot.strategyIncomplete || state.snapshot.routingStrategy != "cpa-native" || state.snapshot.entries[0].Provider != "new" {
		t.Fatalf("state=%+v snapshot=%+v", state, state.snapshot)
	}
}

func TestUniqueProviderQuotaJoinKeepsInventoryIdentity(t *testing.T) {
	snapshot := connectedInventorySnapshot{entries: []connectedInventoryEntry{{Kind: connectedInventoryKindAIProvider, Provider: "openai-compatibility/acct-123", Pseudonym: "inventory", AuthIndex: "index", Models: []string{"model"}}}}
	quotas := []coworkerupstream.ConnectedAccount{{Pseudonym: "quota", Provider: "private-name", JoinAuthIndex: "index", Windows: []coworkerupstream.ConnectedQuotaWindow{{ID: "window"}}}}
	items, ambiguous := composeTestConnectedAccounts(quotas, &snapshot)
	if ambiguous || len(items) != 1 || items[0].Provider != snapshot.entries[0].Provider || items[0].Kind != connectedInventoryKindAIProvider || len(items[0].Windows) != 1 || items[0].Pseudonym != "quota" {
		t.Fatalf("items=%+v ambiguous=%v", items, ambiguous)
	}
}

func TestQuotaOnlyProviderDoesNotExposePrivateName(t *testing.T) {
	quotas := []coworkerupstream.ConnectedAccount{{Provider: "private-name"}, {Provider: "gemini"}}
	for _, snapshot := range []*connectedInventorySnapshot{nil, {}} {
		items, ambiguous := composeTestConnectedAccounts(quotas, snapshot)
		if ambiguous || len(items) != 2 || items[0].Provider == "private-name" || items[1].Provider != "gemini" {
			t.Fatalf("items=%+v ambiguous=%v", items, ambiguous)
		}
	}
}

func TestBackendsMadeIdenticalByLabelProtectionMerge(t *testing.T) {
	inventory := weightedInventory(cpa.InventoryProviderGroup{
		Type: connectedOpenAICompatibilityType,
		Models: []cpa.InventoryModelAlias{
			{Name: "a@example.com", Alias: "low"},
			{Name: "b@example.com", Alias: "low"},
		},
		Keys: []cpa.InventoryProviderKey{{AuthIndex: "k1"}},
	})

	backends := tierBackendsFor(t, buildTestConnectedSnapshot(inventory, connectedRoutingStrategyCPANative), "low")

	if len(backends) != 1 || backends[0].Model != "" || backends[0].Share != 1 || backends[0].Accounts != 1 {
		t.Fatalf("backends = %+v, want one merged row", backends)
	}
}

func newTestAccountsCache(t *testing.T) *ConnectedAccountsCache {
	t.Helper()
	return NewConnectedAccountsCache(time.Minute).WithPseudonymizer(testConnectedPseudonyms).WithAccountNames(newTestAccountNames(t))
}

func TestConnectedCardsAndBackendsCarryAccountNames(t *testing.T) {
	cache := newTestAccountsCache(t)
	inventory := cpa.ConnectedInventory{
		Auths: []cpa.InventoryAuth{
			{ID: "codex", AuthIndex: "codex-1", Provider: "codex", Models: []string{"low"}},
			{ID: "claude", AuthIndex: "claude-1", Provider: "claude"},
		},
		ProviderGroups: []cpa.InventoryProviderGroup{{
			Type: connectedOpenAICompatibilityType, Name: "private-group", Models: []cpa.InventoryModelAlias{{Name: "model-x", Alias: "low"}},
			Keys: []cpa.InventoryProviderKey{{AuthIndex: "compat-1"}, {AuthIndex: "compat-2"}},
		}},
		FetchedAt: time.Now(),
	}
	if err := refreshConnectedInventoryOnce(context.Background(), labelLeakSource(inventory), nil, cache); err != nil {
		t.Fatalf("refresh inventory: %v", err)
	}
	response := httptest.NewRecorder()
	ctx, _ := gin.CreateTestContext(response)
	ctx.Request = httptest.NewRequest(http.MethodGet, "/", nil)
	coworkerConnectedAccounts(cache)(ctx)
	var body struct {
		Items []struct {
			Pseudonym string `json:"pseudonym"`
		} `json:"items"`
		Tiers []connectedRoutedTier `json:"tiers"`
	}
	if err := json.Unmarshal(response.Body.Bytes(), &body); err != nil {
		t.Fatal(err)
	}
	var titles []string
	for _, item := range body.Items {
		titles = append(titles, item.Pseudonym)
	}
	if want := "Claude 1|Codex 1|OpenAI-compatible 1|OpenAI-compatible 2"; strings.Join(titles, "|") != want {
		t.Fatalf("cards = %v, want %s", titles, want)
	}
	labels := map[string]bool{}
	for _, backend := range body.Tiers[0].Backends {
		labels[backend.Label] = true
	}
	if !labels["Codex"] || !labels["OpenAI-compatible 1, OpenAI-compatible 2"] {
		t.Fatalf("low tier labels = %v", labels)
	}
}
