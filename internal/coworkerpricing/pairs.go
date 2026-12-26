package coworkerpricing

import (
	"context"
	"strings"

	"cpa-usage-keeper/internal/coworkerupstream"
	"github.com/sirupsen/logrus"
	"gorm.io/gorm"
)

// LocalPairs returns the (requested, backend) name pairs to quote from local coworker state plus an
// optional Main pair source. Pairs with any pending/provisional row come first so every
// reconcilable row is quoted even while Main is down, then the remaining local pairs, each group
// ordered by most recently seen event; the optional Main source is unioned with dedupe and its error
// is logged and ignored. (ref: DL-005)
func LocalPairs(ctx context.Context, db *gorm.DB, mainPairs func(context.Context) ([]coworkerupstream.EffectiveBackendPair, error)) ([]coworkerupstream.EffectiveBackendPair, error) {
	seen := make(map[coworkerupstream.EffectiveBackendPair]struct{})
	out := make([]coworkerupstream.EffectiveBackendPair, 0)
	add := func(pair coworkerupstream.EffectiveBackendPair) {
		pair.Model, pair.BackendModel = strings.TrimSpace(pair.Model), strings.TrimSpace(pair.BackendModel)
		if pair.Model == "" {
			return
		}
		if _, exists := seen[pair]; exists {
			return
		}
		seen[pair] = struct{}{}
		out = append(out, pair)
	}
	if db != nil && db.Migrator().HasTable(currentEventTable) {
		local, err := localPairs(ctx, db)
		if err != nil {
			return nil, err
		}
		for _, pair := range local {
			add(coworkerupstream.EffectiveBackendPair{Model: pair.Model, BackendModel: pair.Backend})
		}
	}
	if mainPairs != nil {
		resolved, err := mainPairs(ctx)
		if err != nil {
			logrus.WithError(err).Warn("main pricing pair source unavailable; using local pairs only")
		} else {
			for _, pair := range resolved {
				add(pair)
			}
		}
	}
	return out, nil
}

type localPairRow struct {
	Model   string
	Backend string
	Pending int64
	LastID  int64
}

// localPairs groups both local event tables by requested name (see requestedName) and backend model.
// Any pending or provisional row lifts its pair ahead of the rest. Within each group names with a current event
// come before names that only the archive holds, because archived ids can be higher
// after a first copy; then the name with the highest event id leads, with the
// name as the stable tie-breaker.
func localPairs(ctx context.Context, db *gorm.DB) ([]localPairRow, error) {
	var rows []localPairRow
	err := db.WithContext(ctx).Raw(`SELECT name AS model, backend, MAX(pending) AS pending, MAX(is_current) AS is_current, MAX(last_id) AS last_id
		FROM (
			SELECT COALESCE(NULLIF(TRIM(model_alias), ''), model) AS name, TRIM(model) AS backend, 1 AS is_current, MAX(id) AS last_id,
				MAX(CASE WHEN COALESCE(cost_status, '') IN @open THEN 1 ELSE 0 END) AS pending
			FROM usage_events GROUP BY name, backend
			UNION ALL
			SELECT COALESCE(NULLIF(TRIM(model_alias), ''), model) AS name, TRIM(model) AS backend, 0, MAX(id),
				MAX(CASE WHEN COALESCE(cost_status, '') IN @open THEN 1 ELSE 0 END)
			FROM usage_events_archive GROUP BY name, backend
		)
		WHERE name <> ''
		GROUP BY name, backend
		ORDER BY pending DESC, is_current DESC, last_id DESC, name ASC, backend ASC`,
		map[string]any{"open": []string{CostStatusPending, CostStatusProvisional}}).
		Scan(&rows).Error
	if err != nil {
		return nil, err
	}
	return rows, nil
}
