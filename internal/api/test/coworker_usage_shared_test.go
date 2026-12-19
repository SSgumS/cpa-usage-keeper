package test

import (
	"context"
	"fmt"
	"net/http"
	"net/url"
	"sort"
	"strings"
	"testing"
	"time"

	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/poller"
)

// The source option value is the filter key: selecting it must return exactly the
// owner's rows for that auth_index, even when another owner shares the same value.
func TestCoworkerSourceFilterRoundTripStaysOwnerScoped(t *testing.T) {
	stub := newCoworkerUpstreamStub()
	h := newCoworkerHarness(t, stub, 15*time.Minute)
	h.seedSyncSuccess(t)
	seedOwnershipEvents(t, h)
	seedOwnerOAuthSourceEvent(t, h, coworkerOwnerGroupKey("kid1"))
	cookie := coworkerLoginCookieFor(t, h.router, coworkerTestUserKey)

	options := coworkerGet(t, h.router, "/api/v1/coworker/usage/events/filters/sources", cookie)
	if options.Code != http.StatusOK {
		t.Fatalf("source options status %d: %s", options.Code, options.Body.String())
	}
	sources, _ := decodeBody(t, options)["sources"].([]any)
	if len(sources) == 0 {
		t.Fatalf("source options empty: %s", options.Body.String())
	}
	for _, raw := range sources {
		option := raw.(map[string]any)
		value, _ := option["value"].(string)
		if value == "" {
			t.Fatalf("source option missing value: %v", option)
		}
		response := coworkerGet(t, h.router, "/api/v1/coworker/usage/events?range=7d&source="+url.QueryEscape(value), cookie)
		if response.Code != http.StatusOK {
			t.Fatalf("source %q filter status %d: %s", value, response.Code, response.Body.String())
		}
		body := decodeBody(t, response)
		events, _ := body["events"].([]any)
		if total, _ := body["total_count"].(float64); int(total) != len(events) {
			t.Fatalf("source %q total_count %v != returned %d events", value, total, len(events))
		}
		for _, item := range events {
			event := item.(map[string]any)
			if event["auth_index"] != value {
				t.Fatalf("source %q returned event with auth_index %v", value, event["auth_index"])
			}
			if model, _ := event["model"].(string); model == "other-user-model-marker" || model == "unrelated-marker-model" {
				t.Fatalf("source %q leaked another owner's event %s", value, model)
			}
		}
	}
}

// key_label is the owner's alias and nothing else: no local row ID, and the
// field is omitted entirely when the owner's local row has no alias.
func TestCoworkerKeyLabelIsAliasOnly(t *testing.T) {
	owner := coworkerOwnerGroupKey("kid1")

	t.Run("alias returned without row id", func(t *testing.T) {
		stub := newCoworkerUpstreamStub()
		h := newCoworkerHarness(t, stub, 15*time.Minute)
		h.seedSyncSuccess(t)
		if err := h.db.Create(&entities.CPAAPIKey{ID: 4242, APIKey: owner, KeyAlias: "alpha"}).Error; err != nil {
			t.Fatalf("seed owner key row: %v", err)
		}
		cookie := coworkerLoginCookieFor(t, h.router, coworkerTestUserKey)
		body := decodeBody(t, coworkerGet(t, h.router, "/api/v1/coworker/usage/status", cookie))
		if label := body["key_label"]; label != "alpha" {
			t.Fatalf("key_label = %v, want alpha", label)
		}
	})

	t.Run("omitted without alias", func(t *testing.T) {
		stub := newCoworkerUpstreamStub()
		h := newCoworkerHarness(t, stub, 15*time.Minute)
		h.seedSyncSuccess(t)
		if err := h.db.Create(&entities.CPAAPIKey{ID: 4243, APIKey: owner}).Error; err != nil {
			t.Fatalf("seed owner key row: %v", err)
		}
		cookie := coworkerLoginCookieFor(t, h.router, coworkerTestUserKey)
		response := coworkerGet(t, h.router, "/api/v1/coworker/usage/status", cookie)
		if response.Code != http.StatusOK {
			t.Fatalf("status %d: %s", response.Code, response.Body.String())
		}
		if _, present := decodeBody(t, response)["key_label"]; present {
			t.Fatalf("key_label must be omitted without alias: %s", response.Body.String())
		}
		if strings.Contains(response.Body.String(), "4243") {
			t.Fatalf("status leaked local row id: %s", response.Body.String())
		}
	})
}

// The shared coworker reads must agree with Admin's view of the same key for the
// same range: the owner's CPA key row drives Admin, the session drives coworker.
func TestCoworkerSharedReadsMatchAdminForLockedKey(t *testing.T) {
	stub := newCoworkerUpstreamStub()
	h := newCoworkerHarness(t, stub, 15*time.Minute)
	h.seedSyncSuccess(t)
	seedOwnershipEvents(t, h)
	seedLatency(t, h, 1, 110, 20)
	seedLatency(t, h, 2, 240, 40)
	seedLatency(t, h, 3, 330, 60)
	owner := coworkerOwnerGroupKey("kid1")
	if err := h.db.Create(&entities.CPAAPIKey{ID: 4242, APIKey: owner, KeyAlias: "alpha"}).Error; err != nil {
		t.Fatalf("seed owner key row: %v", err)
	}
	runUsageAggregation(t, h)
	adminCookie := adminLoginCookieFor(t, h.router)
	coworkerCookie := coworkerLoginCookieFor(t, h.router, coworkerTestUserKey)

	adminOverview := decodeBody(t, coworkerGet(t, h.router, "/api/v1/usage/overview?range=7d&api_key_id=4242", adminCookie))
	coworkerOverview := decodeBody(t, coworkerGet(t, h.router, "/api/v1/coworker/usage/overview?range=7d", coworkerCookie))
	if a, c := adminOverview["usage"].(map[string]any)["total_requests"], coworkerOverview["usage"].(map[string]any)["total_requests"]; a != c || a != float64(3) {
		t.Fatalf("overview total_requests admin=%v coworker=%v, want both 3", a, c)
	}

	adminEvents := decodeBody(t, coworkerGet(t, h.router, "/api/v1/usage/events?range=7d&api_key_id=4242", adminCookie))
	coworkerEvents := decodeBody(t, coworkerGet(t, h.router, "/api/v1/coworker/usage/events?range=7d", coworkerCookie))
	if a, c := adminEvents["total_count"], coworkerEvents["total_count"]; a != c {
		t.Fatalf("events total_count admin=%v coworker=%v", a, c)
	}

	adminLatency := decodeBody(t, coworkerGet(t, h.router, "/api/v1/usage/analysis/latency?range=7d&api_key_id=4242", adminCookie))
	coworkerLatency := decodeBody(t, coworkerGet(t, h.router, "/api/v1/coworker/usage/analysis/latency?range=7d", coworkerCookie))
	wantLatencies := []float64{110, 240, 330}
	if got := latencyValues(adminLatency); !equalFloats(got, wantLatencies) {
		t.Fatalf("admin latency points = %v, want %v", got, wantLatencies)
	}
	if got := latencyValues(coworkerLatency); !equalFloats(got, wantLatencies) {
		t.Fatalf("coworker latency points = %v, want %v", got, wantLatencies)
	}

	// Owner rows: m-a 150 and 260, m-b 370 => 780 tokens; the unrelated key and other owner are excluded.
	const wantOwnerTokens = 780
	adminAnalysis := decodeBody(t, coworkerGet(t, h.router, "/api/v1/usage/analysis?range=7d&api_key_id=4242", adminCookie))
	coworkerAnalysis := decodeBody(t, coworkerGet(t, h.router, "/api/v1/coworker/usage/analysis?range=7d", coworkerCookie))
	for name, analysis := range map[string]map[string]any{"admin": adminAnalysis, "coworker": coworkerAnalysis} {
		if total := sumTotalTokens(analysis); total != wantOwnerTokens {
			t.Fatalf("%s analysis token_usage total = %v, want %d", name, total, wantOwnerTokens)
		}
		wantModels := map[string]float64{"m-a": 410, "m-b": 370}
		if got := usageTotalsByModel(analysis); !equalModelTotals(got, wantModels) {
			t.Fatalf("%s model_usage totals = %v, want %v", name, got, wantModels)
		}
	}
}

// seedLatency gives an existing event real latency and TTFT so the latency rollup
// and the latency endpoint have samples to report.
func seedLatency(t *testing.T, h *coworkerHarness, id, latencyMS, ttftMS int64) {
	t.Helper()
	if err := h.db.Model(&entities.UsageEvent{}).Where("id = ?", id).Updates(map[string]any{"latency_ms": latencyMS, "ttft_ms": ttftMS}).Error; err != nil {
		t.Fatalf("seed latency for event %d: %v", id, err)
	}
}

// runUsageAggregation performs the same rollup ingestion the poller runs, so the
// analysis and latency reads observe the seeded events rather than empty tables.
func runUsageAggregation(t *testing.T, h *coworkerHarness) {
	t.Helper()
	if _, err := poller.NewUsageAggregationRunner(h.db).RunOnce(context.Background()); err != nil {
		t.Fatalf("run usage aggregation: %v", err)
	}
}

func usageTotalsByModel(body map[string]any) map[string]float64 {
	totals := map[string]float64{}
	usage, _ := body["model_usage"].(map[string]any)
	series, _ := usage["series"].([]any)
	for _, raw := range series {
		item, ok := raw.(map[string]any)
		if !ok {
			continue
		}
		model, _ := item["model"].(string)
		values, _ := item["total_tokens"].([]any)
		for _, value := range values {
			number, _ := value.(float64)
			totals[model] += number
		}
	}
	return totals
}

func latencyValues(body map[string]any) []float64 {
	points, _ := body["points"].([]any)
	values := make([]float64, 0, len(points))
	for _, raw := range points {
		if point, ok := raw.(map[string]any); ok {
			latency, _ := point["latency_ms"].(float64)
			values = append(values, latency)
		}
	}
	sort.Float64s(values)
	return values
}

func equalFloats(a, b []float64) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

func equalModelTotals(got, want map[string]float64) bool {
	if len(got) != len(want) {
		return false
	}
	for model, total := range want {
		if got[model] != total {
			return false
		}
	}
	return true
}

func sumTotalTokens(body map[string]any) float64 {
	buckets, _ := body["token_usage"].([]any)
	var total float64
	for _, raw := range buckets {
		if bucket, ok := raw.(map[string]any); ok {
			value, _ := bucket["total_tokens"].(float64)
			total += value
		}
	}
	return total
}

// Rows rotated into the archive must stay visible to their owner on the shared
// events and overview reads, and invisible to every other owner.
func TestCoworkerSharedReadsIncludeArchivedOwnerRows(t *testing.T) {
	stub := newCoworkerUpstreamStub()
	h := newCoworkerHarness(t, stub, 15*time.Minute)
	h.seedSyncSuccess(t)
	owner := coworkerOwnerGroupKey("kid1")
	other := coworkerOwnerGroupKey("kid2")
	h.seedEvent(t, 1, owner, "m-hot", 100, 50)
	h.seedEvent(t, 2, owner, "m-archived-marker", 200, 60)
	h.seedEvent(t, 3, other, "other-archived-marker", 9, 9)
	seedLatency(t, h, 1, 120, 30)
	seedLatency(t, h, 2, 300, 50)
	seedLatency(t, h, 3, 10, 5)
	// Production owners always have a local key row from plugin registration; rollups depend on it.
	if err := h.db.Create(&entities.CPAAPIKey{ID: 4242, APIKey: owner, KeyAlias: "alpha"}).Error; err != nil {
		t.Fatalf("seed owner key row: %v", err)
	}
	// Ingest before archiving, as production does: rollups keep the archived rows' contribution.
	runUsageAggregation(t, h)
	for _, id := range []int64{2, 3} {
		if err := h.db.Exec(`INSERT INTO usage_events_archive SELECT * FROM usage_events WHERE id = ?`, id).Error; err != nil {
			t.Fatalf("archive event %d: %v", id, err)
		}
		if err := h.db.Exec(`DELETE FROM usage_events WHERE id = ?`, id).Error; err != nil {
			t.Fatalf("delete hot event %d: %v", id, err)
		}
	}
	cookie := coworkerLoginCookieFor(t, h.router, coworkerTestUserKey)

	// Owner: 100+50 hot and 200+60 archived => 410 tokens over two events.
	const wantOwnerTokens = 410
	events := coworkerGet(t, h.router, "/api/v1/coworker/usage/events?range=7d", cookie)
	body := events.Body.String()
	if strings.Contains(body, "other-archived-marker") {
		t.Fatal("archived other-owner rows leaked through the events union")
	}
	if !strings.Contains(body, "m-archived-marker") || !strings.Contains(body, "m-hot") {
		t.Fatalf("owner hot and archived events must both be visible: %s", body)
	}
	eventsBody := decodeBody(t, events)
	if total := eventsBody["total_count"]; total != float64(2) {
		t.Fatalf("events total_count = %v, want 2", total)
	}
	if total := sumEventTokens(eventsBody); total != wantOwnerTokens {
		t.Fatalf("events total_tokens = %v, want %d", total, wantOwnerTokens)
	}

	overviewResponse := coworkerGet(t, h.router, "/api/v1/coworker/usage/overview?range=7d", cookie)
	overview := decodeBody(t, overviewResponse)
	usage, _ := overview["usage"].(map[string]any)
	if usage["total_requests"] != float64(2) || usage["total_tokens"] != float64(wantOwnerTokens) {
		t.Fatalf("overview must include archived owner row: total_requests=%v total_tokens=%v, want 2 and %d", usage["total_requests"], usage["total_tokens"], wantOwnerTokens)
	}

	analysisResponse := coworkerGet(t, h.router, "/api/v1/coworker/usage/analysis?range=7d", cookie)
	analysis := decodeBody(t, analysisResponse)
	if total := sumTotalTokens(analysis); total != wantOwnerTokens {
		t.Fatalf("analysis token_usage total = %v, want %d: %s", total, wantOwnerTokens, analysisResponse.Body.String())
	}
	if got, want := usageTotalsByModel(analysis), map[string]float64{"m-hot": 150, "m-archived-marker": 260}; !equalModelTotals(got, want) {
		t.Fatalf("analysis model_usage totals = %v, want %v", got, want)
	}

	latencyResponse := coworkerGet(t, h.router, "/api/v1/coworker/usage/analysis/latency?range=7d", cookie)
	latency := decodeBody(t, latencyResponse)
	if got, want := latencyValues(latency), []float64{120, 300}; !equalFloats(got, want) {
		t.Fatalf("latency points = %v, want %v", got, want)
	}

	for _, response := range []string{body, overviewResponse.Body.String(), analysisResponse.Body.String(), latencyResponse.Body.String()} {
		if strings.Contains(response, "other-archived-marker") {
			t.Fatal("archived other-owner rows leaked through an overview or analysis read")
		}
	}
}

func sumEventTokens(body map[string]any) float64 {
	events, _ := body["events"].([]any)
	var total float64
	for _, raw := range events {
		event, _ := raw.(map[string]any)
		tokens, _ := event["tokens"].(map[string]any)
		value, _ := tokens["total_tokens"].(float64)
		total += value
	}
	return total
}

// Cost states must survive the shared events wire exactly: final and provisional
// rows carry the exact micro-USD amount, pending and unknown rows carry none, and
// the cost-coverage counters agree with the rows.
func TestCoworkerSharedEventsCarryExactCostStates(t *testing.T) {
	stub := newCoworkerUpstreamStub()
	h := newCoworkerHarness(t, stub, 15*time.Minute)
	h.seedSyncSuccess(t)
	owner := coworkerOwnerGroupKey("kid1")
	seedCostRow := func(id int64, status string, available bool, micro *int64) {
		t.Helper()
		costUSD := 0.0
		if micro != nil {
			costUSD = float64(*micro) / 1_000_000
		}
		statusValue := status
		availableValue := available
		event := entities.UsageEvent{
			ID: id, Timestamp: time.Now().Add(-time.Duration(id) * time.Minute), APIGroupKey: owner,
			Model: "m-cost", ResponseModel: "m-cost", Provider: "anthropic", Endpoint: "/v1/messages",
			AuthType: "api_key", RequestID: fmt.Sprintf("req-cost-%d", id), SessionID: "s", AuthIndex: "idx-cost",
			TotalTokens: 10, CostUSD: &costUSD, CostMicroUSD: micro, CostAvailable: &availableValue, CostStatus: &statusValue,
		}
		if err := h.db.Create(&event).Error; err != nil {
			t.Fatalf("seed %s event %d: %v", status, id, err)
		}
	}
	final, provisional := int64(42), int64(17)
	seedCostRow(301, "final", true, &final)
	seedCostRow(302, "provisional", true, &provisional)
	seedCostRow(303, "pending", false, nil)
	seedCostRow(304, "unknown", false, nil)
	cookie := coworkerLoginCookieFor(t, h.router, coworkerTestUserKey)

	body := decodeBody(t, coworkerGet(t, h.router, "/api/v1/coworker/usage/events?range=7d", cookie))
	events, _ := body["events"].([]any)
	if len(events) != 4 {
		t.Fatalf("events = %d, want 4", len(events))
	}
	byID := map[string]map[string]any{}
	for _, raw := range events {
		event := raw.(map[string]any)
		byID[event["id"].(string)] = event
	}
	expect := map[string]struct {
		status string
		micro  *float64
	}{"301": {"final", ptrFloat(42)}, "302": {"provisional", ptrFloat(17)}, "303": {"pending", nil}, "304": {"unknown", nil}}
	for id, want := range expect {
		event := byID[id]
		if event == nil {
			t.Fatalf("event %v missing", id)
		}
		if event["cost_status"] != want.status {
			t.Fatalf("event %v cost_status = %v, want %s", id, event["cost_status"], want.status)
		}
		micro, present := event["cost_micro_usd"]
		if want.micro == nil {
			if present {
				t.Fatalf("event %v (%s) must not carry an amount, got %v", id, want.status, micro)
			}
			continue
		}
		if !present || micro != *want.micro {
			t.Fatalf("event %v cost_micro_usd = %v, want exact %v", id, micro, *want.micro)
		}
	}

	coverage := decodeBody(t, coworkerGet(t, h.router, "/api/v1/coworker/usage/cost-coverage?range=7d", cookie))
	for key, want := range map[string]float64{"requests": 4, "cost_covered": 2, "cost_unknown_count": 2, "cost_provisional_count": 1, "cost_pending_count": 1} {
		if coverage[key] != want {
			t.Fatalf("cost-coverage %s = %v, want %v", key, coverage[key], want)
		}
	}
}

// The owner's session alone scopes reads: with no local CPA key row, rollup-backed
// analysis, comparisons and activity must still report the owner's nonzero totals.
func TestCoworkerOwnerWithoutLocalKeyRowReadsNonzeroAnalysisAndComparisons(t *testing.T) {
	stub := newCoworkerUpstreamStub()
	h := newCoworkerHarness(t, stub, 15*time.Minute)
	h.seedSyncSuccess(t)
	owner := coworkerOwnerGroupKey("kid1")
	other := coworkerOwnerGroupKey("kid2")
	h.seedEvent(t, 1, owner, "m-hot", 100, 50)
	h.seedEvent(t, 2, owner, "m-archived-marker", 200, 60)
	h.seedEvent(t, 3, other, "other-archived-marker", 9, 9)
	runUsageAggregation(t, h)
	for _, id := range []int64{2, 3} {
		if err := h.db.Exec(`INSERT INTO usage_events_archive SELECT * FROM usage_events WHERE id = ?`, id).Error; err != nil {
			t.Fatalf("archive event %d: %v", id, err)
		}
		if err := h.db.Exec(`DELETE FROM usage_events WHERE id = ?`, id).Error; err != nil {
			t.Fatalf("delete hot event %d: %v", id, err)
		}
	}
	cookie := coworkerLoginCookieFor(t, h.router, coworkerTestUserKey)

	analysisResponse := coworkerGet(t, h.router, "/api/v1/coworker/usage/analysis?range=7d", cookie)
	analysis := decodeBody(t, analysisResponse)
	if total := sumTotalTokens(analysis); total != 410 {
		t.Fatalf("analysis token_usage total without local key row = %v, want 410: %s", total, analysisResponse.Body.String())
	}
	if got, want := usageTotalsByModel(analysis), map[string]float64{"m-hot": 150, "m-archived-marker": 260}; !equalModelTotals(got, want) {
		t.Fatalf("analysis model_usage totals = %v, want %v", got, want)
	}

	comparisonsResponse := coworkerGet(t, h.router, "/api/v1/coworker/usage/overview/comparisons?range=7d", cookie)
	comparisons := decodeBody(t, comparisonsResponse)
	models, _ := comparisons["models"].([]any)
	comparisonTotals := map[string]float64{}
	for _, raw := range models {
		item, _ := raw.(map[string]any)
		key, _ := item["key"].(string)
		total, _ := item["total_tokens"].(float64)
		comparisonTotals[key] = total
	}
	if got, want := comparisonTotals, map[string]float64{"m-hot": 150, "m-archived-marker": 260}; !equalModelTotals(got, want) {
		t.Fatalf("comparison model totals = %v, want %v: %s", got, want, comparisonsResponse.Body.String())
	}

	activityResponse := coworkerGet(t, h.router, "/api/v1/coworker/usage/activity?window=week", cookie)
	activity := decodeBody(t, activityResponse)
	if activity["total_tokens"] != float64(410) {
		t.Fatalf("activity total_tokens = %v, want 410: %s", activity["total_tokens"], activityResponse.Body.String())
	}
	if success, failure := activity["total_success"], activity["total_failure"]; success != float64(2) || failure != float64(0) {
		t.Fatalf("activity request counts success=%v failure=%v, want 2 and 0", success, failure)
	}

	for _, response := range []string{analysisResponse.Body.String(), comparisonsResponse.Body.String(), activityResponse.Body.String()} {
		if strings.Contains(response, "other-archived-marker") {
			t.Fatal("other owner's archived row leaked into a read without a local key row")
		}
	}
}

func ptrFloat(value float64) *float64 { return &value }
