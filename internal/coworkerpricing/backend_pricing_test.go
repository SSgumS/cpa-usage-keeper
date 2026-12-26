package coworkerpricing

import (
	"bytes"
	"encoding/json"
	"os"
	"strings"
	"testing"
	"time"

	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/service/tokenprocessor"
)

const (
	sharedCasesPath   = "testdata/backend_pricing_cases.json"
	managerCasesPath  = "../../../credit-manager/internal/service/testdata/backend_pricing_cases.json"
	managerModulePath = "../../../credit-manager/go.mod"
)

type sharedCases struct {
	Scenarios []struct {
		Name     string          `json:"name"`
		Resolved json.RawMessage `json:"resolved"`
		Requests []struct {
			Name         string `json:"name"`
			ReservedAt   int64  `json:"reserved_at_unix_ms"`
			Model        string `json:"model"`
			BackendModel string `json:"backend_model"`
			Usage        struct {
				Input         int64 `json:"input"`
				Output        int64 `json:"output"`
				Reasoning     int64 `json:"reasoning"`
				Cached        int64 `json:"cached"`
				CacheRead     int64 `json:"cache_read"`
				CacheCreation int64 `json:"cache_creation"`
			} `json:"usage"`
			ServiceTier string `json:"service_tier"`
			Images      int64  `json:"images"`
			Expected    struct {
				Status string `json:"status"`
				Cost   int64  `json:"cost_micro_usd"`
			} `json:"expected"`
		} `json:"requests"`
	} `json:"scenarios"`
}

// storedEvent runs host counters through ingest normalization, as a synced event was.
func storedEvent(t *testing.T, executor string, raw tokenprocessor.TokenValues) entities.UsageEvent {
	t.Helper()
	resolution, err := tokenprocessor.ResolveExecutor(executor)
	if err != nil {
		t.Fatal(err)
	}
	tokens := tokenprocessor.Process(raw, resolution).Tokens
	return entities.UsageEvent{ExecutorType: executor, InputTokens: tokens.InputTokens, OutputTokens: tokens.OutputTokens,
		ReasoningTokens: tokens.ReasoningTokens, CachedTokens: tokens.CachedTokens, CacheReadTokens: tokens.CacheReadTokens,
		CacheCreationTokens: tokens.CacheCreationTokens, TotalTokens: tokens.TotalTokens}
}

func TestBackendPricingSharedCases(t *testing.T) {
	data, err := os.ReadFile(sharedCasesPath)
	if err != nil {
		t.Fatal(err)
	}
	var cases sharedCases
	if err := json.Unmarshal(data, &cases); err != nil {
		t.Fatal(err)
	}
	ran := 0
	for _, scenario := range cases.Scenarios {
		fetchedAt := time.Now()
		engine := engineWithSnapshot(t, "sha256:cases", scenario.Resolved, fetchedAt)
		engine.now = func() time.Time { return fetchedAt }
		for _, request := range scenario.Requests {
			executor := "CodexExecutor"
			if strings.Contains(request.BackendModel, "claude") {
				executor = "ClaudeExecutor"
			}
			u := request.Usage
			event := storedEvent(t, executor, tokenprocessor.TokenValues{InputTokens: u.Input, OutputTokens: u.Output,
				ReasoningTokens: u.Reasoning, CachedTokens: u.Cached, CacheReadTokens: u.CacheRead, CacheCreationTokens: u.CacheCreation})
			alias := request.Model
			event.ModelAlias, event.Model = &alias, request.BackendModel
			event.ServiceTier = request.ServiceTier
			event.Timestamp = time.UnixMilli(request.ReservedAt)

			wantStatus, wantCost := CostStatusFinal, request.Expected.Cost
			switch {
			case request.Expected.Status == "rule_lost":
				wantStatus, wantCost = CostStatusPending, 0
			case request.Images > 0:
				// The stored event has no image count.
				wantStatus, wantCost = CostStatusUnknown, 0
			}
			cost, status, _ := engine.CostForEvent(&event)
			if cost != wantCost || status != wantStatus {
				t.Errorf("%s/%s = %d %s, want %d %s", scenario.Name, request.Name, cost, status, wantCost, wantStatus)
			}
			ran++
		}
	}
	if ran == 0 {
		t.Fatal("no shared case ran")
	}
}

func TestBackendPricingCasesMatchCreditManager(t *testing.T) {
	if _, err := os.Stat(managerModulePath); err != nil {
		t.Skip("credit-manager checkout is absent")
	}
	theirs, err := os.ReadFile(managerCasesPath)
	if err != nil {
		t.Fatal(err)
	}
	ours, err := os.ReadFile(sharedCasesPath)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(ours, theirs) {
		t.Fatal("the shared pricing cases differ from credit-manager's; copy its file")
	}
}
