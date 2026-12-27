package api

import (
	"context"
	"errors"
	"fmt"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"cpa-usage-keeper/internal/config"
	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/repository"
	"gorm.io/gorm"
)

func openAccountNameTestDB(t *testing.T, path string) *gorm.DB {
	t.Helper()
	db, err := repository.OpenDatabase(config.Config{SQLitePath: path})
	if err != nil {
		t.Fatalf("OpenDatabase: %v", err)
	}
	sqlDB, err := db.DB()
	if err != nil {
		t.Fatalf("database pool: %v", err)
	}
	t.Cleanup(func() { _ = sqlDB.Close() })
	if err := db.AutoMigrate(&entities.UsageEvent{}, &entities.UsageEventArchive{}); err != nil {
		t.Fatalf("migrate: %v", err)
	}
	return db
}

func loadAccountNames(t *testing.T, db *gorm.DB) *CoworkerAccountNames {
	t.Helper()
	names, err := LoadCoworkerAccountNames(context.Background(), db)
	if err != nil {
		t.Fatalf("LoadCoworkerAccountNames: %v", err)
	}
	return names
}

func newTestAccountNames(t *testing.T, refs ...CoworkerAccountRef) *CoworkerAccountNames {
	t.Helper()
	names := loadAccountNames(t, openAccountNameTestDB(t, filepath.Join(t.TempDir(), "names.db")))
	if err := names.Ensure(context.Background(), refs); err != nil {
		t.Fatalf("Ensure: %v", err)
	}
	return names
}

func seedIdentity(t *testing.T, db *gorm.DB, id int64, authIndex, provider string, deleted bool) {
	t.Helper()
	row := entities.UsageIdentity{ID: id, AuthType: entities.UsageIdentityAuthTypeCredential, Identity: authIndex, Type: provider, Name: "private-" + authIndex + "@example.test", IsDeleted: deleted}
	if err := db.Create(&row).Error; err != nil {
		t.Fatalf("seed identity: %v", err)
	}
}

func assertAccountNames(t *testing.T, names *CoworkerAccountNames, want map[string]string) {
	t.Helper()
	for authIndex, name := range want {
		if got := names.Name(authIndex); got != name {
			t.Fatalf("Name(%q) = %q, want %q", authIndex, got, name)
		}
	}
}

func TestCoworkerAccountNamesNumberActiveBeforeDeletedAndStayStable(t *testing.T) {
	path := filepath.Join(t.TempDir(), "names.db")
	db := openAccountNameTestDB(t, path)
	seedIdentity(t, db, 1, "old", "claude", true)
	seedIdentity(t, db, 2, "first", "claude", false)
	seedIdentity(t, db, 3, "second", "claude", false)
	seedIdentity(t, db, 4, "kimi-a", "kimi", false)
	seedIdentity(t, db, 5, "kimi-b", "kimi-ai", false)
	seedIdentity(t, db, 6, "compat", "openai", false)
	seedIdentity(t, db, 7, "odd", "private-provider-name", false)
	want := map[string]string{
		"first": "Claude 1", "second": "Claude 2", "old": "Claude 3",
		"kimi-a": "Kimi 1", "kimi-b": "Kimi 2", "compat": "OpenAI-compatible 1", "odd": "AI provider 1",
		"": "Unattributed", " ": "Unattributed", "never-seen": "New account",
	}
	assertAccountNames(t, loadAccountNames(t, db), want)

	if err := db.Where("id IN ?", []int64{2, 3}).Delete(&entities.UsageIdentity{}).Error; err != nil {
		t.Fatal(err)
	}
	seedIdentity(t, db, 8, "new", "claude", false)
	want["new"] = "Claude 4"
	assertAccountNames(t, loadAccountNames(t, db), want)
}

func TestCoworkerAccountNamesShareOpenAICompatibleSequence(t *testing.T) {
	names := newTestAccountNames(t,
		CoworkerAccountRef{AuthIndex: "a", Provider: "openai-compatibility"},
		CoworkerAccountRef{AuthIndex: "b", Provider: "openai"},
		CoworkerAccountRef{AuthIndex: "", Provider: "claude"},
		CoworkerAccountRef{AuthIndex: "a", Provider: "claude"},
		CoworkerAccountRef{AuthIndex: "g", Provider: "google-ultra"},
	)
	assertAccountNames(t, names, map[string]string{"a": "OpenAI-compatible 1", "b": "OpenAI-compatible 2", "g": "Google Ultra 1"})
}

func TestCoworkerAccountNamesCoverHistoryOnlyAccounts(t *testing.T) {
	db := openAccountNameTestDB(t, filepath.Join(t.TempDir(), "names.db"))
	day := time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC)
	for index, authIndex := range []string{"known", "hot", "archived", ""} {
		stat := entities.UsageOverviewDailyStat{BucketStart: day.AddDate(0, 0, index), APIGroupKey: "k", Model: "m", AuthIndex: authIndex, CreatedAt: day, UpdatedAt: day}
		if err := db.Create(&stat).Error; err != nil {
			t.Fatalf("seed stat: %v", err)
		}
	}
	seedIdentity(t, db, 1, "known", "claude", false)
	if err := db.Create(&entities.UsageEvent{ID: 1, AuthIndex: "hot", Provider: "claude", Timestamp: day}).Error; err != nil {
		t.Fatal(err)
	}
	if err := db.Create(&entities.UsageEventArchive{ID: 2, AuthIndex: "archived", Provider: "private-provider-name", ExecutorType: "OpenAICompatExecutor", Timestamp: day}).Error; err != nil {
		t.Fatal(err)
	}
	assertAccountNames(t, loadAccountNames(t, db), map[string]string{"known": "Claude 1", "hot": "Claude 2", "archived": "OpenAI-compatible 1"})
}

// Events from before the executor column are blank and cannot tell a compatible
// key from the provider it is named after.
func TestCoworkerAccountNamesPreferAConclusiveHistoryEvent(t *testing.T) {
	db := openAccountNameTestDB(t, filepath.Join(t.TempDir(), "names.db"))
	day := time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC)
	for index, authIndex := range []string{"mixed", "split", "blank"} {
		stat := entities.UsageOverviewDailyStat{BucketStart: day.AddDate(0, 0, index), APIGroupKey: "k", Model: "m", AuthIndex: authIndex, CreatedAt: day, UpdatedAt: day}
		if err := db.Create(&stat).Error; err != nil {
			t.Fatalf("seed stat: %v", err)
		}
	}
	hot := []entities.UsageEvent{
		{ID: 1, AuthIndex: "mixed"},
		{ID: 2, AuthIndex: "mixed", ExecutorType: "OpenAICompatExecutor"},
		{ID: 3, AuthIndex: "split"},
		{ID: 4, AuthIndex: "blank"},
	}
	for _, event := range hot {
		event.Provider, event.Timestamp = "qwen", day
		if err := db.Create(&event).Error; err != nil {
			t.Fatal(err)
		}
	}
	if err := db.Create(&entities.UsageEventArchive{ID: 5, AuthIndex: "split", Provider: "qwen", ExecutorType: "OpenAICompatExecutor", Timestamp: day}).Error; err != nil {
		t.Fatal(err)
	}
	assertAccountNames(t, loadAccountNames(t, db), map[string]string{"mixed": "OpenAI-compatible 1", "split": "OpenAI-compatible 2", "blank": "Qwen 1"})
}

func TestCoworkerAccountNamesRejectUndecodableSetting(t *testing.T) {
	for _, stored := range []string{`{`, `[]`, `null`, `{"a":{"brand":"","number":1}}`, `{"a":{"brand":"Claude","number":0}}`} {
		t.Run(stored, func(t *testing.T) {
			db := openAccountNameTestDB(t, filepath.Join(t.TempDir(), "names.db"))
			value := stored
			if _, err := repository.UpsertAppSetting(context.Background(), db, entities.AppSetting{SettingKey: coworkerAccountNamesSetting, ValueType: entities.AppSettingValueTypeJSON, Value: &value}); err != nil {
				t.Fatal(err)
			}
			_, err := LoadCoworkerAccountNames(context.Background(), db)
			if err == nil || !strings.Contains(err.Error(), coworkerAccountNamesSetting) {
				t.Fatalf("error = %v, want one that names the setting", err)
			}
			setting, _, err := repository.GetAppSetting(context.Background(), db, coworkerAccountNamesSetting)
			if err != nil || setting.Value == nil || *setting.Value != stored {
				t.Fatalf("stored value was changed: %v %v", setting.Value, err)
			}
		})
	}
}

func TestCoworkerAccountNamesKeepOldSetWhenStoringFails(t *testing.T) {
	db := openAccountNameTestDB(t, filepath.Join(t.TempDir(), "names.db"))
	names := loadAccountNames(t, db)
	ctx := context.Background()
	if err := names.Ensure(ctx, []CoworkerAccountRef{{AuthIndex: "a", Provider: "claude"}}); err != nil {
		t.Fatal(err)
	}
	failure := errors.New("disk full")
	if err := db.Callback().Create().Before("gorm:create").Register("test:fail", func(tx *gorm.DB) { _ = tx.AddError(failure) }); err != nil {
		t.Fatal(err)
	}
	if err := names.Ensure(ctx, []CoworkerAccountRef{{AuthIndex: "b", Provider: "claude"}}); !errors.Is(err, failure) {
		t.Fatalf("Ensure error = %v, want the write failure", err)
	}
	assertAccountNames(t, names, map[string]string{"a": "Claude 1", "b": "New account"})
}

func TestCoworkerAccountNamesAreSafeUnderParallelUse(t *testing.T) {
	names := newTestAccountNames(t)
	var wait sync.WaitGroup
	for worker := range 8 {
		wait.Add(1)
		go func() {
			defer wait.Done()
			authIndex := fmt.Sprintf("a%d", worker)
			if err := names.Ensure(context.Background(), []CoworkerAccountRef{{AuthIndex: authIndex, Provider: "claude"}, {AuthIndex: "shared", Provider: "codex"}}); err != nil {
				t.Error(err)
			}
			_ = names.Name(authIndex)
		}()
	}
	wait.Wait()
	seen := map[string]bool{}
	for worker := range 8 {
		seen[names.Name(fmt.Sprintf("a%d", worker))] = true
	}
	if len(seen) != 8 || names.Name("shared") != "Codex 1" {
		t.Fatalf("names = %v, shared = %q", seen, names.Name("shared"))
	}
}

func TestCoworkerAccountCardBackendLabelsAndOrder(t *testing.T) {
	names := newTestAccountNames(t,
		CoworkerAccountRef{AuthIndex: "c1", Provider: "openai"},
		CoworkerAccountRef{AuthIndex: "c2", Provider: "openai"},
	)
	if got := names.CardName("c1", "openai-compatibility/acct-1"); got != "OpenAI-compatible 1" {
		t.Fatalf("card = %q", got)
	}
	for provider, want := range map[string]string{"claude": "Claude", "acct-0123456789": "AI provider"} {
		if got := names.CardName("", provider); got != want {
			t.Fatalf("card for %q = %q, want %q", provider, got, want)
		}
	}
	if got := names.BackendLabel("openai-compatibility/acct-1", []string{"c2", "unnamed", "c1"}); got != "OpenAI-compatible 1, OpenAI-compatible 2" {
		t.Fatalf("group label = %q", got)
	}
	if got := names.BackendLabel("openai-compatibility/acct-1", nil); got != "OpenAI-compatible" {
		t.Fatalf("unnamed group label = %q", got)
	}
	if got := names.BackendLabel("claude", []string{"c1"}); got != "Claude" {
		t.Fatalf("brand label = %q", got)
	}
	ordered := []string{"AI provider", "Claude", "Claude 2", "Claude 10", "Codex 1"}
	for index := 1; index < len(ordered); index++ {
		if compareCoworkerNames(ordered[index-1], ordered[index]) >= 0 || compareCoworkerNames(ordered[index], ordered[index-1]) <= 0 {
			t.Fatalf("order of %q and %q is wrong", ordered[index-1], ordered[index])
		}
	}
}
