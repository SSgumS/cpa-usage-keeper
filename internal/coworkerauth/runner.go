package coworkerauth

import (
	"context"
	"sync"
	"time"

	"cpa-usage-keeper/internal/coworkerupstream"
	"cpa-usage-keeper/internal/entities"
	"github.com/sirupsen/logrus"
)

const (
	defaultInventoryInterval = 5 * time.Minute
	minRefreshSpacing        = 30 * time.Second
)

// InventoryRunner refreshes the local credit-manager key inventory at startup
// and on a fixed cadence, replacing it only after a complete round and
// revoking verifiers and sessions for keys that became inactive or absent.
// (ref: DL-008, DL-009)
type InventoryRunner struct {
	upstream  coworkerupstream.KeyInventoryFetcher
	authority *Authority
	interval  time.Duration
	now       func() time.Time

	mu            sync.Mutex
	lastRefreshAt time.Time
}

func NewInventoryRunner(upstream coworkerupstream.KeyInventoryFetcher, authority *Authority, interval time.Duration) *InventoryRunner {
	if interval <= 0 {
		interval = defaultInventoryInterval
	}
	runner := &InventoryRunner{
		upstream:  upstream,
		authority: authority,
		interval:  interval,
		now:       time.Now,
	}
	if authority != nil {
		authority.SetRefresher(runner.RefreshNow)
	}
	return runner
}

// Run refreshes immediately and then every interval until ctx is canceled.
func (r *InventoryRunner) Run(ctx context.Context) error {
	if r == nil || r.upstream == nil || r.authority == nil {
		return nil
	}
	r.refreshLocked(ctx)
	ticker := time.NewTicker(r.interval)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return nil
		case <-ticker.C:
			r.refreshLocked(ctx)
		}
	}
}

// RefreshNow is the single-flight login-path refresh: concurrent callers share
// one refresh and attempts are spaced at least 30 seconds apart.
// (ref: DL-008)
func (r *InventoryRunner) RefreshNow(ctx context.Context) error {
	if r == nil || r.upstream == nil || r.authority == nil {
		return nil
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	if !r.lastRefreshAt.IsZero() && r.now().Sub(r.lastRefreshAt) < minRefreshSpacing {
		return nil
	}
	return r.refreshOnce(ctx)
}

func (r *InventoryRunner) refreshLocked(ctx context.Context) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if err := r.refreshOnce(ctx); err != nil {
		logrus.WithError(err).Warn("coworker key inventory refresh failed; retaining previous inventory")
	}
}

func (r *InventoryRunner) refreshOnce(ctx context.Context) error {
	startedAt := r.now()
	r.lastRefreshAt = startedAt
	items, err := r.upstream.FetchKeyInventory(ctx)
	if err != nil {
		return err
	}
	store := r.authority.store
	if store == nil {
		return nil
	}
	previous, err := store.ListInventory()
	if err != nil {
		return err
	}
	outstanding, err := store.OutstandingKIDs()
	if err != nil {
		return err
	}
	rows := make([]entities.CoworkerKeyInventoryRow, 0, len(items))
	for _, item := range items {
		rows = append(rows, entities.CoworkerKeyInventoryRow{
			KeyID:        item.KeyID,
			KID:          item.KID,
			Enabled:      item.Enabled,
			RevokedAt:    item.RevokedAt,
			ExpiresAt:    item.ExpiresAt,
			KeyCreatedAt: item.KeyCreatedAt,
			RefreshedAt:  startedAt,
		})
	}
	if err := store.ReplaceInventory(rows, startedAt, r.now()); err != nil {
		return err
	}
	if _, err := store.BindPending(r.now()); err != nil {
		logrus.WithError(err).Warn("bind pending coworker verifiers failed")
	}

	for _, target := range revocationTargets(previous, rows, outstanding, startedAt) {
		r.authority.revokeAndLog(target.kid, target.createdBefore)
	}
	return nil
}

type revocation struct {
	kid           string
	createdBefore time.Time
}

// revocationTargets selects only the kids whose revocation is still owed. An
// inactive key is revoked on the round it transitions from active, and while it
// still holds a verifier or persisted session, so a failed deletion is retried
// until it drains. An absent key uses the refresh-start cutoff. Steady inactive
// keys with nothing left produce no work.
func revocationTargets(previous, current []entities.CoworkerKeyInventoryRow, outstanding []string, startedAt time.Time) []revocation {
	previousByKID := make(map[string]entities.CoworkerKeyInventoryRow, len(previous))
	for _, row := range previous {
		previousByKID[row.KID] = row
	}
	currentByKID := make(map[string]entities.CoworkerKeyInventoryRow, len(current))
	for _, row := range current {
		currentByKID[row.KID] = row
	}
	leftover := make(map[string]bool, len(outstanding))
	for _, kid := range outstanding {
		leftover[kid] = true
	}

	var targets []revocation
	queued := make(map[string]bool)
	add := func(kid string, createdBefore time.Time) {
		if kid == "" || queued[kid] {
			return
		}
		queued[kid] = true
		targets = append(targets, revocation{kid: kid, createdBefore: createdBefore})
	}

	for _, row := range current {
		if rowActive(row, startedAt) {
			continue
		}
		prev, wasPresent := previousByKID[row.KID]
		if (wasPresent && rowActive(prev, startedAt)) || leftover[row.KID] {
			add(row.KID, time.Time{})
		}
	}
	for _, prev := range previous {
		if _, present := currentByKID[prev.KID]; !present {
			add(prev.KID, startedAt)
		}
	}
	for _, kid := range outstanding {
		if _, present := currentByKID[kid]; !present {
			add(kid, startedAt)
		}
	}
	return targets
}
