package coworkersync

import (
	"context"
	"database/sql"
	"fmt"
	"maps"
	"sort"
	"time"

	"cpa-usage-keeper/internal/timeutil"
	"gorm.io/gorm"
)

// quotaHotRetentionDays matches the retention window inside which quota cycles
// are recalculated from local events. Cycles that started earlier keep the
// counts copied from main, with cost reported as unavailable.
const quotaHotRetentionDays = 90

// quotaCycleHeaderColumns lists the observation columns copied for each cycle;
// the id leads the list and is the row key.
var quotaCycleHeaderColumns = []string{
	"id", "provider", "auth_index", "quota_key", "window_seconds", "reset_at_source",
	"window_started_at", "reset_at", "first_observed_at", "last_observed_at",
	"subscription_plan", "subscription_plan_override", "subscription_plan_mixed", "boundary_version",
}

// quotaCycleBoundaryColumns decide whether a cycle's window changed. A change
// there, or in any of its segments, makes the cycle dirty for recalculation.
var quotaCycleBoundaryColumns = []string{
	"provider", "auth_index", "quota_key", "window_seconds", "reset_at_source",
	"window_started_at", "reset_at", "boundary_version",
}

// quotaCycleCounterColumns are main's cached totals. Copied only for cycles
// that are already past the hot window; hot cycles are recalculated locally.
var quotaCycleCounterColumns = []string{
	"requests", "successful_requests", "failed_requests", "input_tokens", "output_tokens",
	"reasoning_tokens", "cache_read_tokens", "cache_creation_tokens", "total_tokens",
	"unavailable_cost_count",
}

var quotaCycleColumns = joinColumns(quotaCycleHeaderColumns,
	quotaCycleCounterColumns, []string{"cost_usd", "usage_ready", "created_at", "updated_at"})

// quotaCycleCopiedColumns decide whether a cycle changed on main. updated_at is
// included because main bumps it when it corrects a segment in place, and that
// correction must reach the copied segments.
var quotaCycleCopiedColumns = joinColumns(quotaCycleHeaderColumns[1:], []string{"updated_at"})

var quotaSegmentObservationColumns = []string{
	"remaining_percent", "first_observed_at", "last_observed_at", "observation_count",
}

var quotaSegmentHeaderColumns = joinColumns([]string{"id", "cycle_id"}, quotaSegmentObservationColumns)

var quotaSegmentTransitionCounters = []string{
	"transition_requests", "transition_successful_requests", "transition_failed_requests",
	"transition_input_tokens", "transition_output_tokens", "transition_reasoning_tokens",
	"transition_cache_read_tokens", "transition_cache_creation_tokens", "transition_total_tokens",
}

var quotaSegmentColumns = joinColumns([]string{"id", "cycle_id"}, quotaSegmentObservationColumns,
	[]string{"created_at", "updated_at"}, quotaSegmentTransitionCounters,
	[]string{"transition_cost_usd", "transition_unavailable_cost_count", "transition_usage_ready"})

var quotaCyclesTable = mirrorTable{
	name:    "quota_cycles",
	columns: quotaCycleColumns,
	compare: quotaCycleCopiedColumns,
	update:  quotaCycleCopiedColumns,
	unique:  []string{"provider", "auth_index", "quota_key", "window_seconds", "reset_at"},
}

// quotaSegmentCopiedColumns are the segment columns main owns: which cycle a
// segment belongs to, and its observation. A segment whose cycle changes on main
// must be rewritten, so cycle_id is compared and updated with the observation.
var quotaSegmentCopiedColumns = joinColumns([]string{"cycle_id"}, quotaSegmentObservationColumns)

var quotaSegmentsTable = mirrorTable{
	name:    "quota_percent_segments",
	columns: quotaSegmentColumns,
	compare: quotaSegmentCopiedColumns,
	update:  quotaSegmentCopiedColumns,
	unique:  []string{"cycle_id", "remaining_percent"},
}

// quotaSource is the main side of the quota lane for one round. scope lists the
// cycles whose segments are reconciled: new or changed cycles, or every cycle
// on the first pass of a process.
type quotaSource struct {
	cycles     []mirrorRow
	segments   []mirrorRow
	scope      []int64
	oldCycles  map[int64]bool
	cutoffText string
}

type quotaHistoryNotifier interface {
	NotifyQuotaHistoryChanged()
}

func joinColumns(parts ...[]string) []string {
	var out []string
	for _, part := range parts {
		out = append(out, part...)
	}
	return out
}

// quotaHotCutoff mirrors the aggregator's hot-window rule: local midnight
// minus the retention days.
func quotaHotCutoff(now time.Time) time.Time {
	local := now.In(time.Local)
	dayStart := time.Date(local.Year(), local.Month(), local.Day(), 0, 0, 0, 0, time.Local)
	return dayStart.AddDate(0, 0, -quotaHotRetentionDays)
}

func (s *Scheduler) readQuotaSource(ctx context.Context, tx *sql.Tx, fullScan bool, now time.Time) (quotaSource, error) {
	cutoffText := timeutil.FormatSortableStorageTime(quotaHotCutoff(now))
	cycles, err := s.readMirrorTable(ctx, tx, quotaCyclesTable)
	if err != nil {
		return quotaSource{}, err
	}
	local, err := selectRows(s.db.WithContext(ctx), quotaCyclesTable.name, quotaCyclesTable.columns, "", nil)
	if err != nil {
		return quotaSource{}, err
	}
	localByID := make(map[int64]mirrorRow, len(local))
	for _, row := range local {
		localByID[rowID(row)] = row
	}

	source := quotaSource{cycles: cycles, cutoffText: cutoffText, oldCycles: make(map[int64]bool)}
	for _, row := range cycles {
		id := rowID(row)
		if mirrorText(row, "window_started_at") < cutoffText {
			source.oldCycles[id] = true
		}
		existing, ok := localByID[id]
		if fullScan || !ok || !sameValues(existing, row, quotaCyclesTable.compare) {
			source.scope = append(source.scope, id)
		}
	}
	source.segments, err = s.readQuotaSegments(ctx, tx, source.scope, fullScan)
	if err != nil {
		return quotaSource{}, err
	}
	return source, nil
}

func (s *Scheduler) readQuotaSegments(ctx context.Context, tx *sql.Tx, scope []int64, fullScan bool) ([]mirrorRow, error) {
	extra, err := requireMirrorColumns(ctx, tx, quotaSegmentsTable.name, quotaSegmentsTable.columns)
	if err != nil {
		return nil, err
	}
	s.logUnmirroredColumnsOnce(quotaSegmentsTable.name, extra)
	if fullScan {
		return queryMirrorRows(ctx, tx, mirrorSelectSQL(quotaSegmentsTable.name, quotaSegmentsTable.columns, ""), nil, quotaSegmentsTable.columns)
	}
	var out []mirrorRow
	err = forEachIDChunk(sortedCopy(scope), func(chunk []int64) error {
		rows, err := queryMirrorRows(ctx, tx,
			mirrorSelectSQL(quotaSegmentsTable.name, quotaSegmentsTable.columns, "cycle_id IN ("+placeholders(len(chunk))+")"),
			idArgs(chunk), quotaSegmentsTable.columns)
		if err != nil {
			return err
		}
		out = append(out, rows...)
		return nil
	})
	return out, err
}

// mirrorQuota writes the cycle headers and segments of one round in one
// transaction, then marks changed hot cycles dirty for the aggregator. When replace
// is set, the inherited local history is discarded in that same transaction, so the
// first copy inserts every row from main and a failed copy keeps the old rows.
func (s *Scheduler) mirrorQuota(ctx context.Context, source quotaSource, readErr error, replace bool, now time.Time) (int64, error) {
	if readErr != nil {
		return 0, readErr
	}
	var rows int64
	err := s.db.WithContext(ctx).Transaction(func(tx *gorm.DB) error {
		if replace {
			if err := clearQuotaTx(tx); err != nil {
				return err
			}
		}
		localCycles, err := selectRows(tx, quotaCyclesTable.name, quotaCyclesTable.columns, "", nil)
		if err != nil {
			return err
		}
		cycleDiff, err := reconcileKeyed(tx, quotaCyclesTable, source.cycles, localCycles,
			func(row mirrorRow) mirrorRow { return quotaCycleInsertValues(row, source.cutoffText) },
			func(ids []int64) error { return deleteSegmentsOfCycles(tx, ids) })
		if err != nil {
			return err
		}
		localSegments, err := loadLocalSegments(tx, source.scope, mirrorRowIDs(source.segments))
		if err != nil {
			return err
		}
		segmentDiff, err := reconcileKeyed(tx, quotaSegmentsTable, source.segments, localSegments,
			func(row mirrorRow) mirrorRow { return quotaSegmentInsertValues(row, source.oldCycles) }, nil)
		if err != nil {
			return err
		}
		if err := markCyclesDirtyTx(tx, dirtyCycleIDs(cycleDiff, segmentDiff), source.cutoffText); err != nil {
			return err
		}
		rows = cycleDiff.writes() + segmentDiff.writes()
		if replace {
			if err := markCopyReplacedTx(ctx, tx, settingQuotaCopyReplaced); err != nil {
				return err
			}
		}
		return markLaneSyncedTx(tx, laneQuotaCycles, 0, now)
	})
	if err != nil {
		return 0, err
	}
	if rows > 0 {
		s.notifyQuotaHistoryChanged()
	}
	return rows, nil
}

// quotaCycleInsertValues copies main's counters for a cycle past the hot window
// with cost unavailable (never zero, which would read as free). A hot cycle
// starts with zero totals and dirty, so the aggregator computes it from local
// events priced by Credit Manager.
func quotaCycleInsertValues(row mirrorRow, cutoffText string) mirrorRow {
	values := maps.Clone(row)
	if mirrorText(row, "window_started_at") < cutoffText {
		values["cost_usd"] = float64(0)
		values["unavailable_cost_count"] = mirrorInt(row, "requests")
		return values
	}
	for _, column := range quotaCycleCounterColumns {
		values[column] = int64(0)
	}
	values["cost_usd"] = float64(0)
	values["usage_ready"] = false
	values["dirty"] = true
	values["dirty_version"] = int64(1)
	return values
}

func quotaSegmentInsertValues(row mirrorRow, oldCycles map[int64]bool) mirrorRow {
	values := maps.Clone(row)
	if oldCycles[mirrorInt(row, "cycle_id")] {
		values["transition_cost_usd"] = float64(0)
		values["transition_unavailable_cost_count"] = mirrorInt(row, "transition_requests")
		return values
	}
	for _, column := range quotaSegmentTransitionCounters {
		values[column] = int64(0)
	}
	values["transition_cost_usd"] = float64(0)
	values["transition_unavailable_cost_count"] = int64(0)
	values["transition_usage_ready"] = false
	return values
}

func dirtyCycleIDs(cycleDiff, segmentDiff keyedDiff) []int64 {
	ids := make(map[int64]bool)
	for _, change := range cycleDiff.changes {
		if change.before != nil && !sameValues(change.before, change.after, quotaCycleBoundaryColumns) {
			ids[rowID(change.after)] = true
		}
	}
	for _, change := range segmentDiff.changes {
		ids[mirrorInt(change.after, "cycle_id")] = true
		if change.before != nil {
			ids[mirrorInt(change.before, "cycle_id")] = true
		}
	}
	for _, row := range segmentDiff.deleted {
		ids[mirrorInt(row, "cycle_id")] = true
	}
	out := make([]int64, 0, len(ids))
	for id := range ids {
		out = append(out, id)
	}
	sort.Slice(out, func(i, j int) bool { return out[i] < out[j] })
	return out
}

// markCyclesDirtyTx flags cycles inside the hot window. Cycles past it are never
// recalculated, so flagging them would only cost a pass that changes nothing.
func markCyclesDirtyTx(tx *gorm.DB, ids []int64, cutoffText string) error {
	return forEachIDChunk(ids, func(chunk []int64) error {
		args := append([]any{true}, idArgs(chunk)...)
		args = append(args, cutoffText)
		query := "UPDATE quota_cycles SET dirty = ?, dirty_version = dirty_version + 1 WHERE id IN (" +
			placeholders(len(chunk)) + ") AND window_started_at >= ?"
		return tx.Exec(query, args...).Error
	})
}

// clearQuotaTx discards the local quota history. Segments go first because they
// reference their cycles.
func clearQuotaTx(tx *gorm.DB) error {
	if err := tx.Exec(`DELETE FROM quota_percent_segments`).Error; err != nil {
		return fmt.Errorf("clear inherited quota segments: %w", err)
	}
	if err := tx.Exec(`DELETE FROM quota_cycles`).Error; err != nil {
		return fmt.Errorf("clear inherited quota cycles: %w", err)
	}
	return nil
}

func deleteSegmentsOfCycles(tx *gorm.DB, cycleIDs []int64) error {
	return forEachIDChunk(cycleIDs, func(chunk []int64) error {
		return tx.Exec("DELETE FROM quota_percent_segments WHERE cycle_id IN ("+placeholders(len(chunk))+")", idArgs(chunk)...).Error
	})
}

// loadLocalSegments reads the local segments of the cycles in scope, plus every
// local segment whose id main sends. A moved segment can still sit under a cycle
// outside scope; without its row the insert would collide on the segment id.
func loadLocalSegments(tx *gorm.DB, scope []int64, sourceIDs []int64) ([]mirrorRow, error) {
	byID := make(map[int64]mirrorRow)
	load := func(ids []int64, where string) error {
		return forEachIDChunk(sortedCopy(ids), func(chunk []int64) error {
			rows, err := selectRows(tx, quotaSegmentsTable.name, quotaSegmentsTable.columns,
				where+" IN ("+placeholders(len(chunk))+")", idArgs(chunk))
			if err != nil {
				return err
			}
			for _, row := range rows {
				byID[rowID(row)] = row
			}
			return nil
		})
	}
	if err := load(scope, "cycle_id"); err != nil {
		return nil, err
	}
	if err := load(sourceIDs, "id"); err != nil {
		return nil, err
	}
	out := make([]mirrorRow, 0, len(byID))
	for _, row := range byID {
		out = append(out, row)
	}
	return out, nil
}

func mirrorRowIDs(rows []mirrorRow) []int64 {
	ids := make([]int64, 0, len(rows))
	for _, row := range rows {
		ids = append(ids, rowID(row))
	}
	return ids
}

func (s *Scheduler) notifyQuotaHistoryChanged() {
	if notifier, ok := s.committer.(quotaHistoryNotifier); ok {
		notifier.NotifyQuotaHistoryChanged()
	}
}

func idArgs(ids []int64) []any {
	args := make([]any, len(ids))
	for i, id := range ids {
		args[i] = id
	}
	return args
}

func sortedCopy(ids []int64) []int64 {
	out := append([]int64(nil), ids...)
	sort.Slice(out, func(i, j int) bool { return out[i] < out[j] })
	return out
}
