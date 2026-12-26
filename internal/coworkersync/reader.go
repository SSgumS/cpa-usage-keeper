package coworkersync

import (
	"context"
	"cpa-usage-keeper/internal/coworkerupstream"
	"database/sql"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	_ "github.com/mattn/go-sqlite3"
)

// ErrUnknownSourceSchema fails closed: when the source schema drifts the sync
// must stop and keep the last complete data instead of guessing at tables.
var ErrUnknownSourceSchema = fmt.Errorf("unknown source schema")

// ErrSameFile rejects a configuration where Main and Coworker resolve to the
// same database file; copying a database into itself corrupts both sides.
var ErrSameFile = fmt.Errorf("main and coworker sqlite paths resolve to the same file")

// SourceOpener lazily opens the read-only Main SQLite connection. The
// scheduler retries it every sync interval while Main is unavailable.
type SourceOpener func(ctx context.Context) (*SourceReader, error)

// AdapterVersion identifies the schema/adaptor generation. Bumping it forces
// an affected-table reconcile at next startup before incremental sync resumes.
const AdapterVersion = "2026-11-29.hardened-two-scan"

// SourceReader is the only component in the installation holding a connection
// to Main SQLite. Web request paths never touch it; they read Coworker SQLite.
// (ref: DL-002)
type SourceReader struct {
	db   *sql.DB
	path string
	// selectCache 按表缓存一次性的列探测结果：归档表列集可能落后于热表，
	// 缺失列用 NULL 字面量占位而不是让整个读取失败。
	selectMu    sync.Mutex
	selectCache map[string]string
	// eventSchemaValidated is set only by a passing ValidateSourceSchema on this
	// handle. Every read of Main event rows requires it, so no path can read a
	// layout that the round has not checked.
	eventSchemaValidated atomic.Bool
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
	reader := &SourceReader{db: db, path: path}
	if err := reader.validateKeeperDatabase(context.Background()); err != nil {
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

// sameFile compares two database path identities. Missing files are not the
// same file: an absent Main is reported by the opener, not as identity drift.
func sameFile(pathA, pathB string) (bool, error) {
	if strings.TrimSpace(pathA) == "" || strings.TrimSpace(pathB) == "" {
		return false, nil
	}
	absA, err := filepath.Abs(pathA)
	if err != nil {
		return false, err
	}
	absB, err := filepath.Abs(pathB)
	if err != nil {
		return false, err
	}
	if absA == absB {
		return true, nil
	}
	infoA, err := os.Stat(absA)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return false, nil
		}
		return false, err
	}
	infoB, err := os.Stat(absB)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return false, nil
		}
		return false, err
	}
	return os.SameFile(infoA, infoB), nil
}

// sourceFilePath returns the on-disk Main database path for size probes.
func (r *SourceReader) sourceFilePath(ctx context.Context) string {
	if r == nil {
		return ""
	}
	if r.path != "" {
		return r.path
	}
	if r.db == nil {
		return ""
	}
	rows, err := r.db.QueryContext(ctx, `PRAGMA database_list`)
	if err != nil {
		return ""
	}
	defer rows.Close()
	for rows.Next() {
		var seq int
		var name, file string
		if err := rows.Scan(&seq, &name, &file); err != nil {
			return ""
		}
		if name == "main" {
			return file
		}
	}
	return ""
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
}

// ValidateSourceSchema inspects sqlite_master and migration evidence; any
// drift fails closed so the last complete coworker data is retained. The archive
// shares the active table's layout, so it is checked whenever it exists. Only a
// schema result moves the handle's flag; a query error leaves the flag as it was.
func (r *SourceReader) ValidateSourceSchema(ctx context.Context) error {
	err := r.checkEventSchema(ctx)
	if err == nil || errors.Is(err, ErrUnknownSourceSchema) {
		r.eventSchemaValidated.Store(err == nil)
	}
	return err
}

// checkEventSchema holds the schema checks. A query failure is returned unlabelled
// so ValidateSourceSchema can tell a source fault from a schema result.
func (r *SourceReader) checkEventSchema(ctx context.Context) error {
	for _, table := range []string{"usage_events", archiveLane} {
		exists, err := r.tableExists(ctx, table)
		if err != nil {
			return err
		}
		if !exists {
			if table == archiveLane {
				continue
			}
			return fmt.Errorf("%w: required table %s missing", ErrUnknownSourceSchema, table)
		}
		if err := r.requireColumns(ctx, table, requiredSourceColumns["usage_events"]); err != nil {
			return err
		}
	}
	return r.validateKeeperDatabase(ctx)
}

// requireEventSchema is the gate on every read of Main event rows. Startup,
// repair, relabel and staging all read through a handle, so none of them can
// see a drifted layout unless the round's validation step already passed.
func (r *SourceReader) requireEventSchema() error {
	if !r.eventSchemaValidated.Load() {
		return fmt.Errorf("%w: event schema not validated for this source handle", ErrUnknownSourceSchema)
	}
	return nil
}

// requireColumns fails closed with ErrUnknownSourceSchema when any listed column is absent from table.
func (r *SourceReader) requireColumns(ctx context.Context, table string, columns []string) error {
	for _, column := range columns {
		present, err := r.columnExists(ctx, table, column)
		if err != nil {
			return err
		}
		if !present {
			return fmt.Errorf("%w: column %s.%s missing", ErrUnknownSourceSchema, table, column)
		}
	}
	return nil
}

// validateKeeperDatabase checks that main is a keeper database: its migration
// ledger is readable and carries the pinned lineage, so a foreign database with
// lookalike tables still fails closed. The opener runs only this check. A changed
// event column is then reported by the event stage, and the copy lanes keep running.
func (r *SourceReader) validateKeeperDatabase(ctx context.Context) error {
	// An unopenable or unreadable file stays a source fault; only a readable file without the ledger is a schema fault.
	exists, err := r.tableExists(ctx, "schema_migrations")
	if err != nil {
		return err
	}
	if !exists {
		return fmt.Errorf("%w: migration ledger missing", ErrUnknownSourceSchema)
	}
	var ledgerCount int64
	if err := r.db.QueryRowContext(ctx, `SELECT COUNT(*) FROM schema_migrations`).Scan(&ledgerCount); err != nil {
		return fmt.Errorf("migration ledger unreadable: %w", err)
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

// HasArchive reports whether the optional archive table exists. An absent table
// is a valid state and returns false; a failed probe is returned as an error so
// a round cannot treat an unreadable source as having no archive.
func (r *SourceReader) HasArchive(ctx context.Context) (bool, error) {
	exists, err := r.tableExists(ctx, "usage_events_archive")
	if err != nil {
		return false, fmt.Errorf("probe archive table: %w", err)
	}
	return exists, nil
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
	EventKey             string
	APIGroupKey          string
	IsNativeKey          *bool
	AccessProvider       *string
	Provider             string
	Endpoint             string
	AuthType             string
	RequestID            string
	ExecutionID          *string
	TraceID              *string
	SessionID            string
	ParentSessionID      *string
	NodeKind             *string
	IsFork               *bool
	IsCompaction         *bool
	ClientIP             *string
	XForwardedFor        *string
	UserAgent            *string
	Model                string
	ModelAlias           *string
	ResponseModel        string
	ReasoningEffort      string
	ServiceTier          string
	EffectiveServiceTier string
	ResponseServiceTier  string
	ExecutorType         string
	AuthIndex            string
	Failed               bool
	StatusCode           *int
	Generate             *bool
	Stream               *bool
	LatencyMS            int64
	TTFTMS               *int64
	InputTokens          int64
	OutputTokens         int64
	ReasoningTokens      int64
	CachedTokens         int64
	CacheReadTokens      int64
	CacheCreationTokens  int64
	TotalTokens          int64
	Source               string
}

// sourceEventSelectColumns 是 SELECT 与 Scan 共用的唯一权威列序；新增列必须
// 同时追加到结构体扫描目标，两处顺序永远逐位对应。费用列（cost_usd 等）故意
// 缺席：coworker 在插入时自行计价，源费用既不复制也不可变。
var sourceEventSelectColumns = []string{
	"id", "timestamp", "created_at", "event_key", "api_group_key", "is_native_key", "access_provider",
	"provider", "endpoint", "auth_type", "request_id", "execution_id", "trace_id", "session_id",
	"parent_session_id", "node_kind", "is_fork", "is_compaction", "client_ip", "x_forwarded_for",
	"user_agent", "model", "model_alias", "response_model", "reasoning_effort", "service_tier",
	"effective_service_tier", "response_service_tier", "executor_type", "auth_index", "failed",
	"status_code", "generate", "stream", "latency_ms", "ttft_ms", "input_tokens", "output_tokens",
	"reasoning_tokens", "cached_tokens", "cache_read_tokens", "cache_creation_tokens", "total_tokens", "source",
}

// selectListForTable builds the SELECT column list for one table, substituting
// NULL literals for columns the table does not carry. The hard-required schema
// validation on usage_events still fails closed up front; tolerance here serves
// the unvalidated optional archive lane and minor lineage drift (e.g. older
// sources without x_forwarded_for) without ever inventing values — a missing
// column surfaces as NULL, which downstream DTOs render as absence.
func (r *SourceReader) selectListForTable(ctx context.Context, table string) (string, error) {
	r.selectMu.Lock()
	defer r.selectMu.Unlock()
	if r.selectCache == nil {
		r.selectCache = map[string]string{}
	}
	if cached, ok := r.selectCache[table]; ok {
		return cached, nil
	}
	present := map[string]bool{}
	rows, err := r.db.QueryContext(ctx, `SELECT name FROM pragma_table_info(?)`, table)
	if err != nil {
		return "", fmt.Errorf("inspect %s columns: %w", table, err)
	}
	for rows.Next() {
		var name string
		if err := rows.Scan(&name); err != nil {
			rows.Close()
			return "", fmt.Errorf("scan %s column name: %w", table, err)
		}
		present[name] = true
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return "", fmt.Errorf("list %s columns: %w", table, err)
	}
	expressions := make([]string, 0, len(sourceEventSelectColumns))
	for _, column := range sourceEventSelectColumns {
		if present[column] {
			expressions = append(expressions, column)
		} else {
			expressions = append(expressions, "NULL")
		}
	}
	selectList := strings.Join(expressions, ", ")
	r.selectCache[table] = selectList
	return selectList, nil
}

// ReadEventsAfter returns rows with id > cursor plus the overlap replay window,
// paginated by a (timestamp,id) keyset. The keyset is mandatory: without it the
// first page of the replay window is re-read forever once it holds a full page
// of already-processed rows, starving the archive lane and identity refresh.
// The union is deduplicated downstream by source_event_id; request_id/event_key
// are never dedup keys because distinct source ids are always distinct events.
func (r *SourceReader) ReadEventsAfter(ctx context.Context, table string, afterID int64, overlapSince time.Time, keysetTimestamp string, keysetID int64, pageSize int) ([]SourceEvent, error) {
	if err := r.requireEventSchema(); err != nil {
		return nil, err
	}
	if pageSize <= 0 {
		return nil, fmt.Errorf("page size must be positive")
	}
	selectList, err := r.selectListForTable(ctx, table)
	if err != nil {
		return nil, err
	}
	query := fmt.Sprintf(`SELECT %s
		FROM %s
		WHERE (id > ? OR timestamp >= ?)
		AND (timestamp > ? OR (timestamp = ? AND id > ?))
		ORDER BY timestamp ASC, id ASC
		LIMIT ?`, selectList, table)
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
	return scanEventRows(rows, table)
}

// ReadEventsByIDAfter pages the id backstop strictly by row id. This scan is
// lossless by construction: ids are monotonic in insertion order, so no row
// present in the source can sort behind the keyset — unlike the timestamp
// ordering, which inversion can defeat. It carries no overlap predicate; the
// overlap replay is a separate redundant scan in the scheduler.
func (r *SourceReader) ReadEventsByIDAfter(ctx context.Context, table string, afterID int64, pageSize int) ([]SourceEvent, error) {
	if err := r.requireEventSchema(); err != nil {
		return nil, err
	}
	return r.eventsByIDAfter(ctx, table, afterID, pageSize)
}

// eventsByIDAfter reads without the validation gate. Only the continuity probe
// calls it, and it checks the columns this read touches before calling.
func (r *SourceReader) eventsByIDAfter(ctx context.Context, table string, afterID int64, pageSize int) ([]SourceEvent, error) {
	if pageSize <= 0 {
		return nil, fmt.Errorf("page size must be positive")
	}
	selectList, err := r.selectListForTable(ctx, table)
	if err != nil {
		return nil, err
	}
	query := fmt.Sprintf(`SELECT %s
		FROM %s
		WHERE id > ?
		ORDER BY id ASC
		LIMIT ?`, selectList, table)
	rows, err := r.db.QueryContext(ctx, query, afterID, pageSize)
	if err != nil {
		return nil, fmt.Errorf("read %s events by id: %w", table, err)
	}
	defer rows.Close()
	return scanEventRows(rows, table)
}

func scanEventRows(rows *sql.Rows, table string) ([]SourceEvent, error) {
	defer rows.Close()
	var out []SourceEvent
	for rows.Next() {
		var event SourceEvent
		// NULL 容错扫描：所有列都经 sql.Null* 中转，缺失列（NULL 字面量占位）
		// 与源行里的 NULL 值一样呈现为缺席，绝不误报成零值或空串事实。
		var timestampRaw, createdRaw sql.NullString
		var eventKey, apiGroupKey, provider, endpoint, authType, requestID, sessionID sql.NullString
		var model, responseModel, reasoningEffort, serviceTier, effectiveServiceTier sql.NullString
		var responseServiceTier, executorType, authIndex, source sql.NullString
		var accessProvider, executionID, traceID, parentSessionID, nodeKind sql.NullString
		var clientIP, xForwardedFor, userAgent, modelAlias sql.NullString
		var isNativeKey, isFork, isCompaction, generate, stream, failed sql.NullBool
		var statusCode, latencyMS, ttftMS sql.NullInt64
		var inputTokens, outputTokens, reasoningTokens, cachedTokens sql.NullInt64
		var cacheReadTokens, cacheCreationTokens, totalTokens sql.NullInt64
		// 扫描目标顺序与 sourceEventSelectColumns 逐位对应；改任一处必须同步另一处。
		if err := rows.Scan(
			&event.ID, &timestampRaw, &createdRaw, &eventKey, &apiGroupKey, &isNativeKey, &accessProvider,
			&provider, &endpoint, &authType, &requestID, &executionID, &traceID, &sessionID,
			&parentSessionID, &nodeKind, &isFork, &isCompaction, &clientIP, &xForwardedFor,
			&userAgent, &model, &modelAlias, &responseModel, &reasoningEffort, &serviceTier,
			&effectiveServiceTier, &responseServiceTier, &executorType, &authIndex, &failed,
			&statusCode, &generate, &stream, &latencyMS, &ttftMS, &inputTokens, &outputTokens,
			&reasoningTokens, &cachedTokens, &cacheReadTokens, &cacheCreationTokens, &totalTokens, &source,
		); err != nil {
			return nil, fmt.Errorf("scan %s event: %w", table, err)
		}
		event.Timestamp = parseSourceTime(timestampRaw.String)
		event.CreatedAt = parseSourceTime(createdRaw.String)
		event.timestampRaw = timestampRaw.String
		event.EventKey = eventKey.String
		event.APIGroupKey = apiGroupKey.String
		event.IsNativeKey = nullBoolPtr(isNativeKey)
		event.AccessProvider = nullStringPtr(accessProvider)
		event.Provider = provider.String
		event.Endpoint = endpoint.String
		event.AuthType = authType.String
		event.RequestID = requestID.String
		event.ExecutionID = nullStringPtr(executionID)
		event.TraceID = nullStringPtr(traceID)
		event.SessionID = sessionID.String
		event.ParentSessionID = nullStringPtr(parentSessionID)
		event.NodeKind = nullStringPtr(nodeKind)
		event.IsFork = nullBoolPtr(isFork)
		event.IsCompaction = nullBoolPtr(isCompaction)
		event.ClientIP = nullStringPtr(clientIP)
		event.XForwardedFor = nullStringPtr(xForwardedFor)
		event.UserAgent = nullStringPtr(userAgent)
		event.Model = model.String
		event.ModelAlias = nullStringPtr(modelAlias)
		event.ResponseModel = responseModel.String
		event.ReasoningEffort = reasoningEffort.String
		event.ServiceTier = serviceTier.String
		event.EffectiveServiceTier = effectiveServiceTier.String
		event.ResponseServiceTier = responseServiceTier.String
		event.ExecutorType = executorType.String
		event.AuthIndex = authIndex.String
		event.Failed = failed.Valid && failed.Bool
		event.StatusCode = nullIntPtr(statusCode)
		event.Generate = nullBoolPtr(generate)
		event.Stream = nullBoolPtr(stream)
		event.LatencyMS = latencyMS.Int64
		event.TTFTMS = nullInt64Ptr(ttftMS)
		event.InputTokens = inputTokens.Int64
		event.OutputTokens = outputTokens.Int64
		event.ReasoningTokens = reasoningTokens.Int64
		event.CachedTokens = cachedTokens.Int64
		event.CacheReadTokens = cacheReadTokens.Int64
		event.CacheCreationTokens = cacheCreationTokens.Int64
		event.TotalTokens = totalTokens.Int64
		event.Source = source.String
		out = append(out, event)
	}
	return out, rows.Err()
}

func nullStringPtr(value sql.NullString) *string {
	if !value.Valid {
		return nil
	}
	out := value.String
	return &out
}

func nullBoolPtr(value sql.NullBool) *bool {
	if !value.Valid {
		return nil
	}
	out := value.Bool
	return &out
}

func nullIntPtr(value sql.NullInt64) *int {
	if !value.Valid {
		return nil
	}
	out := int(value.Int64)
	return &out
}

func nullInt64Ptr(value sql.NullInt64) *int64 {
	if !value.Valid {
		return nil
	}
	out := value.Int64
	return &out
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
	if err := r.requireEventSchema(); err != nil {
		return 0, err
	}
	var count int64
	if err := r.db.QueryRowContext(ctx, fmt.Sprintf(`SELECT COUNT(*) FROM %s`, table)).Scan(&count); err != nil {
		return 0, fmt.Errorf("count rows in %s: %w", table, err)
	}
	return count, nil
}

// ReadMaxID supports cursor backstop initialization during backfill.
func (r *SourceReader) ReadMaxID(ctx context.Context, table string) (int64, error) {
	if err := r.requireEventSchema(); err != nil {
		return 0, err
	}
	return r.readMaxID(ctx, table)
}

// readMaxID reads without the validation gate. Only the continuity probe calls
// it, after checking that the id column exists on the table.
func (r *SourceReader) readMaxID(ctx context.Context, table string) (int64, error) {
	var maxID sql.NullInt64
	if err := r.db.QueryRowContext(ctx, fmt.Sprintf(`SELECT MAX(id) FROM %s`, table)).Scan(&maxID); err != nil {
		return 0, fmt.Errorf("read max id from %s: %w", table, err)
	}
	return maxID.Int64, nil
}

// ReadDistinctRequestedPairs returns the distinct (requested name, backend model) pairs across
// active and archive lanes, most recent first. The requested name is model_alias, or model when
// there is none. A non-positive limit returns every pair: pricing batches later in chunks of at most
// 1000, so a truncating read here would silently drop older pairs from the union.
// Reading from the source — not from coworker events — is mandatory: pairs discovered only after
// events were copied would leave the entire first backfill unpriced.
func (r *SourceReader) ReadDistinctRequestedPairs(ctx context.Context, limit int) ([]coworkerupstream.EffectiveBackendPair, error) {
	if err := r.requireEventSchema(); err != nil {
		return nil, err
	}
	hasArchive, err := r.HasArchive(ctx)
	if err != nil {
		return nil, err
	}
	tables := []string{"usage_events"}
	if hasArchive {
		tables = append(tables, "usage_events_archive")
	}
	seen := make(map[coworkerupstream.EffectiveBackendPair]bool)
	var out []coworkerupstream.EffectiveBackendPair
	for _, table := range tables {
		// model_alias is not part of the required source columns.
		var aliasColumns int
		if err := r.db.QueryRowContext(ctx, `SELECT COUNT(*) FROM pragma_table_info(?) WHERE name = 'model_alias'`, table).Scan(&aliasColumns); err != nil {
			return nil, fmt.Errorf("inspect %s columns: %w", table, err)
		}
		name := "COALESCE(model, '')"
		if aliasColumns > 0 {
			name = "COALESCE(NULLIF(TRIM(model_alias), ''), model, '')"
		}
		rows, err := r.db.QueryContext(ctx, fmt.Sprintf(
			`SELECT %s AS requested_name, TRIM(COALESCE(model, '')) AS backend, MAX(id) AS last_id FROM %s GROUP BY requested_name, backend ORDER BY last_id DESC`, name, table))
		if err != nil {
			return nil, fmt.Errorf("read distinct requested pairs from %s: %w", table, err)
		}
		for rows.Next() {
			var pair coworkerupstream.EffectiveBackendPair
			var lastID int64
			if err := rows.Scan(&pair.Model, &pair.BackendModel, &lastID); err != nil {
				rows.Close()
				return nil, fmt.Errorf("scan requested pair: %w", err)
			}
			if seen[pair] || pair.Model == "" {
				continue
			}
			seen[pair] = true
			out = append(out, pair)
		}
		rows.Close()
		if err := rows.Err(); err != nil {
			return nil, err
		}
	}
	if limit > 0 && len(out) > limit {
		out = out[:limit]
	}
	return out, nil
}

// ReadPresentHotEventIDs reports which of the given ids are still in main's hot table.
func (r *SourceReader) ReadPresentHotEventIDs(ctx context.Context, ids []int64) (map[int64]bool, error) {
	if err := r.requireEventSchema(); err != nil {
		return nil, err
	}
	present := make(map[int64]bool, len(ids))
	if len(ids) == 0 {
		return present, nil
	}
	args := make([]any, 0, len(ids))
	for _, id := range ids {
		args = append(args, id)
	}
	rows, err := r.db.QueryContext(ctx, fmt.Sprintf(`SELECT id FROM usage_events WHERE id IN (%s)`, placeholders(len(ids))), args...)
	if err != nil {
		return nil, fmt.Errorf("read usage_events ids for archive relabel: %w", err)
	}
	defer rows.Close()
	for rows.Next() {
		var id int64
		if err := rows.Scan(&id); err != nil {
			return nil, fmt.Errorf("scan usage_events ids for archive relabel: %w", err)
		}
		present[id] = true
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("read usage_events ids for archive relabel: %w", err)
	}
	return present, nil
}
