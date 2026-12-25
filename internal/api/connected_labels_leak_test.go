package api

import (
	"context"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"cpa-usage-keeper/internal/config"
	"cpa-usage-keeper/internal/cpa"
	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/repository"
	"github.com/gin-gonic/gin"
)

type labelLeakSource cpa.ConnectedInventory

func (s labelLeakSource) FetchConnectedInventory(context.Context) (cpa.ConnectedInventory, error) {
	return cpa.ConnectedInventory(s), nil
}

func TestCoworkerRoutingEndpointsNeverReturnInternalLabels(t *testing.T) {
	models := []cpa.InventoryModelAlias{{Name: "AcmeCorp/model-x", Alias: "low"}, {Name: "plain-model", Alias: "med"}}
	inventory := cpa.ConnectedInventory{
		Auths: []cpa.InventoryAuth{
			{ID: "alice-work.json", AuthIndex: "leak-index-login", Name: "alice-work.json", Provider: "claude", Models: []string{"low"}},
			{ID: "sideproxy-login.json", AuthIndex: "leak-index-sideproxy", Name: "sideproxy-login.json", Provider: "SideProxy", Models: []string{"med"}},
			{ID: "carol-team.json", AuthIndex: "leak-index-carol", Name: "carol-team", Provider: "carol-team", Models: []string{"med"}},
			{ID: "forged.json", AuthIndex: "leak-index-forged", Name: "forged.json", Provider: "openai-compatibility/ForgedName", Models: []string{"high"}},
			{ID: "codex.json", AuthIndex: "leak-index-codex", Name: "codex.json", Provider: "codex", Models: []string{"xhigh"}},
		},
		ProviderGroups: []cpa.InventoryProviderGroup{
			{Type: connectedOpenAICompatibilityType, Name: "AcmeCorp", Models: models,
				Keys: []cpa.InventoryProviderKey{{AuthIndex: "leak-index-b"}, {AuthIndex: "leak-index-a"}}},
			{Type: connectedOpenAICompatibilityType, Name: "SideProxy", AuthIndex: "leak-index-group", Models: models},
			{Type: connectedOpenAICompatibilityType, Name: "BareProxy", Models: models},
			{Type: "interactions", Name: "Interactions", Models: []cpa.InventoryModelAlias{{Name: "interactions-model", Alias: "high"}},
				Keys: []cpa.InventoryProviderKey{{AuthIndex: "leak-index-interactions"}}},
		},
		OAuthAliases: []cpa.InventoryOAuthAlias{
			{Channel: "claude", Name: "sonnet", Alias: "low"},
			{Channel: "zetacloud", Name: "zeta-model", Alias: "med"},
		},
	}
	db, err := repository.OpenDatabase(config.Config{SQLitePath: filepath.Join(t.TempDir(), "labels.db")})
	if err != nil {
		t.Fatalf("open database: %v", err)
	}
	sqlDB, err := db.DB()
	if err != nil {
		t.Fatalf("sql database: %v", err)
	}
	t.Cleanup(func() { _ = sqlDB.Close() })
	seeds := []struct{ authIndex, alias string }{
		{"leak-index-login", "low"}, {"leak-index-a", "low"}, {"leak-index-group", "low"},
		{"leak-index-sideproxy", "med"}, {"leak-index-carol", "med"}, {"leak-index-forged", "high"},
		{"leak-index-codex", "xhigh"}, {"leak-index-interactions", "high"},
	}
	for i, seed := range seeds {
		alias := seed.alias
		event := entities.UsageEvent{ID: int64(i + 1), APIGroupKey: "owner", ModelAlias: &alias, Model: "AcmeCorp/model-x", AuthIndex: seed.authIndex, Timestamp: time.Now().Add(-time.Hour)}
		if err := db.Create(&event).Error; err != nil {
			t.Fatalf("seed event: %v", err)
		}
	}
	cache := NewConnectedAccountsCache(time.Minute).WithPseudonymizer(testConnectedPseudonyms)
	if err := refreshConnectedInventoryOnce(context.Background(), labelLeakSource(inventory), nil, cache); err != nil {
		t.Fatalf("refresh inventory: %v", err)
	}

	forbidden := []string{
		"leak-index", "AcmeCorp", "SideProxy", "BareProxy", "alice-work", "sideproxy-login", "carol-team",
		"ForgedName", "zetacloud", "group:openai-compatibility",
	}
	for _, label := range providerGroupLabels(inventory.ProviderGroups) {
		if strings.HasPrefix(label, connectedOpenAICompatibilityType+"/") {
			forbidden = append(forbidden, label)
		}
	}
	readable := []string{"claude", "codex", "interactions"}
	for name, handler := range map[string]gin.HandlerFunc{
		"connected accounts":   coworkerConnectedAccounts(cache),
		"routing distribution": coworkerRoutingDistribution(db, cache),
	} {
		response := httptest.NewRecorder()
		ctx, _ := gin.CreateTestContext(response)
		ctx.Request = httptest.NewRequest(http.MethodGet, "/", nil).WithContext(context.WithValue(context.Background(), coworkerOwnerContextKey{}, "owner"))
		handler(ctx)
		body := response.Body.String()
		if response.Code != http.StatusOK || !strings.Contains(body, `"openai-compatibility/acct-`) || !strings.Contains(body, `"model-x"`) {
			t.Fatalf("%s: status %d body %s", name, response.Code, body)
		}
		lowerBody := strings.ToLower(body)
		for _, value := range forbidden {
			if strings.Contains(lowerBody, strings.ToLower(value)) {
				t.Fatalf("%s leaks %q: %s", name, value, body)
			}
		}
		for _, value := range readable {
			if !strings.Contains(body, `"`+value+`"`) {
				t.Fatalf("%s hides allowed provider %q: %s", name, value, body)
			}
		}
	}
}
