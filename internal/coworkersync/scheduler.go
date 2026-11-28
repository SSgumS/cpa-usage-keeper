package coworkersync

import (
	"context"
	"errors"
	"fmt"
	"math"
	"strings"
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
	warmupPricing  func(ctx context.Context) error

	lastError string
}

type SchedulerOptions struct {
	Interval       time.Duration
	ReadOverlap    time.Duration
	StaleAfter     time.Duration
	RepairLookback time.Duration // zero keeps repair off; any positive window is legal
	PageSize       int
	// WarmupPricing runs once before the first backfill so freshly inserted
	// events are priced from a real snapshot. Insertion-time cost is immutable,
	// so backfill that ran without a snapshot would stay unpriced forever.
	WarmupPricing func(ctx context.Context) error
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
		pageSize: options.PageSize, warmupPricing: options.WarmupPricing,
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

	needsReconcile, err := s.state.NeedsReconcile()
	if err != nil {
		return fmt.Errorf("check reconcile state: %w", err)
	}
	needsBackfill, err := s.isInitialBackfillNeeded()
	if err != nil {
		return err
	}
	// 任何会插入新行的启动路径（reconcile 与首次回填）都必须先有完整计价快照：
	// 插入时计价不可变，无快照插入会把行永久标成 cost_available=false。
	// steady-state 轮次不受此门禁限制——运行期快照过期由 cost engine 诚实降级。
	if (needsReconcile || needsBackfill) && s.warmupPricing != nil {
		if err := s.warmupPricing(ctx); err != nil {
			return fmt.Errorf("warm up pricing before startup data transfer: %w", err)
		}
	}

	// Schema or adapter drift forces reconcile first: incremental cursors are
	// meaningless across a schema generation boundary.
	if needsReconcile {
		if err := s.reconcileAffectedTables(ctx); err != nil {
			return fmt.Errorf("startup reconcile: %w", err)
		}
	}

	if needsBackfill {
		if err := s.initialBackfill(ctx); err != nil {
			return fmt.Errorf("initial backfill: %w", err)
		}
	}

	// Repair is a one-shot interval refresh: paged upsert of exactly that
	// window — never a full wipe, never repricing history.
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
	// 本轮 id 下界在读取前冻结：时间戳与插入序存在倒置（快照证明最多 10m56s），
	// 若按下页推进下界，时间戳更靠后但 id 更小的行会在 id 与重放窗口两个谓词上
	// 同时出局，而该轮游标已越过它——永久性跳过。逐页推进游标同样禁止：
	// 崩溃只留半轮却已推进的游标会让重叠窗口外的未读行永远无法重放。
	var roundFloor int64
	if found {
		roundFloor = cursor.LastProcessedID
	}
	overlapSince := time.Now().Add(-s.readOverlap)
	// Keyset 游标保证循环终止：重放窗口里已处理的行不会反复占满首页，
	// 每一页都严格推进 (timestamp,id)，行集有限所以循环必然结束。
	var keysetTimestamp string
	var keysetID int64
	maxSeenID := roundFloor
	for {
		batch, err := s.source.ReadEventsAfter(ctx, table, roundFloor, overlapSince, keysetTimestamp, keysetID, s.pageSize)
		if err != nil {
			return err
		}
		if len(batch) == 0 {
			break
		}
		var committed []entities.UsageEvent
		err = s.db.WithContext(ctx).Transaction(func(tx *gorm.DB) error {
			// 游标绝不随页推进：整轮只有全部页面成功后的一次检查点写入。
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
			if event.ID > maxSeenID {
				maxSeenID = event.ID
			}
		}
		if len(batch) < s.pageSize {
			break
		}
	}
	// 整轮验证完成才发布检查点：崩溃则下轮从冻结下界完整重放，upsert 幂等
	// 保证重放收敛。零行有效轮次同样写入——last_success_at 是新鲜度读模型，
	// 空转也得刷新，否则空闲 lane 会被误报过期。
	return s.db.WithContext(ctx).Transaction(func(tx *gorm.DB) error {
		return advanceCursorTx(tx, table, maxSeenID, time.Now())
	})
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
	// 幻影判定必须以两条 lane 的并集为准：source_event_id 身份跨 lane 全局唯一，
	// 行在源里从 hot 移到 archive 是常态生命周期。若按 lane 各自删除，被移行的
	// 事件会在 hot lane 被当成幻影删除、再由 archive lane 按当前快照重新插入——
	// 插入时费用历史被重写，行 id 变更新增水位之上还会被聚合器重复计数。因此
	// 两条 lane 的 upsert 与并集幻影删除必须在同一个事务里完成。
	if err := s.replaceTablesFromStaged(ctx, staged, tables); err != nil {
		return err
	}
	for _, table := range tables {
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

// repairLookbackInterval re-reads exactly the configured window and upserts it
// in paged transactions; insertion-time cost history survives by canonical id.
func (s *Scheduler) repairLookbackInterval(ctx context.Context, lookback time.Duration) error {
	return s.repairInterval(ctx, lookback)
}

// replaceTablesFromStaged rebuilds every affected lane in ONE transaction.
// There is deliberately no delete-all: wiping lanes first would reprice every
// historical row with the current snapshot, violating insertion-time cost
// immutability. Rows upsert in place — conflicts preserve immutable pricing —
// and only phantoms absent from the UNION of all source lanes are removed,
// because lane moves (hot ↔ archive) are the source's routine lifecycle and
// must never cost a row its identity, cost history, or row id.
func (s *Scheduler) replaceTablesFromStaged(ctx context.Context, staged *SourceReader, tables []string) error {
	counts := make(map[string]int64, len(tables))
	for _, table := range tables {
		count, err := staged.countRows(ctx, table)
		if err != nil {
			return err
		}
		counts[table] = count
	}
	err := s.db.WithContext(ctx).Transaction(func(tx *gorm.DB) error {
		// 暂存 id 并集进连接级临时表：幻影删除必须精确命中“源已不存在”的行，
		// 用 Go 内存承载百万级 id 会破坏事务边界与内存约束。
		if err := tx.Exec(`CREATE TEMP TABLE reconcile_staged_ids (id INTEGER PRIMARY KEY)`).Error; err != nil {
			return fmt.Errorf("create reconcile id staging: %w", err)
		}
		for _, table := range tables {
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
				ids := make([]int64, 0, len(batch))
				for _, source := range batch {
					ids = append(ids, source.ID)
				}
				for start := 0; start < len(ids); start += 500 {
					end := start + 500
					if end > len(ids) {
						end = len(ids)
					}
					chunk := ids[start:end]
					placeholders := strings.TrimSuffix(strings.Repeat("(?),", len(chunk)), ",")
					args := make([]any, 0, len(chunk))
					for _, id := range chunk {
						args = append(args, id)
					}
					if err := tx.Exec(`INSERT OR IGNORE INTO reconcile_staged_ids (id) VALUES `+placeholders, args...).Error; err != nil {
						return fmt.Errorf("stage reconcile ids: %w", err)
					}
				}
				// 全量替换复用同一个事务内 upsert：计费快照、字段映射与冲突语义
				// 只有一份实现，reconcile 不分叉出第二份计价逻辑。
				if _, err := UpsertEventsTx(tx, s.cost, table, batch); err != nil {
					return err
				}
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
			if copied != counts[table] {
				return fmt.Errorf("staged copy count mismatch for %s: copied %d of %d", table, copied, counts[table])
			}
		}
		// 幻影删除按 lane 各自执行，但判定集是全部 lane 的并集：跨 lane 移动
		// 的行身份仍然命中并集，永不误删；upsert 已把 source_table 列收敛到
		// 当前 lane，幻影只剩真正从源消失的行。
		for _, table := range tables {
			if err := tx.Exec(`DELETE FROM usage_events WHERE source_table = ? AND source_event_id NOT IN (SELECT id FROM reconcile_staged_ids)`, table).Error; err != nil {
				return fmt.Errorf("delete phantom rows in %s: %w", table, err)
			}
		}
		if err := tx.Exec(`DROP TABLE reconcile_staged_ids`).Error; err != nil {
			return fmt.Errorf("drop reconcile id staging: %w", err)
		}
		return nil
	})
	if err != nil {
		return err
	}
	// 通知必须分页进行：百万级 lane 一次性装进内存再单脉冲通知会破坏
	// backfill 既有的有界批量节奏。提交后按行 id 分页重读再逐页唤醒，
	// 水位语义与 backfill 完全一致。
	return s.notifyReplacedTables(ctx, tables)
}

// notifyReplacedTables pages committed rows per lane in bounded batches and
// wakes the aggregation runner after each page. It runs after commit only —
// the transaction boundary itself never depends on notification.
func (s *Scheduler) notifyReplacedTables(ctx context.Context, tables []string) error {
	if s.committer == nil {
		return nil
	}
	for _, table := range tables {
		var lastID int64
		for {
			var page []entities.UsageEvent
			if err := s.db.WithContext(ctx).
				Where("source_table = ? AND id > ?", table, lastID).
				Order("id ASC").Limit(s.pageSize).Find(&page).Error; err != nil {
				return fmt.Errorf("read committed %s rows for notification: %w", table, err)
			}
			if len(page) == 0 {
				break
			}
			s.committer.NotifyUsageEventsCommitted(page)
			lastID = page[len(page)-1].ID
			if len(page) < s.pageSize {
				break
			}
		}
	}
	return nil
}

// repairInterval performs the one-shot SYNC_REPAIR_LOOKBACK flow: page the
// window, upsert rows so insertion-time cost history stays immutable by
// canonical id, then let incremental sync continue.
// The window is unbounded by design, so reads page with the same keyset
// contract as incremental sync instead of one capped query.
func (s *Scheduler) repairInterval(ctx context.Context, lookback time.Duration) error {
	if completed, err := s.repairCompleted(lookback); err != nil {
		return fmt.Errorf("check repair marker: %w", err)
	} else if completed {
		return nil
	}
	since := time.Now().Add(-lookback)
	for _, table := range []string{"usage_events", "usage_events_archive"} {
		if table == "usage_events_archive" && !s.source.HasArchive(ctx) {
			continue
		}
		if err := s.repairTable(ctx, table, since); err != nil {
			return fmt.Errorf("repair %s interval: %w", table, err)
		}
	}
	return s.markRepairCompleted(lookback)
}

// repairTable streams one lane's window in paged upsert transactions. There is
// deliberately no delete+reinsert: deletion adds nothing over upsert for rows
// present in the source (upsert already rewrites every source-mutable column),
// while reinsertion would rewrite immutable insertion-time pricing. Rows the
// source no longer holds are phantoms only a full reconcile may remove.
func (s *Scheduler) repairTable(ctx context.Context, table string, since time.Time) error {
	// afterID 固定为 MaxInt64，让 id 子句永不命中：修复窗口只按时间戳重读
	// 选定区间。用 0 会让 id > 0 吸进整张表，区间替换就退化成全表重写。
	var keysetTimestamp string
	var keysetID int64
	total := 0
	for {
		batch, err := s.source.ReadEventsAfter(ctx, table, math.MaxInt64, since, keysetTimestamp, keysetID, s.pageSize)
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
		// Committed replacement rows still need aggregation wakeup; repair is
		// no exception to the post-commit notification rule.
		if s.committer != nil && len(committed) > 0 {
			s.committer.NotifyUsageEventsCommitted(committed)
		}
		total += len(batch)
		last := batch[len(batch)-1]
		keysetTimestamp, keysetID = last.timestampRaw, last.ID
		if len(batch) < s.pageSize {
			break
		}
	}
	logrus.WithField("rows", total).WithField("table", table).Info("coworker repair window upserted")
	return nil
}

// repairStateTable is the synthetic lane key recording one-shot repair
// completion inside coworker_sync_state; it never collides with a real lane.
const repairStateTable = "__repair__"

// repairCompleted reports whether this exact lookback window already ran to
// completion on this database. Changing the configured window is the explicit
// operator signal that authorizes a new one-shot run.
func (s *Scheduler) repairCompleted(lookback time.Duration) (bool, error) {
	var row CoworkerSyncState
	err := s.db.Where("source_table = ?", repairStateTable).First(&row).Error
	if err != nil {
		if errors.Is(err, gorm.ErrRecordNotFound) {
			return false, nil
		}
		return false, err
	}
	return row.RepairUntilID == int64(lookback), nil
}

func (s *Scheduler) markRepairCompleted(lookback time.Duration) error {
	now := time.Now()
	return s.db.Exec(`INSERT INTO coworker_sync_state (source_table, last_processed_id, last_success_at, adapter_version, repair_until_id, updated_at)
		VALUES (?, 0, ?, ?, ?, ?)
		ON CONFLICT(source_table) DO UPDATE SET
			last_success_at = excluded.last_success_at,
			repair_until_id = excluded.repair_until_id,
			updated_at = excluded.updated_at`,
		repairStateTable, now, AdapterVersion, int64(lookback), now).Error
}

// LastError surfaces the most recent sync failure for status APIs.
func (s *Scheduler) LastError() string {
	return s.lastError
}
