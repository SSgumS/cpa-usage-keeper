package test

import (
	"testing"

	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/repository/migration"
)

const coworkerKeyAuthorityMigrationVersion = "20261216_coworker_cost_status_and_key_authority"

// The coworker cost status migration must add a nullable cost_status column to
// both event tables on a pre-existing database without rewriting history, create
// the three key-authority tables, and stay idempotent across repeated runs.
func TestCoworkerCostStatusAndKeyAuthorityMigrationOnExistingDatabase(t *testing.T) {
	db := openUnmigratedTestDatabase(t)
	for _, table := range []string{"usage_events", "usage_events_archive"} {
		for _, statement := range []string{
			"CREATE TABLE " + table + " (id INTEGER PRIMARY KEY, cost_usd REAL, cost_available NUMERIC)",
			"INSERT INTO " + table + " VALUES (1, 1.25, 1)",
		} {
			if err := db.Exec(statement).Error; err != nil {
				t.Fatalf("seed %s: %v", table, err)
			}
		}
	}

	runOnlyMigration(t, db, coworkerKeyAuthorityMigrationVersion)

	for _, table := range []string{"usage_events", "usage_events_archive"} {
		if !db.Migrator().HasColumn(table, "cost_status") {
			t.Fatalf("expected %s.cost_status column", table)
		}
		var row struct {
			CostUSD       *float64
			CostAvailable *bool
			CostStatus    *string `gorm:"column:cost_status"`
		}
		if err := db.Table(table).Take(&row).Error; err != nil {
			t.Fatalf("load %s row: %v", table, err)
		}
		if row.CostUSD == nil || *row.CostUSD != 1.25 || row.CostAvailable == nil || !*row.CostAvailable || row.CostStatus != nil {
			t.Fatalf("%s row changed: %+v", table, row)
		}
	}
	for _, table := range []string{"coworker_key_inventory", "coworker_key_inventory_meta", "coworker_key_verifiers"} {
		if !db.Migrator().HasTable(table) {
			t.Fatalf("expected table %s", table)
		}
	}

	// A second pending run must succeed without recreating or altering anything.
	runOnlyMigration(t, db, coworkerKeyAuthorityMigrationVersion)
	if !db.Migrator().HasColumn("usage_events", "cost_status") {
		t.Fatal("expected usage_events.cost_status after re-run")
	}
	if !db.Migrator().HasTable("coworker_key_verifiers") {
		t.Fatal("expected coworker_key_verifiers after re-run")
	}
}

// The archive table may be absent on partial legacy databases; the migration
// skips it rather than failing.
func TestCoworkerCostStatusAndKeyAuthorityMigrationSkipsAbsentArchive(t *testing.T) {
	db := openUnmigratedTestDatabase(t)
	if err := db.Exec("CREATE TABLE usage_events (id INTEGER PRIMARY KEY)").Error; err != nil {
		t.Fatalf("seed usage_events: %v", err)
	}

	runOnlyMigration(t, db, coworkerKeyAuthorityMigrationVersion)

	if !db.Migrator().HasColumn("usage_events", "cost_status") {
		t.Fatal("expected usage_events.cost_status column")
	}
	if db.Migrator().HasTable("usage_events_archive") {
		t.Fatal("did not expect usage_events_archive to be created")
	}
}

// A fresh database created through AutoMigrate already carries cost_status and
// the three key-authority tables; the pending migration is a no-op.
func TestCoworkerCostStatusAndKeyAuthorityMigrationOnFreshDatabase(t *testing.T) {
	db := openUnmigratedTestDatabase(t)
	if err := db.AutoMigrate(entities.All()...); err != nil {
		t.Fatalf("AutoMigrate fresh database: %v", err)
	}
	if err := migration.MarkAllAsApplied(db); err != nil {
		t.Fatalf("mark migrations applied: %v", err)
	}
	if err := db.Exec("DELETE FROM schema_migrations WHERE version = ?", coworkerKeyAuthorityMigrationVersion).Error; err != nil {
		t.Fatalf("make migration pending: %v", err)
	}
	if err := migration.Run(db); err != nil {
		t.Fatalf("Run on fresh database: %v", err)
	}

	for _, column := range []string{"cost_status"} {
		if !db.Migrator().HasColumn(&entities.UsageEvent{}, column) {
			t.Fatalf("expected usage_events.%s column", column)
		}
		if !db.Migrator().HasColumn(&entities.UsageEventArchive{}, column) {
			t.Fatalf("expected usage_events_archive.%s column", column)
		}
	}
	for _, table := range []string{"coworker_key_inventory", "coworker_key_inventory_meta", "coworker_key_verifiers"} {
		if !db.Migrator().HasTable(table) {
			t.Fatalf("expected table %s", table)
		}
	}
}
