package coworkerpricing

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"testing"
	"time"

	"cpa-usage-keeper/internal/entities"
)

const zeroRates = `"reasoning":0,"cached":0,"cache_read":0,"cache_creation":0`

// seg is a priced segment; until 0 makes it the open last one.
func seg(until int64, basis, priced string, input int64) string {
	end := ""
	if until != 0 {
		end = fmt.Sprintf(`"until_unix_ms":%d,`, until)
	}
	return fmt.Sprintf(`{%s"status":"priced","basis":%q,"priced_model":%q,"price":{"input":%d,"output":0,%s}}`, end, basis, priced, input, zeroRates)
}

func pairItem(model, backend string, segments ...string) string {
	return fmt.Sprintf(`{"model":%q,"backend_model":%q,"segments":[%s]}`, model, backend, strings.Join(segments, ","))
}

func pairSnapshot(items ...string) []byte { return []byte("[" + strings.Join(items, ",") + "]") }

func aliasRow(model, backend string, usd float64) correctionRow {
	return correctionRow{model: model, backend: backend, status: "final", usd: usd, revision: "sha256:old"}
}

func (f *correctionFixture) replace(t *testing.T, revision string, items []byte) {
	t.Helper()
	if err := f.store.Replace(revision, items, correctionNow); err != nil {
		t.Fatal(err)
	}
}

func (f *correctionFixture) costs(t *testing.T) []string {
	t.Helper()
	var out []string
	for _, id := range f.ids {
		row := f.row(t, id)
		revision := ""
		if row.PricingRevision != nil {
			revision = *row.PricingRevision
		}
		out = append(out, fmt.Sprintf("%v %s %s", *row.CostUSD, *row.CostStatus, revision))
	}
	return out
}

func runCorrector(t *testing.T, c *Corrector) {
	t.Helper()
	if err := c.Run(context.Background()); err != nil {
		t.Fatal(err)
	}
}

func TestCorrectionGivesTheSameResultBeforeAndAfterTheAliasRuleIsDeleted(t *testing.T) {
	// The rows are older than the deletion, so the deletion only appends a later segment.
	deletedAt := correctionNow.UnixMilli()
	snapshots := [][]byte{
		pairSnapshot(pairItem("xhigh", "claude-x", seg(0, "requested", "xhigh", 8_000_000))),
		pairSnapshot(pairItem("xhigh", "claude-x", seg(deletedAt, "requested", "xhigh", 8_000_000), seg(0, "backend", "claude-x", 4_000_000))),
	}
	var results []string
	for _, items := range snapshots {
		archived := aliasRow("xhigh", "claude-x", 1)
		archived.archived = true
		f := newCorrectionFixture(t, []correctionRow{aliasRow("xhigh", "claude-x", 3), archived})
		f.replace(t, "sha256:now", items)
		runCorrector(t, f.corrector())
		f.assertSums(t)
		results = append(results, fmt.Sprint(f.costs(t)))
	}
	want := fmt.Sprint([]string{"8 final " + stamped, "8 final " + stamped})
	if results[0] != want || results[1] != want {
		t.Fatalf("results = %v, want %s twice", results, want)
	}
}

func TestCorrectionWaitsWithoutResolvedPairs(t *testing.T) {
	f := newCorrectionFixture(t, []correctionRow{aliasRow("priced", "", 9)})
	f.replace(t, "sha256:now", []byte(`[{"provider":"","model":"priced","status":"priced","allowed":true,"price":{"input":4000000,"output":0,`+zeroRates+`}}]`))
	updates := countEventUpdates(t, f.db)
	c := f.corrector()
	runCorrector(t, c)
	runCorrector(t, c)
	if *updates != 0 || f.gate.paused != 0 {
		t.Fatalf("updates = %d, pauses = %d, want nothing touched", *updates, f.gate.paused)
	}
}

func TestCorrectionLeavesLostRulesUntilRepaired(t *testing.T) {
	f := newCorrectionFixture(t, []correctionRow{aliasRow("lost", "real", 9)})
	f.replace(t, "sha256:now", pairSnapshot(pairItem("lost", "real", `{"status":"rule_lost","basis":"none"}`)))
	c := f.corrector()
	updates := countEventUpdates(t, f.db)
	runCorrector(t, c)
	pauses := f.gate.paused
	runCorrector(t, c)
	if *updates != 0 || f.gate.paused != pauses {
		t.Fatalf("updates = %d, pauses %d then %d; want no write and no second look", *updates, pauses, f.gate.paused)
	}
	f.replace(t, "sha256:repaired", pairSnapshot(pairItem("lost", "real", seg(0, "requested", "lost", 2_000_000))))
	runCorrector(t, c)
	f.assertSums(t)
	if got := f.costs(t)[0]; got != "2 final billed-v1:sha256:repaired" {
		t.Fatalf("repaired row = %s", got)
	}
}

func TestSettlementKeepsAProvisionalRowOfALostRule(t *testing.T) {
	f := newCorrectionFixture(t, []correctionRow{{model: "lost", status: "provisional", usd: 6}})
	f.replace(t, "sha256:now", pairSnapshot(pairItem("lost", "lost", `{"status":"rule_lost","basis":"none"}`)))
	settler := NewSettler(SettlerOptions{Store: f.store, DB: f.db, Gate: f.gate, StaleAfter: time.Minute, Now: func() time.Time { return correctionNow }})
	if err := settler.Run(context.Background()); err != nil {
		t.Fatal(err)
	}
	if got := f.costs(t)[0]; got != "6 provisional " {
		t.Fatalf("row = %s, want it unchanged", got)
	}
}

func TestMissingPairIsPendingAndNeverANameLookup(t *testing.T) {
	items := pairSnapshot(
		`{"model":"high","status":"priced","allowed":true,"price":{"input":8000000,"output":0,`+zeroRates+`}}`,
		pairItem("high", "claude-x", seg(0, "requested", "high", 8_000_000)))
	fetchedAt := time.Now()
	engine := engineWithSnapshot(t, "sha256:now", items, fetchedAt)
	engine.now = func() time.Time { return fetchedAt }
	alias := "high"
	cost, status, _ := engine.CostForEvent(&entities.UsageEvent{Model: "other", ModelAlias: &alias, InputTokens: 1_000_000, Timestamp: fetchedAt})
	if cost != 0 || status != CostStatusPending {
		t.Fatalf("cost = %d %s, want pending", cost, status)
	}
}

func TestRuleChangeWindowIsRechecked(t *testing.T) {
	// newCorrectionFixture stores row i at now-(n-i) minutes.
	rows := []correctionRow{
		{model: "m", status: "final", usd: 1, revision: "billed-v1:sha256:old"}, // now-4m, before the change
		{model: "m", status: "final", usd: 1, revision: "billed-v1:sha256:old"}, // now-3m, inside the window
		{model: "m", status: "final", usd: 1, revision: "billed-v1:sha256:now"}, // now-2m, already current
		{model: "m", status: "final", usd: 1, revision: "billed-v1:sha256:old"}, // now-1m, inside the window
	}
	f := newCorrectionFixture(t, rows)
	changed := correctionNow.Add(-3*time.Minute - 30*time.Second).UnixMilli()
	f.replace(t, "sha256:now", pairSnapshot(pairItem("m", "m", seg(changed, "requested", "m", 1_000_000), seg(0, "requested", "m", 2_000_000))))
	c := f.corrector()
	runCorrector(t, c)
	f.assertSums(t)
	want := []string{"1 final billed-v1:sha256:old", "2 final " + stamped, "1 final " + stamped, "2 final " + stamped}
	if got := f.costs(t); fmt.Sprint(got) != fmt.Sprint(want) {
		t.Fatalf("rows = %v, want %v", got, want)
	}
	updates := countEventUpdates(t, f.db)
	pauses := f.gate.paused
	runCorrector(t, c)
	if *updates != 0 || f.gate.paused != pauses {
		t.Fatalf("a second run wrote %d rows", *updates)
	}
}

// recheckFixture holds rows priced one rule change ago: row i is stored at now-(n-i) minutes, and
// the price doubled before all of them.
func recheckFixture(t *testing.T, rows ...correctionRow) *correctionFixture {
	t.Helper()
	f := newCorrectionFixture(t, rows)
	changed := correctionNow.Add(-time.Duration(len(rows))*time.Minute - 30*time.Second).UnixMilli()
	f.replace(t, "sha256:now", pairSnapshot(pairItem("m", "m", seg(changed, "requested", "m", 1_000_000), seg(0, "requested", "m", 2_000_000))))
	return f
}

var staleRow = correctionRow{model: "m", status: "final", usd: 1, revision: "billed-v1:sha256:old"}

func TestFailingRecheckDoesNotBlockTheCorrection(t *testing.T) {
	// The older row was never corrected; the newer one is stale in the window.
	f := newCorrectionFixture(t, []correctionRow{{model: "m", status: "final", usd: 9}, staleRow})
	changed := correctionNow.Add(-90 * time.Second).UnixMilli()
	f.replace(t, "sha256:now", pairSnapshot(
		pairItem("m", "m", seg(changed, "requested", "m", 1_000_000), seg(0, "requested", "m", 2_000_000)),
		pairItem("m", "moved", seg(changed, "requested", "m", 1_000_000), seg(0, "requested", "m", 2_000_000))))
	// A model without a bucket makes the recheck write roll back on every run.
	if err := f.db.Model(&entities.UsageEvent{}).Where("id = ?", f.ids[1]).Updates(map[string]any{"model": "moved", "model_alias": "m"}).Error; err != nil {
		t.Fatal(err)
	}
	runCorrector(t, f.corrector())
	if got := f.costs(t); got[0] != "1 final "+stamped || got[1] != "1 final billed-v1:sha256:old" {
		t.Fatalf("rows = %v, want the older row corrected and the failing one left", got)
	}
	if f.gate.paused != f.gate.resumed {
		t.Fatalf("paused %d times, resumed %d", f.gate.paused, f.gate.resumed)
	}
}

func TestRecheckWritesARowOfTwoWindowsOnce(t *testing.T) {
	f := newCorrectionFixture(t, []correctionRow{staleRow})
	first := correctionNow.Add(-3 * time.Minute).UnixMilli()
	second := correctionNow.Add(-2 * time.Minute).UnixMilli()
	f.replace(t, "sha256:now", pairSnapshot(pairItem("m", "m",
		seg(first, "requested", "m", 1_000_000), seg(second, "requested", "m", 2_000_000), seg(0, "requested", "m", 3_000_000))))
	runCorrector(t, f.corrector())
	if got := f.costs(t)[0]; got != "3 final "+stamped {
		t.Fatalf("row = %s", got)
	}
}

func TestRecheckRecomputesQuotaCycles(t *testing.T) {
	f := recheckFixture(t, staleRow, staleRow)
	c := f.corrector()
	// Past the one-time correction, which would recompute stale cycles itself.
	c.done = true
	runCorrector(t, c)
	f.assertSums(t)
}

// insertingGate stores a row after the aggregation target is read, as ingest does meanwhile.
type insertingGate struct {
	fakeSettlementGate
	insert func()
}

func (g *insertingGate) CatchUpOverviewTo(ctx context.Context, target int64) error {
	g.insert()
	return g.fakeSettlementGate.CatchUpOverviewTo(ctx, target)
}

func TestRecheckLeavesRowsAboveTheAggregationTarget(t *testing.T) {
	f := recheckFixture(t, staleRow)
	var late int64
	gate := &insertingGate{insert: func() { late = seedCorrectionRow(t, f.db, "late", staleRow, correctionNow.Add(-time.Minute)) }}
	c := f.corrector(func(o *CorrectorOptions) { o.Gate = gate })
	c.done = true
	runCorrector(t, c)
	if got := *f.row(t, f.ids[0]).CostUSD; got != 2 {
		t.Fatalf("counted row = %v, want 2", got)
	}
	if got := *f.row(t, late).CostUSD; got != 1 {
		t.Fatalf("row above the target = %v, want it unchanged", got)
	}
}

func TestEventAtASegmentBoundaryTakesTheLaterPrice(t *testing.T) {
	at := correctionNow.UnixMilli()
	items := pairSnapshot(pairItem("m", "m", seg(at, "requested", "m", 1_000_000), seg(0, "requested", "m", 2_000_000)))
	fetchedAt := time.Now()
	engine := engineWithSnapshot(t, "sha256:now", items, fetchedAt)
	engine.now = func() time.Time { return fetchedAt }
	for stamp, want := range map[int64]int64{at - 1: 1_000_000, at: 2_000_000} {
		cost, _, _ := engine.CostForEvent(&entities.UsageEvent{Model: "m", InputTokens: 1_000_000, Timestamp: time.UnixMilli(stamp)})
		if cost != want {
			t.Errorf("cost at %d = %d, want %d", stamp-at, cost, want)
		}
	}
}

// onceFailingGate fails the first catch-up, which is the recheck's.
type onceFailingGate struct {
	fakeSettlementGate
	failed bool
}

func (g *onceFailingGate) CatchUpOverviewTo(ctx context.Context, target int64) error {
	if !g.failed {
		g.failed = true
		return errors.New("catch-up failed")
	}
	return g.fakeSettlementGate.CatchUpOverviewTo(ctx, target)
}

func TestRecheckErrorDoesNotStopTheRun(t *testing.T) {
	f := newCorrectionFixture(t, []correctionRow{{model: "m", status: "final", usd: 9}, staleRow})
	changed := correctionNow.Add(-90 * time.Second).UnixMilli()
	f.replace(t, "sha256:now", pairSnapshot(pairItem("m", "m", seg(changed, "requested", "m", 1_000_000), seg(0, "requested", "m", 2_000_000))))
	gate := &onceFailingGate{}
	runCorrector(t, f.corrector(func(o *CorrectorOptions) { o.Gate = gate }))
	if got := f.costs(t)[0]; got != "1 final "+stamped {
		t.Fatalf("row = %s, want it corrected", got)
	}
	if gate.paused != gate.resumed {
		t.Fatalf("paused %d times, resumed %d", gate.paused, gate.resumed)
	}
}
