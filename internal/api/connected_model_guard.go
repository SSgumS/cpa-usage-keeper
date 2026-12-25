package api

import (
	"path"
	"strings"

	"cpa-usage-keeper/internal/cpa"
)

// connectedModelGuard decides which model names may reach a coworker. A model
// name can be qualified with an operator-chosen prefix, so the token check alone
// is not enough. All keys are lower-case. The zero value knows no inventory and
// therefore rejects every qualified name.
type connectedModelGuard struct {
	private map[string]bool
	groups  map[string]bool
	// known holds configured and registered models, the only qualified names returned.
	known map[string]bool
}

func newConnectedModelGuard(inventory cpa.ConnectedInventory) connectedModelGuard {
	guard := connectedModelGuard{private: map[string]bool{}, groups: map[string]bool{}, known: map[string]bool{}}
	add := func(set map[string]bool, values ...string) {
		for _, value := range values {
			if value != "" {
				set[strings.ToLower(value)] = true
			}
		}
	}
	for _, auth := range inventory.Auths {
		for _, value := range []string{auth.ID, auth.Name} {
			base := path.Base(value)
			if value != "" {
				add(guard.private, value, base, strings.TrimSuffix(base, path.Ext(base)))
			}
		}
		add(guard.private, auth.AuthIndex)
		add(guard.known, auth.Models...)
	}
	for _, group := range inventory.ProviderGroups {
		add(guard.groups, group.Name)
		add(guard.private, group.AuthIndex)
		for _, key := range group.Keys {
			add(guard.private, key.AuthIndex)
		}
		models := group.Models
		for _, key := range group.Keys {
			models = append(models[:len(models):len(models)], key.Models...)
		}
		for _, model := range models {
			add(guard.known, model.Name, model.Alias)
		}
	}
	for _, alias := range inventory.OAuthAliases {
		add(guard.known, alias.Name, alias.Alias)
	}
	return guard
}

// with returns a copy that also rejects the given values.
func (g connectedModelGuard) with(values []string) connectedModelGuard {
	private := make(map[string]bool, len(g.private)+len(values))
	for value := range g.private {
		private[value] = true
	}
	for _, value := range values {
		if value != "" {
			private[strings.ToLower(value)] = true
		}
	}
	g.private = private
	return g
}

func (g connectedModelGuard) blocked(value string) bool {
	lower := strings.ToLower(value)
	base, _, _ := strings.Cut(lower, "@")
	return g.private[lower] || g.groups[lower] || g.private[base] || g.groups[base]
}

// safeModelToken is safeInventoryToken that also accepts a Vertex version
// suffix. Only digits, "default" and "latest" may follow "@", none of which can
// be an email domain.
func safeModelToken(value string) bool {
	base, version, found := strings.Cut(value, "@")
	if found && version != "default" && version != "latest" && (version == "" || strings.Trim(version, "0123456789") != "") {
		return false
	}
	return safeInventoryToken(base)
}

// safeModel returns the model name to show, or "" when it could identify an
// account. A leading provider-group name is dropped and the rest is kept.
func (g connectedModelGuard) safeModel(model string) string {
	if g.blocked(model) {
		return ""
	}
	rest := g.trimGroupPrefix(model)
	if !safeModelToken(rest) || g.blocked(rest) {
		return ""
	}
	parts := strings.Split(rest, "/")
	for _, part := range parts {
		if !safeModelToken(part) || g.blocked(part) {
			return ""
		}
	}
	if len(parts) > 1 && !g.known[strings.ToLower(model)] && !g.known[strings.ToLower(rest)] {
		return ""
	}
	return rest
}

// trimGroupPrefix drops the longest leading group name, which may itself contain
// "/" or spaces.
func (g connectedModelGuard) trimGroupPrefix(model string) string {
	longest := 0
	for name := range g.groups {
		if len(name) > longest && len(model) > len(name) && model[len(name)] == '/' && strings.EqualFold(model[:len(name)], name) {
			longest = len(name)
		}
	}
	if longest == 0 {
		return model
	}
	return model[longest+1:]
}
