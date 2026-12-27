import { describe, expect, it } from 'vitest';
import type { RoutingDistributionResponse } from '../coworkerApi';
import { buildObservedTiers, observedChartable } from '../accountsObserved';

const response = (tiers: RoutingDistributionResponse['tiers']): RoutingDistributionResponse => ({
  window_days: 7,
  tiers,
});

describe('buildObservedTiers', () => {
  it('returns all four tiers in fixed order with no traffic when there is no response', () => {
    const views = buildObservedTiers(undefined);
    expect(views.map((view) => view.alias)).toEqual(['low', 'med', 'high', 'xhigh']);
    for (const view of views) {
      expect(view.requests).toBe(0);
      expect(view.backends).toEqual([]);
    }
  });

  it('sorts backends by share and drops rows with no requests', () => {
    const [low] = buildObservedTiers(response([{
      alias: 'low',
      requests: 100,
      backends: [
        { provider: 'codex', model: 'gpt', requests: 10, share: 0.1 },
        { provider: 'claude', model: 'opus', requests: 90, share: 0.9 },
        { provider: 'kimi', model: 'k2', requests: 0, share: 0 },
      ],
    }]));
    expect(low.backends.map((backend) => backend.provider)).toEqual(['claude', 'codex']);
    expect(low.backends[0]).toMatchObject({ requests: 90, share: 0.9, unknownProvider: false });
  });

  it('keeps an unresolved model empty and marks an empty provider as unknown', () => {
    const [, med] = buildObservedTiers(response([{
      alias: 'med',
      requests: 5,
      backends: [{ provider: '', model: '', requests: 5, share: 1 }],
    }]));
    expect(med.backends[0]).toMatchObject({ provider: '', model: '', unknownProvider: true });
  });

  it('counts invalid shares and skips them without inventing a value', () => {
    const [, , high] = buildObservedTiers(response([{
      alias: 'high',
      requests: 9,
      backends: [
        { provider: 'a', model: 'm', requests: 4, share: Number.NaN },
        { provider: 'b', model: 'm', requests: 5, share: 1.2 },
        { provider: 'c', model: 'm', requests: 9, share: 1 },
      ],
    }]));
    expect(high.backends.map((backend) => backend.provider)).toEqual(['c']);
    expect(high.invalidCount).toBe(2);
  });

  it('replaces invalid request counts with zero instead of showing them', () => {
    const [low] = buildObservedTiers(response([{
      alias: 'low',
      requests: Number.NaN,
      backends: [{ provider: 'a', model: 'm', requests: -3, share: 1 }],
    }]));
    expect(low.requests).toBe(0);
    expect(low.backends).toEqual([]);
  });

  it('ignores tiers with unknown aliases', () => {
    const views = buildObservedTiers(response([{
      alias: 'ultra' as 'low',
      requests: 3,
      backends: [{ provider: 'a', model: 'm', requests: 3, share: 1 }],
    }]));
    expect(views.every((view) => view.backends.length === 0)).toBe(true);
  });
});

describe('observedChartable', () => {
  it('charts a tier whose shares total one and not one that is off', () => {
    const [low] = buildObservedTiers(response([{
      alias: 'low',
      requests: 10,
      backends: [
        { provider: 'a', model: 'm', requests: 6, share: 0.6 },
        { provider: 'b', model: 'm', requests: 4, share: 0.4 },
      ],
    }]));
    expect(observedChartable(low)).toBe(true);
    expect(observedChartable({ ...low, backends: [low.backends[0]] })).toBe(false);
    expect(observedChartable({ ...low, backends: [] })).toBe(false);
  });
});

describe('observed backend labels', () => {
  it('carries the server label of each backend', () => {
    const [low] = buildObservedTiers({ tiers: [{ alias: 'low', requests: 1, backends: [
      { provider: 'claude', label: 'Claude', model: 'm', requests: 1, share: 1 },
    ] }] });
    expect(low.backends[0].label).toBe('Claude');
  });
});
