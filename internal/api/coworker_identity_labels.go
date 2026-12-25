package api

import (
	"cpa-usage-keeper/internal/coworkerupstream"
	repodto "cpa-usage-keeper/internal/repository/dto"
	servicedto "cpa-usage-keeper/internal/service/dto"
)

// coworkerComparisonRows relabels identity-keyed comparison rows for one owner. The
// key is an auth index, so the key and the label both become the owner's source
// pseudonym, the same label the event and session panels show.
func coworkerComparisonRows(pseudonyms *coworkerupstream.Pseudonymizer, owner string, items map[string]*repodto.UsageComparisonItemRecord) map[string]*repodto.UsageComparisonItemRecord {
	result := make(map[string]*repodto.UsageComparisonItemRecord, len(items))
	for _, item := range items {
		if item == nil {
			continue
		}
		label := pseudonyms.Source(owner, item.Key)
		row := *item
		row.Key, row.Label = label, label
		result[label] = &row
	}
	return result
}

// coworkerCompositionItems relabels identity-keyed analysis compositions for one owner.
func coworkerCompositionItems(pseudonyms *coworkerupstream.Pseudonymizer, owner string, items []servicedto.AnalysisCompositionItem) []servicedto.AnalysisCompositionItem {
	result := make([]servicedto.AnalysisCompositionItem, len(items))
	for index, item := range items {
		label := pseudonyms.Source(owner, item.Key)
		item.Key, item.Label = label, label
		result[index] = item
	}
	return result
}

// coworkerSessionID keys the session id that Admin derives from owner and root session,
// so the id cannot be recomputed from the root session id alone.
func coworkerSessionID(pseudonyms *coworkerupstream.Pseudonymizer, owner, rootSessionID string) string {
	return pseudonyms.Label("session", owner+"\x00"+rootSessionID)
}

// coworkerSessionSourceType applies the connected-accounts provider allowlist to a session source type.
func coworkerSessionSourceType(pseudonyms *coworkerupstream.Pseudonymizer, sourceType string) string {
	if sourceType == "" {
		return ""
	}
	return safeQuotaOnlyProvider(sourceType, pseudonyms)
}
