package app

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"fmt"

	"cpa-usage-keeper/internal/coworkerupstream"
	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/repository"
	"gorm.io/gorm"
)

const (
	coworkerPseudonymSecretSetting = "coworker.pseudonym_secret"
	coworkerPseudonymSecretBytes   = 32
)

// loadCoworkerPseudonymizer returns the per-install key behind every coworker-visible label.
// The key is created once and kept in app_settings, which the sync never copies from main,
// so labels stay the same across restarts and never leave this database.
func loadCoworkerPseudonymizer(ctx context.Context, db *gorm.DB) (*coworkerupstream.Pseudonymizer, error) {
	setting, found, err := repository.GetAppSetting(ctx, db, coworkerPseudonymSecretSetting)
	if err != nil {
		return nil, fmt.Errorf("load coworker pseudonym secret: %w", err)
	}
	if found && setting.Value != nil {
		var secret string
		if err := json.Unmarshal([]byte(*setting.Value), &secret); err != nil {
			return nil, fmt.Errorf("decode coworker pseudonym secret: %w", err)
		}
		return coworkerupstream.NewPseudonymizer([]byte(secret))
	}
	raw := make([]byte, coworkerPseudonymSecretBytes)
	if _, err := rand.Read(raw); err != nil {
		return nil, fmt.Errorf("generate coworker pseudonym secret: %w", err)
	}
	secret := hex.EncodeToString(raw)
	encoded, err := json.Marshal(secret)
	if err != nil {
		return nil, fmt.Errorf("encode coworker pseudonym secret: %w", err)
	}
	value := string(encoded)
	if _, err := repository.UpsertAppSetting(ctx, db, entities.AppSetting{
		SettingKey: coworkerPseudonymSecretSetting,
		ValueType:  entities.AppSettingValueTypeJSON,
		Value:      &value,
	}); err != nil {
		return nil, fmt.Errorf("store coworker pseudonym secret: %w", err)
	}
	return coworkerupstream.NewPseudonymizer([]byte(secret))
}
