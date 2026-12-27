package coworkerupstream

import (
	"encoding/json"
	"reflect"
	"strings"
	"testing"
	"time"
)

func TestQuotaWindowCarriesDurationAndAllowlistedScope(t *testing.T) {
	duration := int64(18000)
	pseudonyms, err := NewPseudonymizer([]byte(strings.Repeat("w", 32)))
	if err != nil {
		t.Fatal(err)
	}
	account := pseudonymize(authQuotasItem{Windows: []authQuotasWindow{
		{ID: "five_hour", Scope: "account", DurationSeconds: &duration},
		{ID: "a", Scope: "model"},
		{ID: "b", Scope: "model_pool", ScopeID: "private-scope-id"},
		{ID: "c", Scope: "product"},
		{ID: "d", Scope: "someone@example.com"},
	}}, pseudonyms)
	for i, want := range []string{"account", "model", "model_pool", "product", ""} {
		if account.Windows[i].Scope != want {
			t.Fatalf("window %d scope = %q, want %q", i, account.Windows[i].Scope, want)
		}
	}
	if account.Windows[0].DurationSeconds == nil || *account.Windows[0].DurationSeconds != duration || account.Windows[1].DurationSeconds != nil {
		t.Fatalf("durations = %+v", account.Windows)
	}
	encoded, err := json.Marshal(account)
	if err != nil {
		t.Fatal(err)
	}
	if body := string(encoded); !strings.Contains(body, `"duration_seconds":18000`) || strings.Contains(body, "scope_id") || strings.Contains(body, "private-scope-id") || strings.Contains(body, "example.com") {
		t.Fatalf("body = %s", body)
	}
}

func TestCoworkerWindowsShowsOnlyCurrentCycles(t *testing.T) {
	now := time.Date(2026, 12, 27, 12, 0, 0, 0, time.UTC)
	ahead := now.Add(3 * time.Hour)
	ended := now.Add(-48 * time.Hour)
	endedOlder := now.Add(-8 * 24 * time.Hour)
	window := func(id, label string, resetsAt *time.Time, partial bool) authQuotasWindow {
		return authQuotasWindow{ID: id, Label: label, ResetsAt: resetsAt, Partial: partial}
	}
	labels := func(windows []authQuotasWindow) []string {
		out := []string{}
		for _, item := range coworkerWindows(windows, now) {
			out = append(out, item.Label)
		}
		return out
	}
	tests := []struct {
		name    string
		windows []authQuotasWindow
		want    []string
	}{
		{
			name:    "a current window hides the ended cycles under its id",
			windows: []authQuotasWindow{window("seven_day", "ended", &ended, false), window("seven_day", "current", &ahead, false)},
			want:    []string{"current"},
		},
		{
			name:    "two current windows under one id are both kept",
			windows: []authQuotasWindow{window("kimi", "first", &ahead, false), window("kimi", "second", nil, false)},
			want:    []string{"first", "second"},
		},
		{
			name:    "without a current window the newest ended non-partial cycle is kept",
			windows: []authQuotasWindow{window("seven_day", "older", &endedOlder, false), window("seven_day", "newer", &ended, false)},
			want:    []string{"newer"},
		},
		{
			name:    "a newer partial ended cycle does not displace an older complete one",
			windows: []authQuotasWindow{window("seven_day", "partial", &ended, true), window("seven_day", "complete", &endedOlder, false)},
			want:    []string{"complete"},
		},
		{
			name:    "only partial ended cycles show nothing",
			windows: []authQuotasWindow{window("seven_day", "partial", &ended, true)},
			want:    []string{},
		},
		{
			name:    "a reset exactly at now has ended, so it yields to a current window",
			windows: []authQuotasWindow{window("five_hour", "boundary", &now, false), window("five_hour", "open", nil, false)},
			want:    []string{"open"},
		},
		{
			name:    "a window without a reset is current",
			windows: []authQuotasWindow{window("five_hour", "open", nil, false), window("five_hour", "ended", &ended, false)},
			want:    []string{"open"},
		},
		{
			name: "codename windows are dropped",
			windows: []authQuotasWindow{
				window("seven_day_omelette", "omelette", &ahead, false),
				window("iguana_necktie", "iguana", nil, false),
				window("five_hour", "session", &ahead, false),
			},
			want: []string{"session"},
		},
		{
			name: "order follows the input across ids",
			windows: []authQuotasWindow{
				window("five_hour", "session", &ahead, false),
				window("seven_day_opus", "opus-ended", &ended, false),
				window("seven_day", "weekly", &ahead, false),
				window("seven_day_opus", "opus", &ahead, false),
			},
			want: []string{"session", "weekly", "opus"},
		},
	}
	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			if got := labels(test.windows); !reflect.DeepEqual(got, test.want) {
				t.Fatalf("labels = %v, want %v", got, test.want)
			}
		})
	}
}

func TestPseudonymizeDropsEndedCyclesAndCodenames(t *testing.T) {
	pseudonyms, err := NewPseudonymizer([]byte(strings.Repeat("x", 32)))
	if err != nil {
		t.Fatal(err)
	}
	ahead := time.Now().Add(3 * time.Hour)
	ended := time.Now().Add(-48 * time.Hour)
	account := pseudonymize(authQuotasItem{Windows: []authQuotasWindow{
		{ID: "seven_day", Label: "ended", ResetsAt: &ended},
		{ID: "seven_day", Label: "current", ResetsAt: &ahead},
		{ID: "iguana_necktie", Label: "codename"},
	}}, pseudonyms)
	if len(account.Windows) != 1 || account.Windows[0].Label != "current" {
		t.Fatalf("windows = %+v", account.Windows)
	}
}
