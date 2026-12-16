package api

import (
	"net/http"
	"strings"
	"sync"
	"time"

	"cpa-usage-keeper/internal/auth"
	"cpa-usage-keeper/internal/coworkerauth"
	"github.com/gin-gonic/gin"
	"github.com/sirupsen/logrus"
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
	createdAt    time.Time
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
	s.entries[sessionToken] = coworkerKeyEntry{key: key, kid: kid, principal: principal, expiresAt: now.Add(s.ttl), lastValidate: now, createdAt: now}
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

// deleteByKID removes every in-memory key entry for a kid, optionally only
// those created before a cutoff. The raw key leaves memory with the entry.
// (ref: DL-009)
func (s *coworkerKeyStore) deleteByKID(kid string, createdBefore time.Time) int {
	if s == nil || kid == "" {
		return 0
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	deleted := 0
	for token, entry := range s.entries {
		if entry.kid != kid {
			continue
		}
		if !createdBefore.IsZero() && !entry.createdAt.Before(createdBefore) {
			continue
		}
		delete(s.entries, token)
		deleted++
	}
	return deleted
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
// When upstream is unreachable, a previously online-validated active key may
// log in through the local authority; unknown keys and wrong secrets fail 401.
// (ref: DL-007, DL-009)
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
	switch {
	case err == nil && validation.Valid:
		if h.coworkerAuthority != nil {
			if recordErr := h.coworkerAuthority.RecordOnlineSuccess(c.Request.Context(), kid, request.Key, time.Now()); recordErr != nil {
				logrus.WithError(recordErr).Warn("record coworker offline verifier failed")
			}
		}
	case err == nil && !validation.Valid:
		if h.coworkerAuthority != nil {
			h.coworkerAuthority.RecordOnlineRejection(kid, request.Key, time.Now())
		}
		c.JSON(http.StatusUnauthorized, gin.H{"error": "invalid credentials"})
		return
	default:
		if h.coworkerAuthority == nil || !h.coworkerAuthority.OfflineAuthorize(kid, request.Key, time.Now()) {
			c.JSON(http.StatusUnauthorized, gin.H{"error": "invalid credentials"})
			return
		}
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
// every 60 seconds per session; a revoked key deletes every session for its
// kid with 401, while an upstream outage falls back to the local inventory and
// allows the session unless the inventory affirmatively marks the key inactive.
// (ref: DL-004, DL-009)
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
		if entry.lastValidate.IsZero() {
			entry.lastValidate = entry.createdAt
		}
		if time.Since(entry.lastValidate) >= h.coworkerRevalidateInterval {
			validation, err := h.coworkerUpstream.RevalidateKey(c.Request.Context(), entry.key)
			switch {
			case err == nil && validation.Valid:
				entry.lastValidate = time.Now()
				h.coworkerKeys.putValidated(token, entry)
			case err == nil && !validation.Valid:
				// Revoked upstream: drop every session and verifier for the kid.
				if h.coworkerAuthority != nil {
					if err := h.coworkerAuthority.Revoke(entry.kid, time.Time{}); err != nil {
						logrus.WithError(err).Warn("coworker revocation after upstream rejection incomplete; retry on next inventory refresh")
					}
				} else {
					h.coworkerKeys.delete(token)
					h.sessions.Delete(token)
				}
				c.AbortWithStatusJSON(http.StatusUnauthorized, gin.H{"error": "key revoked"})
				return
			default:
				if h.coworkerAuthority == nil {
					// Upstream failure without local authority: 503, never silent pass.
					c.AbortWithStatusJSON(http.StatusServiceUnavailable, gin.H{"error": "key revalidation unavailable"})
					return
				}
				allowed, authorityErr := h.coworkerAuthority.SessionAllowedWithoutUpstream(entry.kid, time.Now())
				if authorityErr != nil {
					// Unreadable local inventory during an outage is transient: neither allow nor revoke.
					logrus.WithError(authorityErr).Warn("coworker inventory unreadable during upstream outage")
					c.AbortWithStatusJSON(http.StatusServiceUnavailable, gin.H{"error": "key revalidation temporarily unavailable"})
					return
				}
				if !allowed {
					h.coworkerKeys.delete(token)
					h.sessions.Delete(token)
					c.AbortWithStatusJSON(http.StatusUnauthorized, gin.H{"error": "key revoked"})
					return
				}
				entry.lastValidate = time.Now()
				h.coworkerKeys.putValidated(token, entry)
			}
		}
		c.Set("coworker.session", session)
		c.Set("coworker.principal", entry.principal)
		// 个人额度处理器按会话密钥实时代理；密钥只经 context 传递，绝不进日志。
		c.Set("coworker.key_entry", entry)
		c.Next()
	}
}

// setCoworkerAuthority wires the local offline authority at routing assembly;
// nil keeps the online-only path so existing installations stay unchanged.
// (ref: DL-009, DL-021)
func (h *authHandler) setCoworkerAuthority(authority *coworkerauth.Authority) {
	if h == nil {
		return
	}
	h.coworkerAuthority = authority
}

// RevokeCoworkerKID deletes the kid's verifier-backed sessions from both the
// session manager and in-memory key store; the inventory runner callback and
// online rejection paths share it. In-memory revocation always applies; a
// returned error reports a persisted-session delete that still needs retry.
// (ref: DL-009)
func (h *authHandler) RevokeCoworkerKID(kid string, createdBefore time.Time) error {
	if h == nil || kid == "" {
		return nil
	}
	var sessionErr error
	if h.sessions != nil {
		_, sessionErr = h.sessions.DeleteCoworkerSessionsByKID(kid, createdBefore)
	}
	if h.coworkerKeys != nil {
		h.coworkerKeys.deleteByKID(kid, createdBefore)
	}
	return sessionErr
}

func resolveCoworkerSessionToken(c *gin.Context, stdName string) string {
	resolved := resolveSessionToken(c, stdName)
	return resolved.Token
}
