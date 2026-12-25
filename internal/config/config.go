package config

import (
	"errors"
	"fmt"
	"net"
	"os"
	"path"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"time"

	"cpa-usage-keeper/internal/cpa"
	"cpa-usage-keeper/internal/oidc"
	"github.com/joho/godotenv"
	"github.com/sirupsen/logrus"
)

const (
	DefaultTimeZone                = "Asia/Shanghai"
	publicLoginPasswordPlaceholder = "replace-with-your-login-password"
	RedisQueueBatchSizeDefault     = 10000
	MetadataSyncIntervalDefault    = 30 * time.Second
	QuotaRefreshWorkerLimitDefault = 10
	QuotaRefreshWorkerLimitMax     = 100
)

var (
	DefaultWorkDir      = filepath.Join(".", "data")
	DefaultSQLitePath   = filepath.Join(DefaultWorkDir, "app.db")
	DefaultLogDir       = filepath.Join(DefaultWorkDir, "logs")
	DefaultBackupDir    = filepath.Join(DefaultWorkDir, "backups")
	workDirDatabaseName = filepath.Base(DefaultSQLitePath)
	workDirLogsName     = filepath.Base(DefaultLogDir)
	workDirBackupsName  = filepath.Base(DefaultBackupDir)
)

type Config struct {
	// AppHost 是 Web 服务监听主机；空值保持监听所有可用网络接口的现有行为。
	AppHost string
	// AppPort 是 Web 服务监听端口。
	AppPort string
	// AppBasePath 是 Web 服务部署子路径，空值表示根路径。
	AppBasePath string
	// CPAPublicURL 是浏览器访问 CPA 的公开地址；为空时前端按同源根路径跳转。
	CPAPublicURL string
	// TrustedProxyCIDRs 是除本机 loopback 外允许提供客户端转发地址的代理网段。
	TrustedProxyCIDRs []string
	// TLSEnabled 控制是否以 HTTPS 模式启动 HTTP 服务。
	TLSEnabled bool
	// TLSCertFile 是 HTTPS 证书文件路径。
	TLSCertFile string
	// TLSKeyFile 是 HTTPS 私钥文件路径。
	TLSKeyFile string
	// CPABaseURL 是 CPA 服务基础地址。
	CPABaseURL string
	// CPAManagementKey 是访问 CPA 管理数据的密钥。
	CPAManagementKey string
	// CPARequestLogAccessEnabled 控制是否允许通过 Keeper 访问 CPA request log。
	CPARequestLogAccessEnabled bool
	// RedisQueueAddr 是 CPA management data stream 的 TCP 地址，空值时按 CPA_BASE_URL 推导。
	RedisQueueAddr string
	// RedisQueueTLS 控制是否使用 TLS 连接 Redis 队列。
	RedisQueueTLS bool
	// RedisQueueBatchSize 是单次 Redis LPOP 最多拉取的消息数。
	RedisQueueBatchSize int
	// RedisQueueIdleInterval 是 Redis 队列为空时的下一次检查间隔。
	RedisQueueIdleInterval time.Duration
	// MetadataSyncInterval 是 credentials 和 provider metadata 的固定刷新间隔。
	MetadataSyncInterval time.Duration
	// QuotaRefreshWorkerLimit 是 Credentials 限额刷新队列的最大并发数。
	QuotaRefreshWorkerLimit int
	// QuotaUpstreamResponsesEnabled 控制是否缓存并返回限额查询的原始上游响应。
	QuotaUpstreamResponsesEnabled bool
	// WorkDir 是应用工作目录，数据库、日志和备份默认从这里派生。
	WorkDir string
	// SQLitePath 是 SQLite 数据库文件路径。
	SQLitePath string
	// BackupEnabled 控制是否保存 SQLite 数据库备份文件。
	BackupEnabled bool
	// BackupDir 是 SQLite 数据库备份目录。
	BackupDir string
	// BackupInterval 是两次备份写入之间的最小间隔。
	BackupInterval time.Duration
	// BackupRetentionDays 是备份文件保留天数。
	BackupRetentionDays int
	// UsageRawRetentionDays 是原始请求总保留天数；0 永久保留，仅清理归档表。
	UsageRawRetentionDays int
	// RequestTimeout 是访问 CPA HTTP 和 Redis TCP 的超时时间。
	RequestTimeout time.Duration
	// TLSSkipVerify 控制是否跳过 CPA HTTPS 和 Redis 队列 TLS 的证书验证。
	TLSSkipVerify bool
	// LogLevel 是应用日志级别。
	LogLevel string
	// LogFileEnabled 控制是否写入持久化日志文件。
	LogFileEnabled bool
	// LogDir 是应用日志文件目录。
	LogDir string
	// LogRetentionDays 是日志保留天数，0 表示不自动清理。
	LogRetentionDays int
	// AuthEnabled 控制是否启用登录保护。
	AuthEnabled bool
	// LoginPassword 是启用登录保护时使用的登录密码。
	LoginPassword string
	// AuthSessionTTL 是登录 session 有效时长。
	AuthSessionTTL time.Duration
	// HideAPIKeyPlaintext 控制 API Key 设置接口是否省略明文。
	HideAPIKeyPlaintext bool
	// RankingEnabled 控制排行榜入口及自愿参榜后的后台同步。
	RankingEnabled bool
	// OIDC 是可选的管理员身份平台登录；配置加载只做本地校验。
	OIDC oidc.Config

	// MainSQLitePath 是主 Keeper SQLite 的只读来源路径；只有 sync 调度器持有这个连接。
	MainSQLitePath string
	// SyncInterval 是增量同步循环间隔。
	SyncInterval time.Duration
	// SyncReadOverlap 是时间重放窗口；默认 30 分钟来自快照测得的最大入库滞后 10m56.6s，
	// 缩小它需要重新分析滞后证据，id 兜底游标始终保持有效。
	SyncReadOverlap time.Duration
	// SyncStaleAfter 是同步新鲜度阈值；任何正值都合法，没有设计上限。
	SyncStaleAfter time.Duration
	// SyncRepairLookback 是一次性修复窗口；0 表示关闭，开启时只替换选定区间。
	SyncRepairLookback time.Duration
	// PricingStaleAfter 是事件计价容忍的定价快照最大年龄；与 SYNC_STALE_AFTER 相互独立。
	PricingStaleAfter time.Duration
	// CoworkerRevalidateInterval 是 coworker 会话最长重新验证间隔。
	CoworkerRevalidateInterval time.Duration
	// CreditManagerBaseURL 是经过 CPA 的 credit-manager upstream 基础地址。
	CreditManagerBaseURL string
	// CreditManagerAdminKey 是管理端 pricing/auth-quotas 调用的密钥；只在服务端内存使用。
	CreditManagerAdminKey string
	// ConnectedAccountsPageSize 固定分页大小 24，配合 84 页上限覆盖 2000 个账号。
	ConnectedAccountsPageSize int
	// ConnectedAccountsMaxPages 是分页上限；第 84 页最多 8 条，达到上限必须标记不完整。
	ConnectedAccountsMaxPages int
	// ConnectedAccountsMaxAccounts 是账号总量上限，超出即不完整快照。
	ConnectedAccountsMaxAccounts int
}

type LoadOptions struct {
	EnvFile string
	AppHost string
}

var executableDir = func() (string, error) {
	executablePath, err := os.Executable()
	if err != nil {
		return "", err
	}
	return filepath.Dir(executablePath), nil
}

func LoadFromEnv() (*Config, error) {
	return Load(LoadOptions{})
}

func (cfg Config) ListenAddress() string {
	return net.JoinHostPort(cfg.AppHost, cfg.AppPort)
}

func Load(options LoadOptions) (*Config, error) {
	envBaseDir, err := loadDotEnv(options)
	if err != nil {
		return nil, err
	}
	if err := applyProjectTimeZone(); err != nil {
		return nil, err
	}

	redisQueueBatchSize, err := getInt("REDIS_QUEUE_BATCH_SIZE", RedisQueueBatchSizeDefault)
	if err != nil {
		return nil, err
	}
	if redisQueueBatchSize <= 0 {
		return nil, fmt.Errorf("REDIS_QUEUE_BATCH_SIZE must be positive")
	}
	if redisQueueBatchSize > cpa.ManagementUsageQueueMaxBatchSize {
		return nil, fmt.Errorf("REDIS_QUEUE_BATCH_SIZE must be <= %d", cpa.ManagementUsageQueueMaxBatchSize)
	}

	redisQueueIdleInterval, err := getDuration("REDIS_QUEUE_IDLE_INTERVAL", time.Second)
	if err != nil {
		return nil, err
	}
	if redisQueueIdleInterval <= 0 {
		return nil, fmt.Errorf("REDIS_QUEUE_IDLE_INTERVAL must be positive")
	}

	quotaRefreshWorkerLimit, err := getInt("QUOTA_REFRESH_WORKER_LIMIT", QuotaRefreshWorkerLimitDefault)
	if err != nil {
		return nil, err
	}
	if quotaRefreshWorkerLimit <= 0 {
		return nil, fmt.Errorf("QUOTA_REFRESH_WORKER_LIMIT must be positive")
	}
	if quotaRefreshWorkerLimit > QuotaRefreshWorkerLimitMax {
		return nil, fmt.Errorf("QUOTA_REFRESH_WORKER_LIMIT must be <= %d", QuotaRefreshWorkerLimitMax)
	}
	quotaUpstreamResponsesEnabled, err := getBool("QUOTA_UPSTREAM_RESPONSES_ENABLED", false)
	if err != nil {
		return nil, err
	}

	requestTimeout, err := getDuration("REQUEST_TIMEOUT", 30*time.Second)
	if err != nil {
		return nil, err
	}

	backupEnabled, err := getBool("BACKUP_ENABLED", true)
	if err != nil {
		return nil, err
	}

	backupInterval, err := getDuration("BACKUP_INTERVAL", 24*time.Hour)
	if err != nil {
		return nil, err
	}
	if backupInterval <= 0 {
		return nil, fmt.Errorf("BACKUP_INTERVAL must be positive")
	}

	backupRetentionDays, err := getInt("BACKUP_RETENTION_DAYS", 7)
	if err != nil {
		return nil, err
	}
	if backupRetentionDays < 0 {
		return nil, fmt.Errorf("BACKUP_RETENTION_DAYS must be non-negative")
	}
	usageRawRetentionDays, err := getInt("USAGE_RAW_RETENTION_DAYS", 0)
	if err != nil {
		return nil, err
	}
	if usageRawRetentionDays != 0 && usageRawRetentionDays < 90 {
		logrus.WithField("usage_raw_retention_days", usageRawRetentionDays).Warn("unsupported USAGE_RAW_RETENTION_DAYS; using 0 (archived events retained permanently)")
		usageRawRetentionDays = 0
	}
	logFileEnabled, err := getBool("LOG_FILE_ENABLED", true)
	if err != nil {
		return nil, err
	}
	logRetentionDays, err := getInt("LOG_RETENTION_DAYS", 7)
	if err != nil {
		return nil, err
	}
	if logRetentionDays < 0 {
		return nil, fmt.Errorf("LOG_RETENTION_DAYS must be non-negative")
	}

	authSessionTTL, err := getDuration("AUTH_SESSION_TTL", 7*24*time.Hour)
	if err != nil {
		return nil, err
	}
	if authSessionTTL <= 0 {
		return nil, fmt.Errorf("AUTH_SESSION_TTL must be positive")
	}

	rankingEnabled, err := getBool("RANKING_ENABLED", true)
	if err != nil {
		return nil, err
	}
	// 同步与上游参数全部来自 env-file 配置约定；coworker 安装独立于 incumbent，
	// 每个值都可独立调整而不影响主 Keeper。(ref: DL-010)
	syncInterval, err := getDuration("SYNC_INTERVAL", 60*time.Second)
	if err != nil {
		return nil, err
	}
	if syncInterval <= 0 {
		return nil, fmt.Errorf("SYNC_INTERVAL must be positive")
	}
	syncReadOverlap, err := getDuration("SYNC_READ_OVERLAP", 30*time.Minute)
	if err != nil {
		return nil, err
	}
	if syncReadOverlap <= 0 {
		return nil, fmt.Errorf("SYNC_READ_OVERLAP must be positive")
	}
	syncStaleAfter, err := getDuration("SYNC_STALE_AFTER", 15*time.Minute)
	if err != nil {
		return nil, err
	}
	if syncStaleAfter <= 0 {
		return nil, fmt.Errorf("SYNC_STALE_AFTER must be positive")
	}
	// 修复窗口默认关闭；显式开启时任何正窗口都合法，没有设计上限。
	syncRepairLookback, err := getDuration("SYNC_REPAIR_LOOKBACK", 0)
	if err != nil {
		return nil, err
	}
	if syncRepairLookback < 0 {
		return nil, fmt.Errorf("SYNC_REPAIR_LOOKBACK must be non-negative")
	}
	pricingStaleAfter, err := getDuration("PRICING_STALE_AFTER", 180*time.Second)
	if err != nil {
		return nil, err
	}
	if pricingStaleAfter <= 0 {
		return nil, fmt.Errorf("PRICING_STALE_AFTER must be positive")
	}
	coworkerRevalidateInterval, err := getDuration("COWORKER_REVALIDATE_INTERVAL", 60*time.Second)
	if err != nil {
		return nil, err
	}
	// 60 秒是重新验证间隔的硬上限而不是默认值：超出上限会放大密钥吊销
	// 生效窗口，配置直接拒绝启动，绝不静默钳制后继续。
	if coworkerRevalidateInterval <= 0 || coworkerRevalidateInterval > time.Minute {
		return nil, fmt.Errorf("COWORKER_REVALIDATE_INTERVAL must be positive and at most 60s")
	}
	connectedAccountsPageSize, err := getInt("CONNECTED_ACCOUNTS_PAGE_SIZE", 24)
	if err != nil {
		return nil, err
	}
	if connectedAccountsPageSize <= 0 {
		return nil, fmt.Errorf("CONNECTED_ACCOUNTS_PAGE_SIZE must be positive")
	}
	connectedAccountsMaxPages, err := getInt("CONNECTED_ACCOUNTS_MAX_PAGES", 84)
	if err != nil {
		return nil, err
	}
	if connectedAccountsMaxPages <= 0 {
		return nil, fmt.Errorf("CONNECTED_ACCOUNTS_MAX_PAGES must be positive")
	}
	connectedAccountsMaxAccounts, err := getInt("CONNECTED_ACCOUNTS_MAX_ACCOUNTS", 2000)
	if err != nil {
		return nil, err
	}
	if connectedAccountsMaxAccounts <= 0 {
		return nil, fmt.Errorf("CONNECTED_ACCOUNTS_MAX_ACCOUNTS must be positive")
	}

	authEnabledValue := strings.TrimSpace(os.Getenv("AUTH_ENABLED"))
	authEnabled, err := getBool("AUTH_ENABLED", true)
	if err != nil {
		return nil, err
	}
	hideAPIKeyPlaintext, err := getBool("HIDE_API_KEY_PLAINTEXT", false)
	if err != nil {
		return nil, err
	}
	trustedProxyCIDRs, err := getCIDRs("TRUSTED_PROXY_CIDRS")
	if err != nil {
		return nil, err
	}
	tlsEnabled, err := getBool("TLS_ENABLED", false)
	if err != nil {
		return nil, err
	}

	tlsSkipVerify, err := getBool("TLS_SKIP_VERIFY", false)
	if err != nil {
		return nil, err
	}

	redisQueueTLS, err := getBool("REDIS_QUEUE_TLS", false)
	if err != nil {
		return nil, err
	}
	cpaRequestLogAccessEnabled, err := getBool("CPA_REQUEST_LOG_ACCESS_ENABLED", false)
	if err != nil {
		return nil, err
	}

	appBasePath, err := normalizeBasePath(strings.TrimSpace(os.Getenv("APP_BASE_PATH")))
	if err != nil {
		return nil, fmt.Errorf("APP_BASE_PATH is invalid: %w", err)
	}
	if strings.TrimSpace(os.Getenv("AUTH_OIDC_ALLOWED_USERS")) != "" {
		return nil, fmt.Errorf("AUTH_OIDC_ALLOWED_USERS is no longer supported; migrate exact subjects to AUTH_OIDC_ALLOWED_SUBJECTS (JSON string array) or manage access at the identity provider before removing the old setting")
	}
	oidcEnabled, err := getBool("AUTH_OIDC_ENABLED", false)
	if err != nil {
		return nil, err
	}
	oidcPromptLogin, err := getBool("AUTH_OIDC_PROMPT_LOGIN", true)
	if err != nil {
		return nil, err
	}
	oidcSubjects, err := oidc.ParseAllowedSubjects(os.Getenv("AUTH_OIDC_ALLOWED_SUBJECTS"))
	if err != nil {
		return nil, err
	}
	oidcConfig := oidc.Config{
		Enabled: oidcEnabled, PromptLogin: oidcPromptLogin, Issuer: strings.TrimSpace(os.Getenv("AUTH_OIDC_ISSUER")),
		ClientID: strings.TrimSpace(os.Getenv("AUTH_OIDC_CLIENT_ID")), ClientSecret: strings.TrimSpace(os.Getenv("AUTH_OIDC_CLIENT_SECRET")),
		RedirectURL: strings.TrimSpace(os.Getenv("AUTH_OIDC_REDIRECT_URL")), AllowedSubjects: oidcSubjects,
	}
	if err := oidcConfig.Validate(appBasePath, authEnabled); err != nil {
		return nil, err
	}

	workDir := getString("WORK_DIR", DefaultWorkDir)

	cfg := &Config{
		AppHost:                       strings.TrimSpace(os.Getenv("APP_HOST")),
		AppPort:                       getString("APP_PORT", "8080"),
		AppBasePath:                   appBasePath,
		CPAPublicURL:                  strings.TrimSpace(os.Getenv("CPA_PUBLIC_URL")),
		TrustedProxyCIDRs:             trustedProxyCIDRs,
		TLSEnabled:                    tlsEnabled,
		TLSCertFile:                   strings.TrimSpace(os.Getenv("TLS_CERT_FILE")),
		TLSKeyFile:                    strings.TrimSpace(os.Getenv("TLS_KEY_FILE")),
		CPABaseURL:                    strings.TrimSpace(os.Getenv("CPA_BASE_URL")),
		CPAManagementKey:              strings.TrimSpace(os.Getenv("CPA_MANAGEMENT_KEY")),
		CPARequestLogAccessEnabled:    cpaRequestLogAccessEnabled,
		RedisQueueAddr:                strings.TrimSpace(os.Getenv("REDIS_QUEUE_ADDR")),
		RedisQueueTLS:                 redisQueueTLS,
		RedisQueueBatchSize:           redisQueueBatchSize,
		RedisQueueIdleInterval:        redisQueueIdleInterval,
		MetadataSyncInterval:          MetadataSyncIntervalDefault,
		QuotaRefreshWorkerLimit:       quotaRefreshWorkerLimit,
		QuotaUpstreamResponsesEnabled: quotaUpstreamResponsesEnabled,
		WorkDir:                       workDir,
		SQLitePath:                    filepath.Join(workDir, workDirDatabaseName),
		BackupEnabled:                 backupEnabled,
		BackupDir:                     filepath.Join(workDir, workDirBackupsName),
		BackupInterval:                backupInterval,
		BackupRetentionDays:           backupRetentionDays,
		RequestTimeout:                requestTimeout,
		TLSSkipVerify:                 tlsSkipVerify,
		LogLevel:                      getString("LOG_LEVEL", "info"),
		LogFileEnabled:                logFileEnabled,
		LogDir:                        filepath.Join(workDir, workDirLogsName),
		LogRetentionDays:              logRetentionDays,
		AuthEnabled:                   authEnabled,
		RankingEnabled:                rankingEnabled,
		LoginPassword:                 strings.TrimSpace(os.Getenv("LOGIN_PASSWORD")),
		AuthSessionTTL:                authSessionTTL,
		HideAPIKeyPlaintext:           hideAPIKeyPlaintext,
		UsageRawRetentionDays:         usageRawRetentionDays,
		OIDC:                          oidcConfig,

		MainSQLitePath:               strings.TrimSpace(os.Getenv("MAIN_SQLITE_PATH")),
		SyncInterval:                 syncInterval,
		SyncReadOverlap:              syncReadOverlap,
		SyncStaleAfter:               syncStaleAfter,
		SyncRepairLookback:           syncRepairLookback,
		PricingStaleAfter:            pricingStaleAfter,
		CoworkerRevalidateInterval:   coworkerRevalidateInterval,
		CreditManagerBaseURL:         strings.TrimSpace(os.Getenv("CREDIT_MANAGER_BASE_URL")),
		CreditManagerAdminKey:        strings.TrimSpace(os.Getenv("CREDIT_MANAGER_ADMIN_KEY")),
		ConnectedAccountsPageSize:    connectedAccountsPageSize,
		ConnectedAccountsMaxPages:    connectedAccountsMaxPages,
		ConnectedAccountsMaxAccounts: connectedAccountsMaxAccounts,
	}
	if appHost := strings.TrimSpace(options.AppHost); appHost != "" {
		cfg.AppHost = appHost
	}
	if cfg.CPABaseURL == "" {
		return nil, fmt.Errorf("CPA_BASE_URL is required")
	}
	if cfg.CPAManagementKey == "" {
		return nil, fmt.Errorf("CPA_MANAGEMENT_KEY is required")
	}
	if cfg.AuthEnabled {
		if cfg.LoginPassword == "" && authEnabledValue == "" {
			return nil, fmt.Errorf("AUTH_ENABLED is not set, so authentication defaults to true; LOGIN_PASSWORD is required")
		}
		if cfg.LoginPassword == "" {
			return nil, fmt.Errorf("LOGIN_PASSWORD is required when AUTH_ENABLED is true")
		}
		if cfg.LoginPassword == publicLoginPasswordPlaceholder {
			return nil, fmt.Errorf("LOGIN_PASSWORD must not use the public example value %q", publicLoginPasswordPlaceholder)
		}
	}
	if cfg.TLSEnabled {
		if cfg.TLSCertFile == "" {
			return nil, fmt.Errorf("TLS_CERT_FILE is required when TLS_ENABLED is true")
		}
		if cfg.TLSKeyFile == "" {
			return nil, fmt.Errorf("TLS_KEY_FILE is required when TLS_ENABLED is true")
		}
	}
	if cfg.OIDC.Enabled {
		issuer, _ := oidc.ParseEndpoint(cfg.OIDC.Issuer)
		callback, _ := oidc.ParseEndpoint(cfg.OIDC.RedirectURL)
		if issuer.Scheme == "http" || callback.Scheme == "http" {
			logrus.Warn("OIDC is configured with HTTP; identity traffic or Keeper cookies may be sent without transport encryption; HTTPS is recommended")
		}
	}
	// coworker 必填校验排在认证与 TLS 校验之后，保持既有错误优先级不被新增变量抢占。
	// 同一个二进制兼任 incumbent 与 coworker 两种部署角色：未配置任何 coworker
	// 上游变量时是 incumbent 升级路径，不强制新变量；只要配置了其中任意一个，
	// 就按 coworker 安装对待，缺失的变量必须逐个点名 fail-fast。(ref: DL-002, DL-010)
	coworkerConfigured := cfg.MainSQLitePath != "" || cfg.CreditManagerBaseURL != "" || cfg.CreditManagerAdminKey != ""
	if coworkerConfigured {
		// coworker 没有排行榜入口与 CPA 采集；显式 true 或继承的 incumbent 环境都不能重新开启。
		cfg.RankingEnabled = false
		// coworker 不向 CPA 请求 request log；继承的 incumbent 开关同样不能重新开启。
		cfg.CPARequestLogAccessEnabled = false
		// 启动期强制主库路径与 coworker 库分离：只读边界从配置加载就开始保证。(ref: DL-002)
		if cfg.MainSQLitePath == "" {
			return nil, fmt.Errorf("MAIN_SQLITE_PATH is required for coworker source sync")
		}
		if cfg.CreditManagerBaseURL == "" {
			return nil, fmt.Errorf("CREDIT_MANAGER_BASE_URL is required for coworker upstream access")
		}
		if cfg.CreditManagerAdminKey == "" {
			return nil, fmt.Errorf("CREDIT_MANAGER_ADMIN_KEY is required for server-side pricing and auth-quota access")
		}
		// coworker 的每条读取都依赖会话派生的 owner scope；关闭认证会让共享
		// 中间件跳过授权并把请求当作 admin，因此 coworker 安装必须 fail-closed。
		if !cfg.AuthEnabled {
			return nil, fmt.Errorf("AUTH_ENABLED=false is not allowed for coworker installs; authenticated sessions are required for per-key ownership")
		}
	}
	cfg.resolveRelativePaths(envBaseDir)
	if coworkerConfigured {
		// coworker 与 incumbent 的隔离是硬边界：同源同库会让只读调度器退化成直写主库。
		// 比较放在相对路径解析之后，并按真实文件身份判断，因为字符串相等会漏掉
		// Windows 大小写、junction、符号链接和硬链接别名。
		same, err := sameStorageFile(cfg.MainSQLitePath, cfg.SQLitePath)
		if err != nil {
			return nil, err
		}
		if same {
			return nil, fmt.Errorf("MAIN_SQLITE_PATH must differ from the coworker SQLite path")
		}
	}

	return cfg, nil
}

// sameStorageFile reports whether the two paths name the same storage object.
// It resolves everything it can (absolute form, parent symlinks) and, when both
// files already exist, falls back to filesystem identity so hard links and
// Windows junctions cannot slip past a string comparison.
func sameStorageFile(sourcePath, destinationPath string) (bool, error) {
	source, err := canonicalStoragePath(sourcePath)
	if err != nil {
		return false, err
	}
	destination, err := canonicalStoragePath(destinationPath)
	if err != nil {
		return false, err
	}
	if source == destination {
		return true, nil
	}
	sourceInfo, sourceErr := os.Stat(source)
	destinationInfo, destinationErr := os.Stat(destination)
	if sourceErr == nil && destinationErr == nil {
		return os.SameFile(sourceInfo, destinationInfo), nil
	}
	return false, nil
}

func canonicalStoragePath(value string) (string, error) {
	absolute, err := filepath.Abs(value)
	if err != nil {
		return "", fmt.Errorf("resolve storage path %q: %w", value, err)
	}
	absolute = filepath.Clean(absolute)
	// 文件不一定存在（首次安装），所以先解析父目录再拼回文件名。
	if resolvedParent, err := filepath.EvalSymlinks(filepath.Dir(absolute)); err == nil {
		absolute = filepath.Join(resolvedParent, filepath.Base(absolute))
	}
	// 末段自身也可能是符号链接（包括目标尚不存在的悬空链接）：只解析父目录
	// 会漏掉它，目标一旦在运行期被创建，只读源就可能指向 coworker 自己的库。
	// Readlink 只跟一级，配合父目录解析已覆盖部署中实际出现的链接形态。
	if target, err := os.Readlink(absolute); err == nil {
		if !filepath.IsAbs(target) {
			target = filepath.Join(filepath.Dir(absolute), target)
		}
		absolute = filepath.Clean(target)
		if resolvedParent, err := filepath.EvalSymlinks(filepath.Dir(absolute)); err == nil {
			absolute = filepath.Join(resolvedParent, filepath.Base(absolute))
		}
	}
	if runtime.GOOS == "windows" {
		absolute = strings.ToLower(absolute)
	}
	return absolute, nil
}

func applyProjectTimeZone() error {
	zoneName := strings.TrimSpace(os.Getenv("TZ"))
	if zoneName == "" {
		zoneName = DefaultTimeZone
		if err := os.Setenv("TZ", zoneName); err != nil {
			return fmt.Errorf("set default TZ: %w", err)
		}
	}
	location, err := time.LoadLocation(zoneName)
	if err != nil {
		return fmt.Errorf("TZ is invalid: %w", err)
	}
	time.Local = location
	return nil
}

func loadDotEnv(options LoadOptions) (string, error) {
	if strings.TrimSpace(options.EnvFile) != "" {
		return loadDotEnvFile(options.EnvFile, true)
	}

	cwd, err := os.Getwd()
	if err != nil {
		return "", fmt.Errorf("get working directory: %w", err)
	}
	if loaded, err := loadOptionalDotEnv(filepath.Join(cwd, ".env")); err != nil || loaded {
		if loaded {
			return cwd, err
		}
		return "", err
	}

	exeDir, err := executableDir()
	if err != nil {
		return "", fmt.Errorf("get executable directory: %w", err)
	}
	loaded, err := loadOptionalDotEnv(filepath.Join(exeDir, ".env"))
	if loaded {
		return exeDir, err
	}
	return "", err
}

func loadOptionalDotEnv(path string) (bool, error) {
	if _, err := os.Stat(path); err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return false, nil
		}
		return false, fmt.Errorf("stat .env: %w", err)
	}
	if err := godotenv.Overload(path); err != nil {
		return false, fmt.Errorf("load .env: %w", err)
	}
	return true, nil
}

func loadDotEnvFile(path string, required bool) (string, error) {
	if _, err := os.Stat(path); err != nil {
		if errors.Is(err, os.ErrNotExist) && !required {
			return "", nil
		}
		return "", fmt.Errorf("stat env file: %w", err)
	}
	if err := godotenv.Overload(path); err != nil {
		return "", fmt.Errorf("load env file: %w", err)
	}
	absolutePath, err := filepath.Abs(path)
	if err != nil {
		return "", fmt.Errorf("resolve env file path: %w", err)
	}
	return filepath.Dir(absolutePath), nil
}

func (cfg *Config) resolveRelativePaths(baseDir string) {
	if baseDir == "" {
		return
	}
	cfg.WorkDir = resolveRelativePath(baseDir, cfg.WorkDir)
	cfg.SQLitePath = resolveRelativePath(baseDir, cfg.SQLitePath)
	cfg.LogDir = resolveRelativePath(baseDir, cfg.LogDir)
	cfg.BackupDir = resolveRelativePath(baseDir, cfg.BackupDir)
	cfg.TLSCertFile = resolveRelativePath(baseDir, cfg.TLSCertFile)
	cfg.TLSKeyFile = resolveRelativePath(baseDir, cfg.TLSKeyFile)
	cfg.MainSQLitePath = resolveRelativePath(baseDir, cfg.MainSQLitePath)
}

func resolveRelativePath(baseDir, value string) string {
	if value == "" || filepath.IsAbs(value) {
		return value
	}
	return filepath.Join(baseDir, value)
}

func normalizeBasePath(value string) (string, error) {
	if value == "" || value == "/" {
		return "", nil
	}
	if !strings.HasPrefix(value, "/") {
		return "", fmt.Errorf("must start with '/'")
	}

	normalized := path.Clean(value)
	if normalized == "." || normalized == "/" {
		return "", nil
	}
	if !strings.HasPrefix(normalized, "/") {
		normalized = "/" + normalized
	}
	return normalized, nil
}

func getString(key, fallback string) string {
	value := strings.TrimSpace(os.Getenv(key))
	if value == "" {
		return fallback
	}
	return value
}

func getCIDRs(key string) ([]string, error) {
	value := strings.TrimSpace(os.Getenv(key))
	if value == "" {
		return nil, nil
	}

	parts := strings.Split(value, ",")
	result := make([]string, 0, len(parts))
	for _, part := range parts {
		candidate := strings.TrimSpace(part)
		if candidate == "" {
			return nil, fmt.Errorf("%s must contain non-empty CIDR values", key)
		}
		_, network, err := net.ParseCIDR(candidate)
		if err != nil {
			return nil, fmt.Errorf("%s contains invalid CIDR %q: %w", key, candidate, err)
		}
		ones, _ := network.Mask.Size()
		if ones == 0 {
			return nil, fmt.Errorf("%s must not trust every address via %q", key, candidate)
		}
		result = append(result, network.String())
	}
	return result, nil
}

func getDuration(key string, fallback time.Duration) (time.Duration, error) {
	value := strings.TrimSpace(os.Getenv(key))
	if value == "" {
		return fallback, nil
	}
	duration, err := time.ParseDuration(value)
	if err != nil {
		return 0, fmt.Errorf("%s must be a valid duration: %w", key, err)
	}
	return duration, nil
}

func getBool(key string, fallback bool) (bool, error) {
	value := strings.TrimSpace(os.Getenv(key))
	if value == "" {
		return fallback, nil
	}
	parsed, err := strconv.ParseBool(value)
	if err != nil {
		return false, fmt.Errorf("%s must be a valid bool: %w", key, err)
	}
	return parsed, nil
}

func getInt(key string, fallback int) (int, error) {
	value := strings.TrimSpace(os.Getenv(key))
	if value == "" {
		return fallback, nil
	}
	parsed, err := strconv.Atoi(value)
	if err != nil {
		return 0, fmt.Errorf("%s must be a valid integer: %w", key, err)
	}
	return parsed, nil
}
