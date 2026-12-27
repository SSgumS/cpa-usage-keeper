package api

import (
	"bytes"
	"context"
	"io"
	"io/fs"
	"net/http"
	"os"
	"path"
	"strconv"
	"strings"
	"time"

	"cpa-usage-keeper/internal/auth"
	"cpa-usage-keeper/internal/coworkerauth"
	"cpa-usage-keeper/internal/coworkerpricing"
	"cpa-usage-keeper/internal/coworkersync"
	"cpa-usage-keeper/internal/coworkerupstream"
	"cpa-usage-keeper/internal/logging"
	"cpa-usage-keeper/internal/poller"
	"cpa-usage-keeper/internal/quota"
	"cpa-usage-keeper/internal/service"
	"cpa-usage-keeper/internal/updatecheck"
	"cpa-usage-keeper/internal/version"
	"github.com/gin-gonic/gin"
	"gorm.io/gorm"
)

const appBasePathPlaceholder = "__APP_BASE_PATH__"

var loopbackTrustedProxyCIDRs = []string{"127.0.0.1/32", "::1/128"}

type StatusProvider interface {
	Status() poller.Status
}

type QuotaProvider interface {
	GetCodexQuotaHistory(context.Context, quota.CodexQuotaHistoryRequest) (quota.CodexQuotaHistoryResponse, error)
	DeleteCodexQuotaHistoryCycle(context.Context, string, int64) error
	SetQuotaCyclePlan(context.Context, string, int64, *string) (quota.QuotaCyclePlan, error)
	GetCachedQuota(context.Context, quota.CacheRequest) (quota.CacheResponse, error)
	Refresh(context.Context, quota.RefreshRequest) (quota.RefreshResponse, error)
	GetRefreshTaskByAuthIndex(context.Context, string) (quota.RefreshTaskResponse, error)
	GetInspectionStatus(context.Context) (quota.InspectionStatus, error)
	StartInspection(context.Context) (quota.InspectionStatus, error)
	GetAutoRefreshSettings(context.Context) (quota.AutoRefreshSettings, error)
	UpdateAutoRefreshSettings(context.Context, quota.AutoRefreshSettings) (quota.AutoRefreshSettings, error)
	GetResetCredits(context.Context, quota.ResetCreditsRequest) (quota.ResetCreditsResponse, error)
	Reset(context.Context, quota.ResetRequest) (quota.ResetResponse, error)
}

type StatusRouteConfig struct {
	RankingEnabled             bool
	CPAPublicURL               string
	CPARequestLogAccessEnabled bool
	CoworkerInstall            bool
}

// CoworkerProviders 聚合 coworker 端点所需的最小依赖，全部服务端注入。
// (ref: DL-001)
type CoworkerProviders struct {
	DB             *gorm.DB
	SyncState      *coworkersync.SyncStateStore
	SyncStaleAfter time.Duration
	Upstream       *coworkerupstream.Client
	// SyncStatus 返回调度器运行状态；缺席时 API 报告 source_available=false
	// 与尚未尝试同步，UI 显示等待首次同步。
	SyncStatus func() CoworkerSyncStatus
	// Pricing is the Credit Manager price snapshot whose age the admin status reports.
	Pricing           *coworkerpricing.SnapshotStore
	PricingStaleAfter time.Duration
	// Authority 是离线会话权威；缺席时保持在线校验路径。
	Authority *coworkerauth.Authority
	// Pseudonyms keys every coworker-visible label and id. Required when Coworker is set.
	Pseudonyms *coworkerupstream.Pseudonymizer
	// AccountNames gives each upstream account the name every coworker sees. Required when Coworker is set.
	AccountNames *CoworkerAccountNames
	// RevalidateInterval 是 coworker 会话最长重新验证间隔，默认 60 秒。
	RevalidateInterval  time.Duration
	AccountsCache       *ConnectedAccountsCache
	AccountsPageSize    int
	AccountsMaxPages    int
	AccountsMaxAccounts int
}

type OptionalProviders struct {
	Ranking                RankingProvider
	CostReadGate           *service.CostReadGate
	Coworker               *CoworkerProviders
	UsageEventsLive        *service.UsageEventsNotifier
	UsageEventsLiveContext context.Context
	UsageEventImport       *service.UsageEventImportService
	UsageIdentity          service.UsageIdentityProvider
	ErrorEvents            service.ErrorEventProvider
	Quota                  QuotaProvider
	CPAAPIKeys             service.CPAAPIKeyProvider
	HideAPIKeyPlaintext    bool
	Credentials            service.CredentialsManagementProvider
	CredentialStatus       service.CredentialStatusProvider
	CredentialPriority     service.CredentialPriorityProvider
	RequestLogs            service.RequestLogProvider
	Models                 service.ModelsFetcher
	Status                 StatusRouteConfig
	// KeeperLogs is served on a coworker install only.
	KeeperLogs *logging.Reader
}

// newRouterEngine 为启动外壳和完整业务路由装配相同的可信代理与异常恢复设置。
func newRouterEngine(authConfig AuthConfig) *gin.Engine {
	router := gin.New()
	trustedProxyCIDRs := append([]string{}, loopbackTrustedProxyCIDRs...)
	trustedProxyCIDRs = append(trustedProxyCIDRs, authConfig.TrustedProxyCIDRs...)
	_ = router.SetTrustedProxies(trustedProxyCIDRs)
	router.RemoteIPHeaders = []string{"X-Forwarded-For"}
	router.Use(logging.NewGinRecovery())
	return router
}

func NewRouter(
	staticFS fs.FS,
	statusProvider StatusProvider,
	usageProvider service.UsageProvider,
	pricingProvider service.PricingProvider,
	authConfig AuthConfig,
	authHandler *authHandler,
	basePath string,
	optionalProviders ...OptionalProviders,
) *gin.Engine {
	router := newRouterEngine(authConfig)

	appGroup := router.Group(basePath)
	registerHealthRoutes(appGroup, readyStartupStatus)

	apiV1 := appGroup.Group("/api/v1")
	registerStartupStatusRoute(apiV1, func() StartupStatus { return readyStartupStatus() })
	apiV1.Use(unauthenticatedLoginRequestLimits(basePath))
	apiV1.Use(requestIntentMiddleware())
	if debugAPIRoutesEnabled() {
		registerPingRoutes(apiV1)
	}

	authGroup := apiV1.Group("/auth")
	if authHandler == nil {
		authHandler = NewAuthHandler(authConfig, nil)
	}
	authHandler.registerRoutes(authGroup)

	var usageIdentityProvider service.UsageIdentityProvider
	var costReadGate *service.CostReadGate
	var usageEventsLive *service.UsageEventsNotifier
	var usageEventsLiveContext context.Context
	var usageEventImport *service.UsageEventImportService
	var errorEventProvider service.ErrorEventProvider
	var quotaProvider QuotaProvider
	var cpaAPIKeyProvider service.CPAAPIKeyProvider
	var hideAPIKeyPlaintext bool
	var credentialsProvider service.CredentialsManagementProvider
	var credentialStatusProvider service.CredentialStatusProvider
	var credentialPriorityProvider service.CredentialPriorityProvider
	var requestLogProvider service.RequestLogProvider
	var modelsProvider service.ModelsFetcher
	var rankingProvider RankingProvider
	var statusConfig StatusRouteConfig
	var keeperLogs *logging.Reader
	if len(optionalProviders) > 0 {
		usageIdentityProvider = optionalProviders[0].UsageIdentity
		costReadGate = optionalProviders[0].CostReadGate
		usageEventsLive = optionalProviders[0].UsageEventsLive
		usageEventsLiveContext = optionalProviders[0].UsageEventsLiveContext
		usageEventImport = optionalProviders[0].UsageEventImport
		errorEventProvider = optionalProviders[0].ErrorEvents
		quotaProvider = optionalProviders[0].Quota
		cpaAPIKeyProvider = optionalProviders[0].CPAAPIKeys
		hideAPIKeyPlaintext = optionalProviders[0].HideAPIKeyPlaintext
		credentialsProvider = optionalProviders[0].Credentials
		credentialStatusProvider = optionalProviders[0].CredentialStatus
		credentialPriorityProvider = optionalProviders[0].CredentialPriority
		requestLogProvider = optionalProviders[0].RequestLogs
		modelsProvider = optionalProviders[0].Models
		rankingProvider = optionalProviders[0].Ranking
		statusConfig = optionalProviders[0].Status
		keeperLogs = optionalProviders[0].KeeperLogs
	}
	authHandler.setCPAAPIKeyProvider(cpaAPIKeyProvider)
	requestLogDownloadTokens := newRequestLogDownloadTokenStore()

	// request-log 预览/下载/token 对 coworker 一律 404：CPA 只按 request_id 后 8
	// 位检索，无法证明 full-ID 所有权；管理员路径行为完全不变。
	// coworker 安装把下载路由放进只读管理组，见下方 adminProtected。
	coworkerInstall := len(optionalProviders) > 0 && optionalProviders[0].Coworker != nil
	if !coworkerInstall {
		requestLogGroup := apiV1.Group("")
		requestLogGroup.Use(coworkerVeilMiddleware(authHandler))
		registerUsageEventRequestLogDownloadTokenRoutes(requestLogGroup, requestLogProvider, requestLogDownloadTokens, statusConfig.CPARequestLogAccessEnabled)
	}

	versionProtected := apiV1.Group("")
	versionProtected.Use(authHandler.roleMiddleware(auth.RoleAdmin, auth.RoleAPIKeyViewer))
	registerVersionRoutes(versionProtected)

	if statusConfig.RankingEnabled && rankingProvider != nil {
		registerRankingRoutes(apiV1.Group("/ranking"), authHandler, rankingProvider)
	}

	adminProtected := apiV1.Group("")
	adminProtected.Use(coworkerVeilMiddleware(authHandler))
	adminProtected.Use(authHandler.adminMiddleware())
	adminProtected.Use(costReadMiddleware(costReadGate, basePath))
	if coworkerInstall {
		adminProtected.Use(coworkerReadOnlyMiddleware(basePath))
		registerUsageEventRequestLogDownloadTokenRoutes(adminProtected, requestLogProvider, requestLogDownloadTokens, statusConfig.CPARequestLogAccessEnabled)
		registerKeeperLogsRoute(adminProtected, keeperLogs)
	}
	if len(optionalProviders) > 0 && optionalProviders[0].Coworker != nil {
		registerCoworkerAdminStatusRoute(adminProtected, optionalProviders[0].Coworker, statusConfig)
	} else {
		registerStatusRoutes(adminProtected, statusProvider, statusConfig)
	}
	registerUpdateRoutes(adminProtected, nil)
	registerUsageOverviewRoute(adminProtected, usageProvider, cpaAPIKeyProvider)
	registerUsageActivityRoute(adminProtected, usageProvider)
	subscriptionQuotaProvider, _ := quotaProvider.(SubscriptionQuotaAnalysisProvider)
	registerUsageAnalysisRoute(adminProtected, usageProvider, cpaAPIKeyProvider, subscriptionQuotaProvider)
	registerUsageEventsRoute(adminProtected, usageProvider, usageIdentityProvider, cpaAPIKeyProvider, requestLogProvider, requestLogDownloadTokens, statusConfig.CPARequestLogAccessEnabled, usageEventsLive != nil)
	registerUsageSessionsRoute(adminProtected, usageProvider, usageIdentityProvider, cpaAPIKeyProvider, usageSessionRelabel{})
	registerUsageEventImportRoute(adminProtected, usageEventImport)
	registerUsageEventsLiveRoute(adminProtected, usageProvider, usageIdentityProvider, cpaAPIKeyProvider, usageEventsLive, costReadGate, authHandler, usageEventsLiveContext)
	registerUsageIdentityRoutes(adminProtected, usageIdentityProvider)
	registerErrorEventRoutes(adminProtected, errorEventProvider)
	registerCredentialManagementRoutes(adminProtected, credentialsProvider)
	registerCredentialStatusRoutes(adminProtected, credentialStatusProvider)
	registerCredentialPriorityRoutes(adminProtected, credentialPriorityProvider)
	registerAuthSessionManagementRoutes(adminProtected, authHandler)
	registerCPAAPIKeyRoutes(adminProtected, cpaAPIKeyProvider, usageProvider, hideAPIKeyPlaintext)
	// coworker 安装的定价写必须代理到 credit-manager，绝不本地落库；缺 upstream
	// 时写路由以 503 显式拒绝，因为本地与上游分叉会让 revision 漂移。
	var pricingWriteUpstream PricingWriteProxy
	if len(optionalProviders) > 0 && optionalProviders[0].Coworker != nil && optionalProviders[0].Coworker.Upstream != nil {
		pricingWriteUpstream = upstreamPricingWriteProxy{client: optionalProviders[0].Coworker.Upstream}
	}
	registerPricingRoutes(adminProtected, pricingProvider, pricingWriteUpstream)
	if len(optionalProviders) > 0 && optionalProviders[0].Coworker != nil {
		registerCoworkerAdminModelsRoutes(adminProtected, modelsProvider, optionalProviders[0].Coworker.Upstream)
	} else {
		registerModelsRoutes(adminProtected, modelsProvider)
	}
	registerQuotaRoutes(adminProtected, quotaProvider)

	keyViewerProtected := apiV1.Group("")
	keyViewerProtected.Use(authHandler.apiKeyViewerMiddleware())
	keyViewerProtected.Use(authHandler.activeAPIKeyViewerMiddleware())
	keyViewerProtected.Use(costReadMiddleware(costReadGate, basePath))
	registerKeyOverviewRoute(keyViewerProtected, usageProvider)
	registerKeyActivityRoute(keyViewerProtected, usageProvider)
	registerKeyUsageAnalysisRoute(keyViewerProtected, usageProvider)

	// coworker 路由组在 coworker 中间件之后注册；Realtime 与 Request Events
	// 只有轮询端点，SSE/WebSocket 不为 coworker 开放。
	if len(optionalProviders) > 0 && optionalProviders[0].Coworker != nil {
		// coworker 会话依赖在注册前接线；未接线时登录端点以 500 快速失败，
		// 连接的账户缓存缺省按 SyncStaleAfter 构建，构造方无需感知内部缓存。
		coworkerProviders := optionalProviders[0].Coworker
		if coworkerProviders.Pseudonyms == nil {
			panic("coworker routes require the pseudonym key")
		}
		if coworkerProviders.AccountNames == nil {
			panic("coworker routes require the account names")
		}
		authHandler.setCoworkerAuth(coworkerProviders.Upstream, coworkerProviders.RevalidateInterval)
		if coworkerProviders.Authority != nil {
			authHandler.setCoworkerAuthority(coworkerProviders.Authority)
		}
		if coworkerProviders.AccountsCache == nil {
			coworkerProviders.AccountsCache = NewConnectedAccountsCache(coworkerProviders.SyncStaleAfter).WithPseudonymizer(coworkerProviders.Pseudonyms).WithAccountNames(coworkerProviders.AccountNames)
		}
		coworkerProtected := apiV1.Group("/coworker")
		coworkerProtected.Use(authHandler.coworkerMiddleware())
		coworkerProtected.Use(coworkerRoleRequiredMiddleware())
		// The owner context must precede every route that labels data by owner, including connected accounts.
		coworkerProtected.Use(coworkerOwnerContextMiddleware())
		registerCoworkerQuotaRoutes(coworkerProtected, coworkerProviders)

		coworkerProtected.GET("/routing-distribution", coworkerRoutingDistribution(coworkerProviders.DB, coworkerProviders.AccountsCache))
		registerCoworkerScopedUsageRoutes(coworkerProtected, coworkerUsageDeps{
			db:         coworkerProviders.DB,
			usage:      usageProvider,
			keys:       cpaAPIKeyProvider,
			pseudonyms: coworkerProviders.Pseudonyms,
			names:      coworkerProviders.AccountNames,
			stateStore: coworkerProviders.SyncState,
			staleAfter: coworkerProviders.SyncStaleAfter,
			syncStatus: func() CoworkerSyncStatus {
				if coworkerProviders.SyncStatus == nil {
					return CoworkerSyncStatus{}
				}
				return coworkerProviders.SyncStatus()
			},
		})
		coworkerUsage := apiV1.Group("/coworker/usage")
		coworkerUsage.Use(authHandler.coworkerMiddleware())
		coworkerUsage.Use(coworkerRoleRequiredMiddleware())
		registerCoworkerUsageStatusRoute(coworkerUsage, coworkerProviders.SyncState, coworkerProviders.SyncStaleAfter, func() CoworkerSyncStatus {
			if coworkerProviders.SyncStatus == nil {
				return CoworkerSyncStatus{}
			}
			return coworkerProviders.SyncStatus()
		}, cpaAPIKeyProvider)
		registerCoworkerModelsRoutes(coworkerUsage, modelsProvider, coworkerProviders.Upstream)
	}

	registerStaticRoutes(router, appGroup, staticFS, authConfig.FrameAncestorOrigins, basePath, nil)

	return router
}

func debugAPIRoutesEnabled() bool {
	return version.Version == "dev" || os.Getenv("GIN_MODE") == gin.DebugMode
}

func registerPingRoutes(router gin.IRoutes) {
	router.GET("/ping", func(c *gin.Context) {
		c.JSON(http.StatusOK, gin.H{"message": "ok"})
	})
}

func setHTMLCacheHeaders(c *gin.Context, frameAncestorOrigins []string) {
	setNoStoreHeaders(c)
	setFrameAncestorsCSP(c, frameAncestorOrigins)
}

func setNoStoreHeaders(c *gin.Context) {
	c.Header("Cache-Control", "no-store")
	c.Header("Pragma", "no-cache")
	c.Header("Expires", "0")
}

func setStaticAssetCacheHeaders(c *gin.Context) {
	c.Header("Cache-Control", "public, max-age=31536000, immutable")
}

func setFrameAncestorsCSP(c *gin.Context, origins []string) {
	values := []string{"frame-ancestors", "'self'"}
	seen := map[string]struct{}{"'self'": {}}
	for _, origin := range origins {
		trimmed := strings.TrimSpace(origin)
		if trimmed == "" {
			continue
		}
		if _, ok := seen[trimmed]; ok {
			continue
		}
		seen[trimmed] = struct{}{}
		values = append(values, trimmed)
	}
	c.Header("Content-Security-Policy", strings.Join(values, " "))
}

func renderIndexHTML(staticFS fs.FS, basePath string) ([]byte, error) {
	indexFile, err := staticFS.Open("index.html")
	if err != nil {
		return nil, err
	}
	defer indexFile.Close()
	indexHTML, err := io.ReadAll(indexFile)
	if err != nil {
		return nil, err
	}

	return bytes.ReplaceAll(
		indexHTML,
		[]byte(strconv.Quote(appBasePathPlaceholder)),
		[]byte(strconv.Quote(basePath)),
	), nil
}

func cleanURLPath(requestPath string) string {
	cleaned := path.Clean(requestPath)
	if cleaned == "." {
		return "/"
	}
	if !strings.HasPrefix(cleaned, "/") {
		return "/" + cleaned
	}
	return cleaned
}

func staticAssetPath(requestPath string) (string, bool) {
	cleaned := cleanURLPath(requestPath)
	if strings.Contains(cleaned, "\\") {
		return "", false
	}
	relPath := strings.TrimPrefix(cleaned, "/")
	if relPath == "" {
		return "", false
	}
	return relPath, true
}

func stripBasePath(basePath, requestPath string) (string, bool) {
	cleaned := cleanURLPath(requestPath)
	if basePath == "" {
		return cleaned, true
	}
	if cleaned == basePath {
		return "/", true
	}
	if !strings.HasPrefix(cleaned, basePath+"/") {
		return "", false
	}
	trimmed := strings.TrimPrefix(cleaned, basePath)
	if trimmed == "" {
		return "/", true
	}
	return trimmed, true
}

type statusResponse struct {
	RankingEnabled             bool   `json:"ranking_enabled"`
	Running                    bool   `json:"running"`
	SyncRunning                bool   `json:"sync_running"`
	Timezone                   string `json:"timezone"`
	CPAPublicURL               string `json:"cpa_public_url,omitempty"`
	CPARequestLogAccessEnabled bool   `json:"cpa_request_log_access_enabled"`
	CoworkerInstall            bool   `json:"coworker_install"`
	LastError                  string `json:"last_error,omitempty"`
	LastWarning                string `json:"last_warning,omitempty"`
	LastStatus                 string `json:"last_status,omitempty"`
	// ReadOnly and CoworkerSync are present on a coworker install only.
	ReadOnly     bool                   `json:"read_only,omitempty"`
	CoworkerSync *coworkerAdminSyncView `json:"coworker_sync,omitempty"`
}

type versionResponse struct {
	Version            string `json:"version"`
	UpdateCheckEnabled bool   `json:"updateCheckEnabled"`
}

func registerVersionRoutes(router gin.IRoutes) {
	router.GET("/version", func(c *gin.Context) {
		setNoStoreHeaders(c)
		c.JSON(http.StatusOK, buildVersionResponse())
	})
}

func buildVersionResponse() versionResponse {
	return versionResponse{
		Version:            version.Version,
		UpdateCheckEnabled: updatecheck.IsStableVersion(version.Version),
	}
}

func registerStatusRoutes(router gin.IRoutes, statusProvider StatusProvider, config StatusRouteConfig) {
	router.GET("/status", func(c *gin.Context) {
		if statusProvider == nil {
			c.JSON(http.StatusOK, buildStatusResponse(poller.Status{}, config))
			return
		}

		c.JSON(http.StatusOK, buildStatusResponse(statusProvider.Status(), config))
	})
}

func buildStatusResponse(status poller.Status, config StatusRouteConfig) statusResponse {
	response := statusResponse{
		RankingEnabled:             config.RankingEnabled,
		Running:                    status.Running,
		SyncRunning:                status.SyncRunning,
		Timezone:                   time.Local.String(),
		CPAPublicURL:               config.CPAPublicURL,
		CPARequestLogAccessEnabled: config.CPARequestLogAccessEnabled,
		CoworkerInstall:            config.CoworkerInstall,
		LastError:                  status.LastError,
		LastWarning:                status.LastWarning,
		LastStatus:                 status.LastStatus,
	}
	return response
}

// coworkerRoleRequiredMiddleware 用 404 遮蔽管理边界：coworker 或非法角色访问
// 管理路由、request-log、批量导出时看到与不存在路由一致的 404，避免泄露
// 路由存在性。空角色/未知角色同样 404，绝不升级为 admin。
// (ref: DL-008)
func coworkerRoleRequiredMiddleware() gin.HandlerFunc {
	return func(c *gin.Context) {
		value, exists := c.Get("coworker.session")
		if !exists {
			c.AbortWithStatus(http.StatusNotFound)
			return
		}
		session, ok := value.(auth.Session)
		if !ok || session.Role != auth.RoleCoworker {
			c.AbortWithStatus(http.StatusNotFound)
			return
		}
		c.Next()
	}
}

// coworkerVeilMiddleware 在 adminProtected 与 request-log token 路由最外层执行；
// coworker 会话一进入这些边界就直接 404，早于任何角色检查或处理器逻辑。
func coworkerVeilMiddleware(authHandler *authHandler) gin.HandlerFunc {
	return func(c *gin.Context) {
		if !authHandler.config.Enabled || authHandler.sessions == nil {
			c.Next()
			return
		}
		resolved := resolveSessionToken(c, authHandler.config.standardCookieName())
		if resolved.Token != "" {
			if session, ok := authHandler.sessions.Get(resolved.Token); ok && session.Role == auth.RoleCoworker {
				c.AbortWithStatus(http.StatusNotFound)
				return
			}
		}
		c.Next()
	}
}
