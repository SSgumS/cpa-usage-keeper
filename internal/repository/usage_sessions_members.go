package repository

import (
	"database/sql"
	"fmt"
	"sort"
	"time"

	"cpa-usage-keeper/internal/repository/dto"
	"cpa-usage-keeper/internal/timeutil"
	"gorm.io/gorm"
)

const usageSessionSelectBatchSize = 400

type usageSessionKey struct{ api, session string }
type usageSessionEdge struct {
	SessionID       string
	ParentSessionID string
}

// ResolveUsageSessionMembership 只在时间窗口选根，再从根向下读取本表所有保留关系。
// NULL 父关系已由入库/迁移规范化，不把孤立子节点伪装成根。
func ResolveUsageSessionMembership(db *gorm.DB, filter dto.UsageSessionQuery) ([]dto.UsageSessionMembers, error) {
	if db == nil {
		return nil, fmt.Errorf("database is nil")
	}
	candidates := make(map[usageSessionKey]bool)
	for _, read := range usageEventTimeReads(filter.StartTime, filter.EndTime, !filter.EndExclusive) {
		q := read.query(usageEventSource(db, filter.IncludeArchive)).Where("id <= ? AND session_id <> '' AND parent_session_id IS NULL", filter.UpperEventID)
		if filter.APIGroupKey != "" {
			q = q.Where("api_group_key = ?", filter.APIGroupKey)
		}
		if err := collectUsageSessionRoots(q, read, candidates); err != nil {
			return nil, fmt.Errorf("select session roots: %w", err)
		}
	}
	byAPI := make(map[string][]string)
	for key := range candidates {
		byAPI[key.api] = append(byAPI[key.api], key.session)
	}
	// 根在窗口内有无父记录还不够：同一身份任一保留记录有父关系就不能作为根。
	for api, ids := range byAPI {
		edges, err := usageSessionParents(db, api, ids, filter.UpperEventID, filter.IncludeArchive)
		if err != nil {
			return nil, err
		}
		for _, edge := range edges {
			delete(candidates, usageSessionKey{api, edge.SessionID})
		}
	}
	keys := make([]usageSessionKey, 0, len(candidates))
	for key := range candidates {
		keys = append(keys, key)
	}
	sort.Slice(keys, func(i, j int) bool {
		if keys[i].api != keys[j].api {
			return keys[i].api < keys[j].api
		}
		return keys[i].session < keys[j].session
	})
	result := make([]dto.UsageSessionMembers, len(keys))
	owners := make(map[usageSessionKey]int)
	frontiers := make(map[string][]string)
	for i, key := range keys {
		result[i] = dto.UsageSessionMembers{APIGroupKey: key.api, RootSessionID: key.session, SessionIDs: []string{key.session}}
		owners[key] = i
		frontiers[key.api] = append(frontiers[key.api], key.session)
	}
	for len(frontiers) > 0 {
		next := make(map[string][]string)
		for api, parents := range frontiers {
			for from := 0; from < len(parents); from += usageSessionSelectBatchSize {
				to := min(from+usageSessionSelectBatchSize, len(parents))
				var edges []usageSessionEdge
				if err := usageEventSource(db, filter.IncludeArchive).Select("DISTINCT session_id, parent_session_id").Where("api_group_key = ? AND parent_session_id IN ? AND session_id <> '' AND id <= ?", api, parents[from:to], filter.UpperEventID).Scan(&edges).Error; err != nil {
					return nil, fmt.Errorf("load session descendants: %w", err)
				}
				var unvisited []string
				for _, edge := range edges {
					if _, visited := owners[usageSessionKey{api, edge.SessionID}]; !visited {
						unvisited = append(unvisited, edge.SessionID)
					}
				}
				effective, err := usageSessionEffectiveParents(db, api, unvisited, filter.UpperEventID, filter.IncludeArchive)
				if err != nil {
					return nil, err
				}
				for _, edge := range edges {
					key := usageSessionKey{api, edge.SessionID}
					if _, visited := owners[key]; visited {
						continue
					}
					// 非有效父的边跳过且不标记访问：有效父可能在其他批次才被展开。
					if effective[edge.SessionID] != edge.ParentSessionID {
						continue
					}
					owner := owners[usageSessionKey{api, edge.ParentSessionID}]
					owners[key] = owner
					result[owner].SessionIDs = append(result[owner].SessionIDs, edge.SessionID)
					next[api] = append(next[api], edge.SessionID)
				}
			}
		}
		frontiers = next
	}
	return result, nil
}

// usageSessionEffectiveParents 为每个子会话选出唯一的有效父：忽略自指；取最早事件的父；
// 该父没有保存事件时依次取下一个。全部无效的子会话不在结果中，即孤儿。
func usageSessionEffectiveParents(db *gorm.DB, api string, children []string, upper int64, archive bool) (map[string]string, error) {
	edges, err := usageSessionParents(db, api, children, upper, archive)
	if err != nil {
		return nil, err
	}
	parentsByChild := make(map[string][]string)
	for _, edge := range edges {
		if edge.ParentSessionID == edge.SessionID {
			continue
		}
		parentsByChild[edge.SessionID] = append(parentsByChild[edge.SessionID], edge.ParentSessionID)
	}
	effective := make(map[string]string, len(parentsByChild))
	var conflicting []string
	for child, parents := range parentsByChild {
		if len(parents) == 1 {
			effective[child] = parents[0]
			continue
		}
		conflicting = append(conflicting, child)
	}
	if len(conflicting) == 0 {
		return effective, nil
	}
	ordered, err := usageSessionParentsByEarliest(db, api, conflicting, upper, archive)
	if err != nil {
		return nil, err
	}
	var candidates []string
	for _, child := range conflicting {
		candidates = append(candidates, ordered[child]...)
	}
	withEvents, err := usageSessionIDsWithEvents(db, api, candidates, upper, archive)
	if err != nil {
		return nil, err
	}
	for _, child := range conflicting {
		for _, parent := range ordered[child] {
			if withEvents[parent] {
				effective[child] = parent
				break
			}
		}
	}
	return effective, nil
}

type usageSessionMoment struct {
	at time.Time
	id int64
}

// usageSessionParentsByEarliest 返回每个子会话的父，按各父最早事件的解析时间与 id 排序。
// 文本 timestamp 可能带不同偏移，不能直接比较；id 只作同一时刻的次序。
func usageSessionParentsByEarliest(db *gorm.DB, api string, children []string, upper int64, archive bool) (map[string][]string, error) {
	earliest := make(map[string]map[string]usageSessionMoment)
	for from := 0; from < len(children); from += usageSessionSelectBatchSize {
		batch := children[from:min(from+usageSessionSelectBatchSize, len(children))]
		query := usageEventSource(db, archive).Where("api_group_key = ? AND session_id IN ? AND parent_session_id IS NOT NULL AND id <= ?", api, batch, upper)
		if err := scanUsageSessionParentMoments(query, earliest); err != nil {
			return nil, fmt.Errorf("load session parent order: %w", err)
		}
	}
	ordered := make(map[string][]string, len(earliest))
	for child, parents := range earliest {
		names := make([]string, 0, len(parents))
		for parent := range parents {
			names = append(names, parent)
		}
		sort.Slice(names, func(i, j int) bool {
			a, b := parents[names[i]], parents[names[j]]
			return sessionActivityBefore(a.at, a.id, b.at, b.id)
		})
		ordered[child] = names
	}
	return ordered, nil
}

func scanUsageSessionParentMoments(query *gorm.DB, earliest map[string]map[string]usageSessionMoment) error {
	rows, err := query.Select("session_id, parent_session_id, timestamp, id").Rows()
	if err != nil {
		return err
	}
	defer rows.Close()

	var child, parent, stamp string
	var id int64
	for rows.Next() {
		if err := rows.Scan(&child, &parent, &stamp, &id); err != nil {
			return err
		}
		if child == parent {
			continue
		}
		at, err := timeutil.ParseStorageTime(stamp)
		if err != nil {
			return fmt.Errorf("parse session event time: %w", err)
		}
		parents := earliest[child]
		if parents == nil {
			parents = make(map[string]usageSessionMoment)
			earliest[child] = parents
		}
		if previous, ok := parents[parent]; !ok || sessionActivityBefore(at, id, previous.at, previous.id) {
			parents[parent] = usageSessionMoment{at: at, id: id}
		}
	}
	return rows.Err()
}

type usageSessionIDRow struct {
	SessionID string
}

// usageSessionIDsWithEvents 返回在上界内仍有保存事件的会话；没有事件的父不能接收子会话。
func usageSessionIDsWithEvents(db *gorm.DB, api string, ids []string, upper int64, archive bool) (map[string]bool, error) {
	found := make(map[string]bool, len(ids))
	for from := 0; from < len(ids); from += usageSessionSelectBatchSize {
		var rows []usageSessionIDRow
		if err := usageEventSource(db, archive).Select("DISTINCT session_id").Where("api_group_key = ? AND session_id IN ? AND id <= ?", api, ids[from:min(from+usageSessionSelectBatchSize, len(ids))], upper).Scan(&rows).Error; err != nil {
			return nil, fmt.Errorf("load session event presence: %w", err)
		}
		for _, row := range rows {
			found[row.SessionID] = true
		}
	}
	return found, nil
}

// 偏移稳定时，完整落在窗口内的秒只需返回不同的根身份。边界秒（含 UTC 的 Z
// 与小数秒）及其他偏移的历史记录保留时间逐条校验，不改变 WHERE 的索引范围。
func collectUsageSessionRoots(query *gorm.DB, read usageEventTimeRead, candidates map[usageSessionKey]bool) error {
	if read.suffix != "" {
		// 时区切换附近可能出现重复的本地时间，沿用分段读取和真实时间判断。
		return scanUsageSessionRoots(query, read, candidates)
	}
	const second = "2006-01-02T15:04:05"
	rows, err := query.Select(`DISTINCT api_group_key, session_id,
		CASE WHEN timestamp >= ? AND timestamp < ? AND timestamp LIKE ? THEN NULL ELSE timestamp END`,
		read.start.Add(time.Second).Format(second), read.end.Format(second), "%"+read.start.Format("Z07:00")).Rows()
	if err != nil {
		return err
	}
	defer rows.Close()

	var api, boundary sql.NullString
	var session string
	for rows.Next() {
		if err := rows.Scan(&api, &session, &boundary); err != nil {
			return err
		}
		if boundary.Valid {
			at, err := timeutil.ParseStorageTime(boundary.String)
			if err != nil {
				return err
			}
			if !read.contains(at) {
				continue
			}
		}
		candidates[usageSessionKey{api.String, session}] = true
	}
	return rows.Err()
}

func scanUsageSessionRoots(query *gorm.DB, read usageEventTimeRead, candidates map[usageSessionKey]bool) error {
	rows, err := query.Select("api_group_key, session_id, timestamp").Rows()
	if err != nil {
		return err
	}
	defer rows.Close()

	var api sql.NullString
	var session string
	var at time.Time
	for rows.Next() {
		if err := rows.Scan(&api, &session, &at); err != nil {
			return err
		}
		if read.contains(at) {
			candidates[usageSessionKey{api.String, session}] = true
		}
	}
	return rows.Err()
}

func usageSessionParents(db *gorm.DB, api string, ids []string, upperID int64, archive bool) ([]usageSessionEdge, error) {
	var result []usageSessionEdge
	for from := 0; from < len(ids); from += usageSessionSelectBatchSize {
		var rows []usageSessionEdge
		if err := usageEventSource(db, archive).Select("DISTINCT session_id, parent_session_id").Where("api_group_key = ? AND session_id IN ? AND parent_session_id IS NOT NULL AND id <= ?", api, ids[from:min(from+usageSessionSelectBatchSize, len(ids))], upperID).Scan(&rows).Error; err != nil {
			return nil, fmt.Errorf("load session parents: %w", err)
		}
		result = append(result, rows...)
	}
	return result, nil
}
