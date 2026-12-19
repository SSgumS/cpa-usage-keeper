package repository

import (
	"fmt"
	"strings"

	"cpa-usage-keeper/internal/repository/dto"
	"gorm.io/gorm"
)

// UsageEventOwnerFilterOptionsRecord 承载单一 Key 范围的模型与 auth_index 候选值，覆盖热表与归档。
type UsageEventOwnerFilterOptionsRecord struct {
	Models      []string
	AuthIndexes []string
}

// ListUsageEventOwnerFilterOptionsWithFilter 只读取 filter.APIGroupKey 的候选值；空 Key 必须失败，不能退化为全量。
func ListUsageEventOwnerFilterOptionsWithFilter(db *gorm.DB, filter dto.UsageQueryFilter) (*UsageEventOwnerFilterOptionsRecord, error) {
	if db == nil {
		return nil, fmt.Errorf("database is nil")
	}
	if strings.TrimSpace(filter.APIGroupKey) == "" {
		return nil, fmt.Errorf("owner filter options require an api group key")
	}
	models, err := listOwnerUsageEventColumnValues(db, filter, "model")
	if err != nil {
		return nil, err
	}
	authIndexes, err := listOwnerUsageEventColumnValues(db, filter, "auth_index")
	if err != nil {
		return nil, err
	}
	return &UsageEventOwnerFilterOptionsRecord{Models: models, AuthIndexes: authIndexes}, nil
}

func listOwnerUsageEventColumnValues(db *gorm.DB, filter dto.UsageQueryFilter, column string) ([]string, error) {
	owned := func(table string) *gorm.DB {
		query := db.Table(table).Where("api_group_key = ?", strings.TrimSpace(filter.APIGroupKey))
		return applyUsageQueryWindow(query, filter).Select(column)
	}
	union := db.Raw(
		fmt.Sprintf("SELECT DISTINCT %s AS value FROM (? UNION ALL ?) AS owner_events WHERE %s IS NOT NULL AND TRIM(%s) <> '' ORDER BY value ASC", column, column, column),
		owned("usage_events"), owned("usage_events_archive"),
	)
	rows, err := union.Rows()
	if err != nil {
		return nil, fmt.Errorf("load owner usage event %s options: %w", column, err)
	}
	defer rows.Close()
	values := make([]string, 0)
	for rows.Next() {
		var value string
		if err := rows.Scan(&value); err != nil {
			return nil, fmt.Errorf("scan owner usage event %s option: %w", column, err)
		}
		values = append(values, value)
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("iterate owner usage event %s options: %w", column, err)
	}
	return values, nil
}
