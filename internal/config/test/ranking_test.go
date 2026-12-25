package test

import (
	"cpa-usage-keeper/internal/config"
	"strings"
	"testing"
)

func TestRankingSwitch(t *testing.T) {
	for _, value := range []string{"", "true", "false", "invalid"} {
		t.Run(value, func(t *testing.T) {
			// AUTH_ENABLED=false 只对 incumbent 合法，必须清掉 TestMain 注入的 coworker 上游变量。
			t.Setenv("MAIN_SQLITE_PATH", "")
			t.Setenv("CREDIT_MANAGER_BASE_URL", "")
			t.Setenv("CREDIT_MANAGER_ADMIN_KEY", "")
			file := writeAuthConfig(t, "AUTH_ENABLED=false\n")
			t.Setenv("RANKING_ENABLED", value)
			cfg, err := config.Load(config.LoadOptions{EnvFile: file})
			if value == "invalid" {
				if err == nil || !strings.Contains(err.Error(), "RANKING_ENABLED") {
					t.Fatalf("expected invalid switch, got %v", err)
				}
				return
			}
			if err != nil || cfg.RankingEnabled != (value != "false") {
				t.Fatalf("incorrect ranking switch %q: %v", value, err)
			}
		})
	}
}

func TestRankingForcedOffForCoworkerInstall(t *testing.T) {
	for _, value := range []string{"", "true"} {
		t.Run("RANKING_ENABLED="+value, func(t *testing.T) {
			file := writeAuthConfig(t, "AUTH_ENABLED=true\nLOGIN_PASSWORD=test-login-password\n")
			t.Setenv("RANKING_ENABLED", value)
			t.Setenv("MAIN_SQLITE_PATH", "/srv/cpa-usage-keeper/data/main.db")
			t.Setenv("CREDIT_MANAGER_BASE_URL", "http://127.0.0.1:8317")
			t.Setenv("CREDIT_MANAGER_ADMIN_KEY", "test-credit-manager-admin-key")
			cfg, err := config.Load(config.LoadOptions{EnvFile: file})
			if err != nil {
				t.Fatalf("Load returned error: %v", err)
			}
			if cfg.RankingEnabled {
				t.Fatalf("expected ranking disabled for coworker install with RANKING_ENABLED=%q", value)
			}
		})
	}
}

func TestRequestLogAccessForcedOffForCoworkerInstall(t *testing.T) {
	for _, value := range []string{"", "true"} {
		t.Run("CPA_REQUEST_LOG_ACCESS_ENABLED="+value, func(t *testing.T) {
			file := writeAuthConfig(t, "AUTH_ENABLED=true\nLOGIN_PASSWORD=test-login-password\n")
			t.Setenv("CPA_REQUEST_LOG_ACCESS_ENABLED", value)
			t.Setenv("MAIN_SQLITE_PATH", "/srv/cpa-usage-keeper/data/main.db")
			t.Setenv("CREDIT_MANAGER_BASE_URL", "http://127.0.0.1:8317")
			t.Setenv("CREDIT_MANAGER_ADMIN_KEY", "test-credit-manager-admin-key")
			cfg, err := config.Load(config.LoadOptions{EnvFile: file})
			if err != nil {
				t.Fatalf("Load returned error: %v", err)
			}
			if cfg.CPARequestLogAccessEnabled {
				t.Fatalf("expected request log access off for coworker install with CPA_REQUEST_LOG_ACCESS_ENABLED=%q", value)
			}
		})
	}
}
