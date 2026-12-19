// @vitest-environment happy-dom
import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { CoworkerBalancePage, renderRemaining } from '../CoworkerBalancePage';
import { coworkerApi, type PersonalModelTokenLimit, type PersonalModelTokenUsage, type PersonalOverview, type PersonalPeriodTokenView, type PersonalQuota } from '../coworkerApi';

vi.mock('react-i18next', async (importOriginal) => ({
  ...await importOriginal<typeof import('react-i18next')>(),
  useTranslation: () => ({
    t: (key: string) => translatedUnits[key] ?? key,
  }),
}));

globalThis.IS_REACT_ACT_ENVIRONMENT = true;

// Rendered text uses real unit words so assertions read as the user sees them;
// every other key renders as its key, which keeps group and state assertions exact.
const translatedUnits: Record<string, string> = {
  'coworker.balance.token_unit': 'tokens',
  'coworker.balance.request_unit': 'requests',
};

const fetchedAt = '2026-12-16T10:00:00Z';

function tokenView(tokens: number, mode: 'unlimited' | 'available' = 'unlimited'): PersonalPeriodTokenView {
  return {
    tokens,
    mode,
    unlimited: tokens === 0 && mode === 'unlimited',
    available: tokens === 0 && mode === 'available',
  };
}

function tokenLimit(model: string, periods: Partial<Record<'total' | 'daily' | 'weekly' | 'monthly', PersonalPeriodTokenView>> = {}): PersonalModelTokenLimit {
  return {
    model,
    total: periods.total ?? tokenView(0),
    daily: periods.daily ?? tokenView(0),
    weekly: periods.weekly ?? tokenView(0),
    monthly: periods.monthly ?? tokenView(0),
  };
}

function tokenUsage(model: string, used: Partial<Record<'total_used' | 'daily_used' | 'weekly_used' | 'monthly_used', number>> = {}): PersonalModelTokenUsage {
  return {
    model,
    total_used: used.total_used ?? 0,
    daily_used: used.daily_used ?? 0,
    weekly_used: used.weekly_used ?? 0,
    monthly_used: used.monthly_used ?? 0,
  };
}

function overview(overrides: Partial<PersonalOverview> = {}): PersonalOverview {
  return {
    active_reservations: 0,
    daily_micro_usd: 0,
    weekly_micro_usd: 0,
    monthly_micro_usd: 0,
    ...overrides,
  };
}

const unrestrictedQuota: PersonalQuota = {
  quota_micro_usd: 0,
  daily_quota_micro_usd: 0,
  weekly_quota_micro_usd: 0,
  monthly_quota_micro_usd: 0,
  settled_spend_micro_usd: 0,
  held_amount_micro_usd: 0,
  remaining_micro_usd: 0,
  max_concurrent_requests: 0,
  allowed_models: [],
  model_token_limits: [],
  unmatched_models_mode: 'available',
  expires_at: null,
  fetched_at: fetchedAt,
};

function quotaWith(overrides: Partial<PersonalQuota>): PersonalQuota {
  return { ...unrestrictedQuota, ...overrides };
}

async function renderBalanceText(quota: PersonalQuota): Promise<string> {
  vi.spyOn(coworkerApi, 'quota').mockResolvedValue(quota);
  const container = document.createElement('div');
  document.body.append(container);
  const root = createRoot(container);
  await act(async () => { root.render(<CoworkerBalancePage onAuthRequired={() => {}} refreshNonce={0} />); });
  await act(async () => { await Promise.resolve(); await Promise.resolve(); });
  try {
    return container.textContent ?? '';
  } finally {
    await act(async () => root.unmount());
  }
}

afterEach(() => {
  vi.restoreAllMocks();
  document.body.innerHTML = '';
});

describe('CoworkerBalancePage spending group', () => {
  it('shows the remaining percentage and snapshot time for a bounded quota', async () => {
    const text = await renderBalanceText(quotaWith({ quota_micro_usd: 100, remaining_micro_usd: 75 }));
    expect(text).toContain('75% coworker.left');
    expect(text).toContain('coworker.balance.updated_at');
    expect(text).toContain('coworker.balance.quota');
    expect(text.match(/coworker\.balance\.quota/g)).toHaveLength(1);
  });

  it('shows only the total cap with the authoritative remaining for a sparse positive key', async () => {
    const text = await renderBalanceText(quotaWith({
      quota_micro_usd: 5_000_000,
      settled_spend_micro_usd: 1_250_000,
      remaining_micro_usd: 3_750_000,
    }));

    expect(text).toContain('coworker.balance.spending_title');
    expect(text).toContain('$1.25 / $5.00');
    expect(text).toContain('$3.75');
    expect(text).not.toContain('coworker.balance.tokens_title');
    expect(text).not.toContain('coworker.balance.access_title');
    expect(text).not.toContain('coworker.balance.no_limits');
    expect(text).not.toContain('coworker.balance.daily');
  });

  it('adds spent and held detail when a hold is outstanding and counts the hold against the cap', async () => {
    const text = await renderBalanceText(quotaWith({
      quota_micro_usd: 5_000_000,
      settled_spend_micro_usd: 1_000_000,
      held_amount_micro_usd: 500_000,
      remaining_micro_usd: 3_500_000,
    }));

    expect(text).toContain('$1.50 / $5.00');
    expect(text).toContain('coworker.balance.spent $1.00');
    expect(text).toContain('coworker.balance.held $0.50');
  });

  it('keeps sub-cent precision and trims trailing zeros beyond cents', async () => {
    const text = await renderBalanceText(quotaWith({
      quota_micro_usd: 2_500,
      settled_spend_micro_usd: 1,
      remaining_micro_usd: 2_499,
    }));

    expect(text).toContain('$0.000001 / $0.0025');
    expect(text).toContain('$0.002499');
  });

  it('clamps the capacity percentage while retaining the signed balance', async () => {
    const text = await renderBalanceText(quotaWith({ quota_micro_usd: 100, remaining_micro_usd: -10 }));
    expect(text).toContain('-$0.00001');
    expect(text).toContain('0%');
    expect(text).not.toContain('-10%');
  });

  it('marks a bounded total with zero remaining as exhausted', async () => {
    const text = await renderBalanceText(quotaWith({
      quota_micro_usd: 5_000_000,
      settled_spend_micro_usd: 5_000_000,
      remaining_micro_usd: 0,
    }));

    expect(text).toContain('coworker.balance.exhausted');
    expect(text).toContain('$0.00');
  });

  it('keeps a negative remaining amount on a bounded total and marks it exhausted', async () => {
    const text = await renderBalanceText(quotaWith({
      quota_micro_usd: 5_000_000,
      settled_spend_micro_usd: 5_250_000,
      remaining_micro_usd: -250_000,
    }));

    expect(text).toContain('coworker.balance.exhausted');
    expect(text).toContain('-$0.25');
  });

  it('shows unknown remaining without claiming unlimited for a bounded total', async () => {
    const text = await renderBalanceText(quotaWith({
      quota_micro_usd: 5_000_000,
      remaining_micro_usd: null,
    }));

    expect(text).toContain('coworker.balance.unknown');
    expect(text).not.toContain('coworker.balance.exhausted');
  });

  it('renders null caps as compact unknown rows instead of hiding them', async () => {
    const text = await renderBalanceText(quotaWith({
      quota_micro_usd: null,
      daily_quota_micro_usd: null,
      remaining_micro_usd: null,
    }));

    expect(text).toContain('coworker.balance.quota');
    expect(text).toContain('coworker.balance.daily');
    expect(text).toContain('coworker.balance.unknown');
    expect(text).not.toContain('coworker.balance.no_limits');
  });

  it('pairs a positive daily cap with overview spend that already includes holds', async () => {
    const text = await renderBalanceText(quotaWith({
      daily_quota_micro_usd: 2_000_000,
      overview: overview({ daily_micro_usd: 2_500_000 }),
    }));

    expect(text).toContain('coworker.balance.daily');
    expect(text).toContain('$2.50 / $2.00');
    expect(text).toContain('coworker.balance.exhausted');
    expect(text).toContain('-$0.50');
    expect(text).not.toContain('coworker.balance.quota');
  });

  it('shows unknown period usage when overview is missing', async () => {
    const text = await renderBalanceText(quotaWith({
      monthly_quota_micro_usd: 2_000_000,
    }));

    expect(text).toContain('coworker.balance.monthly');
    expect(text).toContain('coworker.balance.unknown / $2.00');
    expect(text).not.toContain('coworker.balance.exhausted');
  });
});

describe('CoworkerBalancePage token limits group', () => {
  it('does not chart invalid negative token usage', async () => {
    const text = await renderBalanceText(quotaWith({
      model_token_limits: [tokenLimit('model', { daily: tokenView(100) })],
      model_token_usage: [tokenUsage('model', { daily_used: -1 })],
    }));
    expect(text).not.toContain('coworker.remaining_percent');
  });

  it('matches usage to each limit by exact pattern and keeps the configured pattern order', async () => {
    const text = await renderBalanceText(quotaWith({
      model_token_limits: [
        tokenLimit('claude-*', { daily: tokenView(1_000) }),
        tokenLimit('claude-opus', { daily: tokenView(500) }),
      ],
      model_token_usage: [
        tokenUsage('claude-opus', { daily_used: 300 }),
        tokenUsage('claude-*', { daily_used: 900 }),
      ],
    }));

    expect(text).toContain('coworker.balance.tokens_title');
    expect(text).toContain('900 tokens / 1,000 tokens');
    expect(text).toContain('300 tokens / 500 tokens');
    expect(text.indexOf('claude-*')).toBeLessThan(text.indexOf('claude-opus'));
  });

  it('omits zero-token periods regardless of mode and shows only positive caps', async () => {
    const text = await renderBalanceText(quotaWith({
      model_token_limits: [
        tokenLimit('gpt-5', {
          total: tokenView(0, 'available'),
          daily: tokenView(0, 'unlimited'),
          weekly: tokenView(2_000, 'unlimited'),
          monthly: tokenView(0, 'available'),
        }),
      ],
      model_token_usage: [tokenUsage('gpt-5', { weekly_used: 750 })],
    }));

    expect(text).toContain('coworker.balance.period.weekly');
    expect(text).toContain('750 tokens / 2,000 tokens');
    expect(text).toContain('coworker.balance.remaining 1,250 tokens');
    expect(text).not.toContain('coworker.balance.period.total');
    expect(text).not.toContain('coworker.balance.period.daily');
    expect(text).not.toContain('coworker.balance.period.monthly');
  });

  it('marks an exhausted token cap textually and shows zero remaining', async () => {
    const text = await renderBalanceText(quotaWith({
      model_token_limits: [tokenLimit('claude-*', { total: tokenView(1_000) })],
      model_token_usage: [tokenUsage('claude-*', { total_used: 1_000 })],
    }));

    expect(text).toContain('1,000 tokens / 1,000 tokens');
    expect(text).toContain('coworker.balance.exhausted');
    expect(text).toContain('coworker.balance.remaining 0 tokens');
  });

  it('shows unknown usage when model token usage is missing for a capped pattern', async () => {
    const text = await renderBalanceText(quotaWith({
      model_token_limits: [tokenLimit('claude-*', { daily: tokenView(1_000) })],
    }));

    expect(text).toContain('coworker.balance.unknown / 1,000 tokens');
    expect(text).not.toContain('coworker.balance.exhausted');
  });

  it('shows unknown usage for a capped pattern with no matching usage row', async () => {
    const text = await renderBalanceText(quotaWith({
      model_token_limits: [tokenLimit('claude-*', { daily: tokenView(1_000) })],
      model_token_usage: [tokenUsage('gpt-5', { daily_used: 40 })],
    }));

    expect(text).toContain('coworker.balance.unknown / 1,000 tokens');
    expect(text).not.toContain('40 tokens');
  });

  it('shows a zero used count as a known value rather than unknown', async () => {
    const text = await renderBalanceText(quotaWith({
      model_token_limits: [tokenLimit('claude-*', { daily: tokenView(1_000) })],
      model_token_usage: [tokenUsage('claude-*', { daily_used: 0 })],
    }));

    expect(text).toContain('0 tokens / 1,000 tokens');
    expect(text).not.toContain('coworker.balance.unknown');
  });
});

describe('CoworkerBalancePage access group', () => {
  it('shows positive concurrency against active reservations from overview', async () => {
    const text = await renderBalanceText(quotaWith({
      max_concurrent_requests: 4,
      overview: overview({ active_reservations: 1 }),
    }));

    expect(text).toContain('coworker.balance.access_title');
    expect(text).toContain('1 / 4 requests');
  });

  it('shows unknown active reservations when overview is missing', async () => {
    const text = await renderBalanceText(quotaWith({ max_concurrent_requests: 2 }));

    expect(text).toContain('coworker.balance.unknown / 2 requests');
  });

  it('hides concurrency when it is zero', async () => {
    const text = await renderBalanceText(quotaWith({
      max_concurrent_requests: 0,
      allowed_models: ['claude-sonnet'],
    }));

    expect(text).toContain('claude-sonnet');
    expect(text).not.toContain('requests');
  });

  it('lists a nonempty allowlist and an expiry when set', async () => {
    const text = await renderBalanceText(quotaWith({
      allowed_models: ['claude-sonnet', 'gpt-5'],
      expires_at: '2027-01-01T00:00:00Z',
    }));

    expect(text).toContain('claude-sonnet');
    expect(text).toContain('gpt-5');
    expect(text).toContain('coworker.balance.expires_at');
    expect(text).toContain(new Date('2027-01-01T00:00:00Z').toLocaleString());
  });

  it('states that unmatched models are blocked and keeps uncapped pattern exceptions listed', async () => {
    const text = await renderBalanceText(quotaWith({
      unmatched_models_mode: 'disabled',
      model_token_limits: [
        tokenLimit('claude-*', { daily: tokenView(1_000) }),
        tokenLimit('gpt-5'),
      ],
      model_token_usage: [tokenUsage('claude-*'), tokenUsage('gpt-5')],
    }));

    expect(text).toContain('coworker.balance.unmatched_models');
    expect(text).toContain('coworker.balance.unmatched_blocked');
    expect(text).toContain('gpt-5');
    expect(text).toContain('coworker.balance.no_token_cap');
    expect(text).not.toContain('coworker.balance.no_limits');
  });

  it('does not claim an unmatched restriction for a non-canonical mode value', async () => {
    const text = await renderBalanceText(quotaWith({ unmatched_models_mode: 'deny' }));

    expect(text).not.toContain('coworker.balance.unmatched_models');
    expect(text).toContain('coworker.balance.no_limits');
  });
});

describe('CoworkerBalancePage unrestricted and failure states', () => {
  it('shows one no-limits message for an unlimited key even when usage and overview exist', async () => {
    const text = await renderBalanceText(quotaWith({
      model_token_usage: [tokenUsage('claude-*', { daily_used: 900 })],
      overview: overview({ daily_micro_usd: 1_000_000, active_reservations: 1 }),
    }));

    expect(text).toContain('coworker.balance.no_limits');
    expect(text).not.toContain('coworker.balance.spending_title');
    expect(text).not.toContain('coworker.balance.tokens_title');
    expect(text).not.toContain('coworker.balance.access_title');
  });

  it('shows the unavailable banner and no no-limits message when the upstream request fails', async () => {
    vi.spyOn(coworkerApi, 'quota').mockRejectedValue(new Error('upstream down'));
    const container = document.createElement('div');
    document.body.append(container);
    const root = createRoot(container);
    await act(async () => { root.render(<CoworkerBalancePage onAuthRequired={() => {}} refreshNonce={0} />); });
    await act(async () => { await Promise.resolve(); await Promise.resolve(); });
    try {
      expect(container.textContent).toContain('coworker.load_failed');
      expect(container.querySelectorAll('[role="alert"]')).toHaveLength(1);
      expect(container.textContent).toContain('common.retry');
      expect(container.textContent).not.toContain('coworker.balance.no_limits');
    } finally {
      await act(async () => root.unmount());
    }
  });
});

describe('renderRemaining compatibility', () => {
  const fakeT = (key: string) => key;

  it('treats a negative remaining on a bounded total as exhausted', () => {
    const result = renderRemaining({ ...unrestrictedQuota, quota_micro_usd: 5_000_000, remaining_micro_usd: -1 }, fakeT);
    expect(result.exhausted).toBe(true);
    expect(result.text).toBe('coworker.balance.exhausted');
  });
});
