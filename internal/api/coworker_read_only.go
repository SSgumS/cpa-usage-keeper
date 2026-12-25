package api

import (
	"net/http"
	"strings"

	"github.com/gin-gonic/gin"
)

type readOnlyMirrorError struct {
	Error string `json:"error"`
	Code  string `json:"code"`
}

var errReadOnlyMirror = readOnlyMirrorError{Error: "this instance shows the main keeper read-only", Code: "read_only_mirror"}

// coworkerReadOnlyAllowedWrites are the only non-GET admin routes live on a
// coworker install. Each changes local state that no sync round rewrites, or
// changes Credit Manager, the price source for this instance.
var coworkerReadOnlyAllowedWrites = []string{
	"POST /quota/cache",
	"PATCH /auth/sessions/:id",
	"DELETE /auth/sessions/:id",
	"POST /pricing/rules",
	"POST /pricing/rules/enabled",
	"POST /pricing/rules/delete",
}

// coworkerReadOnlyRefusedReads are GET routes that call a provider through CPA,
// or that need a download token no refused route can issue.
var coworkerReadOnlyRefusedReads = []string{
	"GET /quota/reset-credits/:auth_index",
	"GET /quota/claude-reset-grants/:auth_index",
	"GET /usage/events/:id/request-log/download-file",
}

// coworkerReadOnlyMiddleware refuses every admin write by default, so a new
// upstream write route is blocked until someone adds it to the allow list.
func coworkerReadOnlyMiddleware(basePath string) gin.HandlerFunc {
	allowedWrites := make(map[string]bool, len(coworkerReadOnlyAllowedWrites))
	for _, route := range coworkerReadOnlyAllowedWrites {
		allowedWrites[prefixedAPIRoute(basePath, route)] = true
	}
	refusedReads := make(map[string]bool, len(coworkerReadOnlyRefusedReads))
	for _, route := range coworkerReadOnlyRefusedReads {
		refusedReads[prefixedAPIRoute(basePath, route)] = true
	}
	return func(c *gin.Context) {
		route := c.Request.Method + " " + c.FullPath()
		if c.Request.Method == http.MethodGet || c.Request.Method == http.MethodHead {
			if !refusedReads[route] {
				c.Next()
				return
			}
		} else if allowedWrites[route] {
			c.Next()
			return
		}
		c.AbortWithStatusJSON(http.StatusForbidden, errReadOnlyMirror)
	}
}

func prefixedAPIRoute(basePath, route string) string {
	method, path, _ := strings.Cut(route, " ")
	return method + " " + basePath + "/api/v1" + path
}
