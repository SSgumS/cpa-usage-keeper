package logging

import (
	"runtime"
	"strings"
	"testing"

	"cpa-usage-keeper/internal/config"
	"cpa-usage-keeper/internal/logging"
	"github.com/sirupsen/logrus"
)

// writeThroughKeeperLogger writes one string field the way a running keeper does.
func writeThroughKeeperLogger(t *testing.T, dir, value string) {
	t.Helper()
	closer, err := logging.Configure(config.Config{LogFileEnabled: true, LogDir: dir, LogLevel: "info", LogRetentionDays: 7})
	if err != nil {
		t.Fatal(err)
	}
	logrus.WithField("body", value).Error("upstream failed")
	if err := closer.Close(); err != nil {
		t.Fatal(err)
	}
}

func TestReaderMasksSecretsInQuotedFields(t *testing.T) {
	for name, tc := range map[string]struct {
		value   string
		secrets []string
	}{
		"json body":      {`{"refresh_token":"refreshvalue1","password":"pass word2","n":1}`, []string{"refreshvalue1", "pass word2"}},
		"escaped quote":  {`{"password":"ab\"cdvalue3","client_secret":"tailvalue\\"}`, []string{"cdvalue3", "tailvalue"}},
		"nested json":    {`{"body":"{\"api_key\":\"nestedvalue4\"}"}`, []string{"nestedvalue4"}},
		"basic header":   {`Authorization: Basic ZmFrZTpmaXh0dXJl`, []string{"ZmFrZTpmaXh0dXJl"}},
		"token header":   {`Authorization: token fixturevalue567`, []string{"fixturevalue567"}},
		"short bearer":   {`Authorization: Bearer ab12`, []string{"ab12"}},
		"json header":    {`{"Authorization":"Basic ZmFrZTpmYWtl"}`, []string{"ZmFrZTpmYWtl"}},
		"printed header": {`map[Authorization:[Basic ZmFrZTpmYWtl]]`, []string{"ZmFrZTpmYWtl"}},
		"apikey header":  {`Authorization: ApiKey fixturevalue111`, []string{"fixturevalue111"}},
		"printed key":    {`map[Authorization:[Key fixturevalue222] Accept:[text/plain]]`, []string{"fixturevalue222"}},
		"digest header":  {`Authorization: Digest username="fixtureuser", response="fixturevalue333"`, []string{"fixtureuser", "fixturevalue333"}},
		"signed header":  {`Authorization: AWS4-HMAC-SHA256 Credential=fixturevalue444/x, Signature=fixturevalue555`, []string{"fixturevalue444", "fixturevalue555"}},
		"json digest":    {`{"Authorization":"Digest nonce=\"fixturevalue666\", response=\"fixturevalue777\""}`, []string{"fixturevalue666", "fixturevalue777"}},
		"no scheme":      {`Authorization: fixturevalue888`, []string{"fixturevalue888"}},
		"camel case":     {`{"accessToken":"fixturevalue991","refreshToken":"fixturevalue992","sessionToken":"fixturevalue993","idToken":"fixturevalue994"}`, []string{"fixturevalue991", "fixturevalue992", "fixturevalue993", "fixturevalue994"}},
	} {
		t.Run(name, func(t *testing.T) {
			dir := t.TempDir()
			writeThroughKeeperLogger(t, dir, tc.value)
			writeThroughKeeperLogger(t, dir, "plain Authorization=Basic cGxhaW46ZmFrZQ==")

			all := texts(read(t, readerFor(dir), logging.Query{}))

			for _, secret := range append(tc.secrets, "cGxhaW46ZmFrZQ") {
				if strings.Contains(all, secret) {
					t.Errorf("%q is visible in %s", secret, all)
				}
			}
		})
	}
}

func TestReaderMasksAuthorizationUpToTheHeaderEnd(t *testing.T) {
	dir := t.TempDir()
	appendLog(t, logPath(dir, dayTwo),
		logLine("info", `Authorization: Digest username="fixtureuser", response="fixturevalue123" | request_id=ab12`)+
			logLine("info", `headers map[Authorization:[Key fixturevalue456] Accept:[text/plain]]`)+
			logLine("info", `sent | authorization="ApiKey fixturevalue789" status=401`))

	got := texts(read(t, readerFor(dir), logging.Query{}))

	want := `Authorization: *** | request_id=ab12,headers map[Authorization:[***] Accept:[text/plain]],sent | authorization="***" status=401`
	if got != want {
		t.Fatalf("lines = %q, want %q", got, want)
	}
}

func manyShortLines(t testing.TB) *logging.Reader {
	t.Helper()
	dir := t.TempDir()
	line := logLine("info", strings.Repeat("s", 65))
	appendLog(t, logPath(dir, dayTwo), strings.Repeat(line, (6<<20)/len(line)))
	return readerFor(dir)
}

func TestReaderFilteredScanDoesNotAllocateAWindowPerLine(t *testing.T) {
	reader := manyShortLines(t)
	for _, query := range []logging.Query{{Level: "error", Limit: 200}, {Level: "error", Limit: 200, After: dayTwo + ":0"}} {
		var before, after runtime.MemStats
		runtime.ReadMemStats(&before)
		if _, err := reader.Read(query); err != nil {
			t.Fatal(err)
		}
		runtime.ReadMemStats(&after)
		if allocated := after.TotalAlloc - before.TotalAlloc; allocated > 16<<20 {
			t.Errorf("Read(%+v) allocated %d MiB", query, allocated>>20)
		}
	}
}

func BenchmarkReader(b *testing.B) {
	reader := manyShortLines(b)
	for name, query := range map[string]logging.Query{
		"newest": {Limit: 200}, "errors": {Level: "error", Limit: 200}, "errorsAfter": {Level: "error", Limit: 200, After: dayTwo + ":0"},
	} {
		b.Run(name, func(b *testing.B) {
			b.ReportAllocs()
			for b.Loop() {
				if _, err := reader.Read(query); err != nil {
					b.Fatal(err)
				}
			}
		})
	}
}
