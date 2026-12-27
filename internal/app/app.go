package app

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net/url"
	"strings"
	"sync"
	"time"

	"cpa-usage-keeper/internal/api"
	"cpa-usage-keeper/internal/auth"
	"cpa-usage-keeper/internal/config"
	"cpa-usage-keeper/internal/coworkerauth"
	"cpa-usage-keeper/internal/coworkerpricing"
	"cpa-usage-keeper/internal/coworkersync"
	"cpa-usage-keeper/internal/coworkerupstream"
	"cpa-usage-keeper/internal/cpa"
	"cpa-usage-keeper/internal/logging"
	"cpa-usage-keeper/internal/oidc"
	"cpa-usage-keeper/internal/poller"
	"cpa-usage-keeper/internal/pricing"
	"cpa-usage-keeper/internal/quota"
	"cpa-usage-keeper/internal/ranking"
	"cpa-usage-keeper/internal/releasecheck"
	"cpa-usage-keeper/internal/repository"
	"cpa-usage-keeper/internal/service"
	"cpa-usage-keeper/internal/version"
	webui "cpa-usage-keeper/web"
	"github.com/gin-gonic/gin"
	"github.com/sirupsen/logrus"
	"gorm.io/gorm"
)

// Runner 是 App 后台任务的最小接口，具体语义由字段名和实现方法表达。
type Runner interface {
	Run(ctx context.Context) error
}

// StatusProvider 只提供运行状态，不作为后台 runner 启动。
type StatusProvider interface {
	Status() poller.Status
}

type Options struct {
	EnvFile string
	AppHost string
}

type QuotaRunner interface {
	SetRefreshContext(context.Context)
	StopRefreshTasks()
	WaitRefreshTasks()
	StartAutoRefresh(context.Context) error
}

// PricingTaskWaiter 只暴露关闭数据库前必须等待的重算生命周期边界。
type PricingTaskWaiter interface {
	WaitPricingRecalculation()
}

type App struct {
	Config *config.Config
	// StartupShell 先于数据库初始化对外服务，业务准备完成后原子切到 Router。
	StartupShell *api.StartupShell
	// DB 是统一 GORM 入口：普通查询由 dbresolver 路由到 reader，写入和默认事务留在 writer。
	DB *gorm.DB
	// ReadDB 只保留 reader 的生命周期和池状态入口；业务服务不得再自行选择数据库池。
	ReadDB       *gorm.DB
	Router       *gin.Engine
	Poller       StatusProvider
	RedisIngest  Runner
	RedisProcess Runner
	// CPAErrors 是完全独立的 best-effort errors 订阅；停止或失败不影响 Usage 与 HTTP。
	CPAErrors Runner
	Ranking   Runner
	// UsageAggregation 是唯一串行调度三类派生聚合事务的后台 runner。
	UsageAggregation  Runner
	PluginAPIKeys     Runner
	Maintenance       *StorageCleanupRunner
	MetadataSync      *MetadataSyncRunner
	QuotaService      QuotaRunner
	QuotaAutoRefresh  QuotaRunner
	BackupMaintenance *DatabaseBackupRunner
	RecentUsageCache  *repository.UsageRecentEventCache
	CostReadGate      *service.CostReadGate
	PricingCatalog    *pricing.Catalog
	PricingService    PricingTaskWaiter
	LogCloser         io.Closer

	// CoworkerSync 是唯一持有主库只读连接的调度器；它替代 coworker 安装中的
	// redis 队列接入，因为 coworker 不直连 CPA 数据流。
	CoworkerSync Runner
	// CoworkerPricingSync 独立刷新有效定价快照，失败时保留上一份完整快照。
	CoworkerPricingSync Runner
	// CoworkerAccountsSync 周期刷新连接账户快照；不完整抓取不会替换上一份完整快照。
	CoworkerAccountsSync Runner
	// CoworkerInventorySync 周期刷新本地 key 清单并触发吊销回调。
	CoworkerInventorySync Runner

	backgroundCancel  context.CancelFunc
	backgroundContext context.Context
	backgroundWG      sync.WaitGroup
	ingestBridge      *UsageIngestBridge
	serveStartup      bool
	ingestStarted     bool
}

// coworkerInventoryInterval 是离线条目 key 清单刷新周期；吊销在首次健康刷新后生效。
const coworkerInventoryInterval = 5 * time.Minute

// newUsageRecentEventCache 是最近事件缓存构造入口，测试可替换它来覆盖缓存初始化失败路径。
var newUsageRecentEventCache = repository.NewUsageRecentEventCache

func New() (*App, error) {
	return NewWithOptions(Options{})
}

func NewWithOptions(options Options) (*App, error) {
	cfg, err := config.Load(config.LoadOptions{EnvFile: options.EnvFile, AppHost: options.AppHost})
	if err != nil {
		return nil, err
	}

	return NewWithConfig(*cfg)
}

func NewWithConfig(cfg config.Config) (*App, error) {
	logCloser, err := logging.Configure(cfg)
	if err != nil {
		return nil, err
	}
	return &App{
		Config:       &cfg,
		LogCloser:    logCloser,
		StartupShell: api.NewStartupShell(webui.Static, appAuthConfig(cfg), cfg.AppBasePath),
	}, nil
}

// buildReadyApp 只在首次迁移数据完成后构造完整业务对象，不负责打开或关闭启动阶段的数据库池。
func buildReadyApp(cfg config.Config, db, readDB *gorm.DB, logCloser io.Closer, lifecycleCtx context.Context, ingestRunner *poller.RedisIngestRunner) (*App, error) {
	// M8 必须先成功加载共享费用缓存；重算结束要在同一对象重载，不能以 nil 伪装业务就绪。
	recentUsageCache, err := newUsageRecentEventCache(db, repository.UsageRecentEventCacheOptions{})
	if err != nil {
		return nil, fmt.Errorf("initialize recent usage event cache: %w", err)
	}
	pricingSnapshot, err := repository.LoadPricingSnapshot(context.Background(), db)
	if err != nil {
		recentUsageCache.Close()
		return nil, fmt.Errorf("load pricing snapshot: %w", err)
	}
	pricingCatalog := pricing.NewCatalog(pricingSnapshot)
	// 单个 App 共享一把费用读取许可，供 HTTP 费用请求和后续手动重算协调。
	costReadGate := service.NewCostReadGate()
	usageEventsLive := service.NewUsageEventsNotifier()

	// coworker 的 latency 样本必须按主库 id 重建一次，之后才允许聚合器开始追赶。
	if cfg.MainSQLitePath != "" {
		if err := resetCoworkerLatencySamples(context.Background(), db); err != nil {
			recentUsageCache.Close()
			return nil, fmt.Errorf("reset coworker latency samples: %w", err)
		}
		duplicates, err := repository.PrepareCoworkerEventLocations(context.Background(), db)
		if err != nil {
			recentUsageCache.Close()
			return nil, fmt.Errorf("prepare coworker event tables: %w", err)
		}
		if duplicates > 0 {
			logrus.WithField("events", duplicates).Error("copied events are stored in both local event tables and count twice in rebuilt totals; restore the database backup taken before the upgrade")
		}
	}
	// 单 writer aggregation runner 维护 rollups、Identity 与限额历史持久化，并在 App.Run 时主动追平。
	// coworker 的 identity 统计由主库复制而来，本地重算会按错误的事件 id 空间重复计数。
	usageAggregationRunner := poller.NewUsageAggregationRunnerWithOptions(db, poller.UsageAggregationRunnerOptions{
		DisableIdentityStatistics: cfg.MainSQLitePath != "",
		ReadOnlyMirror:            cfg.MainSQLitePath != "",
	})
	// Only a coworker install may request the model catalog without a key after a failed key list.
	cpaClient := cpa.NewClient(cfg.CPABaseURL, cfg.CPAManagementKey, cfg.RequestTimeout, cfg.TLSSkipVerify).WithKeylessModelsFallback(cfg.MainSQLitePath != "")
	// coworker 的限额表由主库同步而来：只读服务不接收 CPA 客户端，也不启动任何观测 worker。
	var quotaService *quota.Service
	if cfg.MainSQLitePath != "" {
		quotaService = quota.NewSyncedService(db)
	} else {
		quotaService = quota.NewServiceWithOptions(db, cpaClient, quota.ServiceOptions{
			RefreshWorkerLimit:            cfg.QuotaRefreshWorkerLimit,
			QuotaUpstreamResponsesEnabled: cfg.QuotaUpstreamResponsesEnabled,
			QuotaHistoryChangeNotifier:    usageAggregationRunner,
		})
	}
	prepared := false
	defer func() {
		if !prepared {
			// StopRefreshTasks 已同步等待刷新 worker，清理后才能关闭缓存和共享数据库。
			quotaService.StopRefreshTasks()
			recentUsageCache.Close()
		}
	}()
	pluginAPIKeyRunner := poller.NewPluginAPIKeyRunner(db)
	// 同一个版本协调器连接后台快照与所有凭据修改入口，网络调用仍使用原有路径锁。
	credentialMetadata := &service.CredentialMetadataCoordinator{}
	// syncService 仍然是 metadata 和 usage 处理共享的业务服务入口。
	syncService := service.NewSyncServiceWithOptions(db, service.SyncServiceOptions{
		BaseURL:               cfg.CPABaseURL,
		Client:                cpaClient,
		PricingCatalog:        pricingCatalog,
		UsageRawRetentionDays: cfg.UsageRawRetentionDays,
		// coworker 镜像实例关闭本地按时间归档：事件所在的表跟随源库，由同步轮次移动。
		MirrorUsageEvents:   cfg.MainSQLitePath != "",
		CredentialMetadata:  credentialMetadata,
		OnCredentialsSynced: quotaService.ReconcilePluginQuotas,
		// usage_events 事务提交后通过这个缓存做非阻塞增量追加，供 Overview realtime 和右边界补偿复用。
		RecentUsageEvents: recentUsageCache,
		// usage 与 metadata 提交后只唤醒单 writer runner，不在前台链路执行派生聚合。
		UsageAggregationNotifier: usageAggregationRunner,
		UsageEventsLive:          usageEventsLive,
		// Header 独立进入 Quota worker 的惰性一分钟窗口，不再等待 Overview 水位。
		UsageHeaderQuota: quotaService,
		PluginAPIKeys:    pluginAPIKeyRunner,
	})
	// metadataSyncRunner 提前创建，保证控制消息和后台任务使用同一个调度器实例。
	metadataSyncRunner := NewMetadataSyncRunner(syncService, cfg.MetadataSyncInterval)
	// 同一接收 runner 在迁移与业务阶段存活；桥接的 writer/observer 在库就绪后一次移交。
	// redisProcessRunner 仍然只处理本地 inbox 到 usage_events 的消费。
	// coworker 模式不装配 CPA 侧消费链：inbox processor 与 errors subscriber 都
	// 只对 incumbent 有意义，装上就意味着 coworker 实例变成第二个 CPA collector。
	coworkerMode := cfg.MainSQLitePath != ""
	// coworker 实例的写入只能经同步链落库；事件导入服务保持 nil，路由层因此不注册导入端点。
	var usageEventImport *service.UsageEventImportService
	if !coworkerMode {
		usageEventImport = service.NewUsageEventImportService(syncService)
	}
	// errorEventService 同时承担 Errors runner 的直接写入和详情 API 的分页读取；
	// API 读取在两种模式下都需要它，只有 ingest runner 属于 incumbent-only 装配。
	errorEventService := service.NewErrorEventService(db)
	var redisProcessRunner *poller.RedisProcessRunner
	var redisErrorIngestRunner *poller.RedisErrorIngestRunner
	if !coworkerMode {
		redisProcessRunner = poller.NewRedisProcessRunner(syncService)
		// Errors 使用独立 RESP source，固定订阅 errors channel，不修改或复用 Usage subscriber 生命周期。
		redisErrorSubscribeSource := poller.NewRedisErrorSubscribeSource(poller.RedisSubscribeOptions{
			BaseURL:       cfg.CPABaseURL,
			RedisAddr:     cfg.RedisQueueAddr,
			ManagementKey: cfg.CPAManagementKey,
			Timeout:       cfg.RequestTimeout,
			TLS:           cfg.RedisQueueTLS,
			TLSSkipVerify: cfg.TLSSkipVerify,
		})
		redisErrorIngestRunner = poller.NewRedisErrorIngestRunner(redisErrorSubscribeSource, errorEventService)
	}
	// backgroundPoller 继续组合远端 ingest 和本地 process 的状态展示。
	backgroundPoller := poller.NewRedisPoller(ingestRunner, redisProcessRunner)
	var backupMaintenance *DatabaseBackupRunner
	if cfg.BackupEnabled {
		// 备份继续借用唯一 writer 连接，保持旧版串行快照语义，避免独立连接持续写入时反复重启在线备份。
		sqlDB, err := db.DB()
		// 无法取得 writer 底层池时，M8 失败但外层仍持有数据库与接收生命周期。
		if err != nil {
			return nil, fmt.Errorf("initialize database backup maintenance: %w", err)
		}
		// 备份期间其它写入继续在 writer 池外排队；页面查询仍可使用独立 reader，不恢复旧版的全局读阻塞。
		backupStore := newDatabaseBackupStore(sqlDB, cfg.BackupDir)
		// runner 继续沿用原调度、备份内容与保留策略，本次不改变任何文件结果。
		backupMaintenance = NewDatabaseBackupRunner(backupStore, backupStore, cfg.BackupInterval, cfg.BackupRetentionDays)
	}

	// coworker 同步不经追加路径写入，每轮结束后 refreshCoworkerReadState 重载该缓存。
	usageReadRecentCache := recentUsageCache
	// 所有服务统一接收同一个 DB；Query/Row 走 reader，Create/Update/Delete 和默认事务走 writer。
	usageService := service.NewUsageServiceWithOptions(db, service.UsageServiceOptions{
		RecentUsage:    usageReadRecentCache,
		PricingCatalog: pricingCatalog,
	})
	requestLogService := service.NewRequestLogService(db, cpaClient)
	usageIdentityService := service.NewUsageIdentityServiceWithOptions(db, usageReadRecentCache, service.UsageIdentityServiceOptions{
		OnDisplayNameChanged: quotaService.UpdateUsageIdentityDisplayNameSnapshot,
		ReadOnlyMirror:       coworkerMode,
	})
	cpaAPIKeyService := service.NewCPAAPIKeyService(db)
	// 凭证写服务会修改 CPA，coworker 不构造它们；路由仍注册，由只读守卫拒绝。
	var credentialsManagementService service.CredentialsManagementProvider
	var credentialStatusService service.CredentialStatusProvider
	var credentialPriorityService service.CredentialPriorityProvider
	if !coworkerMode {
		// 单条凭证开关成功后立即与 CPA 对齐；runner 自带合并窗口和 nil 保护。
		credentialMutationLocks := &service.CredentialMutationLocks{}
		credentialsManagementService = service.NewCredentialsManagementService(cpaClient, metadataSyncRunner, credentialMutationLocks, credentialMetadata)
		credentialStatusService = service.NewCredentialStatusService(db, cpaClient, metadataSyncRunner, credentialMutationLocks, credentialMetadata)
		credentialPriorityService = service.NewCredentialPriorityService(db, cpaClient, metadataSyncRunner, credentialMutationLocks, credentialMetadata)
	}
	if cfg.TLSSkipVerify {
		logrus.WithField("cpa_base_url", cfg.CPABaseURL).Warn("TLS certificate verification is disabled for CPA and Redis queue connections")
	}
	pricingService := service.NewPricingServiceWithRecalculation(db, pricingCatalog, service.PricingRecalculationDependencies{
		LifecycleCtx: lifecycleCtx, Sync: syncService, Aggregation: usageAggregationRunner,
		CostReadGate: costReadGate, Recent: recentUsageCache, Quota: quotaService,
	}, cpaClient)

	// coworker 模式：redis ingest/process 不启动，改由 source sync 调度器喂入事件；
	// 聚合 runner 与 NotifyUsageEventsCommitted 接线沿用既有路径，原始插入本身
	// 不会唤醒 rollup 或 quota aggregation。
	// 定价引擎在装配期就绪，保证 backfill 插入的每条事件在插入时计价；
	// 事后补价通道刻意不存在。(ref: DL-009, DL-011)
	// 同一二进制兼任 incumbent 与 coworker 两种部署角色：未配置 MAIN_SQLITE_PATH
	// 的 incumbent 升级路径不装配 coworker 调度器，redis 队列接入保持原样。(ref: DL-010)
	var coworkerScheduler Runner
	var pricingSyncRunner Runner
	var coworkerAccountsSyncRunner Runner
	var coworkerInventorySyncRunner Runner
	var coworkerProviders *api.CoworkerProviders
	var coworkerUpstreamClient *coworkerupstream.Client
	defer func() {
		if !prepared && coworkerScheduler != nil {
			// Startup errors before ready transfer leave source ownership here rather than in App.Close.
			if closer, ok := coworkerScheduler.(io.Closer); ok {
				_ = closer.Close()
			}
		}
	}()
	if cfg.MainSQLitePath != "" {
		pseudonyms, err := loadCoworkerPseudonymizer(context.Background(), db)
		if err != nil {
			return nil, err
		}
		accountNames, err := api.LoadCoworkerAccountNames(context.Background(), db)
		if err != nil {
			return nil, err
		}
		upstreamClient := coworkerupstream.NewClient(cfg.CreditManagerBaseURL, cfg.CreditManagerAdminKey, cfg.RequestTimeout, cfg.TLSSkipVerify).WithPseudonymizer(pseudonyms)
		coworkerUpstreamClient = upstreamClient
		pricingSnapshotStore := coworkerpricing.NewSnapshotStore(db)
		pricingSync := coworkerpricing.NewSyncRunner(upstreamClient, pricingSnapshotStore, cfg.SyncInterval)
		pricingSyncRunner = pricingSync
		costCalculator := coworkerpricing.NewCostEngine(pricingSnapshotStore, cfg.PricingStaleAfter)
		costCalculator.DistrustNameSnapshotsBefore(time.Now())
		settler := coworkerpricing.NewSettler(coworkerpricing.SettlerOptions{
			Store:      pricingSnapshotStore,
			DB:         db,
			Gate:       usageAggregationRunner,
			StaleAfter: cfg.PricingStaleAfter,
		})
		// Rounds and settlements run on separate goroutines. One reload at a time keeps
		// an older read from replacing a newer one.
		var readStateMu sync.Mutex
		refreshReadState := func() {
			readStateMu.Lock()
			defer readStateMu.Unlock()
			logCoworkerReadStateRefresh(refreshCoworkerReadState(db, recentUsageCache, usageEventsLive))
		}
		pricingSync.SetSettlement(func(ctx context.Context) error {
			if err := settler.Run(ctx); err != nil {
				return err
			}
			refreshReadState()
			return nil
		})
		corrector := coworkerpricing.NewCorrector(coworkerpricing.CorrectorOptions{
			Store:      pricingSnapshotStore,
			DB:         db,
			Gate:       usageAggregationRunner,
			StaleAfter: cfg.PricingStaleAfter,
			AfterSlice: refreshReadState,
		})
		pricingSync.SetCorrection(corrector.Run)
		// 主库在启动期可能缺席：打开器只创建惰性连接，同步调度器每轮重试；
		// 路由装配与本地读取完全不依赖主库连接。
		scheduler := coworkersync.NewSchedulerWithOpener(func(ctx context.Context) (*coworkersync.SourceReader, error) {
			return coworkersync.OpenSourceReadOnly(cfg.MainSQLitePath)
		}, db, costCalculator, usageAggregationRunner, coworkersync.SchedulerOptions{
			WarmupPricing: func(ctx context.Context) error { return pricingSync.RefreshNow(ctx) },
			AfterRound: func() {
				// Naming comes first: the refresh below wakes the readers.
				if err := accountNames.Refresh(context.Background()); err != nil {
					logrus.WithError(err).Warn("coworker account naming failed")
				}
				refreshReadState()
			},
			PricingCovers:      pricingSync.SnapshotCoversLocalNames,
			Interval:           cfg.SyncInterval,
			ReadOverlap:        cfg.SyncReadOverlap,
			StaleAfter:         cfg.SyncStaleAfter,
			RepairLookback:     cfg.SyncRepairLookback,
			WorkDir:            cfg.WorkDir,
			MainSQLitePath:     cfg.MainSQLitePath,
			CoworkerSQLitePath: cfg.SQLitePath,
		})
		coworkerScheduler = scheduler
		// 计价配对来自本地待定价/临时行与主库已有配对的并集：插入时计价
		// 不可变，主库缺席时本地配对仍保证可对账行继续请求报价。
		pricingSync.SetMainPairs(scheduler.DistinctRequestedPairs)
		// 路由读取与后台刷新必须共享同一个快照缓存；否则后台任务写入的完整
		// auth-quotas 快照永远不会到达 coworker API。刷新节奏沿用同步间隔，
		// 15 分钟 stale 阈值只是展示语义，不是抓取节奏。
		accountsCache := api.NewConnectedAccountsCache(cfg.SyncStaleAfter).WithPseudonymizer(pseudonyms).WithAccountNames(accountNames)
		coworkerProviders = &api.CoworkerProviders{
			DB:             db,
			SyncState:      coworkersync.NewSyncStateStore(db),
			SyncStaleAfter: cfg.SyncStaleAfter,
			Upstream:       upstreamClient,
			SyncStatus: func() api.CoworkerSyncStatus {
				status := scheduler.Status()
				return api.CoworkerSyncStatus{
					StartedAt:          status.StartedAt,
					LastAttemptAt:      status.LastAttemptAt,
					SourceAvailable:    status.SourceAvailable,
					FirstSyncCompleted: status.FirstSyncCompleted,
					LastErrorClass:     status.LastErrorClass,
					EventErrorClass:    status.EventErrorClass,
					Lanes:              status.Lanes,
				}
			},
			Pricing:             pricingSnapshotStore,
			PricingStaleAfter:   cfg.PricingStaleAfter,
			RevalidateInterval:  cfg.CoworkerRevalidateInterval,
			Pseudonyms:          pseudonyms,
			AccountNames:        accountNames,
			AccountsCache:       accountsCache,
			AccountsPageSize:    cfg.ConnectedAccountsPageSize,
			AccountsMaxPages:    cfg.ConnectedAccountsMaxPages,
			AccountsMaxAccounts: cfg.ConnectedAccountsMaxAccounts,
		}
		coworkerAccountsSyncRunner = api.NewConnectedAccountsSyncRunner(
			upstreamClient, accountsCache, cfg.SyncInterval,
			cfg.ConnectedAccountsPageSize, cfg.ConnectedAccountsMaxPages, cfg.ConnectedAccountsMaxAccounts,
		).WithInventory(cpaClient)
	}
	authConfig := appAuthConfig(cfg)
	if cfg.OIDC.Enabled {
		oidcClient, err := oidc.NewClient(cfg.OIDC, nil)
		if err != nil {
			return nil, fmt.Errorf("initialize OIDC client: %w", err)
		}
		authConfig.OIDC = oidcClient
	}
	// 缓存尚未建立，业务路由尚未就绪；即使旧浏览器不再访问，也要先持久撤销失效的 OIDC 会话。
	sessionStore := auth.NewGormSessionStore(db)
	policy := auth.OIDCSessionPolicy{Enabled: cfg.AuthEnabled && cfg.OIDC.Enabled, Issuer: cfg.OIDC.Issuer, ClientID: cfg.OIDC.ClientID, AllowedSubjects: cfg.OIDC.AllowedSubjects}
	if _, err := sessionStore.RevokeInvalidOIDCSessions(policy); err != nil {
		return nil, fmt.Errorf("revoke invalid OIDC sessions: %w", err)
	}
	if cfg.MainSQLitePath != "" {
		if err := revokeCoworkerAPIKeyViewerSessions(sessionStore); err != nil {
			return nil, err
		}
	}
	sessionManager := auth.NewSessionManager(cfg.AuthSessionTTL)
	if cfg.AuthEnabled {
		// Session Get/List 自动走 reader，Save/Delete 仍由写回调路由到唯一 writer。
		sessionManager = auth.NewPersistentSessionManager(cfg.AuthSessionTTL, sessionStore)
	}
	authHandler := api.NewAuthHandler(authConfig, sessionManager)
	if coworkerProviders != nil && coworkerUpstreamClient != nil {
		authority := coworkerauth.NewAuthority(coworkerauth.NewStore(db), authHandler.RevokeCoworkerKID)
		coworkerProviders.Authority = authority
		coworkerInventorySyncRunner = coworkerauth.NewInventoryRunner(coworkerUpstreamClient, authority, coworkerInventoryInterval)
	}

	var rankingProvider api.RankingProvider
	var rankingRunner Runner
	if cfg.RankingEnabled {
		svc := ranking.NewService(db, cpaClient, ranking.Options{})
		rankingProvider, rankingRunner = svc, svc
	}
	// 类型化 nil 指针装进 Runner 接口后不等于 nil，会绕过启动处的 nil 门禁；
	// coworker 模式下这些 collector 必须保持真正的 nil。
	var ingestRunnerInterface Runner
	if ingestRunner != nil {
		ingestRunnerInterface = ingestRunner
	}
	var redisProcessInterface Runner
	if redisProcessRunner != nil {
		redisProcessInterface = redisProcessRunner
	}
	var redisErrorIngestInterface Runner
	if redisErrorIngestRunner != nil {
		redisErrorIngestInterface = redisErrorIngestRunner
	}

	ready := &App{
		Ranking: rankingRunner,
		Config:  &cfg,
		// 对外保留单一 DB 入口，现有服务和后台任务不需要感知物理池。
		DB: db,
		// ReadDB 只负责文件 reader 的状态和关闭；内存库与 DB 相同，关闭时只处理一次。
		ReadDB: readDB,
		Poller: backgroundPoller,
		// Redis ingest/process 分成两个后台 runner，避免远端订阅拉取和本地 SQLite 处理互相等待。
		RedisIngest:           ingestRunnerInterface,
		RedisProcess:          redisProcessInterface,
		CPAErrors:             redisErrorIngestInterface,
		UsageAggregation:      usageAggregationRunner,
		PluginAPIKeys:         pluginAPIKeyRunner,
		Maintenance:           NewStorageCleanupRunner(syncService),
		MetadataSync:          metadataSyncRunner,
		QuotaService:          quotaService,
		QuotaAutoRefresh:      quotaService,
		BackupMaintenance:     backupMaintenance,
		RecentUsageCache:      recentUsageCache,
		CostReadGate:          costReadGate,
		PricingCatalog:        pricingCatalog,
		PricingService:        pricingService,
		LogCloser:             logCloser,
		CoworkerSync:          coworkerScheduler,
		CoworkerPricingSync:   pricingSyncRunner,
		CoworkerAccountsSync:  coworkerAccountsSyncRunner,
		CoworkerInventorySync: coworkerInventorySyncRunner,
		Router: api.NewRouter(
			webui.Static,
			backgroundPoller,
			usageService,
			pricingService,
			authConfig,
			authHandler,
			cfg.AppBasePath,
			api.OptionalProviders{
				Ranking:       rankingProvider,
				UsageIdentity: usageIdentityService,
				// coworker 端点依赖全部服务端注入；缺了 upstream、同步状态或账户缓存的
				// 装配都会让对应读取丧失生产语义，所以这里一次性给齐。
				Coworker:               coworkerProviders,
				CostReadGate:           costReadGate,
				UsageEventsLive:        usageEventsLive,
				UsageEventsLiveContext: lifecycleCtx,
				UsageEventImport:       usageEventImport,
				ErrorEvents:            errorEventService,
				Quota:                  quotaService,
				CPAAPIKeys:             cpaAPIKeyService,
				HideAPIKeyPlaintext:    cfg.HideAPIKeyPlaintext,
				Credentials:            credentialsManagementService,
				// 凭证与 AI 供应商共用一个 service，路由层按类型分发。
				CredentialStatus:   credentialStatusService,
				CredentialPriority: credentialPriorityService,
				RequestLogs:        requestLogService,
				Models:             cpaClient,
				KeeperLogs:         logging.NewReader(cfg),
				Status: api.StatusRouteConfig{
					RankingEnabled:             cfg.RankingEnabled,
					CPAPublicURL:               cfg.CPAPublicURL,
					CPARequestLogAccessEnabled: cfg.CPARequestLogAccessEnabled,
					CoworkerInstall:            coworkerMode,
				},
			},
		),
	}
	prepared = true
	return ready, nil
}

// appAuthConfig 让启动外壳和完整路由使用同一 BasePath、TLS 页面祖先及认证约束。
func appAuthConfig(cfg config.Config) api.AuthConfig {
	return api.AuthConfig{
		RankingEnabled:       cfg.RankingEnabled,
		Enabled:              cfg.AuthEnabled,
		LoginPassword:        cfg.LoginPassword,
		SessionTTL:           cfg.AuthSessionTTL,
		BasePath:             cfg.AppBasePath,
		FrameAncestorOrigins: frameAncestorOrigins(cfg),
		TrustedProxyCIDRs:    cfg.TrustedProxyCIDRs,
		CoworkerInstall:      cfg.MainSQLitePath != "",
	}
}

func frameAncestorOrigins(cfg config.Config) []string {
	// 只信任显式浏览器公开地址；CPA_BASE_URL 可能是内网地址，不能进入 frame-ancestors。
	if origin, ok := publicOrigin(cfg.CPAPublicURL); ok {
		return []string{origin}
	}
	return nil
}

func publicOrigin(candidate string) (string, bool) {
	parsed, err := url.Parse(strings.TrimSpace(candidate))
	if err != nil || parsed.Scheme == "" || parsed.Host == "" {
		return "", false
	}
	scheme := strings.ToLower(parsed.Scheme)
	if scheme != "http" && scheme != "https" {
		return "", false
	}
	return scheme + "://" + parsed.Host, true
}

func closeGormDB(db *gorm.DB) error {
	if db == nil {
		return nil
	}
	sqlDB, err := db.DB()
	if err != nil {
		return err
	}
	return sqlDB.Close()
}

func (a *App) Close() error {
	if a == nil {
		return nil
	}

	a.stopBackgroundTasks()
	if a.PricingService != nil {
		a.PricingService.WaitPricingRecalculation()
	}
	if a.QuotaService != nil {
		// StopRefreshTasks 已同步等待刷新 worker，随后才可释放缓存和数据库。
		a.QuotaService.StopRefreshTasks()
	}
	if a.RecentUsageCache != nil {
		a.RecentUsageCache.Close()
		a.RecentUsageCache = nil
	}

	var closeErr error
	if a.CoworkerSync != nil {
		if closer, ok := a.CoworkerSync.(io.Closer); ok {
			closeErr = errors.Join(closeErr, closer.Close())
		}
		a.CoworkerSync = nil
	}
	// 文件库先关闭独立 reader；内存库的 ReadDB 与 DB 相同，必须留给 writer 分支只关闭一次。
	if a.ReadDB != nil {
		// 只有独立池才需要单独关闭，避免内存库重复关闭同一个 database/sql。
		if a.ReadDB != a.DB {
			// 合并关闭错误，仍继续尝试关闭 writer 和日志资源。
			closeErr = errors.Join(closeErr, closeGormDB(a.ReadDB))
		}
		// 清空字段避免重复 Close 再次操作已经关闭的连接池。
		a.ReadDB = nil
	}
	// reader 释放后再关闭 writer，保持初始化顺序的逆序资源回收。
	if a.DB != nil {
		// writer 关闭失败也只并入结果，不能跳过后续日志资源清理。
		closeErr = errors.Join(closeErr, closeGormDB(a.DB))
		// 清空 writer 字段，使重复 Close 保持幂等。
		a.DB = nil
	}
	// 数据库连接池全部关闭后再释放日志输出资源。
	if a.LogCloser != nil {
		// 日志关闭错误与数据库关闭错误一起返回，保留完整清理结果。
		closeErr = errors.Join(closeErr, a.LogCloser.Close())
		// 清空日志字段，避免重复关闭同一个文件句柄。
		a.LogCloser = nil
	}
	return closeErr
}

func (a *App) Run() error {
	return a.RunContext(context.Background())
}

// coworkerMode reports whether this process serves the coworker instance.
// MAIN_SQLITE_PATH is the single discriminator used at every startup stage so
// no CPA-side collector is ever assembled for a coworker install.
func (a *App) coworkerMode() bool {
	return a != nil && a.Config != nil && a.Config.MainSQLitePath != ""
}

// startReadyBackgroundTasks 只在费用数据及完整 Router 都已准备后启动普通消费、聚合与维护。
func (a *App) startReadyBackgroundTasks(ctx context.Context) {
	a.startBackgroundTask(func() {
		releasecheck.New(a.DB, version.Version, nil).Run(ctx)
	})
	if a.RedisIngest != nil && !a.ingestStarted {
		// coworker 安装不消费 CPA redis 队列：事件只来自主库只读同步，
		// 避免第二个 collector 接入 CPA。
		if a.CoworkerSync == nil {
			a.ingestStarted = true
			a.startBackgroundTask(func() {
				if err := a.RedisIngest.Run(ctx); err != nil {
					logrus.Errorf("redis ingest stopped: %v", err)
				}
			})
		}
	}
	if a.RedisProcess != nil {
		a.startBackgroundTask(func() {
			if err := a.RedisProcess.Run(ctx); err != nil {
				logrus.Errorf("redis process stopped: %v", err)
			}
		})
	}
	if a.CPAErrors != nil {
		a.startBackgroundTask(func() {
			// Errors 是可选在线观测；runner 内部吞掉订阅/写入失败，这里只防御意外实现错误。
			if err := a.CPAErrors.Run(ctx); err != nil {
				logrus.Errorf("CPA errors ingest stopped: %v", err)
			}
		})
	}
	if a.UsageAggregation != nil {
		// 聚合 runner 使用独立 App 生命周期 goroutine，但内部始终串行执行一个 SQLite writer。
		a.startBackgroundTask(func() {
			// runner 错误只终止该后台任务，不影响 HTTP 或已提交 usage 数据。
			if err := a.UsageAggregation.Run(ctx); err != nil {
				logrus.Errorf("usage aggregation stopped: %v", err)
			}
		})
	}
	if a.Ranking != nil && !a.coworkerMode() {
		a.startBackgroundTask(func() {
			if err := a.Ranking.Run(ctx); err != nil {
				logrus.WithError(err).Error("ranking worker stopped")
			}
		})
	}
	if a.PluginAPIKeys != nil && !a.coworkerMode() {
		// Close 先取消并等待 runner，再关闭共享数据库；不为排空内存队列延迟退出。
		a.startBackgroundTask(func() {
			if err := a.PluginAPIKeys.Run(ctx); err != nil {
				logrus.WithError(err).Error("plugin API key registration stopped")
			}
		})
	}
	if a.Maintenance != nil {
		a.startBackgroundTask(func() {
			if err := a.Maintenance.Run(ctx); err != nil {
				logrus.Errorf("maintenance cleanup stopped: %v", err)
			}
		})
	}
	if a.MetadataSync != nil && !a.coworkerMode() {
		a.startBackgroundTask(func() {
			if err := a.MetadataSync.Run(ctx); err != nil {
				logrus.Errorf("metadata sync stopped: %v", err)
			}
		})
	}
	if a.QuotaService != nil {
		a.QuotaService.SetRefreshContext(ctx)
	}
	if a.QuotaAutoRefresh != nil && !a.coworkerMode() {
		a.startBackgroundTask(func() {
			// quota 自动刷新和手动刷新共用队列，但作为独立后台任务跟随 App 生命周期启动和停止。
			if err := a.QuotaAutoRefresh.StartAutoRefresh(ctx); err != nil {
				logrus.Errorf("quota auto refresh stopped: %v", err)
			}
		})
	}
	if a.BackupMaintenance != nil {
		a.startBackgroundTask(func() {
			if err := a.BackupMaintenance.Run(ctx); err != nil {
				logrus.Errorf("database backup stopped: %v", err)
			}
		})
	}
	if a.CoworkerSync != nil {
		a.startBackgroundTask(func() {
			if err := a.CoworkerSync.Run(ctx); err != nil {
				logrus.Errorf("coworker source sync stopped: %v", err)
			}
		})
	}
	if a.CoworkerPricingSync != nil {
		a.startBackgroundTask(func() {
			if err := a.CoworkerPricingSync.Run(ctx); err != nil {
				logrus.Errorf("coworker pricing sync stopped: %v", err)
			}
		})
	}
	if a.CoworkerAccountsSync != nil {
		a.startBackgroundTask(func() {
			if err := a.CoworkerAccountsSync.Run(ctx); err != nil {
				logrus.Errorf("coworker connected accounts sync stopped: %v", err)
			}
		})
	}
	if a.CoworkerInventorySync != nil {
		a.startBackgroundTask(func() {
			if err := a.CoworkerInventorySync.Run(ctx); err != nil {
				logrus.Errorf("coworker key inventory sync stopped: %v", err)
			}
		})
	}

}

func (a *App) startBackgroundContext(parent context.Context) context.Context {
	ctx, cancel := context.WithCancel(parent)
	a.backgroundCancel = cancel
	a.backgroundContext = ctx
	return ctx
}

func (a *App) startBackgroundTask(run func()) {
	a.backgroundWG.Add(1)
	go func() {
		defer a.backgroundWG.Done()
		run()
	}()
}

func (a *App) stopBackgroundTasks() {
	if a.backgroundCancel != nil {
		a.backgroundCancel()
		a.backgroundCancel = nil
	}
	a.backgroundWG.Wait()
}
