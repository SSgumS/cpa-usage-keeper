package repository

import (
	"fmt"
	"strings"
	"time"

	"gorm.io/gorm"
)

// UsageRoutingKey identifies where an owner's requests for one alias went.
type UsageRoutingKey struct {
	Alias     string
	AuthIndex string
	Model     string
}

type UsageRoutingRow struct {
	UsageRoutingKey `gorm:"embedded"`
	Requests        int64
}

// CountUsageEventRoutingDistribution aggregates one owner's successful requests
// for the given lower-case aliases over [start, end]. It reads only the hot table:
// events move to the archive after usageEventsRetentionDays, so callers must pass
// a window shorter than that. The same key can appear once per time-zone segment.
func CountUsageEventRoutingDistribution(db *gorm.DB, owner string, aliases []string, start, end time.Time) ([]UsageRoutingRow, error) {
	if db == nil {
		return nil, fmt.Errorf("database is nil")
	}
	owner = strings.TrimSpace(owner)
	if owner == "" {
		return nil, fmt.Errorf("routing distribution requires an api group key")
	}
	var rows []UsageRoutingRow
	for _, read := range usageEventTimeReads(start, end, true) {
		var segment []UsageRoutingRow
		if err := usageRoutingDistributionQuery(db, read, owner, aliases, start, end).Scan(&segment).Error; err != nil {
			return nil, fmt.Errorf("load routing distribution: %w", err)
		}
		rows = append(rows, segment...)
	}
	return rows, nil
}

func usageRoutingDistributionQuery(db *gorm.DB, read usageEventTimeRead, owner string, aliases []string, start, end time.Time) *gorm.DB {
	// CPA stores the requested model as sent, including a thinking suffix such as
	// high(8192), so the suffix is cut to find the tier. A client may also send a
	// routing prefix ("prefix/low"); CPA prefixes cannot contain "/", so the text
	// after the first "/" is the alias.
	const spaces = "char(9, 10, 11, 12, 13, 32)"
	const trimmed = "LOWER(TRIM(model_alias, " + spaces + "))"
	const requested = "(CASE WHEN INSTR(" + trimmed + ", '/') > 0 THEN SUBSTR(" + trimmed + ", INSTR(" + trimmed + ", '/') + 1) ELSE " + trimmed + " END)"
	const aliasSQL = "(CASE WHEN " + requested + " LIKE '%)' AND INSTR(" + requested + ", '(') > 0" +
		" THEN RTRIM(SUBSTR(" + requested + ", 1, INSTR(" + requested + ", '(') - 1), " + spaces + ")" +
		" ELSE " + requested + " END)"
	// The text range from read is indexed but coarse at the window edges, so the
	// instant comparison trims the edges before rows are aggregated.
	return read.query(queryUsageEvents(db)).
		Select(aliasSQL+" AS alias, TRIM(auth_index) AS auth_index, TRIM(model) AS model, COUNT(*) AS requests").
		Where("api_group_key = ? AND failed = ?", owner, false).
		Where(aliasSQL+" IN ?", aliases).
		Where("julianday(timestamp) BETWEEN julianday(?) AND julianday(?)", start.Format(time.RFC3339Nano), end.Format(time.RFC3339Nano)).
		Group("1, 2, 3")
}
