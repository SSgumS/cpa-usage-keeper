package app

import (
	"fmt"

	"cpa-usage-keeper/internal/auth"
)

// revokeCoworkerAPIKeyViewerSessions drops API key viewer sessions persisted by an
// incumbent. Their key ids come from main and the coworker renumbers them, so a
// surviving session would show another person's key alias and usage. It runs
// before the session manager is built, while no request can use the old sessions.
func revokeCoworkerAPIKeyViewerSessions(store *auth.GormSessionStore) error {
	if _, err := store.DeleteByRole(auth.RoleAPIKeyViewer); err != nil {
		return fmt.Errorf("revoke API key viewer sessions: %w", err)
	}
	return nil
}
