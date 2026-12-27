package api

import (
	"math"
	"sort"
	"strings"

	"cpa-usage-keeper/internal/cpa"
)

type connectedBackendState string

const (
	connectedBackendActive      connectedBackendState = "active"
	connectedBackendStandby     connectedBackendState = "standby"
	connectedBackendUnavailable connectedBackendState = "unavailable"
)

type connectedBackendReason string

const (
	connectedReasonNoLogin       connectedBackendReason = "no_login"
	connectedReasonDisabled      connectedBackendReason = "disabled"
	connectedReasonNotRegistered connectedBackendReason = "not_registered"
	connectedReasonZeroWeight    connectedBackendReason = "zero_weight"
	// connectedReasonShadowed marks a later target for an alias that CPA
	// resolves to an earlier one.
	connectedReasonShadowed connectedBackendReason = "shadowed"
)

// connectedReasonRank orders reasons by how fixable the cause is; the highest
// rank describes a row that several unavailable sources map to.
var connectedReasonRank = map[connectedBackendReason]int{
	connectedReasonShadowed:      1,
	connectedReasonNoLogin:       2,
	connectedReasonDisabled:      3,
	connectedReasonZeroWeight:    4,
	connectedReasonNotRegistered: 5,
}

// connectedRoutedBackend is one configured target of a tier. Only active rows
// carry a share: CPA cannot route to the others right now. Accounts counts the
// usable logins or keys of an active or standby row, and all logins or keys
// behind an unavailable row.
type connectedRoutedBackend struct {
	Provider string                 `json:"provider"`
	Label    string                 `json:"label"`
	Model    string                 `json:"model"`
	Share    float64                `json:"share"`
	Standby  bool                   `json:"standby,omitempty"`
	State    connectedBackendState  `json:"state"`
	Reason   connectedBackendReason `json:"reason,omitempty"`
	Priority *int                   `json:"priority,omitempty"`
	Accounts int                    `json:"accounts"`
	// identities are credential keys. They stay unexported so they can never be
	// serialized, and let merged rows count a shared login once.
	identities map[string]struct{}
}

type connectedRoutedTier struct {
	Alias    string                   `json:"alias"`
	Backends []connectedRoutedBackend `json:"backends"`
}

type routedTargetKey struct{ provider, model string }

// routedTarget is one credential's eligible claim on a backend. Weight 0 lists
// a configured backend without giving it a share.
type routedTarget struct {
	key      routedTargetKey
	identity string
	weight   float64
	priority int
}

type routedOutage struct {
	reason     connectedBackendReason
	priority   *int
	identities map[string]struct{}
}

// routedClaim identifies one credential's claim on one target at one priority.
// The same credential under another target or priority is a separate route.
type routedClaim struct {
	identity string
	target   routedTargetKey
	priority int
}

type routedTierBuilder struct {
	targets []routedTarget
	outages map[routedTargetKey]*routedOutage
	counted map[routedClaim]struct{}
}

// computeRoutedTiers starts from configuration, so a backend CPA cannot route to
// is listed with its reason instead of disappearing with its registered models.
func computeRoutedTiers(inventory cpa.ConnectedInventory) []connectedRoutedTier {
	tiers := make([]connectedRoutedTier, 0, len(connectedTierAliases))
	for _, alias := range connectedTierAliases {
		builder := &routedTierBuilder{outages: map[routedTargetKey]*routedOutage{}, counted: map[routedClaim]struct{}{}}
		builder.addOAuth(alias, inventory)
		builder.addProviderGroups(alias, inventory.ProviderGroups)
		tiers = append(tiers, connectedRoutedTier{Alias: alias, Backends: builder.backends()})
	}
	return tiers
}

// addOAuth follows CPA's alias table: per channel and ignoring case, the first
// entry with a name that differs from its alias wins (CLIProxyAPI
// SanitizeOAuthModelAlias and CompileOAuthModelAliasTable).
func (b *routedTierBuilder) addOAuth(alias string, inventory cpa.ConnectedInventory) {
	configured := make(map[string][]cpa.InventoryOAuthAlias)
	for _, entry := range inventory.OAuthAliases {
		if tierAliasMatches(entry.Alias, alias) {
			channel := strings.ToLower(strings.TrimSpace(entry.Channel))
			configured[channel] = append(configured[channel], entry)
		}
	}
	logins := make(map[string][]cpa.InventoryAuth)
	for _, auth := range inventory.Auths {
		channel := strings.ToLower(strings.TrimSpace(auth.Provider))
		logins[channel] = append(logins[channel], auth)
		if _, ok := configured[channel]; ok {
			continue
		}
		// A login can register the alias with no configured target (per-login
		// override or a native model), which leaves the upstream model unknown.
		identity := credentialKey(auth.AuthIndex, auth.ID)
		outage := loginOutageReason(alias, auth)
		if outage == "" {
			b.addEligible(auth.Provider, nil, identity, weightOrDefault(auth.Weight), priorityOrZero(auth.Priority))
			continue
		}
		if registersAlias(alias, auth) {
			priority := priorityOrZero(auth.Priority)
			b.addOutage(auth.Provider, []string{""}, outage, &priority, []string{identity})
		}
	}
	for channel, entries := range configured {
		names := make([]string, 0, len(entries))
		winner := -1
		for index, entry := range entries {
			names = append(names, entry.Name)
			if winner < 0 && entry.Name != "" && entry.Name != entry.Alias {
				winner = index
			}
		}
		b.addChannel(alias, channel, targetNames(names, winner), logins[channel])
	}
}

// routedNames is what one alias resolves to: the target CPA uses and the
// configured targets it never reaches.
type routedNames struct {
	used     []string
	shadowed []string
}

// targetNames picks names[winner]; with no usable entry the first one is shown.
func targetNames(names []string, winner int) routedNames {
	winner = max(winner, 0)
	result := routedNames{used: []string{names[winner]}}
	for _, name := range foldDedupe(names) {
		if name != "" && !strings.EqualFold(name, names[winner]) {
			result.shadowed = append(result.shadowed, name)
		}
	}
	return result
}

func foldDedupe(values []string) []string {
	seen := make(map[string]struct{}, len(values))
	out := make([]string, 0, len(values))
	for _, value := range values {
		if _, duplicate := seen[strings.ToLower(value)]; !duplicate {
			seen[strings.ToLower(value)] = struct{}{}
			out = append(out, value)
		}
	}
	return out
}

func (b *routedTierBuilder) addChannel(alias, channel string, names routedNames, logins []cpa.InventoryAuth) {
	eligible := false
	var reason connectedBackendReason
	var priority *int
	identities := make([]string, 0, len(logins))
	for _, auth := range logins {
		identity := credentialKey(auth.AuthIndex, auth.ID)
		identities = append(identities, identity)
		level := priorityOrZero(auth.Priority)
		priority = higherPriority(priority, &level)
		outage := loginOutageReason(alias, auth)
		if outage == "" {
			eligible = true
			b.addEligible(channel, names.used, identity, weightOrDefault(auth.Weight), level)
			continue
		}
		if connectedReasonRank[outage] > connectedReasonRank[reason] {
			reason = outage
		}
	}
	if len(logins) == 0 {
		reason = connectedReasonNoLogin
	}
	if !eligible {
		b.addOutage(channel, names.used, reason, priority, identities)
	}
	b.addOutage(channel, names.shadowed, connectedReasonShadowed, priority, identities)
}

// loginOutageReason is empty for an eligible login. Disabled is checked first
// because CPA unregisters the models of a disabled login.
func loginOutageReason(alias string, auth cpa.InventoryAuth) connectedBackendReason {
	if auth.Disabled {
		return connectedReasonDisabled
	}
	if !registersAlias(alias, auth) {
		return connectedReasonNotRegistered
	}
	// Applies under every CPA strategy: shares are defined by weights, and
	// the page warns when the strategy is not weighted.
	if weightOrDefault(auth.Weight) <= 0 {
		return connectedReasonZeroWeight
	}
	return ""
}

// registersAlias matches models the way CPA matches requested names: ignoring
// case and surrounding space.
func registersAlias(alias string, auth cpa.InventoryAuth) bool {
	for _, model := range auth.Models {
		if tierAliasMatches(model, alias) {
			return true
		}
	}
	return false
}

// addProviderGroups evaluates every key with its own settings, merged over the
// group's the way CPA's ExpandV8Groups does. OpenAI-compatible groups have no
// key overrides, rotate all targets of an alias, and ignore excluded models;
// other key types resolve an alias to its first named model.
func (b *routedTierBuilder) addProviderGroups(alias string, groups []cpa.InventoryProviderGroup) {
	labels := providerGroupLabels(groups)
	for index, group := range groups {
		rotates := group.Type == connectedOpenAICompatibilityType
		// A group with neither keys nor an auth index has no credential in CPA, so
		// nothing can route through it unless it is OpenAI-compatible.
		noCredential := !rotates && len(group.Keys) == 0 && group.AuthIndex == ""
		for position, member := range groupMembers(group, index) {
			models, excluded, level := group.Models, group.ExcludedModels, priorityOrZero(group.Priority)
			if rotates {
				excluded = nil
			} else if position < len(group.Keys) {
				key := group.Keys[position]
				if key.Models != nil {
					models = key.Models
				}
				if key.ExcludedModels != nil {
					excluded = key.ExcludedModels
				}
				if key.Priority != nil {
					level = *key.Priority
				}
			}
			names, ok := aliasedTargetNames(alias, models, rotates)
			if !ok {
				continue
			}
			weight := weightOrDefault(member.weight)
			identities := []string{member.identity}
			if noCredential {
				identities = nil
			}
			switch {
			case group.Disabled:
				b.addOutage(labels[index], names.used, connectedReasonDisabled, &level, identities)
			case modelExcluded(alias, excluded):
				b.addOutage(labels[index], names.used, connectedReasonNotRegistered, &level, identities)
			case weight <= 0:
				b.addOutage(labels[index], names.used, connectedReasonZeroWeight, &level, identities)
			case noCredential:
				b.addOutage(labels[index], names.used, connectedReasonNoLogin, &level, identities)
			default:
				b.addEligible(labels[index], names.used, member.identity, weight, level)
			}
			b.addOutage(labels[index], names.shadowed, connectedReasonShadowed, &level, identities)
		}
	}
}

// aliasedTargetNames reports false when no model entry carries the alias.
func aliasedTargetNames(alias string, models []cpa.InventoryModelAlias, rotates bool) (routedNames, bool) {
	var names []string
	winner := -1
	for _, model := range models {
		// An entry without an alias is published under its own name.
		if !tierAliasMatches(model.Alias, alias) && !(model.Alias == "" && tierAliasMatches(model.Name, alias)) {
			continue
		}
		if winner < 0 && model.Name != "" {
			winner = len(names)
		}
		names = append(names, model.Name)
	}
	switch {
	case len(names) == 0:
		return routedNames{}, false
	case rotates:
		return routedNames{used: foldDedupe(names)}, true
	default:
		return targetNames(names, winner), true
	}
}

// modelExcluded matches CPA's excluded-models patterns: case-insensitive, with
// "*" matching any run of characters.
func modelExcluded(model string, patterns []string) bool {
	model = strings.ToLower(model)
	for _, pattern := range patterns {
		parts := strings.Split(strings.ToLower(strings.TrimSpace(pattern)), "*")
		if len(parts) == 1 {
			if parts[0] == model {
				return true
			}
			continue
		}
		rest, ok := strings.CutPrefix(model, parts[0])
		if !ok {
			continue
		}
		for _, part := range parts[1 : len(parts)-1] {
			if _, rest, ok = strings.Cut(rest, part); !ok {
				break
			}
		}
		if ok && strings.HasSuffix(rest, parts[len(parts)-1]) {
			return true
		}
	}
	return false
}

// addEligible records one credential's claim. Its weight splits across the
// names, which are several only for a rotating credential. No name means the
// upstream model is unknown. A claim already recorded for the same target and
// priority counts once, so a credential listed twice does not gain weight.
func (b *routedTierBuilder) addEligible(provider string, names []string, identity string, weight float64, priority int) {
	if len(names) == 0 {
		names = []string{""}
	}
	for _, name := range names {
		key := routedTargetKey{provider: provider, model: name}
		share := weight / float64(len(names))
		claim := routedClaim{identity: identity, target: key, priority: priority}
		if _, duplicate := b.counted[claim]; duplicate {
			share = 0
		}
		b.counted[claim] = struct{}{}
		b.targets = append(b.targets, routedTarget{
			key: key, identity: identity, weight: share, priority: priority,
		})
	}
}

func (b *routedTierBuilder) addOutage(provider string, names []string, reason connectedBackendReason, priority *int, identities []string) {
	for _, name := range names {
		key := routedTargetKey{provider: provider, model: name}
		outage := b.outages[key]
		if outage == nil {
			outage = &routedOutage{identities: map[string]struct{}{}}
			b.outages[key] = outage
		}
		if connectedReasonRank[reason] > connectedReasonRank[outage.reason] {
			outage.reason = reason
		}
		outage.priority = higherPriority(outage.priority, priority)
		for _, identity := range identities {
			outage.identities[identity] = struct{}{}
		}
	}
}

func higherPriority(current, candidate *int) *int {
	if candidate == nil || (current != nil && *current >= *candidate) {
		return current
	}
	value := *candidate
	return &value
}

// backends merges claims by provider and model: active beats standby, and
// standby beats unavailable.
func (b *routedTierBuilder) backends() []connectedRoutedBackend {
	var top *int
	for _, target := range b.targets {
		if target.weight > 0 {
			top = higherPriority(top, &target.priority)
		}
	}
	type claim struct {
		weight     float64
		priority   *int
		active     bool
		identities map[string]struct{}
	}
	claims := make(map[routedTargetKey]*claim)
	total := 0.0
	for _, target := range b.targets {
		active := top == nil || target.priority >= *top
		row := claims[target.key]
		if row == nil || (active && !row.active) {
			row = &claim{active: active, identities: map[string]struct{}{}}
			claims[target.key] = row
		}
		if row.active != active {
			continue
		}
		row.identities[target.identity] = struct{}{}
		row.priority = higherPriority(row.priority, &target.priority)
		if active {
			row.weight += target.weight
			total += target.weight
		}
	}

	backends := make([]connectedRoutedBackend, 0, len(claims)+len(b.outages))
	for key, row := range claims {
		backend := connectedRoutedBackend{
			Provider: key.provider, Model: key.model, State: connectedBackendStandby, Standby: true,
			Priority: row.priority, Accounts: len(row.identities), identities: row.identities,
		}
		if row.active {
			backend.State, backend.Standby = connectedBackendActive, false
			if total > 0 {
				backend.Share = row.weight / total
			}
		}
		backends = append(backends, backend)
	}
	for key, outage := range b.outages {
		if _, routable := claims[key]; routable {
			continue
		}
		backends = append(backends, connectedRoutedBackend{
			Provider: key.provider, Model: key.model, State: connectedBackendUnavailable,
			Reason: outage.reason, Priority: outage.priority, Accounts: len(outage.identities), identities: outage.identities,
		})
	}
	sortRoutedBackends(backends)
	return backends
}

func sortRoutedBackends(backends []connectedRoutedBackend) {
	order := map[connectedBackendState]int{connectedBackendActive: 0, connectedBackendStandby: 1, connectedBackendUnavailable: 2}
	sort.Slice(backends, func(i, j int) bool {
		left, right := backends[i], backends[j]
		if left.State != right.State {
			return order[left.State] < order[right.State]
		}
		if left.Share != right.Share {
			return left.Share > right.Share
		}
		if left.Provider != right.Provider {
			return left.Provider < right.Provider
		}
		return left.Model < right.Model
	})
}

func unionIdentities(left, right map[string]struct{}) map[string]struct{} {
	union := make(map[string]struct{}, len(left)+len(right))
	for _, set := range []map[string]struct{}{left, right} {
		for identity := range set {
			union[identity] = struct{}{}
		}
	}
	return union
}

// mergeRoutedBackends joins rows that label protection made identical.
func mergeRoutedBackends(backends []connectedRoutedBackend) []connectedRoutedBackend {
	type rowKey struct {
		provider, model string
		state           connectedBackendState
		reason          connectedBackendReason
	}
	positions := make(map[rowKey]int, len(backends))
	merged := make([]connectedRoutedBackend, 0, len(backends))
	for _, backend := range backends {
		key := rowKey{backend.Provider, backend.Model, backend.State, backend.Reason}
		position, seen := positions[key]
		if !seen {
			positions[key] = len(merged)
			merged = append(merged, backend)
			continue
		}
		row := &merged[position]
		// Rounding can push a sum of fractions just above 1, which the page rejects.
		row.Share = math.Min(1, row.Share+backend.Share)
		row.identities = unionIdentities(row.identities, backend.identities)
		row.Accounts = len(row.identities)
		row.Priority = higherPriority(row.Priority, backend.Priority)
	}
	sortRoutedBackends(merged)
	return merged
}
