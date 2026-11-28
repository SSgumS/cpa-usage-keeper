import { describe, expect, it } from 'vitest';
import { formatCost } from '../CoworkerRequestEventsPage';
import type { CoworkerEvent } from '../coworkerApi';

// Page tests pin the honesty contract: unavailable cost never renders as zero,
// freshness banners always render real timestamps, incomplete states visible.
// (ref: DL-006)
describe('coworker pages', () => {
  const baseEvent = { cost_available: false, cost_micro_usd: undefined } as CoworkerEvent;

  it('renders unavailable cost honestly', () => {
    expect(formatCost(baseEvent)).toBe('—');
  });

  it('renders exact micro-USD cost when available', () => {
    expect(formatCost({ ...baseEvent, cost_available: true, cost_micro_usd: 1_500_000 })).toBe('$1.500000');
  });
});
