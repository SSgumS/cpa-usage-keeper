package coworkerpricing

import (
	"testing"

	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/service/tokenprocessor"
)

// Each case runs the host counters through the same normalizer ingest uses and reverses the result.
func TestRawUsageReversesIngestNormalization(t *testing.T) {
	type raw = tokenprocessor.TokenValues
	cases := []struct {
		name, executor, provider string
		in                       raw
		want                     tokenUsage // zero means the host counters
	}{
		{name: "claude read and creation", executor: "ClaudeExecutor", provider: "claude", in: raw{InputTokens: 100, OutputTokens: 7, CachedTokens: 300, CacheReadTokens: 300, CacheCreationTokens: 40}},
		{name: "claude cache write only", executor: "ClaudeExecutor", provider: "claude", in: raw{InputTokens: 100, OutputTokens: 7, CachedTokens: 40, CacheCreationTokens: 40}},
		{name: "claude small input large cache", executor: "ClaudeExecutor", provider: "claude", in: raw{InputTokens: 1, CachedTokens: 900, CacheReadTokens: 900}},
		{name: "claude negative input", executor: "ClaudeExecutor", provider: "claude", in: raw{InputTokens: -5, CachedTokens: 30, CacheReadTokens: 30}, want: tokenUsage{cached: 30, cacheRead: 30}},
		{name: "kimi through claude executor", executor: "ClaudeExecutor", provider: "kimi", in: raw{InputTokens: 10, OutputTokens: 5, CachedTokens: 20, CacheReadTokens: 20}},
		{name: "empty executor claude provider", provider: "claude", in: raw{InputTokens: 100, CachedTokens: 30, CacheReadTokens: 30, CacheCreationTokens: 4}},
		{name: "gemini", executor: "GeminiExecutor", provider: "gemini", in: raw{InputTokens: 100, OutputTokens: 7, ReasoningTokens: 50, TotalTokens: 157}},
		{name: "antigravity", executor: "AntigravityExecutor", provider: "antigravity", in: raw{InputTokens: 100, OutputTokens: 7, ReasoningTokens: 50, TotalTokens: 157}},
		{name: "antigravity without reasoning", executor: "AntigravityExecutor", provider: "antigravity", in: raw{InputTokens: 100, OutputTokens: 7, TotalTokens: 107}},
		{name: "codex", executor: "CodexExecutor", provider: "codex", in: raw{InputTokens: 100, OutputTokens: 70, ReasoningTokens: 20, CachedTokens: 30, CacheReadTokens: 30, TotalTokens: 170}},
		{name: "kimi strict", executor: "KimiExecutor", provider: "kimi", in: raw{InputTokens: 100, OutputTokens: 70, CachedTokens: 30, TotalTokens: 170}},
		{name: "openai compatible", executor: "OpenAICompatExecutor", provider: "openai", in: raw{InputTokens: 100, OutputTokens: 70, ReasoningTokens: 20, TotalTokens: 170}},
		{name: "unknown executor", executor: "FutureExecutor", provider: "somewhere", in: raw{InputTokens: 100, OutputTokens: 70, ReasoningTokens: 20, CachedTokens: 30, TotalTokens: 170}},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			resolution, err := tokenprocessor.ResolveIdentity(tc.executor, tc.provider)
			if err != nil {
				t.Fatalf("resolve: %v", err)
			}
			stored := tokenprocessor.Process(tc.in, resolution).Tokens
			got := rawUsageOf(&entities.UsageEvent{ExecutorType: tc.executor, Provider: tc.provider,
				InputTokens: stored.InputTokens, OutputTokens: stored.OutputTokens, ReasoningTokens: stored.ReasoningTokens,
				CachedTokens: stored.CachedTokens, CacheReadTokens: stored.CacheReadTokens, CacheCreationTokens: stored.CacheCreationTokens})
			want := tc.want
			if want == (tokenUsage{}) {
				want = tokenUsage{input: tc.in.InputTokens, output: tc.in.OutputTokens, cached: tc.in.CachedTokens, cacheRead: tc.in.CacheReadTokens, cacheCreation: tc.in.CacheCreationTokens}
			}
			// Responses ingest fills cache read from cached; CM falls back the same way, so cost is equal.
			if want.cacheRead == 0 && got.cacheRead == want.cached {
				got.cacheRead = want.cacheRead
			}
			if got != want {
				t.Fatalf("raw usage = %+v, want %+v (stored %+v)", got, want, stored)
			}
		})
	}
}

// A fold that ingest skipped on overflow leaves the input below the cache sum.
func TestRawUsageLeavesSkippedFolds(t *testing.T) {
	claude := rawUsageOf(&entities.UsageEvent{ExecutorType: "ClaudeExecutor", InputTokens: 5, CacheReadTokens: 10, CachedTokens: 10})
	if claude.input != 5 {
		t.Fatalf("input = %d, want the stored 5", claude.input)
	}
	gemini := rawUsageOf(&entities.UsageEvent{ExecutorType: "GeminiExecutor", OutputTokens: 5, ReasoningTokens: 10})
	if gemini.output != 5 {
		t.Fatalf("output = %d, want the stored 5", gemini.output)
	}
}

func TestRequestedName(t *testing.T) {
	alias, blank := "  xhigh ", "   "
	for _, tc := range []struct {
		alias *string
		want  string
	}{{&alias, "xhigh"}, {&blank, "claude-opus-5-5"}, {nil, "claude-opus-5-5"}} {
		if got := requestedName(&entities.UsageEvent{Model: "claude-opus-5-5", ModelAlias: tc.alias}); got != tc.want {
			t.Fatalf("requestedName = %q, want %q", got, tc.want)
		}
	}
}
