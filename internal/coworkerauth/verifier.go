package coworkerauth

import (
	"crypto/rand"
	"crypto/subtle"
	"encoding/base64"
	"fmt"
	"strconv"
	"strings"

	"golang.org/x/crypto/argon2"
)

const (
	verifierAlgorithm = "argon2id"
	verifierVersion   = 19
	verifierMemoryKiB = 19456
	verifierTime      = 2
	verifierThreads   = 1
	verifierKeyLen    = 32
	verifierSaltLen   = 16
)

// NewVerifier hashes a raw coworker key with argon2id and a random 16-byte
// salt in PHC string format: argon2id$v=19$m=..,t=..,p=..$salt$hash.
// Raw keys never leave this function and never enter logs or errors.
// (ref: DL-007)
func NewVerifier(rawKey string) (string, error) {
	if rawKey == "" {
		return "", fmt.Errorf("verifier requires a non-empty credential")
	}
	salt := make([]byte, verifierSaltLen)
	if _, err := rand.Read(salt); err != nil {
		return "", fmt.Errorf("generate verifier salt: %w", err)
	}
	hash := argon2.IDKey([]byte(rawKey), salt, verifierTime, verifierMemoryKiB, verifierThreads, verifierKeyLen)
	encoding := base64.RawStdEncoding
	return fmt.Sprintf("%s$v=%d$m=%d,t=%d,p=%d$%s$%s",
		verifierAlgorithm, verifierVersion, verifierMemoryKiB, verifierTime, verifierThreads,
		encoding.EncodeToString(salt), encoding.EncodeToString(hash)), nil
}

// Verify checks a raw key against an encoded verifier. Parsing failures and
// hash mismatches both return false; comparison is constant time.
// (ref: DL-007)
func Verify(rawKey, encoded string) bool {
	params, salt, expected, ok := parseVerifier(encoded)
	if !ok || len(expected) == 0 {
		return false
	}
	actual := argon2.IDKey([]byte(rawKey), salt, params.time, params.memoryKiB, params.threads, uint32(len(expected)))
	return subtle.ConstantTimeCompare(actual, expected) == 1
}

type verifierParams struct {
	memoryKiB uint32
	time      uint32
	threads   uint8
}

func parseVerifier(encoded string) (verifierParams, []byte, []byte, bool) {
	parts := strings.Split(encoded, "$")
	if len(parts) != 5 || parts[0] != verifierAlgorithm || parts[1] != "v="+strconv.Itoa(verifierVersion) {
		return verifierParams{}, nil, nil, false
	}
	params, ok := parseVerifierParams(parts[2])
	if !ok {
		return verifierParams{}, nil, nil, false
	}
	salt, err := base64.RawStdEncoding.DecodeString(parts[3])
	if err != nil || len(salt) < 8 || len(salt) > 64 {
		return verifierParams{}, nil, nil, false
	}
	hash, err := base64.RawStdEncoding.DecodeString(parts[4])
	if err != nil || len(hash) == 0 || len(hash) > 128 {
		return verifierParams{}, nil, nil, false
	}
	return params, salt, hash, true
}

func parseVerifierParams(raw string) (verifierParams, bool) {
	var params verifierParams
	var seenMemory, seenTime, seenThreads bool
	for _, field := range strings.Split(raw, ",") {
		key, value, ok := strings.Cut(field, "=")
		if !ok || value == "" {
			return verifierParams{}, false
		}
		parsed, err := strconv.ParseUint(value, 10, 32)
		if err != nil {
			return verifierParams{}, false
		}
		switch key {
		case "m":
			if seenMemory || parsed < 1024 || parsed > 1<<20 {
				return verifierParams{}, false
			}
			params.memoryKiB = uint32(parsed)
			seenMemory = true
		case "t":
			if seenTime || parsed < 1 || parsed > 10 {
				return verifierParams{}, false
			}
			params.time = uint32(parsed)
			seenTime = true
		case "p":
			if seenThreads || parsed < 1 || parsed > 16 {
				return verifierParams{}, false
			}
			params.threads = uint8(parsed)
			seenThreads = true
		default:
			return verifierParams{}, false
		}
	}
	if !seenMemory || !seenTime || !seenThreads {
		return verifierParams{}, false
	}
	return params, true
}
