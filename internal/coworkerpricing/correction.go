package coworkerpricing

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"strings"
	"time"

	"cpa-usage-keeper/internal/coworkerupstream"
	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/repository"
	"github.com/sirupsen/logrus"
	"gorm.io/gorm"
	"gorm.io/plugin/dbresolver"
)

const (
	correctionPageSize = settlementPageSize
	// The pause is released after this many pages so rounds that repair rollups are not blocked.
	correctionPagesPerSlice = 25
	// One refresh spends at most this long, which keeps the snapshot younger than its staleness
	// limit so new events do not turn provisional while the correction runs.
	correctionBudget = 60 * time.Second

	// correctionRows selects the settled rows that an older formula wrote, by the missing stamp. Provisional and pending
	// rows belong to the settler. A row without cost_usd or cost_available is excluded because its
	// share of the buckets is not known.
	correctionUnstamped = "COALESCE(cost_status, '') IN ('final', 'unknown', '') " +
		"AND (pricing_revision IS NULL OR pricing_revision NOT LIKE '" + billedRevisionPrefix + "%')"
	correctionRows = correctionUnstamped + " AND cost_usd IS NOT NULL AND cost_available IS NOT NULL"
)

// CorrectorOptions configures the one-time correction of stored costs.
type CorrectorOptions struct {
	Store      *SnapshotStore
	DB         *gorm.DB
	Gate       AggregationGate
	StaleAfter time.Duration
	Now        func() time.Time
	// AfterSlice runs after each slice, once aggregation has resumed.
	AfterSlice func()
}

// Corrector reprices the stored rows that an older formula wrote, newest first. The stamp on each
// row is the only persisted marker: it commits with the cost and bucket change, so a restart neither
// repeats nor skips a row, and rows written after a rollback are found again. Run is not safe for
// concurrent use.
type Corrector struct {
	options       CorrectorOptions
	pageSize      int
	pagesPerSlice int
	// done stops further checks until the next process start.
	done bool
	pass correctionPass
	// excludedCounted keeps the excluded rows to one count per process.
	excludedCounted bool
}

// correctionPass accumulates one walk over all rows, which can span several refreshes.
type correctionPass struct {
	started                                   bool
	corrected, kept, zeroed, excluded, failed int64
	beforeUSD, afterUSD, zeroedUSD            float64
}

func NewCorrector(options CorrectorOptions) *Corrector {
	if options.Now == nil {
		options.Now = time.Now
	}
	return &Corrector{options: options, pageSize: correctionPageSize, pagesPerSlice: correctionPagesPerSlice}
}

// Run corrects rows for at most correctionBudget and continues from the stamps on the next call.
func (c *Corrector) Run(ctx context.Context) error {
	if c.done {
		return nil
	}
	started := c.options.Now()
	cursor := int64(math.MaxInt64)
	for {
		more, err := c.slice(ctx, &cursor, started)
		if err != nil || !more {
			return err
		}
	}
}

// slice corrects up to pagesPerSlice pages under one aggregation pause. more reports that rows are
// left below the cursor and the time budget allows another slice.
func (c *Corrector) slice(ctx context.Context, cursor *int64, started time.Time) (more bool, err error) {
	snapshot, fresh, err := c.options.Store.Fresh(c.options.Now(), c.options.StaleAfter)
	if err != nil || !fresh {
		return false, err
	}
	var items []coworkerupstream.EffectiveItem
	if err := json.Unmarshal(snapshot.ItemsJSON, &items); err != nil {
		return false, fmt.Errorf("decode fresh pricing snapshot: %w", err)
	}
	if *cursor == math.MaxInt64 {
		pending, err := c.pending(ctx)
		if err != nil || !pending {
			c.done = err == nil
			return false, err
		}
	}

	resume, err := c.options.Gate.Pause(ctx)
	if err != nil {
		if ctx.Err() != nil {
			return false, ctx.Err()
		}
		logrus.WithError(err).Info("coworker cost correction waits for the next refresh")
		return false, nil
	}
	ran := false
	defer func() {
		if resume != nil {
			resume()
		}
		if ran && c.options.AfterSlice != nil {
			c.options.AfterSlice()
		}
	}()
	target, err := repository.LoadUsageAggregationTargetEventID(ctx, c.options.DB)
	if err != nil {
		return false, err
	}
	if err := c.options.Gate.CatchUpOverviewTo(ctx, target); err != nil {
		return false, err
	}

	finished, outOfTime := false, false
	for pages := 0; pages < c.pagesPerSlice && !finished && !outOfTime; pages++ {
		if err := ctx.Err(); err != nil {
			return false, err
		}
		if snapshot.Age(c.options.Now()) > c.options.StaleAfter {
			return false, nil
		}
		page, err := c.loadPage(ctx, *cursor, target)
		if err != nil {
			return false, err
		}
		if len(page) > 0 {
			ran = true
			if err := c.correctPage(ctx, page, items, snapshot.Revision); err != nil {
				return false, err
			}
			*cursor = page[len(page)-1].ID
		}
		finished = len(page) < c.pageSize
		outOfTime = c.options.Now().Sub(started) >= correctionBudget
	}
	if c.pass.started {
		logrus.WithFields(logrus.Fields{"corrected": c.pass.corrected, "kept": c.pass.kept, "failed": c.pass.failed, "next_below_id": *cursor}).
			Info("coworker cost correction progress")
	}
	if !finished {
		return !outOfTime, nil
	}

	// Also reached with no rows left, which is what a crash just before this step leaves behind.
	if _, err := repository.RecomputeCostStaleQuotaCycles(repository.WithQuotaCycleStampSuppressed(ctx), c.options.DB, c.options.Now(), target); err != nil {
		return false, err
	}
	ran = true
	c.finishPass()
	return false, nil
}

// pending reports whether any row or quota cycle still needs the correction.
func (c *Corrector) pending(ctx context.Context) (bool, error) {
	db := c.options.DB.Clauses(dbresolver.Read).WithContext(ctx)
	if !c.excludedCounted {
		var excluded int64
		for _, table := range repository.CoworkerEventTables {
			var count int64
			if err := db.Table(table).Where(correctionUnstamped + " AND (cost_usd IS NULL OR cost_available IS NULL)").Count(&count).Error; err != nil {
				return false, fmt.Errorf("count excluded rows of %s: %w", table, err)
			}
			excluded += count
		}
		c.excludedCounted = true
		c.pass.excluded = excluded
		if excluded > 0 {
			logrus.WithField("rows", excluded).Warn("coworker cost correction excludes rows without a stored cost")
		}
	}
	for _, table := range repository.CoworkerEventTables {
		var ids []int64
		if err := db.Table(table).Where(correctionRows).Limit(1).Pluck("id", &ids).Error; err != nil {
			return false, fmt.Errorf("probe uncorrected rows of %s: %w", table, err)
		}
		if len(ids) > 0 {
			return true, nil
		}
	}
	var stale []int64
	if err := db.Model(&entities.QuotaCycle{}).Where("cost_stale = ?", true).Limit(1).Pluck("id", &stale).Error; err != nil {
		return false, fmt.Errorf("probe cost_stale quota cycles: %w", err)
	}
	return len(stale) > 0, nil
}

// loadPage reads both tables in one statement, so a row that sync archives or restores meanwhile is
// not missed. Archived rows are already counted in the buckets and have no upper limit.
func (c *Corrector) loadPage(ctx context.Context, below, target int64) ([]entities.UsageEvent, error) {
	var page []entities.UsageEvent
	query := "SELECT " + pricedEventColumns + " FROM usage_events WHERE id < ? AND id <= ? AND " + correctionRows +
		" UNION ALL SELECT " + pricedEventColumns + " FROM usage_events_archive WHERE id < ? AND " + correctionRows +
		" ORDER BY id DESC LIMIT ?"
	if err := c.options.DB.Clauses(dbresolver.Read).WithContext(ctx).Raw(query, below, target, below, c.pageSize).Scan(&page).Error; err != nil {
		return nil, fmt.Errorf("load cost correction page: %w", err)
	}
	return page, nil
}

// correctPage writes one page. A page that fails to apply is logged and left unstamped for the next
// refresh, so one bad bucket does not stop the other pages.
func (c *Corrector) correctPage(ctx context.Context, page []entities.UsageEvent, items []coworkerupstream.EffectiveItem, revision string) error {
	writes := make([]repository.CoworkerCostCorrection, 0, len(page))
	byID := make(map[int64]int, len(page))
	for i := range page {
		write, ok := correctionFor(&page[i], items, revision)
		if !ok {
			continue
		}
		byID[write.EventID] = len(writes)
		writes = append(writes, write)
	}
	if len(writes) == 0 {
		return nil
	}
	if !c.pass.started {
		c.pass.started = true
		logrus.Info("coworker cost correction started")
	}
	written, err := repository.ApplyCoworkerCostCorrectionBatch(ctx, c.options.DB, writes)
	if err != nil {
		if ctx.Err() != nil || errors.Is(err, context.Canceled) {
			return err
		}
		c.pass.failed += int64(len(writes))
		logrus.WithError(err).WithFields(logrus.Fields{"first_id": page[len(page)-1].ID, "last_id": page[0].ID}).
			Error("coworker cost correction page failed; retrying on the next refresh")
		return nil
	}
	for _, id := range written {
		write := writes[byID[id]]
		after := write.CostUSD
		if write.KeepAmount {
			after = write.ReadCostUSD
			c.pass.kept++
		} else {
			c.pass.corrected++
			if after == 0 && write.ReadCostUSD != 0 {
				c.pass.zeroed++
				c.pass.zeroedUSD += write.ReadCostUSD
			}
		}
		c.pass.beforeUSD += write.ReadCostUSD
		c.pass.afterUSD += after
	}
	return nil
}

// correctionFor decides what one stored row becomes. ok is false when the snapshot does not answer
// for the requested name yet; the row then stays unstamped.
func correctionFor(row *entities.UsageEvent, items []coworkerupstream.EffectiveItem, revision string) (repository.CoworkerCostCorrection, bool) {
	status := ""
	if row.CostStatus != nil {
		status = *row.CostStatus
	}
	write := repository.CoworkerCostCorrection{
		CoworkerCostSettlement: repository.CoworkerCostSettlement{EventID: row.ID},
		ReadStatus:             row.CostStatus,
		ReadCostUSD:            *row.CostUSD,
		ReadRevision:           row.PricingRevision,
	}
	cost, found, usable := int64(0), false, false
	name := requestedName(row)
	if strings.TrimSpace(name) != "" {
		if cost, found, usable = priceEvent(row, items); !found {
			return write, false
		}
	}
	stamp := billedRevision(revision)
	if usable {
		write.CostMicroUSD, write.CostUSD, write.CostAvailable, write.CostStatus = &cost, float64(cost)/1_000_000, true, CostStatusFinal
		write.PricingRevision = &stamp
		return write, true
	}
	// No usable price: a stored amount is worth more than none, and the kept stamp leaves it findable.
	if status == "" {
		status = CostStatusUnknown
		if *row.CostAvailable {
			status = CostStatusFinal
		}
	}
	if strings.TrimSpace(name) == "" || (status == CostStatusFinal && *row.CostAvailable) {
		stamp = keptRevision(revision)
	}
	write.KeepAmount, write.CostStatus, write.PricingRevision = true, status, &stamp
	return write, true
}

func (c *Corrector) finishPass() {
	if c.pass.started {
		logrus.WithFields(logrus.Fields{
			"corrected": c.pass.corrected, "kept": c.pass.kept, "moved_to_zero": c.pass.zeroed, "moved_to_zero_usd": c.pass.zeroedUSD,
			"excluded": c.pass.excluded, "failed": c.pass.failed, "usd_before": c.pass.beforeUSD, "usd_after": c.pass.afterUSD,
		}).Info("coworker cost correction summary")
	}
	c.pass = correctionPass{}
}
