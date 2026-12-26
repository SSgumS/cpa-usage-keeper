package coworkerpricing

import (
	"strings"

	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/service/tokenprocessor"
)

// The stamp in usage_events.pricing_revision says which formula wrote a row. A row without the
// prefix is corrected once, so a formula change that needs another correction needs a new prefix.
const billedRevisionPrefix = "billed-v1"

func billedRevision(revision string) string { return billedRevisionPrefix + ":" + revision }

// keptRevision marks a row whose old amount was kept because the current rules cannot price it.
func keptRevision(revision string) string { return billedRevisionPrefix + "-kept:" + revision }

// requestedName is the model the client asked for, which credit-manager prices. The trim set
// matches SQLite TRIM, so the names asked for and the names looked up are the same strings.
func requestedName(event *entities.UsageEvent) string {
	if event.ModelAlias != nil {
		if alias := strings.Trim(*event.ModelAlias, " "); alias != "" {
			return alias
		}
	}
	return event.Model
}

// rawUsageOf rebuilds the host counters credit-manager billed from a stored event by undoing the
// ingest normalization of the handler that tokenprocessor picks for it.
func rawUsageOf(event *entities.UsageEvent) tokenUsage {
	usage := tokenUsage{
		input:         event.InputTokens,
		output:        event.OutputTokens,
		cached:        event.CachedTokens,
		cacheRead:     event.CacheReadTokens,
		cacheCreation: event.CacheCreationTokens,
	}
	resolution, err := tokenprocessor.ResolveIdentity(event.ExecutorType, event.Provider)
	if err != nil {
		// Only a broken static registry fails here, and ingest then fails too.
		return usage
	}
	switch resolution.HandlerID() {
	case tokenprocessor.HandlerClaude:
		// A smaller input means ingest could not add the cache counters.
		if added := saturatingAdd(usage.cacheRead, usage.cacheCreation); usage.input >= added {
			usage.input -= added
		}
		// The host reports creation as cached when nothing was read.
		usage.cached = usage.cacheRead
		if usage.cacheRead == 0 {
			usage.cached = usage.cacheCreation
		}
	case tokenprocessor.HandlerGemini:
		if usage.output >= event.ReasoningTokens {
			usage.output -= event.ReasoningTokens
		}
	}
	return usage
}
