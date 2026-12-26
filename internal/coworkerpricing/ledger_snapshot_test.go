package coworkerpricing

import (
	"cmp"
	"database/sql"
	"encoding/json"
	"math"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"testing"
	"time"

	"cpa-usage-keeper/internal/coworkerupstream"
	"cpa-usage-keeper/internal/entities"
	_ "github.com/mattn/go-sqlite3"
)

// snapshotDatabaseCopy opens a private copy of one snapshot database. The originals are never
// opened and the folders are never listed: neighbouring file names contain emails.
func snapshotDatabaseCopy(t *testing.T, envKey, defaultDir, dbName string) *sql.DB {
	t.Helper()
	sourceDir := strings.TrimSpace(os.Getenv(envKey))
	if sourceDir == "" {
		sourceDir = defaultDir
	}
	if _, err := os.Stat(filepath.Join(sourceDir, dbName)); err != nil {
		t.Skipf("snapshot copy unavailable: %s", envKey)
	}
	dir := t.TempDir()
	for _, suffix := range []string{"", "-wal", "-shm"} {
		data, err := os.ReadFile(filepath.Join(sourceDir, dbName+suffix))
		if err != nil {
			if suffix != "" && os.IsNotExist(err) {
				continue
			}
			t.Fatalf("read snapshot file %s%s: %v", dbName, suffix, err)
		}
		if err := os.WriteFile(filepath.Join(dir, dbName+suffix), data, 0o600); err != nil {
			t.Fatalf("stage snapshot copy: %v", err)
		}
	}
	db, err := sql.Open("sqlite3", "file:"+filepath.ToSlash(filepath.Join(dir, dbName))+"?mode=ro")
	if err != nil {
		t.Fatalf("open snapshot copy: %v", err)
	}
	t.Cleanup(func() { _ = db.Close() })
	return db
}

type snapshotEvent struct {
	event entities.UsageEvent
	endMs int64
}

type snapshotRule struct {
	id, matchKind, pattern string
	priority               int64
	enabled                bool
	updatedMs              int64
	price                  coworkerupstream.EffectivePriceDimensions
	tiers                  []coworkerupstream.EffectiveTier
}

type snapshotLedgerRow struct {
	model, authIndex string
	createdMs, cost  int64
	used             bool
}

type snapshotTokenKey struct{ input, output, cacheRead, cacheCreation int64 }

func newSnapshotTokenKey(input, output, cached, cacheRead, cacheCreation int64) snapshotTokenKey {
	if cacheRead == 0 {
		cacheRead = cached
	}
	return snapshotTokenKey{input, output, cacheRead, cacheCreation}
}

func readSnapshotEvents(t *testing.T, db *sql.DB) []snapshotEvent {
	t.Helper()
	var events []snapshotEvent
	for _, table := range []string{"usage_events", "usage_events_archive"} {
		rows, err := db.Query(`SELECT id, timestamp, latency_ms, COALESCE(provider, ''), COALESCE(model, ''), model_alias,
			COALESCE(executor_type, ''), COALESCE(auth_index, ''), failed, COALESCE(service_tier, ''), COALESCE(effective_service_tier, ''),
			input_tokens, output_tokens, reasoning_tokens, cached_tokens, cache_read_tokens, cache_creation_tokens, total_tokens
			FROM ` + table + ` ORDER BY timestamp, id`)
		if err != nil {
			t.Fatalf("query snapshot events: %v", err)
		}
		for rows.Next() {
			var item snapshotEvent
			var timestamp string
			e := &item.event
			if err := rows.Scan(&e.ID, &timestamp, &e.LatencyMS, &e.Provider, &e.Model, &e.ModelAlias,
				&e.ExecutorType, &e.AuthIndex, &e.Failed, &e.ServiceTier, &e.EffectiveServiceTier,
				&e.InputTokens, &e.OutputTokens, &e.ReasoningTokens, &e.CachedTokens, &e.CacheReadTokens, &e.CacheCreationTokens, &e.TotalTokens); err != nil {
				t.Fatalf("scan snapshot event failed")
			}
			at, err := time.Parse(time.RFC3339Nano, strings.Replace(timestamp, " ", "T", 1))
			if err != nil {
				t.Fatalf("parse snapshot event time failed")
			}
			item.endMs = at.UnixMilli() + e.LatencyMS
			events = append(events, item)
		}
		if err := rows.Err(); err != nil {
			t.Fatalf("read snapshot events: %v", err)
		}
		_ = rows.Close()
	}
	return events
}

func readSnapshotRules(t *testing.T, db *sql.DB) []snapshotRule {
	t.Helper()
	rows, err := db.Query(`SELECT id, match_kind, pattern, priority, enabled, updated_at_unix_ms,
		input_per_mtok_micro_usd, output_per_mtok_micro_usd, reasoning_per_mtok_micro_usd, cached_per_mtok_micro_usd,
		cache_read_per_mtok_micro_usd, cache_creation_per_mtok_micro_usd, accounting_mode, billing_mode, per_image_micro_usd, tiers_json
		FROM pricing_rules`)
	if err != nil {
		t.Fatalf("query snapshot rules: %v", err)
	}
	defer rows.Close()
	var rules []snapshotRule
	for rows.Next() {
		var rule snapshotRule
		var tiers string
		p := &rule.price
		if err := rows.Scan(&rule.id, &rule.matchKind, &rule.pattern, &rule.priority, &rule.enabled, &rule.updatedMs,
			&p.Input, &p.Output, &p.Reasoning, &p.Cached, &p.CacheRead, &p.CacheCreation, &p.AccountingMode, &p.BillingMode, &p.PerImage, &tiers); err != nil {
			t.Fatalf("scan snapshot rule failed")
		}
		if tiers != "" {
			if err := json.Unmarshal([]byte(tiers), &rule.tiers); err != nil {
				t.Fatalf("decode snapshot tiers failed")
			}
		}
		rules = append(rules, rule)
	}
	if err := rows.Err(); err != nil {
		t.Fatalf("read snapshot rules: %v", err)
	}
	// Winner order of credit-manager's WinningPricingRule.
	slices.SortStableFunc(rules, func(a, b snapshotRule) int {
		return cmp.Or(cmp.Compare(b.priority, a.priority), cmp.Compare(a.id, b.id))
	})
	return rules
}

func winningSnapshotRule(t *testing.T, rules []snapshotRule, model string) *snapshotRule {
	t.Helper()
	model = strings.TrimSpace(model)
	for i := range rules {
		rule := &rules[i]
		var matched bool
		var err error
		switch rule.matchKind {
		case "exact":
			matched = model == rule.pattern
		case "glob":
			matched, err = filepath.Match(rule.pattern, model)
		case "regexp":
			matched, err = regexp.MatchString(rule.pattern, model)
		}
		if err != nil {
			t.Fatalf("snapshot rule pattern is invalid")
		}
		if matched {
			return rule
		}
	}
	return nil
}

// TestBilledCostMatchesLedgerSnapshot prices the recorded main-keeper events with the real engine
// and compares them with what credit-manager billed. Output holds counts and USD totals only.
func TestBilledCostMatchesLedgerSnapshot(t *testing.T) {
	keeper := snapshotDatabaseCopy(t, "PHASE0_KEEPER_SNAPSHOT_DIR", "../../../.local/Snapshots/25-11/keeper", "app.db")
	manager := snapshotDatabaseCopy(t, "PHASE0_CREDIT_MANAGER_SNAPSHOT_DIR", "../../../.local/Snapshots/25-11/credit-manager", "credit-manager.db")
	events := readSnapshotEvents(t, keeper)
	rules := readSnapshotRules(t, manager)

	winners := map[string]*snapshotRule{}
	var items []coworkerupstream.EffectiveItem
	for i := range events {
		name := requestedName(&events[i].event)
		if _, seen := winners[name]; seen || name == "" {
			continue
		}
		rule := winningSnapshotRule(t, rules, name)
		winners[name] = rule
		if rule == nil {
			continue
		}
		item := coworkerupstream.EffectiveItem{Model: name, Status: "disabled"}
		if rule.enabled {
			price := rule.price
			item.Status, item.Allowed, item.Price, item.Tiers = "priced", true, &price, rule.tiers
		}
		items = append(items, item)
	}
	encoded, err := json.Marshal(items)
	if err != nil {
		t.Fatalf("encode items: %v", err)
	}
	fetchedAt := time.Now()
	engine := engineWithSnapshot(t, "sha256:snapshot", encoded, fetchedAt)
	engine.now = func() time.Time { return fetchedAt }

	ledger := map[snapshotTokenKey][]*snapshotLedgerRow{}
	rows, err := manager.Query(`SELECT model, COALESCE(auth_index, ''), created_at_unix_ms, cost_micro_usd,
		input_tokens, output_tokens, cached_tokens, cache_read_tokens, cache_creation_tokens FROM usage_ledger`)
	if err != nil {
		t.Fatalf("query ledger: %v", err)
	}
	defer rows.Close()
	var all []*snapshotLedgerRow
	for rows.Next() {
		row := &snapshotLedgerRow{}
		var input, output, cached, cacheRead, cacheCreation int64
		if err := rows.Scan(&row.model, &row.authIndex, &row.createdMs, &row.cost, &input, &output, &cached, &cacheRead, &cacheCreation); err != nil {
			t.Fatalf("scan ledger row failed")
		}
		key := newSnapshotTokenKey(input, output, cached, cacheRead, cacheCreation)
		ledger[key] = append(ledger[key], row)
		all = append(all, row)
	}
	if err := rows.Err(); err != nil {
		t.Fatalf("read ledger: %v", err)
	}

	const window = 10 * 60 * 1000
	var bearing, matched, comparable, exact, engineTotal, ledgerTotal int64
	firstStart, lastEnd := int64(math.MaxInt64), int64(0)
	for i := range events {
		event, endMs := &events[i].event, events[i].endMs
		cost, _, _ := engine.CostForEvent(event)
		engineTotal += cost
		firstStart, lastEnd = min(firstStart, endMs-event.LatencyMS), max(lastEnd, endMs)
		if event.InputTokens+event.OutputTokens+event.CachedTokens+event.CacheCreationTokens == 0 {
			continue
		}
		bearing++
		usage := rawUsageOf(event)
		name := requestedName(event)
		var best *snapshotLedgerRow
		score := func(row *snapshotLedgerRow) (int, int, int64) {
			sameName, sameAuth := 1, 1
			if row.model == name {
				sameName = 0
			}
			if row.authIndex == event.AuthIndex {
				sameAuth = 0
			}
			return sameName, sameAuth, max(row.createdMs-endMs, endMs-row.createdMs)
		}
		for _, row := range ledger[newSnapshotTokenKey(usage.input, usage.output, usage.cached, usage.cacheRead, usage.cacheCreation)] {
			if row.used || max(row.createdMs-endMs, endMs-row.createdMs) >= window {
				continue
			}
			if best == nil {
				best = row
				continue
			}
			n1, a1, d1 := score(row)
			n2, a2, d2 := score(best)
			if cmp.Or(cmp.Compare(n1, n2), cmp.Compare(a1, a2), cmp.Compare(d1, d2)) < 0 {
				best = row
			}
		}
		if best == nil {
			continue
		}
		best.used = true
		matched++
		if rule := winners[name]; rule != nil && best.createdMs < rule.updatedMs {
			continue
		}
		comparable++
		if cost == best.cost {
			exact++
		}
	}
	for _, row := range all {
		if row.createdMs >= firstStart && row.createdMs <= lastEnd {
			ledgerTotal += row.cost
		}
	}

	matchedRatio := float64(matched) / float64(max(bearing, 1))
	exactRatio := float64(exact) / float64(max(comparable, 1))
	drift := math.Abs(float64(engineTotal-ledgerTotal)) / float64(max(ledgerTotal, 1))
	t.Logf("events=%d token_bearing=%d matched=%d (%.2f%%) unedited=%d exact=%d (%.2f%%) engine=$%.2f ledger=$%.2f drift=%.3f%%",
		len(events), bearing, matched, 100*matchedRatio, comparable, exact, 100*exactRatio,
		float64(engineTotal)/1e6, float64(ledgerTotal)/1e6, 100*drift)
	if bearing == 0 || matchedRatio < 0.995 {
		t.Errorf("matched share %.4f, want at least 0.995", matchedRatio)
	}
	if exactRatio < 0.999 {
		t.Errorf("exact share %.4f, want at least 0.999", exactRatio)
	}
	if drift > 0.001 {
		t.Errorf("total drift %.5f, want at most 0.001", drift)
	}
}
