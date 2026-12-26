package coworkerpricing

import (
	"context"
	"encoding/json"
	"fmt"
	"math"
	"time"

	"cpa-usage-keeper/internal/coworkerupstream"
	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/repository"
	"gorm.io/gorm"
	"gorm.io/plugin/dbresolver"
)

const (
	settlementPageSize = 1000
	currentEventTable  = "usage_events"
	// pricedEventColumns is every column that pricing and repricing read; settlement and correction
	// share it because a column missing from it prices wrongly without an error.
	pricedEventColumns = "id, provider, model, model_alias, executor_type, service_tier, " +
		"input_tokens, output_tokens, reasoning_tokens, cached_tokens, cache_read_tokens, cache_creation_tokens, total_tokens, " +
		"cost_usd, cost_available, cost_status, pricing_revision"
)

// AggregationGate is the pause/catch-up seam owned by the poller; settlement
// pauses ordinary rollup turns and catches overview buckets to the fixed event
// target before applying cost deltas. (ref: DL-003)
type AggregationGate interface {
	Pause(ctx context.Context) (func(), error)
	CatchUpOverviewTo(ctx context.Context, targetEventID int64) error
}

// Settler reconciles provisional/pending events against a fresh pricing
// snapshot and applies exactly-once deltas to generic overview buckets.
// (ref: DL-003)
type Settler struct {
	store      *SnapshotStore
	db         *gorm.DB
	gate       AggregationGate
	staleAfter time.Duration
	now        func() time.Time
}

type SettlerOptions struct {
	Store      *SnapshotStore
	DB         *gorm.DB
	Gate       AggregationGate
	StaleAfter time.Duration
	Now        func() time.Time
}

func NewSettler(options SettlerOptions) *Settler {
	now := options.Now
	if now == nil {
		now = time.Now
	}
	db := options.DB
	if db == nil && options.Store != nil {
		db = options.Store.DB()
	}
	return &Settler{store: options.Store, db: db, gate: options.Gate, staleAfter: options.StaleAfter, now: now}
}

// Run settles rows only when a fresh snapshot exists; it pauses aggregation,
// catches overview up to the target event id, pages the provisional/pending
// rows, then recomputes cost_stale quota cycles.
// (ref: DL-003)
func (s *Settler) Run(ctx context.Context) error {
	if s == nil || s.store == nil || s.db == nil {
		return fmt.Errorf("coworker pricing settler is not configured")
	}
	now := s.now()
	snapshot, fresh, err := s.store.Fresh(now, s.staleAfter)
	if err != nil {
		return err
	}
	if !fresh {
		return nil
	}
	var items []coworkerupstream.EffectiveItem
	if err := json.Unmarshal(snapshot.ItemsJSON, &items); err != nil {
		return fmt.Errorf("decode fresh pricing snapshot: %w", err)
	}
	candidates, err := s.hasCandidateRows(ctx)
	if err != nil {
		return err
	}
	if !candidates {
		return nil
	}
	if s.gate == nil {
		return fmt.Errorf("coworker pricing settlement gate is not configured")
	}
	resume, err := s.gate.Pause(ctx)
	if err != nil {
		return err
	}
	if resume != nil {
		defer resume()
	}
	target, err := repository.LoadUsageAggregationTargetEventID(ctx, s.db)
	if err != nil {
		return err
	}
	if err := s.gate.CatchUpOverviewTo(ctx, target); err != nil {
		return err
	}
	// usage_events comes first: a sync round can archive a row meanwhile, and the second pass still
	// finds it. Archived rows are already counted and can have ids above the target.
	for _, table := range repository.CoworkerEventTables {
		limit := target
		if table != currentEventTable {
			limit = math.MaxInt64
		}
		if err := s.settlePages(ctx, table, snapshot, items, limit); err != nil {
			return err
		}
	}
	if _, err := repository.RecomputeCostStaleQuotaCycles(repository.WithQuotaCycleStampSuppressed(ctx), s.db, now, target); err != nil {
		return err
	}
	return nil
}

func (s *Settler) hasCandidateRows(ctx context.Context) (bool, error) {
	for _, table := range repository.CoworkerEventTables {
		var id int64
		err := s.db.Clauses(dbresolver.Read).WithContext(ctx).Table(table).
			Select("id").
			Where("COALESCE(cost_status, '') IN ?", []string{CostStatusProvisional, CostStatusPending}).
			Order("id ASC").Limit(1).Scan(&id).Error
		if err != nil {
			return false, fmt.Errorf("probe provisional/pending rows of %s: %w", table, err)
		}
		if id > 0 {
			return true, nil
		}
	}
	return false, nil
}

// settlePages reprices the open rows of one local event table up to and including maxID.
func (s *Settler) settlePages(ctx context.Context, table string, snapshot Snapshot, items []coworkerupstream.EffectiveItem, maxID int64) error {
	for afterID := int64(0); afterID < maxID; {
		if err := ctx.Err(); err != nil {
			return err
		}
		var page []entities.UsageEvent
		if err := s.db.Clauses(dbresolver.Read).WithContext(ctx).Table(table).
			Select(pricedEventColumns).
			Where("id > ? AND id <= ?", afterID, maxID).
			Where("COALESCE(cost_status, '') IN ?", []string{CostStatusProvisional, CostStatusPending}).
			Order("id ASC").Limit(settlementPageSize).Find(&page).Error; err != nil {
			return fmt.Errorf("load settlement page of %s: %w", table, err)
		}
		if len(page) == 0 {
			return nil
		}
		updates := make([]repository.CoworkerCostSettlement, 0, len(page))
		for i := range page {
			event := page[i]
			cost, status := costForItems(&event, items)
			update := repository.CoworkerCostSettlement{
				EventID:    event.ID,
				CostUSD:    0,
				CostStatus: status,
			}
			if status == CostStatusFinal {
				update.CostMicroUSD = &cost
				update.CostUSD = float64(cost) / 1_000_000
				update.CostAvailable = true
			}
			if snapshot.Revision != "" {
				revision := billedRevision(snapshot.Revision)
				update.PricingRevision = &revision
			}
			updates = append(updates, update)
		}
		if err := repository.ApplyCoworkerCostSettlementBatch(ctx, s.db, updates); err != nil {
			return err
		}
		afterID = page[len(page)-1].ID
		if len(page) < settlementPageSize {
			return nil
		}
	}
	return nil
}

// costForItems applies the fresh-answer matrix against decoded snapshot items:
// a valid priced answer is final, a valid non-price answer (disabled/denied/
// per_image/overflow) is unknown, and absence remains pending.
func costForItems(event *entities.UsageEvent, items []coworkerupstream.EffectiveItem) (int64, string) {
	cost, found, usable := priceEvent(event, items)
	switch {
	case !found:
		return 0, CostStatusPending
	case !usable:
		return 0, CostStatusUnknown
	}
	return cost, CostStatusFinal
}
