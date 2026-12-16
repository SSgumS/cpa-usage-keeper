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
	if db != nil && db.Migrator().HasTable("usage_events") {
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

// localPairs reads usage_events in one GROUP BY pass. Any pending or provisional
// row lifts its pair ahead of the rest; within each group the pair with the
// highest event id leads, with provider and model as stable tie-breakers.
func localPairs(ctx context.Context, db *gorm.DB) ([]localPairRow, error) {
	var rows []localPairRow
	err := db.WithContext(ctx).Table("usage_events").
		Select("provider, model, "+
			"MAX(CASE WHEN COALESCE(cost_status, '') IN (?, ?) THEN 1 ELSE 0 END) AS pending, "+
			"MAX(id) AS last_id",
			CostStatusPending, CostStatusProvisional).
		Where("model <> ''").
		Group("provider, model").
		Order("pending DESC, last_id DESC, provider ASC, model ASC").
		Scan(&rows).Error
	if err != nil {
		return nil, err
	}
	return rows, nil
}
