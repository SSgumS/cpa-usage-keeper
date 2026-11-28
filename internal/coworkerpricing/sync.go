package coworkerpricing

import (
	"context"
	"encoding/json"
	"time"

	"cpa-usage-keeper/internal/coworkerupstream"
	"github.com/sirupsen/logrus"
)

// SyncRunner refreshes the effective pricing snapshot on the sync interval.
// Failure never replaces the previous complete snapshot; staleness surfaces
// through snapshot age instead of fabricated partial freshness.
// (ref: DL-006, DL-011)
type SyncRunner struct {
	client   *coworkerupstream.Client
	store    *SnapshotStore
	interval time.Duration
	// pairsProvider supplies the provider/model pairs to resolve; static config
	// or the union of models seen in recent coworker events.
	pairsProvider func(ctx context.Context) ([]coworkerupstream.EffectivePair, error)
}

func NewSyncRunner(client *coworkerupstream.Client, store *SnapshotStore, interval time.Duration) *SyncRunner {
	return &SyncRunner{client: client, store: store, interval: interval}
}

// SetPairsProvider wires the pair source at startup; nil means revision-only
// refresh, which the contract allows (empty input returns revision only).
func (r *SyncRunner) SetPairsProvider(provider func(ctx context.Context) ([]coworkerupstream.EffectivePair, error)) {
	r.pairsProvider = provider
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
		r.refreshOnce(ctx)
		select {
		case <-ctx.Done():
			return nil
		case <-ticker.C:
		}
	}
}

func (r *SyncRunner) refreshOnce(ctx context.Context) error {
	var pairs []coworkerupstream.EffectivePair
	if r.pairsProvider != nil {
		resolved, err := r.pairsProvider(ctx)
		if err != nil {
			logrus.WithError(err).Warn("coworker pricing pair resolution failed; retaining previous snapshot")
			return err
		}
		pairs = resolved
	}
	response, err := r.client.FetchEffectivePricing(ctx, pairs)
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
	return nil
}
