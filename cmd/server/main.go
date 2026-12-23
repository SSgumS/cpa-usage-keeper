package main

import (
	"context"
	"flag"
	"fmt"
	"os"
	"os/signal"
	"syscall"

	"cpa-usage-keeper/internal/app"
	"cpa-usage-keeper/internal/backup"
	"cpa-usage-keeper/internal/logging"
	"cpa-usage-keeper/internal/version"
	"github.com/sirupsen/logrus"
)

func main() {
	logging.ConfigureBootstrap()

	envFile := flag.String("env", "", "path to env file")
	appHost := flag.String("host", "", "listen host (overrides APP_HOST)")
	backupSourcePath := flag.String("backup-database", "", "copy this database to --backup-output and exit")
	backupOutputPath := flag.String("backup-output", "", "destination file for --backup-database")
	var showVersion bool
	flag.BoolVar(&showVersion, "v", false, "print version and exit")
	flag.BoolVar(&showVersion, "version", false, "print version and exit")
	flag.Parse()
	if showVersion {
		fmt.Println(version.Version)
		return
	}
	if *backupSourcePath != "" || *backupOutputPath != "" {
		if *backupSourcePath == "" || *backupOutputPath == "" {
			fmt.Fprintln(os.Stderr, "--backup-database and --backup-output must be given together")
			os.Exit(2)
		}
		os.Exit(runDatabaseBackup(*backupSourcePath, *backupOutputPath))
	}

	application, err := app.NewWithOptions(app.Options{EnvFile: *envFile, AppHost: *appHost})
	if err != nil {
		logrus.WithError(err).Fatal("initialize app")
	}
	defer application.Close()
	// 应用生命周期独立于任何 HTTP 请求；退出时先取消重算和后台任务，再由 Close 回收数据库。
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	if err := application.RunContext(ctx); err != nil {
		logging.LogTerminalError("run app", err)
		if closeErr := application.Close(); closeErr != nil {
			logrus.WithError(closeErr).Error("close app")
		}
		os.Exit(1)
	}
}

// 备份命令不初始化应用，因此不需要 env 文件；Ctrl+C 通过取消 ctx 清理未完成的副本。
func runDatabaseBackup(sourcePath, outputPath string) int {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	if err := backup.CopyDatabaseFile(ctx, sourcePath, outputPath); err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	return 0
}
