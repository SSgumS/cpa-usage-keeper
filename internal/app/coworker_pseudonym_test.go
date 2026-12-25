package app

import (
	"context"
	"path/filepath"
	"testing"

	"cpa-usage-keeper/internal/config"
	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/repository"
	"gorm.io/gorm"
)

func openCoworkerPseudonymTestDB(t *testing.T, path string) *gorm.DB {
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
	return db
}

func closeCoworkerPseudonymTestDB(t *testing.T, db *gorm.DB) {
	t.Helper()
	sqlDB, err := db.DB()
	if err != nil {
		t.Fatalf("database pool: %v", err)
	}
	if err := sqlDB.Close(); err != nil {
		t.Fatalf("close database: %v", err)
	}
}

// A restart reopens the same database, so the labels shown to coworkers must not change.
func TestCoworkerPseudonymSecretSurvivesRestart(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "coworker.db")

	first := openCoworkerPseudonymTestDB(t, path)
	before, err := loadCoworkerPseudonymizer(ctx, first)
	if err != nil {
		t.Fatalf("first load: %v", err)
	}
	wantSource := before.Source("coworker-key", "idx-oauth")
	wantFilter := before.FilterToken("coworker-key", "idx-oauth")
	closeCoworkerPseudonymTestDB(t, first)

	second := openCoworkerPseudonymTestDB(t, path)
	after, err := loadCoworkerPseudonymizer(ctx, second)
	if err != nil {
		t.Fatalf("load after restart: %v", err)
	}
	if got := after.Source("coworker-key", "idx-oauth"); got != wantSource {
		t.Fatalf("source label after restart = %q, want %q", got, wantSource)
	}
	if got := after.FilterToken("coworker-key", "idx-oauth"); got != wantFilter {
		t.Fatalf("filter token after restart changed")
	}
}

func TestCoworkerPseudonymSecretIsPerInstall(t *testing.T) {
	ctx := context.Background()
	first := openCoworkerPseudonymTestDB(t, filepath.Join(t.TempDir(), "first.db"))
	second := openCoworkerPseudonymTestDB(t, filepath.Join(t.TempDir(), "second.db"))
	firstLabels, err := loadCoworkerPseudonymizer(ctx, first)
	if err != nil {
		t.Fatalf("first install: %v", err)
	}
	secondLabels, err := loadCoworkerPseudonymizer(ctx, second)
	if err != nil {
		t.Fatalf("second install: %v", err)
	}
	if firstLabels.Source("coworker-key", "idx-oauth") == secondLabels.Source("coworker-key", "idx-oauth") {
		t.Fatal("two installs derived the same source label")
	}
}

func TestCoworkerPseudonymSecretRejectsCorruptStoredValue(t *testing.T) {
	ctx := context.Background()
	db := openCoworkerPseudonymTestDB(t, filepath.Join(t.TempDir(), "corrupt.db"))
	notAString := "123"
	if _, err := repository.UpsertAppSetting(ctx, db, entities.AppSetting{SettingKey: coworkerPseudonymSecretSetting, ValueType: entities.AppSettingValueTypeJSON, Value: &notAString}); err != nil {
		t.Fatal(err)
	}
	if _, err := loadCoworkerPseudonymizer(ctx, db); err == nil {
		t.Fatal("loadCoworkerPseudonymizer accepted a stored value that is not a string")
	}
	tooShort := `"abc"`
	if _, err := repository.UpsertAppSetting(ctx, db, entities.AppSetting{SettingKey: coworkerPseudonymSecretSetting, ValueType: entities.AppSettingValueTypeJSON, Value: &tooShort}); err != nil {
		t.Fatal(err)
	}
	if _, err := loadCoworkerPseudonymizer(ctx, db); err == nil {
		t.Fatal("loadCoworkerPseudonymizer accepted a secret shorter than 32 bytes")
	}
}
