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

// connectedTierBackend is one configured target share for a tier. Standby
// targets sit below the highest eligible priority and carry share 0.
type connectedTierBackend struct {
	Provider string  `json:"provider"`
	Model    string  `json:"model"`
	Share    float64 `json:"share"`
	Standby  bool    `json:"standby,omitempty"`
}

type connectedTier struct {
	Alias    string                 `json:"alias"`
	Backends []connectedTierBackend `json:"backends"`
}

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
	tiers              []connectedTier
	routingStrategy    string
	cpaStrategy        string
	fetchedAt          time.Time
	modelsIncomplete   bool
	strategyIncomplete bool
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
		if tiers, ok := computeConnectedTiers(inventory); ok {
			snapshot.tiers = tiers
		}
	}
	protectInventoryLabels(&snapshot, inventory, pseudonyms)
	return snapshot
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

// tierTarget is one weighted candidate target for a single tier alias.
type tierTarget struct {
	provider string
	model    string
	weight   float64
	priority int
}

func computeConnectedTiers(inventory cpa.ConnectedInventory) ([]connectedTier, bool) {
	tiers := make([]connectedTier, 0, len(connectedTierAliases))
	for _, alias := range connectedTierAliases {
		targets, ok := tierTargetsForAlias(alias, inventory)
		if !ok {
			continue
		}
		tiers = append(tiers, connectedTier{Alias: alias, Backends: shareTierTargets(targets)})
	}
	return tiers, true
}

// tierTargetsForAlias collects eligible candidates. Each credential counts once
// per alias; an OpenAI-compatible credential's weight is split equally across
// its distinct rotated targets, and duplicate copies of a target are ignored.
func tierTargetsForAlias(alias string, inventory cpa.ConnectedInventory) ([]tierTarget, bool) {
	seen := make(map[string]struct{})
	var targets []tierTarget

	for _, auth := range inventory.Auths {
		if auth.Disabled {
			continue
		}
		names, ok := oauthTargetNames(alias, auth, inventory.OAuthAliases)
		if !ok {
			return nil, false
		}
		if len(names) == 0 {
			continue
		}
		if len(names) > 1 {
			names = []string{""}
		}
		weight := weightOrDefault(auth.Weight)
		if weight <= 0 {
			continue
		}
		credential := credentialKey(auth.AuthIndex, auth.ID)
		if _, duplicate := seen[credential]; duplicate {
			continue
		}
		seen[credential] = struct{}{}
		targets = append(targets, tierTarget{
			provider: auth.Provider, model: names[0], weight: weight, priority: priorityOrZero(auth.Priority),
		})
	}

	labels := providerGroupLabels(inventory.ProviderGroups)
	for index, group := range inventory.ProviderGroups {
		if group.Disabled {
			continue
		}
		names, ok := groupTargetNames(alias, group)
		if !ok {
			return nil, false
		}
		if len(names) == 0 {
			continue
		}
		if group.Type != connectedOpenAICompatibilityType && len(names) > 1 {
			names = []string{""}
		}
		for _, member := range groupMembers(group, index) {
			weight := weightOrDefault(member.weight)
			if weight <= 0 {
				continue
			}
			if _, duplicate := seen[member.identity]; duplicate {
				continue
			}
			seen[member.identity] = struct{}{}
			share := weight / float64(len(names))
			for _, name := range names {
				targets = append(targets, tierTarget{
					provider: labels[index], model: name, weight: share, priority: priorityOrZero(group.Priority),
				})
			}
		}
	}
	return targets, true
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

func oauthTargetNames(alias string, auth cpa.InventoryAuth, aliases []cpa.InventoryOAuthAlias) ([]string, bool) {
	registered := make(map[string]struct{}, len(auth.Models))
	for _, model := range auth.Models {
		registered[model] = struct{}{}
	}
	if _, ok := registered[alias]; !ok {
		return nil, true
	}
	var names []string
	for _, entry := range aliases {
		if entry.Channel != auth.Provider || !tierAliasMatches(entry.Alias, alias) {
			continue
		}
		names = append(names, entry.Name)
	}
	names = dedupeStrings(names)
	if len(names) != 1 {
		return []string{""}, true
	}
	return names, true
}

// groupTargetNames returns distinct upstream model names this group maps to the
// alias. An unnamed model entry for the alias makes the routing undeterminable.
func groupTargetNames(alias string, group cpa.InventoryProviderGroup) ([]string, bool) {
	var names []string
	for _, model := range group.Models {
		if !tierAliasMatches(model.Alias, alias) {
			continue
		}
		if model.Name == "" {
			return nil, false
		}
		names = append(names, model.Name)
	}
	return dedupeStrings(names), true
}

// shareTierTargets groups by provider and upstream model. Active shares are the
// weight fractions among the highest-priority targets; lower-priority groups
// are listed separately as standby with share 0.
func shareTierTargets(targets []tierTarget) []connectedTierBackend {
	if len(targets) == 0 {
		return []connectedTierBackend{}
	}
	maxPriority := targets[0].priority
	for _, target := range targets {
		if target.priority > maxPriority {
			maxPriority = target.priority
		}
	}
	type targetKey struct{ provider, model string }
	active := make(map[targetKey]float64)
	standby := make(map[targetKey]struct{})
	var totalActive float64
	for _, target := range targets {
		key := targetKey{provider: target.provider, model: target.model}
		if target.priority < maxPriority {
			standby[key] = struct{}{}
			continue
		}
		active[key] += target.weight
		totalActive += target.weight
	}

	backends := make([]connectedTierBackend, 0, len(active)+len(standby))
	for key, weight := range active {
		share := 0.0
		if totalActive > 0 {
			share = weight / totalActive
		}
		backends = append(backends, connectedTierBackend{Provider: key.provider, Model: key.model, Share: share})
	}
	sort.Slice(backends, func(i, j int) bool {
		if backends[i].Share != backends[j].Share {
			return backends[i].Share > backends[j].Share
		}
		return backendLess(backends[i], backends[j])
	})
	standbyBackends := make([]connectedTierBackend, 0, len(standby))
	for key := range standby {
		if _, activeToo := active[key]; activeToo {
			continue
		}
		standbyBackends = append(standbyBackends, connectedTierBackend{Provider: key.provider, Model: key.model, Share: 0, Standby: true})
	}
	sort.Slice(standbyBackends, func(i, j int) bool { return backendLess(standbyBackends[i], standbyBackends[j]) })
	return append(backends, standbyBackends...)
}

func backendLess(left, right connectedTierBackend) bool {
	if left.Provider != right.Provider {
		return left.Provider < right.Provider
	}
	return left.Model < right.Model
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
	private := make(map[string]bool)
	for _, auth := range inventory.Auths {
		for _, value := range []string{auth.ID, auth.AuthIndex, auth.Name} {
			if value != "" {
				private[strings.ToLower(value)] = true
			}
		}
	}
	for _, group := range inventory.ProviderGroups {
		if group.AuthIndex != "" {
			private[strings.ToLower(group.AuthIndex)] = true
		}
		for _, key := range group.Keys {
			if key.AuthIndex != "" {
				private[strings.ToLower(key.AuthIndex)] = true
			}
		}
	}
	safe := func(value string) string {
		if !safeInventoryToken(value) || private[strings.ToLower(value)] {
			return ""
		}
		for _, part := range strings.Split(value, "/") {
			if !safeInventoryToken(part) || private[strings.ToLower(part)] {
				return ""
			}
		}
		return value
	}
	provider := func(value string) string {
		if result := safe(value); result != "" {
			return result
		}
		return pseudonyms.Label("provider", value)
	}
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
				parts[i] = safe(parts[i])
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
	keyed := keyedProviderGroupLabels(inventory.ProviderGroups, pseudonyms)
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
			backend.Model = safe(backend.Model)
		}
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
