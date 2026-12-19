package repository

import (
	"fmt"
	"strings"
	"time"

	"cpa-usage-keeper/internal/repository/dto"
	"gorm.io/gorm"
)

// UsageCostCoverageRecord counts one owner's cost states over a bounded range.
type UsageCostCoverageRecord struct {
	Requests             int64
	CostCovered          int64
	CostUnknownCount     int64
	CostProvisionalCount int64
	CostPendingCount     int64
}

type usageCostCoverageRow struct {
	Timestamp time.Time
	Status    string
}

// CountUsageEventCostCoverage counts one owner's hot and archived rows using the
// same segmented time reads as the overview loader, so both contracts agree on
// fractional and zone-boundary instants. Start is inclusive; end is inclusive
// unless EndExclusive is set.
func CountUsageEventCostCoverage(db *gorm.DB, filter dto.UsageQueryFilter) (*UsageCostCoverageRecord, error) {
	if db == nil {
		return nil, fmt.Errorf("database is nil")
	}
	owner := strings.TrimSpace(filter.APIGroupKey)
	if owner == "" {
		return nil, fmt.Errorf("cost coverage requires an api group key")
	}
	if filter.StartTime == nil || filter.EndTime == nil {
		return nil, fmt.Errorf("cost coverage requires a bounded range")
	}
	record := &UsageCostCoverageRecord{}
	for _, read := range usageEventTimeReads(*filter.StartTime, *filter.EndTime, !filter.EndExclusive) {
		if err := countUsageCostCoverageRead(db, read, owner, record); err != nil {
			return nil, err
		}
	}
	return record, nil
}

func countUsageCostCoverageRead(db *gorm.DB, read usageEventTimeRead, owner string, record *UsageCostCoverageRecord) error {
	query := read.query(usageEventSource(db, true).Select("timestamp, " + usageEventCostStatusSQL + " AS status")).Where("api_group_key = ?", owner)
	rows, err := query.Rows()
	if err != nil {
		return fmt.Errorf("load cost coverage: %w", err)
	}
	defer rows.Close()
	for rows.Next() {
		var row usageCostCoverageRow
		if err := db.ScanRows(rows, &row); err != nil {
			return fmt.Errorf("scan cost coverage: %w", err)
		}
		if !read.contains(row.Timestamp) {
			continue
		}
		record.Requests++
		switch row.Status {
		case "final", "provisional":
			record.CostCovered++
		case "unknown", "pending":
			record.CostUnknownCount++
		}
		if row.Status == "provisional" {
			record.CostProvisionalCount++
		}
		if row.Status == "pending" {
			record.CostPendingCount++
		}
	}
	if err := rows.Err(); err != nil {
		return fmt.Errorf("iterate cost coverage: %w", err)
	}
	return nil
}
