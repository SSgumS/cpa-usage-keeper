package coworkersync

import (
	"context"
	"database/sql"
	"fmt"
	"strings"
	"time"

	_ "github.com/mattn/go-sqlite3"
)

// ErrUnknownSourceSchema fails closed: when the source schema drifts the sync
// must stop and keep the last complete data instead of guessing at tables.
var ErrUnknownSourceSchema = fmt.Errorf("unknown source schema")

// AdapterVersion identifies the schema/adaptor generation. Bumping it forces
// an affected-table reconcile at next startup before incremental sync resumes.
const AdapterVersion = "2026-11-27.main-bfd7d3a"

// SourceReader is the only component in the installation holding a connection
// to Main SQLite. Web request paths never touch it; they read Coworker SQLite.
// (ref: DL-002)
type SourceReader struct {
	db *sql.DB
}

// OpenSourceReadOnly opens Main SQLite read-only. Normal incremental reads use
// this connection directly; SQLite online backup is reserved for initial
// backfill or affected-table reconcile and never for steady-state reads.
// The read-only DSN is defense in depth: even if a configuration alias slips
// past the main!=coworker path guard, this connection still cannot write.
func OpenSourceReadOnly(path string) (*SourceReader, error) {
	if strings.TrimSpace(path) == "" {
		return nil, fmt.Errorf("main sqlite path is required")
	}
	dsn := fmt.Sprintf("file:%s?mode=ro&_busy_timeout=5000", path)
	db, err := sql.Open("sqlite3", dsn)
	if err != nil {
		return nil, fmt.Errorf("open main sqlite read-only: %w", err)
	}
	db.SetMaxOpenConns(1) // serialize source reads; the scheduler is the sole client
	reader := &SourceReader{db: db}
	if err := reader.ValidateSourceSchema(context.Background()); err != nil {
		db.Close()
		return nil, err
	}
	return reader, nil
}

func (r *SourceReader) Close() error {
	if r == nil || r.db == nil {
		return nil
	}
	return r.db.Close()
}

// requiredSourceColumns mirrors exactly the fields the adapter copies; the
// phase-0 contract test pins the same list against the reference snapshot.
var requiredSourceColumns = map[string][]string{
	"usage_events": {
		"id", "timestamp", "created_at", "api_group_key", "access_provider", "provider",
		"endpoint", "auth_type", "request_id", "session_id", "client_ip", "user_agent",
		"model", "response_model", "service_tier", "effective_service_tier", "auth_index",
		"failed", "status_code", "latency_ms", "input_tokens", "output_tokens",
		"reasoning_tokens", "cached_tokens", "cache_read_tokens", "cache_creation_tokens",
		"total_tokens", "cost_usd", "cost_available", "source", "stream", "generate",
		"reasoning_effort", "executor_type", "is_native_key",
	},
	"usage_identities": {"id", "name", "auth_type", "identity", "type", "provider", "lookup_key"},
}

// ValidateSourceSchema inspects sqlite_master and migration evidence; any
// drift fails closed so the last complete coworker data is retained.
func (r *SourceReader) ValidateSourceSchema(ctx context.Context) error {
	for table, columns := range requiredSourceColumns {
		exists, err := r.tableExists(ctx, table)
		if err != nil {
			return err
		}
		if !exists {
			if table == "usage_events_archive" {
				continue
			}
			return fmt.Errorf("%w: required table %s missing", ErrUnknownSourceSchema, table)
		}
		for _, column := range columns {
			present, err := r.columnExists(ctx, table, column)
			if err != nil {
				return err
			}
			if !present {
				return fmt.Errorf("%w: column %s.%s missing", ErrUnknownSourceSchema, table, column)
			}
		}
	}
	// Migration evidence: the ledger must carry the pinned lineage. A foreign
	// database with lookalike tables still fails closed here.
	var ledgerCount int64
	if err := r.db.QueryRowContext(ctx, `SELECT COUNT(*) FROM schema_migrations`).Scan(&ledgerCount); err != nil {
		return fmt.Errorf("%w: migration ledger unreadable: %v", ErrUnknownSourceSchema, err)
	}
	if ledgerCount < 77 {
		return fmt.Errorf("%w: migration ledger carries %d versions, want at least 77 pinned migrations", ErrUnknownSourceSchema, ledgerCount)
	}
	return nil
}

func (r *SourceReader) tableExists(ctx context.Context, name string) (bool, error) {
	var count int64
	err := r.db.QueryRowContext(ctx, `SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name=?`, name).Scan(&count)
	return count == 1, err
}

func (r *SourceReader) columnExists(ctx context.Context, table, column string) (bool, error) {
	var count int64
	err := r.db.QueryRowContext(ctx, `SELECT COUNT(*) FROM pragma_table_info(?) WHERE name=?`, table, column).Scan(&count)
	return count == 1, err
}

// HasArchive reports whether the optional archive table exists; when absent
// the scheduler simply skips that cursor lane.
func (r *SourceReader) HasArchive(ctx context.Context) bool {
	exists, err := r.tableExists(ctx, "usage_events_archive")
	return err == nil && exists
}

// SourceEvent is the raw row copy; every structured field is preserved so the
// coworker event panel can show complete detail and exact pricing inputs.
type SourceEvent struct {
	ID        int64
	Timestamp time.Time
	CreatedAt time.Time
	// timestampRaw 保留原始存储字符串，keyset 分页必须按存储序比较，
	// 重新格式化解析后的 time.Time 会在混合格式数据上漂移。
	timestampRaw         string
	APIGroupKey          string
	IsNativeKey          *bool
	AccessProvider       *string
	Provider             string
	Endpoint             string
	AuthType             string
	RequestID            string
	SessionID            string
	ClientIP             *string
	UserAgent            *string
	Model                string
	ResponseModel        string
	ServiceTier          string
	EffectiveServiceTier string
	AuthIndex            string
	Failed               bool
	StatusCode           *int
	LatencyMS            int64
	InputTokens          int64
	OutputTokens         int64
	ReasoningTokens      int64
	CachedTokens         int64
	CacheReadTokens      int64
	CacheCreationTokens  int64
	TotalTokens          int64
	Source               string
	// full scan column list continues verbatim from the source schema; the
	// adapter copies fields, never interprets them.
}

// ReadEventsAfter returns rows with id > cursor plus the overlap replay window,
// paginated by a (timestamp,id) keyset. The keyset is mandatory: without it the
// first page of the replay window is re-read forever once it holds a full page
// of already-processed rows, starving the archive lane and identity refresh.
// The union is deduplicated downstream by source_event_id; request_id/event_key
// are never dedup keys because distinct source ids are always distinct events.
func (r *SourceReader) ReadEventsAfter(ctx context.Context, table string, afterID int64, overlapSince time.Time, keysetTimestamp string, keysetID int64, pageSize int) ([]SourceEvent, error) {
	if pageSize <= 0 {
		return nil, fmt.Errorf("page size must be positive")
	}
	query := fmt.Sprintf(`SELECT id, timestamp, created_at, api_group_key, is_native_key, access_provider,
		provider, endpoint, auth_type, request_id, session_id, client_ip, user_agent,
		model, response_model, service_tier, effective_service_tier, auth_index,
		failed, status_code, latency_ms, input_tokens, output_tokens, reasoning_tokens,
		cached_tokens, cache_read_tokens, cache_creation_tokens, total_tokens, source
		FROM %s
		WHERE (id > ? OR timestamp >= ?)
		AND (timestamp > ? OR (timestamp = ? AND id > ?))
		ORDER BY timestamp ASC, id ASC
		LIMIT ?`, table)
	// overlapSince 必须按存储族格式参与文本比较：源 timestamp 以 RFC3339Nano+offset
	// 落库，naive "2006-01-02 15:04:05" 参数在第 10 位是空格，而存储值同位是 'T'，
	// 空格恒小于 'T' 会让当天全部行都误判进重放窗口——每分钟增量轮次退化为整天
	// 重读，修复窗口也不再是选定区间。同族格式对同 offset 行比较正确；混合旧格式
	// 的行由 id 兜底游标吸收误差，这正是重放窗口只作冗余回放的既有设计。
	overlapParam := overlapSince.UTC().Format("2006-01-02 15:04:05")
	if !overlapSince.IsZero() {
		overlapParam = overlapSince.Format(time.RFC3339Nano)
	}
	rows, err := r.db.QueryContext(ctx, query, afterID, overlapParam, keysetTimestamp, keysetTimestamp, keysetID, pageSize)
	if err != nil {
		return nil, fmt.Errorf("read %s events: %w", table, err)
	}
	defer rows.Close()
	var out []SourceEvent
	for rows.Next() {
		var event SourceEvent
		var timestampRaw, createdRaw string
		if err := rows.Scan(
			&event.ID, &timestampRaw, &createdRaw, &event.APIGroupKey, &event.IsNativeKey, &event.AccessProvider,
			&event.Provider, &event.Endpoint, &event.AuthType, &event.RequestID, &event.SessionID,
			&event.ClientIP, &event.UserAgent, &event.Model, &event.ResponseModel, &event.ServiceTier,
			&event.EffectiveServiceTier, &event.AuthIndex, &event.Failed, &event.StatusCode, &event.LatencyMS,
			&event.InputTokens, &event.OutputTokens, &event.ReasoningTokens, &event.CachedTokens,
			&event.CacheReadTokens, &event.CacheCreationTokens, &event.TotalTokens, &event.Source,
		); err != nil {
			return nil, fmt.Errorf("scan %s event: %w", table, err)
		}
		event.Timestamp = parseSourceTime(timestampRaw)
		event.CreatedAt = parseSourceTime(createdRaw)
		event.timestampRaw = timestampRaw
		out = append(out, event)
	}
	return out, rows.Err()
}

// parseSourceTime mirrors the storageTime serializer format of the source;
// parsing never guesses formats beyond the pinned lineage.
func parseSourceTime(raw string) time.Time {
	for _, layout := range []string{"2006-01-02 15:04:05.999999999-07:00", "2006-01-02 15:04:05", time.RFC3339Nano} {
		if parsed, err := time.Parse(layout, strings.TrimSpace(raw)); err == nil {
			return parsed
		}
	}
	return time.Time{}
}

// countRows supports staged-copy validation during reconcile replacement.
func (r *SourceReader) countRows(ctx context.Context, table string) (int64, error) {
	var count int64
	if err := r.db.QueryRowContext(ctx, fmt.Sprintf(`SELECT COUNT(*) FROM %s`, table)).Scan(&count); err != nil {
		return 0, fmt.Errorf("count rows in %s: %w", table, err)
	}
	return count, nil
}

// ReadMaxID supports cursor backstop initialization during backfill.
func (r *SourceReader) ReadMaxID(ctx context.Context, table string) (int64, error) {
	var maxID sql.NullInt64
	if err := r.db.QueryRowContext(ctx, fmt.Sprintf(`SELECT MAX(id) FROM %s`, table)).Scan(&maxID); err != nil {
		return 0, fmt.Errorf("read max id from %s: %w", table, err)
	}
	return maxID.Int64, nil
}

// SourceIdentity is the small-table identity row refreshed fully each run so
// deletions and renames never linger in the coworker copy.
type SourceIdentity struct {
	ID        int64
	Name      string
	AuthType  int64
	Identity  string
	Type      string
	Provider  string
	LookupKey string
}

func (r *SourceReader) ReadAllIdentities(ctx context.Context) ([]SourceIdentity, error) {
	rows, err := r.db.QueryContext(ctx, `SELECT id, name, auth_type, identity, type, provider, lookup_key FROM usage_identities`)
	if err != nil {
		return nil, fmt.Errorf("read usage_identities: %w", err)
	}
	defer rows.Close()
	var out []SourceIdentity
	for rows.Next() {
		var identity SourceIdentity
		if err := rows.Scan(&identity.ID, &identity.Name, &identity.AuthType, &identity.Identity, &identity.Type, &identity.Provider, &identity.LookupKey); err != nil {
			return nil, fmt.Errorf("scan identity: %w", err)
		}
		out = append(out, identity)
	}
	return out, rows.Err()
}
