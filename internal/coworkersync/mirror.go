package coworkersync

import (
	"context"
	"database/sql"
	"fmt"
	"reflect"
	"sort"
	"strings"
	"time"

	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/repository"
	"github.com/sirupsen/logrus"
	"gorm.io/gorm"
)

// Copy replacement markers. A coworker database upgraded from beta09 holds rows that
// beta09 wrote under main's ids. The first copy of each lane discards the local rows
// it inherited and inserts main's rows, in the same transaction that sets the marker,
// so the replacement happens once and a failed copy leaves both the rows and the marker.
const (
	settingQuotaCopyReplaced       = "coworker.quota_copy_replaced"
	settingErrorEventsCopyReplaced = "coworker.error_events_copy_replaced"
)

// copyReplacementPending reports whether the lane has not yet replaced its inherited rows.
func copyReplacementPending(ctx context.Context, db *gorm.DB, key string) (bool, error) {
	_, found, err := repository.GetAppSetting(ctx, db, key)
	if err != nil {
		return false, fmt.Errorf("load %s marker: %w", key, err)
	}
	return !found, nil
}

func markCopyReplacedTx(ctx context.Context, tx *gorm.DB, key string) error {
	value := "true"
	if _, err := repository.UpsertAppSetting(ctx, tx, entities.AppSetting{
		SettingKey: key,
		ValueType:  entities.AppSettingValueTypeJSON,
		Value:      &value,
	}); err != nil {
		return fmt.Errorf("store %s marker: %w", key, err)
	}
	return nil
}

// Lane names. Each lane owns one coworker_sync_state row and one status entry.
const (
	laneCPAAPIKeys      = "cpa_api_keys"
	laneUsageIdentities = "usage_identities"
	laneQuotaCycles     = "quota_cycles"
	laneErrorEvents     = "error_events"
)

var mirrorLaneNames = []string{laneCPAAPIKeys, laneUsageIdentities, laneQuotaCycles, laneErrorEvents}

const mirrorErrorEventPageSize = 500

// mirrorRow holds one row keyed by column name, with values exactly as stored.
type mirrorRow map[string]any

// mirrorTable describes a table whose rows are keyed by id on both sides.
// compare lists the columns whose difference rewrites a row, update the columns
// an UPDATE writes, and unique the index whose clashing local rows must go.
type mirrorTable struct {
	name    string
	columns []string
	compare []string
	update  []string
	unique  []string
}

var cpaAPIKeysTable = mirrorTable{
	name:    "cpa_api_keys",
	columns: cpaAPIKeyColumns,
	compare: cpaAPIKeyColumns[1:],
	update:  cpaAPIKeyColumns[1:],
	unique:  []string{"api_key"},
}

var usageIdentitiesTable = mirrorTable{
	name:    "usage_identities",
	columns: usageIdentityColumns,
	compare: usageIdentityColumns[1:],
	update:  usageIdentityColumns[1:],
	unique:  []string{"auth_type", "identity"},
}

// cpaAPIKeyColumns, usageIdentityColumns and errorEventColumns list every
// column the lane copies. An extra column on main is logged once, not copied.
// The id column comes first in each list; keyed lanes rely on that.
var cpaAPIKeyColumns = []string{
	"id", "api_key", "display_key", "key_alias", "source_type", "access_provider",
	"is_deleted", "last_synced_at", "created_at", "updated_at",
}

var usageIdentityColumns = []string{
	"id", "name", "alias", "auth_type", "auth_type_name", "identity", "type", "provider",
	"quota_plugin_id", "lookup_key", "prefix", "base_url", "file_name", "file_path",
	"priority", "disabled", "note", "account_id", "project_id", "xai_user_id",
	"siwc_bind_supported", "siwc_bound", "use_siwc", "siwc_status", "siwc_expires_at",
	"active_start", "active_until", "plan_type", "subscription_plan", "subscription_tier_id",
	"subscription_tier_name", "subscription_billing_auto_renew", "subscription_billing_interval",
	"subscription_billing_interval_count", "subscription_billing_anchor_day",
	"subscription_billing_period_end", "subscription_billing_last_renewed_at",
	"subscription_billing_last_renewed_by", "total_requests", "success_count", "failure_count",
	"input_tokens", "output_tokens", "reasoning_tokens", "cached_tokens", "cache_read_tokens",
	"total_tokens", "stats_reset_at", "reset_total_requests", "reset_success_count",
	"reset_failure_count", "reset_input_tokens", "reset_cache_read_tokens", "reset_total_tokens",
	"last_aggregated_usage_event_id", "first_used_at", "last_used_at", "stats_updated_at",
	"is_deleted", "created_at", "updated_at", "deleted_at",
}

var errorEventColumns = []string{
	"id", "timestamp", "received_at", "provider", "model", "auth_id", "auth_index",
	"status_code", "body", "code", "retryable", "auth_status", "auth_status_message",
	"auth_disabled", "auth_unavailable", "auth_next_retry_after", "auth_quota_exceeded",
	"auth_quota_reason", "auth_quota_next_recover_at", "auth_quota_backoff_level",
	"auth_model_name", "auth_model_status", "auth_model_status_message", "auth_model_unavailable",
	"auth_model_next_retry_after", "auth_model_quota_exceeded", "auth_model_quota_reason",
	"auth_model_quota_next_recover_at", "auth_model_quota_backoff_level",
}

// mirrorSource is one read snapshot of main. A lane whose read failed carries
// its error and leaves the other lanes untouched.
type mirrorSource struct {
	keys          []mirrorRow
	keysErr       error
	identities    []mirrorRow
	identitiesErr error
	quota         quotaSource
	quotaErr      error
	maxErrorID    int64
	errorErr      error
}

// runMirrorStage runs after the event lanes in its own stage. Each lane records
// its own result; none of them fails the event round.
func (s *Scheduler) runMirrorStage(ctx context.Context, src *SourceReader) {
	now := s.now()
	replaceQuota, replaceErr := copyReplacementPending(ctx, s.db, settingQuotaCopyReplaced)
	source := s.readMirrorSource(ctx, src, s.laneNeverSucceeded(laneQuotaCycles) || replaceQuota, now)
	quotaReadErr := source.quotaErr
	if quotaReadErr == nil {
		quotaReadErr = replaceErr
	}

	rows, err := s.mirrorKeyedLane(ctx, laneCPAAPIKeys, cpaAPIKeysTable, source.keys, source.keysErr, now, nil)
	s.recordLane(laneCPAAPIKeys, rows, err, now)

	emptyRetiredMapping := func(tx *gorm.DB) error {
		if err := tx.Exec(`DELETE FROM coworker_usage_identities`).Error; err != nil {
			return fmt.Errorf("empty retired identity mapping: %w", err)
		}
		return nil
	}
	rows, err = s.mirrorKeyedLane(ctx, laneUsageIdentities, usageIdentitiesTable, source.identities, source.identitiesErr, now, emptyRetiredMapping)
	s.recordLane(laneUsageIdentities, rows, err, now)

	rows, err = s.mirrorQuota(ctx, source.quota, quotaReadErr, replaceQuota, now)
	s.recordLane(laneQuotaCycles, rows, err, now)

	rows, err = s.mirrorErrorEvents(ctx, src, source.maxErrorID, source.errorErr, now)
	s.recordLane(laneErrorEvents, rows, err, now)
}

// readMirrorSource reads every mirrored table inside one read-only transaction
// on the source connection. The transaction is closed before any local write.
func (s *Scheduler) readMirrorSource(ctx context.Context, src *SourceReader, fullQuotaScan bool, now time.Time) mirrorSource {
	tx, err := src.db.BeginTx(ctx, &sql.TxOptions{ReadOnly: true})
	if err != nil {
		wrapped := fmt.Errorf("begin source snapshot: %w", err)
		return mirrorSource{keysErr: wrapped, identitiesErr: wrapped, quotaErr: wrapped, errorErr: wrapped}
	}
	defer tx.Rollback()

	var out mirrorSource
	out.keys, out.keysErr = s.readMirrorTable(ctx, tx, cpaAPIKeysTable)
	out.identities, out.identitiesErr = s.readMirrorTable(ctx, tx, usageIdentitiesTable)
	out.quota, out.quotaErr = s.readQuotaSource(ctx, tx, fullQuotaScan, now)
	out.maxErrorID, out.errorErr = s.readErrorEventMaxID(ctx, tx)
	return out
}

func (s *Scheduler) readMirrorTable(ctx context.Context, tx *sql.Tx, table mirrorTable) ([]mirrorRow, error) {
	extra, err := requireMirrorColumns(ctx, tx, table.name, table.columns)
	if err != nil {
		return nil, err
	}
	s.logUnmirroredColumnsOnce(table.name, extra)
	return queryMirrorRows(ctx, tx, mirrorSelectSQL(table.name, table.columns, ""), nil, table.columns)
}

func (s *Scheduler) readErrorEventMaxID(ctx context.Context, tx *sql.Tx) (int64, error) {
	extra, err := requireMirrorColumns(ctx, tx, "error_events", errorEventColumns)
	if err != nil {
		return 0, err
	}
	s.logUnmirroredColumnsOnce("error_events", extra)
	var maxID int64
	if err := tx.QueryRowContext(ctx, `SELECT COALESCE(MAX(id), 0) FROM error_events`).Scan(&maxID); err != nil {
		return 0, fmt.Errorf("read error_events max id: %w", err)
	}
	return maxID, nil
}

// requireMirrorColumns fails closed when the table or one required column is
// missing, and returns how many columns main has beyond the copied list.
func requireMirrorColumns(ctx context.Context, tx *sql.Tx, table string, required []string) (int, error) {
	rows, err := tx.QueryContext(ctx, `SELECT name FROM pragma_table_info(?)`, table)
	if err != nil {
		return 0, fmt.Errorf("inspect %s columns: %w", table, err)
	}
	present := make(map[string]bool)
	for rows.Next() {
		var name string
		if err := rows.Scan(&name); err != nil {
			rows.Close()
			return 0, fmt.Errorf("scan %s column name: %w", table, err)
		}
		present[name] = true
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return 0, fmt.Errorf("list %s columns: %w", table, err)
	}
	if len(present) == 0 {
		return 0, fmt.Errorf("%w: required table %s missing", ErrUnknownSourceSchema, table)
	}
	for _, column := range required {
		if !present[column] {
			return 0, fmt.Errorf("%w: column %s.%s missing", ErrUnknownSourceSchema, table, column)
		}
	}
	return len(present) - len(required), nil
}

func (s *Scheduler) logUnmirroredColumnsOnce(table string, extra int) {
	if extra <= 0 || s.unmirroredLogged[table] {
		return
	}
	s.unmirroredLogged[table] = true
	logrus.WithFields(logrus.Fields{"table": table, "extra_columns": extra}).Info("coworker mirror source has columns that are not copied")
}

// readErrorEventsAfter pages error events by id on the source connection.
// Error events are append-only, so this read does not need the snapshot.
func (r *SourceReader) readErrorEventsAfter(ctx context.Context, afterID int64, limit int) ([]mirrorRow, error) {
	rows, err := r.db.QueryContext(ctx, mirrorSelectSQL("error_events", errorEventColumns, "id > ?")+" LIMIT ?", afterID, limit)
	if err != nil {
		return nil, fmt.Errorf("read error_events page: %w", err)
	}
	return scanMirrorRows(rows, errorEventColumns)
}

func queryMirrorRows(ctx context.Context, tx *sql.Tx, query string, args []any, columns []string) ([]mirrorRow, error) {
	rows, err := tx.QueryContext(ctx, query, args...)
	if err != nil {
		return nil, fmt.Errorf("read source rows: %w", err)
	}
	return scanMirrorRows(rows, columns)
}

// mirrorSelectSQL reads each column as stored: "+column" stops the driver from
// converting date text, so the copy keeps the bytes main wrote.
func mirrorSelectSQL(table string, columns []string, where string) string {
	selectList := make([]string, len(columns))
	for i, column := range columns {
		selectList[i] = "+" + column
	}
	query := "SELECT " + strings.Join(selectList, ", ") + " FROM " + table
	if where != "" {
		query += " WHERE " + where
	}
	return query + " ORDER BY id"
}

func scanMirrorRows(rows *sql.Rows, columns []string) ([]mirrorRow, error) {
	defer rows.Close()
	var out []mirrorRow
	for rows.Next() {
		values := make([]any, len(columns))
		pointers := make([]any, len(columns))
		for i := range values {
			pointers[i] = &values[i]
		}
		if err := rows.Scan(pointers...); err != nil {
			return nil, fmt.Errorf("scan mirror row: %w", err)
		}
		row := make(mirrorRow, len(columns))
		for i, column := range columns {
			value := values[i]
			if bytes, ok := value.([]byte); ok {
				value = string(bytes)
			}
			row[column] = value
		}
		if err := checkMirrorKeys(row); err != nil {
			return nil, err
		}
		out = append(out, row)
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("iterate mirror rows: %w", err)
	}
	return out, nil
}

// checkMirrorKeys rejects a source whose keys are not integers; keys drive
// every comparison and must never fall back to a zero value.
func checkMirrorKeys(row mirrorRow) error {
	for _, column := range []string{"id", "cycle_id"} {
		value, present := row[column]
		if !present {
			continue
		}
		if _, ok := value.(int64); !ok {
			return fmt.Errorf("mirror column %s is not an integer", column)
		}
	}
	return nil
}

func rowID(row mirrorRow) int64 {
	id, _ := row["id"].(int64)
	return id
}

func mirrorInt(row mirrorRow, column string) int64 {
	value, _ := row[column].(int64)
	return value
}

func mirrorText(row mirrorRow, column string) string {
	value, _ := row[column].(string)
	return value
}

func sameValues(a, b mirrorRow, columns []string) bool {
	for _, column := range columns {
		if !reflect.DeepEqual(a[column], b[column]) {
			return false
		}
	}
	return true
}

func uniqueKey(row mirrorRow, columns []string) string {
	parts := make([]string, len(columns))
	for i, column := range columns {
		parts[i] = fmt.Sprint(row[column])
	}
	return strings.Join(parts, "\x1f")
}

// mirrorKeyedLane compares one table with its local copy and writes only the
// difference, inside one short transaction that also records the lane pass.
func (s *Scheduler) mirrorKeyedLane(ctx context.Context, lane string, table mirrorTable, source []mirrorRow, readErr error, now time.Time, inTx func(*gorm.DB) error) (int64, error) {
	if readErr != nil {
		return 0, readErr
	}
	var rows int64
	err := s.db.WithContext(ctx).Transaction(func(tx *gorm.DB) error {
		local, err := selectRows(tx, table.name, table.columns, "", nil)
		if err != nil {
			return err
		}
		diff, err := reconcileKeyed(tx, table, source, local, nil, nil)
		if err != nil {
			return err
		}
		rows = diff.writes()
		if inTx != nil {
			if err := inTx(tx); err != nil {
				return err
			}
		}
		return markLaneSyncedTx(tx, lane, 0, now)
	})
	return rows, err
}

// keyedChange is one row written to the local copy; before is nil for inserts.
type keyedChange struct {
	before mirrorRow
	after  mirrorRow
}

type keyedDiff struct {
	changes []keyedChange
	deleted []mirrorRow
}

func (d keyedDiff) writes() int64 {
	return int64(len(d.changes) + len(d.deleted))
}

// reconcileKeyed makes the local rows equal to source. Local rows absent from
// source are deleted. A local row that differs is updated in place, so columns
// the lane never copies (quota totals) survive. A local row that holds the
// unique values of a row written under another id is deleted first, so no
// UPDATE or INSERT can hit the unique index.
func reconcileKeyed(tx *gorm.DB, table mirrorTable, source, local []mirrorRow, prepare func(mirrorRow) mirrorRow, beforeDelete func([]int64) error) (keyedDiff, error) {
	localByID := make(map[int64]mirrorRow, len(local))
	for _, row := range local {
		localByID[rowID(row)] = row
	}
	sourceIDs := make(map[int64]bool, len(source))
	for _, row := range source {
		sourceIDs[rowID(row)] = true
	}

	dropped := make(map[int64]bool)
	var diff keyedDiff
	for id, row := range localByID {
		if !sourceIDs[id] {
			dropped[id] = true
			diff.deleted = append(diff.deleted, row)
		}
	}

	var pending []mirrorRow
	for _, row := range source {
		if existing, ok := localByID[rowID(row)]; ok && sameValues(existing, row, table.compare) {
			continue
		}
		pending = append(pending, row)
	}
	writeOwner := make(map[string]int64, len(pending))
	for _, row := range pending {
		writeOwner[uniqueKey(row, table.unique)] = rowID(row)
	}
	for id, row := range localByID {
		if dropped[id] {
			continue
		}
		if owner, clash := writeOwner[uniqueKey(row, table.unique)]; clash && owner != id {
			dropped[id] = true
			diff.deleted = append(diff.deleted, row)
		}
	}

	if len(diff.deleted) > 0 {
		ids := make([]int64, 0, len(diff.deleted))
		for _, row := range diff.deleted {
			ids = append(ids, rowID(row))
		}
		if beforeDelete != nil {
			if err := beforeDelete(ids); err != nil {
				return keyedDiff{}, err
			}
		}
		if err := deleteRowsByID(tx, table.name, ids); err != nil {
			return keyedDiff{}, err
		}
	}

	for _, row := range pending {
		id := rowID(row)
		if existing, ok := localByID[id]; ok && !dropped[id] {
			if err := updateRowByID(tx, table.name, table.update, id, row); err != nil {
				return keyedDiff{}, err
			}
			diff.changes = append(diff.changes, keyedChange{before: existing, after: row})
			continue
		}
		values := row
		if prepare != nil {
			values = prepare(row)
		}
		if err := insertRow(tx, table.name, values); err != nil {
			return keyedDiff{}, err
		}
		diff.changes = append(diff.changes, keyedChange{after: values})
	}
	return diff, nil
}

func selectRows(tx *gorm.DB, table string, columns []string, where string, args []any) ([]mirrorRow, error) {
	rows, err := tx.Raw(mirrorSelectSQL(table, columns, where), args...).Rows()
	if err != nil {
		return nil, fmt.Errorf("read local %s: %w", table, err)
	}
	return scanMirrorRows(rows, columns)
}

func insertRow(tx *gorm.DB, table string, values mirrorRow) error {
	columns := make([]string, 0, len(values))
	for column := range values {
		columns = append(columns, column)
	}
	sort.Strings(columns)
	args := make([]any, len(columns))
	for i, column := range columns {
		args[i] = values[column]
	}
	query := fmt.Sprintf("INSERT INTO %s (%s) VALUES (%s)", table, strings.Join(columns, ", "), placeholders(len(columns)))
	if err := tx.Exec(query, args...).Error; err != nil {
		return fmt.Errorf("insert %s row: %w", table, err)
	}
	return nil
}

func updateRowByID(tx *gorm.DB, table string, columns []string, id int64, values mirrorRow) error {
	assignments := make([]string, len(columns))
	args := make([]any, 0, len(columns)+1)
	for i, column := range columns {
		assignments[i] = column + " = ?"
		args = append(args, values[column])
	}
	args = append(args, id)
	query := fmt.Sprintf("UPDATE %s SET %s WHERE id = ?", table, strings.Join(assignments, ", "))
	if err := tx.Exec(query, args...).Error; err != nil {
		return fmt.Errorf("update %s row: %w", table, err)
	}
	return nil
}

func deleteRowsByID(tx *gorm.DB, table string, ids []int64) error {
	return forEachIDChunk(ids, func(chunk []int64) error {
		args := make([]any, len(chunk))
		for i, id := range chunk {
			args[i] = id
		}
		if err := tx.Exec(fmt.Sprintf("DELETE FROM %s WHERE id IN (%s)", table, placeholders(len(chunk))), args...).Error; err != nil {
			return fmt.Errorf("delete %s rows: %w", table, err)
		}
		return nil
	})
}

// mirrorIDChunkSize bounds bound parameters per statement.
const mirrorIDChunkSize = 500

func forEachIDChunk(ids []int64, fn func([]int64) error) error {
	for start := 0; start < len(ids); start += mirrorIDChunkSize {
		end := min(start+mirrorIDChunkSize, len(ids))
		if err := fn(ids[start:end]); err != nil {
			return err
		}
	}
	return nil
}

func placeholders(count int) string {
	return strings.TrimSuffix(strings.Repeat("?,", count), ",")
}

// mirrorErrorEvents appends error events after the lane cursor one page at a
// time. When main's highest id is below the cursor, main was reset, so the
// copy is emptied and reloaded from zero.
func (s *Scheduler) mirrorErrorEvents(ctx context.Context, src *SourceReader, maxID int64, readErr error, now time.Time) (int64, error) {
	if readErr != nil {
		return 0, readErr
	}
	cursorRow, _, err := s.state.Cursor(laneErrorEvents)
	if err != nil {
		return 0, err
	}
	replace, err := copyReplacementPending(ctx, s.db, settingErrorEventsCopyReplaced)
	if err != nil {
		return 0, err
	}
	cursor := cursorRow.LastProcessedID
	if replace {
		cursor = 0
	} else if maxID < cursor {
		if err := s.db.WithContext(ctx).Transaction(func(tx *gorm.DB) error {
			if err := tx.Exec(`DELETE FROM error_events`).Error; err != nil {
				return fmt.Errorf("clear error events after main reset: %w", err)
			}
			return advanceLaneCursorTx(tx, laneErrorEvents, 0, now)
		}); err != nil {
			return 0, err
		}
		cursor = 0
	}

	var copied int64
	for {
		page, err := src.readErrorEventsAfter(ctx, cursor, mirrorErrorEventPageSize)
		if err != nil {
			return copied, err
		}
		next := cursor
		if len(page) > 0 {
			next = rowID(page[len(page)-1])
		}
		lastPage := len(page) < mirrorErrorEventPageSize
		if err := s.db.WithContext(ctx).Transaction(func(tx *gorm.DB) error {
			if replace {
				if err := tx.Exec(`DELETE FROM error_events`).Error; err != nil {
					return fmt.Errorf("clear inherited error events: %w", err)
				}
				if err := markCopyReplacedTx(ctx, tx, settingErrorEventsCopyReplaced); err != nil {
					return err
				}
			}
			ids := make([]int64, 0, len(page))
			for _, row := range page {
				ids = append(ids, rowID(row))
			}
			if err := deleteRowsByID(tx, "error_events", ids); err != nil {
				return err
			}
			for _, row := range page {
				if err := insertRow(tx, "error_events", row); err != nil {
					return err
				}
			}
			if lastPage {
				return markLaneSyncedTx(tx, laneErrorEvents, next, now)
			}
			return advanceLaneCursorTx(tx, laneErrorEvents, next, now)
		}); err != nil {
			return copied, err
		}
		copied += int64(len(page))
		cursor = next
		replace = false
		if lastPage {
			return copied, nil
		}
	}
}

func (s *Scheduler) laneNeverSucceeded(lane string) bool {
	return s.laneStatus(lane).LastSuccessAt == nil
}
