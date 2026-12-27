import { describe, expect, it } from 'vitest';
import type { ConnectedAccount, RoutingTier } from '../coworkerApi';
import {
  MAX_CHART_SLICES,
  accountKind,
  accountStatusKey,
  buildBackendColorSlots,
  buildRoutingChart,
  buildRoutingTiers,
  groupAccountsByKind,
  normalizeModels,
  routingFlags,
  type RoutingBackendView,
} from '../accountsRouting';

const tiers: RoutingTier[] = [
  {
    alias: 'low',
    backends: [
      { provider: 'openai', model: 'gpt-small', share: 0.2 },
      { provider: 'anthropic', model: 'claude-haiku', share: 0.5 },
      { provider: 'gemini', model: '', share: 0.3 },
      { provider: 'openai', model: 'gpt-backup', share: 0.9, standby: true },
    ],
  },
  { alias: 'xhigh', backends: [{ provider: 'anthropic', model: 'claude-opus', share: 1 }] },
];

describe('buildRoutingTiers', () => {
  it('carries the server label of each backend', () => {
    const tiers = buildRoutingTiers([{ alias: 'low', backends: [{ provider: 'claude', label: ' Claude ', model: 'm', share: 1 }] }]);
    expect(tiers[0].primary[0].label).toBe('Claude');
  });

  it('returns all four tiers in fixed order even without data', () => {
    const views = buildRoutingTiers(undefined);
    expect(views.map((view) => view.alias)).toEqual(['low', 'med', 'high', 'xhigh']);
    for (const view of views) {
      expect(view.primary).toEqual([]);
      expect(view.standby).toEqual([]);
      expect(view.invalidCount).toBe(0);
    }
  });

  it('sorts primary backends by share and keeps standby out of primary shares', () => {
    const low = buildRoutingTiers(tiers)[0];
    expect(low.primary.map((backend) => backend.provider)).toEqual(['anthropic', 'gemini', 'openai']);
    expect(low.standby).toHaveLength(1);
    expect(low.standby[0]).toMatchObject({ provider: 'openai', model: 'gpt-backup', state: 'standby' });
    expect(low.standby[0].share).toBe(0);
  });

  it('keeps an unresolved model as an empty string rather than inventing one', () => {
    const low = buildRoutingTiers(tiers)[0];
    expect(low.primary.find((backend) => backend.provider === 'gemini')?.model).toBe('');
  });

  it('skips invalid shares and counts them without inventing a value', () => {
    const malformed = [
      {
        alias: 'med',
        backends: [
          { provider: 'a', model: 'x', share: Number.NaN },
          { provider: 'b', model: 'x', share: 1.5 },
          { provider: 'c', model: 'x', share: -0.1 },
          { provider: 'd', model: 'x', share: '0.4' as unknown as number },
          { provider: '  ', model: 'x', share: 0.4 },
          { provider: 'e', model: 'x', share: 0.4 },
        ],
      },
    ] as RoutingTier[];
    const med = buildRoutingTiers(malformed)[1];
    expect(med.primary.map((backend) => backend.provider)).toEqual(['e']);
    expect(med.invalidCount).toBe(5);
  });

  it('ignores tiers with unknown aliases', () => {
    const unknown = [{ alias: 'ultra', backends: [{ provider: 'x', model: 'y', share: 1 }] }] as unknown as RoutingTier[];
    expect(buildRoutingTiers(unknown).every((view) => view.primary.length === 0)).toBe(true);
  });
});

describe('buildRoutingTiers state model', () => {
  it('keeps active shares, lists standby by priority and unavailable rows with reasons and no share', () => {
    const [low] = buildRoutingTiers([{
      alias: 'low',
      backends: [
        { provider: 'claude', model: 'opus', share: 0.7, state: 'active', priority: 2, accounts: 2 },
        { provider: 'codex', model: 'gpt', share: 0.3, state: 'active', priority: 2, accounts: 1 },
        { provider: 'kimi', model: 'k2', share: 0, state: 'standby', priority: 1, accounts: 1 },
        { provider: 'devin', model: 'd', share: 0.5, state: 'unavailable', reason: 'no_login', accounts: 0 },
        { provider: 'openai', model: 'o', share: 0, state: 'unavailable', reason: 'not_registered', accounts: 1 },
      ],
    }]);
    expect(low.primary.map((backend) => backend.provider)).toEqual(['claude', 'codex']);
    expect(low.primary[0]).toMatchObject({ state: 'active', priority: 2, accounts: 2 });
    expect(low.covered).toEqual([]);
    expect(low.standby.map((backend) => backend.provider)).toEqual(['kimi']);
    expect(low.unavailable.map((backend) => [backend.provider, backend.reason])).toEqual([
      ['devin', 'no_login'],
      ['openai', 'not_registered'],
    ]);
    expect(low.unavailable.every((backend) => backend.share === 0)).toBe(true);
  });

  it('lists active zero-share rows as covered: not charted, not given a share', () => {
    const [low] = buildRoutingTiers([{
      alias: 'low',
      backends: [
        { provider: 'claude', model: '', share: 0.6, state: 'active', accounts: 2 },
        { provider: 'claude', model: 'opus', share: 0, state: 'active', accounts: 2 },
        { provider: 'claude', model: 'haiku', share: 0, state: 'active', accounts: 2 },
      ],
    }]);
    expect(low.primary.map((backend) => backend.model)).toEqual(['']);
    expect(low.covered.map((backend) => backend.model)).toEqual(['opus', 'haiku']);
    expect(low.invalidCount).toBe(0);
  });

  it('reports whether the server sent a tier entry at all', () => {
    const views = buildRoutingTiers([{ alias: 'med', backends: [] }]);
    expect(views.map((view) => view.reported)).toEqual([false, true, false, false]);
  });

  it('falls back to the standby flag when the server sends no state', () => {
    const [low] = buildRoutingTiers([{ alias: 'low', backends: [
      { provider: 'a', model: 'm', share: 1 },
      { provider: 'b', model: 'm', share: 0, standby: true },
    ] }]);
    expect(low.primary.map((backend) => backend.provider)).toEqual(['a']);
    expect(low.standby.map((backend) => backend.provider)).toEqual(['b']);
    expect(low.unavailable).toEqual([]);
    expect(low.primary[0].state).toBe('active');
  });

  it('drops absent or unknown numeric metadata instead of inventing it', () => {
    const [low] = buildRoutingTiers([{ alias: 'low', backends: [
      { provider: 'a', model: 'm', share: 1, state: 'active', priority: Number.NaN, accounts: -2 },
      { provider: 'b', model: 'm', share: 0, state: 'unavailable', reason: 'surprise' },
    ] }]);
    expect(low.primary[0].priority).toBeUndefined();
    expect(low.primary[0].accounts).toBeUndefined();
    expect(low.unavailable[0].reason).toBe('surprise');
  });

  it('counts a missing provider as invalid even for unavailable rows', () => {
    const [low] = buildRoutingTiers([{ alias: 'low', backends: [
      { provider: '', model: 'm', share: 0, state: 'unavailable', reason: 'no_login' },
    ] }]);
    expect(low.unavailable).toEqual([]);
    expect(low.invalidCount).toBe(1);
  });
});

describe('buildRoutingChart', () => {
  const backends = (count: number) => buildRoutingTiers([
    {
      alias: 'high',
      backends: Array.from({ length: count }, (_, index) => ({
        provider: `p${index}`,
        model: 'm',
        share: (count - index) / 100,
      })),
    },
  ])[2].primary;

  it('draws every backend when there are at most seven', () => {
    const chart = buildRoutingChart(backends(MAX_CHART_SLICES), buildBackendColorSlots(buildRoutingTiers([{ alias: 'high', backends: backends(MAX_CHART_SLICES) }])));
    expect(chart.slices).toHaveLength(MAX_CHART_SLICES);
    expect(chart.other).toEqual([]);
  });

  it('folds the tail beyond seven into one other group with its real share', () => {
    const primary = backends(9);
    const chart = buildRoutingChart(primary, buildBackendColorSlots([{ primary }]));
    expect(chart.slices).toHaveLength(MAX_CHART_SLICES);
    expect(chart.other.map((backend) => backend.provider)).toEqual(['p7', 'p8']);
    expect(chart.otherShare).toBeCloseTo(0.02 + 0.01, 10);
  });


  it('keeps backend colors consistent across tiers with different rankings', () => {
    const views = buildRoutingTiers([
      { alias: 'low', backends: [{ provider: 'a', model: 'm', share: 0.7 }, { provider: 'b', model: 'm', share: 0.3 }] },
      { alias: 'med', backends: [{ provider: 'b', model: 'm', share: 0.8 }, { provider: 'a', model: 'm', share: 0.2 }] },
    ]);
    const slots = buildBackendColorSlots(views);
    expect(buildRoutingChart(views[0].primary, slots).slices.map((slice) => slice.slot)).toEqual([1, 2]);
    expect(buildRoutingChart(views[1].primary, slots).slices.map((slice) => slice.slot)).toEqual([2, 1]);
  });

  it('uses seven distinct colors before any color repeats', () => {
    const views = buildRoutingTiers([
      { alias: 'low', backends: Array.from({ length: 7 }, (_, index) => ({ provider: `p${index}`, model: 'm', share: 0.1 })) },
      { alias: 'med', backends: [
        { provider: 'p0', model: 'm', share: 0.4 },
        { provider: 'p7', model: 'm', share: 0.3 },
        { provider: 'p8', model: 'm', share: 0.2 },
      ] },
    ]);
    const slots = buildBackendColorSlots(views);
    const firstSeven = views[0].primary.map((view) => slots.get(view.identity));
    expect(new Set(firstSeven).size).toBe(7);
    // The eighth identity wraps onto slot 1 only after all seven slots are in use.
    expect(slots.get(views[1].primary[1].identity)).toBe(slots.get(views[0].primary[0].identity));
    const slices = buildRoutingChart(views[1].primary, slots).slices;
    expect(slices.every((slice) => slice.slot !== null)).toBe(true);
  });

  it('reports the configured primary total without normalizing it away', () => {
    const chart = buildRoutingChart(buildRoutingTiers(tiers)[0].primary, buildBackendColorSlots(buildRoutingTiers(tiers)));
    expect(chart.total).toBeCloseTo(1, 10);
  });
});

describe('routingFlags', () => {
  it('flags missing strategies as unknown rather than assuming them', () => {
    expect(routingFlags({})).toEqual(['cm_unknown', 'cpa_unknown']);
  });

  it('treats a failed Credit Manager strategy refresh as unknown', () => {
    for (const routing_strategy of ['cpa-native', 'round-robin']) {
      expect(routingFlags({ routing_strategy, routing_strategy_incomplete: true, cpa_strategy: 'weighted-round-robin' })).toEqual(['cm_unknown']);
    }
  });

  it('raises no flags for cpa-native Credit Manager and weighted-round-robin CPA', () => {
    expect(routingFlags({ routing_strategy: 'cpa-native', cpa_strategy: 'weighted-round-robin' })).toEqual([]);
  });

  it('flags a non-native Credit Manager strategy and a non-weighted CPA strategy', () => {
    expect(routingFlags({ routing_strategy: 'round-robin', cpa_strategy: 'round-robin' })).toEqual([
      'cm_not_native',
      'cpa_not_weighted',
    ]);
  });
});

describe('legacy and malformed account fields', () => {
  it('classifies only known account kinds and treats anything else as unclassified', () => {
    expect(accountKind('auth')).toBe('auth');
    expect(accountKind('ai_provider')).toBe('ai_provider');
    expect(accountKind(undefined)).toBe('unknown');
    expect(accountKind('secret-value')).toBe('unknown');
  });

  it('normalizes models to trimmed unique strings and drops non-strings', () => {
    expect(normalizeModels(['low → gpt', ' low → gpt ', '', 3, 'claude'])).toEqual(['low → gpt', 'claude']);
    expect(normalizeModels(undefined)).toEqual([]);
    expect(normalizeModels('not-a-list')).toEqual([]);
  });

  it('maps known statuses and never passes through unrecognized status text', () => {
    for (const status of ['fresh', 'stale', 'idle', 'unavailable', 'active', 'disabled', 'error', 'pending', 'refreshing']) {
      expect(accountStatusKey(status)).toBe(status);
    }
    expect(accountStatusKey('unavailable')).toBe('unavailable');
    expect(accountStatusKey('unknown')).toBe('unknown');
    expect(accountStatusKey(undefined)).toBe('unknown');
    expect(accountStatusKey('<b>raw upstream text</b>')).toBe('other');
  });

  it('groups accounts by kind in fixed order and omits empty groups', () => {
    const account = (pseudonym: string, kind?: string) => ({ pseudonym, kind, provider: 'p', status: 'active', windows: [] }) as unknown as ConnectedAccount;
    const groups = groupAccountsByKind([
      account('k1', 'ai_provider'),
      account('a1', 'auth'),
      account('u1'),
      account('k2', 'ai_provider'),
    ]);
    expect(groups.map((group) => group.kind)).toEqual(['auth', 'ai_provider', 'unknown']);
    expect(groups[1].items.map((item) => item.pseudonym)).toEqual(['k1', 'k2']);
    expect(groupAccountsByKind([])).toEqual([]);
  });
});

describe('chart colours inside one doughnut', () => {
  const view = (key: string, provider: string, share: number): RoutingBackendView => ({
    key, identity: `${provider}\u0000m`, provider, model: 'm', share, state: 'active',
  });

  it('never repeats a colour when the shared slots collide', () => {
    const views = [view('a', 'one', 0.4), view('b', 'two', 0.3), view('c', 'three', 0.2), view('d', 'four', 0.1)];
    const shared = new Map([[views[0].identity, 1], [views[1].identity, 2], [views[2].identity, 1], [views[3].identity, 2]]);
    const slots = buildRoutingChart(views, shared).slices.map((slice) => slice.slot);
    expect(slots.slice(0, 2)).toEqual([1, 2]);
    expect(new Set(slots).size).toBe(4);
  });

  it('gives an unknown provider its own colour slot, whether or not its model is known', () => {
    const views = [view('a', 'one', 0.5), view('', 'named', 0.3), view('', '', 0.2)];
    const shared = new Map([[views[0].identity, 1], [views[1].identity, 2], [views[2].identity, 3]]);
    expect(buildRoutingChart(views, shared).slices.map((slice) => slice.slot)).toEqual([1, 2, 3]);
  });

  it('gives every row in one doughnut its own slot, even when two rows share an identity', () => {
    const views = [view('a', 'one', 0.5), view('a', 'one', 0.3), view('b', 'two', 0.2)];
    const shared = new Map([[views[0].identity, 1], [views[2].identity, 2]]);
    expect(buildRoutingChart(views, shared).slices.map((slice) => slice.slot)).toEqual([1, 3, 2]);
  });

  it('keeps every visible slice unique for up to seven rows that all share one identity', () => {
    const views = Array.from({ length: 8 }, (_, index) => view('a', 'one', 0.1 + index * 0.001));
    const shared = new Map([[views[0].identity, 1]]);
    const slots = buildRoutingChart(views, shared).slices.map((slice) => slice.slot);
    expect(new Set(slots).size).toBe(7);
    expect(slots.every((slot) => slot !== null)).toBe(true);
  });
});
