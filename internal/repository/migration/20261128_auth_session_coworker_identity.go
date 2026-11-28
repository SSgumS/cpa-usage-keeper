package migration

import (
	"fmt"

	"cpa-usage-keeper/internal/entities"
	"gorm.io/gorm"
)

// addAuthSessionCoworkerIdentityMigration 持久化 coworker 会话的 cmk:<kid>
// 绑定；密钥材料本身永远不落库，只有 kid/principal 身份进入 auth_sessions。
// (ref: DL-004)
func addAuthSessionCoworkerIdentityMigration(tx *gorm.DB) error {
	if !tx.Migrator().HasTable(&entities.AuthSession{}) {
		return nil
	}
	for _, column := range []string{"CoworkerKID", "CoworkerPrincipal"} {
		if tx.Migrator().HasColumn(&entities.AuthSession{}, column) {
			continue
		}
		if err := tx.Migrator().AddColumn(&entities.AuthSession{}, column); err != nil {
			return fmt.Errorf("add auth_sessions.%s column: %w", column, err)
		}
	}
	return nil
}
