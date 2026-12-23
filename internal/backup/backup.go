package backup

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"cpa-usage-keeper/internal/helper"
	"github.com/mattn/go-sqlite3"
)

type Writer struct {
	dir string
}

func NewWriter(dir string) *Writer {
	return &Writer{dir: strings.TrimSpace(dir)}
}

func (w *Writer) WriteDatabase(ctx context.Context, db *sql.DB, backupAt time.Time) (string, error) {
	if w == nil {
		return "", fmt.Errorf("backup writer is nil")
	}
	if w.dir == "" {
		return "", fmt.Errorf("backup directory is required")
	}
	if db == nil {
		return "", fmt.Errorf("database is required")
	}

	stamp := backupAt.In(time.Local)
	if stamp.IsZero() {
		stamp = time.Now().In(time.Local)
	}
	dayDir := filepath.Join(w.dir, stamp.Format("2006-01-02"))
	if err := os.MkdirAll(dayDir, 0o700); err != nil {
		return "", fmt.Errorf("create backup directory: %w", err)
	}
	if err := os.Chmod(dayDir, 0o700); err != nil {
		return "", fmt.Errorf("restrict backup directory permissions: %w", err)
	}

	fileName := fmt.Sprintf("database_%s.db", stamp.Format("20060102T150405.000000000"))
	fullPath := filepath.Join(dayDir, fileName)
	tempPath := fullPath + ".tmp"
	_ = os.Remove(tempPath)
	if err := copySQLiteDatabase(ctx, db, tempPath); err != nil {
		_ = os.Remove(tempPath)
		return "", err
	}
	if err := os.Chmod(tempPath, 0o600); err != nil {
		_ = os.Remove(tempPath)
		return "", fmt.Errorf("restrict backup file permissions: %w", err)
	}
	if err := os.Rename(tempPath, fullPath); err != nil {
		_ = os.Remove(tempPath)
		return "", fmt.Errorf("finalize backup file: %w", err)
	}
	return fullPath, nil
}

// CopyDatabaseFile 把源数据库复制为 destPath 处的单个文件，并在重命名前通过 integrity_check。
// 源以只读 URI 打开且不经过 internal/repository 或 internal/app，因为它们会执行迁移并改写数据库。
// 复制结果先写入 destPath.partial（权限 0600），任何失败或取消都会删除 .partial 与 .partial-journal。
func CopyDatabaseFile(ctx context.Context, sourcePath, destPath string) error {
	absoluteSource, err := filepath.Abs(sourcePath)
	if err != nil {
		return fmt.Errorf("resolve source database path: %w", err)
	}
	absoluteDest, err := filepath.Abs(destPath)
	if err != nil {
		return fmt.Errorf("resolve backup destination path: %w", err)
	}
	if _, err := os.Lstat(absoluteDest); err == nil {
		return fmt.Errorf("backup destination already exists: %s", absoluteDest)
	} else if !errors.Is(err, os.ErrNotExist) {
		return fmt.Errorf("check backup destination: %w", err)
	}

	partialPath := absoluteDest + ".partial"
	partialFile, err := os.OpenFile(partialPath, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o600)
	if err != nil {
		return fmt.Errorf("create backup partial file: %w", err)
	}
	if err := partialFile.Close(); err != nil {
		return errors.Join(fmt.Errorf("close backup partial file: %w", err), removePartialFiles(partialPath))
	}

	if err := copyVerifiedDatabase(ctx, absoluteSource, partialPath); err != nil {
		return errors.Join(err, removePartialFiles(partialPath))
	}
	if err := os.Rename(partialPath, absoluteDest); err != nil {
		return errors.Join(fmt.Errorf("finalize backup file: %w", err), removePartialFiles(partialPath))
	}
	return nil
}

func copyVerifiedDatabase(ctx context.Context, absoluteSource, partialPath string) error {
	sourceDB, err := sql.Open("sqlite3", helper.BuildSQLiteFileURI(absoluteSource)+"?mode=ro&_query_only=on&_busy_timeout=5000")
	if err != nil {
		return fmt.Errorf("open source database: %w", err)
	}
	defer sourceDB.Close()
	if err := copySQLiteDatabase(ctx, sourceDB, partialPath); err != nil {
		return err
	}
	return checkBackupIntegrity(ctx, partialPath)
}

// immutable=1 阻止 SQLite 在副本旁创建 -wal 与 -shm，检查后目录中只保留副本本身。
func checkBackupIntegrity(ctx context.Context, path string) error {
	checkDB, err := sql.Open("sqlite3", helper.BuildSQLiteFileURI(path)+"?mode=ro&immutable=1")
	if err != nil {
		return fmt.Errorf("open backup for integrity check: %w", err)
	}
	defer checkDB.Close()
	var result string
	if err := checkDB.QueryRowContext(ctx, `PRAGMA integrity_check`).Scan(&result); err != nil {
		return fmt.Errorf("run backup integrity check: %w", err)
	}
	if result != "ok" {
		return fmt.Errorf("backup integrity check failed: %s", result)
	}
	return nil
}

func removePartialFiles(partialPath string) error {
	var removeErr error
	for _, path := range []string{partialPath, partialPath + "-journal"} {
		if err := os.Remove(path); err != nil && !errors.Is(err, os.ErrNotExist) {
			removeErr = errors.Join(removeErr, fmt.Errorf("remove backup partial file %s: %w", path, err))
		}
	}
	return removeErr
}

// copySQLiteDatabase 在源连接上固定读快照，避免并发 inbox 写入使分步备份反复从头复制。
// 备份句柄先关闭，随后回滚只读事务并归还源连接；writer 池调用也沿用同一路径。
func copySQLiteDatabase(ctx context.Context, sourceDB *sql.DB, destPath string) (copyErr error) {
	sourceConn, err := sourceDB.Conn(ctx)
	if err != nil {
		return fmt.Errorf("open source database connection: %w", err)
	}
	defer sourceConn.Close()

	readTx, err := sourceConn.BeginTx(ctx, &sql.TxOptions{ReadOnly: true})
	if err != nil {
		return fmt.Errorf("begin source backup snapshot: %w", err)
	}
	defer func() {
		if err := readTx.Rollback(); err != nil && !errors.Is(err, sql.ErrTxDone) {
			copyErr = errors.Join(copyErr, fmt.Errorf("release source backup snapshot: %w", err))
		}
	}()
	// SQLite 的 BEGIN 是延迟事务；先读 schema 才会在 WAL 上钉住同一时刻的版本。
	var tableCount int
	if err := readTx.QueryRowContext(ctx, `SELECT COUNT(*) FROM sqlite_master`).Scan(&tableCount); err != nil {
		return fmt.Errorf("pin source backup snapshot: %w", err)
	}

	destDB, err := sql.Open("sqlite3", destPath)
	if err != nil {
		return fmt.Errorf("open backup database: %w", err)
	}
	defer destDB.Close()
	destConn, err := destDB.Conn(ctx)
	if err != nil {
		return fmt.Errorf("open backup database connection: %w", err)
	}
	defer destConn.Close()

	return sourceConn.Raw(func(sourceDriverConn any) error {
		sourceSQLite, ok := sourceDriverConn.(*sqlite3.SQLiteConn)
		if !ok {
			return fmt.Errorf("source database connection is not sqlite3")
		}
		return destConn.Raw(func(destDriverConn any) error {
			destSQLite, ok := destDriverConn.(*sqlite3.SQLiteConn)
			if !ok {
				return fmt.Errorf("backup database connection is not sqlite3")
			}
			backup, err := destSQLite.Backup("main", sourceSQLite, "main")
			if err != nil {
				return fmt.Errorf("start sqlite backup: %w", err)
			}
			var backupErr error
			for {
				if err := ctx.Err(); err != nil {
					backupErr = err
					break
				}
				done, err := backup.Step(100)
				if err != nil {
					backupErr = fmt.Errorf("copy sqlite backup: %w", err)
					break
				}
				if done {
					break
				}
			}
			if err := backup.Close(); err != nil {
				backupErr = errors.Join(backupErr, fmt.Errorf("close sqlite backup: %w", err))
			}
			return backupErr
		})
	})
}

func (w *Writer) Cleanup(retentionDays int, now time.Time) (int, error) {
	if w == nil {
		return 0, fmt.Errorf("backup writer is nil")
	}
	return Cleanup(w.dir, retentionDays, now)
}

func Cleanup(dir string, retentionDays int, now time.Time) (int, error) {
	dir = strings.TrimSpace(dir)
	if dir == "" || retentionDays <= 0 {
		return 0, nil
	}

	entries, err := os.ReadDir(dir)
	if err != nil {
		if os.IsNotExist(err) {
			return 0, nil
		}
		return 0, fmt.Errorf("read backup directory: %w", err)
	}

	localNow := now.In(time.Local)
	localDayStart := time.Date(localNow.Year(), localNow.Month(), localNow.Day(), 0, 0, 0, 0, time.Local)
	keepStart := localDayStart.AddDate(0, 0, -(retentionDays - 1))
	removed := 0
	for _, entry := range entries {
		if !entry.IsDir() {
			continue
		}

		backupDay, err := time.ParseInLocation("2006-01-02", entry.Name(), time.Local)
		if err != nil {
			continue
		}
		if backupDay.Before(keepStart) {
			if err := os.RemoveAll(filepath.Join(dir, entry.Name())); err != nil {
				return removed, fmt.Errorf("remove expired backup directory %s: %w", entry.Name(), err)
			}
			removed++
		}
	}

	return removed, nil
}

func ListFiles(dir string) ([]string, error) {
	var files []string
	err := filepath.WalkDir(dir, func(path string, d os.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.IsDir() {
			return nil
		}
		if strings.EqualFold(filepath.Ext(d.Name()), ".db") {
			files = append(files, path)
		}
		return nil
	})
	if err != nil {
		if os.IsNotExist(err) {
			return nil, nil
		}
		return nil, err
	}
	sort.Strings(files)
	return files, nil
}
