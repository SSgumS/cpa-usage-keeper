package test

import (
	"database/sql"
	"fmt"
	"path/filepath"
	"testing"
	"time"

	"cpa-usage-keeper/internal/config"
	"cpa-usage-keeper/internal/entities"
	_ "github.com/mattn/go-sqlite3"
)

func TestNewWithConfigKeepsMemoryDatabaseOnOriginalSinglePool(t *testing.T) {
	// 三种受支持内存 DSN 都必须保持旧单池语义，不能依赖 SQLite 官方不推荐的 shared-cache 拆池。
	for name, databasePath := range map[string]string{
		"anonymous":   ":memory:",
		"memory_uri":  "file:keeper-memory-uri?mode=memory&cache=shared",
		"special_uri": "file::memory:?cache=shared",
	} {
		t.Run(name, func(t *testing.T) {
			cfg := databasePoolTestConfig(t, databasePath)
			application := newInitializedApp(t, cfg)

			// 断言：内存库不能打开第二个 reader，避免产生独立空库或引入 shared-cache 锁语义。
			if application.ReadDB == nil || application.ReadDB != application.DB {
				t.Fatalf("expected memory database to reuse writer pool, write=%p read=%p", application.DB, application.ReadDB)
			}
			event := entities.UsageEvent{EventKey: "memory-read-pool-" + name, Model: "model-a", Timestamp: time.Now()}
			if err := application.DB.Create(&event).Error; err != nil {
				t.Fatalf("write memory usage event: %v", err)
			}
			var count int64
			if err := application.ReadDB.Model(&entities.UsageEvent{}).Where("event_key = ?", event.EventKey).Count(&count).Error; err != nil {
				t.Fatalf("read memory usage event: %v", err)
			}
			if count != 1 {
				t.Fatalf("expected memory reader to observe writer data, got %d rows", count)
			}

			// 执行：同一池被两个 App 字段引用时，统一关闭入口必须只关闭一次并保持幂等。
			if err := application.Close(); err != nil {
				t.Fatalf("first Close returned error: %v", err)
			}
			if err := application.Close(); err != nil {
				t.Fatalf("second Close returned error: %v", err)
			}
		})
	}
}

func databasePoolTestConfig(t *testing.T, databasePath string) config.Config {
	t.Helper()
	// App 测试只构造本地资源，不启动 HTTP listener 或任何远端后台任务。
	return config.Config{
		AppPort:                "invalid-port",
		CPABaseURL:             "https://cpa.example.com",
		CPAManagementKey:       "secret",
		RedisQueueIdleInterval: time.Second,
		MetadataSyncInterval:   30 * time.Second,
		SQLitePath:             databasePath,
		RequestTimeout:         5 * time.Second,
		LogLevel:               "info",
		LogFileEnabled:         false,
		LogRetentionDays:       7,
		// coworker source sync 在装配期强制打开主库只读连接并校验 schema；
		// 测试夹具给出最小 pinned 形态，让启动 wiring 走真实路径。
		MainSQLitePath:        createCoworkerSourceFixture(t),
		SyncInterval:          time.Minute,
		SyncReadOverlap:       30 * time.Minute,
		SyncStaleAfter:        15 * time.Minute,
		PricingStaleAfter:     180 * time.Second,
		CreditManagerBaseURL:  "https://cpa.example.com",
		CreditManagerAdminKey: "secret",
	}
}

// createCoworkerSourceFixture 写入满足 pinned lineage 校验的最小主库：
// 必备列、usage_identities 与至少 77 条 migration 证据，事件数据保持为空。
func createCoworkerSourceFixture(t *testing.T) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "main-source.db")
	db, err := sql.Open("sqlite3", fmt.Sprintf("file:%s", path))
	if err != nil {
		t.Fatalf("open coworker source fixture: %v", err)
	}
	defer db.Close()
	statements := []string{
		`CREATE TABLE usage_events (
			id INTEGER PRIMARY KEY,
			timestamp TEXT, created_at TEXT, api_group_key TEXT, access_provider TEXT, provider TEXT,
			endpoint TEXT, auth_type TEXT, request_id TEXT, session_id TEXT, client_ip TEXT, user_agent TEXT,
			model TEXT, response_model TEXT, service_tier TEXT, effective_service_tier TEXT, auth_index TEXT,
			failed INTEGER, status_code INTEGER, latency_ms INTEGER, input_tokens INTEGER, output_tokens INTEGER,
			reasoning_tokens INTEGER, cached_tokens INTEGER, cache_read_tokens INTEGER, cache_creation_tokens INTEGER,
			total_tokens INTEGER, cost_usd REAL, cost_available INTEGER, source TEXT, stream INTEGER, generate INTEGER,
			reasoning_effort TEXT, executor_type TEXT, is_native_key INTEGER
		)`,
		`CREATE TABLE usage_identities (id INTEGER PRIMARY KEY, name TEXT, auth_type INTEGER, identity TEXT, type TEXT, provider TEXT, lookup_key TEXT)`,
		`CREATE TABLE schema_migrations (version TEXT PRIMARY KEY, applied_at DATETIME NOT NULL)`,
	}
	for _, statement := range statements {
		if _, err := db.Exec(statement); err != nil {
			t.Fatalf("create coworker source fixture schema: %v", err)
		}
	}
	for i := 0; i < 77; i++ {
		if _, err := db.Exec(`INSERT INTO schema_migrations (version, applied_at) VALUES (?, ?)`,
			fmt.Sprintf("2026%05d_pinned", i), time.Now()); err != nil {
			t.Fatalf("seed coworker source fixture ledger: %v", err)
		}
	}
	return path
}
