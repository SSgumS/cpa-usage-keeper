package test

import (
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/gin-gonic/gin"

	"cpa-usage-keeper/internal/entities"
)

// Configured compatible-provider owner names reach coworkers only as the
// pseudonym; the price lookup keeps the raw name and the response never does.
func TestCoworkerModelsPseudonymizeConfiguredProviderNames(t *testing.T) {
	stub := newCoworkerUpstreamStub()
	h := newCoworkerHarness(t, stub, 15*time.Minute)
	h.seedSyncSuccess(t)
	cookie := coworkerLoginCookieFor(t, h.router, coworkerTestUserKey)

	response := coworkerGet(t, h.router, "/api/v1/coworker/usage/models", cookie)
	if response.Code != http.StatusOK {
		t.Fatalf("coworker models status %d: %s", response.Code, response.Body.String())
	}
	if strings.Contains(response.Body.String(), coworkerTestCompatOwner) {
		t.Fatalf("coworker models leak the compatible provider name: %s", response.Body.String())
	}
	decoded := decodeBody(t, response)
	ownerByModel := map[string]string{}
	for _, raw := range decoded["data"].([]any) {
		item := raw.(map[string]any)
		ownerByModel[item["id"].(string)], _ = item["owned_by"].(string)
	}
	if ownerByModel["claude-marker-model"] != "anthropic" {
		t.Fatalf("built-in owner must pass through, got %q", ownerByModel["claude-marker-model"])
	}
	compatOwner := ownerByModel["compat-marker-model"]
	if !strings.HasPrefix(compatOwner, "openai-compatibility/") || compatOwner == "openai-compatibility/" {
		t.Fatalf("compatible owner must carry a numbered label, got %q", compatOwner)
	}
	prices, _ := decoded["prices"].(map[string]any)
	if prices["state"] != "ok" {
		t.Fatalf("prices state = %v, want ok: %s", prices["state"], response.Body.String())
	}
	priced := false
	for _, raw := range prices["items"].([]any) {
		item := raw.(map[string]any)
		if item["model"] == "compat-marker-model" && item["provider"] == compatOwner && item["state"] == "priced" {
			priced = true
		}
	}
	if !priced {
		t.Fatalf("price row must carry the same pseudonym as the catalog: %s", response.Body.String())
	}

	admin := coworkerGet(t, h.router, "/api/v1/models", adminLoginCookieFor(t, h.router))
	if !strings.Contains(admin.Body.String(), coworkerTestCompatOwner) {
		t.Fatalf("admin catalog must keep the raw owner: %s", admin.Body.String())
	}
}

// 这些测试扫描完整的响应体原文：脱敏不是靠字段名约定，而是靠响应里
// 绝不出现任何上游标识、索引、名称、邮箱、路径、base_url 或凭据材料。

func TestCoworkerResponsesContainNoForbiddenMaterial(t *testing.T) {
	stub := newCoworkerUpstreamStub()
	h := newCoworkerHarness(t, stub, 15*time.Minute)
	h.seedSyncSuccess(t)
	seedOwnershipEvents(t, h)
	if err := h.refreshAccounts(t); err != nil {
		t.Fatalf("refresh accounts: %v", err)
	}
	cookie := coworkerLoginCookieFor(t, h.router, coworkerTestUserKey)

	targets := []string{
		"/api/v1/coworker/usage/events?range=7d",
		"/api/v1/coworker/usage/overview?range=7d",
		"/api/v1/coworker/usage/overview/realtime?range=7d",
		"/api/v1/coworker/usage/analysis?range=7d",
		"/api/v1/coworker/quota",
		"/api/v1/coworker/connected-accounts",
	}
	forbidden := []string{
		// 连接账户的上游身份材料。
		"secret-auth-id", "secret-index", "@example.com",
		"auth_id", "base_url", "warmup",
		// 个人额度里永不越界的 key 元数据与用量原文。
		"topsecret-label-personal", "fp-secret-999", "fingerprint", "recent_usage",
		// 管理密钥与用户密钥绝不进任何响应。
		coworkerTestAdminKey, coworkerTestUserKey,
		// 其他用户的事件标记。
		"other-user-model-marker", "unrelated-marker-model",
	}
	for _, target := range targets {
		response := coworkerGet(t, h.router, target, cookie)
		if response.Code != http.StatusOK {
			t.Fatalf("%s status %d: %s", target, response.Code, response.Body.String())
		}
		body := response.Body.String()
		for _, needle := range forbidden {
			if strings.Contains(body, needle) {
				t.Fatalf("%s response leaks %q: %s", target, needle, body)
			}
		}
	}
}

func TestCoworkerPersonalQuotaZeroAndNullSemantics(t *testing.T) {
	stub := newCoworkerUpstreamStub()
	h := newCoworkerHarness(t, stub, 15*time.Minute)
	cookie := coworkerLoginCookieFor(t, h.router, coworkerTestUserKey)

	response := coworkerGet(t, h.router, "/api/v1/coworker/quota", cookie)
	if response.Code != http.StatusOK {
		t.Fatalf("quota status %d: %s", response.Code, response.Body.String())
	}
	body := response.Body.String()
	// 零额度 = 无限：0 必须原样呈现，绝不能被吞成 null 或缺失。
	if !strings.Contains(body, `"quota_micro_usd":0`) {
		t.Fatalf("zero quota must render as explicit zero (unlimited): %s", body)
	}
	// null = 未知：null 必须原样呈现，绝不能变成 0（否则未知被误读为无限）。
	if !strings.Contains(body, `"remaining_micro_usd":null`) {
		t.Fatalf("unknown remaining must render as explicit null: %s", body)
	}
	if !strings.Contains(body, `"weekly_quota_micro_usd":null`) {
		t.Fatalf("unknown weekly quota must render as explicit null: %s", body)
	}
}

func TestCoworkerAuthQuotasAdditiveFieldsNeverRelayed(t *testing.T) {
	stub := newCoworkerUpstreamStub()
	h := newCoworkerHarness(t, stub, 15*time.Minute)
	cookie := coworkerLoginCookieFor(t, h.router, coworkerTestUserKey)

	// 上游夹带额外字段（email/base_url）时兼容解码：只有类型化投影字段
	// 越过边界，响应里不得出现这些字段的任何痕迹。
	stub.setAccounts(3, http.StatusOK, true)
	if err := h.refreshAccounts(t); err != nil {
		t.Fatalf("additive account fields must not fail the fetch: %v", err)
	}
	response := coworkerGet(t, h.router, "/api/v1/coworker/connected-accounts", cookie)
	body := response.Body.String()
	for _, needle := range []string{"leak@example.com", "secret-upstream.internal", "secret-auth-id", "secret-index"} {
		if strings.Contains(body, needle) {
			t.Fatalf("projected response leaks %q: %s", needle, body)
		}
	}
	decoded := decodeBody(t, response)
	if incomplete, _ := decoded["incomplete"].(bool); incomplete {
		t.Fatalf("successful refresh must not be incomplete: %s", body)
	}
	items, _ := decoded["items"].([]any)
	if len(items) != 3 {
		t.Fatalf("expected 3 projected accounts, got %d: %s", len(items), body)
	}
}

// Every coworker GET route is enumerated from the live gin route table, so a
// newly mounted read is swept without editing this test. Account emails and
// credential names must never reach any body, whether the identity row is
// present (identity-table label) or absent (raw event source fallback). No
// response may carry a hash of a seeded raw name or provider either.
func TestCoworkerGetRoutesNeverLeakAccountOrCredentialNames(t *testing.T) {
	stub := newCoworkerUpstreamStub()
	h := newCoworkerHarness(t, stub, 15*time.Minute)
	h.seedSyncSuccess(t)
	seedIdentityLeakFixtures(t, h)
	runUsageAggregation(t, h)
	if err := h.refreshAccounts(t); err != nil {
		t.Fatalf("refresh accounts: %v", err)
	}
	if err := h.refreshInventory(t); err != nil {
		t.Fatalf("refresh connected inventory: %v", err)
	}
	cookie := coworkerLoginCookieFor(t, h.router, coworkerTestUserKey)

	engine, ok := h.router.(*gin.Engine)
	if !ok {
		t.Fatalf("router is %T, want *gin.Engine for route enumeration", h.router)
	}
	targets := coworkerGetRouteTargets(engine)
	if len(targets) == 0 {
		t.Fatal("route table exposes no coworker GET routes")
	}

	forbidden := []string{
		"account-owner@example.test", "authless-email@example.test",
		"credential-name-marker@example.test", "provider-name-marker",
		"source-oauth-marker", "source-apikey-marker", "@example.com",
		"inventory-auth-marker@example.test", coworkerTestCompatOwner,
	}
	nameHashes := nameDerivedHashNeedles(coworkerOwnerGroupKey("kid1"), sweepRawNames, sweepRawProviders)
	for _, target := range targets {
		response := coworkerGet(t, h.router, target, cookie)
		path := strings.SplitN(target, "?", 2)[0]
		if response.Code != http.StatusOK && !coworkerSweepStatusExceptions[path] {
			t.Fatalf("%s status %d: %s", target, response.Code, response.Body.String())
		}
		body := response.Body.String()
		for _, needle := range forbidden {
			if strings.Contains(body, needle) {
				t.Fatalf("%s response leaks %q: %s", target, needle, body)
			}
		}
		for _, needle := range nameHashes {
			if strings.Contains(body, needle) {
				t.Fatalf("%s response carries a hash of a raw name or provider (%s): %s", target, needle, body)
			}
		}
		for _, authIndex := range sweepRawAuthIndexes {
			if strings.Contains(body, authIndex) {
				t.Fatalf("%s response carries a raw auth index %q: %s", target, authIndex, body)
			}
		}
		for _, needle := range unkeyedAuthIndexHashNeedles(sweepRawAuthIndexes) {
			if strings.Contains(body, needle) {
				t.Fatalf("%s response carries an unkeyed hash of an auth index (%s): %s", target, needle, body)
			}
		}
	}

	assertSweepReadsNonEmpty(t, h.router, cookie)
}

// coworkerSweepStatusExceptions lists swept paths allowed to answer non-200.
// Each entry needs a reason; the set is empty because every route serves seeded data.
var coworkerSweepStatusExceptions = map[string]bool{}

// sweepRawNames and sweepRawProviders are the raw values seeded into the sweep
// fixtures. Their hashes are the oracle a coworker would use to confirm a guessed
// name, so no response may contain one.
var sweepRawNames = []string{
	"account-owner@example.test", "authless-email@example.test", "credential-name-marker@example.test",
	"provider-name-marker", "source-oauth-marker", "source-apikey-marker",
	"inventory-auth-marker@example.test", coworkerTestCompatOwner,
}

var sweepRawProviders = []string{"codex", "anthropic", "provider-name-marker"}

// sweepRawAuthIndexes are the auth indexes the fixtures seed. CPA derives an OAuth auth
// index from the auth file path, so a raw index or an unkeyed hash of owner and index
// lets a coworker confirm a guessed path.
var sweepRawAuthIndexes = []string{"idx-1", "idx-apikey", "idx-attributed-realtime", "idx-boundary", "idx-cost", "idx-inventory-compat", "idx-oauth", "idx-session", "secret-index", "secret-index-1", "secret-index-2"}

// unkeyedAuthIndexHashNeedles returns the hex prefixes of the unkeyed owner-and-index
// hashes the previous coworker labels used, so a regression to them fails the sweep.
func unkeyedAuthIndexHashNeedles(authIndexes []string) []string {
	needles := make([]string, 0, len(authIndexes)*2)
	for _, authIndex := range authIndexes {
		for _, input := range []string{authIndex, coworkerOwnerGroupKey("kid1") + "\x00" + authIndex, authIndex + "|"} {
			sum := sha256.Sum256([]byte(input))
			digest := hex.EncodeToString(sum[:])
			needles = append(needles, digest[:8], digest[:10], digest[:32])
		}
	}
	return needles
}

// nameDerivedHashNeedles returns hex prefixes (the pseudonym, PseudonymFor and
// session-id lengths) of sha256 over every input form the code hashes: the bare
// name, owner-scoped name, the name with the trailing "|" of PseudonymFor, and the
// authType/provider/name keys of the session and realtime identities.
func nameDerivedHashNeedles(owner string, names, providers []string) []string {
	inputs := make([]string, 0, len(names)*16+len(providers)*2)
	for _, name := range names {
		inputs = append(inputs, name, owner+"\x00"+name, name+"|", name+"|provider", name+"|quota-provider")
		for _, provider := range providers {
			for _, authType := range []string{"oauth", "api_key"} {
				inputs = append(inputs, authType+"\x00\x00"+provider+"\x00"+name, authType+"\x00"+name)
			}
		}
	}
	for _, provider := range providers {
		inputs = append(inputs, provider, owner+"\x00"+provider, provider+"|provider", provider+"|quota-provider")
	}
	needles := make([]string, 0, len(inputs)*3)
	for _, input := range inputs {
		sum := sha256.Sum256([]byte(input))
		digest := hex.EncodeToString(sum[:])
		needles = append(needles, digest[:8], digest[:10], digest[:32])
	}
	return needles
}

// The redaction assertions only prove something on paths that carry data, so the
// rollup-backed analysis, comparisons, realtime credentials and connected accounts
// must be non-empty before the sweep is trusted.
func assertSweepReadsNonEmpty(t *testing.T, router http.Handler, cookie *http.Cookie) {
	t.Helper()
	analysis := decodeBody(t, coworkerGet(t, router, "/api/v1/coworker/usage/analysis?range=7d", cookie))
	if total := sumTotalTokens(analysis); total <= 0 {
		t.Fatalf("analysis token total = %v; rollup ingestion must produce data", total)
	}
	comparisons := decodeBody(t, coworkerGet(t, router, "/api/v1/coworker/usage/overview/comparisons?range=7d", cookie))
	if items, _ := comparisons["models"].([]any); len(items) == 0 {
		t.Fatal("comparison models are empty; rollup ingestion must produce data")
	}
	realtime := decodeBody(t, coworkerGet(t, router, "/api/v1/coworker/usage/overview/realtime?range=7d", cookie))
	current, _ := realtime["current_usage"].(map[string]any)
	if items, _ := current["credentials"].([]any); len(items) == 0 {
		t.Fatal("realtime credentials are empty; the realtime fixture rows were not read")
	}
	accounts := coworkerGet(t, router, "/api/v1/coworker/connected-accounts", cookie)
	if items, _ := decodeBody(t, accounts)["items"].([]any); len(items) == 0 {
		t.Fatal("connected accounts are empty; the quota and inventory refresh did not land")
	}
	if !strings.Contains(accounts.Body.String(), "openai-compatibility/acct-") {
		t.Fatalf("connected accounts carry no joined inventory row; the inventory refresh did not land: %s", accounts.Body.String())
	}
}

func coworkerGetRouteTargets(engine *gin.Engine) []string {
	var targets []string
	for _, route := range engine.Routes() {
		if route.Method != http.MethodGet || !strings.HasPrefix(route.Path, "/api/v1/coworker") {
			continue
		}
		segments := strings.Split(route.Path, "/")
		for index, segment := range segments {
			if strings.HasPrefix(segment, ":") || strings.HasPrefix(segment, "*") {
				segments[index] = "sweep-param"
			}
		}
		targets = append(targets, strings.Join(segments, "/")+"?range=7d")
	}
	return targets
}

// seedIdentityLeakFixtures seeds owner rows whose labels would expose an account
// email or credential name: an OAuth row with no identity row (source fallback),
// an OAuth row with no auth_index (source used as the key), and OAuth/API-key
// rows backed by identity rows. Each row is seeded twice. The rollup copy sits
// 30 minutes into the previous complete hour, so rollup ingestion counts it and
// no hour boundary is near. The realtime copy sits 2 minutes in the past because
// the realtime window is relative to now; its assertions do not depend on hour edges.
func seedIdentityLeakFixtures(t *testing.T, h *coworkerHarness) {
	t.Helper()
	if err := h.db.AutoMigrate(&entities.UsageIdentity{}); err != nil {
		t.Fatalf("migrate usage identities: %v", err)
	}
	identities := []entities.UsageIdentity{
		{Name: "credential-name-marker@example.test", Identity: "idx-named-oauth", AuthType: entities.UsageIdentityAuthTypeCredential, AuthTypeName: "oauth", Type: "codex", Provider: "codex"},
		{Name: "provider-name-marker", Identity: "idx-provider-key", AuthType: entities.UsageIdentityAuthTypeAIProvider, AuthTypeName: "api_key", Type: "anthropic", Provider: "provider-name-marker"},
	}
	for index := range identities {
		if err := h.db.Create(&identities[index]).Error; err != nil {
			t.Fatalf("seed usage identity: %v", err)
		}
	}

	owner := coworkerOwnerGroupKey("kid1")
	// Production owners always have a local key row from plugin registration; rollups depend on it.
	if err := h.db.Create(&entities.CPAAPIKey{ID: 4242, APIKey: owner, KeyAlias: "alpha"}).Error; err != nil {
		t.Fatalf("seed owner key row: %v", err)
	}
	costUSD, costMicro, available, status := 0.000007, int64(7), true, "final"
	rows := []struct {
		id        int64
		authType  string
		provider  string
		source    string
		authIndex string
	}{
		{201, "oauth", "codex", "account-owner@example.test", "idx-fallback-oauth"},
		{202, "oauth", "codex", "authless-email@example.test", ""},
		{203, "oauth", "codex", "source-oauth-marker", "idx-named-oauth"},
		{204, "api_key", "anthropic", "source-apikey-marker", "idx-provider-key"},
	}
	placements := []struct {
		idOffset int64
		at       time.Time
	}{
		{0, previousCompleteHourMidpoint(time.Now())},
		{10, time.Now().Add(-2 * time.Minute)},
	}
	for _, placement := range placements {
		for _, row := range rows {
			event := entities.UsageEvent{
				ID: row.id + placement.idOffset, Timestamp: placement.at, APIGroupKey: owner,
				Model: "m-leak", ResponseModel: "m-leak", Provider: row.provider, Endpoint: "/v1/responses",
				AuthType: row.authType, Source: row.source, AuthIndex: row.authIndex,
				RequestID: fmt.Sprintf("req-leak-%d", row.id+placement.idOffset), SessionID: "sess-leak", TotalTokens: 10,
				InputTokens: 4, OutputTokens: 6, CostUSD: &costUSD, CostMicroUSD: &costMicro,
				CostAvailable: &available, CostStatus: &status,
			}
			if err := h.db.Create(&event).Error; err != nil {
				t.Fatalf("seed leak fixture event %d: %v", event.ID, err)
			}
		}
	}
}

// previousCompleteHourMidpoint returns 30 minutes into the last complete local hour,
// away from both hour edges, so rollup ingestion keeps the row deterministically.
func previousCompleteHourMidpoint(now time.Time) time.Time {
	local := now.In(time.Local)
	currentHour := time.Date(local.Year(), local.Month(), local.Day(), local.Hour(), 0, 0, 0, time.Local)
	return currentHour.Add(-time.Hour + 30*time.Minute)
}
