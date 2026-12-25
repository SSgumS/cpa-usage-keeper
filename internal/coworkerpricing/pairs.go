package coworkerpricing

import (
	"context"

	"cpa-usage-keeper/internal/coworkerupstream"
	"github.com/sirupsen/logrus"
	"gorm.io/gorm"
)

// LocalPairs returns the provider/model pairs to quote from local coworker
// state plus an optional Main pair source. Pairs with any pending/provisional
// row come first so every reconcilable row is quoted even while Main is down,
// then the remaining local pairs, each group ordered by most recently seen
// event; the optional Main source is unioned with dedupe and its error is
// logged and ignored. (ref: DL-005)
func LocalPairs(ctx context.Context, db *gorm.DB, mainPairs func(context.Context) ([]coworkerupstream.EffectivePair, error)) ([]coworkerupstream.EffectivePair, error) {
	seen := make(map[string]struct{})
	out := make([]coworkerupstream.EffectivePair, 0)
	add := func(provider, model string) {
		if model == "" {
			return
		}
		key := provider + "\x00" + model
		if _, exists := seen[key]; exists {
			return
		}
		seen[key] = struct{}{}
		out = append(out, coworkerupstream.EffectivePair{Provider: provider, Model: model})
	}
	if db != nil && db.Migrator().HasTable(currentEventTable) {
		local, err := localPairs(ctx, db)
		if err != nil {
			return nil, err
		}
		for _, pair := range local {
			add(pair.Provider, pair.Model)
		}
	}
	if mainPairs != nil {
		resolved, err := mainPairs(ctx)
		if err != nil {
			logrus.WithError(err).Warn("main pricing pair source unavailable; using local pairs only")
		} else {
			for _, pair := range resolved {
				add(pair.Provider, pair.Model)
			}
		}
	}
	return out, nil
}

type localPairRow struct {
	Provider string
	Model    string
	Pending  int64
	LastID   int64
}

// localPairs groups the pairs of both local event tables. Any pending or provisional
// row lifts its pair ahead of the rest. Within each group pairs with a current event
// come before pairs that only the archive holds, because archived ids can be higher
// after a first copy; then the pair with the highest event id leads, with provider
// and model as stable tie-breakers.
func localPairs(ctx context.Context, db *gorm.DB) ([]localPairRow, error) {
	var rows []localPairRow
	err := db.WithContext(ctx).Raw(`SELECT provider, model, MAX(pending) AS pending, MAX(is_current) AS is_current, MAX(last_id) AS last_id
		FROM (
			SELECT provider, model, 1 AS is_current, MAX(id) AS last_id,
				MAX(CASE WHEN COALESCE(cost_status, '') IN @open THEN 1 ELSE 0 END) AS pending
			FROM usage_events WHERE model <> '' GROUP BY provider, model
			UNION ALL
			SELECT provider, model, 0, MAX(id),
				MAX(CASE WHEN COALESCE(cost_status, '') IN @open THEN 1 ELSE 0 END)
			FROM usage_events_archive WHERE model <> '' GROUP BY provider, model
		)
		GROUP BY provider, model
		ORDER BY pending DESC, is_current DESC, last_id DESC, provider ASC, model ASC`,
		map[string]any{"open": []string{CostStatusPending, CostStatusProvisional}}).
		Scan(&rows).Error
	if err != nil {
		return nil, err
	}
	return rows, nil
}
