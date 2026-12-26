package coworkerpricing

import (
	"context"

	"cpa-usage-keeper/internal/coworkerupstream"
	"github.com/sirupsen/logrus"
	"gorm.io/gorm"
)

// LocalPairs returns the requested model names to quote, with an empty provider, from local
// coworker state plus an optional Main pair source. Names with any pending/provisional
// row come first so every reconcilable row is quoted even while Main is down,
// then the remaining local names, each group ordered by most recently seen
// event; the optional Main source is unioned with dedupe and its error is
// logged and ignored. (ref: DL-005)
func LocalPairs(ctx context.Context, db *gorm.DB, mainPairs func(context.Context) ([]coworkerupstream.EffectivePair, error)) ([]coworkerupstream.EffectivePair, error) {
	seen := make(map[string]struct{})
	out := make([]coworkerupstream.EffectivePair, 0)
	// credit-manager chooses a rule by name and settles with an empty provider, so none is sent.
	add := func(model string) {
		if model == "" {
			return
		}
		if _, exists := seen[model]; exists {
			return
		}
		seen[model] = struct{}{}
		out = append(out, coworkerupstream.EffectivePair{Model: model})
	}
	if db != nil && db.Migrator().HasTable(currentEventTable) {
		local, err := localPairs(ctx, db)
		if err != nil {
			return nil, err
		}
		for _, pair := range local {
			add(pair.Model)
		}
	}
	if mainPairs != nil {
		resolved, err := mainPairs(ctx)
		if err != nil {
			logrus.WithError(err).Warn("main pricing pair source unavailable; using local pairs only")
		} else {
			for _, pair := range resolved {
				add(pair.Model)
			}
		}
	}
	return out, nil
}

type localPairRow struct {
	Model   string
	Pending int64
	LastID  int64
}

// localPairs groups the requested names (see requestedName) of both local event tables. Any pending
// or provisional row lifts its name ahead of the rest. Within each group names with a current event
// come before names that only the archive holds, because archived ids can be higher
// after a first copy; then the name with the highest event id leads, with the
// name as the stable tie-breaker.
func localPairs(ctx context.Context, db *gorm.DB) ([]localPairRow, error) {
	var rows []localPairRow
	err := db.WithContext(ctx).Raw(`SELECT name AS model, MAX(pending) AS pending, MAX(is_current) AS is_current, MAX(last_id) AS last_id
		FROM (
			SELECT COALESCE(NULLIF(TRIM(model_alias), ''), model) AS name, 1 AS is_current, MAX(id) AS last_id,
				MAX(CASE WHEN COALESCE(cost_status, '') IN @open THEN 1 ELSE 0 END) AS pending
			FROM usage_events GROUP BY name
			UNION ALL
			SELECT COALESCE(NULLIF(TRIM(model_alias), ''), model) AS name, 0, MAX(id),
				MAX(CASE WHEN COALESCE(cost_status, '') IN @open THEN 1 ELSE 0 END)
			FROM usage_events_archive GROUP BY name
		)
		WHERE name <> ''
		GROUP BY name
		ORDER BY pending DESC, is_current DESC, last_id DESC, name ASC`,
		map[string]any{"open": []string{CostStatusPending, CostStatusProvisional}}).
		Scan(&rows).Error
	if err != nil {
		return nil, err
	}
	return rows, nil
}
