package coworkersync

import (
	"context"
	"errors"
	"fmt"
	"math"
	"time"

	"cpa-usage-keeper/internal/entities"
	"github.com/sirupsen/logrus"
	"gorm.io/gorm"
)

// Scheduler is the only component connected to Main SQLite. The 60 second
// loop reads id-backstop plus overlap replay per table; web requests never
// touch this path.
// (ref: DL-002, DL-003)
type Scheduler struct {
	source    *SourceReader
	db        *gorm.DB
	state     *SyncStateStore
	cost      CostCalculator
	committer UsageEventsCommitter

	interval       time.Duration
	readOverlap    time.Duration
	staleAfter     time.Duration
	repairLookback time.Duration
	pageSize       int

	lastError string
}

type SchedulerOptions struct {
	Interval       time.Duration
	ReadOverlap    time.Duration
	StaleAfter     time.Duration
	RepairLookback time.Duration // zero keeps repair off; any positive window is legal
	PageSize       int
}

func NewScheduler(source *SourceReader, db *gorm.DB, cost CostCalculator, committer UsageEventsCommitter, options SchedulerOptions) *Scheduler {
	if options.PageSize <= 0 {
		options.PageSize = 500
	}
	return &Scheduler{
		source: source, db: db, state: NewSyncStateStore(db),
		cost: cost, committer: committer,
		interval: options.Interval, readOverlap: options.ReadOverlap,
		staleAfter: options.StaleAfter, repairLookback: options.RepairLookback,
		pageSize: options.PageSize,
	}
}

func (s *Scheduler) Close() error {
	if s == nil || s.source == nil {
		return nil
	}
	source := s.source
	s.source = nil
	return source.Close()
}

// Run executes startup reconcile, optional one-shot repair, then the steady
// incremental loop until ctx cancellation.
func (s *Scheduler) Run(ctx context.Context) error {
	if s.source == nil || s.db == nil {
		return fmt.Errorf("coworker sync scheduler is not configured")
	}

	// Schema or adapter drift forces reconcile first: incremental cursors are
	// meaningless across a schema generation boundary.
	if needs, err := s.state.NeedsReconcile(); err != nil {
		return fmt.Errorf("check reconcile state: %w", err)
	} else if needs {
		if err := s.reconcileAffectedTables(ctx); err != nil {
			return fmt.Errorf("startup reconcile: %w", err)
		}
	}

	if empty, err := s.isInitialBackfillNeeded(); err != nil {
		return err
	} else if empty {
		if err := s.initialBackfill(ctx); err != nil {
			return fmt.Errorf("initial backfill: %w", err)
		}
	}

	// Repair is a one-shot interval replacement: staging, validation, then
	// transactional replacement of exactly that interval — never a full wipe.
	if s.repairLookback > 0 {
		if err := s.repairLookbackInterval(ctx, s.repairLookback); err != nil {
			logrus.WithError(err).Error("coworker sync repair window failed; continuing incremental")
		}
	}

	ticker := time.NewTicker(s.interval)
	defer ticker.Stop()
	for {
		if err := s.syncOnce(ctx); err != nil {
			// Unknown schema fails closed: retain last complete data, surface
			// staleness through last_success_at, and keep retrying.
			s.lastError = err.Error()
			logrus.WithError(err).Warn("coworker sync iteration failed")
			if errors.Is(err, ErrUnknownSourceSchema) {
				select {
				case <-ctx.Done():
					return nil
				case <-time.After(s.interval):
					continue
				}
			}
		} else {
			s.lastError = ""
		}
		select {
		case <-ctx.Done():
			return nil
		case <-ticker.C:
		}
	}
}

// syncOnce performs one incremental round across both event tables plus the
// full small-table identity refresh.
func (s *Scheduler) syncOnce(ctx context.Context) error {
	if err := s.source.ValidateSourceSchema(ctx); err != nil {
		return err
	}
	tables := []string{"usage_events"}
	if s.source.HasArchive(ctx) {
		tables = append(tables, "usage_events_archive")
	}
	for _, table := range tables {
		if err := s.syncTable(ctx, table); err != nil {
			return err
		}
	}
	return s.refreshIdentities(ctx)
}

func (s *Scheduler) syncTable(ctx context.Context, table string) error {
	cursor, found, err := s.state.Cursor(table)
	if err != nil {
		return err
	}
	var afterID int64
	if found {
		afterID = cursor.LastProcessedID
	}
	overlapSince := time.Now().Add(-s.readOverlap)
	// Keyset 游标保证循环终止：重放窗口里已处理的行不会反复占满首页，
	// 每一页都严格推进 (timestamp,id)，行集有限所以循环必然结束。
	var keysetTimestamp string
	var keysetID int64
	for {
		batch, err := s.source.ReadEventsAfter(ctx, table, afterID, overlapSince, keysetTimestamp, keysetID, s.pageSize)
		if err != nil {
			return err
		}
		if len(batch) == 0 {
			return nil
		}
		if err := UpsertEvents(ctx, s.db, s.cost, s.committer, table, batch); err != nil {
			return err
		}
		last := batch[len(batch)-1]
		keysetTimestamp, keysetID = last.timestampRaw, last.ID
		for _, event := range batch {
			if event.ID > afterID {
				afterID = event.ID
			}
		}
		if len(batch) < s.pageSize {
			return nil
		}
	}
}

// refreshIdentities replaces the small identity mapping completely each run;
// incremental identity sync would let deletions and renames linger forever.
func (s *Scheduler) refreshIdentities(ctx context.Context) error {
	identities, err := s.source.ReadAllIdentities(ctx)
	if err != nil {
		return err
	}
	return s.db.WithContext(ctx).Transaction(func(tx *gorm.DB) error {
		if err := tx.Exec(`DELETE FROM coworker_usage_identities`).Error; err != nil {
			return fmt.Errorf("clear identity mapping: %w", err)
		}
		for _, identity := range identities {
			row := entities.CoworkerUsageIdentity{
				SourceIdentityID: identity.ID, Name: identity.Name, AuthType: identity.AuthType,
				Identity: identity.Identity, Type: identity.Type, Provider: identity.Provider, LookupKey: identity.LookupKey,
			}
			if err := tx.Create(&row).Error; err != nil {
				return fmt.Errorf("refresh identity %d: %w", identity.ID, err)
			}
		}
		return nil
	})
}

// isInitialBackfillNeeded keys on cursor absence rather than row count: the
// lane cursor is written only after a lane is copied completely, so a missing
// cursor always means backfill never finished — including after a crash that
// left committed rows behind. Re-running backfill is safe because upserts are
// idempotent and insertion-time pricing is immutable on conflicts.
func (s *Scheduler) isInitialBackfillNeeded() (bool, error) {
	_, foundActive, err := s.state.Cursor("usage_events")
	if err != nil {
		return false, err
	}
	return !foundActive, nil
}

// initialBackfill stages an online-backup copy and bulk-copies every row;
// this is the ONLY normal path besides reconcile that uses a snapshot.
// Commits are paced by the page size, so backfill reaches the aggregation
// runner in bounded batches instead of one burst.
func (s *Scheduler) initialBackfill(ctx context.Context) error {
	snapshot, err := NewBackupSnapshot(ctx, s.source)
	if err != nil {
		return err
	}
	defer snapshot.Close()
	staged, err := snapshot.OpenStagedCopy()
	if err != nil {
		return err
	}
	defer staged.Close()

	for _, table := range []string{"usage_events", "usage_events_archive"} {
		if table == "usage_events_archive" && !staged.HasArchive(ctx) {
			continue
		}
		if err := s.backfillTable(ctx, staged, table); err != nil {
			return err
		}
	}
	return nil
}

// backfillTable copies one lane in paced page transactions. Cursors must NOT
// advance per page: batches are timestamp-ordered, so a mid-backfill crash
// with a half-advanced cursor would strand unprocessed rows below it forever —
// outside the overlap window nothing would ever re-read them, violating the
// crash-must-replay invariant. The lane cursor is written exactly once after
// the final page, turning cursor presence into the backfill completion marker.
func (s *Scheduler) backfillTable(ctx context.Context, staged *SourceReader, table string) error {
	var afterID int64
	var keysetTimestamp string
	var keysetID int64
	for {
		batch, err := staged.ReadEventsAfter(ctx, table, afterID, time.Time{}, keysetTimestamp, keysetID, s.pageSize)
		if err != nil {
			return err
		}
		if len(batch) == 0 {
			break
		}
		var committed []entities.UsageEvent
		err = s.db.WithContext(ctx).Transaction(func(tx *gorm.DB) error {
			inserted, err := UpsertEventsTx(tx, s.cost, table, batch)
			if err != nil {
				return err
			}
			committed = inserted
			return nil
		})
		if err != nil {
			return err
		}
		if s.committer != nil && len(committed) > 0 {
			s.committer.NotifyUsageEventsCommitted(committed)
		}
		last := batch[len(batch)-1]
		keysetTimestamp, keysetID = last.timestampRaw, last.ID
		for _, event := range batch {
			if event.ID > afterID {
				afterID = event.ID
			}
		}
		if len(batch) < s.pageSize {
			break
		}
	}
	// 游标以暂存副本的最大 id 为界：快照可能落后于在线源，落后部分由
	// 增量同步的 id 兜底补齐，绝不能把没复制的行标记成已处理。
	maxID, err := staged.ReadMaxID(ctx, table)
	if err != nil {
		return err
	}
	return s.db.WithContext(ctx).Transaction(func(tx *gorm.DB) error {
		return advanceCursorTx(tx, table, maxID, time.Now())
	})
}

// reconcileAffectedTables replaces affected tables transactionally from a
// fresh snapshot, then incremental sync resumes from the cursor.
func (s *Scheduler) reconcileAffectedTables(ctx context.Context) error {
	snapshot, err := NewBackupSnapshot(ctx, s.source)
	if err != nil {
		return err
	}
	defer snapshot.Close()
	staged, err := snapshot.OpenStagedCopy()
	if err != nil {
		return err
	}
	defer staged.Close()
	tables := []string{"usage_events"}
	if staged.HasArchive(ctx) {
		tables = append(tables, "usage_events_archive")
	}
	for _, table := range tables {
		if err := s.replaceTableFromStaged(ctx, staged, table); err != nil {
			return err
		}
		// 游标以暂存副本的最大 id 为界：快照可能落后于在线源，落后部分由
		// 增量同步的 id 兜底补齐，绝不能把没复制的行标记成已处理。
		maxID, err := staged.ReadMaxID(ctx, table)
		if err != nil {
			return err
		}
		// 每条被替换的 lane 都必须写入本代 adapter 版本；漏掉 archive lane
		// 会让旧版本残留，NeedsReconcile 在每次启动时反复触发全量 reconcile。
		if err := s.state.MarkReconciled(table, maxID, time.Now()); err != nil {
			return err
		}
	}
	return nil
}

// repairLookbackInterval re-reads exactly the configured window into staging,
// validates row counts, then transactionally replaces only that interval.
func (s *Scheduler) repairLookbackInterval(ctx context.Context, lookback time.Duration) error {
	return s.repairInterval(ctx, lookback)
}

// replaceTableFromStaged validates the staged copy then swaps the affected
// table contents in one transaction. Deleting the whole database or writing
// to the source is forbidden; only the coworker table is rebuilt.
func (s *Scheduler) replaceTableFromStaged(ctx context.Context, staged *SourceReader, table string) error {
	stagedCount, err := staged.countRows(ctx, table)
	if err != nil {
		return err
	}
	var committed []entities.UsageEvent
	err = s.db.WithContext(ctx).Transaction(func(tx *gorm.DB) error {
		if err := tx.Exec(`DELETE FROM usage_events WHERE source_table = ?`, table).Error; err != nil {
			return fmt.Errorf("clear affected lane %s: %w", table, err)
		}
		var afterID int64
		var keysetTimestamp string
		var keysetID int64
		copied := int64(0)
		for {
			batch, err := staged.ReadEventsAfter(ctx, table, afterID, time.Time{}, keysetTimestamp, keysetID, s.pageSize)
			if err != nil {
				return err
			}
			if len(batch) == 0 {
				break
			}
			last := batch[len(batch)-1]
			keysetTimestamp, keysetID = last.timestampRaw, last.ID
			// 全量替换复用同一个事务内 upsert：计费快照、字段映射与冲突语义
			// 只有一份实现，reconcile 不分叉出第二份计价逻辑。
			inserted, err := UpsertEventsTx(tx, s.cost, table, batch)
			if err != nil {
				return err
			}
			committed = append(committed, inserted...)
			for _, source := range batch {
				copied++
				if source.ID > afterID {
					afterID = source.ID
				}
			}
			if len(batch) < s.pageSize {
				break
			}
		}
		// Validation gate: a short copy means the snapshot was torn; abort the
		// whole replacement and keep the previous complete data instead.
		if copied != stagedCount {
			return fmt.Errorf("staged copy count mismatch for %s: copied %d of %d", table, copied, stagedCount)
		}
		return nil
	})
	if err != nil {
		return err
	}
	// 全量替换同样是事件提交：提交后必须唤醒 rollup 与 quota 聚合，否则
	// reconcile 之后的历史行永远不进聚合。通知只能在提交之后发出。
	if s.committer != nil && len(committed) > 0 {
		s.committer.NotifyUsageEventsCommitted(committed)
	}
	return nil
}

// repairInterval performs the one-shot SYNC_REPAIR_LOOKBACK flow: read the
// window into staging, validate, transactionally replace only that interval,
// then let incremental sync continue. The window is unbounded by design.
func (s *Scheduler) repairInterval(ctx context.Context, lookback time.Duration) error {
	since := time.Now().Add(-lookback)
	for _, table := range []string{"usage_events", "usage_events_archive"} {
		if table == "usage_events_archive" && !s.source.HasArchive(ctx) {
			continue
		}
		// afterID 固定为 MaxInt64，让 id 子句永不命中：修复窗口只按时间戳重读
		// 选定区间。用 0 会让 id > 0 吸进整张表，区间替换就退化成全表重写，
		// 区间外事件的插入时费用也会被 delete+reinsert 一并改写。
		staged, err := s.source.ReadEventsAfter(ctx, table, math.MaxInt64, since, "", 0, 100000)
		if err != nil {
			return err
		}
		if len(staged) == 0 {
			continue
		}
		ids := make([]int64, 0, len(staged))
		for _, event := range staged {
			ids = append(ids, event.ID)
		}
		var inserted []entities.UsageEvent
		err = s.db.WithContext(ctx).Transaction(func(tx *gorm.DB) error {
			// Replace exactly the selected interval rows: delete by source id
			// set, reinsert from staging, atomically. Deletion is chunked under
			// the SQLite variable limit because the window size is unbounded.
			for start := 0; start < len(ids); start += 500 {
				end := start + 500
				if end > len(ids) {
					end = len(ids)
				}
				if err := tx.Exec(`DELETE FROM usage_events WHERE source_table = ? AND source_event_id IN (?)`, table, ids[start:end]).Error; err != nil {
					return fmt.Errorf("clear repair interval rows: %w", err)
				}
			}
			insertedRows, err := UpsertEventsTx(tx, s.cost, table, staged)
			if err != nil {
				return err
			}
			inserted = insertedRows
			return nil
		})
		if err != nil {
			return fmt.Errorf("repair %s interval: %w", table, err)
		}
		// Committed replacement rows still need aggregation wakeup; repair is
		// no exception to the post-commit notification rule.
		if s.committer != nil && len(inserted) > 0 {
			s.committer.NotifyUsageEventsCommitted(inserted)
		}
	}
	return nil
}

// LastError surfaces the most recent sync failure for status APIs.
func (s *Scheduler) LastError() string {
	return s.lastError
}
