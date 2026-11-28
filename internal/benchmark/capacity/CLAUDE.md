# CLAUDE.md

## Overview

Production-style capacity benchmark harness for ingestion and dashboard latency.

## Files

| File | Contents (WHAT) | Read When (WHEN) |
| --- | --- | --- |
| `capacity.go` | Benchmark entry points | Running capacity benchmarks |
| `dataset.go` | Synthetic dataset generation (includes coworker-scale event shapes) | Changing benchmark data |
| `orchestrator.go`, `runtime.go`, `traffic.go` | Run orchestration, runtime control, traffic shaping | Changing benchmark flow |
| `probe.go`, `summary.go`, `manifest.go` | Measurement probes and reporting | Changing metrics |
| `pagecache_*.go`, `filelock_*.go` | Platform-specific page cache and locking | Changing platform support |
