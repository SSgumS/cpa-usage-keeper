package test

import (
	"bytes"
	"database/sql"
	"fmt"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"testing"
	"time"

	_ "github.com/mattn/go-sqlite3"
)

func TestCLI(t *testing.T) {
	binaryPath := buildCLI(t)

	t.Run("version flags", func(t *testing.T) {
		for _, flagName := range []string{"-v", "--version"} {
			t.Run(flagName, func(t *testing.T) {
				command := exec.Command(binaryPath, flagName)
				command.Dir = t.TempDir()
				command.Env = []string{}
				output, err := command.CombinedOutput()
				if err != nil {
					t.Fatalf("run %s: %v\n%s", flagName, err, output)
				}
				if got := strings.TrimSpace(string(output)); got != "v9.8.7" {
					t.Fatalf("expected injected version, got %q", got)
				}
			})
		}
	})

	t.Run("authentication configuration", func(t *testing.T) {
		baseEnv := []string{
			"TZ=UTC",
			"CPA_BASE_URL=http://127.0.0.1:8317",
			"CPA_MANAGEMENT_KEY=test-management-key",
		}
		for _, testCase := range []struct {
			name    string
			env     []string
			message string
		}{
			{
				name:    "missing auth setting and password",
				message: "AUTH_ENABLED is not set, so authentication defaults to true; LOGIN_PASSWORD is required",
			},
			{
				name:    "public example password",
				env:     []string{"AUTH_ENABLED=true", "LOGIN_PASSWORD=replace-with-your-login-password"},
				message: "LOGIN_PASSWORD must not use the public example value",
			},
		} {
			t.Run(testCase.name, func(t *testing.T) {
				command := exec.Command(binaryPath)
				command.Dir = t.TempDir()
				command.Env = append(append([]string{}, baseEnv...), testCase.env...)
				output, err := command.CombinedOutput()
				if err == nil {
					t.Fatal("expected invalid authentication configuration to stop startup")
				}
				text := string(output)
				if !strings.Contains(text, "initialize app") || !strings.Contains(text, testCase.message) {
					t.Fatalf("expected startup log to explain the authentication configuration error, got %q", text)
				}
			})
		}
	})

	t.Run("database backup flags", func(t *testing.T) {
		sourcePath := filepath.Join(t.TempDir(), "app.db")
		createBackupSourceDatabase(t, sourcePath)

		t.Run("copies the database and exits zero", func(t *testing.T) {
			outputPath := filepath.Join(t.TempDir(), "copy.db")
			command := exec.Command(binaryPath, "--backup-database", sourcePath, "--backup-output", outputPath)
			command.Dir = t.TempDir()
			command.Env = []string{}
			if output, err := command.CombinedOutput(); err != nil {
				t.Fatalf("run backup: %v\n%s", err, output)
			}
			db, err := sql.Open("sqlite3", outputPath)
			if err != nil {
				t.Fatal(err)
			}
			defer db.Close()
			var count int
			if err := db.QueryRow(`SELECT count(*) FROM records`).Scan(&count); err != nil {
				t.Fatalf("count copied records: %v", err)
			}
			if count != 1 {
				t.Fatalf("copied record count = %d, want 1", count)
			}
		})

		t.Run("requires both flags", func(t *testing.T) {
			for _, args := range [][]string{
				{"--backup-database", sourcePath},
				{"--backup-output", filepath.Join(t.TempDir(), "copy.db")},
			} {
				command := exec.Command(binaryPath, args...)
				command.Dir = t.TempDir()
				command.Env = []string{}
				var stderr bytes.Buffer
				command.Stderr = &stderr
				err := command.Run()
				exitErr, ok := err.(*exec.ExitError)
				if !ok || exitErr.ExitCode() != 2 {
					t.Fatalf("run %v: expected exit code 2, got %v", args, err)
				}
				if !strings.Contains(stderr.String(), "--backup-database and --backup-output must be given together") {
					t.Fatalf("run %v: unexpected stderr %q", args, stderr.String())
				}
			}
		})

		t.Run("reports a failed copy on one stderr line and exits one", func(t *testing.T) {
			outputPath := filepath.Join(t.TempDir(), "copy.db")
			missingSource := filepath.Join(t.TempDir(), "missing.db")
			command := exec.Command(binaryPath, "--backup-database", missingSource, "--backup-output", outputPath)
			command.Dir = t.TempDir()
			command.Env = []string{}
			var stderr bytes.Buffer
			command.Stderr = &stderr
			err := command.Run()
			exitErr, ok := err.(*exec.ExitError)
			if !ok || exitErr.ExitCode() != 1 {
				t.Fatalf("expected exit code 1 for missing source, got %v", err)
			}
			message := strings.TrimSpace(stderr.String())
			if message == "" || strings.Contains(message, "\n") {
				t.Fatalf("expected one stderr line, got %q", stderr.String())
			}
			if _, statErr := os.Stat(outputPath); !os.IsNotExist(statErr) {
				t.Fatalf("expected no output file after failed copy, stat error = %v", statErr)
			}
		})
	})

	t.Run("host flag", func(t *testing.T) {
		port := reserveLoopbackPort(t)
		runtimeDir := t.TempDir()
		if err := os.Mkdir(filepath.Join(runtimeDir, "data"), 0o700); err != nil {
			t.Fatalf("create work directory: %v", err)
		}
		envPath := filepath.Join(runtimeDir, "keeper.env")
		envContent := strings.Join([]string{
			"APP_HOST=192.0.2.1",
			"APP_PORT=" + port,
			"CPA_BASE_URL=http://127.0.0.1:1",
			"CPA_MANAGEMENT_KEY=secret",
			"REDIS_QUEUE_ADDR=127.0.0.1:1",
			"AUTH_ENABLED=false",
			"WORK_DIR=./data",
			"LOG_FILE_ENABLED=false",
			"BACKUP_ENABLED=false",
			"TZ=UTC",
			"",
		}, "\n")
		if err := os.WriteFile(envPath, []byte(envContent), 0o600); err != nil {
			t.Fatalf("write env file: %v", err)
		}

		command := exec.Command(binaryPath, "--env", envPath, "--host", "127.0.0.1")
		command.Dir = runtimeDir
		command.Env = []string{}
		var output bytes.Buffer
		command.Stdout = &output
		command.Stderr = &output
		if err := command.Start(); err != nil {
			t.Fatalf("start CLI: %v", err)
		}
		waitResult := make(chan error, 1)
		go func() {
			waitResult <- command.Wait()
		}()

		client := &http.Client{
			Transport: &http.Transport{Proxy: nil},
			Timeout:   250 * time.Millisecond,
		}
		healthURL := fmt.Sprintf("http://127.0.0.1:%s/healthz", port)
		deadline := time.NewTimer(10 * time.Second)
		defer deadline.Stop()
		ticker := time.NewTicker(50 * time.Millisecond)
		defer ticker.Stop()

		for {
			response, err := client.Get(healthURL)
			if err == nil {
				_ = response.Body.Close()
				if response.StatusCode == http.StatusOK {
					_ = command.Process.Kill()
					<-waitResult
					return
				}
			}

			select {
			case err := <-waitResult:
				t.Fatalf("CLI exited before binding command-line host: %v\n%s", err, output.String())
			case <-deadline.C:
				_ = command.Process.Kill()
				<-waitResult
				t.Fatalf("timeout waiting for %s\n%s", healthURL, output.String())
			case <-ticker.C:
			}
		}
	})
}

func createBackupSourceDatabase(t *testing.T, path string) {
	t.Helper()
	db, err := sql.Open("sqlite3", path)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	if _, err := db.Exec(`CREATE TABLE records (id INTEGER PRIMARY KEY, name TEXT NOT NULL)`); err != nil {
		t.Fatal(err)
	}
	if _, err := db.Exec(`INSERT INTO records (name) VALUES ('source')`); err != nil {
		t.Fatal(err)
	}
}

func buildCLI(t *testing.T) string {
	t.Helper()
	repoRoot := filepath.Clean(filepath.Join("..", "..", ".."))
	binaryPath := filepath.Join(t.TempDir(), "cpa-usage-keeper")
	if runtime.GOOS == "windows" {
		binaryPath += ".exe"
	}
	build := exec.Command(
		"go", "build",
		"-ldflags=-X cpa-usage-keeper/internal/version.Version=v9.8.7",
		"-o", binaryPath,
		"./cmd/server/main.go",
	)
	build.Dir = repoRoot
	if output, err := build.CombinedOutput(); err != nil {
		t.Fatalf("build CLI: %v\n%s", err, output)
	}
	return binaryPath
}

func reserveLoopbackPort(t *testing.T) string {
	t.Helper()
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("reserve loopback port: %v", err)
	}
	port := listener.Addr().(*net.TCPAddr).Port
	if err := listener.Close(); err != nil {
		t.Fatalf("release loopback port: %v", err)
	}
	return strconv.Itoa(port)
}
