package coworkerpricing

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"slices"
	"strings"
	"time"

	"cpa-usage-keeper/internal/coworkerupstream"
	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/repository"
	"cpa-usage-keeper/internal/timeutil"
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
	// A price change older than this is not rechecked, and a row is rechecked when its time is
	// within the staleness limit plus this grace after the change.
	recheckLookback = 24 * time.Hour
	recheckGrace    = 2 * time.Minute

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
	// walk counts what one walk could not decide.
	walk correctionWalk
	// lostRevision is the revision under which only rows of lost rules were left.
	lostRevision string
	loggedLost   map[string]bool
	waitLogged   bool
}

type correctionWalk struct {
	revision                 string
	lost, unanswered, failed int64
}

// correctionPass accumulates one walk over all rows, which can span several refreshes.
type correctionPass struct {
	started                                   bool
	corrected, kept, zeroed, excluded, failed int64
	beforeUSD, afterUSD, zeroedUSD            float64
	byBasis                                   map[string]int64
}

func NewCorrector(options CorrectorOptions) *Corrector {
	if options.Now == nil {
		options.Now = time.Now
	}
	return &Corrector{options: options, pageSize: correctionPageSize, pagesPerSlice: correctionPagesPerSlice}
}

// Run first rechecks the rows priced around a recent rule change. It then corrects rows for at most
// correctionBudget and continues from the stamps on the next call.
func (c *Corrector) Run(ctx context.Context) error {
	// A recheck that keeps failing must not hold back the correction.
	if err := c.recheckRuleChanges(ctx); err != nil {
		if ctx.Err() != nil {
			return err
		}
		logrus.WithError(err).Error("coworker cost recheck failed; retrying on the next refresh")
	}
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
		if c.lostRevision == snapshot.Revision {
			return false, nil
		}
		pending, err := c.pending(ctx)
		if err != nil || !pending {
			c.done = err == nil
			return false, err
		}
		c.walk = correctionWalk{revision: snapshot.Revision}
	}
	if !resolvesPairs(items) {
		if !c.waitLogged {
			c.waitLogged = true
			logrus.Info("coworker cost correction waits: credit-manager does not resolve backend pricing yet")
		}
		return false, nil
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
	if c.walk.lost > 0 && c.walk.unanswered == 0 && c.walk.failed == 0 && c.walk.revision == snapshot.Revision {
		c.lostRevision = snapshot.Revision
	}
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

// recheckRuleChanges reprices rows stamped by another revision whose time falls just after a recent
// price change: an event priced between a rule change and the next refresh got the old price.
func (c *Corrector) recheckRuleChanges(ctx context.Context) error {
	now := c.options.Now()
	snapshot, fresh, err := c.options.Store.Fresh(now, c.options.StaleAfter)
	if err != nil || !fresh {
		return err
	}
	var items []coworkerupstream.EffectiveItem
	if err := json.Unmarshal(snapshot.ItemsJSON, &items); err != nil {
		return fmt.Errorf("decode fresh pricing snapshot: %w", err)
	}
	boundaries := recentBoundaries(items, now.Add(-recheckLookback), now)
	if len(boundaries) == 0 {
		return nil
	}
	// The first look runs without a pause, so a refresh with nothing to write does not stop rollups.
	writes, err := c.recheckWrites(ctx, boundaries, items, snapshot.Revision, math.MaxInt64)
	if err != nil || len(writes) == 0 {
		return err
	}
	resume, err := c.options.Gate.Pause(ctx)
	if err != nil {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		logrus.WithError(err).Info("coworker cost recheck waits for the next refresh")
		return nil
	}
	defer func() {
		if resume != nil {
			resume()
		}
		if c.options.AfterSlice != nil {
			c.options.AfterSlice()
		}
	}()
	target, err := repository.LoadUsageAggregationTargetEventID(ctx, c.options.DB)
	if err != nil {
		return err
	}
	if err := c.options.Gate.CatchUpOverviewTo(ctx, target); err != nil {
		return err
	}
	writes, err = c.recheckWrites(ctx, boundaries, items, snapshot.Revision, target)
	if err != nil {
		return err
	}
	for start := 0; start < len(writes); start += c.pageSize {
		if _, err := repository.ApplyCoworkerCostCorrectionBatch(ctx, c.options.DB, writes[start:min(start+c.pageSize, len(writes))]); err != nil {
			if ctx.Err() != nil {
				return err
			}
			logrus.WithError(err).Error("coworker cost recheck page failed; retrying on the next refresh")
		}
	}
	logrus.WithField("rows", len(writes)).Info("coworker cost recheck after a price change")
	_, err = repository.RecomputeCostStaleQuotaCycles(repository.WithQuotaCycleStampSuppressed(ctx), c.options.DB, c.options.Now(), target)
	return err
}

// recentBoundaries lists, ascending, the moments in [from, to] at which any pair changed its price.
func recentBoundaries(items []coworkerupstream.EffectiveItem, from, to time.Time) []int64 {
	var out []int64
	for _, item := range items {
		for _, segment := range item.Segments {
			if until := segment.UntilUnixMS; until != nil && *until >= from.UnixMilli() && *until <= to.UnixMilli() {
				out = append(out, *until)
			}
		}
	}
	slices.Sort(out)
	return slices.Compact(out)
}

func (c *Corrector) recheckWrites(ctx context.Context, boundaries []int64, items []coworkerupstream.EffectiveItem, revision string, maxID int64) ([]repository.CoworkerCostCorrection, error) {
	var writes []repository.CoworkerCostCorrection
	seen := map[int64]bool{}
	window := c.options.StaleAfter + recheckGrace
	for _, boundary := range boundaries {
		from := time.UnixMilli(boundary)
		var rows []entities.UsageEvent
		if err := c.options.DB.Clauses(dbresolver.Read).WithContext(ctx).Table(currentEventTable).
			Select(pricedEventColumns).
			Where("timestamp >= ? AND timestamp <= ?", timeutil.FormatStorageTime(from), timeutil.FormatStorageTime(from.Add(window))).
			Where("id <= ?", maxID).
			Where("cost_status IN ? AND cost_usd IS NOT NULL AND cost_available IS NOT NULL", []string{CostStatusFinal, CostStatusUnknown}).
			Where("pricing_revision LIKE ? AND pricing_revision NOT IN ?", billedRevisionPrefix+"%", []string{billedRevision(revision), keptRevision(revision)}).
			Order("id ASC").Find(&rows).Error; err != nil {
			return nil, fmt.Errorf("load rows to recheck: %w", err)
		}
		for i := range rows {
			if seen[rows[i].ID] {
				continue
			}
			seen[rows[i].ID] = true
			if write, _, ok := correctionFor(&rows[i], items, revision); ok {
				writes = append(writes, write)
			}
		}
	}
	return writes, nil
}

// correctPage writes one page. A page that fails to apply is logged and left unstamped for the next
// refresh, so one bad bucket does not stop the other pages.
func (c *Corrector) correctPage(ctx context.Context, page []entities.UsageEvent, items []coworkerupstream.EffectiveItem, revision string) error {
	writes := make([]repository.CoworkerCostCorrection, 0, len(page))
	byID := make(map[int64]int, len(page))
	bases := make(map[int64]string, len(page))
	for i := range page {
		write, price, ok := correctionFor(&page[i], items, revision)
		if !ok {
			if price.ruleLost {
				c.walk.lost++
				c.logLost(requestedName(&page[i]))
			} else {
				c.walk.unanswered++
			}
			continue
		}
		byID[write.EventID] = len(writes)
		bases[write.EventID] = price.basis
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
		c.walk.failed += int64(len(writes))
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
			if c.pass.byBasis == nil {
				c.pass.byBasis = map[string]int64{}
			}
			c.pass.byBasis[bases[id]]++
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

func (c *Corrector) logLost(name string) {
	if c.loggedLost[name] {
		return
	}
	if c.loggedLost == nil {
		c.loggedLost = map[string]bool{}
	}
	c.loggedLost[name] = true
	logrus.WithField("model", name).Warn("coworker cost correction keeps stored costs: the old price rule of this name was lost; create it again in credit-manager")
}

// correctionFor decides what one stored row becomes. ok is false when the row must stay as it is:
// the snapshot does not answer for it yet, or its old rule is lost.
func correctionFor(row *entities.UsageEvent, items []coworkerupstream.EffectiveItem, revision string) (repository.CoworkerCostCorrection, eventPrice, bool) {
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
	var price eventPrice
	name := requestedName(row)
	if strings.TrimSpace(name) != "" {
		if price = priceEvent(row, items); !price.found {
			return write, price, false
		}
	}
	stamp := billedRevision(revision)
	if price.usable {
		cost := price.cost
		write.CostMicroUSD, write.CostUSD, write.CostAvailable, write.CostStatus = &cost, float64(cost)/1_000_000, true, CostStatusFinal
		write.PricingRevision = &stamp
		return write, price, true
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
	return write, price, true
}

func (c *Corrector) finishPass() {
	if c.pass.started {
		logrus.WithFields(logrus.Fields{
			"corrected": c.pass.corrected, "kept": c.pass.kept, "moved_to_zero": c.pass.zeroed, "moved_to_zero_usd": c.pass.zeroedUSD,
			"excluded": c.pass.excluded, "failed": c.pass.failed, "usd_before": c.pass.beforeUSD, "usd_after": c.pass.afterUSD,
			"by_basis": c.pass.byBasis, "rule_lost": c.walk.lost,
		}).Info("coworker cost correction summary")
	}
	c.pass = correctionPass{}
}
