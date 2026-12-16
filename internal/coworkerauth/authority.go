package coworkerauth

import (
	"context"
	"errors"
	"fmt"
	"sync"
	"time"

	"cpa-usage-keeper/internal/entities"
	"github.com/sirupsen/logrus"
)

// Authority decides offline coworker login, records online validation
// outcomes, and revokes local verifiers and sessions for a kid.
// (ref: DL-007, DL-009)
type Authority struct {
	store *Store

	mu       sync.RWMutex
	onRevoke func(kid string, createdBefore time.Time) error
	refresh  func(ctx context.Context) error

	now func() time.Time
}

func NewAuthority(store *Store, onRevoke func(kid string, createdBefore time.Time) error) *Authority {
	return &Authority{store: store, onRevoke: onRevoke, now: time.Now}
}

func (a *Authority) SetRevocationCallback(onRevoke func(kid string, createdBefore time.Time) error) {
	if a == nil {
		return
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	a.onRevoke = onRevoke
}

func (a *Authority) SetRefresher(refresh func(ctx context.Context) error) {
	if a == nil {
		return
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	a.refresh = refresh
}

// OfflineAuthorize accepts only a key whose inventory row is active and whose
// verifier is bound to that same inventory key id and matches the raw key.
// (ref: DL-007)
func (a *Authority) OfflineAuthorize(kid, rawKey string, now time.Time) bool {
	if a == nil || a.store == nil || kid == "" || rawKey == "" {
		return false
	}
	row, ok, err := a.store.Lookup(kid)
	if err != nil || !ok || !rowActive(row, now) {
		return false
	}
	verifier, found, err := a.store.GetVerifier(kid)
	if err != nil || !found || verifier.KeyID == nil || *verifier.KeyID != row.KeyID {
		return false
	}
	return Verify(rawKey, verifier.Verifier)
}

// RecordOnlineSuccess stores a fresh argon2id verifier for the kid after an
// online credit-manager validation and binds it to the inventory key id. A
// missing inventory row triggers at most one on-demand refresh per 30s.
// (ref: DL-007)
func (a *Authority) RecordOnlineSuccess(ctx context.Context, kid, rawKey string, now time.Time) error {
	if a == nil || a.store == nil {
		return nil
	}
	row, ok, err := a.store.Lookup(kid)
	if err != nil {
		return err
	}
	if !ok {
		a.mu.RLock()
		refresh := a.refresh
		a.mu.RUnlock()
		if refresh != nil {
			if err := refresh(ctx); err != nil {
				logrus.WithError(err).Warn("coworker key inventory on-demand refresh failed")
			}
			row, ok, err = a.store.Lookup(kid)
			if err != nil {
				return err
			}
		}
	}
	keyID := ""
	if ok {
		keyID = row.KeyID
	}
	encoded, err := NewVerifier(rawKey)
	if err != nil {
		return err
	}
	return a.store.UpsertVerifier(kid, keyID, encoded, now)
}

// RecordOnlineRejection revokes the kid only when the submitted key matches a
// verifier bound to the inventory key id, or when the inventory affirmatively
// marks the key disabled, revoked, or expired. A wrong secret with a known
// public kid never evicts legitimate sessions or the verifier.
// (ref: DL-007, DL-009)
func (a *Authority) RecordOnlineRejection(kid, rawKey string, now time.Time) bool {
	if a == nil || a.store == nil || kid == "" {
		return false
	}
	row, ok, err := a.store.Lookup(kid)
	if err != nil {
		logrus.WithError(err).Warn("coworker key inventory lookup failed during rejection")
		return false
	}
	if ok && !rowActive(row, now) {
		a.revokeAndLog(kid, time.Time{})
		return true
	}
	if rawKey == "" {
		return false
	}
	verifier, found, err := a.store.GetVerifier(kid)
	if err != nil || !found || verifier.KeyID == nil {
		return false
	}
	if ok && *verifier.KeyID != row.KeyID {
		return false
	}
	if !Verify(rawKey, verifier.Verifier) {
		return false
	}
	a.revokeAndLog(kid, time.Time{})
	return true
}

// SessionAllowedWithoutUpstream allows sessions while upstream is unreachable
// unless the inventory snapshot affirmatively marks the key inactive. An
// unreadable inventory returns an error: the caller reports a temporary outage
// and neither allows the session nor treats it as revoked.
// (ref: DL-009)
func (a *Authority) SessionAllowedWithoutUpstream(kid string, now time.Time) (bool, error) {
	if a == nil || a.store == nil || kid == "" {
		return false, nil
	}
	row, ok, err := a.store.Lookup(kid)
	if err != nil {
		return false, fmt.Errorf("read coworker key inventory: %w", err)
	}
	if !ok {
		return true, nil
	}
	return rowActive(row, now), nil
}

// Revoke deletes the kid's verifier and invokes the session revocation
// callback. A zero createdBefore revokes every session for the kid; a non-zero
// cutoff revokes only sessions created before it. Both steps are attempted; the
// returned error reports any that failed, and leftover rows are retried by the
// next inventory refresh.
// (ref: DL-009)
func (a *Authority) Revoke(kid string, createdBefore time.Time) error {
	if a == nil || kid == "" {
		return nil
	}
	var errs []error
	if a.store != nil {
		if err := a.store.DeleteVerifier(kid); err != nil {
			errs = append(errs, fmt.Errorf("delete coworker key verifier: %w", err))
		}
	}
	a.mu.RLock()
	callback := a.onRevoke
	a.mu.RUnlock()
	if callback != nil {
		if err := callback(kid, createdBefore); err != nil {
			errs = append(errs, fmt.Errorf("revoke coworker sessions: %w", err))
		}
	}
	return errors.Join(errs...)
}

func (a *Authority) revokeAndLog(kid string, createdBefore time.Time) {
	if err := a.Revoke(kid, createdBefore); err != nil {
		logrus.WithError(err).WithField("kid", kid).Warn("coworker revocation incomplete; retry on next inventory refresh")
	}
}

func rowActive(row entities.CoworkerKeyInventoryRow, now time.Time) bool {
	if !row.Enabled || row.RevokedAt != nil {
		return false
	}
	if row.ExpiresAt != nil && !row.ExpiresAt.After(now) {
		return false
	}
	return true
}
