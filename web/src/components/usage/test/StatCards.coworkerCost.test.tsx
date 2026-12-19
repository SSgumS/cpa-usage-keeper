// @vitest-environment happy-dom
import { act } from 'react';
import { createRoot, type Root } from 'react-dom/client';
import { afterEach, beforeEach, describe, expect, it } from 'vitest';
import i18n from '@/i18n';
import { StatCards, type StatCardsProps } from '../StatCards';

const noSparklines: StatCardsProps['sparklines'] = {
  requests: null,
  tokens: null,
  rpm: null,
  tpm: null,
  cacheReadRate: null,
  cost: null,
};

const overviewWithCost = (costMicroUSD: number, costAvailable: boolean) => ({
  summary: { cost_micro_usd: costMicroUSD, cost_available: costAvailable, total_tokens: 10 },
  usage: { total_requests: 4, success_count: 4, total_tokens: 10 },
}) as unknown as StatCardsProps['usage'];

describe('StatCards cost presentation', () => {
  let container: HTMLDivElement;
  let root: Root;

  beforeEach(async () => {
    globalThis.IS_REACT_ACT_ENVIRONMENT = true;
    await i18n.changeLanguage('en');
    container = document.createElement('div');
    document.body.appendChild(container);
    root = createRoot(container);
  });

  afterEach(async () => {
    await act(async () => root.unmount());
    container.remove();
  });

  const render = async (props: Partial<StatCardsProps>) => {
    await act(async () => {
      root.render(
        <StatCards
          usage={null}
          loading={false}
          dailyAverageUsage={null}
          reserveDailyAverage={false}
          sparklines={noSparklines}
          {...props}
        />,
      );
    });
    return container.textContent ?? '';
  };

  it('shows a dash and a no-priced-requests label when every coworker request is unknown or pending', async () => {
    const text = await render({
      usage: overviewWithCost(0, false),
      costCoverage: { requests: 4, priced: 0, unknownOnly: 1, pending: 3, provisional: 0 },
    });
    expect(text).toContain('—');
    expect(text).toContain('No priced requests in this range');
    expect(text).not.toContain('$0.00');
  });

  it('marks a coworker total as partial when some requests remain unpriced', async () => {
    const text = await render({
      usage: overviewWithCost(1_500_000, true),
      costCoverage: { requests: 4, priced: 2, unknownOnly: 1, pending: 1, provisional: 0 },
    });
    expect(text).toContain('$1.50');
    expect(text).toContain('Partial: some requests are unpriced');
    expect(text).not.toContain('No priced requests in this range');
  });

  it('keeps an explicit coworker zero as a real amount without a notice', async () => {
    const text = await render({
      usage: overviewWithCost(0, true),
      costCoverage: { requests: 3, priced: 3, unknownOnly: 0, pending: 0, provisional: 0 },
    });
    expect(text).toContain('$0.00');
    expect(text).not.toContain('—');
    expect(text).not.toContain('No priced requests in this range');
  });

  it('does not show a zero amount while coworker coverage is still loading', async () => {
    const text = await render({
      usage: overviewWithCost(0, false),
      costCoverage: null,
    });
    expect(text).toContain('—');
    expect(text).not.toContain('$0.00');
    expect(text).not.toContain('No priced requests in this range');
  });

  it('keeps the Admin cost card and its pricing hint unchanged when no coverage applies', async () => {
    const text = await render({ usage: overviewWithCost(0, false) });
    expect(text).toContain('Set pricing to calculate cost');
    expect(text).not.toContain('—');
    expect(text).not.toContain('No priced requests in this range');
  });
});
