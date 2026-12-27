import { describe, expect, it } from 'vitest';
import type { ConnectedAccountWindow } from '../coworkerApi';
import { antigravityQuotaGroupKey, buildQuotaWindowView, toDisplayQuota, windowLabel } from '../accountsWindows';

const window = (overrides: Partial<ConnectedAccountWindow> = {}): ConnectedAccountWindow => ({
  id: 'five_hour',
  label: 'raw label',
  unit: 'percentage',
  ...overrides,
});

// Echoes the key and any model option, so a test can see which label key was chosen.
const translate = (key: string, options?: Record<string, unknown>) => (
  options?.model === undefined ? key : `${key}:${String(options.model)}`
);

describe('windowLabel', () => {
  it.each([
    ['five_hour', 'coworker.accounts.claude_session'],
    ['seven_day', 'coworker.accounts.claude_weekly_all'],
    ['seven_day_oauth_apps', 'coworker.accounts.claude_weekly_oauth_apps'],
    ['seven_day_cowork', 'coworker.accounts.claude_weekly_cowork'],
    ['seven_day_opus', 'coworker.accounts.claude_weekly_model:Opus'],
    ['seven_day_sonnet', 'coworker.accounts.claude_weekly_model:Sonnet'],
    ['extra_usage', 'Extra usage'],
    ['weekly', 'Weekly'],
    ['monthly', 'Monthly'],
    ['on-demand', 'On demand'],
    ['gemini-5h', '5h'],
    ['3p-weekly', 'Weekly'],
  ])('maps the known id %s to %s', (id, expected) => {
    expect(windowLabel(window({ id }), translate)).toBe(expected);
  });

  it('names a Claude per-model weekly window with the model name from its label', () => {
    expect(windowLabel(window({ id: 'seven_day_model_fable', label: 'Fable' }), translate))
      .toBe('coworker.accounts.claude_weekly_model:Fable');
  });

  it('falls back to a generic one-model name when the model label is not a plain name', () => {
    expect(windowLabel(window({ id: 'seven_day_model_fable', label: 'alice@example.com' }), translate))
      .toBe('coworker.accounts.claude_weekly_one_model');
    expect(windowLabel(window({ id: 'seven_day_model_fable', label: '' }), translate))
      .toBe('coworker.accounts.claude_weekly_one_model');
  });

  it('gives no label to retired codename windows, even when the id reads as a name', () => {
    expect(windowLabel(window({ id: 'seven_day_omelette' }), translate)).toBeUndefined();
    expect(windowLabel(window({ id: 'seven_day_omelette' }))).toBeUndefined();
    expect(windowLabel(window({ id: 'iguana_necktie', duration_seconds: 604800 }), translate)).toBeUndefined();
    expect(windowLabel(window({ id: 'iguana_necktie' }))).toBeUndefined();
  });

  it('has no label for Claude windows without a translator, so the caller shows a generic label', () => {
    expect(windowLabel(window({ id: 'five_hour' }))).toBeUndefined();
    expect(windowLabel(window({ id: 'seven_day_model_fable', label: 'Fable' }))).toBeUndefined();
  });

  it('names an xAI product window with its product and the period from the duration', () => {
    expect(windowLabel(window({ id: 'weekly-grok-build', label: 'Grok Build', scope: 'product', duration_seconds: 604800 }))).toBe('Grok Build · Weekly');
    expect(windowLabel(window({ id: 'weekly-api', label: 'API', scope: 'product', duration_seconds: 2592000 }))).toBe('API · Monthly');
  });

  it('follows the duration for account-level weekly and monthly ids', () => {
    expect(windowLabel(window({ id: 'weekly', duration_seconds: 2592000 }))).toBe('Monthly');
    expect(windowLabel(window({ id: 'monthly', duration_seconds: 604800 }))).toBe('Weekly');
  });

  it('uses the id period for an xAI product window without a duration', () => {
    expect(windowLabel(window({ id: 'weekly-api', label: 'API', scope: 'product' }))).toBe('API · Weekly');
  });

  it('translates the Credit Manager fallback product name and keeps other product names as sent', () => {
    const translate = (key: string, options?: Record<string, unknown>) => `${key}(${options?.number ?? ''})`;
    expect(windowLabel(window({ id: 'weekly-api', label: '产品 1', scope: 'product', duration_seconds: 604800 }), translate))
      .toBe('coworker.accounts.product_generic(1) · Weekly');
    expect(windowLabel(window({ id: 'weekly-api', label: '产品 1', scope: 'product', duration_seconds: 604800 }))).toBeUndefined();
    expect(windowLabel(window({ id: 'weekly-grok', label: 'Grok 构建', scope: 'product', duration_seconds: 604800 }), translate))
      .toBe('Grok 构建 · Weekly');
  });

  it('returns no label for an xAI product window without a product name', () => {
    expect(windowLabel(window({ id: 'weekly-api', label: '', scope: 'product', duration_seconds: 604800 }))).toBeUndefined();
  });

  it('assigns Antigravity Gemini and Claude-and-GPT windows to their quota groups', () => {
    expect(antigravityQuotaGroupKey('gemini-weekly')).toBe('antigravity-gemini-models');
    expect(antigravityQuotaGroupKey('3p-5h')).toBe('antigravity-claude-and-gpt-models');
    expect(antigravityQuotaGroupKey('weekly')).toBeUndefined();
  });

  it('never returns the raw snake_case id or the backend label for a known id', () => {
    expect(windowLabel(window({ id: 'seven_day_cowork', label: '周限额' }), translate)).toBe('coworker.accounts.claude_weekly_cowork');
  });

  it('derives a 5h or Weekly label from duration_seconds for Codex-style role ids', () => {
    expect(windowLabel(window({ id: 'rate-limit-primary', duration_seconds: 18000 }))).toBe('Rate limit 5h');
    expect(windowLabel(window({ id: 'rate-limit-secondary', duration_seconds: 604800 }))).toBe('Rate limit Weekly');
    expect(windowLabel(window({ id: 'code-review-primary', duration_seconds: 2592000 }))).toBe('Code review Monthly');
  });

  it('falls back to a humanised id with its role when no duration is known', () => {
    expect(windowLabel(window({ id: 'rate-limit-primary' }))).toBe('Rate limit Primary');
    expect(windowLabel(window({ id: 'rate-limit-secondary' }))).toBe('Rate limit Secondary');
    expect(windowLabel(window({ id: 'limit-1', duration_seconds: 18000 }))).toBe('5h');
    expect(windowLabel(window({ id: 'limit-2', duration_seconds: 604800 }))).toBe('Weekly');
  });

  it('humanises unknown ids and never leaves snake_case or underscores behind', () => {
    const label = windowLabel(window({ id: 'future_quota_pool' })) ?? '';
    expect(label).toBe('Future quota pool');
    expect(label).not.toMatch(/[_-]/);
  });

  it('names a Codex additional window from its Credit Manager label without the role suffix', () => {
    const translate = (key: string) => key;
    expect(windowLabel(window({ id: 'additional-codex_bengalfox-primary', label: 'GPT-5.3-Codex-Spark primary', duration_seconds: 18000 }), translate))
      .toBe('GPT-5.3-Codex-Spark 5h');
    expect(windowLabel(window({ id: 'additional-codex_bengalfox-secondary', label: 'GPT-5.3-Codex-Spark secondary', duration_seconds: 604800 }), translate))
      .toBe('GPT-5.3-Codex-Spark Weekly');
  });

  it('keeps the role of a named Codex additional window when no duration is known', () => {
    const translate = (key: string) => key;
    expect(windowLabel(window({ id: 'additional-codex_bengalfox-secondary', label: 'GPT-5.3-Codex-Spark secondary' }), translate))
      .toBe('GPT-5.3-Codex-Spark Secondary');
  });

  it('treats an unnamed Codex additional window as generic, never showing its id or the fallback name', () => {
    const translate = (key: string) => key;
    expect(windowLabel(window({ id: 'additional-additional-1-primary', label: 'additional-1 primary', duration_seconds: 18000 }), translate))
      .toBe('coworker.accounts.additional_limit 5h');
    expect(windowLabel(window({ id: 'additional-additional-1-primary', label: 'additional-1 primary' }), translate))
      .toBe('coworker.accounts.additional_limit Primary');
    expect(windowLabel(window({ id: 'additional-additional-1-primary', label: 'additional-1 primary' }))).toBeUndefined();
  });

  it('uses the generic name when the upstream name is not a plain shape', () => {
    const translate = (key: string) => key;
    expect(windowLabel(window({ id: 'additional-codex_x-primary', label: 'alice@example.com primary', duration_seconds: 18000 }), translate))
      .toBe('coworker.accounts.additional_limit 5h');
  });

  it('labels a numbered limit with no duration or name as a translated quota number', () => {
    const translate = (key: string, options?: Record<string, unknown>) => `${key}(${options?.number ?? ''})`;
    expect(windowLabel(window({ id: 'limit-1' }), translate)).toBe('coworker.accounts.quota_numbered(1)');
    expect(windowLabel(window({ id: 'limit-2' }), translate)).toBe('coworker.accounts.quota_numbered(2)');
    expect(windowLabel(window({ id: 'limit-1' }))).toBeUndefined();
  });

  it('returns undefined for ids that cannot be made readable, so the caller uses a generic label', () => {
    expect(windowLabel(window({ id: '周限额' }))).toBeUndefined();
    expect(windowLabel(window({ id: '产品 1', label: '', scope: 'product' }))).toBeUndefined();
    expect(windowLabel(window({ id: '' }))).toBeUndefined();
  });
});

describe('buildQuotaWindowView capacity', () => {
  it('uses the remaining percentage reported with a percentage unit', () => {
    const view = buildQuotaWindowView(window({ remaining: 75, limit: 100, used_ratio: 0.25 }), 0);
    expect(view.capacity).toBe('known');
    expect(view.remainingPercent).toBeCloseTo(75, 10);
  });

  it('computes remaining from a count and limit when the counts agree', () => {
    const view = buildQuotaWindowView(window({ unit: 'requests', remaining: 75, used: 25, limit: 100 }), 0);
    expect(view.capacity).toBe('known');
    expect(view.remainingPercent).toBeCloseTo(75, 10);
  });

  it('uses a supplied used ratio when there is a limit but no remaining count', () => {
    const view = buildQuotaWindowView(window({ unit: 'req', limit: 100, used_ratio: 0.25 }), 0);
    expect(view.capacity).toBe('known');
    expect(view.remainingPercent).toBeCloseTo(75, 10);
    expect(view.remaining).toBeUndefined();
  });

  it('treats a used-only window as unknown capacity and invents no remaining value', () => {
    const view = buildQuotaWindowView(window({ unit: 'requests', used: 8 }), 0);
    expect(view.capacity).toBe('unknown');
    expect(view.remainingPercent).toBeNull();
    expect(view.used).toBe(8);
  });

  it('reports contradictory remaining, limit and ratio values as inconsistent with no percentage', () => {
    const view = buildQuotaWindowView(window({ unit: 'req', remaining: 75, limit: 100, used_ratio: 0.9 }), 0);
    expect(view.capacity).toBe('inconsistent');
    expect(view.remainingPercent).toBeNull();
    expect(view.reportedUsedPercent).toBeCloseTo(90, 10);
  });

  it('marks values above the limit as inconsistent', () => {
    const view = buildQuotaWindowView(window({ unit: 'req', remaining: 120, limit: 100 }), 0);
    expect(view.capacity).toBe('inconsistent');
  });

  it('rejects negative, non-finite and out-of-range ratios without showing them', () => {
    for (const usedRatio of [-0.1, 1.1, Number.NaN]) {
      const view = buildQuotaWindowView(window({ unit: 'req', used_ratio: usedRatio }), 0);
      expect(view.capacity).toBe('inconsistent');
      expect(view.reportedUsedPercent).toBeUndefined();
    }
  });

  it('checks used counts against a supplied ratio', () => {
    const view = buildQuotaWindowView(window({ unit: 'req', limit: 100, used: 80, used_ratio: 0.25 }), 0);
    expect(view.capacity).toBe('inconsistent');
  });

  it('keeps invalid raw numbers out of the view', () => {
    const view = buildQuotaWindowView(window({ unit: 'req', remaining: Number.NaN, limit: 50 }), 0);
    expect(view.remaining).toBeUndefined();
    expect(view.limit).toBe(50);
  });
});

describe('buildQuotaWindowView metadata', () => {
  it('keeps the partial marker and only parseable reset times', () => {
    const reset = buildQuotaWindowView(window({ remaining: 10, limit: 100, partial: true, resets_at: '2026-12-25T10:00:00Z' }), 0);
    expect(reset.partial).toBe(true);
    expect(reset.resetsAt).toBe('2026-12-25T10:00:00Z');

    const broken = buildQuotaWindowView(window({ remaining: 10, limit: 100, resets_at: 'tomorrow-ish' }), 0);
    expect(broken.resetsAt).toBeUndefined();
    expect(broken.partial).toBe(false);
  });

  it('carries duration_seconds through and tolerates its absence on older servers', () => {
    expect(buildQuotaWindowView(window({ duration_seconds: 18000 }), 0).durationSeconds).toBe(18000);
    expect(buildQuotaWindowView(window(), 0).durationSeconds).toBeUndefined();
  });

  it('gives each window a key that stays unique when ids repeat', () => {
    const first = buildQuotaWindowView(window({ id: 'weekly' }), 0);
    const second = buildQuotaWindowView(window({ id: 'weekly' }), 1);
    expect(first.key).not.toBe(second.key);
  });
});

describe('toDisplayQuota', () => {
  it('produces a remaining-percentage row the admin quota panel can draw', () => {
    const quota = toDisplayQuota(buildQuotaWindowView(window({ remaining: 30, limit: 100 }), 0), '5h');
    expect(quota).toMatchObject({ label: '5h', percent: 30, barPercent: 30, percentKind: 'remaining', status: 'warning' });
  });

  it('returns nothing for windows without a computable percentage', () => {
    expect(toDisplayQuota(buildQuotaWindowView(window({ used: 8, unit: 'req' }), 0), 'x')).toBeUndefined();
    expect(toDisplayQuota(buildQuotaWindowView(window({ remaining: 75, limit: 100, used_ratio: 0.9, unit: 'req' }), 0), 'x')).toBeUndefined();
  });

  it('carries the reset time into the row for the panel countdown', () => {
    const quota = toDisplayQuota(buildQuotaWindowView(window({ remaining: 50, limit: 100, resets_at: '2026-12-25T10:00:00Z' }), 0), 'x');
    expect(quota?.resetText).toBe('2026-12-25T10:00:00Z');
  });
});
