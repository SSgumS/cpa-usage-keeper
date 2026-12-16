package coworkersync

import (
	"fmt"

	"cpa-usage-keeper/internal/entities"
	"gorm.io/gorm"
	"gorm.io/gorm/clause"
)

// CostCalculator prices one event at insertion time. Implementation lives in
// coworkerpricing; the interface boundary keeps sync free of pricing logic.
// costAvailable=false means honestly unknown — never zero, default, or estimate.
type CostCalculator interface {
	CostForEvent(event *entities.UsageEvent) (costMicroUSD int64, costStatus string, pricingRevision string)
}

// UsageEventsCommitter mirrors service.UsageEventsNotifier; calling it after
// commit is mandatory because raw insertion alone does not wake rollups or
// quota aggregation.
type UsageEventsCommitter interface {
	NotifyUsageEventsCommitted(events []entities.UsageEvent)
}

// sourceMutableColumns are the only columns a replayed conflict may overwrite.
// cost_micro_usd, cost_available, cost_status and pricing_revision are deliberately absent:
// they are computed once at insertion and event cost history is immutable, so a
// 30 minute replay window re-read after a pricing revision change must never
// rewrite the cost of an already-inserted event. (ref: DL-006)
var sourceMutableColumns = []string{
	"api_group_key", "is_native_key", "access_provider", "provider", "endpoint",
	"auth_type", "request_id", "execution_id", "trace_id", "session_id", "parent_session_id",
	"node_kind", "is_fork", "is_compaction", "client_ip", "x_forwarded_for", "user_agent",
	"model", "model_alias", "response_model", "reasoning_effort", "service_tier",
	"effective_service_tier", "response_service_tier", "executor_type", "auth_index",
	"failed", "status_code", "generate", "stream", "latency_ms", "ttft_ms",
	"input_tokens", "output_tokens",
	"reasoning_tokens", "cached_tokens", "cache_read_tokens", "cache_creation_tokens",
	"total_tokens", "timestamp", "source", "source_table", "event_key",
}

// mapSourceEvent copies every structured field verbatim; source_table is kept
// as location metadata only, because ids can move between active and archive
// tables while remaining the same event identity.
func mapSourceEvent(sourceTable string, source SourceEvent) entities.UsageEvent {
	return entities.UsageEvent{
		SourceEventID:        &source.ID,
		SourceTable:          sourceTable,
		EventKey:             source.EventKey,
		APIGroupKey:          source.APIGroupKey,
		IsNativeKey:          source.IsNativeKey,
		AccessProvider:       source.AccessProvider,
		Provider:             source.Provider,
		Endpoint:             source.Endpoint,
		AuthType:             source.AuthType,
		RequestID:            source.RequestID,
		ExecutionID:          source.ExecutionID,
		TraceID:              source.TraceID,
		SessionID:            source.SessionID,
		ParentSessionID:      source.ParentSessionID,
		NodeKind:             source.NodeKind,
		IsFork:               source.IsFork,
		IsCompaction:         source.IsCompaction,
		ClientIP:             source.ClientIP,
		XForwardedFor:        source.XForwardedFor,
		UserAgent:            source.UserAgent,
		Model:                source.Model,
		ModelAlias:           source.ModelAlias,
		ResponseModel:        source.ResponseModel,
		ReasoningEffort:      source.ReasoningEffort,
		ServiceTier:          source.ServiceTier,
		EffectiveServiceTier: source.EffectiveServiceTier,
		ResponseServiceTier:  source.ResponseServiceTier,
		ExecutorType:         source.ExecutorType,
		AuthIndex:            source.AuthIndex,
		Failed:               source.Failed,
		StatusCode:           source.StatusCode,
		Generate:             source.Generate,
		Stream:               source.Stream,
		LatencyMS:            source.LatencyMS,
		TTFTMS:               source.TTFTMS,
		InputTokens:          source.InputTokens,
		OutputTokens:         source.OutputTokens,
		ReasoningTokens:      source.ReasoningTokens,
		CachedTokens:         source.CachedTokens,
		CacheReadTokens:      source.CacheReadTokens,
		CacheCreationTokens:  source.CacheCreationTokens,
		TotalTokens:          source.TotalTokens,
		Timestamp:            source.Timestamp,
		Source:               source.Source,
	}
}

// UpsertEventsTx is the transaction-inner upsert shared by incremental sync
// and repair replacement; callers own the transaction boundary and any
// post-commit notification. It returns the mapped entities with insertion-time
// pricing applied and auto-increment ids populated by the database, so the
// post-commit notification can watermark rollups by real row id.
func UpsertEventsTx(tx *gorm.DB, cost CostCalculator, sourceTable string, batch []SourceEvent) ([]entities.UsageEvent, error) {
	out := make([]entities.UsageEvent, 0, len(batch))
	for _, source := range batch {
		event := mapSourceEvent(sourceTable, source)
		costMicro, status, revision := cost.CostForEvent(&event)
		// final/provisional carry an exact amount with cost_available=true so
		// generic rollups include it; pending/unknown carry no micro amount and
		// cost_available=false so the row stays reconcilable. cost_usd keeps the
		// legacy aggregation-compatible projection (zero when unavailable).
		available := status == "final" || status == "provisional"
		costUSD := 0.0
		if available {
			event.CostMicroUSD = &costMicro
			costUSD = float64(costMicro) / 1_000_000
		} else if status == "" {
			status = "pending"
		}
		event.CostUSD = &costUSD
		event.CostAvailable = &available
		event.CostStatus = &status
		if revision != "" {
			event.PricingRevision = &revision
		}

		// Upsert on the unique source_event_id: re-runs of the overlap window
		// converge to identical rows instead of duplicating events. Conflicts
		// update only source-mutable columns; insertion-time pricing columns
		// stay immutable because event cost history is never rewritten.
		result := tx.Clauses(clause.OnConflict{
			Columns:   []clause.Column{{Name: "source_event_id"}},
			DoUpdates: clause.AssignmentColumns(sourceMutableColumns),
		}).Create(&event)
		if result.Error != nil {
			return nil, fmt.Errorf("upsert event source_event_id=%d: %w", source.ID, result.Error)
		}
		out = append(out, event)
	}
	return out, nil
}
