package api

import (
	"cmp"
	"context"
	"encoding/json"
	"fmt"
	"maps"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"

	"cpa-usage-keeper/internal/coworkerupstream"
	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/repository"
	"gorm.io/gorm"
	"gorm.io/gorm/clause"
)

const (
	coworkerAccountNamesSetting  = "coworker.account_names"
	coworkerUnnamedAccount       = "New account"
	coworkerUnknownBrand         = "AI provider"
	coworkerCompatibleBrand      = "OpenAI-compatible"
	coworkerCompatibleExecutor   = "OpenAICompatExecutor"
	coworkerBackendNameSeparator = ", "
)

// CoworkerAccountRef is one upstream account that needs a name.
type CoworkerAccountRef struct {
	AuthIndex string
	Provider  string
}

type coworkerAccountName struct {
	Brand  string `json:"brand"`
	Number int    `json:"number"`
}

// CoworkerAccountNames gives each upstream account one readable name that every
// coworker sees. An entry is never changed or removed, so a name stays on its
// account and a number is never reused. Reads are memory lookups.
type CoworkerAccountNames struct {
	db *gorm.DB
	// writers serializes naming; readers only load the published map.
	writers sync.Mutex
	names   atomic.Pointer[map[string]coworkerAccountName]
	// unarchived holds history accounts with no event anywhere, so the unindexed
	// archive is searched once for each of them. Guarded by writers.
	unarchived map[string]bool
}

// LoadCoworkerAccountNames reads the stored names and names every account already known.
func LoadCoworkerAccountNames(ctx context.Context, db *gorm.DB) (*CoworkerAccountNames, error) {
	setting, found, err := repository.GetAppSetting(ctx, db, coworkerAccountNamesSetting)
	if err != nil {
		return nil, fmt.Errorf("load %s: %w", coworkerAccountNamesSetting, err)
	}
	stored := map[string]coworkerAccountName{}
	if found {
		if stored, err = decodeCoworkerAccountNames(setting.Value); err != nil {
			return nil, fmt.Errorf("decode %s: %w", coworkerAccountNamesSetting, err)
		}
	}
	names := &CoworkerAccountNames{db: db, unarchived: map[string]bool{}}
	names.names.Store(&stored)
	if err := names.Refresh(ctx); err != nil {
		return nil, err
	}
	return names, nil
}

func decodeCoworkerAccountNames(value *string) (map[string]coworkerAccountName, error) {
	if value == nil {
		return nil, fmt.Errorf("value is empty")
	}
	var stored map[string]coworkerAccountName
	if err := json.Unmarshal([]byte(*value), &stored); err != nil {
		return nil, err
	}
	if stored == nil {
		return nil, fmt.Errorf("value is not an object")
	}
	for _, name := range stored {
		if name.Brand == "" || name.Number < 1 {
			return nil, fmt.Errorf("entry without a brand or a positive number")
		}
	}
	return stored, nil
}

// Refresh names accounts from the identity copy first, active before deleted, and
// then accounts that only history still knows.
func (n *CoworkerAccountNames) Refresh(ctx context.Context) error {
	var identities []entities.UsageIdentity
	if err := n.db.WithContext(ctx).Select("id", "identity", "type").Order("is_deleted, id").Find(&identities).Error; err != nil {
		return fmt.Errorf("list identities for account names: %w", err)
	}
	refs := make([]CoworkerAccountRef, 0, len(identities))
	for _, identity := range identities {
		refs = append(refs, CoworkerAccountRef{AuthIndex: identity.Identity, Provider: identity.Type})
	}
	if err := n.Ensure(ctx, refs); err != nil {
		return err
	}
	return n.nameHistoryAccounts(ctx)
}

func (n *CoworkerAccountNames) nameHistoryAccounts(ctx context.Context) error {
	var authIndexes []string
	err := n.db.WithContext(ctx).Model(&entities.UsageOverviewDailyStat{}).
		Where("auth_index <> ''").Group("auth_index").Order("MIN(bucket_start), auth_index").
		Pluck("auth_index", &authIndexes).Error
	if err != nil {
		return fmt.Errorf("list history accounts for account names: %w", err)
	}
	n.writers.Lock()
	defer n.writers.Unlock()
	known := *n.names.Load()
	var refs []CoworkerAccountRef
	for _, authIndex := range authIndexes {
		if _, named := known[strings.TrimSpace(authIndex)]; named {
			continue
		}
		provider, found, err := n.historyProvider(ctx, authIndex)
		if err != nil {
			return err
		}
		if found {
			refs = append(refs, CoworkerAccountRef{AuthIndex: authIndex, Provider: provider})
		}
	}
	return n.ensureLocked(ctx, refs)
}

// historyProvider reads the provider of the account from its events. A blank
// executor type says nothing about compatibility, so such an event decides only
// when neither table has one with an executor. The caller holds writers.
func (n *CoworkerAccountNames) historyProvider(ctx context.Context, authIndex string) (string, bool, error) {
	tables := []string{"usage_events"}
	if !n.unarchived[authIndex] {
		tables = append(tables, "usage_events_archive")
	}
	provider, found := "", false
	for _, table := range tables {
		var events []struct {
			Provider     string
			ExecutorType string
		}
		if err := n.db.WithContext(ctx).Table(table).Select("provider", "executor_type").
			Where("auth_index = ?", authIndex).
			Clauses(clause.OrderBy{Expression: clause.Expr{SQL: "executor_type = ? DESC, executor_type <> '' DESC", Vars: []any{coworkerCompatibleExecutor}}}).
			Limit(1).Find(&events).Error; err != nil {
			return "", false, fmt.Errorf("read a history event for account names: %w", err)
		}
		if len(events) == 0 {
			continue
		}
		switch events[0].ExecutorType {
		case coworkerCompatibleExecutor:
			return connectedOpenAICompatibilityType, true, nil
		case "":
			provider, found = events[0].Provider, true
		default:
			return events[0].Provider, true, nil
		}
	}
	if !found {
		n.unarchived[authIndex] = true
	}
	return provider, found, nil
}

// Ensure names the accounts that have none, in the given order. New names are
// published only after they are stored.
func (n *CoworkerAccountNames) Ensure(ctx context.Context, refs []CoworkerAccountRef) error {
	n.writers.Lock()
	defer n.writers.Unlock()
	return n.ensureLocked(ctx, refs)
}

func (n *CoworkerAccountNames) ensureLocked(ctx context.Context, refs []CoworkerAccountRef) error {
	current := *n.names.Load()
	next := maps.Clone(current)
	highest := make(map[string]int)
	for _, name := range current {
		highest[name.Brand] = max(highest[name.Brand], name.Number)
	}
	for _, ref := range refs {
		authIndex := strings.TrimSpace(ref.AuthIndex)
		if _, named := next[authIndex]; named || authIndex == "" {
			continue
		}
		brand := coworkerBrand(ref.Provider)
		highest[brand]++
		next[authIndex] = coworkerAccountName{Brand: brand, Number: highest[brand]}
	}
	if len(next) == len(current) {
		return nil
	}
	encoded, err := json.Marshal(next)
	if err != nil {
		return fmt.Errorf("encode %s: %w", coworkerAccountNamesSetting, err)
	}
	value := string(encoded)
	if _, err := repository.UpsertAppSetting(ctx, n.db, entities.AppSetting{
		SettingKey: coworkerAccountNamesSetting,
		ValueType:  entities.AppSettingValueTypeJSON,
		Value:      &value,
	}); err != nil {
		return fmt.Errorf("store %s: %w", coworkerAccountNamesSetting, err)
	}
	n.names.Store(&next)
	return nil
}

// coworkerBrand maps a provider value to its brand. A provider outside the allow
// list is never named after itself.
func coworkerBrand(provider string) string {
	normalized := strings.ToLower(strings.TrimSpace(provider))
	if strings.HasPrefix(normalized, connectedOpenAICompatibilityType+"/") {
		return coworkerCompatibleBrand
	}
	if brand, ok := coworkerQuotaProviderTypes[normalized]; ok {
		return brand
	}
	return coworkerUnknownBrand
}

func (n *CoworkerAccountNames) lookup(authIndex string) (string, bool) {
	name, ok := (*n.names.Load())[strings.TrimSpace(authIndex)]
	if !ok {
		return "", false
	}
	return name.Brand + " " + strconv.Itoa(name.Number), true
}

// Name is the label of one account on the usage panels.
func (n *CoworkerAccountNames) Name(authIndex string) string {
	if strings.TrimSpace(authIndex) == "" {
		return coworkerupstream.UnattributedLabel
	}
	if name, ok := n.lookup(authIndex); ok {
		return name
	}
	return coworkerUnnamedAccount
}

// CardName is the title of a connected-account card; without a name it is the brand.
func (n *CoworkerAccountNames) CardName(authIndex, provider string) string {
	if name, ok := n.lookup(authIndex); ok {
		return name
	}
	return coworkerBrand(provider)
}

// BackendLabel names a routing backend. A brand stands for itself; a group whose
// brand says nothing about which one it is lists the accounts behind it.
func (n *CoworkerAccountNames) BackendLabel(provider string, authIndexes []string) string {
	brand := coworkerBrand(provider)
	if brand != coworkerCompatibleBrand && brand != coworkerUnknownBrand {
		return brand
	}
	names := make([]string, 0, len(authIndexes))
	for _, authIndex := range authIndexes {
		if name, ok := n.lookup(authIndex); ok {
			names = append(names, name)
		}
	}
	if len(names) == 0 {
		return brand
	}
	slices.SortFunc(names, compareCoworkerNames)
	return strings.Join(slices.Compact(names), coworkerBackendNameSeparator)
}

// compareCoworkerNames orders names by brand and then by number, so 2 precedes 10.
func compareCoworkerNames(left, right string) int {
	leftBrand, leftNumber := splitCoworkerName(left)
	rightBrand, rightNumber := splitCoworkerName(right)
	return cmp.Or(cmp.Compare(leftBrand, rightBrand), cmp.Compare(leftNumber, rightNumber))
}

func splitCoworkerName(name string) (string, int) {
	if space := strings.LastIndexByte(name, ' '); space >= 0 {
		if number, err := strconv.Atoi(name[space+1:]); err == nil {
			return name[:space], number
		}
	}
	return name, 0
}
