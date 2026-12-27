package api

import (
	"sort"
	"strconv"
	"strings"
	"time"

	"cpa-usage-keeper/internal/coworkerupstream"
	"cpa-usage-keeper/internal/cpa"
)

const (
	connectedInventoryKindAuth       = "auth"
	connectedInventoryKindAIProvider = "ai_provider"

	connectedRoutingStrategyCPANative = "cpa-native"
	connectedCPAWeightedRoundRobin    = "weighted-round-robin"
	connectedOpenAICompatibilityType  = "openai-compatibility"
)

// connectedTierAliases are the only aliases that form tier charts; effort-suffix
// aliases do not match and therefore never contribute to a tier.
var connectedTierAliases = []string{"low", "med", "high", "xhigh"}

// connectedInventoryEntry is one inventory row before quota join. Auth index is
// retained only for the server-side join and never serialized.
type connectedInventoryEntry struct {
	Kind      string
	Pseudonym string
	AuthIndex string
	Provider  string
	Status    string
	Disabled  bool
	Models    []string
}

// connectedInventorySnapshot is the complete, derived inventory state stored by
// the cache. Tiers is nil whenever configured shares cannot be determined.
type connectedInventorySnapshot struct {
	entries            []connectedInventoryEntry
	tiers              []connectedRoutedTier
	routingStrategy    string
	cpaStrategy        string
	fetchedAt          time.Time
	modelsIncomplete   bool
	strategyIncomplete bool
	// modelGuard applies this inventory's names to models from other sources.
	modelGuard connectedModelGuard
}

// buildConnectedInventorySnapshot derives inventory rows and configured tier
// shares. routingStrategy is the Credit Manager strategy ("" when unknown).
func buildConnectedInventorySnapshot(inventory cpa.ConnectedInventory, routingStrategy string, pseudonyms *coworkerupstream.Pseudonymizer) connectedInventorySnapshot {
	snapshot := connectedInventorySnapshot{
		routingStrategy:  routingStrategy,
		cpaStrategy:      inventory.CPAStrategy,
		fetchedAt:        inventory.FetchedAt,
		modelsIncomplete: inventory.ModelsIncomplete,
	}
	for _, auth := range inventory.Auths {
		snapshot.entries = append(snapshot.entries, connectedInventoryEntry{
			Kind:      connectedInventoryKindAuth,
			Pseudonym: pseudonyms.Account(auth.ID, auth.AuthIndex),
			AuthIndex: auth.AuthIndex,
			Provider:  auth.Provider,
			Status:    auth.Status,
			Disabled:  auth.Disabled,
			Models:    authDisplayModels(auth, inventory.OAuthAliases),
		})
	}
	labels := keyedProviderGroupLabels(inventory.ProviderGroups, pseudonyms)
	for index, group := range inventory.ProviderGroups {
		status := "active"
		if group.Disabled {
			status = "disabled"
		}
		models := providerGroupDisplayModels(group.Models)
		if len(group.Keys) == 0 {
			identity := group.AuthIndex
			if identity == "" {
				identity = groupFallbackIdentity(group, index, -1)
			}
			snapshot.entries = append(snapshot.entries, connectedInventoryEntry{
				Kind:      connectedInventoryKindAIProvider,
				Pseudonym: pseudonyms.Label("provider-group", labels[index]+"\x00"+identity),
				AuthIndex: group.AuthIndex,
				Provider:  labels[index],
				Status:    status,
				Disabled:  group.Disabled,
				Models:    models,
			})
			continue
		}
		for keyIndex, key := range group.Keys {
			identity := key.AuthIndex
			if identity == "" {
				identity = groupFallbackIdentity(group, index, keyIndex)
			}
			snapshot.entries = append(snapshot.entries, connectedInventoryEntry{
				Kind:      connectedInventoryKindAIProvider,
				Pseudonym: pseudonyms.Label("provider-key", group.Type+"\x00"+identity),
				AuthIndex: key.AuthIndex,
				Provider:  labels[index],
				Status:    status,
				Disabled:  group.Disabled,
				Models:    models,
			})
		}
	}
	if !inventory.ModelsIncomplete {
		snapshot.tiers = computeRoutedTiers(inventory)
	}
	protectInventoryLabels(&snapshot, inventory, pseudonyms)
	return snapshot
}

// inventoryAccountRefs lists the accounts of an inventory in its own order.
func inventoryAccountRefs(inventory cpa.ConnectedInventory) []CoworkerAccountRef {
	var refs []CoworkerAccountRef
	for _, auth := range inventory.Auths {
		refs = append(refs, CoworkerAccountRef{AuthIndex: auth.AuthIndex, Provider: auth.Provider})
	}
	for _, group := range inventory.ProviderGroups {
		if len(group.Keys) == 0 {
			refs = append(refs, CoworkerAccountRef{AuthIndex: group.AuthIndex, Provider: group.Type})
			continue
		}
		for _, key := range group.Keys {
			refs = append(refs, CoworkerAccountRef{AuthIndex: key.AuthIndex, Provider: group.Type})
		}
	}
	return refs
}

// labelRoutedBackends names each backend from the logins and keys behind it.
func labelRoutedBackends(tiers []connectedRoutedTier, names *CoworkerAccountNames) {
	for i := range tiers {
		for j := range tiers[i].Backends {
			backend := &tiers[i].Backends[j]
			var authIndexes []string
			for identity := range backend.identities {
				if authIndex, ok := strings.CutPrefix(identity, "index:"); ok {
					authIndexes = append(authIndexes, authIndex)
				}
			}
			backend.Label = names.BackendLabel(backend.Provider, authIndexes)
		}
	}
}

func authDisplayModels(auth cpa.InventoryAuth, aliases []cpa.InventoryOAuthAlias) []string {
	registered := make(map[string]struct{}, len(auth.Models))
	for _, model := range auth.Models {
		registered[model] = struct{}{}
	}
	targetByAlias := make(map[string]string)
	for _, alias := range aliases {
		if alias.Channel != auth.Provider || alias.Alias == "" || alias.Name == "" {
			continue
		}
		if _, ok := registered[alias.Alias]; !ok {
			continue
		}
		if _, exists := targetByAlias[alias.Alias]; exists {
			continue
		}
		targetByAlias[alias.Alias] = alias.Name
	}
	display := make([]string, 0, len(auth.Models)+len(targetByAlias))
	for _, model := range auth.Models {
		if target, ok := targetByAlias[model]; ok {
			display = append(display, model+" → "+target)
			continue
		}
		display = append(display, model)
	}
	extra := make([]string, 0)
	for alias, target := range targetByAlias {
		if _, isRegistered := registered[alias]; isRegistered {
			continue
		}
		extra = append(extra, alias+" → "+target)
	}
	sort.Strings(extra)
	return dedupeStrings(append(display, extra...))
}

func providerGroupDisplayModels(models []cpa.InventoryModelAlias) []string {
	display := make([]string, 0, len(models))
	for _, model := range models {
		switch {
		case model.Alias != "" && model.Name != "":
			display = append(display, model.Alias+" → "+model.Name)
		case model.Name != "":
			display = append(display, model.Name)
		}
	}
	return dedupeStrings(display)
}

func dedupeStrings(values []string) []string {
	seen := make(map[string]struct{}, len(values))
	out := make([]string, 0, len(values))
	for _, value := range values {
		if _, duplicate := seen[value]; duplicate {
			continue
		}
		seen[value] = struct{}{}
		out = append(out, value)
	}
	return out
}

type groupMember struct {
	identity string
	weight   *int
}

func groupFallbackIdentity(group cpa.InventoryProviderGroup, groupIndex, keyIndex int) string {
	return "group:" + group.Type + ":" + strconv.Itoa(groupIndex) + ":key:" + strconv.Itoa(keyIndex)
}

func groupMembers(group cpa.InventoryProviderGroup, groupIndex int) []groupMember {
	if len(group.Keys) == 0 {
		return []groupMember{{identity: credentialKey(group.AuthIndex, groupFallbackIdentity(group, groupIndex, -1))}}
	}
	members := make([]groupMember, 0, len(group.Keys))
	for keyIndex, key := range group.Keys {
		members = append(members, groupMember{identity: credentialKey(key.AuthIndex, groupFallbackIdentity(group, groupIndex, keyIndex)), weight: key.Weight})
	}
	return members
}

// providerGroupLabels names each group for the tier computation. The label is
// internal only: it carries the raw identity, so it is never returned to a browser.
// keyedProviderGroupLabels is the browser-facing form.
func providerGroupLabels(groups []cpa.InventoryProviderGroup) []string {
	return groupLabels(groups, func(_ cpa.InventoryProviderGroup, identity string) string {
		return identity
	})
}

// keyedProviderGroupLabels is the browser-facing group name: an openai-compatible
// group is named by a keyed pseudonym of its configured name and identity.
func keyedProviderGroupLabels(groups []cpa.InventoryProviderGroup, pseudonyms *coworkerupstream.Pseudonymizer) []string {
	return groupLabels(groups, func(group cpa.InventoryProviderGroup, identity string) string {
		return pseudonyms.Label("openai-compatibility", group.Type+"\x00"+identity)
	})
}

func groupLabels(groups []cpa.InventoryProviderGroup, compatibilityIdentity func(cpa.InventoryProviderGroup, string) string) []string {
	labels := make([]string, len(groups))
	for index, group := range groups {
		if group.Type != connectedOpenAICompatibilityType {
			labels[index] = group.Type
			continue
		}
		identity := group.AuthIndex
		if identity == "" {
			keys := make([]string, 0, len(group.Keys))
			for _, key := range group.Keys {
				if key.AuthIndex != "" {
					keys = append(keys, key.AuthIndex)
				}
			}
			sort.Strings(keys)
			identity = strings.Join(keys, "\x00")
		}
		if identity == "" {
			identity = groupFallbackIdentity(group, index, -1)
		}
		labels[index] = connectedOpenAICompatibilityType + "/" + compatibilityIdentity(group, identity)
	}
	return labels
}

func tierAliasMatches(value, alias string) bool {
	return strings.ToLower(strings.TrimSpace(value)) == alias
}

func weightOrDefault(weight *int) float64 {
	if weight == nil {
		return 1
	}
	return float64(*weight)
}

func priorityOrZero(priority *int) int {
	if priority == nil {
		return 0
	}
	return *priority
}

func credentialKey(authIndex, authID string) string {
	if authIndex != "" {
		return "index:" + authIndex
	}
	return "id:" + authID
}

func protectInventoryLabels(snapshot *connectedInventorySnapshot, inventory cpa.ConnectedInventory, pseudonyms *coworkerupstream.Pseudonymizer) {
	keyed := keyedProviderGroupLabels(inventory.ProviderGroups, pseudonyms)
	keyedLabels := make(map[string]bool, len(keyed))
	for _, label := range keyed {
		keyedLabels[label] = true
	}
	// Only this snapshot's keyed group labels and the quota allow list pass unchanged;
	// any other name, including a login or group name, is replaced by a keyed label.
	provider := func(value string) string {
		if _, allowed := coworkerQuotaProviderTypes[value]; allowed || keyedLabels[value] {
			return value
		}
		return pseudonyms.Label("provider", value)
	}
	snapshot.modelGuard = newConnectedModelGuard(inventory)
	for index := range snapshot.entries {
		entry := &snapshot.entries[index]
		entry.Provider = provider(entry.Provider)
		switch entry.Status {
		case "active", "disabled", "ok", "error", "unavailable", "pending":
		default:
			entry.Status = "unknown"
		}
		models := make([]string, 0, len(entry.Models))
		for _, model := range entry.Models {
			parts := strings.Split(model, " → ")
			for i := range parts {
				parts[i] = snapshot.modelGuard.safeModel(parts[i])
			}
			if parts[0] == "" {
				continue
			}
			if len(parts) == 2 && parts[1] == "" {
				models = append(models, parts[0])
				continue
			}
			models = append(models, strings.Join(parts, " → "))
		}
		entry.Models = models
	}
	// Tier backends name openai-compatible groups by the internal label; map it to the keyed name first.
	keyedByInternal := make(map[string]string)
	internal := providerGroupLabels(inventory.ProviderGroups)
	for index := range internal {
		if internal[index] != keyed[index] {
			keyedByInternal[internal[index]] = keyed[index]
		}
	}
	for i := range snapshot.tiers {
		for j := range snapshot.tiers[i].Backends {
			backend := &snapshot.tiers[i].Backends[j]
			name := backend.Provider
			if mapped, ok := keyedByInternal[name]; ok {
				name = mapped
			}
			backend.Provider = provider(name)
			backend.Model = snapshot.modelGuard.safeModel(backend.Model)
		}
		snapshot.tiers[i].Backends = mergeRoutedBackends(snapshot.tiers[i].Backends)
	}
	snapshot.routingStrategy = safeConnectedStrategy(snapshot.routingStrategy)
	snapshot.cpaStrategy = safeConnectedStrategy(snapshot.cpaStrategy)
}

func safeConnectedStrategy(value string) string {
	switch value {
	case "", "cpa-native", "weighted-round-robin", "round-robin", "fill-first", "random":
		return value
	default:
		return "unknown"
	}
}

func safeInventoryToken(value string) bool {
	if len(value) == 0 || len(value) > 128 || strings.Contains(value, "..") || strings.HasPrefix(value, "/") || strings.HasSuffix(value, "/") {
		return false
	}
	lower := strings.ToLower(value)
	for _, prefix := range []string{"sk-", "sk_", "tk-", "bearer", "api-key", "apikey", "http:", "https:"} {
		if strings.HasPrefix(lower, prefix) {
			return false
		}
	}
	for _, suffix := range []string{".json", ".yaml", ".yml", ".pem", ".key", ".txt", ".env"} {
		if strings.HasSuffix(lower, suffix) {
			return false
		}
	}
	for _, char := range value {
		if (char >= 'a' && char <= 'z') || (char >= 'A' && char <= 'Z') || (char >= '0' && char <= '9') || strings.ContainsRune("._-:/()", char) {
			continue
		}
		return false
	}
	return true
}
