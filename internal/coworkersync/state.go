package coworkersync

import (
	"errors"
	"fmt"
	"time"

	"cpa-usage-keeper/internal/entities"
	"gorm.io/gorm"
	"gorm.io/gorm/clause"
)

// CoworkerSyncState persists per-table cursors, adapter version, and success
// timestamps. Cursors advance atomically with event commits — never before —
// because a crash between commit and cursor write must replay, not skip.
// The concrete type lives in entities so fresh coworker databases receive the
// table through AutoMigrate alongside every other core table.
// (ref: DL-003)
type CoworkerSyncState = entities.CoworkerSyncState

type SyncStateStore struct {
	db *gorm.DB
}

func NewSyncStateStore(db *gorm.DB) *SyncStateStore {
	return &SyncStateStore{db: db}
}

// Cursor reads one table lane; a missing row means the lane never ran.
func (s *SyncStateStore) Cursor(table string) (CoworkerSyncState, bool, error) {
	var state CoworkerSyncState
	err := s.db.Where("source_table = ?", table).First(&state).Error
	if err != nil {
		if errors.Is(err, gorm.ErrRecordNotFound) {
			return CoworkerSyncState{}, false, nil
		}
		return CoworkerSyncState{}, false, fmt.Errorf("load sync cursor for %s: %w", table, err)
	}
	return state, true, nil
}

// advanceCursorTx runs inside the event commit transaction; this is the only
// path allowed to move a cursor forward. The id backstop is monotonic: batches
// are ordered by (timestamp,id), so a batch-local maximum can sit below the
// stored cursor when timestamps invert against insertion order — overwriting
// unconditionally would regress the backstop and re-read already-committed
// lanes forever. Success timestamps still refresh on every commit.
func advanceCursorTx(tx *gorm.DB, table string, lastProcessedID int64, now time.Time) error {
	return tx.Exec(`INSERT INTO coworker_sync_state (source_table, last_processed_id, last_success_at, adapter_version, repair_until_id, updated_at)
		VALUES (?, ?, ?, ?, 0, ?)
		ON CONFLICT(source_table) DO UPDATE SET
			last_processed_id = MAX(coworker_sync_state.last_processed_id, excluded.last_processed_id),
			last_success_at = excluded.last_success_at,
			adapter_version = excluded.adapter_version,
			updated_at = excluded.updated_at`,
		table, lastProcessedID, now, AdapterVersion, now).Error
}

// Freshness is the read model exposed to coworker APIs: real last_success_at
// always surfaces, even before the stale threshold.
type Freshness struct {
	SourceTable   string     `json:"source_table"`
	LastSuccessAt *time.Time `json:"last_success_at"`
	Stale         bool       `json:"stale"`
}

func (s *SyncStateStore) Freshness(staleAfter time.Duration, now time.Time) ([]Freshness, error) {
	var rows []CoworkerSyncState
	// 新鲜度读模型只覆盖真实事件 lane：__repair__ 一类的合成标记行时间戳
	// 从不随轮次刷新，混进来会让健康同步被永久误报过期。
	if err := s.db.Where("source_table IN ?", []string{"usage_events", "usage_events_archive"}).Find(&rows).Error; err != nil {
		return nil, fmt.Errorf("load sync freshness: %w", err)
	}
	out := make([]Freshness, 0, len(rows))
	for _, row := range rows {
		stale := row.LastSuccessAt == nil || now.Sub(*row.LastSuccessAt) > staleAfter
		out = append(out, Freshness{SourceTable: row.SourceTable, LastSuccessAt: row.LastSuccessAt, Stale: stale})
	}
	return out, nil
}

// Table states reported in TableFreshness.State.
const (
	TableStatePending = "pending"
	TableStateFresh   = "fresh"
	TableStateStale   = "stale"
	TableStateFailed  = "failed"
)

// TableFreshness is one copied table in the admin view.
type TableFreshness struct {
	Name          string     `json:"name"`
	LastSuccessAt *time.Time `json:"last_success_at"`
	State         string     `json:"state"`
	ErrorClass    string     `json:"error_class"`
}

// AdminFreshness lists every copied table for administrators. EventsSynced is
// false until an event table has been copied once.
type AdminFreshness struct {
	Tables       []TableFreshness
	Stale        bool
	EventsSynced bool
}

// AdminFreshness joins the stored success times with the scheduler's in-memory
// results, so times survive a restart. eventErrorClass applies to both event
// tables: they are copied in one pass that stops at the first error.
func (s *SyncStateStore) AdminFreshness(staleAfter time.Duration, now, startedAt time.Time, eventErrorClass string, lanes []LaneStatus) (AdminFreshness, error) {
	if s == nil || s.db == nil {
		return AdminFreshness{}, errors.New("sync state store is not configured")
	}
	var rows []CoworkerSyncState
	if err := s.db.Find(&rows).Error; err != nil {
		return AdminFreshness{}, fmt.Errorf("load admin sync freshness: %w", err)
	}
	stored := make(map[string]*time.Time, len(rows))
	for _, row := range rows {
		stored[row.SourceTable] = row.LastSuccessAt
	}

	tables := []TableFreshness{{Name: "usage_events", ErrorClass: eventErrorClass}}
	// Main may have no archive table; its row exists only after a copy.
	if _, copied := stored["usage_events_archive"]; copied {
		tables = append(tables, TableFreshness{Name: "usage_events_archive", ErrorClass: eventErrorClass})
	}
	errorClasses := make(map[string]string, len(lanes))
	for _, lane := range lanes {
		errorClasses[lane.Name] = lane.ErrorClass
	}
	for _, name := range mirrorLaneNames {
		tables = append(tables, TableFreshness{Name: name, ErrorClass: errorClasses[name]})
	}

	out := AdminFreshness{Tables: tables}
	waitedTooLong := !startedAt.IsZero() && now.Sub(startedAt) > staleAfter
	for i := range out.Tables {
		table := &out.Tables[i]
		table.LastSuccessAt = stored[table.Name]
		stale := waitedTooLong
		if table.LastSuccessAt != nil {
			stale = now.Sub(*table.LastSuccessAt) > staleAfter
		}
		switch {
		case table.ErrorClass != "":
			table.State = TableStateFailed
		case table.LastSuccessAt == nil:
			table.State = TableStatePending
		case stale:
			table.State = TableStateStale
		default:
			table.State = TableStateFresh
		}
		out.Stale = out.Stale || stale
	}
	for _, name := range []string{"usage_events", "usage_events_archive"} {
		out.EventsSynced = out.EventsSynced || stored[name] != nil
	}
	return out, nil
}

// NeedsReconcile reports whether the stored adapter version differs from the
// running build; startup reconcile of affected tables must complete before
// incremental synchronization resumes.
func (s *SyncStateStore) NeedsReconcile() (bool, error) {
	var count int64
	// 只有真实事件 lane 的 adapter 版本决定是否 reconcile：__repair__ 标记行
	// 的版本在写入后冻结，若参与判定会让每次版本升级后的每次重启都触发全量
	// reconcile。
	err := s.db.Model(&CoworkerSyncState{}).
		Where("source_table IN ?", []string{"usage_events", "usage_events_archive"}).
		Where("adapter_version != ? AND adapter_version != ''", AdapterVersion).
		Count(&count).Error
	return count > 0, err
}

// MarkReconciled resets a lane after transactional table replacement.
func (s *SyncStateStore) MarkReconciled(table string, lastProcessedID int64, now time.Time) error {
	row := CoworkerSyncState{
		SourceTable:     table,
		LastProcessedID: lastProcessedID,
		LastSuccessAt:   &now,
		AdapterVersion:  AdapterVersion,
		UpdatedAt:       now,
	}
	return s.db.Clauses(clause.OnConflict{
		Columns:   []clause.Column{{Name: "source_table"}},
		UpdateAll: true,
	}).Create(&row).Error
}

// advanceLaneCursorTx stores progress inside a multi-page pass without a success
// stamp. The admin status reads last_success_at from this row, so only the final
// page of a pass may call markLaneSyncedTx.
func advanceLaneCursorTx(tx *gorm.DB, lane string, cursor int64, now time.Time) error {
	return tx.Exec(`INSERT INTO coworker_sync_state (source_table, last_processed_id, last_success_at, adapter_version, repair_until_id, updated_at)
		VALUES (?, ?, NULL, ?, 0, ?)
		ON CONFLICT(source_table) DO UPDATE SET
			last_processed_id = excluded.last_processed_id,
			updated_at = excluded.updated_at`,
		lane, cursor, AdapterVersion, now).Error
}

// markLaneSyncedTx records one successful pass of a mirror lane. The cursor is
// replaced rather than maxed: the error events lane restarts from zero after
// main is reset.
func markLaneSyncedTx(tx *gorm.DB, lane string, cursor int64, now time.Time) error {
	return tx.Exec(`INSERT INTO coworker_sync_state (source_table, last_processed_id, last_success_at, adapter_version, repair_until_id, updated_at)
		VALUES (?, ?, ?, ?, 0, ?)
		ON CONFLICT(source_table) DO UPDATE SET
			last_processed_id = excluded.last_processed_id,
			last_success_at = excluded.last_success_at,
			adapter_version = excluded.adapter_version,
			updated_at = excluded.updated_at`,
		lane, cursor, now, AdapterVersion, now).Error
}
