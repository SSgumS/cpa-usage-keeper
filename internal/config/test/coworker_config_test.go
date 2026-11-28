package test

import (
	"strings"
	"testing"
	"time"

	. "cpa-usage-keeper/internal/config"
)

func setCoworkerCPAEnv(t *testing.T) {
	t.Helper()
	t.Setenv("CPA_BASE_URL", "http://127.0.0.1:8317")
	t.Setenv("CPA_MANAGEMENT_KEY", "test-cpa-management-key")
}

func TestCoworkerConfigDefaults(t *testing.T) {
	setCoworkerCPAEnv(t)
	cfg, err := LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv returned error: %v", err)
	}

	if cfg.MainSQLitePath != "/srv/cpa-usage-keeper/data/app.db" {
		t.Fatalf("expected main sqlite path from env, got %q", cfg.MainSQLitePath)
	}
	if cfg.SyncInterval != 60*time.Second {
		t.Fatalf("expected default sync interval 60s, got %s", cfg.SyncInterval)
	}
	if cfg.SyncReadOverlap != 30*time.Minute {
		t.Fatalf("expected default sync read overlap 30m, got %s", cfg.SyncReadOverlap)
	}
	if cfg.SyncStaleAfter != 15*time.Minute {
		t.Fatalf("expected default sync stale after 15m, got %s", cfg.SyncStaleAfter)
	}
	if cfg.SyncRepairLookback != 0 {
		t.Fatalf("expected repair lookback off by default, got %s", cfg.SyncRepairLookback)
	}
	if cfg.PricingStaleAfter != 180*time.Second {
		t.Fatalf("expected default pricing stale after 180s, got %s", cfg.PricingStaleAfter)
	}
	if cfg.CoworkerRevalidateInterval != 60*time.Second {
		t.Fatalf("expected default coworker revalidate interval 60s, got %s", cfg.CoworkerRevalidateInterval)
	}
	if cfg.CreditManagerBaseURL != "http://127.0.0.1:8317" {
		t.Fatalf("expected credit-manager base url from env, got %q", cfg.CreditManagerBaseURL)
	}
	if cfg.CreditManagerAdminKey != "test-credit-manager-admin-key" {
		t.Fatalf("expected credit-manager admin key from env, got %q", cfg.CreditManagerAdminKey)
	}
	if cfg.ConnectedAccountsPageSize != 24 {
		t.Fatalf("expected default connected accounts page size 24, got %d", cfg.ConnectedAccountsPageSize)
	}
	if cfg.ConnectedAccountsMaxPages != 84 {
		t.Fatalf("expected default connected accounts max pages 84, got %d", cfg.ConnectedAccountsMaxPages)
	}
	if cfg.ConnectedAccountsMaxAccounts != 2000 {
		t.Fatalf("expected default connected accounts max accounts 2000, got %d", cfg.ConnectedAccountsMaxAccounts)
	}
}

func TestCoworkerConfigOverrides(t *testing.T) {
	setCoworkerCPAEnv(t)
	t.Setenv("SYNC_INTERVAL", "5m")
	t.Setenv("SYNC_READ_OVERLAP", "45m")
	t.Setenv("SYNC_STALE_AFTER", "1h")
	t.Setenv("SYNC_REPAIR_LOOKBACK", "24h")
	t.Setenv("PRICING_STALE_AFTER", "5m")
	t.Setenv("COWORKER_REVALIDATE_INTERVAL", "30s")
	t.Setenv("CONNECTED_ACCOUNTS_PAGE_SIZE", "24")
	t.Setenv("CONNECTED_ACCOUNTS_MAX_PAGES", "84")
	t.Setenv("CONNECTED_ACCOUNTS_MAX_ACCOUNTS", "2000")

	cfg, err := LoadFromEnv()
	if err != nil {
		t.Fatalf("LoadFromEnv returned error: %v", err)
	}

	if cfg.SyncInterval != 5*time.Minute || cfg.SyncReadOverlap != 45*time.Minute || cfg.SyncStaleAfter != time.Hour || cfg.SyncRepairLookback != 24*time.Hour || cfg.PricingStaleAfter != 5*time.Minute || cfg.CoworkerRevalidateInterval != 30*time.Second {
		t.Fatalf("unexpected coworker override result: %+v", cfg)
	}
}

func TestCoworkerConfigBoundaryValuesAccepted(t *testing.T) {
	t.Run("one second overlap", func(t *testing.T) {
		setCoworkerCPAEnv(t)
		t.Setenv("SYNC_READ_OVERLAP", "1s")

		cfg, err := LoadFromEnv()
		if err != nil {
			t.Fatalf("LoadFromEnv returned error: %v", err)
		}
		if cfg.SyncReadOverlap != time.Second {
			t.Fatalf("expected 1s overlap accepted, got %s", cfg.SyncReadOverlap)
		}
	})

	t.Run("very large stale thresholds", func(t *testing.T) {
		setCoworkerCPAEnv(t)
		t.Setenv("SYNC_STALE_AFTER", "8760h")
		t.Setenv("PRICING_STALE_AFTER", "720h")
		t.Setenv("SYNC_REPAIR_LOOKBACK", "2160h")

		cfg, err := LoadFromEnv()
		if err != nil {
			t.Fatalf("LoadFromEnv returned error: %v", err)
		}
		if cfg.SyncStaleAfter != 8760*time.Hour || cfg.PricingStaleAfter != 720*time.Hour || cfg.SyncRepairLookback != 2160*time.Hour {
			t.Fatalf("expected large durations accepted without design caps, got %+v", cfg)
		}
	})
}

func TestCoworkerConfigRejectsInvalidValues(t *testing.T) {
	cases := []struct {
		name     string
		key      string
		value    string
		expected string
	}{
		{"negative sync interval", "SYNC_INTERVAL", "-1m", "SYNC_INTERVAL must be positive"},
		{"zero sync read overlap", "SYNC_READ_OVERLAP", "0s", "SYNC_READ_OVERLAP must be positive"},
		{"negative sync stale after", "SYNC_STALE_AFTER", "-15m", "SYNC_STALE_AFTER must be positive"},
		{"negative repair lookback", "SYNC_REPAIR_LOOKBACK", "-1h", "SYNC_REPAIR_LOOKBACK must be non-negative"},
		{"zero pricing stale after", "PRICING_STALE_AFTER", "0s", "PRICING_STALE_AFTER must be positive"},
		{"revalidate interval above 60s", "COWORKER_REVALIDATE_INTERVAL", "61s", "COWORKER_REVALIDATE_INTERVAL must be positive and at most 60s"},
		{"invalid duration", "SYNC_READ_OVERLAP", "not-a-duration", "SYNC_READ_OVERLAP must be a valid duration"},
		{"zero page size", "CONNECTED_ACCOUNTS_PAGE_SIZE", "0", "CONNECTED_ACCOUNTS_PAGE_SIZE must be positive"},
		{"negative max pages", "CONNECTED_ACCOUNTS_MAX_PAGES", "-1", "CONNECTED_ACCOUNTS_MAX_PAGES must be positive"},
		{"zero max accounts", "CONNECTED_ACCOUNTS_MAX_ACCOUNTS", "0", "CONNECTED_ACCOUNTS_MAX_ACCOUNTS must be positive"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			setCoworkerCPAEnv(t)
			t.Setenv(tc.key, tc.value)

			_, err := LoadFromEnv()
			if err == nil || !strings.Contains(err.Error(), tc.expected) {
				t.Fatalf("expected error containing %q, got %v", tc.expected, err)
			}
		})
	}
}

func TestCoworkerConfigRequiresUpstreamValues(t *testing.T) {
	t.Run("missing main sqlite path", func(t *testing.T) {
		setCoworkerCPAEnv(t)
		t.Setenv("MAIN_SQLITE_PATH", "")

		_, err := LoadFromEnv()
		if err == nil || err.Error() != "MAIN_SQLITE_PATH is required for coworker source sync" {
			t.Fatalf("expected MAIN_SQLITE_PATH required error, got %v", err)
		}
	})

	t.Run("missing credit-manager base url", func(t *testing.T) {
		setCoworkerCPAEnv(t)
		t.Setenv("CREDIT_MANAGER_BASE_URL", "")

		_, err := LoadFromEnv()
		if err == nil || err.Error() != "CREDIT_MANAGER_BASE_URL is required for coworker upstream access" {
			t.Fatalf("expected CREDIT_MANAGER_BASE_URL required error, got %v", err)
		}
	})

	t.Run("missing credit-manager admin key", func(t *testing.T) {
		setCoworkerCPAEnv(t)
		t.Setenv("CREDIT_MANAGER_ADMIN_KEY", "")

		_, err := LoadFromEnv()
		if err == nil || err.Error() != "CREDIT_MANAGER_ADMIN_KEY is required for server-side pricing and auth-quota access" {
			t.Fatalf("expected CREDIT_MANAGER_ADMIN_KEY required error, got %v", err)
		}
	})

	t.Run("main path must differ from coworker sqlite path", func(t *testing.T) {
		setCoworkerCPAEnv(t)
		t.Setenv("MAIN_SQLITE_PATH", "data/app.db")

		_, err := LoadFromEnv()
		if err == nil || err.Error() != "MAIN_SQLITE_PATH must differ from the coworker SQLite path" {
			t.Fatalf("expected main/coworker path separation error, got %v", err)
		}
	})
}
