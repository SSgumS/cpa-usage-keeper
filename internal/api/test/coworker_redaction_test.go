package test

import (
	"net/http"
	"strings"
	"testing"
	"time"
)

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
