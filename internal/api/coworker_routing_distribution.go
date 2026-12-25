package api

import (
	"net/http"
	"sort"
	"time"

	"cpa-usage-keeper/internal/repository"
	"cpa-usage-keeper/internal/timeutil"
	"github.com/gin-gonic/gin"
	"gorm.io/gorm"
)

const routingDistributionWindowDays = 7

type routingDistributionBackend struct {
	Provider string  `json:"provider"`
	Model    string  `json:"model"`
	Requests int64   `json:"requests"`
	Share    float64 `json:"share"`
}

type routingDistributionTier struct {
	Alias    string                       `json:"alias"`
	Requests int64                        `json:"requests"`
	Backends []routingDistributionBackend `json:"backends"`
}

type routingDistributionResponse struct {
	WindowDays int                       `json:"window_days"`
	From       string                    `json:"from"`
	To         string                    `json:"to"`
	Tiers      []routingDistributionTier `json:"tiers"`
}

// coworkerRoutingDistribution serves where the session owner's own requests
// went. Pool-wide usage never reaches a coworker. (ref: DL-007)
func coworkerRoutingDistribution(db *gorm.DB, cache *ConnectedAccountsCache) gin.HandlerFunc {
	return func(c *gin.Context) {
		owner, ok := coworkerOwnerFromContext(c.Request.Context())
		if !ok {
			c.JSON(http.StatusUnauthorized, gin.H{"error": "ownership unresolved"})
			return
		}
		end := timeutil.NormalizeStorageTime(time.Now())
		start := end.Add(-routingDistributionWindowDays * 24 * time.Hour)
		rows, err := repository.CountUsageEventRoutingDistribution(db, owner, connectedTierAliases, start, end)
		if err != nil {
			writeInternalError(c, "load routing distribution failed", err)
			return
		}
		c.JSON(http.StatusOK, routingDistributionResponse{
			WindowDays: routingDistributionWindowDays,
			From:       timeutil.FormatStorageTime(start),
			To:         timeutil.FormatStorageTime(end),
			Tiers:      buildRoutingDistributionTiers(rows, cache.currentInventory().snapshot),
		})
	}
}

// buildRoutingDistributionTiers replaces credential indices with inventory
// provider labels and merges the rows that then share a provider and model.
func buildRoutingDistributionTiers(rows []repository.UsageRoutingRow, snapshot *connectedInventorySnapshot) []routingDistributionTier {
	providers := make(map[string]string)
	var indices []string
	if snapshot != nil {
		for _, entry := range snapshot.entries {
			if entry.AuthIndex == "" {
				continue
			}
			indices = append(indices, entry.AuthIndex)
			// An index shared by two providers cannot name either of them.
			if known, seen := providers[entry.AuthIndex]; seen && known != entry.Provider {
				providers[entry.AuthIndex] = ""
				continue
			}
			providers[entry.AuthIndex] = entry.Provider
		}
	}
	for _, row := range rows {
		indices = append(indices, row.AuthIndex)
	}
	guard := snapshotModelGuard(snapshot).with(indices)

	counts := make(map[string]map[routedTargetKey]int64)
	for _, row := range rows {
		key := routedTargetKey{provider: providers[row.AuthIndex], model: guard.safeModel(row.Model)}
		if counts[row.Alias] == nil {
			counts[row.Alias] = make(map[routedTargetKey]int64)
		}
		counts[row.Alias][key] += row.Requests
	}

	tiers := make([]routingDistributionTier, 0, len(connectedTierAliases))
	for _, alias := range connectedTierAliases {
		tier := routingDistributionTier{Alias: alias, Backends: []routingDistributionBackend{}}
		for key, requests := range counts[alias] {
			tier.Requests += requests
			tier.Backends = append(tier.Backends, routingDistributionBackend{Provider: key.provider, Model: key.model, Requests: requests})
		}
		for i := range tier.Backends {
			tier.Backends[i].Share = float64(tier.Backends[i].Requests) / float64(tier.Requests)
		}
		sort.Slice(tier.Backends, func(i, j int) bool {
			left, right := tier.Backends[i], tier.Backends[j]
			if left.Requests != right.Requests {
				return left.Requests > right.Requests
			}
			if left.Provider != right.Provider {
				return left.Provider < right.Provider
			}
			return left.Model < right.Model
		})
		tiers = append(tiers, tier)
	}
	return tiers
}

// snapshotModelGuard is the guard built from the snapshot's inventory.
func snapshotModelGuard(snapshot *connectedInventorySnapshot) connectedModelGuard {
	if snapshot == nil {
		return connectedModelGuard{}
	}
	return snapshot.modelGuard
}
