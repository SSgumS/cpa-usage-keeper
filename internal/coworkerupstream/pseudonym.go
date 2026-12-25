package coworkerupstream

import (
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"strings"
)

// UnattributedLabel names every usage row whose auth index is empty. Hashing the
// raw source instead would let a coworker confirm a guessed email or provider name.
const UnattributedLabel = "Unattributed"

const minPseudonymSecretBytes = 32

// Pseudonymizer derives browser-facing labels with a per-install secret. An
// unkeyed hash of a guessable input (an email, a provider name, an auth file
// path) can be confirmed by anyone who holds the guess; a keyed hash cannot.
type Pseudonymizer struct {
	secret []byte
}

// NewPseudonymizer fails fast on a secret too short to resist guessing.
func NewPseudonymizer(secret []byte) (*Pseudonymizer, error) {
	if len(secret) < minPseudonymSecretBytes {
		return nil, fmt.Errorf("pseudonym secret must be at least %d bytes", minPseudonymSecretBytes)
	}
	return &Pseudonymizer{secret: append([]byte(nil), secret...)}, nil
}

func (p *Pseudonymizer) mac(purpose string, parts ...string) []byte {
	hasher := hmac.New(sha256.New, p.secret)
	hasher.Write([]byte(purpose))
	for _, part := range parts {
		hasher.Write([]byte{0})
		hasher.Write([]byte(part))
	}
	return hasher.Sum(nil)
}

// Source is the label one account shows to one owner. Every panel uses it, so
// one account keeps one name. An empty auth index is the shared Unattributed label.
func (p *Pseudonymizer) Source(owner, authIndex string) string {
	if strings.TrimSpace(authIndex) == "" {
		return UnattributedLabel
	}
	return "Source " + hex.EncodeToString(p.mac("source", owner, authIndex))[:8]
}

// FilterToken is the source filter value for one account of one owner. It filters
// correctly and does not reveal the auth index it stands for.
func (p *Pseudonymizer) FilterToken(owner, authIndex string) string {
	return "src-" + hex.EncodeToString(p.mac("filter", owner, authIndex))[:24]
}

// Label is the opaque name of a provider or account that has no owner-scoped source.
func (p *Pseudonymizer) Label(kind, value string) string {
	return "acct-" + hex.EncodeToString(p.mac("label:"+kind, value))[:10]
}

// Account is the pseudonym of one upstream account, derived from its auth id and
// auth index. Connected accounts and inventory rows call it with the same inputs,
// so one account keeps one label.
func (p *Pseudonymizer) Account(authID, authIndex string) string {
	return "acct-" + hex.EncodeToString(p.mac("account", authID, authIndex))[:10]
}
