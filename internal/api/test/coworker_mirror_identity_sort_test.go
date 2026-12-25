package test

import (
	"net/http"
	"testing"
	"time"

	"cpa-usage-keeper/internal/entities"
)

// A coworker install shows main's subscription period. Sorting by it must not
// roll an overdue auto-renew forward, because that writes a copied identity row.
func TestMirrorIdentityPageSortByPeriodEndKeepsCopiedRows(t *testing.T) {
	harness, engine := newMirrorAdminHarness(t)
	admin := adminLoginCookieFor(t, harness.router)
	periodEnd := time.Date(2020, 1, 31, 0, 0, 0, 0, time.UTC)
	identity := entities.UsageIdentity{
		ID: 1, AuthType: entities.UsageIdentityAuthTypeCredential, Identity: "auth-1", Name: "Due", Type: "codex",
		SubscriptionBillingAutoRenew:     ptrOf(true),
		SubscriptionBillingInterval:      ptrOf("month"),
		SubscriptionBillingIntervalCount: ptrOf(1),
		SubscriptionBillingAnchorDay:     ptrOf(31),
		SubscriptionBillingPeriodEnd:     &periodEnd,
	}
	if err := harness.db.Create(&identity).Error; err != nil {
		t.Fatalf("seed identity: %v", err)
	}

	response := mirrorRequest(t, engine, http.MethodGet, "/api/v1/usage/identities/page?sort=subscription_period_end", admin)
	if response.Code != http.StatusOK {
		t.Fatalf("page sort status %d: %s", response.Code, response.Body.String())
	}

	var stored entities.UsageIdentity
	if err := harness.db.First(&stored, identity.ID).Error; err != nil {
		t.Fatalf("reload identity: %v", err)
	}
	if stored.SubscriptionBillingPeriodEnd == nil || !stored.SubscriptionBillingPeriodEnd.Equal(periodEnd) {
		t.Fatalf("period end changed on coworker GET: got %v, want %v", stored.SubscriptionBillingPeriodEnd, periodEnd)
	}
	if stored.SubscriptionBillingLastRenewedAt != nil {
		t.Fatalf("auto-renew rolled forward on coworker GET: last renewed at %v", stored.SubscriptionBillingLastRenewedAt)
	}
}
