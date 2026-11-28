package coworkersync

import (
	"database/sql"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	_ "github.com/mattn/go-sqlite3"
)

// Snapshot access rules come from the phase-0 contract: only the three-file
// database copies may be opened, always on a per-test copy, because even WAL
// reads can mutate SHM and the originals must stay byte-stable evidence.
const (
	phase0KeeperSnapshotEnv        = "PHASE0_KEEPER_SNAPSHOT_DIR"
	phase0CreditManagerSnapshotEnv = "PHASE0_CREDIT_MANAGER_SNAPSHOT_DIR"
	phase0DefaultKeeperSnapshot    = "../../../.local/Snapshots/25-11/keeper"
	phase0DefaultCreditSnapshot    = "../../../.local/Snapshots/25-11/credit-manager"
)

// forbiddenSnapshotMarkers are sensitive artifact names the contract excludes
// from analysis; copying them would risk leaking key material into test output.
var forbiddenSnapshotMarkers = []string{"key-peppers", ".lock", ".handover", "auth.json"}

type snapshotCopy struct {
	dir    string
	dbPath string
}

// snapshotCopyFixture copies exactly the db/wal/shm trio into a per-test temp
// dir. Tests skip (not fail) when the snapshot is absent so the suite still
// runs outside the analysis workspace; the phase-0 gate requires a real run
// with snapshots present.
// The contract proofs built on this fixture anchor the sync design: DL-002
// (scheduler-only read boundary) and DL-003 (source identity stability).
func snapshotCopyFixture(t *testing.T, envKey, defaultDir, dbName string) snapshotCopy {
	t.Helper()
	for _, marker := range forbiddenSnapshotMarkers {
		if strings.Contains(dbName, marker) {
			t.Fatalf("snapshot fixture refuses sensitive artifact %q", dbName)
		}
	}
	sourceDir := strings.TrimSpace(os.Getenv(envKey))
	if sourceDir == "" {
		sourceDir = defaultDir
	}
	if _, err := os.Stat(filepath.Join(sourceDir, dbName)); err != nil {
		t.Skipf("phase-0 snapshot copy unavailable at %s: %v", sourceDir, err)
	}
	dir := t.TempDir()
	for _, suffix := range []string{"", "-wal", "-shm"} {
		src := filepath.Join(sourceDir, dbName+suffix)
		data, err := os.ReadFile(src)
		if err != nil {
			if suffix != "" && os.IsNotExist(err) {
				continue
			}
			t.Fatalf("read snapshot file %s: %v", src, err)
		}
		if err := os.WriteFile(filepath.Join(dir, dbName+suffix), data, 0o600); err != nil {
			t.Fatalf("stage snapshot copy: %v", err)
		}
	}
	return snapshotCopy{dir: dir, dbPath: filepath.Join(dir, dbName)}
}

// openReadOnly opens the staged copy read-only. Immutable mode is wrong here:
// the WAL holds current state and must be replayed, which is exactly why the
// fixture works on a copy rather than the original three files.
func (sc snapshotCopy) openReadOnly(t *testing.T) *sql.DB {
	t.Helper()
	dsn := fmt.Sprintf("file:%s?mode=ro", filepath.ToSlash(sc.dbPath))
	db, err := sql.Open("sqlite3", dsn)
	if err != nil {
		t.Fatalf("open snapshot copy: %v", err)
	}
	t.Cleanup(func() { db.Close() })
	return db
}

func keeperSnapshot(t *testing.T) snapshotCopy {
	t.Helper()
	return snapshotCopyFixture(t, phase0KeeperSnapshotEnv, phase0DefaultKeeperSnapshot, "app.db")
}

func creditManagerSnapshot(t *testing.T) snapshotCopy {
	t.Helper()
	return snapshotCopyFixture(t, phase0CreditManagerSnapshotEnv, phase0DefaultCreditSnapshot, "credit-manager.db")
}

// queryInt64 keeps assertions aggregate-only: statistics leave the temp dir,
// never raw rows, per the snapshot secrecy contract.
func queryInt64(t *testing.T, db *sql.DB, query string, args ...any) int64 {
	t.Helper()
	var value int64
	if err := db.QueryRow(query, args...).Scan(&value); err != nil {
		t.Fatalf("scalar query failed: %v", err)
	}
	return value
}
