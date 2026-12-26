package test

import (
	"net/http"
	"os"
	"path/filepath"
	"testing"
	"time"

	keeperapi "cpa-usage-keeper/internal/api"
	"cpa-usage-keeper/internal/auth"
	"cpa-usage-keeper/internal/config"
	"cpa-usage-keeper/internal/logging"
	"cpa-usage-keeper/internal/pricing"
	"cpa-usage-keeper/internal/service"
	"github.com/gin-gonic/gin"
	"github.com/sirupsen/logrus"
	logtest "github.com/sirupsen/logrus/hooks/test"
)

const keeperLogsPath = "/api/v1/keeper-logs"

func keeperLogsRouter(t *testing.T, sessions *auth.SessionManager, coworkerInstall bool, logs config.Config) *gin.Engine {
	t.Helper()
	harness := newCoworkerHarness(t, newCoworkerUpstreamStub(), time.Minute)
	authConfig := keeperapi.AuthConfig{Enabled: true, LoginPassword: coworkerTestPassword, SessionTTL: time.Hour}
	providers := keeperapi.OptionalProviders{KeeperLogs: logging.NewReader(logs)}
	if coworkerInstall {
		providers.Coworker = harness.providers
	}
	return keeperapi.NewRouter(nil, nil, service.NewUsageService(harness.db, pricing.NewCatalog(pricing.EmptySnapshot())), nil,
		authConfig, keeperapi.NewAuthHandler(authConfig, sessions), "", providers)
}

func keeperLogsFixture(t *testing.T) config.Config {
	t.Helper()
	dir := t.TempDir()
	line := "2026-12-26T10:00:00Z | warn  | fixture line\n"
	if err := os.WriteFile(filepath.Join(dir, "cpa-usage-keeper-2026-12-26.log"), []byte(line), 0o600); err != nil {
		t.Fatal(err)
	}
	return config.Config{LogFileEnabled: true, LogDir: dir}
}

func sessionCookie(t *testing.T, token string, err error) *http.Cookie {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
	return &http.Cookie{Name: "cpa_usage_keeper_session", Value: token}
}

func TestKeeperLogsAccessOnACoworkerInstall(t *testing.T) {
	sessions := auth.NewSessionManager(time.Hour)
	router := keeperLogsRouter(t, sessions, true, keeperLogsFixture(t))
	token, _, err := sessions.CreateWithSource(auth.SessionSourceStandard)
	admin := sessionCookie(t, token, err)
	token, _, err = sessions.CreateAPIKeyViewerWithSource(42, auth.SessionSourceStandard)
	viewer := sessionCookie(t, token, err)

	response := coworkerGet(t, router, keeperLogsPath, admin)
	if response.Code != http.StatusOK || response.Header().Get("Cache-Control") != "no-store" {
		t.Fatalf("admin: %d %s", response.Code, response.Body.String())
	}
	body := decodeBody(t, response)
	lines := body["lines"].([]any)
	if body["state"] != "ok" || len(lines) != 1 || lines[0].(map[string]any)["text"] != "fixture line" || body["older"] != nil {
		t.Fatalf("body = %v", body)
	}
	// A coworker install revokes key viewer sessions before any role check.
	if response := coworkerGet(t, router, keeperLogsPath, viewer); response.Code != http.StatusUnauthorized {
		t.Fatalf("key viewer: %d", response.Code)
	}
	if response := coworkerGet(t, router, keeperLogsPath, nil); response.Code != http.StatusUnauthorized {
		t.Fatalf("no session: %d", response.Code)
	}
	for _, query := range []string{"?before=x", "?after=../2026-12-26:0", "?before=2026-12-26:0&after=2026-12-26:0", "?limit=0", "?limit=x", "?level=info"} {
		if response := coworkerGet(t, router, keeperLogsPath+query, admin); response.Code != http.StatusBadRequest {
			t.Errorf("%s: %d", query, response.Code)
		}
	}
	if response := coworkerGet(t, router, keeperLogsPath+"?limit=100000&level=error", admin); response.Code != http.StatusOK {
		t.Fatalf("large limit: %d", response.Code)
	}
}

func TestKeeperLogsAbsentOnAMainInstall(t *testing.T) {
	sessions := auth.NewSessionManager(time.Hour)
	router := keeperLogsRouter(t, sessions, false, keeperLogsFixture(t))
	token, _, err := sessions.CreateWithSource(auth.SessionSourceStandard)

	if response := coworkerGet(t, router, keeperLogsPath, sessionCookie(t, token, err)); response.Code != http.StatusNotFound {
		t.Fatalf("main install: %d", response.Code)
	}
}

func TestKeeperLogsStates(t *testing.T) {
	file := filepath.Join(t.TempDir(), "not-a-directory")
	if err := os.WriteFile(file, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	for name, tc := range map[string]struct {
		logs config.Config
		code int
		key  string
		want string
	}{
		"logging off": {config.Config{LogDir: t.TempDir()}, http.StatusOK, "state", "disabled"},
		"no files":    {config.Config{LogFileEnabled: true, LogDir: t.TempDir()}, http.StatusOK, "state", "empty"},
		"unreadable":  {config.Config{LogFileEnabled: true, LogDir: file}, http.StatusServiceUnavailable, "code", "keeper_logs_unavailable"},
	} {
		t.Run(name, func(t *testing.T) {
			sessions := auth.NewSessionManager(time.Hour)
			router := keeperLogsRouter(t, sessions, true, tc.logs)
			token, _, err := sessions.CreateWithSource(auth.SessionSourceStandard)
			cookie := sessionCookie(t, token, err)
			original := logrus.StandardLogger().ReplaceHooks(make(logrus.LevelHooks))
			t.Cleanup(func() { logrus.StandardLogger().ReplaceHooks(original) })
			hook := logtest.NewGlobal()

			response := coworkerGet(t, router, keeperLogsPath, cookie)

			if response.Code != tc.code || decodeBody(t, response)[tc.key] != tc.want {
				t.Fatalf("%d %s", response.Code, response.Body.String())
			}
			if entries := hook.AllEntries(); len(entries) != 0 {
				t.Fatalf("handler logged %q", entries[0].Message)
			}
		})
	}
}
