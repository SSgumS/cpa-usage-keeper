package test

import (
	"errors"
	"fmt"
	"strings"
	"testing"
	"time"

	"cpa-usage-keeper/internal/auth"
)

// flakyCoworkerStore injects transient store failures while delegating
// everything else to the real GORM store.
type flakyCoworkerStore struct {
	*auth.GormSessionStore
	kidFailures    int
	expiryFailures int
}

func (s *flakyCoworkerStore) DeleteByCoworkerKID(kid string, createdBefore time.Time) (int64, error) {
	if s.kidFailures > 0 {
		s.kidFailures--
		return 0, errors.New("transient coworker delete failure")
	}
	return s.GormSessionStore.DeleteByCoworkerKID(kid, createdBefore)
}

func (s *flakyCoworkerStore) DeleteExpired(now time.Time) error {
	if s.expiryFailures > 0 {
		s.expiryFailures--
		return errors.New("transient expiry failure")
	}
	return s.GormSessionStore.DeleteExpired(now)
}

func TestDeleteCoworkerSessionsByKIDRemovesCacheAndStore(t *testing.T) {
	db := openSessionDatabase(t)
	store := auth.NewGormSessionStore(db)
	baseTime := time.Date(2026, 12, 16, 10, 0, 0, 0, time.UTC)
	manager := auth.NewPersistentSessionManager(time.Hour, store)
	setSessionManagerField(manager, "now", func() time.Time { return baseTime })
	generated := 0
	setSessionManagerField(manager, "generate", func() (string, error) {
		generated++
		return "coworker-token-" + string(rune('0'+generated)), nil
	})

	first, _, err := manager.CreateCoworkerWithSourceAndMetadata("kid-a", "cmk:kid-a", auth.SessionSourceStandard, auth.SessionClientMetadata{})
	if err != nil {
		t.Fatalf("create first coworker session: %v", err)
	}
	setSessionManagerField(manager, "now", func() time.Time { return baseTime.Add(time.Minute) })
	second, _, err := manager.CreateCoworkerWithSourceAndMetadata("kid-a", "cmk:kid-a", auth.SessionSourceStandard, auth.SessionClientMetadata{})
	if err != nil {
		t.Fatalf("create second coworker session: %v", err)
	}
	other, _, err := manager.CreateCoworkerWithSourceAndMetadata("kid-b", "cmk:kid-b", auth.SessionSourceStandard, auth.SessionClientMetadata{})
	if err != nil {
		t.Fatalf("create other kid session: %v", err)
	}
	admin, _, err := manager.Create()
	if err != nil {
		t.Fatalf("create admin session: %v", err)
	}

	// Cutoff revokes only sessions created before it.
	cut := baseTime.Add(30 * time.Second)
	result, err := manager.DeleteCoworkerSessionsByKID("kid-a", cut)
	if err != nil {
		t.Fatalf("delete with cutoff returned error: %v", err)
	}
	if result.Deleted != 1 {
		t.Fatalf("expected 1 revoked session before cutoff, got %+v", result)
	}
	if manager.Validate(first) {
		t.Fatal("expected first session revoked")
	}
	if !manager.Validate(second) {
		t.Fatal("expected session created after cutoff to survive")
	}

	// Zero cutoff revokes all remaining sessions for the kid.
	result, err = manager.DeleteCoworkerSessionsByKID("kid-a", time.Time{})
	if err != nil {
		t.Fatalf("delete with zero cutoff returned error: %v", err)
	}
	if result.Deleted == 0 {
		t.Fatalf("expected remaining session revoked, got %+v", result)
	}
	if manager.Validate(second) {
		t.Fatal("expected second session revoked")
	}
	// Other kids and admin sessions are untouched.
	if !manager.Validate(other) || !manager.Validate(admin) {
		t.Fatal("unrelated sessions must survive coworker revocation")
	}

	// Persisted rows are gone too: a fresh manager cannot load them.
	restarted := auth.NewPersistentSessionManager(time.Hour, auth.NewGormSessionStore(db))
	setSessionManagerField(restarted, "now", func() time.Time { return baseTime.Add(time.Minute) })
	if restarted.Validate(first) || restarted.Validate(second) {
		t.Fatal("expected persisted coworker sessions deleted from store")
	}
	if !restarted.Validate(other) {
		t.Fatal("expected other kid persisted session to remain")
	}
}

func TestDeleteCoworkerSessionsByKIDTransientStoreFailureEnforcedAndRetried(t *testing.T) {
	db := openSessionDatabase(t)
	store := &flakyCoworkerStore{GormSessionStore: auth.NewGormSessionStore(db)}
	baseTime := time.Date(2026, 12, 16, 10, 0, 0, 0, time.UTC)
	manager := auth.NewPersistentSessionManager(time.Hour, store)
	setSessionManagerField(manager, "now", func() time.Time { return baseTime })
	setSessionManagerField(manager, "generate", func() (string, error) { return "coworker-flaky-token", nil })

	token, _, err := manager.CreateCoworkerWithSourceAndMetadata("kid-a", "cmk:kid-a", auth.SessionSourceStandard, auth.SessionClientMetadata{})
	if err != nil {
		t.Fatalf("create coworker session: %v", err)
	}

	store.kidFailures = 1
	result, err := manager.DeleteCoworkerSessionsByKID("kid-a", time.Time{})
	if err == nil {
		t.Fatal("expected transient store failure to be returned as an error")
	}
	if result.Deleted != 1 {
		t.Fatalf("in-memory revocation must still apply, got %+v", result)
	}
	if _, ok, err := store.Get(token); err != nil || !ok {
		t.Fatalf("failed store delete must leave the persisted row for retry: ok=%v err=%v", ok, err)
	}
	// The persisted row is still present, but the pending revocation keeps it denied.
	if manager.Validate(token) {
		t.Fatal("pending revocation must deny the persisted session despite store failure")
	}

	if _, err := manager.DeleteCoworkerSessionsByKID("kid-a", time.Time{}); err != nil {
		t.Fatalf("retry after store recovery returned error: %v", err)
	}
	if _, ok, err := store.Get(token); err != nil || ok {
		t.Fatalf("retry must drain the persisted row: ok=%v err=%v", ok, err)
	}
	if manager.Validate(token) {
		t.Fatal("drained revocation must keep the session denied")
	}
}

func TestCleanupExpiredStoreFailureReturnsErrorWithoutPanic(t *testing.T) {
	db := openSessionDatabase(t)
	store := &flakyCoworkerStore{GormSessionStore: auth.NewGormSessionStore(db)}
	baseTime := time.Date(2026, 12, 16, 10, 0, 0, 0, time.UTC)
	manager := auth.NewPersistentSessionManager(time.Hour, store)
	setSessionManagerField(manager, "now", func() time.Time { return baseTime })
	setSessionManagerField(manager, "generate", func() (string, error) { return "expiry-token", nil })

	token, _, err := manager.Create()
	if err != nil {
		t.Fatalf("create session: %v", err)
	}
	store.expiryFailures = 1
	if err := manager.CleanupExpired(); err == nil {
		t.Fatal("expected expiry store failure to be returned")
	}
	if !manager.Validate(token) {
		t.Fatal("a failed expiry sweep must not revoke live sessions")
	}
}

func TestNewLoginAfterReenableIsAllowedWhileOldSessionsStayDenied(t *testing.T) {
	db := openSessionDatabase(t)
	store := &flakyCoworkerStore{GormSessionStore: auth.NewGormSessionStore(db)}
	baseTime := time.Date(2026, 12, 16, 10, 0, 0, 0, time.UTC)
	clock := baseTime
	manager := auth.NewPersistentSessionManager(time.Hour, store)
	setSessionManagerField(manager, "now", func() time.Time { return clock })
	generated := 0
	setSessionManagerField(manager, "generate", func() (string, error) {
		generated++
		return fmt.Sprintf("token-%d", generated), nil
	})

	old, _, err := manager.CreateCoworkerWithSourceAndMetadata("kid-a", "cmk:kid-a", auth.SessionSourceStandard, auth.SessionClientMetadata{})
	if err != nil {
		t.Fatalf("create old session: %v", err)
	}
	// Both the revocation delete and the login-time retry fail.
	store.kidFailures = 2
	if _, err := manager.DeleteCoworkerSessionsByKID("kid-a", time.Time{}); err == nil {
		t.Fatal("expected revocation store failure to be returned")
	}

	clock = baseTime.Add(time.Minute)
	fresh, _, err := manager.CreateCoworkerWithSourceAndMetadata("kid-a", "cmk:kid-a", auth.SessionSourceStandard, auth.SessionClientMetadata{})
	if err != nil {
		t.Fatalf("new login after re-enable must succeed despite pending retry: %v", err)
	}
	if !manager.Validate(fresh) {
		t.Fatal("new login after re-enable must validate")
	}
	if manager.Validate(old) {
		t.Fatal("session created before the revocation must stay denied")
	}

	// Store recovers: the next login retries the pending delete and still allows the new session.
	if _, _, err := manager.CreateCoworkerWithSourceAndMetadata("kid-a", "cmk:kid-a", auth.SessionSourceStandard, auth.SessionClientMetadata{}); err != nil {
		t.Fatalf("login after store recovery returned error: %v", err)
	}
	if !manager.Validate(fresh) {
		t.Fatal("recovered retry must not revoke sessions created after the cutoff")
	}
}

func TestPendingCoworkerRevocationsAreBounded(t *testing.T) {
	db := openSessionDatabase(t)
	store := &flakyCoworkerStore{GormSessionStore: auth.NewGormSessionStore(db), kidFailures: 1 << 30}
	manager := auth.NewPersistentSessionManager(time.Hour, store)
	setSessionManagerField(manager, "now", func() time.Time {
		return time.Date(2026, 12, 16, 10, 0, 0, 0, time.UTC)
	})

	for i := 0; i < 1024; i++ {
		if _, err := manager.DeleteCoworkerSessionsByKID(fmt.Sprintf("kid-%d", i), time.Time{}); err == nil {
			t.Fatalf("store failure for kid-%d must be returned", i)
		}
	}
	_, err := manager.DeleteCoworkerSessionsByKID("kid-overflow", time.Time{})
	if err == nil || !strings.Contains(err.Error(), "capacity") {
		t.Fatalf("expected pending capacity error on overflow, got %v", err)
	}
}

func TestGormSessionStoreDeleteByCoworkerKIDCutoff(t *testing.T) {
	db := openSessionDatabase(t)
	store := auth.NewGormSessionStore(db)
	before := time.Date(2026, 12, 16, 10, 0, 0, 0, time.UTC)
	for _, token := range []string{"old", "new"} {
		session := auth.Session{
			Role: auth.RoleCoworker, Source: auth.SessionSourceStandard,
			CoworkerKID: "kid-x", CoworkerPrincipal: "cmk:kid-x",
			ExpiresAt: before.Add(time.Hour), CreatedAt: before,
		}
		if token == "new" {
			session.CreatedAt = before.Add(2 * time.Minute)
		}
		if err := store.Save(token, session); err != nil {
			t.Fatalf("save %s: %v", token, err)
		}
	}
	deleted, err := store.DeleteByCoworkerKID("kid-x", before.Add(time.Minute))
	if err != nil || deleted != 1 {
		t.Fatalf("expected 1 row deleted before cutoff, got %d err=%v", deleted, err)
	}
	if _, ok, err := store.Get("old"); err != nil || ok {
		t.Fatalf("expected old session removed: ok=%v err=%v", ok, err)
	}
	if _, ok, err := store.Get("new"); err != nil || !ok {
		t.Fatalf("expected new session retained: ok=%v err=%v", ok, err)
	}
	deleted, err = store.DeleteByCoworkerKID("kid-x", time.Time{})
	if err != nil || deleted != 1 {
		t.Fatalf("expected remaining row deleted with zero cutoff, got %d err=%v", deleted, err)
	}
}
