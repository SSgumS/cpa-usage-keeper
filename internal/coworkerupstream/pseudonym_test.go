package coworkerupstream

import (
	"bytes"
	"strings"
	"testing"
)

func newTestPseudonymizer(t *testing.T, secret string) *Pseudonymizer {
	t.Helper()
	pseudonymizer, err := NewPseudonymizer([]byte(secret))
	if err != nil {
		t.Fatalf("NewPseudonymizer: %v", err)
	}
	return pseudonymizer
}

func TestNewPseudonymizerRejectsShortSecret(t *testing.T) {
	if _, err := NewPseudonymizer([]byte("too-short")); err == nil {
		t.Fatal("NewPseudonymizer accepted a secret shorter than 32 bytes")
	}
}

func TestPseudonymsDependOnSecret(t *testing.T) {
	const guessedAuthIndex = "/home/owner/.cli-proxy/auth/codex-owner@example.com.json"
	first := newTestPseudonymizer(t, strings.Repeat("a", 32))
	second := newTestPseudonymizer(t, strings.Repeat("b", 32))

	if first.Source("coworker-key", guessedAuthIndex) == second.Source("coworker-key", guessedAuthIndex) {
		t.Fatal("source label is the same under two install secrets")
	}
	if first.FilterToken("coworker-key", guessedAuthIndex) == second.FilterToken("coworker-key", guessedAuthIndex) {
		t.Fatal("filter token is the same under two install secrets")
	}
	if first.Label("provider", "openrouter") == second.Label("provider", "openrouter") {
		t.Fatal("provider label is the same under two install secrets")
	}
}

func TestAccountLabelIsStableAndKeyed(t *testing.T) {
	first := newTestPseudonymizer(t, strings.Repeat("a", 32))
	second := newTestPseudonymizer(t, strings.Repeat("b", 32))

	if first.Account("auth-id", "idx") != first.Account("auth-id", "idx") {
		t.Fatal("account label changes between calls under one secret")
	}
	if first.Account("auth-id", "idx") == second.Account("auth-id", "idx") {
		t.Fatal("account label is the same under two install secrets")
	}
	if !strings.HasPrefix(first.Account("auth-id", "idx"), "acct-") {
		t.Fatal("account label lost its acct- prefix")
	}
}

func TestPseudonymsDoNotContainGuessableInput(t *testing.T) {
	const email = "someone@example.com"
	pseudonymizer := newTestPseudonymizer(t, strings.Repeat("c", 32))
	for _, value := range []string{
		pseudonymizer.Source("coworker-key", email),
		pseudonymizer.FilterToken("coworker-key", email),
		pseudonymizer.Label("provider", email),
	} {
		if strings.Contains(value, email) || strings.Contains(value, "example.com") {
			t.Fatalf("pseudonym %q leaks its input", value)
		}
	}
}

func TestSourceLabelIsStablePerOwnerAndAccount(t *testing.T) {
	pseudonymizer := newTestPseudonymizer(t, strings.Repeat("d", 32))
	const authIndex = "a1b2c3d4"

	label := pseudonymizer.Source("owner-one", authIndex)
	if label != pseudonymizer.Source("owner-one", authIndex) {
		t.Fatal("source label is not stable for one owner and account")
	}
	if label == pseudonymizer.Source("owner-two", authIndex) {
		t.Fatal("source label is shared across owners")
	}
	if !strings.HasPrefix(label, "Source ") {
		t.Fatalf("source label %q lacks the Source prefix", label)
	}
}

func TestSourceWithoutAuthIndexIsUnattributed(t *testing.T) {
	pseudonymizer := newTestPseudonymizer(t, strings.Repeat("e", 32))
	for _, authIndex := range []string{"", "   "} {
		if got := pseudonymizer.Source("owner", authIndex); got != UnattributedLabel {
			t.Fatalf("Source(%q) = %q, want %q", authIndex, got, UnattributedLabel)
		}
	}
}

func TestFilterTokenIsNotTheAuthIndex(t *testing.T) {
	pseudonymizer := newTestPseudonymizer(t, strings.Repeat("f", 32))
	const authIndex = "a1b2c3d4"
	token := pseudonymizer.FilterToken("owner", authIndex)
	if token == authIndex || bytes.Contains([]byte(token), []byte(authIndex)) {
		t.Fatalf("filter token %q exposes the auth index", token)
	}
}

// testClientPseudonyms keys the account labels of client tests; the value is fixed so assertions stay repeatable.
var testClientPseudonyms = func() *Pseudonymizer {
	pseudonyms, err := NewPseudonymizer([]byte(strings.Repeat("k", 32)))
	if err != nil {
		panic(err)
	}
	return pseudonyms
}()
