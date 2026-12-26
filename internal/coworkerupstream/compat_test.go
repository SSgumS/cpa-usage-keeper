package coworkerupstream

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

const additiveMarker = "additive-marker-must-not-escape"

func serveBody(t *testing.T, body string) *Client {
	t.Helper()
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, body)
	}))
	t.Cleanup(server.Close)
	return NewClient(server.URL, testAdminKey, 5*time.Second, false).WithPseudonymizer(testClientPseudonyms)
}

func assertNoMarker(t *testing.T, label string, value any) {
	t.Helper()
	encoded, err := json.Marshal(value)
	if err != nil {
		t.Fatalf("%s: marshal: %v", label, err)
	}
	if strings.Contains(string(encoded), additiveMarker) || strings.Contains(string(encoded), "x_new") {
		t.Fatalf("%s: additive upstream field leaked: %s", label, encoded)
	}
}

func TestDecodeAllowlistIgnoresAdditiveFieldsButRejectsMalformedTypes(t *testing.T) {
	type typed struct {
		OK bool `json:"ok"`
	}
	var decoded typed
	if err := decodeAllowlist([]byte(`{"ok":true,"x_new":"`+additiveMarker+`"}`), &decoded); err != nil {
		t.Fatalf("additive field must not break decoding: %v", err)
	}
	if !decoded.OK {
		t.Fatal("expected ok=true")
	}
	if err := decodeAllowlist([]byte(`{"ok":"yes"}`), &decoded); err == nil {
		t.Fatal("wrong-typed field must fail")
	}
	if err := decodeAllowlist([]byte(`not-json`), &decoded); err == nil {
		t.Fatal("invalid json must fail")
	}
	if err := decodeAllowlist([]byte(`{"ok":true} {"ok":false}`), &decoded); err == nil {
		t.Fatal("trailing JSON value must fail")
	}
}

func TestFetchEffectivePricingToleratesAdditiveFieldsWithoutLeaking(t *testing.T) {
	client := serveBody(t, `{"revision":"sha256:`+strings.Repeat("a", 64)+`","x_new":"`+additiveMarker+`","items":[
		{"provider":"","model":"m","status":"priced","allowed":true,"rule_id":"r1","x_new":"`+additiveMarker+`",
		 "price":{"input":1,"output":2,"reasoning":0,"cached":0,"cache_read":0,"cache_creation":0,"x_new":1},
		 "tiers":[{"kind":"context","threshold":10,"x_new":true,"price":{"input":3,"output":3,"reasoning":0,"cached":0,"cache_read":0,"cache_creation":0,"x_new":1}}]}]}`)
	response, err := client.FetchEffectivePricing(context.Background(), []EffectivePair{{Model: "m"}})
	if err != nil {
		t.Fatalf("additive fields must be accepted: %v", err)
	}
	if len(response.Items) != 1 || response.Items[0].Price.Output != 2 || response.Items[0].Tiers[0].Price.Input != 3 {
		t.Fatalf("typed projection wrong: %+v", response)
	}
	assertNoMarker(t, "effective response", response)
}

func TestFetchEffectivePricingRejectsMalformedContract(t *testing.T) {
	revision := `"sha256:` + strings.Repeat("a", 64) + `"`
	zero := `{"input":0,"output":0,"reasoning":0,"cached":0,"cache_read":0,"cache_creation":0}`
	cases := map[string]string{
		"missing items":             `{"revision":` + revision + `}`,
		"missing rate field":        `{"revision":` + revision + `,"items":[{"model":"m","status":"priced","allowed":true,"rule_id":"r","price":{"input":1,"output":1}}]}`,
		"null rate field":           `{"revision":` + revision + `,"items":[{"model":"m","status":"priced","allowed":true,"rule_id":"r","price":{"input":1,"output":null,"reasoning":0,"cached":0,"cache_read":0,"cache_creation":0}}]}`,
		"empty price object":        `{"revision":` + revision + `,"items":[{"model":"m","status":"priced","allowed":true,"rule_id":"r","price":{}}]}`,
		"allowed_zero no rates":     `{"revision":` + revision + `,"items":[{"model":"m","status":"allowed_zero","allowed":true,"price":{}}]}`,
		"missing tier rate":         `{"revision":` + revision + `,"items":[{"model":"m","status":"priced","allowed":true,"rule_id":"r","price":` + zero + `,"tiers":[{"kind":"context","price":{"input":1}}]}]}`,
		"unknown billing mode":      `{"revision":` + revision + `,"items":[{"model":"m","status":"priced","allowed":true,"rule_id":"r","price":{"input":1,"output":1,"reasoning":0,"cached":0,"cache_read":0,"cache_creation":0,"billing_mode":"per_second"}}]}`,
		"unknown accounting mode":   `{"revision":` + revision + `,"items":[{"model":"m","status":"priced","allowed":true,"rule_id":"r","price":{"input":1,"output":1,"reasoning":0,"cached":0,"cache_read":0,"cache_creation":0,"accounting_mode":"mystery"}}]}`,
		"unknown tier billing mode": `{"revision":` + revision + `,"items":[{"model":"m","status":"priced","allowed":true,"rule_id":"r","price":` + zero + `,"tiers":[{"kind":"context","price":{"input":1,"output":1,"reasoning":0,"cached":0,"cache_read":0,"cache_creation":0,"billing_mode":"x"}}]}]}`,
		"null items":                `{"revision":` + revision + `,"items":null}`,
		"items wrong type":          `{"revision":` + revision + `,"items":{}}`,
		"revision wrong type":       `{"revision":7,"items":[]}`,
		"fractional rate":           `{"revision":` + revision + `,"items":[{"model":"m","status":"priced","allowed":true,"rule_id":"r","price":{"input":1.5,"output":0,"reasoning":0,"cached":0,"cache_read":0,"cache_creation":0}}]}`,
		"string rate":               `{"revision":` + revision + `,"items":[{"model":"m","status":"priced","allowed":true,"rule_id":"r","price":{"input":"1","output":0,"reasoning":0,"cached":0,"cache_read":0,"cache_creation":0}}]}`,
		"negative rate":             `{"revision":` + revision + `,"items":[{"model":"m","status":"priced","allowed":true,"rule_id":"r","price":{"input":-1,"output":0,"reasoning":0,"cached":0,"cache_read":0,"cache_creation":0}}]}`,
		"priced but not allowed":    `{"revision":` + revision + `,"items":[{"model":"m","status":"priced","allowed":false,"rule_id":"r","price":` + zero + `}]}`,
		"disabled but allowed":      `{"revision":` + revision + `,"items":[{"model":"m","status":"disabled","allowed":true,"rule_id":"r"}]}`,
		"denied but allowed":        `{"revision":` + revision + `,"items":[{"model":"m","status":"denied","allowed":true}]}`,
		"allowed_zero nonzero":      `{"revision":` + revision + `,"items":[{"model":"m","status":"allowed_zero","allowed":true,"price":{"input":1,"output":0,"reasoning":0,"cached":0,"cache_read":0,"cache_creation":0}}]}`,
		"missing model":             `{"revision":` + revision + `,"items":[{"status":"denied","allowed":false}]}`,
		"negative tier price":       `{"revision":` + revision + `,"items":[{"model":"m","status":"priced","allowed":true,"rule_id":"r","price":` + zero + `,"tiers":[{"kind":"context","price":{"input":-5,"output":0,"reasoning":0,"cached":0,"cache_read":0,"cache_creation":0}}]}]}`,
	}
	for name, body := range cases {
		t.Run(name, func(t *testing.T) {
			if _, err := serveBody(t, body).FetchEffectivePricing(context.Background(), nil); err == nil {
				t.Fatalf("malformed contract must fail: %s", body)
			}
		})
	}
}

func TestFetchEffectivePricingAcceptsExplicitFreeAndDenied(t *testing.T) {
	revision := `"sha256:` + strings.Repeat("b", 64) + `"`
	zero := `{"input":0,"output":0,"reasoning":0,"cached":0,"cache_read":0,"cache_creation":0}`
	body := `{"revision":` + revision + `,"items":[
		{"provider":"","model":"free","status":"priced","allowed":true,"rule_id":"r","price":` + zero + `},
		{"provider":"","model":"boot","status":"allowed_zero","allowed":true,"rule_id":null,"price":` + zero + `},
		{"provider":"","model":"off","status":"disabled","allowed":false,"rule_id":"r2"},
		{"provider":"","model":"no","status":"denied","allowed":false,"rule_id":null}]}`
	response, err := serveBody(t, body).FetchEffectivePricing(context.Background(), nil)
	if err != nil || len(response.Items) != 4 {
		t.Fatalf("valid zero/denied snapshot must decode: %v %+v", err, response)
	}
}

func TestRevalidateKeyToleratesAdditiveFields(t *testing.T) {
	client := serveBody(t, `{"x_new":"`+additiveMarker+`","recent_usage":[],"recent_pagination":{"page":1,"page_size":1,"total":0,"total_pages":0,"x_new":1}}`)
	validation, err := client.RevalidateKey(context.Background(), testUserKey)
	if err != nil || !validation.Valid {
		t.Fatalf("additive probe fields must keep a valid key valid: %v %+v", err, validation)
	}
}

func TestRevalidateKeyStillFailsClosedOnMalformedEnvelope(t *testing.T) {
	for name, body := range map[string]string{
		"wrong typed page_size": `{"recent_usage":[],"recent_pagination":{"page":1,"page_size":"1"}}`,
		"missing pagination":    `{"recent_usage":[],"x_new":1}`,
		"not an object":         `[]`,
	} {
		t.Run(name, func(t *testing.T) {
			if validation, err := serveBody(t, body).RevalidateKey(context.Background(), testUserKey); err == nil || validation.Valid {
				t.Fatalf("malformed probe must never renew: %v %+v", err, validation)
			}
		})
	}
}

const personalLookupBody = `{
	"x_new": "` + additiveMarker + `",
	"key": {"label":"l","fingerprint":"f","x_new":"` + additiveMarker + `",
		"quota_micro_usd": 5, "daily_quota_micro_usd": null, "weekly_quota_micro_usd": 0, "monthly_quota_micro_usd": null,
		"settled_spend_micro_usd": 1, "held_amount_micro_usd": 0, "remaining_micro_usd": 4,
		"max_concurrent_requests": 2, "allowed_models": ["m"], "model_token_limits": [{"model":"m","x_new":"` + additiveMarker + `",
		"total":{"tokens":9,"mode":"unlimited","unlimited":false,"available":false,"x_new":{"nested":"` + additiveMarker + `"}},
		"daily":{"tokens":0,"mode":"available","unlimited":true,"available":true},"weekly":{"tokens":0,"mode":"unlimited","unlimited":true,"available":false},"monthly":{"tokens":0,"mode":"unlimited","unlimited":true,"available":false}}],
		"unmatched_models_mode": "deny", "expires_at": null},
	"overview": {"request_count":1,"cost_micro_usd":1,"input_tokens":1,"output_tokens":1,"active_reservations":0,"daily_micro_usd":1,"weekly_micro_usd":1,"monthly_micro_usd":1,"x_new":1},
	"usage_summary": {"request_count":1,"input_tokens":1,"output_tokens":1,"reasoning_tokens":0,"cached_tokens":0,"cache_read_tokens":0,"cache_creation_tokens":0,"total_tokens":2,"cost_micro_usd":1,"x_new":1},
	"model_token_usage": [{"model":"m","x_new":"` + additiveMarker + `","total_used":1,"daily_used":0,"weekly_used":0,"monthly_used":0,
		"total":{"tokens":9,"mode":"unlimited","unlimited":false,"available":false,"x_new":{"nested":"` + additiveMarker + `"}},
		"daily":{"tokens":0,"mode":"available","unlimited":true,"available":true},"weekly":{"tokens":0,"mode":"unlimited","unlimited":true,"available":false},"monthly":{"tokens":0,"mode":"unlimited","unlimited":true,"available":false}}],
	"by_model": [], "daily_trend": [], "recent_usage": [], "recent_pagination": {}
}`

func TestFetchPersonalQuotaToleratesAdditiveFieldsWithoutLeaking(t *testing.T) {
	quota, err := serveBody(t, personalLookupBody).FetchPersonalQuota(context.Background(), testUserKey)
	if err != nil {
		t.Fatalf("additive lookup fields must be accepted: %v", err)
	}
	if quota.QuotaMicroUSD == nil || *quota.QuotaMicroUSD != 5 || quota.WeeklyQuotaMicroUSD == nil || *quota.WeeklyQuotaMicroUSD != 0 || quota.DailyQuotaMicroUSD != nil {
		t.Fatalf("zero-versus-null semantics must survive: %+v", quota)
	}
	assertNoMarker(t, "personal quota", quota)
}

// The keeper narrows the history window, so upstream history totals are zeros
// that must never reach the browser as known values.
func TestFetchPersonalQuotaOmitsHistorySummary(t *testing.T) {
	quota, err := serveBody(t, personalLookupBody).FetchPersonalQuota(context.Background(), testUserKey)
	if err != nil {
		t.Fatalf("control fixture must be valid: %v", err)
	}
	encoded, err := json.Marshal(quota)
	if err != nil {
		t.Fatalf("marshal quota: %v", err)
	}
	var fields map[string]json.RawMessage
	if err := json.Unmarshal(encoded, &fields); err != nil {
		t.Fatalf("decode quota: %v", err)
	}
	if _, ok := fields["usage_summary"]; ok {
		t.Fatalf("usage_summary must not cross the adapter: %s", encoded)
	}
	for _, name := range []string{"overview", "model_token_usage"} {
		if _, ok := fields[name]; !ok {
			t.Fatalf("%s must survive: %s", name, encoded)
		}
	}
}

// mutateBody replaces the first occurrence and fails the test when the
// replacement does not change the body, so a typo in a fixture can never turn a
// malformed case into a vacuous pass.
func mutateBody(t *testing.T, base, old, replacement string) string {
	t.Helper()
	if !strings.Contains(base, old) {
		t.Fatalf("mutation target %q not found in fixture", old)
	}
	mutated := strings.Replace(base, old, replacement, 1)
	if mutated == base {
		t.Fatalf("mutation %q -> %q did not alter the fixture", old, replacement)
	}
	return mutated
}

func TestFetchPersonalQuotaRejectsMalformedRequiredFields(t *testing.T) {
	if _, err := serveBody(t, personalLookupBody).FetchPersonalQuota(context.Background(), testUserKey); err != nil {
		t.Fatalf("control fixture must be valid: %v", err)
	}
	mutations := map[string][2]string{
		"quota wrong type":        {`"quota_micro_usd": 5`, `"quota_micro_usd": "5"`},
		"quota fractional":        {`"quota_micro_usd": 5`, `"quota_micro_usd": 5.5`},
		"spend wrong type":        {`"settled_spend_micro_usd": 1`, `"settled_spend_micro_usd": "1"`},
		"models wrong type":       {`"allowed_models": ["m"]`, `"allowed_models": "m"`},
		"limit mode unknown":      {`"mode":"available","unlimited":true,"available":true}`, `"mode":"bogus","unlimited":true,"available":true}`},
		"limit mode empty":        {`"mode":"available","unlimited":true,"available":true}`, `"mode":"","unlimited":true,"available":true}`},
		"limit period missing":    {`"daily":{"tokens":0,"mode":"available","unlimited":true,"available":true},`, ``},
		"limits wrong shape":      {`"model_token_limits": [`, `"model_token_limits": {"m":[`},
		"limit negative tokens":   {`"tokens":9`, `"tokens":-9`},
		"limit tokens wrong type": {`"tokens":9`, `"tokens":"9"`},
	}
	for name, mutation := range mutations {
		t.Run(name, func(t *testing.T) {
			body := mutateBody(t, personalLookupBody, mutation[0], mutation[1])
			if _, err := serveBody(t, body).FetchPersonalQuota(context.Background(), testUserKey); err == nil {
				t.Fatalf("malformed lookup must fail: %s", name)
			}
		})
	}
	for name, body := range map[string]string{
		"missing key section": `{"overview":null}`,
		"not an object":       `[]`,
	} {
		t.Run(name, func(t *testing.T) {
			if _, err := serveBody(t, body).FetchPersonalQuota(context.Background(), testUserKey); err == nil {
				t.Fatalf("malformed lookup must fail: %s", name)
			}
		})
	}
}

// A malformed model_token_usage period must fail the same way as a limits row.
func TestFetchPersonalQuotaRejectsMalformedUsagePeriods(t *testing.T) {
	usagePeriod := `"daily":{"tokens":0,"mode":"available","unlimited":true,"available":true},"weekly":{"tokens":0,"mode":"unlimited","unlimited":true,"available":false},"monthly":{"tokens":0,"mode":"unlimited","unlimited":true,"available":false}}],
	"by_model"`
	for name, replacement := range map[string]string{
		"usage mode unknown":    strings.Replace(usagePeriod, `"mode":"available"`, `"mode":"bogus"`, 1),
		"usage period missing":  strings.Replace(usagePeriod, `"daily":{"tokens":0,"mode":"available","unlimited":true,"available":true},`, ``, 1),
		"usage negative tokens": strings.Replace(usagePeriod, `"tokens":0,"mode":"available"`, `"tokens":-1,"mode":"available"`, 1),
	} {
		t.Run(name, func(t *testing.T) {
			body := mutateBody(t, personalLookupBody, usagePeriod, replacement)
			if _, err := serveBody(t, body).FetchPersonalQuota(context.Background(), testUserKey); err == nil {
				t.Fatalf("malformed usage period must fail: %s", name)
			}
		})
	}
}

func TestFetchAuthQuotasToleratesAdditiveFieldsWithoutLeaking(t *testing.T) {
	client := serveBody(t, `{"x_new":"`+additiveMarker+`","items":[{
		"auth_id":"auth-1","auth_index":"0","provider":"anthropic","display_name":"main","status":"active","x_new":"`+additiveMarker+`",
		"max_concurrent_requests":1,"active_requests":0,
		"windows":[{"id":"w","label":"Weekly","scope":"account","mode":"hard","unit":"usd","local_attribution_status":"ok","prediction_available":false,"x_new":"`+additiveMarker+`"}]}],
		"page":1,"page_size":24,"total":1,"total_pages":1,"providers":["anthropic"]}`)
	page, err := client.FetchAuthQuotas(context.Background(), 24, 84, 2000)
	if err != nil || len(page.Items) != 1 || page.Incomplete {
		t.Fatalf("additive auth-quotas fields must be accepted: %v %+v", err, page)
	}
	assertNoMarker(t, "connected accounts", page.Items)
}

func TestFetchAuthQuotasRejectsMalformedFields(t *testing.T) {
	window := `{"id":"w","label":"Weekly","scope":"account","mode":"hard","unit":"usd","used":"lots","local_attribution_status":"ok","prediction_available":false}`
	body := `{"items":[{"auth_id":"a","auth_index":"0","provider":"p","display_name":"d","status":"active","max_concurrent_requests":1,"active_requests":0,"windows":[` + window + `]}],"page":1,"page_size":24,"total":1,"total_pages":1,"providers":[]}`
	page, err := serveBody(t, body).FetchAuthQuotas(context.Background(), 24, 84, 2000)
	if err == nil || !page.Incomplete {
		t.Fatalf("wrong-typed window field must fail and mark incomplete: %v %+v", err, page)
	}
}

const authQuotasEmptyBody = `{"items":[],"page":1,"page_size":24,"total":0,"total_pages":1,"providers":[]}`

func authQuotasPageBody(itemCount, page, pageSize, total, totalPages int) string {
	items := make([]string, 0, itemCount)
	for i := 0; i < itemCount; i++ {
		items = append(items, `{"auth_id":"a","auth_index":"0","provider":"p","display_name":"d","status":"active","max_concurrent_requests":1,"active_requests":0,"windows":[]}`)
	}
	return fmt.Sprintf(`{"items":[%s],"page":%d,"page_size":%d,"total":%d,"total_pages":%d,"providers":[]}`, strings.Join(items, ","), page, pageSize, total, totalPages)
}

func TestFetchAuthQuotasAcceptsGenuineEmptyList(t *testing.T) {
	page, err := serveBody(t, authQuotasEmptyBody).FetchAuthQuotas(context.Background(), 24, 84, 2000)
	if err != nil || page.Incomplete || len(page.Items) != 0 || page.TotalPages != 1 {
		t.Fatalf("a real empty account list is a complete empty result: %v %+v", err, page)
	}
}

func TestFetchAuthQuotasRejectsAdversarialOKEnvelopes(t *testing.T) {
	cases := map[string]string{
		"error envelope":             `{"error":"x"}`,
		"data envelope":              `{"data":[]}`,
		"empty object":               `{}`,
		"null items":                 `{"items":null,"page":1,"page_size":24,"total":0,"total_pages":1}`,
		"items missing":              `{"page":1,"page_size":24,"total":0,"total_pages":1}`,
		"items wrong type":           `{"items":{},"page":1,"page_size":24,"total":0,"total_pages":1}`,
		"page missing":               `{"items":[],"page_size":24,"total":0,"total_pages":1}`,
		"page zero":                  `{"items":[],"page":0,"page_size":24,"total":0,"total_pages":1}`,
		"page not requested page":    `{"items":[],"page":2,"page_size":24,"total":0,"total_pages":2}`,
		"page_size missing":          `{"items":[],"page":1,"total":0,"total_pages":1}`,
		"page_size zero":             `{"items":[],"page":1,"page_size":0,"total":0,"total_pages":1}`,
		"page_size negative":         `{"items":[],"page":1,"page_size":-1,"total":0,"total_pages":1}`,
		"total_pages missing":        `{"items":[],"page":1,"page_size":24,"total":0}`,
		"total_pages zero":           `{"items":[],"page":1,"page_size":24,"total":0,"total_pages":0}`,
		"total negative":             `{"items":[],"page":1,"page_size":24,"total":-1,"total_pages":1}`,
		"page beyond total_pages":    `{"items":[],"page":1,"page_size":24,"total":0,"total_pages":0}`,
		"more items than total":      authQuotasPageBody(2, 1, 24, 1, 1),
		"more items than page_size":  authQuotasPageBody(3, 1, 2, 3, 2),
		"pagination wrong type":      `{"items":[],"page":"1","page_size":24,"total":0,"total_pages":1}`,
		"top-level array":            `[]`,
		"trailing second JSON value": authQuotasEmptyBody + ` {}`,
	}
	for name, body := range cases {
		t.Run(name, func(t *testing.T) {
			page, err := serveBody(t, body).FetchAuthQuotas(context.Background(), 24, 84, 2000)
			if err == nil || !page.Incomplete {
				t.Fatalf("adversarial 200 envelope must be an incomplete error, never complete empty: err=%v %+v", err, page)
			}
		})
	}
}

func TestFetchAuthQuotasMidWalkMalformedPageStaysIncomplete(t *testing.T) {
	requests := 0
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		requests++
		w.Header().Set("Content-Type", "application/json")
		if requests == 1 {
			_, _ = io.WriteString(w, authQuotasPageBody(1, 1, 1, 2, 2))
			return
		}
		_, _ = io.WriteString(w, `{"error":"x"}`)
	}))
	t.Cleanup(server.Close)
	client := NewClient(server.URL, testAdminKey, 5*time.Second, false).WithPseudonymizer(testClientPseudonyms)
	page, err := client.FetchAuthQuotas(context.Background(), 1, 84, 2000)
	if err == nil || !page.Incomplete {
		t.Fatalf("a malformed later page must mark the whole result incomplete: %v %+v", err, page)
	}
}

// Batched fetch splits pairs into requests of at most 1000, requires one
// revision across batches, retries a drifted round once, and fails a round
// whose response misses or duplicates a requested pair.
func TestFetchEffectivePricingBatchedContract(t *testing.T) {
	revision := `"sha256:` + strings.Repeat("b", 64) + `"`
	zero := `{"input":1,"output":1,"reasoning":0,"cached":0,"cache_read":0,"cache_creation":0}`
	responseFor := func(items []EffectivePair, rev string) string {
		var parts []string
		for _, pair := range items {
			parts = append(parts, fmt.Sprintf(`{"provider":%q,"model":%q,"status":"priced","allowed":true,"rule_id":"r","price":%s}`, pair.Provider, pair.Model, zero))
		}
		return `{"revision":` + rev + `,"items":[` + strings.Join(parts, ",") + `]}`
	}
	pairs := make([]EffectivePair, 2500)
	for i := range pairs {
		pairs[i] = EffectivePair{Provider: "anthropic", Model: fmt.Sprintf("m-%04d", i)}
	}

	t.Run("three bounded requests", func(t *testing.T) {
		var sizes []int
		server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			var body struct {
				Items []EffectivePair `json:"items"`
			}
			if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
				t.Errorf("decode body: %v", err)
			}
			sizes = append(sizes, len(body.Items))
			_, _ = io.WriteString(w, responseFor(body.Items, revision))
		}))
		t.Cleanup(server.Close)
		client := NewClient(server.URL, testAdminKey, 5*time.Second, false).WithPseudonymizer(testClientPseudonyms)
		response, err := client.FetchEffectivePricingBatched(context.Background(), pairs)
		if err != nil {
			t.Fatalf("batched fetch: %v", err)
		}
		if len(response.Items) != 2500 {
			t.Fatalf("merged items = %d", len(response.Items))
		}
		if len(sizes) != 3 || sizes[0] != 1000 || sizes[1] != 1000 || sizes[2] != 500 {
			t.Fatalf("batch sizes = %v, want [1000 1000 500]", sizes)
		}
	})

	t.Run("revision drift retries round once", func(t *testing.T) {
		requests := 0
		server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			requests++
			var body struct {
				Items []EffectivePair `json:"items"`
			}
			_ = json.NewDecoder(r.Body).Decode(&body)
			current := revision
			if requests == 2 {
				current = `"sha256:` + strings.Repeat("c", 64) + `"`
			}
			_, _ = io.WriteString(w, responseFor(body.Items, current))
		}))
		t.Cleanup(server.Close)
		client := NewClient(server.URL, testAdminKey, 5*time.Second, false).WithPseudonymizer(testClientPseudonyms)
		response, err := client.FetchEffectivePricingBatched(context.Background(), pairs)
		if err != nil {
			t.Fatalf("drift retry must succeed: %v", err)
		}
		if response.Revision == "" || requests != 5 {
			t.Fatalf("requests = %d revision=%q, want drifted round aborted then one full retry", requests, response.Revision)
		}
	})

	t.Run("empty request accepts empty items", func(t *testing.T) {
		server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			var body struct {
				Items []EffectivePair `json:"items"`
			}
			_ = json.NewDecoder(r.Body).Decode(&body)
			_, _ = io.WriteString(w, responseFor(body.Items, revision))
		}))
		t.Cleanup(server.Close)
		client := NewClient(server.URL, testAdminKey, 5*time.Second, false).WithPseudonymizer(testClientPseudonyms)
		response, err := client.FetchEffectivePricingBatched(context.Background(), nil)
		if err != nil {
			t.Fatalf("revision-only request with no items must succeed: %v", err)
		}
		if response.Revision == "" || len(response.Items) != 0 {
			t.Fatalf("revision=%q items=%d, want revision with no items", response.Revision, len(response.Items))
		}
	})

	t.Run("empty request rejects unexpected item", func(t *testing.T) {
		server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			_, _ = io.WriteString(w, responseFor([]EffectivePair{{Provider: "anthropic", Model: "extra"}}, revision))
		}))
		t.Cleanup(server.Close)
		client := NewClient(server.URL, testAdminKey, 5*time.Second, false).WithPseudonymizer(testClientPseudonyms)
		if _, err := client.FetchEffectivePricingBatched(context.Background(), nil); err == nil {
			t.Fatalf("unexpected item on a revision-only request must fail the round")
		}
	})

	t.Run("unexpected item fails round", func(t *testing.T) {
		server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			var body struct {
				Items []EffectivePair `json:"items"`
			}
			_ = json.NewDecoder(r.Body).Decode(&body)
			items := append(append([]EffectivePair{}, body.Items...), EffectivePair{Provider: "anthropic", Model: "extra"})
			_, _ = io.WriteString(w, responseFor(items, revision))
		}))
		t.Cleanup(server.Close)
		client := NewClient(server.URL, testAdminKey, 5*time.Second, false).WithPseudonymizer(testClientPseudonyms)
		if _, err := client.FetchEffectivePricingBatched(context.Background(), []EffectivePair{{Model: "a"}}); err == nil {
			t.Fatalf("unexpected item must fail the round")
		}
	})

	t.Run("missing pair fails round", func(t *testing.T) {
		server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			var body struct {
				Items []EffectivePair `json:"items"`
			}
			_ = json.NewDecoder(r.Body).Decode(&body)
			_, _ = io.WriteString(w, responseFor(body.Items[1:], revision))
		}))
		t.Cleanup(server.Close)
		client := NewClient(server.URL, testAdminKey, 5*time.Second, false).WithPseudonymizer(testClientPseudonyms)
		if _, err := client.FetchEffectivePricingBatched(context.Background(), []EffectivePair{{Model: "a"}, {Model: "b"}}); err == nil {
			t.Fatalf("missing pair must fail the round")
		}
	})

	t.Run("duplicate pair fails round", func(t *testing.T) {
		server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			var body struct {
				Items []EffectivePair `json:"items"`
			}
			_ = json.NewDecoder(r.Body).Decode(&body)
			items := append(append([]EffectivePair{}, body.Items...), body.Items[0])
			_, _ = io.WriteString(w, responseFor(items, revision))
		}))
		t.Cleanup(server.Close)
		client := NewClient(server.URL, testAdminKey, 5*time.Second, false).WithPseudonymizer(testClientPseudonyms)
		if _, err := client.FetchEffectivePricingBatched(context.Background(), []EffectivePair{{Model: "a"}}); err == nil {
			t.Fatalf("duplicate pair must fail the round")
		}
	})
}
