package cpa

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/sirupsen/logrus"
)

const (
	cpaManagementAPIKeyGroupsEndpoint     = "/v8/management/config/api-keys"
	cpaManagementOAuthModelAliasEndpoint  = "/v8/management/config/oauth/model-alias"
	cpaManagementRoutingStrategyEndpoint  = "/v8/management/config/routing/strategy"
	cpaManagementCredentialModelsEndpoint = "/v8/management/credentials/models"

	connectedInventoryPageSize     = 100
	connectedInventoryMaxPages     = 50
	connectedInventoryMaxAccounts  = 5000
	connectedInventoryModelWorkers = 4
)

// ConnectedInventory is the typed, allowlisted CPA inventory used by the
// connected-accounts view. Secrets (api-key values), names, emails, paths and
// raw errors are never decoded into these types.
type ConnectedInventory struct {
	Auths          []InventoryAuth
	ProviderGroups []InventoryProviderGroup
	OAuthAliases   []InventoryOAuthAlias
	// CPAStrategy is empty when CPA does not expose the routing strategy route.
	CPAStrategy      string
	ModelsIncomplete bool
	FetchedAt        time.Time
}

// InventoryAuth is one OAuth auth file. Name is kept only to query its models
// and is never exported past the API boundary.
type InventoryAuth struct {
	ID        string
	AuthIndex string
	Name      string
	Provider  string
	Status    string
	Disabled  bool
	Weight    *int
	Priority  *int
	Models    []string
}

// InventoryProviderGroup is one api-keys group of a provider type. Only the
// routing-relevant fields are kept; the group's api-key values are discarded.
type InventoryProviderGroup struct {
	Type           string
	Name           string
	Disabled       bool
	Priority       *int
	AuthIndex      string
	Models         []InventoryModelAlias
	Keys           []InventoryProviderKey
	ExcludedModels []string
}

type InventoryModelAlias struct {
	Name  string
	Alias string
}

// InventoryProviderKey is one key of a group. Priority, Models and
// ExcludedModels override the group's when not nil; an empty list overrides too.
type InventoryProviderKey struct {
	AuthIndex      string
	Weight         *int
	Priority       *int
	Models         []InventoryModelAlias
	ExcludedModels []string
}

// InventoryOAuthAlias maps a client-visible alias to an upstream model for one
// OAuth channel.
type InventoryOAuthAlias struct {
	Channel string
	Name    string
	Alias   string
}

type connectedAuthFilesPage struct {
	Files      []connectedAuthFileWire `json:"files"`
	ObservedAt *time.Time              `json:"observed_at"`
	Page       *int                    `json:"page"`
	PageSize   *int                    `json:"page_size"`
	Total      *int                    `json:"total"`
	HasMore    *bool                   `json:"has_more"`
}

type connectedAuthFileWire struct {
	ID        string `json:"id"`
	Name      string `json:"name"`
	AuthIndex string `json:"auth_index"`
	Provider  string `json:"provider"`
	Status    string `json:"status"`
	Disabled  bool   `json:"disabled"`
	Weight    *int   `json:"weight"`
	Priority  *int   `json:"priority"`
}

type providerGroupWire struct {
	Name      string            `json:"name"`
	Disabled  bool              `json:"disabled"`
	Priority  *int              `json:"priority"`
	AuthIndex string            `json:"auth_index"`
	Models    []modelAliasWire  `json:"models"`
	Keys      []providerKeyWire `json:"keys"`

	ExcludedModels []string `json:"excluded-models"`
}

type modelAliasWire struct {
	Name  string `json:"name"`
	Alias string `json:"alias"`
}

// providerKeyWire intentionally omits the api-key field: key material never
// enters the inventory projection.
type providerKeyWire struct {
	AuthIndex      string           `json:"auth_index"`
	Weight         *int             `json:"weight"`
	Priority       *int             `json:"priority"`
	Models         []modelAliasWire `json:"models"`
	ExcludedModels []string         `json:"excluded-models"`
}

type oauthAliasWire struct {
	Name  string `json:"name"`
	Alias string `json:"alias"`
}

func (c *Client) FetchConnectedInventory(ctx context.Context) (ConnectedInventory, error) {
	inventory := ConnectedInventory{FetchedAt: time.Now()}

	groups, err := c.fetchConnectedProviderGroups(ctx)
	if err != nil {
		return ConnectedInventory{}, err
	}
	inventory.ProviderGroups = groups

	aliases, err := c.fetchConnectedOAuthAliases(ctx)
	if err != nil {
		return ConnectedInventory{}, err
	}
	inventory.OAuthAliases = aliases

	auths, err := c.fetchConnectedAuths(ctx)
	if err != nil {
		return ConnectedInventory{}, err
	}
	inventory.ModelsIncomplete = c.fillConnectedAuthModels(ctx, auths)
	if err := ctx.Err(); err != nil {
		return ConnectedInventory{}, err
	}
	inventory.Auths = auths

	strategy, err := c.fetchCPARoutingStrategy(ctx)
	if err != nil {
		return ConnectedInventory{}, err
	}
	inventory.CPAStrategy = strategy
	return inventory, nil
}

func (c *Client) fetchConnectedProviderGroups(ctx context.Context) ([]InventoryProviderGroup, error) {
	var decoded map[string][]providerGroupWire
	statusCode, _, err := c.doManagementJSONRequest(ctx, cpaManagementAPIKeyGroupsEndpoint, &decoded, "connected api-keys")
	if statusCode == http.StatusNotFound {
		// CPA without any api-keys section: an absent route is an empty inventory.
		return []InventoryProviderGroup{}, nil
	}
	if err != nil {
		return nil, connectedInventoryError("api-keys", statusCode)
	}
	if decoded == nil {
		return nil, connectedInventoryError("api-keys", statusCode)
	}
	types := make([]string, 0, len(decoded))
	for providerType := range decoded {
		types = append(types, providerType)
	}
	sort.Strings(types)
	groups := make([]InventoryProviderGroup, 0)
	for _, providerType := range types {
		normalizedType := strings.ToLower(strings.TrimSpace(providerType))
		for _, wire := range decoded[providerType] {
			group := InventoryProviderGroup{
				Type:      normalizedType,
				Name:      strings.TrimSpace(wire.Name),
				Disabled:  wire.Disabled,
				Priority:  wire.Priority,
				AuthIndex: strings.TrimSpace(wire.AuthIndex),
				Models:    inventoryModelAliases(wire.Models),
				Keys:      make([]InventoryProviderKey, 0, len(wire.Keys)),

				ExcludedModels: wire.ExcludedModels,
			}
			for _, key := range wire.Keys {
				override := InventoryProviderKey{
					AuthIndex:      strings.TrimSpace(key.AuthIndex),
					Weight:         key.Weight,
					Priority:       key.Priority,
					ExcludedModels: key.ExcludedModels,
				}
				if key.Models != nil {
					override.Models = inventoryModelAliases(key.Models)
				}
				group.Keys = append(group.Keys, override)
			}
			groups = append(groups, group)
		}
	}
	return groups, nil
}

func inventoryModelAliases(wire []modelAliasWire) []InventoryModelAlias {
	models := make([]InventoryModelAlias, 0, len(wire))
	for _, model := range wire {
		models = append(models, InventoryModelAlias{
			Name:  strings.TrimSpace(model.Name),
			Alias: strings.TrimSpace(model.Alias),
		})
	}
	return models
}

func (c *Client) fetchConnectedOAuthAliases(ctx context.Context) ([]InventoryOAuthAlias, error) {
	var decoded map[string][]oauthAliasWire
	statusCode, _, err := c.doManagementJSONRequest(ctx, cpaManagementOAuthModelAliasEndpoint, &decoded, "connected oauth model-alias")
	if statusCode == http.StatusNotFound {
		// CPA without OAuth model aliases: an absent route means no aliases.
		return []InventoryOAuthAlias{}, nil
	}
	if err != nil {
		return nil, connectedInventoryError("oauth model-alias", statusCode)
	}
	if decoded == nil {
		return nil, connectedInventoryError("oauth model-alias", statusCode)
	}
	channels := make([]string, 0, len(decoded))
	for channel := range decoded {
		channels = append(channels, channel)
	}
	sort.Strings(channels)
	aliases := make([]InventoryOAuthAlias, 0)
	for _, channel := range channels {
		normalizedChannel := strings.ToLower(strings.TrimSpace(channel))
		for _, entry := range decoded[channel] {
			aliases = append(aliases, InventoryOAuthAlias{
				Channel: normalizedChannel,
				Name:    strings.TrimSpace(entry.Name),
				Alias:   strings.TrimSpace(entry.Alias),
			})
		}
	}
	return aliases, nil
}

// fetchConnectedAuths pages the credentials list and verifies each page echoes
// the requested pagination; the collected count must match the declared total.
func (c *Client) fetchConnectedAuths(ctx context.Context) ([]InventoryAuth, error) {
	auths := make([]InventoryAuth, 0)
	declaredTotal := -1
	for page := 1; page <= connectedInventoryMaxPages; page++ {
		query := url.Values{}
		query.Set("page", strconv.Itoa(page))
		query.Set("page_size", strconv.Itoa(connectedInventoryPageSize))
		var decoded connectedAuthFilesPage
		statusCode, _, err := c.doManagementJSONRequest(ctx, cpaManagementCredentialsEndpoint+"?"+query.Encode(), &decoded, "connected credentials")
		if err != nil {
			return nil, connectedInventoryError("credentials", statusCode)
		}
		if decoded.Files == nil || decoded.Page == nil || decoded.PageSize == nil || decoded.Total == nil || decoded.HasMore == nil {
			return nil, errors.New("connected credentials page missing pagination envelope")
		}
		if *decoded.Page != page || *decoded.PageSize != connectedInventoryPageSize {
			return nil, errors.New("connected credentials page echo mismatch")
		}
		if *decoded.Total < 0 || (declaredTotal >= 0 && *decoded.Total != declaredTotal) {
			return nil, errors.New("connected credentials total changed during round")
		}
		declaredTotal = *decoded.Total
		for _, file := range decoded.Files {
			if len(auths) >= connectedInventoryMaxAccounts {
				return nil, errors.New("connected credentials exceeded account cap")
			}
			auths = append(auths, InventoryAuth{
				ID:        strings.TrimSpace(file.ID),
				AuthIndex: strings.TrimSpace(file.AuthIndex),
				Name:      strings.TrimSpace(file.Name),
				Provider:  strings.ToLower(strings.TrimSpace(file.Provider)),
				Status:    strings.TrimSpace(file.Status),
				Disabled:  file.Disabled,
				Weight:    file.Weight,
				Priority:  file.Priority,
			})
		}
		if !*decoded.HasMore {
			if len(auths) != declaredTotal {
				return nil, errors.New("connected credentials incomplete: received count does not match total")
			}
			return auths, nil
		}
	}
	return nil, errors.New("connected credentials exceeded page cap")
}

func (c *Client) fillConnectedAuthModels(ctx context.Context, auths []InventoryAuth) bool {
	var wg sync.WaitGroup
	var mu sync.Mutex
	incomplete := false
	slots := make(chan struct{}, connectedInventoryModelWorkers)
	for index := range auths {
		lookup := auths[index].Name
		if lookup == "" {
			lookup = auths[index].ID
		}
		if lookup == "" {
			mu.Lock()
			incomplete = true
			mu.Unlock()
			continue
		}
		wg.Add(1)
		slots <- struct{}{}
		go func(index int, lookup string) {
			defer wg.Done()
			defer func() { <-slots }()
			models, err := c.fetchCredentialModelIDs(ctx, lookup)
			if err != nil {
				mu.Lock()
				incomplete = true
				mu.Unlock()
				logrus.Warn("connected credential models unavailable")
				return
			}
			auths[index].Models = models
		}(index, lookup)
	}
	wg.Wait()
	return incomplete
}

func (c *Client) fetchCredentialModelIDs(ctx context.Context, name string) ([]string, error) {
	query := url.Values{}
	query.Set("name", name)
	var decoded struct {
		Models []struct {
			ID string `json:"id"`
		} `json:"models"`
	}
	statusCode, _, err := c.doManagementJSONRequest(ctx, cpaManagementCredentialModelsEndpoint+"?"+query.Encode(), &decoded, "connected credential models")
	if err != nil {
		return nil, connectedInventoryError("credential models", statusCode)
	}
	if decoded.Models == nil {
		return nil, errors.New("connected credential models response missing models array")
	}
	seen := make(map[string]struct{}, len(decoded.Models))
	models := make([]string, 0, len(decoded.Models))
	for _, model := range decoded.Models {
		id := strings.TrimSpace(model.ID)
		if id == "" {
			continue
		}
		if _, duplicate := seen[id]; duplicate {
			continue
		}
		seen[id] = struct{}{}
		models = append(models, id)
	}
	sort.Strings(models)
	return models, nil
}

// fetchCPARoutingStrategy returns an empty strategy when CPA lacks the route,
// so the caller can omit strategy-dependent output instead of guessing.
func (c *Client) fetchCPARoutingStrategy(ctx context.Context) (string, error) {
	var strategy string
	statusCode, _, err := c.doManagementJSONRequest(ctx, cpaManagementRoutingStrategyEndpoint, &strategy, "connected routing strategy")
	if statusCode == http.StatusNotFound {
		return "", nil
	}
	if err != nil {
		return "", connectedInventoryError("routing strategy", statusCode)
	}
	return strings.ToLower(strings.TrimSpace(strategy)), nil
}

// connectedInventoryError separates the three failure classes so operators can
// tell them apart: no status means transport failure, a 2xx status with a bad
// body means malformed data, and any other status is an upstream rejection.
func connectedInventoryError(part string, statusCode int) error {
	switch {
	case statusCode == 0:
		return fmt.Errorf("connected %s transport failure", part)
	case statusCode >= http.StatusOK && statusCode < http.StatusMultipleChoices:
		return fmt.Errorf("connected %s malformed response", part)
	default:
		return fmt.Errorf("connected %s upstream status %d", part, statusCode)
	}
}
