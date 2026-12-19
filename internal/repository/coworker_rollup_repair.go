package repository

import (
	"context"
	"fmt"
	"sort"
	"time"

	"cpa-usage-keeper/internal/activity"
	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/latency"
	"cpa-usage-keeper/internal/overview"
	"cpa-usage-keeper/internal/repository/activitystore"
	"cpa-usage-keeper/internal/repository/latencystore"
	"cpa-usage-keeper/internal/repository/overviewstore"
	"cpa-usage-keeper/internal/timeutil"

	"gorm.io/gorm"
)

// RollupProjectionChanged reports whether a source-mutable replay moved a field read by
// Overview, Activity, or Latency aggregation. Cost is excluded: replays never rewrite it.
func RollupProjectionChanged(previous, next entities.UsageEvent) bool {
	return !previous.Timestamp.Equal(next.Timestamp) ||
		previous.APIGroupKey != next.APIGroupKey ||
		previous.Model != next.Model ||
		previous.AuthIndex != next.AuthIndex ||
		previous.ServiceTier != next.ServiceTier ||
		previous.ReasoningEffort != next.ReasoningEffort ||
		previous.Failed != next.Failed ||
		storedGenerate(previous.Generate) != storedGenerate(next.Generate) ||
		previous.LatencyMS != next.LatencyMS ||
		!equalOptionalInt64(previous.TTFTMS, next.TTFTMS) ||
		previous.InputTokens != next.InputTokens ||
		previous.OutputTokens != next.OutputTokens ||
		previous.ReasoningTokens != next.ReasoningTokens ||
		previous.CachedTokens != next.CachedTokens ||
		previous.CacheReadTokens != next.CacheReadTokens ||
		previous.CacheCreationTokens != next.CacheCreationTokens ||
		previous.TotalTokens != next.TotalTokens
}

// RollupRepairSet accumulates the rollup buckets touched by one repair. Identities are
// deduplicated as timestamps arrive, so memory grows with distinct touched buckets rather
// than with the number of changed or deleted events.
type RollupRepairSet struct {
	seen    map[rollupBucketIdentity]struct{}
	buckets []rollupBucket
}

// NewRollupRepairSet returns an empty set ready for AddTimestamp.
func NewRollupRepairSet() *RollupRepairSet {
	return &RollupRepairSet{seen: make(map[rollupBucketIdentity]struct{})}
}

// Len reports how many distinct buckets the set will repair.
func (s *RollupRepairSet) Len() int {
	if s == nil {
		return 0
	}
	return len(s.buckets)
}

// AddTimestamp records every Overview, Activity, and Latency bucket that contains the
// timestamp. Timestamps are normalized to the storage zone exactly as the aggregators do.
func (s *RollupRepairSet) AddTimestamp(raw time.Time) error {
	buckets, err := rollupBucketsForTimestamp(raw)
	if err != nil {
		return err
	}
	for _, bucket := range buckets {
		identity := rollupBucketIdentity{kind: bucket.kind, grain: bucket.grain, start: bucket.start.UnixNano()}
		if _, exists := s.seen[identity]; exists {
			continue
		}
		s.seen[identity] = struct{}{}
		s.buckets = append(s.buckets, bucket)
	}
	return nil
}

// RepairCoworkerRollupBuckets rebuilds every bucket in the set. Each bucket is deleted and
// rebuilt from raw events at or below that aggregation's own cursor: events above the
// cursor are left for the runner, so no contribution is counted twice and no previous
// owner's contribution survives. Rebuilds are bounded by the touched buckets, never by full
// history. The caller must hold the aggregation pause gate and run inside the same
// transaction as the event change.
func RepairCoworkerRollupBuckets(ctx context.Context, tx *gorm.DB, set *RollupRepairSet, now time.Time) error {
	if set.Len() == 0 {
		return nil
	}
	cursors, err := LoadUsageAggregationCheckpointSnapshot(ctx, tx)
	if err != nil {
		return fmt.Errorf("load rollup cursors for repair: %w", err)
	}
	for _, bucket := range set.buckets {
		events, err := loadRollupBucketEvents(tx, bucket.start, bucket.end)
		if err != nil {
			return err
		}
		if err := repairRollupBucket(tx, bucket, events, cursors, now); err != nil {
			return err
		}
	}
	return nil
}

type rollupBucketKind int

const (
	rollupOverviewHour rollupBucketKind = iota
	rollupOverviewDay
	rollupActivity
	rollupLatencyHour
	rollupLatencyDay
)

type rollupBucket struct {
	kind  rollupBucketKind
	grain entities.UsageActivityGrain
	start time.Time
	end   time.Time
}

type rollupBucketIdentity struct {
	kind  rollupBucketKind
	grain entities.UsageActivityGrain
	start int64
}

// rollupBucketsForTimestamp returns the buckets one timestamp contributes to. Overview
// hours use absolute UTC truncation, while Latency hours and both natural-day buckets use
// the storage zone, mirroring the aggregators in internal/overview, internal/latency, and
// internal/activity.
func rollupBucketsForTimestamp(raw time.Time) ([]rollupBucket, error) {
	timestamp := timeutil.NormalizeStorageTime(raw)
	buckets := make([]rollupBucket, 0, 8)
	hour := timestamp.Truncate(time.Hour)
	buckets = append(buckets, rollupBucket{kind: rollupOverviewHour, start: hour, end: hour.Add(time.Hour)})
	day := time.Date(timestamp.Year(), timestamp.Month(), timestamp.Day(), 0, 0, 0, 0, timestamp.Location())
	dayEnd := day.AddDate(0, 0, 1)
	buckets = append(buckets,
		rollupBucket{kind: rollupOverviewDay, start: day, end: dayEnd},
		rollupBucket{kind: rollupLatencyDay, start: day, end: dayEnd},
	)
	latencyHour := timestamp.Add(-time.Duration(timestamp.Minute())*time.Minute - time.Duration(timestamp.Second())*time.Second - time.Duration(timestamp.Nanosecond()))
	buckets = append(buckets, rollupBucket{kind: rollupLatencyHour, start: latencyHour, end: latencyHour.Add(time.Hour)})
	for _, grain := range []entities.UsageActivityGrain{
		entities.UsageActivityGrainShort,
		entities.UsageActivityGrainMedium,
		entities.UsageActivityGrainLong,
		entities.UsageActivityGrainDaily,
	} {
		bucket, err := activity.BucketForTimestamp(grain, timestamp)
		if err != nil {
			return nil, fmt.Errorf("resolve activity %s bucket for rollup repair: %w", grain, err)
		}
		buckets = append(buckets, rollupBucket{kind: rollupActivity, grain: grain, start: bucket.Start, end: bucket.End})
	}
	return buckets, nil
}

// loadRollupBucketEvents reads every event in [start, end) with the same timestamp
// candidate ranges the usage read path uses, so it sees the committed local copy.
func loadRollupBucketEvents(tx *gorm.DB, start, end time.Time) ([]entities.UsageEvent, error) {
	var events []entities.UsageEvent
	for _, read := range usageEventTimeReads(start, end, false) {
		var rows []entities.UsageEvent
		if err := read.query(usageEventSource(tx, true)).Find(&rows).Error; err != nil {
			return nil, fmt.Errorf("load events for rollup repair: %w", err)
		}
		for _, row := range rows {
			if read.contains(row.Timestamp) {
				events = append(events, row)
			}
		}
	}
	sort.Slice(events, func(left, right int) bool { return events[left].ID < events[right].ID })
	return events, nil
}

func repairRollupBucket(tx *gorm.DB, bucket rollupBucket, events []entities.UsageEvent, cursors UsageAggregationCheckpointSnapshot, now time.Time) error {
	switch bucket.kind {
	case rollupOverviewHour:
		hourly, _, _, err := overview.BuildRows(eventsAtOrBefore(events, cursors.OverviewCursor))
		if err != nil {
			return fmt.Errorf("rebuild overview hour %s: %w", bucket.start, err)
		}
		if err := tx.Where("bucket_start = ?", timeutil.FormatStorageTime(bucket.start)).Delete(&entities.UsageOverviewHourlyStat{}).Error; err != nil {
			return fmt.Errorf("clear overview hour %s: %w", bucket.start, err)
		}
		return overviewstore.ApplyRows(tx, hourly, nil, now)
	case rollupOverviewDay:
		_, daily, _, err := overview.BuildRows(eventsAtOrBefore(events, cursors.OverviewCursor))
		if err != nil {
			return fmt.Errorf("rebuild overview day %s: %w", bucket.start, err)
		}
		if err := tx.Where("bucket_start = ?", timeutil.FormatStorageTime(bucket.start)).Delete(&entities.UsageOverviewDailyStat{}).Error; err != nil {
			return fmt.Errorf("clear overview day %s: %w", bucket.start, err)
		}
		return overviewstore.ApplyRows(tx, nil, daily, now)
	case rollupActivity:
		rows, err := activity.BuildRows(eventsAtOrBefore(events, cursors.ActivityCursor), now)
		if err != nil {
			return fmt.Errorf("rebuild activity %s %s: %w", bucket.grain, bucket.start, err)
		}
		var inBucket []entities.UsageActivityStat
		for _, row := range rows {
			if row.Grain == bucket.grain && row.BucketStart.Equal(bucket.start) {
				inBucket = append(inBucket, row)
			}
		}
		if err := tx.Where("grain = ? AND bucket_start = ?", bucket.grain, timeutil.FormatSortableStorageTime(bucket.start)).Delete(&entities.UsageActivityStat{}).Error; err != nil {
			return fmt.Errorf("clear activity %s %s: %w", bucket.grain, bucket.start, err)
		}
		return activitystore.ApplyRows(tx, inBucket, now)
	case rollupLatencyHour, rollupLatencyDay:
		bucketType := entities.UsageLatencyBucketHour
		if bucket.kind == rollupLatencyDay {
			bucketType = entities.UsageLatencyBucketDay
		}
		rows, err := latency.BuildRows(eventsAtOrBefore(events, cursors.LatencyCursor), now)
		if err != nil {
			return fmt.Errorf("rebuild latency %s %s: %w", bucketType, bucket.start, err)
		}
		var inBucket []entities.UsageLatencyStat
		for _, row := range rows {
			if row.BucketType == bucketType && row.BucketStart.Equal(bucket.start) {
				inBucket = append(inBucket, row)
			}
		}
		if err := tx.Where("bucket_type = ? AND bucket_start = ?", bucketType, timeutil.FormatStorageTime(bucket.start)).Delete(&entities.UsageLatencyStat{}).Error; err != nil {
			return fmt.Errorf("clear latency %s %s: %w", bucketType, bucket.start, err)
		}
		return latencystore.ApplyRows(tx, inBucket, now)
	default:
		return fmt.Errorf("unknown rollup bucket kind %d", bucket.kind)
	}
}

func eventsAtOrBefore(events []entities.UsageEvent, cursor int64) []entities.UsageEvent {
	kept := make([]entities.UsageEvent, 0, len(events))
	for _, event := range events {
		if event.ID <= cursor {
			kept = append(kept, event)
		}
	}
	return kept
}

// storedGenerate returns the value the database holds for a generate flag. The entity
// declares default:true, so a NULL source value is stored as true; comparing raw source
// values would flag every replayed row as changed.
func storedGenerate(value *bool) bool {
	return value == nil || *value
}

func equalOptionalInt64(left, right *int64) bool {
	if left == nil || right == nil {
		return left == right
	}
	return *left == *right
}
