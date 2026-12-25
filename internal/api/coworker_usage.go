package api

import (
	"fmt"
	"net/http"
	"strings"
	"time"

	"cpa-usage-keeper/internal/auth"
	"cpa-usage-keeper/internal/coworkersync"
	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/helper"
	"cpa-usage-keeper/internal/poller"
	"cpa-usage-keeper/internal/service"
	"github.com/gin-gonic/gin"
	"github.com/sirupsen/logrus"
	"gorm.io/gorm"
)

// coworkerCostStatus... values follow DL-001; NULL rows are legacy and derive
// their status from cost_available.
const (
	coworkerCostStatusFinal       = "final"
	coworkerCostStatusProvisional = "provisional"
	coworkerCostStatusUnknown     = "unknown"
	coworkerCostStatusPending     = "pending"

	coworkerSyncStateAwaitingFirstSync = "awaiting_first_sync"
	coworkerSyncStateFresh             = "fresh"
	coworkerSyncStateStale             = "stale"
)

// coworkerResolvedCostStatusSQL derives the four-state status for legacy rows
// whose cost_status column is NULL: available cost was final, everything else
// is honestly unknown. When the additive column is not present yet the
// derivation falls back to cost_available for every row.
func coworkerCostStatusExpression(db *gorm.DB) string {
	if db != nil && db.Migrator().HasColumn("usage_events", "cost_status") {
		return `COALESCE(NULLIF(cost_status, ''), CASE WHEN cost_available THEN 'final' ELSE 'unknown' END)`
	}
	return `CASE WHEN cost_available THEN 'final' ELSE 'unknown' END`
}

// coworkerCreditManagerSource is the exact upstream source namespace; event
// ownership joins always use it with the session-derived principal.
const coworkerCreditManagerSource = "plugin:credit-manager:credit-manager"

// coworkerOwnerFilter derives the ownership predicate from the session
// server-side BEFORE every read. Client-supplied filters can narrow but never
// widen ownership; there is no parameter that changes the owner.
// (ref: DL-008)
func coworkerOwnerFilter(c *gin.Context) (string, bool) {
	principal, _ := c.Get("coworker.principal")
	value, _ := principal.(string)
	if strings.TrimSpace(value) == "" {
		return "", false
	}
	return helper.PluginAPIKeyGroupKey(coworkerCreditManagerSource, value), true
}

func coworkerStorageColumns(db *gorm.DB) string {
	columns := entities.UsageEventStorageColumns
	for _, column := range strings.Split(columns, ",") {
		if strings.TrimSpace(column) == "cost_status" {
			return columns
		}
	}
	if db != nil && db.Migrator().HasColumn("usage_events", "cost_status") {
		return columns + ", cost_status"
	}
	return columns
}

// coworkerEventsScope unions the hot table with the archive so rows moved out
// by retention maintenance never vanish from coworker views. Both tables share
// the same storage columns; ownership filtering applies outside the union, so
// it covers both lanes identically.
func coworkerEventsScope(db *gorm.DB) *gorm.DB {
	columns := coworkerStorageColumns(db)
	union := fmt.Sprintf("(SELECT %s FROM usage_events UNION ALL SELECT %s FROM usage_events_archive) AS usage_events", columns, columns)
	return db.Table(union)
}

// CoworkerSyncStatus is the runtime snapshot of the sync scheduler consumed
// by freshness payloads. It never touches Main SQLite, so serving stays
// independent of source availability.
type CoworkerSyncStatus struct {
	StartedAt          time.Time
	LastAttemptAt      *time.Time
	SourceAvailable    bool
	FirstSyncCompleted bool
	// LastErrorClass, EventErrorClass and Lanes are admin detail; coworker
	// payloads never carry them.
	LastErrorClass  string
	EventErrorClass string
	Lanes           []coworkersync.LaneStatus
}

// coworkerFreshnessPayload embeds real last_success_at plus stale state in
// every data response; honesty about freshness is part of the contract. The
// state machine exposes awaiting_first_sync until any lane has succeeded, fresh
// within SYNC_STALE_AFTER, stale afterwards; stale also turns on as a warning
// when the process has waited past the threshold without any first sync.
func coworkerFreshnessPayload(store *coworkersync.SyncStateStore, staleAfter time.Duration, status CoworkerSyncStatus) gin.H {
	now := time.Now()
	freshness, err := store.Freshness(staleAfter, now)
	if err != nil {
		return gin.H{"sync": gin.H{"error": "freshness unavailable", "stale": true}}
	}
	stale := false
	firstSyncCompleted := false
	for _, lane := range freshness {
		if lane.LastSuccessAt != nil {
			firstSyncCompleted = true
		}
		if lane.Stale {
			stale = true
		}
	}
	state := coworkerSyncStateFresh
	if !firstSyncCompleted {
		state = coworkerSyncStateAwaitingFirstSync
		// 未完成首次同步时，等待超过阈值同样要显示陈旧警告。
		if !status.StartedAt.IsZero() && now.Sub(status.StartedAt) > staleAfter {
			stale = true
		}
	} else if stale {
		state = coworkerSyncStateStale
	}
	payload := gin.H{
		"lanes":            freshness,
		"stale":            stale,
		"state":            state,
		"source_available": status.SourceAvailable,
		"last_attempt_at":  status.LastAttemptAt,
	}
	return gin.H{"sync": payload}
}

// coworkerSyncStatus reads the runtime snapshot; a nil provider reports
// source_available=false with no attempt yet, which the UI renders as
// awaiting first sync.
func coworkerSyncStatus(provider func() CoworkerSyncStatus) CoworkerSyncStatus {
	if provider == nil {
		return CoworkerSyncStatus{}
	}
	return provider()
}

// coworkerAdminSyncView is the sync detail in the admin status of a coworker
// install. It carries error classes only, never raw error text.
type coworkerAdminSyncView struct {
	State           string                        `json:"state"`
	Stale           bool                          `json:"stale"`
	SourceAvailable bool                          `json:"source_available"`
	LastAttemptAt   *time.Time                    `json:"last_attempt_at"`
	LastErrorClass  string                        `json:"last_error_class"`
	Tables          []coworkersync.TableFreshness `json:"tables"`
	Pricing         coworkerAdminPricingView      `json:"pricing"`
}

type coworkerAdminPricingView struct {
	FetchedAt *time.Time `json:"fetched_at"`
	Stale     bool       `json:"stale"`
}

// registerCoworkerAdminStatusRoute serves the admin status of a coworker
// install. running and sync_running describe the sync scheduler, because the
// redis collector never starts here.
func registerCoworkerAdminStatusRoute(router gin.IRoutes, providers *CoworkerProviders, config StatusRouteConfig) {
	router.GET("/status", func(c *gin.Context) {
		now := time.Now()
		status := coworkerSyncStatus(providers.SyncStatus)
		running := !status.StartedAt.IsZero()
		response := buildStatusResponse(poller.Status{
			Running:     running,
			SyncRunning: running && status.SourceAvailable && status.LastErrorClass == "",
		}, config)
		response.ReadOnly = true
		response.CoworkerSync = buildCoworkerAdminSync(providers, status, now)
		c.JSON(http.StatusOK, response)
	})
}

func buildCoworkerAdminSync(providers *CoworkerProviders, status CoworkerSyncStatus, now time.Time) *coworkerAdminSyncView {
	view := &coworkerAdminSyncView{
		SourceAvailable: status.SourceAvailable,
		LastAttemptAt:   status.LastAttemptAt,
		LastErrorClass:  status.LastErrorClass,
		Tables:          []coworkersync.TableFreshness{},
		Pricing:         buildCoworkerAdminPricing(providers, now),
	}
	freshness, err := providers.SyncState.AdminFreshness(providers.SyncStaleAfter, now, status.StartedAt, status.EventErrorClass, status.Lanes)
	if err != nil {
		logrus.WithError(err).Warn("coworker sync freshness unavailable")
		view.State, view.Stale = coworkerSyncStateStale, true
		return view
	}
	view.Tables, view.Stale = freshness.Tables, freshness.Stale
	switch {
	case !freshness.EventsSynced:
		view.State = coworkerSyncStateAwaitingFirstSync
	case freshness.Stale:
		view.State = coworkerSyncStateStale
	default:
		view.State = coworkerSyncStateFresh
	}
	return view
}

// buildCoworkerAdminPricing reports a price list that was never fetched as
// stale, the same rule the cost engine uses.
func buildCoworkerAdminPricing(providers *CoworkerProviders, now time.Time) coworkerAdminPricingView {
	if providers.Pricing == nil {
		return coworkerAdminPricingView{Stale: true}
	}
	snapshot, fresh, err := providers.Pricing.Fresh(now, providers.PricingStaleAfter)
	if err != nil {
		logrus.WithError(err).Warn("coworker price snapshot unavailable")
		return coworkerAdminPricingView{Stale: true}
	}
	view := coworkerAdminPricingView{Stale: !fresh}
	if !snapshot.FetchedAt.IsZero() {
		view.FetchedAt = &snapshot.FetchedAt
	}
	return view
}

// registerCoworkerUsageStatusRoute serves the freshness snapshot plus the
// Admin-matching timezone and the owner's own key label when a local plugin row
// matches the session owner. No other key or identity is ever returned.
func registerCoworkerUsageStatusRoute(router gin.IRoutes, stateStore *coworkersync.SyncStateStore, staleAfter time.Duration, syncStatus func() CoworkerSyncStatus, keys service.CPAAPIKeyProvider) {
	router.GET("/status", func(c *gin.Context) {
		ownerKey, ok := coworkerOwnerFilter(c)
		if !ok {
			c.JSON(http.StatusUnauthorized, gin.H{"error": "ownership unresolved"})
			return
		}
		payload := coworkerFreshnessPayload(stateStore, staleAfter, coworkerSyncStatus(syncStatus))
		payload["timezone"] = time.Local.String()
		label, found, err := coworkerOwnKeyLabel(c, keys, ownerKey)
		if err != nil {
			writeInternalError(c, "load api key label failed", err)
			return
		}
		if found {
			payload["key_label"] = label
		}
		c.JSON(http.StatusOK, payload)
	})
}

// coworkerOwnKeyLabel returns the alias or display name of the single local CPA
// key whose group matches the session owner. Other keys are never inspected for
// output and never returned.
func coworkerOwnKeyLabel(c *gin.Context, keys service.CPAAPIKeyProvider, ownerKey string) (string, bool, error) {
	if keys == nil {
		return "", false, nil
	}
	rows, err := keys.ListCPAAPIKeys(c.Request.Context())
	if err != nil {
		return "", false, err
	}
	for _, row := range rows {
		if row.APIKey != ownerKey {
			continue
		}
		if alias := strings.TrimSpace(row.KeyAlias); alias != "" {
			return alias, true, nil
		}
		return "", false, nil
	}
	return "", false, nil
}

var _ = auth.RoleCoworker // role enforced by middleware; ownership enforced here
