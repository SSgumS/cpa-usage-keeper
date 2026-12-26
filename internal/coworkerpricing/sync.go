package coworkerpricing

import (
	"context"
	"encoding/json"
	"sync"
	"time"

	"cpa-usage-keeper/internal/coworkerupstream"
	"github.com/sirupsen/logrus"
	"gorm.io/gorm"
)

// SyncRunner refreshes the effective pricing snapshot on the sync interval.
// Failure never replaces the previous complete snapshot; staleness surfaces
// through snapshot age instead of fabricated partial freshness.
// (ref: DL-006, DL-011)
type SyncRunner struct {
	client   *coworkerupstream.Client
	store    *SnapshotStore
	interval time.Duration
	// mainPairs supplies Main's distinct pairs when the source reader is open;
	// errors are logged and ignored so local pairs still quote.
	mainPairs func(ctx context.Context) ([]coworkerupstream.EffectivePair, error)
	// settlement runs after each successful snapshot replacement.
	settlement func(ctx context.Context) error
	// correction runs after a successful refresh of the Run loop only.
	correction func(ctx context.Context) error
	// mu keeps fetch, replace and settlement together: overlapping RefreshNow and Run calls
	// could otherwise store an older answer over a newer one.
	mu sync.Mutex
}

func NewSyncRunner(client *coworkerupstream.Client, store *SnapshotStore, interval time.Duration) *SyncRunner {
	return &SyncRunner{client: client, store: store, interval: interval}
}

// SetMainPairs wires the Main distinct-pair source; the runner unions it with
// local pairs through LocalPairs.
// (ref: DL-005)
func (r *SyncRunner) SetMainPairs(provider func(ctx context.Context) ([]coworkerupstream.EffectivePair, error)) {
	r.mainPairs = provider
}

// SetSettlement wires the post-replacement settlement callback; it is invoked
// only after a successful snapshot replacement and its error is returned.
// (ref: DL-004, DL-021)
func (r *SyncRunner) SetSettlement(settle func(ctx context.Context) error) {
	r.settlement = settle
}

// SetCorrection wires the one-time cost correction. RefreshNow never runs it, so it cannot use up
// the bounded startup warmup, and it runs outside the refresh mutex.
func (r *SyncRunner) SetCorrection(correct func(ctx context.Context) error) {
	r.correction = correct
}

// SnapshotCoversLocalNames reports whether the stored snapshot answers for every requested name
// found locally and in Main.
func (r *SyncRunner) SnapshotCoversLocalNames(ctx context.Context) bool {
	snapshot, found, err := r.store.Current()
	if err != nil || !found {
		return false
	}
	var items []coworkerupstream.EffectiveItem
	if err := json.Unmarshal(snapshot.ItemsJSON, &items); err != nil {
		return false
	}
	pairs, err := LocalPairs(ctx, r.store.DB(), r.mainPairs)
	if err != nil {
		logrus.WithError(err).Warn("local coworker pricing pair resolution failed")
		return false
	}
	for _, pair := range pairs {
		if _, ok := findEffectiveItem(items, pair.Model); !ok {
			return false
		}
	}
	return true
}

// RefreshNow performs one synchronous refresh before the background loop
// starts. This is what makes insertion-time pricing honest on a cold install:
// cost is computed once at insert and never rewritten, so backfill that ran
// before the first snapshot arrived would leave every historical event
// permanently unpriced. Deployment order already guarantees credit-manager is
// live before Keeper starts, so this is a warm-up, not a dependency.
func (r *SyncRunner) RefreshNow(ctx context.Context) error {
	return r.refreshOnce(ctx)
}

func (r *SyncRunner) Run(ctx context.Context) error {
	if r.client == nil || r.store == nil {
		return nil
	}
	ticker := time.NewTicker(r.interval)
	defer ticker.Stop()
	for {
		if err := r.refreshOnce(ctx); err == nil && r.correction != nil {
			if err := r.correction(ctx); err != nil && ctx.Err() == nil {
				logrus.WithError(err).Warn("coworker cost correction failed; retrying on the next refresh")
			}
		}
		select {
		case <-ctx.Done():
			return nil
		case <-ticker.C:
		}
	}
}

// cachedPairs returns the pairs of the last complete snapshot so every refresh
// requests them alongside local pairs; a round that starts before backfill or
// Main is open must not price previously quoted pairs out of the snapshot.
func (r *SyncRunner) cachedPairs() ([]coworkerupstream.EffectivePair, error) {
	if r.store == nil {
		return nil, nil
	}
	snapshot, found, err := r.store.Current()
	if err != nil || !found {
		return nil, err
	}
	var pairs []coworkerupstream.EffectivePair
	if err := json.Unmarshal(snapshot.ItemsJSON, &pairs); err != nil {
		// The payload is never logged; the round rebuilds from local and Main pairs.
		logrus.Warn("cached coworker pricing pairs are malformed; rebuilding from local pairs")
		return nil, nil
	}
	// Older snapshots hold provider-specific items; their names are asked once, without a provider.
	seen := make(map[string]struct{}, len(pairs))
	names := pairs[:0]
	for _, pair := range pairs {
		if _, exists := seen[pair.Model]; !exists {
			seen[pair.Model] = struct{}{}
			names = append(names, coworkerupstream.EffectivePair{Model: pair.Model})
		}
	}
	return names, nil
}

func (r *SyncRunner) refreshOnce(ctx context.Context) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	var db *gorm.DB
	if r.store != nil {
		db = r.store.DB()
	}
	pairs, err := LocalPairs(ctx, db, r.mainPairs)
	if err != nil {
		logrus.WithError(err).Warn("local coworker pricing pair resolution failed; retaining previous snapshot")
		return err
	}
	cached, err := r.cachedPairs()
	if err != nil {
		logrus.WithError(err).Warn("cached coworker pricing pairs unreadable; retaining previous snapshot")
		return err
	}
	pairs = append(pairs, cached...)
	response, err := r.client.FetchEffectivePricingBatched(ctx, pairs)
	if err != nil {
		// Any upstream error or partial response keeps the last complete
		// snapshot; no partial degradation state is ever constructed.
		logrus.WithError(err).Warn("effective pricing refresh failed; retaining previous snapshot")
		return err
	}
	itemsJSON, err := json.Marshal(response.Items)
	if err != nil {
		logrus.WithError(err).Warn("effective pricing items failed to encode; retaining previous snapshot")
		return err
	}
	if err := r.store.Replace(response.Revision, itemsJSON, time.Now()); err != nil {
		logrus.WithError(err).Error("pricing snapshot replace failed")
		return err
	}
	if r.settlement != nil {
		if err := r.settlement(ctx); err != nil {
			logrus.WithError(err).Warn("coworker pricing settlement failed")
			return err
		}
	}
	return nil
}
