package coworkersync

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"math"
	"os"
	"path/filepath"
	"strings"

	_ "github.com/mattn/go-sqlite3"
)

const (
	stagingMarkerName    = ".coworker-staging-marker"
	stagingMarkerContent = "coworker-staging-v1"
	stagingSubdir        = "coworker-staging"
)

// ErrStaging reports a refusal or failure of the private staging area before
// data can be copied.
var ErrStaging = errors.New("coworker staging refused")

// freeBytesProbe is injectable for tests; production uses the OS volume probe.
var freeBytesProbe = freeBytes

// stagingRoot returns the private staging root below WORK_DIR.
func stagingRoot(workDir string) string {
	return filepath.Join(strings.TrimSpace(workDir), "tmp", stagingSubdir)
}

// CleanupAbandonedStaging removes only staging directories carrying our
// ownership marker under WORK_DIR/tmp/coworker-staging. Foreign directories
// are never touched.
func CleanupAbandonedStaging(workDir string) error {
	root := stagingRoot(workDir)
	entries, err := os.ReadDir(root)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil
		}
		return fmt.Errorf("read staging root: %w", err)
	}
	for _, entry := range entries {
		if !entry.IsDir() {
			continue
		}
		dir := filepath.Join(root, entry.Name())
		marker, err := os.ReadFile(filepath.Join(dir, stagingMarkerName))
		if err != nil {
			continue
		}
		if strings.TrimSpace(string(marker)) != stagingMarkerContent {
			continue
		}
		if err := os.RemoveAll(dir); err != nil {
			return fmt.Errorf("remove abandoned staging dir %s: %w", entry.Name(), err)
		}
	}
	return nil
}

// BackupSnapshot stages a consistent copy of Main SQLite for initial backfill
// or affected-table reconcile only. Normal incremental runs never invoke it:
// steady-state reads go through the read-only connection directly.
type BackupSnapshot struct {
	Path    string
	dir     string
	cleanup func()
}

// NewBackupSnapshot produces the copy via VACUUM INTO, which is SQLite's
// online-backup equivalent: it reads the source consistently without
// mutating it and tolerates concurrent writers.
// (ref: DL-002, DL-011)
func NewBackupSnapshot(ctx context.Context, reader *SourceReader, workDir string) (*BackupSnapshot, error) {
	if reader == nil || reader.db == nil {
		return nil, fmt.Errorf("source reader is not configured")
	}
	if err := reader.requireEventSchema(); err != nil {
		return nil, err
	}
	if strings.TrimSpace(workDir) == "" {
		return nil, fmt.Errorf("%w: WORK_DIR is required for private staging", ErrStaging)
	}
	root := stagingRoot(workDir)
	if err := os.MkdirAll(filepath.Dir(root), 0o700); err != nil {
		return nil, fmt.Errorf("%w: create staging parent: %v", ErrStaging, err)
	}
	if err := ensureStagingSpace(ctx, reader, root); err != nil {
		return nil, err
	}
	if err := os.MkdirAll(root, 0o700); err != nil {
		return nil, fmt.Errorf("%w: create staging root: %v", ErrStaging, err)
	}
	dir, err := os.MkdirTemp(root, "backfill-*")
	if err != nil {
		return nil, fmt.Errorf("%w: create backfill staging dir: %v", ErrStaging, err)
	}
	cleanup := func() { _ = os.RemoveAll(dir) }
	markerPath := filepath.Join(dir, stagingMarkerName)
	if err := os.WriteFile(markerPath, []byte(stagingMarkerContent), 0o600); err != nil {
		cleanup()
		return nil, fmt.Errorf("%w: write staging marker: %v", ErrStaging, err)
	}
	target := filepath.Join(dir, "main-copy.db")
	// VACUUM INTO writes only the target file; the source stays byte-identical,
	// preserving the read-only scheduler boundary during backfill.
	if _, err := reader.db.ExecContext(ctx, `VACUUM INTO ?`, target); err != nil {
		cleanup()
		return nil, fmt.Errorf("stage online backup copy: %w", err)
	}
	_ = os.Chmod(target, 0o600)
	return &BackupSnapshot{
		Path:    target,
		dir:     dir,
		cleanup: cleanup,
	}, nil
}

// ensureStagingSpace refuses a staged copy unless the target volume holds at
// least 1.25x the Main database plus its WAL sidecar.
func ensureStagingSpace(ctx context.Context, reader *SourceReader, root string) error {
	dbPath := reader.sourceFilePath(ctx)
	if dbPath == "" {
		return nil
	}
	info, err := os.Stat(dbPath)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil
		}
		return fmt.Errorf("%w: inspect main database size: %v", ErrStaging, err)
	}
	total := info.Size()
	if walInfo, err := os.Stat(dbPath + "-wal"); err == nil {
		total += walInfo.Size()
	}
	required := uint64(math.Ceil(float64(total) * 1.25))
	probePath := root
	if _, err := os.Stat(root); err != nil {
		probePath = filepath.Dir(root)
	}
	available, err := freeBytesProbe(probePath)
	if err != nil {
		return fmt.Errorf("%w: probe free space at %s: %v", ErrStaging, probePath, err)
	}
	if available < required {
		return fmt.Errorf("%w: insufficient free space at %s: available %d bytes, need %d bytes (1.25x main db+wal)", ErrStaging, root, available, required)
	}
	return nil
}

func (s *BackupSnapshot) Close() {
	if s != nil && s.cleanup != nil {
		s.cleanup()
		s.cleanup = nil
	}
}

// OpenStagedCopy opens the staged copy read-only for bulk backfill scans.
func (s *BackupSnapshot) OpenStagedCopy() (*SourceReader, error) {
	if s == nil || s.Path == "" {
		return nil, fmt.Errorf("backup snapshot is not staged")
	}
	dsn := fmt.Sprintf("file:%s?mode=ro", s.Path)
	db, err := sql.Open("sqlite3", dsn)
	if err != nil {
		return nil, fmt.Errorf("open staged backup copy: %w", err)
	}
	db.SetMaxOpenConns(1)
	// NewBackupSnapshot copies only from a reader that passed ValidateSourceSchema,
	// so the staged copy inherits that validation instead of repeating it.
	staged := &SourceReader{db: db, path: s.Path}
	staged.eventSchemaValidated.Store(true)
	return staged, nil
}
