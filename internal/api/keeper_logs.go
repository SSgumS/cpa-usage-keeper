package api

import (
	"errors"
	"net/http"
	"strconv"

	"cpa-usage-keeper/internal/logging"
	"github.com/gin-gonic/gin"
)

const (
	keeperLogsDefaultLimit = 200
	keeperLogsMaxLimit     = 500
)

// registerKeeperLogsRoute serves the keeper's own log to the admin of a coworker install.
// It never logs, so a polling client cannot make the log grow by reading it.
func registerKeeperLogsRoute(router gin.IRoutes, reader *logging.Reader) {
	router.GET("/keeper-logs", func(c *gin.Context) {
		setNoStoreHeaders(c)
		query := logging.Query{Before: c.Query("before"), After: c.Query("after"), Level: c.Query("level"), Limit: keeperLogsDefaultLimit}
		if value := c.Query("limit"); value != "" {
			limit, err := strconv.Atoi(value)
			if err != nil || limit <= 0 {
				c.JSON(http.StatusBadRequest, gin.H{"error": "invalid limit"})
				return
			}
			query.Limit = min(limit, keeperLogsMaxLimit)
		}
		if query.Level != "" && query.Level != "warn" && query.Level != "error" || query.Before != "" && query.After != "" {
			c.JSON(http.StatusBadRequest, gin.H{"error": "invalid query"})
			return
		}
		page, err := reader.Read(query)
		switch {
		case errors.Is(err, logging.ErrBadPosition):
			c.JSON(http.StatusBadRequest, gin.H{"error": err.Error()})
		case err != nil:
			c.JSON(http.StatusServiceUnavailable, gin.H{"error": logging.ErrUnavailable.Error(), "code": "keeper_logs_unavailable"})
		default:
			c.JSON(http.StatusOK, page)
		}
	})
}
