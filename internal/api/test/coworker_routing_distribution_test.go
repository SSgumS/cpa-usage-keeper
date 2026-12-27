package test

import (
	"context"
	"encoding/json"
	"net/http"
	"strings"
	"testing"
	"time"
	"unsafe"
	_ "unsafe"

	keeperapi "cpa-usage-keeper/internal/api"
	"cpa-usage-keeper/internal/auth"
	"cpa-usage-keeper/internal/coworkerupstream"
	"cpa-usage-keeper/internal/cpa"
	"cpa-usage-keeper/internal/entities"
)

//go:linkname refreshCoworkerInventoryCache cpa-usage-keeper/internal/api.refreshConnectedInventoryOnce
func refreshCoworkerInventoryCache(ctx context.Context, source keeperapi.ConnectedInventorySource, upstream *coworkerupstream.Client, cache unsafe.Pointer) error

const routingDistributionPath = "/api/v1/coworker/routing-distribution"

type fixedInventorySource cpa.ConnectedInventory

func (s fixedInventorySource) FetchConnectedInventory(context.Context) (cpa.ConnectedInventory, error) {
	return cpa.ConnectedInventory(s), nil
}

type routingDistributionBody struct {
	WindowDays int       `json:"window_days"`
	From       time.Time `json:"from"`
	To         time.Time `json:"to"`
	Tiers      []struct {
		Alias    string `json:"alias"`
		Requests int64  `json:"requests"`
		Backends []struct {
			Provider string  `json:"provider"`
			Model    string  `json:"model"`
			Requests int64   `json:"requests"`
			Share    float64 `json:"share"`
		} `json:"backends"`
	} `json:"tiers"`
}

func TestCoworkerRoutingDistributionIsOwnerScopedAndRedacted(t *testing.T) {
	h := newCoworkerHarness(t, newCoworkerUpstreamStub(), 15*time.Minute)
	inventory := fixedInventorySource{
		Auths: []cpa.InventoryAuth{
			{ID: "person@example.com.json", AuthIndex: "seed-index-1", Name: "person@example.com.json", Provider: "claude"},
			{ID: "second", AuthIndex: "seed-index-2", Provider: "claude"},
		},
		ProviderGroups: []cpa.InventoryProviderGroup{{Type: "openai-compatibility", Name: "SecretCompanyProxy", AuthIndex: "seed-index-group"}},
	}
	if err := refreshCoworkerInventoryCache(context.Background(), inventory, nil, unsafe.Pointer(h.providers.AccountsCache)); err != nil {
		t.Fatalf("refresh inventory: %v", err)
	}
	owner, other := coworkerOwnerGroupKey("kid1"), coworkerOwnerGroupKey("kid2")
	id := int64(0)
	seed := func(groupKey, alias, model, authIndex string, age time.Duration, failed bool) {
		id++
		event := entities.UsageEvent{ID: id, APIGroupKey: groupKey, ModelAlias: &alias, Model: model, AuthIndex: authIndex,
			Source: "person@example.com", Provider: "SecretCompanyProxy", Timestamp: time.Now().Add(-age), Failed: failed}
		cost, available := 0.000042, true
		event.CostUSD, event.CostAvailable = &cost, &available
		if err := h.db.Create(&event).Error; err != nil {
			t.Fatalf("seed event: %v", err)
		}
	}
	// Two logins of one provider merge into one backend.
	seed(owner, "low", "sonnet", "seed-index-1", time.Hour, false)
	seed(owner, "low", "sonnet", "seed-index-2", time.Hour, false)
	seed(owner, "Low ", "sonnet", "seed-index-1", 7*24*time.Hour-time.Minute, false)
	seed(owner, "low", "unlisted", "seed-index-unknown", time.Hour, false)
	// Credential-like model names are blanked.
	seed(owner, "med", "seed-index-1", "seed-index-group", time.Hour, false)
	seed(owner, "med", "person@example.com", "seed-index-group", time.Hour, false)
	// Unlisted qualified names are blanked; a leading group name is dropped.
	for _, model := range []string{"customname/model", "alice-work/claude-opus", "john.doe/gpt", "SecretCompanyProxy/m"} {
		seed(owner, "xhigh(8192)", model, "seed-index-1", time.Hour, false)
	}
	seed(owner, "low", "outside-window", "seed-index-1", 7*24*time.Hour+time.Minute, false)
	seed(owner, "low", "failed-model", "seed-index-1", time.Hour, true)
	seed(other, "low", "other-owner-model", "seed-index-1", time.Hour, false)
	seed(other, "high", "other-owner-model", "seed-index-1", time.Hour, false)

	cookie := coworkerLoginCookieFor(t, h.router, coworkerTestUserKey)
	response := coworkerGet(t, h.router, routingDistributionPath, cookie)
	if response.Code != http.StatusOK {
		t.Fatalf("status %d: %s", response.Code, response.Body.String())
	}
	body := response.Body.String()
	for _, needle := range []string{"seed-index", "example.com", "SecretCompanyProxy", "auth_index", "customname", "alice-work", "john.doe", "outside-window", "failed-model", "other-owner-model"} {
		if strings.Contains(body, needle) {
			t.Fatalf("response leaks %q: %s", needle, body)
		}
	}
	var decoded routingDistributionBody
	if err := json.Unmarshal(response.Body.Bytes(), &decoded); err != nil {
		t.Fatalf("decode: %v", err)
	}
	if decoded.WindowDays != 7 || decoded.To.Sub(decoded.From) != 7*24*time.Hour || len(decoded.Tiers) != 4 {
		t.Fatalf("envelope = %s", body)
	}
	for i, alias := range []string{"low", "med", "high", "xhigh"} {
		if decoded.Tiers[i].Alias != alias || decoded.Tiers[i].Backends == nil {
			t.Fatalf("tier %d = %s", i, body)
		}
	}
	low, med := decoded.Tiers[0], decoded.Tiers[1]
	if low.Requests != 4 || len(low.Backends) != 2 || low.Backends[0].Provider != "claude" || low.Backends[0].Model != "sonnet" ||
		low.Backends[0].Requests != 3 || low.Backends[0].Share != 0.75 || low.Backends[1].Provider != "" || low.Backends[1].Model != "unlisted" {
		t.Fatalf("low = %+v", low)
	}
	if med.Requests != 2 || len(med.Backends) != 1 || med.Backends[0].Model != "" || !strings.HasPrefix(med.Backends[0].Provider, "openai-compatibility/acct-") {
		t.Fatalf("med = %+v", med)
	}
	if xhigh := decoded.Tiers[3]; xhigh.Requests != 4 || len(xhigh.Backends) != 2 || xhigh.Backends[0].Model != "" || xhigh.Backends[0].Requests != 3 || xhigh.Backends[1].Model != "m" {
		t.Fatalf("xhigh = %+v", xhigh)
	}
	// Unqualified names match what Request Events already shows this owner.
	events := coworkerGet(t, h.router, "/api/v1/coworker/usage/events?range=7d", cookie).Body.String()
	for _, model := range []string{"sonnet", "unlisted"} {
		if !strings.Contains(events, `"model":"`+model+`"`) {
			t.Fatalf("request events do not expose model %q: %s", model, events)
		}
	}
	if decoded.Tiers[2].Requests != 0 || len(decoded.Tiers[2].Backends) != 0 {
		t.Fatalf("high = %+v", decoded.Tiers[2])
	}
}

func TestCoworkerRoutingDistributionRejectsOtherRoles(t *testing.T) {
	h := newCoworkerHarness(t, newCoworkerUpstreamStub(), 15*time.Minute)
	sessions := auth.NewSessionManager(time.Hour)
	token, _, err := sessions.CreateAPIKeyViewerWithSource(42, auth.SessionSourceStandard)
	if err != nil {
		t.Fatalf("create viewer session: %v", err)
	}
	config := keeperapi.AuthConfig{Enabled: true, LoginPassword: coworkerTestPassword, SessionTTL: time.Hour}
	viewerRouter := keeperapi.NewRouter(nil, nil, nil, nil, config, keeperapi.NewAuthHandler(config, sessions), "",
		keeperapi.OptionalProviders{Coworker: &keeperapi.CoworkerProviders{DB: h.db, Upstream: h.client, Pseudonyms: h.providers.Pseudonyms, AccountNames: h.providers.AccountNames}})

	for name, response := range map[string]int{
		"anonymous":  coworkerGet(t, h.router, routingDistributionPath, nil).Code,
		"admin":      coworkerGet(t, h.router, routingDistributionPath, adminLoginCookieFor(t, h.router)).Code,
		"key viewer": coworkerGet(t, viewerRouter, routingDistributionPath, &http.Cookie{Name: coworkerSessionCookie, Value: token}).Code,
	} {
		if response != http.StatusUnauthorized {
			t.Fatalf("%s status = %d, want 401", name, response)
		}
	}
}

func TestCoworkerRoutingDistributionServedOnReadOnlyMirror(t *testing.T) {
	harness, router := newMirrorAdminHarness(t)
	inventory := fixedInventorySource{
		Auths: []cpa.InventoryAuth{{ID: "mirror-login.json", AuthIndex: "mirror-index-1", Name: "mirror-login.json", Provider: "claude"}},
	}
	if err := refreshCoworkerInventoryCache(context.Background(), inventory, nil, unsafe.Pointer(harness.providers.AccountsCache)); err != nil {
		t.Fatalf("refresh inventory: %v", err)
	}
	owner, other := coworkerOwnerGroupKey("kid1"), coworkerOwnerGroupKey("kid2")
	seed := func(id int64, groupKey, model string) {
		alias := "low"
		event := entities.UsageEvent{ID: id, APIGroupKey: groupKey, ModelAlias: &alias, Model: model, AuthIndex: "mirror-index-1", Timestamp: time.Now().Add(-time.Hour)}
		if err := harness.db.Create(&event).Error; err != nil {
			t.Fatalf("seed event: %v", err)
		}
	}
	seed(1, owner, "sonnet")
	seed(2, other, "other-owner-model")

	cookie := coworkerLoginCookieFor(t, router, coworkerTestUserKey)
	response := coworkerGet(t, router, routingDistributionPath, cookie)
	if response.Code != http.StatusOK {
		t.Fatalf("status %d: %s", response.Code, response.Body.String())
	}
	body := response.Body.String()
	for _, needle := range []string{"other-owner-model", "mirror-index-1", "mirror-login"} {
		if strings.Contains(body, needle) {
			t.Fatalf("response leaks %q: %s", needle, body)
		}
	}
	var decoded routingDistributionBody
	if err := json.Unmarshal(response.Body.Bytes(), &decoded); err != nil {
		t.Fatalf("decode: %v", err)
	}
	low := decoded.Tiers[0]
	if low.Alias != "low" || low.Requests != 1 || len(low.Backends) != 1 || low.Backends[0].Provider != "claude" || low.Backends[0].Model != "sonnet" {
		t.Fatalf("low = %+v, body %s", low, body)
	}
	if !strings.Contains(body, `"label":"Claude"`) {
		t.Fatalf("observed backend lacks its brand label: %s", body)
	}
}
