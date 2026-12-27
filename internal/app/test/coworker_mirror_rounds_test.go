package test

import (
	"context"
	keeperapp "cpa-usage-keeper/internal/app"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"cpa-usage-keeper/internal/config"
	"cpa-usage-keeper/internal/coworkerupstream"
	"cpa-usage-keeper/internal/cpa"
	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/helper"
	"cpa-usage-keeper/internal/pricing"
	"cpa-usage-keeper/internal/repository"
	repositorydto "cpa-usage-keeper/internal/repository/dto"
	"cpa-usage-keeper/internal/service"
	"gorm.io/gorm"
)

const (
	// mirrorCoworkerKID is the credit-manager key the coworker logs in with; the resilience
	// upstream accepts resilienceTestKey for it.
	mirrorCoworkerKID = resilienceTestKID
	// mirrorCoworkerSource is the access provider that credit-manager plugin keys carry.
	mirrorCoworkerSource = "plugin:credit-manager:credit-manager"
	// mirrorCoworkerSecretSetting is the app_settings key of the coworker pseudonym secret
	// (internal/app/coworker_pseudonym.go).
	mirrorCoworkerSecretSetting = "coworker.pseudonym_secret"
)

// mirrorCodexName is the coworker's account name of the only Codex account.
const mirrorCodexName = "Codex 1"

// mirrorCPAState is the credential list that main's upstream reports. Rounds change it
// the way CPA would: a renamed file, a removed file.
type mirrorCPAState struct {
	mu    sync.Mutex
	files []string
	// extraKeys are native keys beyond the two of mirrorCPA; they are fixed before the server starts.
	extraKeys []string
}

func (s *mirrorCPAState) set(files ...string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.files = files
}

func mirrorCredentialFile(authIndex, name, email, authType, label string) string {
	return fmt.Sprintf(`{"auth_index":%q,"name":%q,"path":"/secret/%s","email":%q,"type":%q,"provider":%q,"label":%q,"status":"active","source":"file"}`,
		authIndex, name, name, email, authType, authType, label)
}

func mirrorCodexFile() string {
	return mirrorCredentialFile("auth-codex", "codex-owner.json", "owner@example.com", "codex", "Codex Owner")
}

func mirrorClaudeFile() string {
	return mirrorCredentialFile("auth-claude", "claude-team.json", "team@example.com", "claude", "Claude Team")
}

// mirrorStatefulCPA serves the credential list and the native keys from state; every
// other path is 404, as in mirrorCPA.
func mirrorStatefulCPA(t *testing.T, state *mirrorCPAState) string {
	t.Helper()
	keys, err := json.Marshal(append([]string{"sk-native-1", "sk-native-2"}, state.extraKeys...))
	if err != nil {
		t.Fatalf("encode native keys: %v", err)
	}
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/v8/management/credentials":
			state.mu.Lock()
			body := `{"files":[` + strings.Join(state.files, ",") + `]}`
			state.mu.Unlock()
			_, _ = io.WriteString(w, body)
		case "/v8/management/config/access/api-keys":
			_, _ = w.Write(keys)
		default:
			w.WriteHeader(http.StatusNotFound)
			_, _ = io.WriteString(w, `{}`)
		}
	}))
	t.Cleanup(server.Close)
	return server.URL
}

// mirrorPluginUsageMessage is one usage record from a credit-manager plugin key.
func mirrorPluginUsageMessage(id int, at time.Time, pluginKey string) string {
	return fmt.Sprintf(`{"timestamp":%q,"provider":"codex","auth_type":"oauth","auth_index":"auth-codex","api_key":%q,`+
		`"is_native_key":false,"access_provider":%q,"model":"gpt-5.4","endpoint":"/v1/responses",`+
		`"request_id":"plugin-%d","execution_id":"plugin-exec-%d","session_id":"plugin-session-%d",`+
		`"executor_type":"CodexExecutor","source":"source-plugin","latency_ms":180,"failed":false,`+
		`"tokens":{"input_tokens":200,"output_tokens":80,"total_tokens":280}}`,
		at.UTC().Format(time.RFC3339Nano), pluginKey, mirrorCoworkerSource, id, id, id)
}

// mirrorSessionUsageMessage is one request of one session that is reported with a
// given parent. The same session id with two parents is valid CPA input.
func mirrorSessionUsageMessage(id int, at time.Time, parent string) string {
	return fmt.Sprintf(`{"timestamp":%q,"provider":"codex","auth_type":"oauth","auth_index":"auth-codex","api_key":"sk-native-1",`+
		`"model":"gpt-5.4","endpoint":"/v1/responses","request_id":"conflict-%d","execution_id":"conflict-exec-%d",`+
		`"session_id":"conflict-session","parent_session_id":%q,"executor_type":"CodexExecutor","source":"source-conflict",`+
		`"latency_ms":150,"failed":false,"tokens":{"input_tokens":50,"output_tokens":20,"total_tokens":70}}`,
		at.UTC().Format(time.RFC3339Nano), id, id, parent)
}

// withMainDatabase opens main's database through its repository and runs fn against it.
func withMainDatabase(t *testing.T, cfg config.Config, fn func(db *gorm.DB)) {
	t.Helper()
	db, err := repository.OpenDatabase(cfg)
	if err != nil {
		t.Fatalf("open main database: %v", err)
	}
	defer closeDatabasePoolTestDB(t, db)
	fn(db)
}

// newMainSyncService is main's sync service over the given upstream and clock.
func newMainSyncService(db *gorm.DB, cpaURL string, now time.Time) *service.SyncService {
	return service.NewSyncServiceWithOptions(db, service.SyncServiceOptions{
		BaseURL:            cpaURL,
		Client:             cpa.NewClient(cpaURL, "test-only", 5*time.Second, false),
		PricingCatalog:     pricing.NewCatalog(pricing.EmptySnapshot()),
		CredentialMetadata: &service.CredentialMetadataCoordinator{},
		Now:                func() time.Time { return now },
	})
}

// runMainMetadataSync runs main's own metadata sync against the stateful upstream.
func runMainMetadataSync(t *testing.T, cfg config.Config, cpaURL string, now time.Time) {
	t.Helper()
	withMainDatabase(t, cfg, func(db *gorm.DB) {
		if err := newMainSyncService(db, cpaURL, now).SyncMetadata(context.Background()); err != nil && !strings.HasPrefix(err.Error(), "fetch provider metadata") {
			t.Fatalf("main metadata sync: %v", err)
		}
	})
}

// fillMainRoundEvents adds, through main's inbox and services, plugin-key events, one
// session whose requests name two parents, old events for the archive round, and a
// codex quota history.
func fillMainRoundEvents(t *testing.T, cfg config.Config, cpaURL string, now time.Time) {
	t.Helper()
	pluginKey := "cmk:" + mirrorCoworkerKID
	var inputs []repositorydto.RedisInboxInsert
	add := func(raw string) {
		inputs = append(inputs, repositorydto.RedisInboxInsert{Source: "redis_subscribe:usage", RawMessage: raw, PoppedAt: now})
	}
	for id := 101; id <= 104; id++ {
		add(mirrorPluginUsageMessage(id, now.Add(-time.Duration(id-100)*time.Minute), pluginKey))
	}
	parents := []string{"parent-a", "parent-b"}
	for id := 201; id <= 204; id++ {
		add(mirrorSessionUsageMessage(id, now.Add(-time.Duration(id-200)*time.Minute), parents[id%2]))
	}
	for id := 301; id <= 302; id++ {
		add(mirrorUsageMessage(id, now.Add(-120*24*time.Hour-time.Duration(id)*time.Minute), "sk-native-1", "auth-codex", "oauth", "gpt-5.4", false))
	}
	withMainDatabase(t, cfg, func(db *gorm.DB) {
		if _, err := repository.InsertRedisUsageInboxMessages(db, inputs); err != nil {
			t.Fatalf("insert round usage inbox: %v", err)
		}
		if _, err := newMainSyncService(db, cpaURL, now).ProcessRedisUsageInbox(context.Background()); err != nil {
			t.Fatalf("process round usage inbox: %v", err)
		}
		// Main's plugin-key runner registers keys after the sync service notifies it; the
		// fill runs without that runner, so it calls the registration main's runner calls.
		pluginIdentity := entities.PluginAPIKeyIdentity{APIGroupKey: helper.PluginAPIKeyGroupKey(mirrorCoworkerSource, pluginKey), AccessProvider: mirrorCoworkerSource}
		if _, err := repository.RegisterPluginAPIKeys(context.Background(), db, []entities.PluginAPIKeyIdentity{pluginIdentity}); err != nil {
			t.Fatalf("register plugin key: %v", err)
		}
		var observations []repositorydto.CodexMainQuotaObservation
		for _, sample := range []struct {
			ago       time.Duration
			remaining int
		}{{30 * time.Minute, 90}, {20 * time.Minute, 70}} {
			observed := now.Add(-sample.ago)
			observations = append(observations, repositorydto.CodexMainQuotaObservation{
				Provider: "codex", AuthIndex: "auth-codex", WindowRole: "primary", WindowSeconds: 18000,
				ResetAt: now.Add(4 * time.Hour), ResetAtSource: "absolute", RemainingPercent: sample.remaining,
				FirstObservedAt: observed, LastObservedAt: observed, ObservationCount: 1, SubscriptionPlan: "plus",
			})
		}
		if err := repository.WriteCodexMainQuotaObservations(context.Background(), db, observations); err != nil {
			t.Fatalf("write codex quota history: %v", err)
		}
	})
}

// mirrorScalar reads one integer from main's database; statements are fixed strings.
func mirrorScalar(t *testing.T, db *gorm.DB, query string, args ...any) int64 {
	t.Helper()
	var value int64
	if err := db.Raw(query, args...).Scan(&value).Error; err != nil {
		t.Fatalf("scalar %q: %v", query, err)
	}
	return value
}

// mirrorRequest sends one authenticated request and requires the status to be as expected.
func mirrorRequest(t *testing.T, method, target string, cookie *http.Cookie, body string, want int) {
	t.Helper()
	request, err := http.NewRequest(method, target, strings.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	request.Header.Set("Content-Type", "application/json")
	request.Header.Set("X-CPA-Usage-Keeper-Request", "fetch")
	request.AddCookie(cookie)
	response, err := (&http.Client{Timeout: 5 * time.Second}).Do(request)
	if err != nil {
		t.Fatal(err)
	}
	_ = response.Body.Close()
	if response.StatusCode != want {
		t.Fatalf("%s %s = %d, want %d", method, target, response.StatusCode, want)
	}
}

// mirrorCoworkerLogin signs in with the credit-manager key and returns the session cookie.
func mirrorCoworkerLogin(t *testing.T, baseURL string) *http.Cookie {
	t.Helper()
	request, err := http.NewRequest(http.MethodPost, baseURL+"/api/v1/auth/coworker-login", strings.NewReader(fmt.Sprintf(`{"key":%q}`, resilienceTestKey)))
	if err != nil {
		t.Fatal(err)
	}
	request.Header.Set("Content-Type", "application/json")
	request.Header.Set("X-CPA-Usage-Keeper-Request", "fetch")
	response, err := (&http.Client{Timeout: 3 * time.Second}).Do(request)
	if err != nil {
		t.Fatal(err)
	}
	_ = response.Body.Close()
	if response.StatusCode != http.StatusOK || len(response.Cookies()) == 0 {
		t.Fatalf("coworker login = %d, cookies=%d", response.StatusCode, len(response.Cookies()))
	}
	return response.Cookies()[0]
}

// mirrorPseudonymizer returns the coworker's own pseudonym key from its database.
func mirrorPseudonymizer(t *testing.T, rt mirrorRuntimes) *coworkerupstream.Pseudonymizer {
	t.Helper()
	setting, found, err := repository.GetAppSetting(context.Background(), rt.coworker.DB, mirrorCoworkerSecretSetting)
	if err != nil || !found || setting.Value == nil {
		t.Fatalf("load coworker pseudonym secret: found=%t err=%v", found, err)
	}
	var secret string
	if err := json.Unmarshal([]byte(*setting.Value), &secret); err != nil {
		t.Fatalf("decode coworker pseudonym secret: %v", err)
	}
	pseudonyms, err := coworkerupstream.NewPseudonymizer([]byte(secret))
	if err != nil {
		t.Fatalf("build pseudonymizer: %v", err)
	}
	return pseudonyms
}

// replaceMirrorStrings returns value with every string equal to a key replaced by its value.
func replaceMirrorStrings(value any, replacements map[string]string) any {
	switch typed := value.(type) {
	case map[string]any:
		out := make(map[string]any, len(typed))
		for key, item := range typed {
			out[key] = replaceMirrorStrings(item, replacements)
		}
		return out
	case []any:
		out := make([]any, len(typed))
		for index, item := range typed {
			out[index] = replaceMirrorStrings(item, replacements)
		}
		return out
	case string:
		if replacement, ok := replacements[typed]; ok {
			return replacement
		}
		return typed
	default:
		return value
	}
}

// mirrorRoundWindow returns the hour window used by the admin comparisons.
func mirrorRoundWindow(now time.Time) string {
	hour := now.UTC().Truncate(time.Hour)
	return fmt.Sprintf("range=custom&unit=hour&start=%s&end=%s",
		hour.Add(-22*time.Hour).Format(time.RFC3339), hour.Format(time.RFC3339))
}

// mirrorDayWindow is a custom day range of the given number of days ending today (UTC).
func mirrorDayWindow(now time.Time, days int) string {
	today := now.UTC().Truncate(24 * time.Hour)
	return fmt.Sprintf("range=custom&unit=day&start=%s&end=%s",
		today.AddDate(0, 0, -days).Format(time.DateOnly), today.Format(time.DateOnly))
}

// mirrorLongWindow covers the archived events, which are older than the event lists' 30-day limit.
func mirrorLongWindow(now time.Time) string {
	return mirrorDayWindow(now, 200)
}

// mirrorAdminRoutes is every synced admin route, over the short and the long window.
func mirrorAdminRoutes(now time.Time, claudeAccount bool) []string {
	short, long := mirrorRoundWindow(now), mirrorLongWindow(now)
	routes := []string{
		"/api/v1/usage/overview?" + short,
		"/api/v1/usage/overview/comparisons?" + short,
		"/api/v1/usage/overview/realtime",
		"/api/v1/usage/analysis?" + short,
		"/api/v1/usage/analysis/latency?" + short,
		"/api/v1/usage/activity?" + short,
		"/api/v1/usage/events?" + short,
		"/api/v1/usage/events?" + mirrorDayWindow(now, 29),
		"/api/v1/usage/overview?" + long,
		"/api/v1/usage/analysis?" + long,
		"/api/v1/usage/events/filters/models?" + short,
		"/api/v1/usage/events/filters/sources?" + short,
		"/api/v1/usage/sessions?" + short,
		"/api/v1/usage/identities",
		"/api/v1/usage/api-keys",
		"/api/v1/usage/api-keys/options",
		"/api/v1/usage/api-keys/settings",
		"/api/v1/quota/history/auth-codex",
	}
	if claudeAccount {
		routes = append(routes, "/api/v1/quota/history/auth-claude")
	}
	return routes
}

// mirrorCoworkerRoutes are the coworker's own usage routes, compared with main filtered
// to the coworker key.
func mirrorCoworkerRoutes(now time.Time) []string {
	short := mirrorRoundWindow(now)
	return []string{
		"/api/v1/usage/overview?" + short,
		"/api/v1/usage/overview/comparisons?" + short,
		"/api/v1/usage/overview/realtime",
		"/api/v1/usage/analysis?" + short,
		"/api/v1/usage/analysis/latency?" + short,
		"/api/v1/usage/activity?" + short,
		"/api/v1/usage/events?" + short,
		"/api/v1/usage/events?" + mirrorDayWindow(now, 29),
		"/api/v1/usage/events/filters/models?" + short,
		"/api/v1/usage/events/filters/sources?" + short,
		"/api/v1/usage/sessions?" + short,
	}
}

// mirrorCoworkerMapping turns main's answer for the coworker key into the answer the
// coworker must show. Each rule repeats one derivation the coworker makes from the same
// input, so whatever still differs after the mapping is a real difference.
type mirrorCoworkerMapping struct {
	owner      string
	keyRowID   int64
	pseudonyms *coworkerupstream.Pseudonymizer
	// names are main's account names and labels for the owner's credential, which the coworker shows as its account name.
	names []string
	// ids maps main's session and source ids to the coworker's ids for the same session or source.
	ids map[string]string
}

// newMirrorCoworkerMapping derives the coworker's ids for the owner's sessions and sources.
// Main derives a session id as opaque(group + NUL + root), the coworker as a pseudonym of the
// same pair; a source id is opaque(identity key), the coworker's identity key being a filter token.
func newMirrorCoworkerMapping(owner string, keyRowID int64, pseudonyms *coworkerupstream.Pseudonymizer, roots []string) mirrorCoworkerMapping {
	// Main keys a session source on authType NUL authIndex; the coworker on its filter token.
	ids := map[string]string{
		mirrorOpaqueID("oauth\x00auth-codex"): mirrorOpaqueID(pseudonyms.FilterToken(owner, "auth-codex")),
	}
	for _, root := range roots {
		ids[mirrorOpaqueID(owner+"\x00"+root)] = pseudonyms.Label("session", owner+"\x00"+root)
	}
	return mirrorCoworkerMapping{
		owner: owner, keyRowID: keyRowID, pseudonyms: pseudonyms, ids: ids,
		names: []string{"Codex Owner", "codex-owner.json", "owner@example.com", "auth-codex", "Codex Renamed", "codex-renamed.json"},
	}
}

// mirrorOpaqueID is the session id derivation of internal/api (usageSessionOpaqueID).
func mirrorOpaqueID(value string) string {
	sum := sha256.Sum256([]byte(value))
	return hex.EncodeToString(sum[:16])
}

// apply maps one answer. field is the JSON key the value sits under; route is the request path.
func (m mirrorCoworkerMapping) apply(value any, field, route string) any {
	switch typed := value.(type) {
	case map[string]any:
		out := make(map[string]any, len(typed))
		ownKey := strconv.FormatInt(m.keyRowID, 10)
		for key, item := range typed {
			if field == "api_key_labels" {
				// The label map is keyed by api key id and lists every key in the range on main;
				// the coworker lists its own key only, under id 0.
				if key != ownKey {
					continue
				}
				out["0"] = m.apply(item, key, route)
				continue
			}
			out[key] = m.apply(item, key, route)
		}
		return out
	case []any:
		items := make([]any, 0, len(typed))
		for _, item := range typed {
			if field == "sources" && strings.Contains(route, "/filters/sources") {
				// The coworker lists only the owner's sources; main lists every source.
				if source, ok := item.(map[string]any); !ok || source["value"] != "auth-codex" {
					continue
				}
			}
			items = append(items, m.apply(item, field, route))
		}
		return items
	case string:
		return m.mapString(typed, field)
	case float64:
		// The coworker zeroes the row id of its own key, so no id reaches its answers.
		if (field == "key" || field == "api_key" || field == "api_keys") && typed == float64(m.keyRowID) {
			return float64(0)
		}
		return typed
	default:
		return value
	}
}

func (m mirrorCoworkerMapping) mapString(value, field string) string {
	if coworkerID, ok := m.ids[value]; ok && field == "id" {
		return coworkerID
	}
	// The coworker zeroes the row id of its own key, so no id reaches its answers.
	if value == strconv.FormatInt(m.keyRowID, 10) && (field == "key" || field == "api_key" || field == "api_keys") {
		return "0"
	}
	if value == "Third-party Identity #"+strconv.FormatInt(m.keyRowID, 10) {
		return "Third-party Identity #0"
	}
	if value == "auth-codex" && (field == "auth_index" || field == "value" || field == "key") {
		return m.pseudonyms.FilterToken(m.owner, "auth-codex")
	}
	// Analysis keys are redacted, on the coworker from its filter token instead of the auth index.
	if value == helper.RedactSensitiveValue("auth-codex") {
		return helper.RedactSensitiveValue(m.pseudonyms.FilterToken(m.owner, "auth-codex"))
	}
	for _, name := range m.names {
		if value == name {
			return mirrorCodexName
		}
	}
	return value
}

// mirrorCoworkerDiffs compares the coworker's answer with main's answer for the coworker key.
func mirrorCoworkerDiffs(t *testing.T, rt mirrorRuntimes, route string, mapping mirrorCoworkerMapping) []string {
	t.Helper()
	separator := "&"
	if !strings.Contains(route, "?") {
		separator = "?"
	}
	mainAnswer := mirrorGetJSON(t, rt.mainURL, rt.mainCookie, route+separator+"api_key_id="+strconv.FormatInt(mapping.keyRowID, 10))
	coworkerRoute := strings.Replace(route, "/api/v1/usage/", "/api/v1/coworker/usage/", 1)
	coworkerAnswer := mirrorGetJSON(t, rt.coworkerURL, rt.coworkerCookie, coworkerRoute)
	var diffs []string
	mappedMain := mapping.apply(mainAnswer, "", route)
	diffMirrorJSON(route, mappedMain, coworkerAnswer, &diffs)
	return diffs
}

// compareMirrorCoworkerRoutes polls the coworker routes until they match main's key-filtered answers.
func compareMirrorCoworkerRoutes(t *testing.T, rt mirrorRuntimes, routes []string, mapping mirrorCoworkerMapping, timeout time.Duration) {
	t.Helper()
	deadline := time.Now().Add(timeout)
	pending := routes
	last := map[string][]string{}
	for len(pending) > 0 {
		var stillDiffering []string
		for _, route := range pending {
			diffs := mirrorCoworkerDiffs(t, rt, route, mapping)
			last[route] = diffs
			if len(diffs) > 0 {
				stillDiffering = append(stillDiffering, route)
			}
		}
		if len(stillDiffering) == 0 || time.Now().After(deadline) {
			break
		}
		pending = stillDiffering
		time.Sleep(200 * time.Millisecond)
	}
	for _, route := range routes {
		reportMirrorDiffs(t, route, last[route], true)
	}
}

// mirrorRoundRoots are the root session ids of the owner's plugin-key requests.
func mirrorRoundRoots() []string {
	return []string{"plugin-session-101", "plugin-session-102", "plugin-session-103", "plugin-session-104"}
}

// TestCoworkerMirrorAcceptanceRounds runs main through a second round of changes and a
// third round without changes, with the conflicting-parent session and the plugin key in
// the data. Admin answers are compared in every round; the coworker's own routes are
// compared with main's answers filtered to the coworker key.
func TestCoworkerMirrorAcceptanceRounds(t *testing.T) {
	now := time.Now().UTC().Truncate(time.Second)
	dir := t.TempDir()
	state := &mirrorCPAState{}
	state.set(mirrorCodexFile(), mirrorClaudeFile())
	cpaURL := mirrorStatefulCPA(t, state)
	mainDB := filepath.Join(dir, "main.db")

	mainCfg := pricingRuntimeConfig(t)
	mainCfg.SQLitePath = mainDB
	mainCfg.WorkDir = dir
	mainCfg.CPABaseURL = cpaURL
	mainCfg.RedisQueueBatchSize = 100
	fillMainThroughServices(t, mainCfg, cpaURL, now)
	fillMainRoundEvents(t, mainCfg, cpaURL, now)

	rt := startMirrorRuntimes(t, dir, mainDB, mainDB, cpaURL)
	waitMirrorFresh(t, rt.coworkerURL, rt.coworkerCookie, mirrorSyntheticTimeout)
	waitMirrorRollups(t, rt.coworker, mirrorSyntheticTimeout)

	coworkerKey := helper.PluginAPIKeyGroupKey(mirrorCoworkerSource, "cmk:"+mirrorCoworkerKID)
	var keyRowID int64
	withMainDatabase(t, mainCfg, func(db *gorm.DB) {
		keyRowID = mirrorScalar(t, db, `SELECT COALESCE(MAX(id), 0) FROM cpa_api_keys WHERE api_key = ?`, coworkerKey)
	})
	if keyRowID == 0 {
		t.Fatal("main did not register the coworker's plugin key; the key-scoped comparison cannot run")
	}
	coworkerRT := rt
	coworkerRT.coworkerCookie = mirrorCoworkerLogin(t, rt.coworkerURL)
	mapping := newMirrorCoworkerMapping(coworkerKey, keyRowID, mirrorPseudonymizer(t, rt), mirrorRoundRoots())

	// Round one: the snapshot-shaped data as main ingested it.
	compareMirrorRoutes(t, rt, mirrorAdminRoutes(now, true), mirrorSyntheticTimeout, true)
	compareMirrorCoworkerRoutes(t, coworkerRT, mirrorCoworkerRoutes(now), mapping, mirrorSyntheticTimeout)

	// Round two: main changes through its own routes, services and a changed upstream.
	withMainDatabase(t, mainCfg, func(db *gorm.DB) {
		keyID := mirrorScalar(t, db, `SELECT MIN(id) FROM cpa_api_keys WHERE source_type = 'native'`)
		mirrorRequest(t, http.MethodPatch, fmt.Sprintf("%s/api/v1/usage/api-keys/%d", rt.mainURL, keyID), rt.mainCookie, `{"keyAlias":"renamed alias"}`, http.StatusOK)
		cycleID := mirrorScalar(t, db, `SELECT MIN(id) FROM quota_cycles WHERE auth_index = 'auth-codex'`)
		plan := "team"
		if _, err := repository.SetQuotaCyclePlan(context.Background(), db, "auth-codex", cycleID, &plan); err != nil {
			t.Fatalf("edit quota cycle plan: %v", err)
		}
		observed := now.Add(time.Minute)
		if err := repository.WriteCodexMainQuotaObservations(context.Background(), db, []repositorydto.CodexMainQuotaObservation{{
			Provider: "codex", AuthIndex: "auth-codex", WindowRole: "primary", WindowSeconds: 18000,
			ResetAt: now.Add(4 * time.Hour), ResetAtSource: "absolute", RemainingPercent: 40,
			FirstObservedAt: observed, LastObservedAt: observed, ObservationCount: 1, SubscriptionPlan: "team",
		}}); err != nil {
			t.Fatalf("write new quota segment: %v", err)
		}
		if err := service.NewErrorEventService(db).StoreErrorEvent(context.Background(),
			fmt.Sprintf(`{"timestamp":%q,"provider":"codex","model":"gpt-5.4","auth_index":"auth-codex","status_code":500}`, now.Add(-time.Minute).UTC().Format(time.RFC3339Nano)), now); err != nil {
			t.Fatalf("store second error event: %v", err)
		}
		if _, err := repository.ArchiveExpiredUsageEvents(context.Background(), db, now); err != nil {
			t.Fatalf("archive expired events: %v", err)
		}
		if archived := mirrorScalar(t, db, `SELECT COUNT(*) FROM usage_events_archive`); archived == 0 {
			t.Fatal("no events were moved to the archive; the archive case did not run")
		}
	})
	// The observation above bypasses main's services, so wake main's aggregation as those writers do, and wait until the cycle is recalculated.
	rt.main.UsageAggregation.(interface{ NotifyQuotaHistoryChanged() }).NotifyQuotaHistoryChanged()
	waitMainQuotaCyclesClean(t, rt.main, mirrorSyntheticTimeout)

	// Rename the Codex credential and remove the Claude credential, then let main's metadata sync see both.
	state.set(mirrorCredentialFile("auth-codex", "codex-renamed.json", "owner@example.com", "codex", "Codex Renamed"))
	runMainMetadataSync(t, mainCfg, cpaURL, now)

	compareMirrorRoutes(t, rt, mirrorAdminRoutes(now, false), mirrorSyntheticTimeout, true)
	compareMirrorCoworkerRoutes(t, coworkerRT, mirrorCoworkerRoutes(now), mapping, mirrorSyntheticTimeout)

	// Round three: nothing changes on main, so no copied table may change on the coworker.
	coworkerDB := filepath.Join(dir, "coworker.db")
	before := mirrorCopiedTableDigests(t, coworkerDB)
	time.Sleep(3 * time.Second)
	after := mirrorCopiedTableDigests(t, coworkerDB)
	for table, digest := range before {
		if after[table] != digest {
			t.Errorf("unchanged round wrote to %s", table)
		}
	}
}

// mirrorCopiedTableDigests returns a digest per copied table of the coworker database.
func mirrorCopiedTableDigests(t *testing.T, path string) map[string]string {
	t.Helper()
	digests := map[string]string{}
	for _, table := range []string{"usage_events", "usage_events_archive", "cpa_api_keys", "usage_identities", "quota_cycles", "quota_percent_segments", "error_events"} {
		_, digest := mirrorTableDigest(t, path, table)
		digests[table] = digest
	}
	return digests
}

// waitMainQuotaCyclesClean waits until main's aggregation has recalculated every dirty quota cycle.
func waitMainQuotaCyclesClean(t *testing.T, main *keeperapp.App, timeout time.Duration) {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for {
		var dirty int64
		if err := main.DB.Raw(`SELECT COUNT(*) FROM quota_cycles WHERE dirty = 1`).Row().Scan(&dirty); err != nil {
			t.Fatalf("read dirty quota cycles on main: %v", err)
		}
		if dirty == 0 {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("main still has %d dirty quota cycles", dirty)
		}
		time.Sleep(200 * time.Millisecond)
	}
}
