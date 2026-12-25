package app

import (
	"path/filepath"
	"testing"
	"time"

	"cpa-usage-keeper/internal/auth"
	"cpa-usage-keeper/internal/config"
	"cpa-usage-keeper/internal/repository"
)

// An incumbent's API key viewer session points at a CPA key id that the coworker
// renumbers on sync. Startup must drop those sessions from the persisted store
// before the session cache is built, and keep admin sessions.
func TestRevokeCoworkerAPIKeyViewerSessionsKeepsAdminSessions(t *testing.T) {
	db, err := repository.OpenDatabase(config.Config{SQLitePath: filepath.Join(t.TempDir(), "keeper.db")})
	if err != nil {
		t.Fatalf("open database: %v", err)
	}
	sqlDB, err := db.DB()
	if err != nil {
		t.Fatalf("sql database: %v", err)
	}
	// Windows cannot remove the temporary directory while the file is open.
	t.Cleanup(func() { _ = sqlDB.Close() })
	store := auth.NewGormSessionStore(db)
	sessions := auth.NewPersistentSessionManager(time.Hour, store)
	viewerToken, _, err := sessions.CreateAPIKeyViewer(42)
	if err != nil {
		t.Fatalf("create viewer session: %v", err)
	}
	adminToken, _, err := sessions.CreateWithSource(auth.SessionSourceStandard)
	if err != nil {
		t.Fatalf("create admin session: %v", err)
	}

	if err := revokeCoworkerAPIKeyViewerSessions(store); err != nil {
		t.Fatalf("revoke API key viewer sessions: %v", err)
	}

	reloaded := auth.NewPersistentSessionManager(time.Hour, store)
	if _, ok := reloaded.Get(viewerToken); ok {
		t.Fatal("API key viewer session survived coworker startup")
	}
	if _, ok := reloaded.Get(adminToken); !ok {
		t.Fatal("admin session was revoked by coworker startup")
	}
}
