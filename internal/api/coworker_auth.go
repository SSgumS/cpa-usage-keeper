package api

import (
	"net/http"
	"strings"
	"sync"
	"time"

	"cpa-usage-keeper/internal/auth"
	"github.com/gin-gonic/gin"
)

// coworkerKeyStore holds user keys in bounded server memory with TTL — never
// SQLite, backups, browser storage, cookies, URLs, logs, or traces. Restart
// simply ends the convenience, never correctness: revalidation re-checks the
// upstream key anyway.
// (ref: DL-004)
type coworkerKeyStore struct {
	mu      sync.Mutex
	entries map[string]coworkerKeyEntry
	maxSize int
	ttl     time.Duration
	now     func() time.Time
}

type coworkerKeyEntry struct {
	key          string
	kid          string
	principal    string
	expiresAt    time.Time
	lastValidate time.Time
}

func newCoworkerKeyStore(maxSize int, ttl time.Duration) *coworkerKeyStore {
	if maxSize <= 0 {
		maxSize = 1024
	}
	return &coworkerKeyStore{entries: make(map[string]coworkerKeyEntry), maxSize: maxSize, ttl: ttl, now: time.Now}
}

func (s *coworkerKeyStore) put(sessionToken, key, kid, principal string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	// Bounded memory: evict expired entries first, then the oldest, so a flood
	// of logins cannot grow the store without limit.
	now := s.now()
	for token, entry := range s.entries {
		if now.After(entry.expiresAt) {
			delete(s.entries, token)
		}
	}
	if len(s.entries) >= s.maxSize {
		var oldestToken string
		var oldest time.Time
		for token, entry := range s.entries {
			if oldestToken == "" || entry.expiresAt.Before(oldest) {
				oldestToken, oldest = token, entry.expiresAt
			}
		}
		delete(s.entries, oldestToken)
	}
	s.entries[sessionToken] = coworkerKeyEntry{key: key, kid: kid, principal: principal, expiresAt: now.Add(s.ttl), lastValidate: now}
}

func (s *coworkerKeyStore) get(sessionToken string) (coworkerKeyEntry, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	entry, ok := s.entries[sessionToken]
	if !ok || s.now().After(entry.expiresAt) {
		delete(s.entries, sessionToken)
		return coworkerKeyEntry{}, false
	}
	return entry, true
}

// putValidated refreshes only the validation timestamp; the key material
// itself never changes underneath an active session.
func (s *coworkerKeyStore) putValidated(sessionToken string, entry coworkerKeyEntry) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if _, ok := s.entries[sessionToken]; ok {
		s.entries[sessionToken] = entry
	}
}

func (s *coworkerKeyStore) delete(sessionToken string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	delete(s.entries, sessionToken)
}

// parseCoworkerKey extracts the kid from tk-<kid>-<secret>; malformed keys
// never reach upstream.
// (ref: DL-004)
func parseCoworkerKey(raw string) (kid, secret string, ok bool) {
	raw = strings.TrimSpace(raw)
	if !strings.HasPrefix(raw, "tk-") {
		return "", "", false
	}
	rest := strings.TrimPrefix(raw, "tk-")
	sep := strings.IndexByte(rest, '-')
	if sep <= 0 || sep == len(rest)-1 {
		return "", "", false
	}
	return rest[:sep], rest[sep+1:], true
}

// coworkerLogin validates tk-<kid>-<secret> through credit-manager and issues
// a random HttpOnly+SameSite=Strict cookie session bound to cmk:<kid>. Secure
// follows the request scheme, matching the incumbent Keeper's cookie behavior.
// A valid key with zero usage or zero balance is accepted; validity is an
// upstream decision, never a local inference.
func (h *authHandler) coworkerLogin(c *gin.Context) {
	if h == nil || !h.config.Enabled {
		c.Status(http.StatusNoContent)
		return
	}
	if h.sessions == nil || h.coworkerUpstream == nil || h.coworkerKeys == nil {
		writeInternalError(c, "coworker authentication is not configured", nil)
		return
	}
	clientKey := loginClientKey(c)
	if !h.allowLoginAttempt(c, clientKey) {
		return
	}
	var request struct {
		Key string `json:"key"`
	}
	if err := c.ShouldBindJSON(&request); err != nil {
		c.JSON(http.StatusUnauthorized, gin.H{"error": "invalid credentials"})
		return
	}
	kid, _, ok := parseCoworkerKey(request.Key)
	if !ok {
		c.JSON(http.StatusUnauthorized, gin.H{"error": "invalid credentials"})
		return
	}
	validation, err := h.coworkerUpstream.RevalidateKey(c.Request.Context(), request.Key)
	if err != nil || !validation.Valid {
		c.JSON(http.StatusUnauthorized, gin.H{"error": "invalid credentials"})
		return
	}
	h.loginAttempts.Reset(clientKey)

	// History stays with the original key identity: a replacement key (new
	// kid) is a new principal (cmk:<kid>) and does not inherit the prior
	// key's events — deliberate spec decision, not a gap.
	principal := "cmk:" + kid
	token, expiresAt, err := h.sessions.CreateCoworkerWithSourceAndMetadata(kid, principal, auth.SessionSourceStandard, sessionClientMetadata(c))
	if err != nil {
		writeInternalError(c, "create coworker session failed", err)
		return
	}
	h.coworkerKeys.put(token, request.Key, kid, principal)

	// Match incumbent cookie transport: HTTPS marks the cookie Secure, while
	// SameSite=Strict continues to prevent cross-site sends on plain HTTP.
	cookie := sessionCookie(h.config.BasePath, sessionCookieKindStandard, h.config.standardCookieName())
	cookie.Secure = c.Request.TLS != nil || c.GetHeader("X-Forwarded-Proto") == "https"
	cookie.SameSite = http.SameSiteStrictMode
	cookie.HttpOnly = true
	cookie.Value = token
	cookie.Expires = expiresAt
	cookie.MaxAge = int(time.Until(expiresAt).Seconds())
	http.SetCookie(c.Writer, cookie)
	c.JSON(http.StatusOK, gin.H{"authenticated": true, "role": string(auth.RoleCoworker)})
}

// coworkerMiddleware guards every coworker read. Revalidation happens at most
// every 60 seconds per session; expiry deletes the session with 401, and an
// upstream failure after validity has lapsed returns 503 — availability of
// upstream revocation proof matters more than serving stale authorization.
func (h *authHandler) coworkerMiddleware() gin.HandlerFunc {
	return func(c *gin.Context) {
		token := resolveCoworkerSessionToken(c, h.config.standardCookieName())
		session, ok := h.sessions.Get(token)
		if !ok || session.Role != auth.RoleCoworker {
			// Invalid or empty roles never elevate; coworker paths require the
			// exact coworker role and nothing else.
			c.AbortWithStatusJSON(http.StatusUnauthorized, gin.H{"error": "authentication required"})
			return
		}
		entry, ok := h.coworkerKeys.get(token)
		if !ok {
			h.sessions.Delete(token)
			c.AbortWithStatusJSON(http.StatusUnauthorized, gin.H{"error": "session expired"})
			return
		}
		if time.Since(entry.lastValidate) >= h.coworkerRevalidateInterval {
			validation, err := h.coworkerUpstream.RevalidateKey(c.Request.Context(), entry.key)
			switch {
			case err == nil && validation.Valid:
				entry.lastValidate = time.Now()
				h.coworkerKeys.putValidated(token, entry)
			case err == nil && !validation.Valid:
				// Revoked upstream: delete the session immediately.
				h.coworkerKeys.delete(token)
				h.sessions.Delete(token)
				c.AbortWithStatusJSON(http.StatusUnauthorized, gin.H{"error": "key revoked"})
				return
			default:
				// Upstream failure after validity lapsed: 503, never silent pass.
				c.AbortWithStatusJSON(http.StatusServiceUnavailable, gin.H{"error": "key revalidation unavailable"})
				return
			}
		}
		c.Set("coworker.session", session)
		c.Set("coworker.principal", entry.principal)
		// 个人额度处理器按会话密钥实时代理；密钥只经 context 传递，绝不进日志。
		c.Set("coworker.key_entry", entry)
		c.Next()
	}
}

func resolveCoworkerSessionToken(c *gin.Context, stdName string) string {
	resolved := resolveSessionToken(c, stdName)
	return resolved.Token
}
