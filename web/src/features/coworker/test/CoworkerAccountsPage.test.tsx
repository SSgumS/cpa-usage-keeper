// @vitest-environment happy-dom
import React, { act } from 'react';
import { createRoot, type Root } from 'react-dom/client';
import { renderToStaticMarkup } from 'react-dom/server';
import { afterEach, describe, expect, it, vi } from 'vitest';
import i18n, { SUPPORTED_LANGUAGES } from '../../../i18n';
import type { ConnectedAccount, ConnectedAccountsResponse, RoutingTier } from '../coworkerApi';
import {
  ConnectedAccountsBanners,
  ConnectedAccountsContent,
  RoutingTierPanel,
} from '../CoworkerAccountsPage';
import { buildBackendColorSlots, buildRoutingChart, buildRoutingTiers } from '../accountsRouting';

vi.mock('react-i18next', async (importOriginal) => ({
  ...await importOriginal<typeof import('react-i18next')>(),
  useTranslation: () => ({
    t: (key: string, options?: Record<string, unknown>) => (options ? `${key}(${Object.values(options).join(',')})` : key),
  }),
}));

globalThis.IS_REACT_ACT_ENVIRONMENT = true;

let mountedRoot: Root | null = null;

afterEach(() => {
  act(() => mountedRoot?.unmount());
  mountedRoot = null;
  vi.restoreAllMocks();
  document.body.innerHTML = '';
});

const baseResponse: ConnectedAccountsResponse = {
  items: [],
  incomplete: false,
  stale: false,
};

const account = (overrides: Partial<ConnectedAccount> = {}): ConnectedAccount => ({
  pseudonym: 'acct-alpha',
  provider: 'anthropic',
  status: 'active',
  kind: 'auth',
  models: [],
  windows: [],
  ...overrides,
});

const routedTiers: RoutingTier[] = [
  {
    alias: 'low',
    backends: [
      { provider: 'openai', model: 'gpt-small', share: 0.6 },
      { provider: 'anthropic', model: '', share: 0.4 },
      { provider: 'gemini', model: 'standby-only', share: 0.9, standby: true },
    ],
  },
];

describe('routing mix panels', () => {
  it('renders four tier panels with no-data copy when the response has no routing data', () => {
    const html = renderToStaticMarkup(<ConnectedAccountsContent data={baseResponse} />);
    for (const key of [
      'coworker.accounts.routing_tier_low',
      'coworker.accounts.routing_tier_med',
      'coworker.accounts.routing_tier_high',
      'coworker.accounts.routing_tier_xhigh',
    ]) {
      expect(html).toContain(key);
    }
    expect(html.split('coworker.accounts.routing_no_data').length - 1).toBe(4);
    expect(html).not.toContain('stroke-dasharray');
  });

  it('names each configured backend with its rounded percentage and resolves empty models', () => {
    const html = renderToStaticMarkup(
      <ConnectedAccountsContent data={{ ...baseResponse, tiers: routedTiers }} />,
    );
    expect(html).toContain('openai · gpt-small');
    expect(html).toContain('60%');
    expect(html).toContain('coworker.accounts.routing_center_backends');
    expect(html).toContain('>2</text>');
    expect(html).toContain('anthropic · coworker.accounts.routing_unresolved_model');
    expect(html).toContain('40%');
  });

  it('preserves precision for tiny and nearly complete shares', () => {
    const html = renderToStaticMarkup(<ConnectedAccountsContent data={{ ...baseResponse, tiers: [
      { alias: 'low', backends: [{ provider: 'a', model: 'a', share: 0.00001 }, { provider: 'b', model: 'b', share: 0.99999 }] },
      { alias: 'med', backends: [{ provider: 'c', model: 'c', share: 0.1234 }, { provider: 'd', model: 'd', share: 0.8766 }] },
    ] }} />);
    expect(html).toContain('&lt;0.01%');
    expect(html).toContain('&gt;99.99%');
    expect(html).toContain('12.34%');
  });

  it('draws every positive visible segment when many backends have tiny shares', () => {
    const tiers: RoutingTier[] = [{ alias: 'low', backends: Array.from({ length: 200 }, (_, index) => ({
      provider: `p${index}`, model: 'm', share: 0.005,
    })) }];
    const view = buildRoutingTiers(tiers)[0];
    const html = renderToStaticMarkup(<RoutingTierPanel tier={view} colorSlots={buildBackendColorSlots([view])} />);
    expect(html.match(/stroke-dasharray=/g)).toHaveLength(8);
    expect(html).toContain('coworker.accounts.routing_other(193)');
  });

  it('does not chart inconsistent shares above 100%', () => {
    const tiers: RoutingTier[] = [{ alias: 'low', backends: [
      { provider: 'a', model: 'm', share: 0.8 },
      { provider: 'b', model: 'm', share: 0.8 },
    ] }];
    const view = buildRoutingTiers(tiers)[0];
    const html = renderToStaticMarkup(<RoutingTierPanel tier={view} colorSlots={buildBackendColorSlots([view])} />);
    expect(html).toContain('coworker.accounts.routing_inconsistent');
    expect(html).not.toContain('stroke-dasharray');
  });

  it('does not chart incomplete primary shares below 100%', () => {
    const tiers: RoutingTier[] = [{ alias: 'low', backends: [
      { provider: 'a', model: 'm', share: 0.4 },
    ] }];
    const view = buildRoutingTiers(tiers)[0];
    const html = renderToStaticMarkup(<RoutingTierPanel tier={view} colorSlots={buildBackendColorSlots([view])} />);
    expect(html).toContain('coworker.accounts.routing_inconsistent');
    expect(html).not.toContain('stroke-dasharray');
  });

  it('lists standby backends separately and keeps them out of the chart label', () => {
    const view = buildRoutingTiers(routedTiers)[0];
    const html = renderToStaticMarkup(<RoutingTierPanel tier={view} colorSlots={buildBackendColorSlots([view])} />);
    expect(html).toContain('coworker.accounts.routing_standby');
    expect(html).toContain('gemini · standby-only');
    const ariaLabel = html.match(/aria-label="([^"]*)"/)?.[1] ?? '';
    expect(ariaLabel).not.toContain('gemini');
    expect(ariaLabel).toContain('openai');
  });

  it('always explains that shares are configured, not observed, and names affinity and failover', () => {
    const html = renderToStaticMarkup(<ConnectedAccountsContent data={baseResponse} />);
    expect(html).toContain('coworker.accounts.routing_note');
  });

  it('flags unknown and non-native strategies and raises none for the native pair', () => {
    const unknown = renderToStaticMarkup(<ConnectedAccountsContent data={baseResponse} />);
    expect(unknown).toContain('coworker.accounts.flag_cm_unknown');
    expect(unknown).toContain('coworker.accounts.flag_cpa_unknown');

    const nonNative = renderToStaticMarkup(
      <ConnectedAccountsContent data={{ ...baseResponse, routing_strategy: 'round-robin', cpa_strategy: 'fill-first' }} />,
    );
    expect(nonNative).toContain('coworker.accounts.flag_cm_not_native');
    expect(nonNative).toContain('coworker.accounts.flag_cpa_not_weighted');

    const native = renderToStaticMarkup(
      <ConnectedAccountsContent data={{ ...baseResponse, routing_strategy: 'cpa-native', cpa_strategy: 'weighted-round-robin' }} />,
    );
    expect(native).not.toContain('coworker.accounts.flag_');
  });

  it('keeps a bounded chart with a fold for backends beyond seven', () => {
    const many: RoutingTier[] = [{
      alias: 'med',
      backends: Array.from({ length: 9 }, (_, index) => ({ provider: `p${index}`, model: 'm', share: (9 - index) / 45 })),
    }];
    const view = buildRoutingTiers(many)[1];
    expect(buildRoutingChart(view.primary, buildBackendColorSlots([view])).other).toHaveLength(2);
    const html = renderToStaticMarkup(<RoutingTierPanel tier={view} colorSlots={buildBackendColorSlots([view])} />);
    expect(html).toContain('coworker.accounts.routing_other(2)');
  });

  it('shows a count of invalid shares instead of drawing them', () => {
    const invalid: RoutingTier[] = [{ alias: 'high', backends: [{ provider: 'x', model: 'y', share: Number.NaN }] }];
    const html = renderToStaticMarkup(<RoutingTierPanel tier={buildRoutingTiers(invalid)[2]} colorSlots={buildBackendColorSlots(buildRoutingTiers(invalid))} />);
    expect(html).toContain('coworker.accounts.routing_invalid_share(1)');
    expect(html).not.toContain('stroke-dasharray');
  });
});

describe('connected account cards', () => {
  it('groups auth and AI provider credentials under their own kind headings', () => {
    const html = renderToStaticMarkup(
      <ConnectedAccountsContent
        data={{
          ...baseResponse,
          items: [account({ pseudonym: 'oauth-1' }), account({ pseudonym: 'key-1', kind: 'ai_provider' })],
        }}
      />,
    );
    expect(html).toContain('coworker.accounts.kind_auth');
    expect(html).toContain('coworker.accounts.kind_ai_provider');
    expect(html.indexOf('oauth-1')).toBeLessThan(html.indexOf('key-1'));
  });

  it('marks disabled and unavailable accounts and maps status instead of echoing raw text', () => {
    const html = renderToStaticMarkup(
      <ConnectedAccountsContent
        data={{
          ...baseResponse,
          items: [account({ pseudonym: 'off-1', disabled: true, status: 'unavailable' }), account({ pseudonym: 'raw-1', status: 'weird-upstream' })],
        }}
      />,
    );
    expect(html).toContain('coworker.accounts.disabled');
    expect(html).toContain('coworker.accounts.status_unavailable');
    expect(html).toContain('coworker.accounts.status_other');
    expect(html).not.toContain('weird-upstream');
  });

  it('shows remaining percentage above models without treating percentage as a unit name', () => {
    const html = renderToStaticMarkup(<ConnectedAccountsContent data={{ ...baseResponse, items: [account({
      models: ['model-one'], windows: [{ id: 'w', label: '5h', unit: 'percentage', remaining: 75, limit: 100, used_ratio: 0.25 }],
    })] }} />);
    expect(html).toContain('75%');
    expect(html).not.toContain('75 percentage');
    const container = document.createElement('div');
    container.innerHTML = html;
    expect(container.textContent?.match(/75%/g)).toHaveLength(1);
    expect(html.indexOf('5h')).toBeLessThan(html.indexOf('model-one'));
    expect(html).toContain('coworker.balance.remaining');
  });

  it('shows unknown remaining for a used-only window', () => {
    const html = renderToStaticMarkup(<ConnectedAccountsContent data={{ ...baseResponse, items: [account({ windows: [
      { id: 'w', label: 'used only', unit: 'requests', used: 8 },
    ] })] }} />);
    expect(html).toContain('coworker.balance.unknown');
    expect(html).toContain('coworker.used');
    expect(html).toContain('8 requests');
  });

  it('places the remaining percentage before used details', () => {
    const html = renderToStaticMarkup(<ConnectedAccountsContent data={{ ...baseResponse, items: [account({ windows: [
      { id: 'w', label: 'window', unit: 'requests', remaining: 75, used: 25, limit: 100 },
    ] })] }} />);
    const container = document.createElement('div');
    container.innerHTML = html;
    const text = container.textContent ?? '';
    expect(text.indexOf('75%')).toBeLessThan(text.indexOf('coworker.used'));
    expect(text).toContain('75% coworker.left');
  });

  it('avoids meters for contradictory and invalid window data', () => {
    const html = renderToStaticMarkup(<ConnectedAccountsContent data={{ ...baseResponse, items: [account({ windows: [
      { id: 'a', label: 'contradictory', unit: 'req', remaining: 75, limit: 100, used_ratio: 0.9 },
      { id: 'b', label: 'invalid', unit: 'req', remaining: 120, limit: 100 },
    ] })] }} />);
    expect(html).not.toContain('remainingTrack');
    expect(html).toContain('coworker.accounts.window_inconsistent');
    expect(html).toContain('75 / 100 req');
    expect(html).toContain('coworker.accounts.reported_usage: 90%');
  });

  it('does not display invalid reported usage ratios', () => {
    const html = renderToStaticMarkup(<ConnectedAccountsContent data={{ ...baseResponse, items: [account({ windows: [
      { id: 'a', label: 'negative', unit: 'req', used_ratio: -0.1 },
      { id: 'b', label: 'above one', unit: 'req', used_ratio: 1.1 },
      { id: 'c', label: 'not finite', unit: 'req', used_ratio: NaN },
    ] })] }} />);
    expect(html).toContain('coworker.accounts.window_inconsistent');
    expect(html).not.toContain('coworker.accounts.reported_usage');
    expect(html).not.toContain('remainingTrack');
  });

  it('shows a supplied ratio with a limit and no invented remaining amount', () => {
    const html = renderToStaticMarkup(<ConnectedAccountsContent data={{ ...baseResponse, items: [account({ windows: [
      { id: 'a', label: 'ratio-limit', unit: 'req', limit: 100, used_ratio: 0.25 },
    ] })] }} />);
    expect(html).toContain('75%');
    expect(html).not.toContain('coworker.balance.unknown');
    expect(html).not.toContain('75 req');
  });

  it('checks used counts against the supplied ratio', () => {
    const html = renderToStaticMarkup(<ConnectedAccountsContent data={{ ...baseResponse, items: [account({ windows: [
      { id: 'a', label: 'used', unit: 'req', limit: 100, used: 80, used_ratio: 0.25 },
    ] })] }} />);
    expect(html).toContain('coworker.accounts.window_inconsistent');
    expect(html).not.toContain('remainingTrack');
  });

  it('shows a ratio-only window without inventing a count', () => {
    const html = renderToStaticMarkup(<ConnectedAccountsContent data={{ ...baseResponse, items: [account({ windows: [
      { id: 'a', label: 'ratio-only', unit: 'req', used_ratio: 0.25 },
    ] })] }} />);
    expect(html).toContain('coworker.remaining_percent');
    expect(html).toContain('75%');
    expect(html).not.toContain('coworker.balance.unknown');
  });

  it('renders accounts without windows as no-windows and keeps unknown quota values unknown', () => {
    const html = renderToStaticMarkup(
      <ConnectedAccountsContent
        data={{
          ...baseResponse,
          items: [
            account({ pseudonym: 'empty-1' }),
            account({
              pseudonym: 'quota-1',
              windows: [{ id: 'w1', label: '5h', unit: 'req' }],
            }),
          ],
        }}
      />,
    );
    expect(html).toContain('coworker.accounts.no_windows');
    expect(html).toContain('coworker.balance.unknown');
  });

  it('renders legacy items that omit kind and models without crashing', () => {
    const legacy = { pseudonym: 'legacy-1', provider: 'openai', status: 'active', windows: [] } as ConnectedAccount;
    const html = renderToStaticMarkup(<ConnectedAccountsContent data={{ ...baseResponse, items: [legacy] }} />);
    expect(html).toContain('coworker.accounts.kind_unknown');
    expect(html).toContain('coworker.accounts.models_none');
    expect(html).toContain('legacy-1');
  });

  it('never renders secret-looking extra fields or the raw untrusted message', () => {
    const leaky = { ...account({ pseudonym: 'safe-1' }), api_key: 'sk-SECRET-VALUE' } as ConnectedAccount;
    const html = renderToStaticMarkup(
      <ConnectedAccountsContent data={{ ...baseResponse, items: [leaky], message: 'raw backend message XYZ' }} />,
    );
    expect(html).toContain('safe-1');
    expect(html).not.toContain('sk-SECRET-VALUE');
    expect(html).not.toContain('raw backend message XYZ');
  });

  it('renders inventory and quota incompleteness as explicit banners', () => {
    const html = renderToStaticMarkup(
      <ConnectedAccountsBanners data={{ ...baseResponse, inventory_incomplete: true, quotas_incomplete: true }} />,
    );
    expect(html).toContain('coworker.accounts.inventory_incomplete');
    expect(html).toContain('coworker.accounts.quotas_incomplete');
  });

  it('renders no banners when the new completeness fields are missing', () => {
    const html = renderToStaticMarkup(<ConnectedAccountsBanners data={baseResponse} />);
    expect(html).not.toContain('coworker.accounts.inventory_incomplete');
    expect(html).not.toContain('coworker.accounts.quotas_incomplete');
  });
});

describe('model list disclosure', () => {
  it('collapses long model lists and expands them on demand', () => {
    const models = ['m1', 'm2', 'm3', 'm4', 'm5', 'm6'];
    const container = document.createElement('div');
    document.body.appendChild(container);
    mountedRoot = createRoot(container);
    act(() => {
      mountedRoot?.render(<ConnectedAccountsContent data={{ ...baseResponse, items: [account({ models })] }} />);
    });

    const toggle = () => container.querySelector('button[aria-expanded]') as HTMLButtonElement;
    expect(toggle().textContent).toContain('coworker.accounts.models_show_all(6)');
    expect(container.querySelectorAll('li[title^="m"]')).toHaveLength(4);

    act(() => toggle().click());
    expect(toggle().getAttribute('aria-expanded')).toBe('true');
    expect(container.querySelectorAll('li[title^="m"]')).toHaveLength(6);
  });
});

describe('connected accounts translations', () => {
  const keys = [
    'coworker.accounts.window_inconsistent',
    'coworker.accounts.reported_usage',
    'coworker.accounts.inventory_incomplete',
    'coworker.accounts.quotas_incomplete',
    'coworker.accounts.kind_auth',
    'coworker.accounts.kind_ai_provider',
    'coworker.accounts.kind_unknown',
    'coworker.accounts.disabled',
    'coworker.accounts.status_fresh',
    'coworker.accounts.status_stale',
    'coworker.accounts.status_idle',
    'coworker.accounts.status_disabled',
    'coworker.accounts.status_error',
    'coworker.accounts.status_pending',
    'coworker.accounts.status_refreshing',
    'coworker.accounts.status_active',
    'coworker.accounts.status_unavailable',
    'coworker.accounts.status_unknown',
    'coworker.accounts.status_other',
    'coworker.accounts.models',
    'coworker.accounts.models_none',
    'coworker.accounts.models_show_all',
    'coworker.accounts.models_show_less',
    'coworker.accounts.routing_title',
    'coworker.accounts.routing_note',
    'coworker.accounts.routing_tier_low',
    'coworker.accounts.routing_tier_med',
    'coworker.accounts.routing_tier_high',
    'coworker.accounts.routing_tier_xhigh',
    'coworker.accounts.routing_no_data',
    'coworker.accounts.routing_inconsistent',
    'coworker.accounts.routing_standby',
    'coworker.accounts.routing_unresolved_model',
    'coworker.accounts.routing_other',
    'coworker.accounts.routing_invalid_share',
    'coworker.accounts.routing_center_backends',
    'coworker.accounts.routing_center_selected',
    'coworker.accounts.routing_chart_aria',
    'coworker.accounts.flag_cm_not_native',
    'coworker.accounts.flag_cpa_not_weighted',
    'coworker.accounts.flag_cm_unknown',
    'coworker.accounts.flag_cpa_unknown',
  ];

  it.each(SUPPORTED_LANGUAGES)('defines every connected accounts string in %s', (language) => {
    for (const key of keys) {
      const message = i18n.getResource(language, 'translation', key);
      expect(typeof message, `${language}:${key}`).toBe('string');
      expect(String(message).trim(), `${language}:${key}`).not.toBe('');
    }
  });
});
