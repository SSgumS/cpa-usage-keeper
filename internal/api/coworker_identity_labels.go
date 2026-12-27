package api

import (
	"strings"

	"cpa-usage-keeper/internal/coworkerupstream"
	repodto "cpa-usage-keeper/internal/repository/dto"
	servicedto "cpa-usage-keeper/internal/service/dto"
)

// coworkerAccountKey is the row key of one account for one owner. Names can repeat
// while accounts are unnamed and are short enough to be masked alike, so rows are
// keyed by the filter token. An empty auth index keeps the shared label.
func coworkerAccountKey(pseudonyms *coworkerupstream.Pseudonymizer, owner, authIndex string) string {
	if strings.TrimSpace(authIndex) == "" {
		return coworkerupstream.UnattributedLabel
	}
	return pseudonyms.FilterToken(owner, authIndex)
}

// coworkerComparisonRows relabels identity-keyed comparison rows for one owner. The
// key is an auth index, so it becomes the owner's token and the label becomes the
// account name the event and session panels show.
func coworkerComparisonRows(pseudonyms *coworkerupstream.Pseudonymizer, names *CoworkerAccountNames, owner string, items map[string]*repodto.UsageComparisonItemRecord) map[string]*repodto.UsageComparisonItemRecord {
	result := make(map[string]*repodto.UsageComparisonItemRecord, len(items))
	for _, item := range items {
		if item == nil {
			continue
		}
		row := *item
		row.Key, row.Label = coworkerAccountKey(pseudonyms, owner, item.Key), names.Name(item.Key)
		result[row.Key] = &row
	}
	return result
}

// coworkerCompositionItems relabels identity-keyed analysis compositions for one owner.
func coworkerCompositionItems(pseudonyms *coworkerupstream.Pseudonymizer, names *CoworkerAccountNames, owner string, items []servicedto.AnalysisCompositionItem) []servicedto.AnalysisCompositionItem {
	result := make([]servicedto.AnalysisCompositionItem, len(items))
	for index, item := range items {
		item.Key, item.Label = coworkerAccountKey(pseudonyms, owner, item.Key), names.Name(item.Key)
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
