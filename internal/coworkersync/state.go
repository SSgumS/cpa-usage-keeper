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
