package coworkerauth

import (
	"context"
	"errors"
	"fmt"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"cpa-usage-keeper/internal/coworkerupstream"
	"cpa-usage-keeper/internal/entities"
	_ "cpa-usage-keeper/internal/timeutil"
	"gorm.io/driver/sqlite"
	"gorm.io/gorm"
	"gorm.io/gorm/logger"
)

func openAuthorityDB(t *testing.T) *gorm.DB {
	t.Helper()
	db, err := gorm.Open(sqlite.Open(filepath.Join(t.TempDir(), "authority.db")), &gorm.Config{Logger: logger.Default.LogMode(logger.Silent)})
	if err != nil {
		t.Fatalf("open authority db: %v", err)
	}
	sqlDB, err := db.DB()
	if err != nil {
		t.Fatalf("sql db: %v", err)
	}
	t.Cleanup(func() { _ = sqlDB.Close() })
	if err := db.AutoMigrate(&entities.CoworkerKeyInventoryRow{}, &entities.CoworkerKeyInventoryMeta{}, &entities.CoworkerKeyVerifier{}, &entities.AuthSession{}); err != nil {
		t.Fatalf("migrate entities: %v", err)
	}
	return db
}

func newTestAuthority(t *testing.T) (*Authority, *Store, *[]string, *[]time.Time) {
	t.Helper()
	store := NewStore(openAuthorityDB(t))
	var mu sync.Mutex
	var kids []string
	var cutoffs []time.Time
	authority := NewAuthority(store, func(kid string, createdBefore time.Time) error {
		mu.Lock()
		defer mu.Unlock()
		kids = append(kids, kid)
		cutoffs = append(cutoffs, createdBefore)
		return nil
	})
	return authority, store, &kids, &cutoffs
}

func TestVerifierRoundTripAndConstantTimeMismatch(t *testing.T) {
	encoded, err := NewVerifier("tk-known-secret")
	if err != nil {
		t.Fatalf("NewVerifier: %v", err)
	}
	if !strings.HasPrefix(encoded, "argon2id$v=19$m=19456,t=2,p=1$") {
		t.Fatalf("unexpected PHC prefix: %q", encoded)
	}
	if strings.Contains(encoded, "tk-known-secret") {
		t.Fatal("raw key leaked into verifier")
	}
	if !Verify("tk-known-secret", encoded) {
		t.Fatal("expected matching key to verify")
	}
	if Verify("tk-known-secret-wrong", encoded) {
		t.Fatal("expected mismatch to fail")
	}
	if Verify("tk-known-secret", "not-a-verifier") || Verify("tk-known-secret", "argon2id$v=19$m=19456,t=2,p=1$bad$bad") {
		t.Fatal("malformed verifier must fail closed")
	}
	second, err := NewVerifier("tk-known-secret")
	if err != nil || second == encoded {
		t.Fatal("salt must make each verifier unique")
	}
}

func activeRow(keyID, kid string, created time.Time) entities.CoworkerKeyInventoryRow {
	return entities.CoworkerKeyInventoryRow{KeyID: keyID, KID: kid, Enabled: true, KeyCreatedAt: created, RefreshedAt: created}
}

func TestOfflineAuthorizeRequiresActiveInventoryAndBoundVerifier(t *testing.T) {
	authority, store, _, _ := newTestAuthority(t)
	now := time.Date(2026, 12, 16, 12, 0, 0, 0, time.UTC)
	created := now.Add(-time.Hour)
	if err := store.ReplaceInventory([]entities.CoworkerKeyInventoryRow{activeRow("key-1", "kid-1", created)}, now, now); err != nil {
		t.Fatalf("replace inventory: %v", err)
	}
	if err := authority.RecordOnlineSuccess(context.Background(), "kid-1", "tk-kid-1-secret", now); err != nil {
		t.Fatalf("record online success: %v", err)
	}
	if !authority.OfflineAuthorize("kid-1", "tk-kid-1-secret", now) {
		t.Fatal("expected active bound key to authorize offline")
	}
	if authority.OfflineAuthorize("kid-1", "tk-kid-1-wrong", now) {
		t.Fatal("wrong secret must not authorize offline")
	}
	if authority.OfflineAuthorize("unknown-kid", "tk-kid-1-secret", now) {
		t.Fatal("absent inventory row must not authorize offline")
	}
	// Verifier bound to a different key id must not authorize.
	if err := store.ReplaceInventory([]entities.CoworkerKeyInventoryRow{activeRow("key-2", "kid-1", created)}, now.Add(time.Minute), now); err != nil {
		t.Fatalf("replace inventory: %v", err)
	}
	if authority.OfflineAuthorize("kid-1", "tk-kid-1-secret", now.Add(time.Minute)) {
		t.Fatal("verifier bound to stale key id must not authorize offline")
	}
}

func TestOfflineAuthorizeRejectsRevokedDisabledAndExpired(t *testing.T) {
	now := time.Date(2026, 12, 16, 12, 0, 0, 0, time.UTC)
	created := now.Add(-time.Hour)
	revoked := now.Add(-time.Minute)
	expired := now.Add(-time.Second)
	rows := []entities.CoworkerKeyInventoryRow{
		{KeyID: "k-revoked", KID: "kid-revoked", Enabled: true, RevokedAt: &revoked, KeyCreatedAt: created, RefreshedAt: now},
		{KeyID: "k-disabled", KID: "kid-disabled", Enabled: false, KeyCreatedAt: created, RefreshedAt: now},
		{KeyID: "k-expired", KID: "kid-expired", Enabled: true, ExpiresAt: &expired, KeyCreatedAt: created, RefreshedAt: now},
	}
	authority, store, _, _ := newTestAuthority(t)
	if err := store.ReplaceInventory(rows, now, now); err != nil {
		t.Fatalf("replace inventory: %v", err)
	}
	for _, row := range rows {
		if err := store.UpsertVerifier(row.KID, row.KeyID, mustVerifier(t, "tk-"+row.KID+"-secret"), now); err != nil {
			t.Fatalf("upsert verifier: %v", err)
		}
		if authority.OfflineAuthorize(row.KID, "tk-"+row.KID+"-secret", now) {
			t.Fatalf("inactive key %s must not authorize offline", row.KID)
		}
	}
}

func mustVerifier(t *testing.T, rawKey string) string {
	t.Helper()
	encoded, err := NewVerifier(rawKey)
	if err != nil {
		t.Fatalf("NewVerifier: %v", err)
	}
	return encoded
}

func TestRecordOnlineRejectionWrongSecretDoesNotEvictLegitimateKey(t *testing.T) {
	authority, store, kids, _ := newTestAuthority(t)
	now := time.Date(2026, 12, 16, 12, 0, 0, 0, time.UTC)
	created := now.Add(-time.Hour)
	if err := store.ReplaceInventory([]entities.CoworkerKeyInventoryRow{activeRow("key-1", "kid-1", created)}, now, now); err != nil {
		t.Fatalf("replace inventory: %v", err)
	}
	if err := authority.RecordOnlineSuccess(context.Background(), "kid-1", "tk-kid-1-secret", now); err != nil {
		t.Fatalf("record online success: %v", err)
	}
	// Wrong secret with known kid must not revoke.
	if authority.RecordOnlineRejection("kid-1", "tk-kid-1-guess", now) {
		t.Fatal("wrong secret must not revoke")
	}
	if len(*kids) != 0 {
		t.Fatalf("wrong secret must not invoke revocation callback: %v", *kids)
	}
	if _, found, err := store.GetVerifier("kid-1"); err != nil || !found {
		t.Fatalf("verifier must survive wrong-secret attempt: found=%v err=%v", found, err)
	}
	if !authority.OfflineAuthorize("kid-1", "tk-kid-1-secret", now) {
		t.Fatal("legitimate key must still authorize offline")
	}
	// A matching credential rejected upstream (401/403 from CM) revokes.
	if !authority.RecordOnlineRejection("kid-1", "tk-kid-1-secret", now) {
		t.Fatal("matching rejected credential must revoke")
	}
	if len(*kids) != 1 || (*kids)[0] != "kid-1" {
		t.Fatalf("expected revocation for kid-1, got %v", *kids)
	}
	if _, found, err := store.GetVerifier("kid-1"); err != nil || found {
		t.Fatalf("verifier must be removed after revocation: found=%v err=%v", found, err)
	}
}

func TestRecordOnlineRejectionAuthoritativeInactiveInventoryRevokes(t *testing.T) {
	authority, store, kids, _ := newTestAuthority(t)
	now := time.Date(2026, 12, 16, 12, 0, 0, 0, time.UTC)
	created := now.Add(-time.Hour)
	if err := store.ReplaceInventory([]entities.CoworkerKeyInventoryRow{{KeyID: "key-1", KID: "kid-1", Enabled: false, KeyCreatedAt: created}}, now, now); err != nil {
		t.Fatalf("replace inventory: %v", err)
	}
	if err := store.UpsertVerifier("kid-1", "key-1", mustVerifier(t, "tk-kid-1-secret"), now); err != nil {
		t.Fatalf("upsert verifier: %v", err)
	}
	// Even a wrong secret revokes when inventory affirmatively marks inactivity.
	if !authority.RecordOnlineRejection("kid-1", "tk-kid-1-guess", now) {
		t.Fatal("authoritative inactive inventory must revoke")
	}
	if len(*kids) != 1 || (*kids)[0] != "kid-1" {
		t.Fatalf("expected full revocation for kid-1, got %v", *kids)
	}
}

func TestSessionAllowedWithoutUpstreamOnlyBlocksAffirmativelyInactive(t *testing.T) {
	authority, store, _, _ := newTestAuthority(t)
	now := time.Date(2026, 12, 16, 12, 0, 0, 0, time.UTC)
	created := now.Add(-time.Hour)
	revoked := now.Add(-time.Minute)
	expired := now.Add(-time.Second)
	if err := store.ReplaceInventory([]entities.CoworkerKeyInventoryRow{
		activeRow("k-active", "kid-active", created),
		{KeyID: "k-revoked", KID: "kid-revoked", Enabled: true, RevokedAt: &revoked, KeyCreatedAt: created},
		{KeyID: "k-disabled", KID: "kid-disabled", Enabled: false, KeyCreatedAt: created},
		{KeyID: "k-expired", KID: "kid-expired", Enabled: true, ExpiresAt: &expired, KeyCreatedAt: created},
	}, now, now); err != nil {
		t.Fatalf("replace inventory: %v", err)
	}
	allowed, err := authority.SessionAllowedWithoutUpstream("kid-active", now)
	if err != nil || !allowed {
		t.Fatalf("active key must be allowed during outage: allowed=%v err=%v", allowed, err)
	}
	allowed, err = authority.SessionAllowedWithoutUpstream("kid-absent", now)
	if err != nil || !allowed {
		t.Fatalf("absent key must not be affirmatively blocked during outage: allowed=%v err=%v", allowed, err)
	}
	for _, kid := range []string{"kid-revoked", "kid-disabled", "kid-expired"} {
		allowed, err := authority.SessionAllowedWithoutUpstream(kid, now)
		if err != nil || allowed {
			t.Fatalf("inactive key %s must be blocked during outage: allowed=%v err=%v", kid, allowed, err)
		}
	}
}

func TestSessionAllowedWithoutUpstreamFailsTemporarilyOnInventoryDBError(t *testing.T) {
	authority, store, _, _ := newTestAuthority(t)
	now := time.Date(2026, 12, 16, 12, 0, 0, 0, time.UTC)
	sqlDB, err := store.db.DB()
	if err != nil {
		t.Fatalf("sql handle: %v", err)
	}
	if err := sqlDB.Close(); err != nil {
		t.Fatalf("close inventory db: %v", err)
	}
	allowed, err := authority.SessionAllowedWithoutUpstream("kid-active", now)
	if err == nil {
		t.Fatal("inventory read failure must surface as an error, not an allow or revoke decision")
	}
	if allowed {
		t.Fatal("inventory read failure must never allow a session")
	}
}

func TestStoreReplaceInventoryIsAtomicOnFailure(t *testing.T) {
	db := openAuthorityDB(t)
	store := NewStore(db)
	now := time.Date(2026, 12, 16, 12, 0, 0, 0, time.UTC)
	if err := store.ReplaceInventory([]entities.CoworkerKeyInventoryRow{activeRow("key-1", "kid-1", now)}, now, now); err != nil {
		t.Fatalf("initial replace: %v", err)
	}
	// Duplicate kid in the batch violates the unique index; the transaction
	// must roll back and keep the previous round.
	rowA := activeRow("key-2", "kid-2", now)
	rowB := activeRow("key-3", "kid-2", now)
	if err := store.ReplaceInventory([]entities.CoworkerKeyInventoryRow{rowA, rowB}, now, now); err == nil {
		t.Fatal("expected replace failure")
	}
	row, ok, err := store.Lookup("kid-1")
	if err != nil || !ok || row.KeyID != "key-1" {
		t.Fatalf("last healthy inventory must survive failed replacement: %+v ok=%v err=%v", row, ok, err)
	}
	var meta entities.CoworkerKeyInventoryMeta
	if err := db.First(&meta, 1).Error; err != nil || meta.ItemCount != 1 {
		t.Fatalf("meta must reflect last healthy round: %+v err=%v", meta, err)
	}
}

type fakeInventoryFetcher struct {
	mu       sync.Mutex
	items    []coworkerupstream.KeyInventoryItem
	err      error
	calls    int
	failNext bool
}

func (f *fakeInventoryFetcher) FetchKeyInventory(context.Context) ([]coworkerupstream.KeyInventoryItem, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.calls++
	if f.err != nil {
		return nil, f.err
	}
	if f.failNext {
		f.failNext = false
		return nil, errors.New("upstream torn page")
	}
	return append([]coworkerupstream.KeyInventoryItem(nil), f.items...), nil
}

func TestInventoryRunnerReplacesOnCompleteAndBindsVerifiers(t *testing.T) {
	authority, store, _, _ := newTestAuthority(t)
	now := time.Date(2026, 12, 16, 12, 0, 0, 0, time.UTC)
	authority.now = func() time.Time { return now }
	// A verifier recorded while the inventory row was still missing stays unbound.
	if err := store.UpsertVerifier("kid-1", "", mustVerifier(t, "tk-kid-1-secret"), now); err != nil {
		t.Fatalf("upsert verifier: %v", err)
	}
	rowCreatedAt := now.Add(-time.Minute)
	fetcher := &fakeInventoryFetcher{items: []coworkerupstream.KeyInventoryItem{
		{KeyID: "key-1", KID: "kid-1", Enabled: true, KeyCreatedAt: rowCreatedAt},
	}}
	runner := NewInventoryRunner(fetcher, authority, time.Minute)
	runner.now = func() time.Time { return now }
	if err := runner.RefreshNow(context.Background()); err != nil {
		t.Fatalf("RefreshNow: %v", err)
	}
	verifier, found, err := store.GetVerifier("kid-1")
	if err != nil || !found || verifier.KeyID == nil || *verifier.KeyID != "key-1" {
		t.Fatalf("expected pending verifier bound to key-1: %+v found=%v err=%v", verifier, found, err)
	}
	if !authority.OfflineAuthorize("kid-1", "tk-kid-1-secret", now) {
		t.Fatal("bound active verifier must authorize offline")
	}
}

func TestInventoryRunnerKeepsLastHealthyInventoryOnFailure(t *testing.T) {
	authority, store, _, _ := newTestAuthority(t)
	now := time.Date(2026, 12, 16, 12, 0, 0, 0, time.UTC)
	fetcher := &fakeInventoryFetcher{items: []coworkerupstream.KeyInventoryItem{
		{KeyID: "key-1", KID: "kid-1", Enabled: true, KeyCreatedAt: now.Add(-time.Hour)},
	}}
	runner := NewInventoryRunner(fetcher, authority, time.Minute)
	runner.now = func() time.Time { return now }
	if err := runner.RefreshNow(context.Background()); err != nil {
		t.Fatalf("first refresh: %v", err)
	}
	fetcher.mu.Lock()
	fetcher.err = fmt.Errorf("torn")
	fetcher.mu.Unlock()
	runner.now = func() time.Time { return now.Add(time.Minute) }
	if err := runner.RefreshNow(context.Background()); err == nil {
		t.Fatal("expected failing refresh to report error")
	}
	row, ok, err := store.Lookup("kid-1")
	if err != nil || !ok || row.KeyID != "key-1" {
		t.Fatalf("last healthy inventory must survive failure: %+v ok=%v err=%v", row, ok, err)
	}
}

func TestInventoryRunnerRevokesChangedAndAbsentKids(t *testing.T) {
	authority, _, kids, cutoffs := newTestAuthority(t)
	now := time.Date(2026, 12, 16, 12, 0, 0, 0, time.UTC)
	fetcher := &fakeInventoryFetcher{items: []coworkerupstream.KeyInventoryItem{
		{KeyID: "key-1", KID: "kid-1", Enabled: true, KeyCreatedAt: now.Add(-time.Hour)},
		{KeyID: "key-2", KID: "kid-2", Enabled: true, KeyCreatedAt: now.Add(-time.Hour)},
	}}
	runner := NewInventoryRunner(fetcher, authority, time.Minute)
	runner.now = func() time.Time { return now }
	if err := runner.RefreshNow(context.Background()); err != nil {
		t.Fatalf("initial refresh: %v", err)
	}
	*kids = nil
	*cutoffs = nil
	revokedAt := now.Add(time.Minute)
	fetcher.mu.Lock()
	fetcher.items = []coworkerupstream.KeyInventoryItem{
		{KeyID: "key-1", KID: "kid-1", Enabled: true, RevokedAt: &revokedAt, KeyCreatedAt: now.Add(-time.Hour)},
		// kid-2 absent from the new complete round.
	}
	fetcher.mu.Unlock()
	runner.now = func() time.Time { return now.Add(2 * time.Minute) }
	if err := runner.RefreshNow(context.Background()); err != nil {
		t.Fatalf("second refresh: %v", err)
	}
	revoked := map[string]time.Time{}
	for index, kid := range *kids {
		revoked[kid] = (*cutoffs)[index]
	}
	if cutoff, ok := revoked["kid-1"]; !ok || !cutoff.IsZero() {
		t.Fatalf("revoked kid must trigger full revocation, got %v", revoked)
	}
	if cutoff, ok := revoked["kid-2"]; !ok || !cutoff.Equal(now.Add(2*time.Minute)) {
		t.Fatalf("absent kid must revoke with refresh-start cutoff, got %v", revoked)
	}
}

func TestInventoryRunnerRefreshNowSingleFlightAndSpacing(t *testing.T) {
	authority, _, _, _ := newTestAuthority(t)
	now := time.Date(2026, 12, 16, 12, 0, 0, 0, time.UTC)
	fetcher := &fakeInventoryFetcher{items: []coworkerupstream.KeyInventoryItem{
		{KeyID: "key-1", KID: "kid-1", Enabled: true, KeyCreatedAt: now.Add(-time.Hour)},
	}}
	runner := NewInventoryRunner(fetcher, authority, time.Minute)
	runner.now = func() time.Time { return now }

	var wg sync.WaitGroup
	for range 8 {
		wg.Add(1)
		go func() {
			defer wg.Done()
			_ = runner.RefreshNow(context.Background())
		}()
	}
	wg.Wait()
	if fetcher.calls != 1 {
		t.Fatalf("expected single-flight login refresh, got %d calls", fetcher.calls)
	}
	runner.now = func() time.Time { return now.Add(10 * time.Second) }
	_ = runner.RefreshNow(context.Background())
	if fetcher.calls != 1 {
		t.Fatalf("refresh inside 30s spacing must be skipped, got %d calls", fetcher.calls)
	}
	runner.now = func() time.Time { return now.Add(31 * time.Second) }
	_ = runner.RefreshNow(context.Background())
	if fetcher.calls != 2 {
		t.Fatalf("refresh after 30s spacing must run, got %d calls", fetcher.calls)
	}
}

func TestSteadyInactiveKeyRefreshPerformsNoRevocationWork(t *testing.T) {
	authority, _, kids, cutoffs := newTestAuthority(t)
	now := time.Date(2026, 12, 16, 12, 0, 0, 0, time.UTC)
	revokedAt := now.Add(-time.Hour)
	fetcher := &fakeInventoryFetcher{items: []coworkerupstream.KeyInventoryItem{
		{KeyID: "key-1", KID: "kid-1", Enabled: true, KeyCreatedAt: now.Add(-2 * time.Hour)},
	}}
	runner := NewInventoryRunner(fetcher, authority, time.Minute)
	runner.now = func() time.Time { return now }
	if err := runner.RefreshNow(context.Background()); err != nil {
		t.Fatalf("initial refresh: %v", err)
	}
	if len(*kids) != 0 {
		t.Fatalf("active key must not be revoked, got %v", *kids)
	}

	fetcher.mu.Lock()
	fetcher.items = []coworkerupstream.KeyInventoryItem{
		{KeyID: "key-1", KID: "kid-1", Enabled: true, RevokedAt: &revokedAt, KeyCreatedAt: now.Add(-2 * time.Hour)},
	}
	fetcher.mu.Unlock()
	runner.now = func() time.Time { return now.Add(time.Minute) }
	if err := runner.RefreshNow(context.Background()); err != nil {
		t.Fatalf("transition refresh: %v", err)
	}
	if len(*kids) != 1 || (*kids)[0] != "kid-1" || !(*cutoffs)[0].IsZero() {
		t.Fatalf("active-to-inactive transition must revoke once with full cutoff, got kids=%v cutoffs=%v", *kids, *cutoffs)
	}

	*kids = nil
	*cutoffs = nil
	for _, offset := range []time.Duration{2 * time.Minute, 3 * time.Minute} {
		runner.now = func() time.Time { return now.Add(offset) }
		if err := runner.RefreshNow(context.Background()); err != nil {
			t.Fatalf("steady refresh at +%v: %v", offset, err)
		}
		if len(*kids) != 0 {
			t.Fatalf("steady inactive key with nothing to revoke must not be re-revoked at +%v, got %v", offset, *kids)
		}
	}
}

func TestUnfinishedRevocationRetriesUntilPersistedSessionsDrain(t *testing.T) {
	authority, store, kids, _ := newTestAuthority(t)
	now := time.Date(2026, 12, 16, 12, 0, 0, 0, time.UTC)
	revokedAt := now.Add(-time.Hour)
	fetcher := &fakeInventoryFetcher{items: []coworkerupstream.KeyInventoryItem{
		{KeyID: "key-1", KID: "kid-1", Enabled: true, RevokedAt: &revokedAt, KeyCreatedAt: now.Add(-2 * time.Hour)},
	}}
	kid := "kid-1"
	// A persisted coworker session left behind by a failed store delete.
	leftover := entities.AuthSession{
		TokenHash: "leftover-hash", Role: "coworker", Source: "standard", CoworkerKID: &kid,
		ExpiresAt: now.Add(time.Hour), CreatedAt: now.Add(-time.Hour), UpdatedAt: now,
	}
	if err := store.db.Create(&leftover).Error; err != nil {
		t.Fatalf("seed leftover session: %v", err)
	}
	runner := NewInventoryRunner(fetcher, authority, time.Minute)
	runner.now = func() time.Time { return now }
	if err := runner.RefreshNow(context.Background()); err != nil {
		t.Fatalf("first refresh: %v", err)
	}
	if len(*kids) != 1 {
		t.Fatalf("leftover session must trigger revocation, got %v", *kids)
	}

	runner.now = func() time.Time { return now.Add(time.Minute) }
	if err := runner.RefreshNow(context.Background()); err != nil {
		t.Fatalf("second refresh: %v", err)
	}
	if len(*kids) != 2 {
		t.Fatalf("unfinished revocation must be retried on the next refresh, got %v", *kids)
	}

	if err := store.db.Where("token_hash = ?", leftover.TokenHash).Delete(&entities.AuthSession{}).Error; err != nil {
		t.Fatalf("simulate successful deletion: %v", err)
	}
	runner.now = func() time.Time { return now.Add(2 * time.Minute) }
	if err := runner.RefreshNow(context.Background()); err != nil {
		t.Fatalf("drained refresh: %v", err)
	}
	if len(*kids) != 2 {
		t.Fatalf("drained revocation must stop further work, got %v", *kids)
	}
}
