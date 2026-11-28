package coworkersync

import (
	"context"
	"database/sql"
	"fmt"
	"os"
	"path/filepath"

	_ "github.com/mattn/go-sqlite3"
)

// BackupSnapshot stages a consistent copy of Main SQLite for initial backfill
// or affected-table reconcile only. Normal incremental runs never invoke it:
// steady-state reads go through the read-only connection directly.
type BackupSnapshot struct {
	Path    string
	cleanup func()
}

// NewBackupSnapshot produces the copy via VACUUM INTO, which is SQLite's
// online-backup equivalent: it reads the source consistently without
// mutating it and tolerates concurrent writers.
// (ref: DL-002)
func NewBackupSnapshot(ctx context.Context, reader *SourceReader) (*BackupSnapshot, error) {
	if reader == nil || reader.db == nil {
		return nil, fmt.Errorf("source reader is not configured")
	}
	dir, err := os.MkdirTemp("", "coworker-backfill-*")
	if err != nil {
		return nil, fmt.Errorf("create backfill staging dir: %w", err)
	}
	target := filepath.Join(dir, "main-copy.db")
	// VACUUM INTO writes only the target file; the source stays byte-identical,
	// preserving the read-only scheduler boundary during backfill.
	if _, err := reader.db.ExecContext(ctx, `VACUUM INTO ?`, target); err != nil {
		os.RemoveAll(dir)
		return nil, fmt.Errorf("stage online backup copy: %w", err)
	}
	return &BackupSnapshot{
		Path:    target,
		cleanup: func() { os.RemoveAll(dir) },
	}, nil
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
	// The copy is our own staging artifact, so schema validation is not
	// repeated here; ValidateSourceSchema already gated the live source.
	dsn := fmt.Sprintf("file:%s?mode=ro", s.Path)
	db, err := sql.Open("sqlite3", dsn)
	if err != nil {
		return nil, fmt.Errorf("open staged backup copy: %w", err)
	}
	db.SetMaxOpenConns(1)
	return &SourceReader{db: db}, nil
}
