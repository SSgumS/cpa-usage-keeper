package api

import (
	"strings"
	"testing"
	"time"

	"cpa-usage-keeper/internal/coworkerupstream"
	repodto "cpa-usage-keeper/internal/repository/dto"
	servicedto "cpa-usage-keeper/internal/service/dto"
)

func newIdentityLabelTestPseudonyms(t *testing.T, secret string) *coworkerupstream.Pseudonymizer {
	t.Helper()
	pseudonyms, err := coworkerupstream.NewPseudonymizer([]byte(secret))
	if err != nil {
		t.Fatalf("NewPseudonymizer: %v", err)
	}
	return pseudonyms
}

func TestCoworkerComparisonRowsUseOwnerSourceLabels(t *testing.T) {
	pseudonyms := newIdentityLabelTestPseudonyms(t, strings.Repeat("c", 32))
	items := map[string]*repodto.UsageComparisonItemRecord{
		"idx-oauth": {Key: "idx-oauth", Label: "account-owner@example.test", Requests: 4, TotalTokens: 90},
	}

	rows := coworkerComparisonRows(pseudonyms, "coworker-key", items)

	if len(rows) != 1 {
		t.Fatalf("rows = %d, want 1", len(rows))
	}
	for key, row := range rows {
		if key != pseudonyms.Source("coworker-key", "idx-oauth") || row.Key != key || row.Label != key {
			t.Fatalf("row %q = %+v, want the owner source label on key and label", key, row)
		}
		if row.Requests != 4 || row.TotalTokens != 90 {
			t.Fatalf("totals changed: %+v", row)
		}
		if strings.Contains(key+row.Label, "example") || strings.Contains(key+row.Label, "idx-oauth") {
			t.Fatalf("row leaks a name: %+v", row)
		}
	}
	other := coworkerComparisonRows(pseudonyms, "other-key", items)
	for key := range other {
		if _, same := rows[key]; same {
			t.Fatal("two owners share one source label")
		}
	}
}

func TestCoworkerCompositionItemsUseOwnerSourceLabels(t *testing.T) {
	pseudonyms := newIdentityLabelTestPseudonyms(t, strings.Repeat("d", 32))
	items := []servicedto.AnalysisCompositionItem{
		{Key: "idx-provider", Label: "private-provider-name", TotalTokens: 30, Requests: 2},
	}

	result := coworkerCompositionItems(pseudonyms, "coworker-key", items)

	if len(result) != 1 {
		t.Fatalf("items = %d, want 1", len(result))
	}
	want := pseudonyms.Source("coworker-key", "idx-provider")
	if result[0].Key != want || result[0].Label != want {
		t.Fatalf("item = %+v, want %q", result[0], want)
	}
	if result[0].TotalTokens != 30 || result[0].Requests != 2 {
		t.Fatalf("totals changed: %+v", result[0])
	}
}

func TestCoworkerSessionIDIsKeyedNotPlainHash(t *testing.T) {
	first := newIdentityLabelTestPseudonyms(t, strings.Repeat("e", 32))
	second := newIdentityLabelTestPseudonyms(t, strings.Repeat("f", 32))
	const root = "5ec02bfd-d90d-858f-8dbe-59bdf2f0a327"

	plain := usageSessionOpaqueID("coworker-key" + "\x00" + root)
	if coworkerSessionID(first, "coworker-key", root) == plain {
		t.Fatal("session id equals the unkeyed hash of owner and root session")
	}
	if coworkerSessionID(first, "coworker-key", root) == coworkerSessionID(second, "coworker-key", root) {
		t.Fatal("session id is the same under two install secrets")
	}
}

func TestCoworkerSessionSourceTypeIsAllowlisted(t *testing.T) {
	pseudonyms := newIdentityLabelTestPseudonyms(t, strings.Repeat("g", 32))

	if got := coworkerSessionSourceType(pseudonyms, "claude"); got != "claude" {
		t.Fatalf("known provider = %q, want claude", got)
	}
	private := coworkerSessionSourceType(pseudonyms, "ops-private@example.test")
	if strings.Contains(private, "example") || private == "" {
		t.Fatalf("private provider name leaks: %q", private)
	}
	if coworkerSessionSourceType(pseudonyms, "") != "" {
		t.Fatal("empty source type must stay empty")
	}
}

// coworkerBuiltInProviderTypes are the CPA built-in provider types: the executor
// baseline in sdk/cliproxy/service_executors.go, its dispatch aliases, the constant
// package, and the OAuth file type the parser maps natively.
var coworkerBuiltInProviderTypes = []string{
	"codex", "claude", "gemini", "gemini-interactions", "google-ultra", "vertex", "aistudio",
	"antigravity", "kimi", "kimi-ai", "kimi.ai", "kimi.com", "xai", "copilot", "devin", "meta",
	"openai-compatibility", "openai", "anthropic", "gemini-cli",
}

func TestCoworkerBuiltInProviderTypesPassUnchangedInQuotaAndSessions(t *testing.T) {
	pseudonyms := newIdentityLabelTestPseudonyms(t, strings.Repeat("h", 32))
	for _, provider := range coworkerBuiltInProviderTypes {
		t.Run(provider, func(t *testing.T) {
			if got := safeQuotaOnlyProvider(provider, pseudonyms); got != provider {
				t.Fatalf("quota provider %q = %q, want unchanged", provider, got)
			}
			if got := coworkerSessionSourceType(pseudonyms, provider); got != provider {
				t.Fatalf("session source type %q = %q, want unchanged", provider, got)
			}
		})
	}
}

func TestCoworkerBuiltInProviderTypesPassUnchangedInEvents(t *testing.T) {
	pseudonyms := newIdentityLabelTestPseudonyms(t, strings.Repeat("i", 32))
	for _, provider := range coworkerBuiltInProviderTypes {
		t.Run(provider, func(t *testing.T) {
			rows := []servicedto.UsageEventRecord{{Provider: provider, AuthType: "oauth", AuthIndex: "idx-1", Timestamp: time.Now()}}
			payload := buildCoworkerUsageEventsPayload(rows, nil, pseudonyms, "owner")
			if len(payload) != 1 {
				t.Fatalf("event payload rows = %d, want 1", len(payload))
			}
			if payload[0].SourceType != provider {
				t.Fatalf("event source_type = %q, want %q", payload[0].SourceType, provider)
			}
		})
	}
}
