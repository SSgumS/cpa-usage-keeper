import { describe, expect, it } from 'vitest';
import { formatCost } from '../CoworkerRequestEventsPage';
import { renderRemaining } from '../CoworkerOverviewPage';
import type { CoworkerEvent, PersonalQuota } from '../coworkerApi';

// Page tests pin the honesty contract: unavailable cost never renders as zero,
// freshness banners always render real timestamps, incomplete states visible,
// and an exhausted bounded quota never renders as unlimited.
// (ref: DL-006)
const fakeT = (key: string) => key;

const quotaBase: PersonalQuota = {
  quota_micro_usd: null,
  daily_quota_micro_usd: null,
  weekly_quota_micro_usd: null,
  monthly_quota_micro_usd: null,
  settled_spend_micro_usd: 0,
  held_amount_micro_usd: 0,
  remaining_micro_usd: null,
  max_concurrent_requests: 1,
  allowed_models: [],
  model_token_limits: null,
  unmatched_models_mode: '',
  expires_at: null,
  fetched_at: '2026-01-01T00:00:00Z',
};

describe('coworker pages', () => {
  const baseEvent = { cost_available: false, cost_micro_usd: undefined } as CoworkerEvent;

  it('renders unavailable cost honestly', () => {
    expect(formatCost(baseEvent)).toBe('—');
  });

  it('renders exact micro-USD cost when available', () => {
    expect(formatCost({ ...baseEvent, cost_available: true, cost_micro_usd: 1_500_000 })).toBe('$1.500000');
  });

  it('renders zero remaining with a bounded quota as exhausted, never unlimited', () => {
    const result = renderRemaining({ ...quotaBase, quota_micro_usd: 5_000_000, remaining_micro_usd: 0 }, fakeT);
    expect(result.exhausted).toBe(true);
    expect(result.text).toBe('coworker.balance.exhausted');
  });

  it('renders null remaining with a bounded quota as unknown', () => {
    const result = renderRemaining({ ...quotaBase, quota_micro_usd: 5_000_000, remaining_micro_usd: null }, fakeT);
    expect(result.exhausted).toBe(false);
    expect(result.text).toBe('coworker.balance.unknown');
  });

  it('renders zero remaining without a bounded quota as unlimited', () => {
    const result = renderRemaining({ ...quotaBase, quota_micro_usd: 0, remaining_micro_usd: 0 }, fakeT);
    expect(result.exhausted).toBe(false);
    expect(result.text).toBe('coworker.balance.unlimited');
  });

  it('renders null remaining without any quota as unlimited', () => {
    const result = renderRemaining({ ...quotaBase, quota_micro_usd: null, remaining_micro_usd: null }, fakeT);
    expect(result.exhausted).toBe(false);
    expect(result.text).toBe('coworker.balance.unlimited');
  });

  it('renders a positive remaining balance as a dollar amount', () => {
    const result = renderRemaining({ ...quotaBase, quota_micro_usd: 5_000_000, remaining_micro_usd: 2_500_000 }, fakeT);
    expect(result.exhausted).toBe(false);
    expect(result.text).toBe('$2.50');
  });
});
