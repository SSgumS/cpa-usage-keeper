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
	model, authIndex, backend, tier string
	createdMs, reservedMs, cost     int64
	usage                           tokenUsage
	used                            bool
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

func readSnapshotLedger(t *testing.T, db *sql.DB) (map[snapshotTokenKey][]*snapshotLedgerRow, []*snapshotLedgerRow) {
	t.Helper()
	rows, err := db.Query(`SELECT model, COALESCE(auth_index, ''), COALESCE(upstream_response_model, ''), COALESCE(tier, ''),
		created_at_unix_ms,
		(SELECT r.created_at_unix_ms FROM reservations r WHERE r.id = usage_ledger.reservation_id),
		cost_micro_usd, input_tokens, output_tokens, cached_tokens, cache_read_tokens, cache_creation_tokens FROM usage_ledger`)
	if err != nil {
		t.Fatalf("query ledger: %v", err)
	}
	defer rows.Close()
	ledger := map[snapshotTokenKey][]*snapshotLedgerRow{}
	var all []*snapshotLedgerRow
	for rows.Next() {
		row := &snapshotLedgerRow{}
		u := &row.usage
		if err := rows.Scan(&row.model, &row.authIndex, &row.backend, &row.tier, &row.createdMs, &row.reservedMs, &row.cost,
			&u.input, &u.output, &u.cached, &u.cacheRead, &u.cacheCreation); err != nil {
			t.Fatalf("scan ledger row failed")
		}
		key := newSnapshotTokenKey(u.input, u.output, u.cached, u.cacheRead, u.cacheCreation)
		ledger[key] = append(ledger[key], row)
		all = append(all, row)
	}
	if err := rows.Err(); err != nil {
		t.Fatalf("read ledger: %v", err)
	}
	return ledger, all
}

// matchSnapshotRow claims the ledger row of one event: same tokens within ten minutes, preferring
// the same name, then the same credential, then the closest time.
func matchSnapshotRow(ledger map[snapshotTokenKey][]*snapshotLedgerRow, event *entities.UsageEvent, endMs int64) *snapshotLedgerRow {
	const window = 10 * 60 * 1000
	usage := rawUsageOf(event)
	name := requestedName(event)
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
	var best *snapshotLedgerRow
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
	if best != nil {
		best.used = true
	}
	return best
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

	ledger, all := readSnapshotLedger(t, manager)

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
		name := requestedName(event)
		best := matchSnapshotRow(ledger, event, endMs)
		if best == nil {
			continue
		}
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

// snapshotSegment is what credit-manager answers for one pair under these rules. backendPricing
// false is the order before install: the requested name only.
func snapshotSegment(t *testing.T, rules []snapshotRule, requested, backend string, backendPricing bool) coworkerupstream.PricingSegment {
	t.Helper()
	priced := func(basis, name string, rule *snapshotRule) coworkerupstream.PricingSegment {
		price := rule.price
		return coworkerupstream.PricingSegment{Status: coworkerupstream.SegmentPriced, Basis: basis, PricedModel: name, Price: &price, Tiers: rule.tiers}
	}
	catchAll := func(rule *snapshotRule) bool {
		one := []snapshotRule{*rule}
		return winningSnapshotRule(t, one, "cm-no-such-model-7f3a9c") != nil || winningSnapshotRule(t, one, "cm-no-such/model-7f3a9c") != nil
	}
	hasPrice := func(rule *snapshotRule) bool {
		cards := []coworkerupstream.EffectivePriceDimensions{rule.price}
		for _, tier := range rule.tiers {
			cards = append(cards, tier.Price)
		}
		return slices.ContainsFunc(cards, func(p coworkerupstream.EffectivePriceDimensions) bool {
			return p.Input > 0 || p.Output > 0 || p.Reasoning > 0 || p.Cached > 0 || p.CacheRead > 0 || p.CacheCreation > 0 || p.PerImage > 0
		})
	}
	winner := winningSnapshotRule(t, rules, requested)
	if winner != nil && !catchAll(winner) {
		return priced(coworkerupstream.BasisRequested, requested, winner)
	}
	if backendPricing && strings.TrimSpace(backend) != "" {
		if rule := winningSnapshotRule(t, rules, backend); rule != nil && !catchAll(rule) && (rule.enabled || hasPrice(rule)) {
			return priced(coworkerupstream.BasisBackend, strings.TrimSpace(backend), rule)
		}
	}
	if winner != nil && hasPrice(winner) {
		return priced(coworkerupstream.BasisDefault, requested, winner)
	}
	return coworkerupstream.PricingSegment{Status: coworkerupstream.SegmentUnpriced, Basis: coworkerupstream.BasisNone}
}

// segmentCost prices ledger tokens with one segment.
func segmentCost(t *testing.T, segment coworkerupstream.PricingSegment, row *snapshotLedgerRow) int64 {
	t.Helper()
	if segment.Status == coworkerupstream.SegmentUnpriced {
		return 0
	}
	item := coworkerupstream.EffectiveItem{Status: "priced", Allowed: true, Price: segment.Price, Tiers: segment.Tiers}
	cost, usable := usableRateCost(item, row.usage, segment.PricedModel, row.tier)
	if !usable {
		t.Fatal("snapshot ledger row is not priceable")
	}
	return cost
}

type matchedSnapshotEvent struct {
	event entities.UsageEvent
	row   *snapshotLedgerRow
}

// backendSnapshot loads the snapshot with its four alias rules and the same rules without them,
// and matches every token-bearing event to its ledger row.
func backendSnapshot(t *testing.T) (events []snapshotEvent, matched []matchedSnapshotEvent, all, noAlias []snapshotRule) {
	t.Helper()
	keeper := snapshotDatabaseCopy(t, "PHASE0_KEEPER_SNAPSHOT_DIR", "../../../.local/Snapshots/25-11/keeper", "app.db")
	manager := snapshotDatabaseCopy(t, "PHASE0_CREDIT_MANAGER_SNAPSHOT_DIR", "../../../.local/Snapshots/25-11/credit-manager", "credit-manager.db")
	events = readSnapshotEvents(t, keeper)
	all = readSnapshotRules(t, manager)
	noAlias = slices.DeleteFunc(slices.Clone(all), func(rule snapshotRule) bool {
		return rule.matchKind == "exact" && slices.Contains([]string{"low", "med", "high", "xhigh"}, rule.pattern)
	})
	if len(all)-len(noAlias) != 4 {
		t.Fatalf("alias rules found = %d, want 4", len(all)-len(noAlias))
	}
	ledger, _ := readSnapshotLedger(t, manager)
	bearing := 0
	for i := range events {
		event := &events[i].event
		event.Timestamp = time.UnixMilli(events[i].endMs - event.LatencyMS)
		if event.InputTokens+event.OutputTokens+event.CachedTokens+event.CacheCreationTokens == 0 {
			continue
		}
		bearing++
		if row := matchSnapshotRow(ledger, event, events[i].endMs); row != nil {
			matched = append(matched, matchedSnapshotEvent{event: *event, row: row})
		}
	}
	if bearing == 0 || float64(len(matched)) < 0.995*float64(bearing) {
		t.Fatalf("matched %d of %d events", len(matched), bearing)
	}
	return events, matched, all, noAlias
}

// snapshotPairEngine prices with one pair item for every pair among the events.
func snapshotPairEngine(t *testing.T, events []snapshotEvent, segments func(requested, backend string) []coworkerupstream.PricingSegment) *CostEngine {
	t.Helper()
	seen := map[coworkerupstream.EffectiveBackendPair]bool{}
	var items []coworkerupstream.EffectiveItem
	for i := range events {
		pair := coworkerupstream.EffectiveBackendPair{Model: strings.TrimSpace(requestedName(&events[i].event)), BackendModel: strings.TrimSpace(events[i].event.Model)}
		if seen[pair] || pair.Model == "" {
			continue
		}
		seen[pair] = true
		items = append(items, coworkerupstream.EffectiveItem{Model: pair.Model, BackendModel: pair.BackendModel, Segments: segments(pair.Model, pair.BackendModel)})
	}
	encoded, err := json.Marshal(items)
	if err != nil {
		t.Fatalf("encode items: %v", err)
	}
	fetchedAt := time.Now()
	engine := engineWithSnapshot(t, "sha256:snapshot", encoded, fetchedAt)
	engine.now = func() time.Time { return fetchedAt }
	return engine
}

// With the alias rules removed, an event costs what its ledger row's own tokens and backend model
// cost.
func TestBackendCostWithoutAliasRulesMatchesLedgerSnapshot(t *testing.T) {
	events, matched, _, noAlias := backendSnapshot(t)
	engine := snapshotPairEngine(t, events, func(requested, backend string) []coworkerupstream.PricingSegment {
		return []coworkerupstream.PricingSegment{snapshotSegment(t, noAlias, requested, backend, true)}
	})
	var exact, engineTotal, ledgerTotal int64
	for i := range matched {
		cost, _, _ := engine.CostForEvent(&matched[i].event)
		row := matched[i].row
		want := segmentCost(t, snapshotSegment(t, noAlias, row.model, row.backend, true), row)
		engineTotal, ledgerTotal = engineTotal+cost, ledgerTotal+want
		if cost == want {
			exact++
		}
	}
	t.Logf("matched=%d exact=%d engine=$%.6f ledger=$%.6f", len(matched), exact, float64(engineTotal)/1e6, float64(ledgerTotal)/1e6)
	if float64(exact) < 0.999*float64(len(matched)) {
		t.Errorf("exact %d of %d, want at least 99.9%%", exact, len(matched))
	}
}

// With the switch in the middle of the traffic, earlier events keep the billed amount and later
// ones cost the backend price.
func TestBackendCostAcrossTheSwitchMatchesLedgerSnapshot(t *testing.T) {
	events, matched, all, noAlias := backendSnapshot(t)
	created := make([]int64, len(matched))
	for i := range matched {
		created[i] = matched[i].row.reservedMs
	}
	slices.Sort(created)
	install := created[len(created)/2]
	engine := snapshotPairEngine(t, events, func(requested, backend string) []coworkerupstream.PricingSegment {
		before := snapshotSegment(t, all, requested, backend, false)
		before.UntilUnixMS = &install
		return []coworkerupstream.PricingSegment{before, snapshotSegment(t, noAlias, requested, backend, true)}
	})
	var before, beforeExact, after, afterExact int64
	for i := range matched {
		cost, _, _ := engine.CostForEvent(&matched[i].event)
		row := matched[i].row
		// Credit-manager decides by reservation time, not by when the row was written.
		if row.reservedMs < install {
			if rule := winningSnapshotRule(t, all, row.model); rule != nil && row.createdMs < rule.updatedMs {
				continue
			}
			before++
			if cost == row.cost {
				beforeExact++
			}
			continue
		}
		after++
		if cost == segmentCost(t, snapshotSegment(t, noAlias, row.model, row.backend, true), row) {
			afterExact++
		}
	}
	t.Logf("before=%d exact=%d after=%d exact=%d", before, beforeExact, after, afterExact)
	if float64(beforeExact) < 0.999*float64(before) || float64(afterExact) < 0.999*float64(after) {
		t.Errorf("exact before %d of %d, after %d of %d, want at least 99.9%%", beforeExact, before, afterExact, after)
	}
}
