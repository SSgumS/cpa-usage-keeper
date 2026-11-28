package api

import (
	"context"
	"fmt"
	"time"

	"cpa-usage-keeper/internal/coworkerupstream"
	"github.com/sirupsen/logrus"
)

const defaultConnectedAccountsSyncInterval = time.Minute

// ConnectedAccountsSyncRunner refreshes the server-side connected-accounts
// snapshot independently of coworker requests. Incomplete fetches are dropped
// by the cache, so a transient upstream failure never erases the last complete
// snapshot.
type ConnectedAccountsSyncRunner struct {
	upstream    *coworkerupstream.Client
	cache       *ConnectedAccountsCache
	interval    time.Duration
	pageSize    int
	maxPages    int
	maxAccounts int
}

func NewConnectedAccountsSyncRunner(upstream *coworkerupstream.Client, cache *ConnectedAccountsCache, interval time.Duration, pageSize, maxPages, maxAccounts int) *ConnectedAccountsSyncRunner {
	if interval <= 0 {
		interval = defaultConnectedAccountsSyncInterval
	}
	if pageSize <= 0 {
		pageSize = 24
	}
	if maxPages <= 0 {
		maxPages = 84
	}
	if maxAccounts <= 0 {
		maxAccounts = 2000
	}
	return &ConnectedAccountsSyncRunner{
		upstream: upstream, cache: cache, interval: interval,
		pageSize: pageSize, maxPages: maxPages, maxAccounts: maxAccounts,
	}
}

// Run refreshes once immediately so a new installation does not wait a full
// interval for its first complete snapshot, then keeps the configured cadence.
func (r *ConnectedAccountsSyncRunner) Run(ctx context.Context) error {
	if r == nil || r.upstream == nil || r.cache == nil {
		return fmt.Errorf("connected accounts sync runner is not configured")
	}
	if r.interval <= 0 {
		return fmt.Errorf("connected accounts sync interval must be positive")
	}
	r.refresh(ctx)
	ticker := time.NewTicker(r.interval)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return nil
		case <-ticker.C:
			r.refresh(ctx)
		}
	}
}

func (r *ConnectedAccountsSyncRunner) refresh(ctx context.Context) {
	if err := refreshConnectedAccountsOnce(ctx, r.upstream, r.cache, r.pageSize, r.maxPages, r.maxAccounts); err != nil && ctx.Err() == nil {
		logrus.WithError(err).Warn("connected accounts refresh failed")
	}
}
