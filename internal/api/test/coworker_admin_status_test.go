package test

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	keeperapi "cpa-usage-keeper/internal/api"
	"cpa-usage-keeper/internal/coworkerpricing"
	"cpa-usage-keeper/internal/coworkersync"
	"cpa-usage-keeper/internal/entities"
)

const adminStatusStaleAfter = 15 * time.Minute

type adminStatusWire struct {
	Running      bool   `json:"running"`
	SyncRunning  bool   `json:"sync_running"`
	LastError    string `json:"last_error"`
	ReadOnly     bool   `json:"read_only"`
	CoworkerSync *struct {
		State           string     `json:"state"`
		Stale           bool       `json:"stale"`
		SourceAvailable bool       `json:"source_available"`
		LastAttemptAt   *time.Time `json:"last_attempt_at"`
		LastErrorClass  string     `json:"last_error_class"`
		Tables          []struct {
			Name          string     `json:"name"`
			LastSuccessAt *time.Time `json:"last_success_at"`
			State         string     `json:"state"`
			ErrorClass    string     `json:"error_class"`
		} `json:"tables"`
		Pricing struct {
			FetchedAt *time.Time `json:"fetched_at"`
			Stale     bool       `json:"stale"`
		} `json:"pricing"`
	} `json:"coworker_sync"`
}

type adminStatusHarness struct {
	*coworkerHarness
	admin *http.Cookie
	now   time.Time
}

// newAdminStatusHarness starts from a healthy install: every table copied one
// minute ago and a fresh price list.
func newAdminStatusHarness(t *testing.T) *adminStatusHarness {
	t.Helper()
	h := &adminStatusHarness{coworkerHarness: newCoworkerHarness(t, newCoworkerUpstreamStub(), adminStatusStaleAfter), now: time.Now().UTC().Truncate(time.Second)}
	if err := h.db.AutoMigrate(&entities.CoworkerPricingSnapshot{}); err != nil {
		t.Fatalf("migrate pricing snapshot: %v", err)
	}
	h.providers.Pricing = coworkerpricing.NewSnapshotStore(h.db)
	h.providers.PricingStaleAfter = 3 * time.Minute
	h.admin = adminLoginCookieFor(t, h.router)
	h.setSyncStatus(func(*keeperapi.CoworkerSyncStatus) {})
	return h
}

func (h *adminStatusHarness) setSyncStatus(change func(*keeperapi.CoworkerSyncStatus)) {
	attempt := h.now
	status := keeperapi.CoworkerSyncStatus{StartedAt: h.now.Add(-time.Minute), LastAttemptAt: &attempt, SourceAvailable: true, FirstSyncCompleted: true}
	for _, name := range []string{"cpa_api_keys", "usage_identities", "quota_cycles", "error_events"} {
		status.Lanes = append(status.Lanes, coworkersync.LaneStatus{Name: name, State: coworkersync.LaneStateOK})
	}
	change(&status)
	h.providers.SyncStatus = func() keeperapi.CoworkerSyncStatus { return status }
}

func (h *adminStatusHarness) seedTables(t *testing.T, at time.Time) {
	t.Helper()
	for _, name := range []string{"usage_events", "usage_events_archive", "cpa_api_keys", "usage_identities", "quota_cycles", "error_events", "__repair__"} {
		success := at
		if err := h.db.Create(&entities.CoworkerSyncState{SourceTable: name, LastSuccessAt: &success, AdapterVersion: coworkersync.AdapterVersion, UpdatedAt: at}).Error; err != nil {
			t.Fatalf("seed %s: %v", name, err)
		}
	}
}

func (h *adminStatusHarness) seedPrices(t *testing.T, fetchedAt time.Time) {
	t.Helper()
	if err := h.providers.Pricing.Replace("rev-1", []byte(`{"items":[]}`), fetchedAt); err != nil {
		t.Fatalf("seed prices: %v", err)
	}
}

func (h *adminStatusHarness) read(t *testing.T) adminStatusWire {
	t.Helper()
	response := coworkerGet(t, h.router, "/api/v1/status", h.admin)
	if response.Code != http.StatusOK {
		t.Fatalf("status %d: %s", response.Code, response.Body.String())
	}
	var wire adminStatusWire
	if err := json.Unmarshal(response.Body.Bytes(), &wire); err != nil {
		t.Fatalf("decode: %v", err)
	}
	if !wire.ReadOnly || wire.CoworkerSync == nil {
		t.Fatalf("read_only and coworker_sync are required: %s", response.Body.String())
	}
	return wire
}

func (w adminStatusWire) table(t *testing.T, name string) (state, errorClass string) {
	t.Helper()
	for _, table := range w.CoworkerSync.Tables {
		if table.Name == name {
			return table.State, table.ErrorClass
		}
	}
	t.Fatalf("table %s missing: %+v", name, w.CoworkerSync.Tables)
	return "", ""
}

func TestAdminStatusHealthyCoworkerInstallShape(t *testing.T) {
	h := newAdminStatusHarness(t)
	success := h.now.Add(-time.Minute)
	h.seedTables(t, success)
	h.seedPrices(t, h.now.Add(-30*time.Second))
	response := coworkerGet(t, h.router, "/api/v1/status", h.admin)
	body := decodeBody(t, response)
	if body["running"] != true || body["sync_running"] != true || body["read_only"] != true {
		t.Fatalf("running, sync_running and read_only must be true: %s", response.Body.String())
	}
	got, err := json.Marshal(body["coworker_sync"])
	if err != nil {
		t.Fatal(err)
	}
	synced := success.Format(time.RFC3339)
	tables := make([]map[string]any, 0, 6)
	for _, name := range []string{"usage_events", "usage_events_archive", "cpa_api_keys", "usage_identities", "quota_cycles", "error_events"} {
		tables = append(tables, map[string]any{"name": name, "last_success_at": synced, "state": "fresh", "error_class": ""})
	}
	want, err := json.Marshal(map[string]any{
		"state": "fresh", "stale": false, "source_available": true,
		"last_attempt_at": h.now.Format(time.RFC3339), "last_error_class": "",
		"tables":  tables,
		"pricing": map[string]any{"fetched_at": h.now.Add(-30 * time.Second).Format(time.RFC3339), "stale": false},
	})
	if err != nil {
		t.Fatal(err)
	}
	if string(got) != string(want) {
		t.Fatalf("coworker_sync =\n%s\nwant\n%s", got, want)
	}
}

func TestAdminStatusAwaitingFirstSync(t *testing.T) {
	h := newAdminStatusHarness(t)
	h.setSyncStatus(func(status *keeperapi.CoworkerSyncStatus) {
		*status = keeperapi.CoworkerSyncStatus{StartedAt: h.now}
	})
	wire := h.read(t)
	sync := wire.CoworkerSync
	if sync.State != "awaiting_first_sync" || sync.Stale || sync.SourceAvailable || sync.LastAttemptAt != nil {
		t.Fatalf("sync = %+v", sync)
	}
	if !wire.Running || wire.SyncRunning {
		t.Fatalf("running=%v sync_running=%v, want true and false", wire.Running, wire.SyncRunning)
	}
	if len(sync.Tables) != 5 {
		t.Fatalf("tables = %+v, want usage_events and the four copied tables", sync.Tables)
	}
	for _, table := range sync.Tables {
		if table.State != "pending" || table.LastSuccessAt != nil || table.ErrorClass != "" {
			t.Fatalf("table = %+v, want pending", table)
		}
	}
	if sync.Pricing.FetchedAt != nil || !sync.Pricing.Stale {
		t.Fatalf("pricing = %+v, want never fetched and stale", sync.Pricing)
	}

	h.setSyncStatus(func(status *keeperapi.CoworkerSyncStatus) {
		*status = keeperapi.CoworkerSyncStatus{StartedAt: h.now.Add(-20 * time.Minute)}
	})
	if late := h.read(t).CoworkerSync; late.State != "awaiting_first_sync" || !late.Stale {
		t.Fatalf("a first sync later than the threshold must warn: %+v", late)
	}
}

func TestAdminStatusSourceGone(t *testing.T) {
	h := newAdminStatusHarness(t)
	h.seedTables(t, h.now.Add(-20*time.Minute))
	h.setSyncStatus(func(status *keeperapi.CoworkerSyncStatus) {
		status.SourceAvailable = false
		status.LastErrorClass = coworkersync.ErrorClassSourceUnavailable
	})
	wire := h.read(t)
	sync := wire.CoworkerSync
	if sync.State != "stale" || !sync.Stale || sync.SourceAvailable || sync.LastErrorClass != "source_unavailable" {
		t.Fatalf("sync = %+v", sync)
	}
	if !wire.Running || wire.SyncRunning {
		t.Fatalf("running=%v sync_running=%v, want true and false", wire.Running, wire.SyncRunning)
	}
	for _, table := range sync.Tables {
		if table.State != "stale" || table.ErrorClass != "" {
			t.Fatalf("table = %+v, want stale without its own error", table)
		}
	}
}

func TestAdminStatusOneBrokenTable(t *testing.T) {
	h := newAdminStatusHarness(t)
	h.seedTables(t, h.now.Add(-time.Minute))
	h.setSyncStatus(func(status *keeperapi.CoworkerSyncStatus) {
		status.Lanes[1].State = coworkersync.LaneStateError
		status.Lanes[1].ErrorClass = coworkersync.ErrorClassSourceSchema
	})
	wire := h.read(t)
	for _, table := range wire.CoworkerSync.Tables {
		wantState, wantClass := "fresh", ""
		if table.Name == "usage_identities" {
			wantState, wantClass = "failed", "source_schema"
		}
		if table.State != wantState || table.ErrorClass != wantClass || table.LastSuccessAt == nil {
			t.Fatalf("table = %+v, want state %s class %q", table, wantState, wantClass)
		}
	}
	if wire.CoworkerSync.State != "fresh" || wire.CoworkerSync.Stale {
		t.Fatalf("one failed table inside the threshold is not stale: %+v", wire.CoworkerSync)
	}
}

func TestAdminStatusFailedEventSyncIsNotHiddenByHealthyTables(t *testing.T) {
	h := newAdminStatusHarness(t)
	h.seedTables(t, h.now.Add(-time.Minute))
	h.setSyncStatus(func(status *keeperapi.CoworkerSyncStatus) {
		status.LastErrorClass = coworkersync.ErrorClassContinuityLost
		status.EventErrorClass = coworkersync.ErrorClassContinuityLost
	})
	wire := h.read(t)
	if state, class := wire.table(t, "usage_events"); state != "failed" || class != "continuity_lost" {
		t.Fatalf("usage_events state=%s class=%s", state, class)
	}
	if state, class := wire.table(t, "cpa_api_keys"); state != "fresh" || class != "" {
		t.Fatalf("cpa_api_keys state=%s class=%s", state, class)
	}
	if wire.SyncRunning {
		t.Fatal("sync_running must be false while event sync fails")
	}
}

func TestAdminStatusStalePrice(t *testing.T) {
	h := newAdminStatusHarness(t)
	h.seedTables(t, h.now.Add(-time.Minute))
	fetched := h.now.Add(-10 * time.Minute)
	h.seedPrices(t, fetched)
	sync := h.read(t).CoworkerSync
	if !sync.Pricing.Stale || sync.Pricing.FetchedAt == nil || !sync.Pricing.FetchedAt.Equal(fetched) {
		t.Fatalf("pricing = %+v, want stale at %s", sync.Pricing, fetched)
	}
	if sync.State != "fresh" || sync.Stale {
		t.Fatalf("price age must not change the sync state: %+v", sync)
	}
}

func TestCoworkerStatusBodyCarriesNoAdminDetail(t *testing.T) {
	h := newAdminStatusHarness(t)
	success := h.now.Add(-time.Minute)
	h.seedTables(t, success)
	h.setSyncStatus(func(status *keeperapi.CoworkerSyncStatus) {
		status.LastErrorClass = coworkersync.ErrorClassSync
		status.EventErrorClass = coworkersync.ErrorClassSync
		status.Lanes[0].State = coworkersync.LaneStateError
		status.Lanes[0].ErrorClass = coworkersync.ErrorClassSourceSchema
	})
	cookie := coworkerLoginCookieFor(t, h.router, coworkerTestUserKey)
	got := coworkerGet(t, h.router, "/api/v1/coworker/usage/status", cookie).Body.String()
	synced := success.Format(time.RFC3339)
	want := `{"sync":{"lanes":[{"source_table":"usage_events","last_success_at":"` + synced + `","stale":false},` +
		`{"source_table":"usage_events_archive","last_success_at":"` + synced + `","stale":false}],` +
		`"last_attempt_at":"` + h.now.Format(time.RFC3339) + `","source_available":true,"stale":false,"state":"fresh"},` +
		`"timezone":"` + time.Local.String() + `"}`
	if got != want {
		t.Fatalf("coworker status =\n%s\nwant\n%s", got, want)
	}
}

func TestMainStatusHasNoMirrorFields(t *testing.T) {
	router := keeperapi.NewRouter(nil, nil, nil, nil, keeperapi.AuthConfig{}, nil, "", keeperapi.OptionalProviders{})
	response := httptest.NewRecorder()
	router.ServeHTTP(response, httptest.NewRequest(http.MethodGet, "/api/v1/status", nil))
	body := decodeBody(t, response)
	for _, field := range []string{"read_only", "coworker_sync"} {
		if _, exists := body[field]; exists {
			t.Fatalf("main status must not carry %s: %s", field, response.Body.String())
		}
	}
}
