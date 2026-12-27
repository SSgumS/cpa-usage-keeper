// @vitest-environment happy-dom
import React, { act } from 'react';
import { createRoot, type Root } from 'react-dom/client';
import { renderToStaticMarkup } from 'react-dom/server';
import { afterEach, describe, expect, it, vi } from 'vitest';
import i18n, { SUPPORTED_LANGUAGES } from '../../../i18n';
import { coworkerApi, type ConnectedAccount, type ConnectedAccountsResponse, type RoutingDistributionResponse, type RoutingTier } from '../coworkerApi';
import { ConnectedAccountsBanners, ConnectedAccountsContent } from '../CoworkerAccountsPage';
import { RoutingTierPanel } from '../RoutingMix';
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
      { provider: 'openai', model: 'gpt-small', share: 0.6, state: 'active' },
      { provider: 'anthropic', model: '', share: 0.4, state: 'active' },
      { provider: 'gemini', model: 'standby-only', share: 0, state: 'standby', priority: 2 },
    ],
  },
];

const renderContent = (data: ConnectedAccountsResponse) => renderToStaticMarkup(<ConnectedAccountsContent data={data} />);

const visibleText = (html: string) => {
  const container = document.createElement('div');
  container.innerHTML = html;
  return container.textContent ?? '';
};

describe('configured backend mix', () => {
  it('renders four tier panels with no-data copy when the response has no routing data', () => {
    const html = renderContent(baseResponse);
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

  it('shows nothing configured only when the server reports an empty tier', () => {
    const html = renderContent({ ...baseResponse, tiers: [{ alias: 'med', backends: [] }] });
    expect(html).toContain('coworker.accounts.routing_none_configured');
    expect(html.split('coworker.accounts.routing_no_data').length - 1).toBe(3);
  });

  it('names each configured backend with its rounded percentage and resolves empty models', () => {
    const html = renderContent({ ...baseResponse, tiers: routedTiers });
    expect(html).toContain('OpenAI · gpt-small');
    expect(html).toContain('60%');
    expect(html).toContain('coworker.accounts.routing_center_backends');
    expect(html).toContain('>2</text>');
    expect(html).toContain('Anthropic · coworker.accounts.routing_other_model');
    expect(html).toContain('40%');
  });

  it('preserves precision for tiny and nearly complete shares', () => {
    const html = renderContent({ ...baseResponse, tiers: [
      { alias: 'low', backends: [{ provider: 'a', model: 'a', share: 0.00001 }, { provider: 'b', model: 'b', share: 0.99999 }] },
      { alias: 'med', backends: [{ provider: 'c', model: 'c', share: 0.1234 }, { provider: 'd', model: 'd', share: 0.8766 }] },
    ] });
    expect(html).toContain('&lt;0.01%');
    expect(html).toContain('&gt;99.99%');
    expect(html).toContain('12.34%');
  });

  it('draws every positive visible segment when many backends have tiny shares and lists all of them', () => {
    const tiers: RoutingTier[] = [{ alias: 'low', backends: Array.from({ length: 200 }, (_, index) => ({
      provider: `p${index}`, model: 'm', share: 0.005, state: 'active' as const,
    })) }];
    const view = buildRoutingTiers(tiers)[0];
    const html = renderToStaticMarkup(<RoutingTierPanel tier={view} colorSlots={buildBackendColorSlots([view])} />);
    expect(html.match(/stroke-dasharray=/g)).toHaveLength(8);
    expect(html).toContain('coworker.accounts.routing_other(193)');
    expect(html.match(/<li\b/g)).toHaveLength(200);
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
    expect(html).toContain('80%');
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

  it('lists standby backends with a reason and priority, keeping them out of the chart label', () => {
    const view = buildRoutingTiers(routedTiers)[0];
    const html = renderToStaticMarkup(<RoutingTierPanel tier={view} colorSlots={buildBackendColorSlots([view])} />);
    expect(html).toContain('coworker.accounts.routing_standby');
    expect(html).toContain('Gemini · standby-only');
    expect(html).toContain('coworker.accounts.routing_priority(2)');
    const ariaLabel = html.match(/aria-label="([^"]*)"/)?.[1] ?? '';
    expect(ariaLabel).not.toContain('Gemini');
    expect(ariaLabel).toContain('OpenAI');
  });

  it('keeps active rows with a zero share listed as covered, with a dash and no chart slice', () => {
    const tiers: RoutingTier[] = [{ alias: 'low', backends: [
      { provider: 'claude', model: '', share: 1, state: 'active' },
      { provider: 'claude', model: 'opus', share: 0, state: 'active' },
      { provider: 'claude', model: 'haiku', share: 0, state: 'active' },
    ] }];
    const view = buildRoutingTiers(tiers)[0];
    const html = renderToStaticMarkup(<RoutingTierPanel tier={view} colorSlots={buildBackendColorSlots([view])} />);
    expect(html).toContain('Claude · opus');
    expect(html).toContain('Claude · haiku');
    expect(html).toContain('coworker.accounts.routing_covered');
    expect(html).toContain('—');
    const ariaLabel = html.match(/aria-label="([^"]*)"/)?.[1] ?? '';
    expect(ariaLabel).not.toContain('opus');
    expect(html.match(/stroke-dasharray=/g)).toHaveLength(1);
  });

  it('lists a tier with only unavailable backends with their reasons instead of saying no data', () => {
    const tiers: RoutingTier[] = [{ alias: 'xhigh', backends: [
      { provider: 'devin', model: 'd', share: 0, state: 'unavailable', reason: 'no_login', accounts: 0 },
      { provider: 'openai', model: 'o', share: 0, state: 'unavailable', reason: 'not_registered', accounts: 1 },
      { provider: 'kimi', model: 'k', share: 0, state: 'unavailable', reason: 'disabled', accounts: 3 },
      { provider: 'codex', model: 'c', share: 0, state: 'unavailable', reason: 'zero_weight', accounts: 1 },
    ] }];
    const html = renderContent({ ...baseResponse, tiers });
    expect(html).toContain('coworker.accounts.routing_unavailable');
    expect(html).toContain('coworker.accounts.routing_reason_no_login');
    expect(html).toContain('coworker.accounts.routing_reason_not_registered');
    expect(html).toContain('coworker.accounts.routing_reason_disabled');
    expect(html).toContain('coworker.accounts.routing_reason_zero_weight');
    expect(html).toContain('coworker.accounts.routing_accounts(3)');
    expect(html).toContain('Devin · d');
    expect(html.split('coworker.accounts.routing_no_data').length - 1).toBe(3);
    expect(html).not.toContain('stroke-dasharray');
  });

  it('never gives an unavailable row a percentage', () => {
    const tiers: RoutingTier[] = [{ alias: 'low', backends: [
      { provider: 'anthropic', model: 'm', share: 1, state: 'active' },
      { provider: 'devin', model: 'd', share: 0.5, state: 'unavailable', reason: 'no_login' },
    ] }];
    const view = buildRoutingTiers(tiers)[0];
    const html = renderToStaticMarkup(<RoutingTierPanel tier={view} colorSlots={buildBackendColorSlots([view])} />);
    expect(html).not.toContain('50%');
    expect(html).toContain('100%');
  });

  it('keeps a bounded chart with a fold for backends beyond seven', () => {
    const many: RoutingTier[] = [{
      alias: 'med',
      backends: Array.from({ length: 9 }, (_, index) => ({ provider: `p${index}`, model: 'm', share: (9 - index) / 45, state: 'active' as const })),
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

  it('shows the logins count only when a row is behind more than one account', () => {
    const tiers: RoutingTier[] = [{ alias: 'low', backends: [
      { provider: 'claude', model: 'a', share: 0.5, state: 'active', accounts: 2 },
      { provider: 'codex', model: 'b', share: 0.5, state: 'active', accounts: 1 },
    ] }];
    const html = renderContent({ ...baseResponse, tiers });
    expect(html).toContain('coworker.accounts.routing_accounts(2)');
    expect(html).not.toContain('coworker.accounts.routing_accounts(1)');
  });

  it('describes the shares as configured weights in plain words and flags strategies quietly', () => {
    const html = renderContent(baseResponse);
    expect(html).toContain('coworker.accounts.routing_note');
    const unknown = renderContent(baseResponse);
    expect(unknown).toContain('coworker.accounts.flag_cm_unknown');
    expect(unknown).toContain('coworker.accounts.flag_cpa_unknown');
    const nonNative = renderContent({ ...baseResponse, routing_strategy: 'round-robin', cpa_strategy: 'fill-first' });
    expect(nonNative).toContain('coworker.accounts.flag_cm_not_native');
    expect(nonNative).toContain('coworker.accounts.flag_cpa_not_weighted');
    const native = renderContent({ ...baseResponse, routing_strategy: 'cpa-native', cpa_strategy: 'weighted-round-robin' });
    expect(native).not.toContain('coworker.accounts.flag_');
  });

  it('offers the configured and observed views as a labelled switch', () => {
    const html = renderContent(baseResponse);
    expect(html).toContain('coworker.accounts.routing_mode_aria');
    expect(html).toContain('coworker.accounts.routing_mode_configured');
    expect(html).toContain('coworker.accounts.routing_mode_observed');
    expect(html).toContain('aria-pressed="true"');
  });
});

describe('observed backend mix', () => {
  const distribution: RoutingDistributionResponse = {
    window_days: 7,
    tiers: [
      {
        alias: 'low',
        requests: 10,
        backends: [
          { provider: 'claude', model: 'opus', requests: 7, share: 0.7 },
          { provider: '', model: '', requests: 3, share: 0.3 },
        ],
      },
    ],
  };

  const mountConnected = async (data: ConnectedAccountsResponse) => {
    const container = document.createElement('div');
    document.body.appendChild(container);
    mountedRoot = createRoot(container);
    await act(async () => {
      mountedRoot?.render(<ConnectedAccountsContent data={data} refreshNonce={0} />);
    });
    return container;
  };

  const flush = () => act(async () => {
    await new Promise((resolve) => setTimeout(resolve, 0));
  });

  const observedButton = (container: HTMLElement) => (
    Array.from(container.querySelectorAll('button')).find((button) => button.textContent === 'coworker.accounts.routing_mode_observed')
  ) as HTMLButtonElement;

  it('does not request the observed distribution until the observed view is selected', async () => {
    const spy = vi.spyOn(coworkerApi, 'routingDistribution').mockResolvedValue(distribution);
    const container = await mountConnected(baseResponse);
    await flush();
    expect(spy).not.toHaveBeenCalled();

    await act(async () => observedButton(container).click());
    await flush();
    expect(spy).toHaveBeenCalledTimes(1);
    expect(container.textContent).toContain('coworker.accounts.routing_observed_caption');
  });

  it('shows the owner traffic shares with request counts and an unknown-backend label for an empty provider', async () => {
    vi.spyOn(coworkerApi, 'routingDistribution').mockResolvedValue(distribution);
    const container = await mountConnected(baseResponse);
    await act(async () => observedButton(container).click());
    await flush();
    const text = container.textContent ?? '';
    expect(text).toContain('Claude · opus');
    expect(text).toContain('coworker.accounts.routing_observed_requests(7)');
    expect(text).toContain('coworker.accounts.routing_unknown_backend');
    expect(text).toContain('70%');
    expect(text).toContain('coworker.accounts.routing_observed_empty');
  });

  it('keeps accounts visible when the observed request fails', async () => {
    vi.spyOn(coworkerApi, 'routingDistribution').mockRejectedValue(new Error('upstream down'));
    const container = await mountConnected({ ...baseResponse, items: [account({ pseudonym: 'still-here-1' })] });
    await act(async () => observedButton(container).click());
    await flush();
    expect(container.querySelector('[role="alert"]')?.textContent).toContain('coworker.load_failed');
    expect(container.textContent).toContain('still-here-1');
  });
});

describe('connected account cards', () => {
  it('groups auth and AI provider credentials under their own kind headings', () => {
    const html = renderContent({
      ...baseResponse,
      items: [account({ pseudonym: 'oauth-1' }), account({ pseudonym: 'key-1', kind: 'ai_provider' })],
    });
    expect(html).toContain('coworker.accounts.kind_auth');
    expect(html).toContain('coworker.accounts.kind_ai_provider');
    expect(html.indexOf('oauth-1')).toBeLessThan(html.indexOf('key-1'));
  });

  it('marks disabled accounts and maps status to words instead of echoing raw text', () => {
    const html = renderContent({
      ...baseResponse,
      items: [account({ pseudonym: 'off-1', disabled: true, status: 'unavailable' }), account({ pseudonym: 'raw-1', status: 'weird-upstream' })],
    });
    expect(html).toContain('coworker.accounts.disabled');
    expect(html).toContain('coworker.accounts.status_other');
    expect(html).not.toContain('weird-upstream');
  });

  it('titles brands with their spelling, numbers repeats, and never shows raw provider strings', () => {
    const html = renderContent({
      ...baseResponse,
      items: [
        account({ pseudonym: 'c-1', provider: 'claude', plan: 'max_20x' }),
        account({ pseudonym: 'c-2', provider: 'claude' }),
        account({ pseudonym: 'd-1', provider: 'devin' }),
        account({ pseudonym: 'o-1', provider: 'openai-compatibility/secret-group', kind: 'ai_provider' }),
        account({ pseudonym: 'x-1', provider: 'pseudonym-7f3a', kind: 'ai_provider' }),
      ],
    });
    expect(html).toContain('>Claude 1<');
    expect(html).toContain('>Claude 2<');
    expect(html).toContain('>Devin<');
    expect(html).toContain('coworker.accounts.provider_openai_compatible');
    expect(html).toContain('coworker.accounts.provider_generic');
    expect(html).not.toContain('secret-group');
    expect(html).not.toContain('pseudonym-7f3a');
    expect(html).not.toContain('openai-compatibility');
  });

  it('maps feed plans to the badge model and keeps unknown plans as neutral text', () => {
    const html = renderContent({
      ...baseResponse,
      items: [
        account({ pseudonym: 'a', provider: 'claude', plan: 'max_20x' }),
        account({ pseudonym: 'b', provider: 'codex', plan: 'pro' }),
        account({ pseudonym: 'c', provider: 'kimi', plan: 'Allegretto' }),
      ],
    });
    expect(html).toContain('usage_stats.credentials_subscription_claude_max_20x');
    expect(html).toContain('usage_stats.credentials_subscription_codex_pro_20x');
    expect(html).toContain('Allegretto');
  });

  it('shows remaining percentage as a bar with no raw label and no invented values', () => {
    const html = renderContent({ ...baseResponse, items: [account({
      models: ['model-one'], windows: [{ id: 'five_hour', label: 'raw label', unit: 'percentage', remaining: 75, limit: 100, used_ratio: 0.25 }],
    })] });
    expect(html).toContain('coworker.accounts.claude_session');
    expect(html).not.toContain('five_hour');
    expect(html).not.toContain('raw label');
    expect(visibleText(html).match(/75%/g)).toHaveLength(1);
    expect(html.indexOf('coworker.accounts.claude_session')).toBeLessThan(html.indexOf('model-one'));
  });

  it('marks a partial window and keeps its reset time', () => {
    const html = renderContent({ ...baseResponse, items: [account({ windows: [
      { id: 'seven_day', label: 'x', unit: 'percentage', remaining: 40, limit: 100, partial: true, resets_at: '2026-12-25T10:00:00Z' },
    ] })] });
    expect(html).toContain('coworker.accounts.claude_weekly_all coworker.accounts.partial');
    expect(html).toContain('40%');
  });

  it('shows a used-only window without inventing a remaining value or a bar', () => {
    const html = renderContent({ ...baseResponse, items: [account({ windows: [
      { id: 'rate-limit-primary', label: 'x', unit: 'requests', used: 8 },
    ] })] });
    expect(html).toContain('coworker.used: 8 requests');
    expect(html).toContain('coworker.accounts.window_limit_unknown');
    expect(html).not.toContain('coworker.balance.unknown');
    expect(html).not.toContain('data-quota-bar');
  });

  it('keeps contradictory windows visible with the reason and the reported values', () => {
    const html = renderContent({ ...baseResponse, items: [account({ windows: [
      { id: 'a', label: 'contradictory', unit: 'req', remaining: 75, limit: 100, used_ratio: 0.9 },
      { id: 'b', label: 'invalid', unit: 'req', remaining: 120, limit: 100 },
    ] })] });
    expect(html).toContain('coworker.accounts.window_inconsistent');
    expect(html).toContain('coworker.balance.remaining: 75 req / 100 req');
    expect(html).toContain('coworker.accounts.reported_usage: 90%');
    expect(html).not.toContain('remainingTrack');
  });

  it('does not display invalid reported usage ratios', () => {
    const html = renderContent({ ...baseResponse, items: [account({ windows: [
      { id: 'a', label: 'negative', unit: 'req', used_ratio: -0.1 },
      { id: 'b', label: 'above one', unit: 'req', used_ratio: 1.1 },
      { id: 'c', label: 'not finite', unit: 'req', used_ratio: NaN },
    ] })] });
    expect(html.split('coworker.accounts.window_inconsistent').length - 1).toBe(3);
    expect(html).not.toContain('coworker.accounts.reported_usage');
  });

  it('shows a supplied ratio with a limit and no invented remaining amount', () => {
    const html = renderContent({ ...baseResponse, items: [account({ windows: [
      { id: 'seven_day_opus', label: 'x', unit: 'req', limit: 100, used_ratio: 0.25 },
    ] })] });
    expect(html).toContain('75%');
    expect(html).not.toContain('coworker.balance.unknown');
    expect(html).not.toContain('75 req');
  });

  it('checks used counts against the supplied ratio', () => {
    const html = renderContent({ ...baseResponse, items: [account({ windows: [
      { id: 'a', label: 'used', unit: 'req', limit: 100, used: 80, used_ratio: 0.25 },
    ] })] });
    expect(html).toContain('coworker.accounts.window_inconsistent');
    expect(html).not.toContain('data-quota-bar');
  });

  it('renders no quota block for accounts without windows', () => {
    const html = renderContent({ ...baseResponse, items: [account({ pseudonym: 'empty-1' })] });
    expect(html).toContain('empty-1');
    expect(html).not.toContain('no_windows');
    expect(html).not.toContain('windowNote');
  });

  it('keeps a window with no values visible as unknown rather than dropping it', () => {
    const html = renderContent({ ...baseResponse, items: [account({ windows: [{ id: 'quota-1', label: 'x', unit: 'req' }] })] });
    expect(html).toContain('coworker.accounts.window_remaining_unknown');
  });

  it('uses a generic label for window ids that cannot be made readable', () => {
    const html = renderContent({ ...baseResponse, items: [account({ windows: [
      { id: '周限额', label: '周限额', unit: 'percentage', remaining: 60, limit: 100 },
    ] })] });
    expect(html).toContain('coworker.accounts.window_generic(1)');
    expect(html).not.toContain('周限额');
  });

  it('names an xAI product window with its product and period, without the id prefix', () => {
    const html = renderContent({ ...baseResponse, items: [account({ provider: 'xai', windows: [
      { id: 'weekly-grok-build', label: 'Grok Build', unit: 'percentage', remaining: 50, limit: 100, scope: 'product', duration_seconds: 604800 },
      { id: 'weekly-api', label: 'API', unit: 'percentage', remaining: 20, limit: 100, scope: 'product', duration_seconds: 2592000 },
    ] })] });
    expect(html).toContain('Grok Build · Weekly');
    expect(html).toContain('API · Monthly');
    expect(html).not.toContain('weekly-grok-build');
  });

  it('groups Antigravity windows under the Gemini and Claude-and-GPT model groups with plain periods', () => {
    const html = renderContent({ ...baseResponse, items: [account({ provider: 'antigravity', pseudonym: 'ag-1', windows: [
      { id: 'gemini-5h', label: 'x', unit: 'percentage', remaining: 70, limit: 100, duration_seconds: 18000 },
      { id: '3p-5h', label: 'x', unit: 'percentage', remaining: 100, limit: 100, duration_seconds: 18000 },
      { id: 'gemini-weekly', label: 'x', unit: 'percentage', remaining: 41, limit: 100, duration_seconds: 604800 },
      { id: '3p-weekly', label: 'x', unit: 'percentage', remaining: 40, limit: 100, duration_seconds: 604800 },
    ] })] });
    expect(html.split('data-quota-group="antigravity-gemini-models"').length - 1).toBe(1);
    expect(html.split('data-quota-group="antigravity-claude-and-gpt-models"').length - 1).toBe(1);
    expect(html.indexOf('antigravity-gemini-models')).toBeLessThan(html.indexOf('antigravity-claude-and-gpt-models'));
    expect(html).toContain('coworker.accounts.quota_group_gemini');
    expect(html).toContain('coworker.accounts.quota_group_claude_gpt');
    expect(html).not.toContain('Third-party');
  });

  it('numbers repeated OpenAI-compatible groups the same way in the legend and on the cards', () => {
    const tiers: RoutingTier[] = [{ alias: 'low', backends: [
      { provider: 'openai-compatibility/group-9c1d', model: 'glm-4.6', share: 0.5, state: 'active' },
      { provider: 'openai-compatibility/group-7f3a', model: 'glm-4.6', share: 0, state: 'unavailable', reason: 'disabled' },
    ] }];
    const html = renderContent({ ...baseResponse, tiers, items: [
      account({ pseudonym: 'oc-a', provider: 'openai-compatibility/group-7f3a', kind: 'ai_provider' }),
      account({ pseudonym: 'oc-b', provider: 'openai-compatibility/group-9c1d', kind: 'ai_provider' }),
    ] });
    expect(html).toContain('coworker.accounts.provider_openai_compatible 1 · glm-4.6');
    expect(html).toContain('coworker.accounts.provider_openai_compatible 2 · glm-4.6');
    expect(html).toContain('coworker.accounts.provider_openai_compatible 1</span>');
    expect(html).toContain('coworker.accounts.provider_openai_compatible 2</span>');
    expect(html).not.toContain('openai-compatibility/');
  });

  it('names a shadowed backend as overridden and shows a future unknown reason as plain unavailable', () => {
    const tiers: RoutingTier[] = [{ alias: 'high', backends: [
      { provider: 'claude', model: 'claude-opus-4-1', share: 0, state: 'unavailable', reason: 'shadowed' },
      { provider: 'codex', model: 'gpt-5', share: 0, state: 'unavailable', reason: 'future_reason' },
    ] }];
    const html = renderContent({ ...baseResponse, tiers, items: [] });
    expect(html).toContain('coworker.accounts.routing_reason_shadowed');
    expect(html).toContain('coworker.accounts.routing_reason_unavailable');
    expect(html).not.toContain('future_reason');
  });

  it('names an unresolved configured model as other model', () => {
    const tiers: RoutingTier[] = [{ alias: 'low', backends: [
      { provider: 'anthropic', model: '', share: 1, state: 'active' },
    ] }];
    const html = renderContent({ ...baseResponse, tiers, items: [] });
    expect(html).toContain('Anthropic · coworker.accounts.routing_other_model');
    expect(html).not.toContain('routing_unresolved_model');
  });

  it('renders legacy items that omit kind and models without crashing', () => {
    const legacy = { pseudonym: 'legacy-1', provider: 'openai', status: 'active', windows: [] } as ConnectedAccount;
    const html = renderContent({ ...baseResponse, items: [legacy] });
    expect(html).toContain('coworker.accounts.kind_unknown');
    expect(html).toContain('OpenAI');
    expect(html).toContain('legacy-1');
  });

  it('never renders secret-looking extra fields or the raw untrusted message', () => {
    const leaky = { ...account({ pseudonym: 'safe-1' }), api_key: 'sk-SECRET-VALUE' } as ConnectedAccount;
    const html = renderContent({ ...baseResponse, items: [leaky], message: 'raw backend message XYZ' });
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

describe('connected account presentation', () => {
  it('gives providers without a brand mark a neutral icon instead of an empty slot', () => {
    const html = renderContent({
      ...baseResponse,
      items: [account({ pseudonym: 'oc-1', provider: 'openai-compatibility/group-7f3a', kind: 'ai_provider' })],
    });
    expect(html).toMatch(/class="[^"]*_fallback_/);
  });

  it('explains quota freshness statuses as quota data through a tooltip and accessible description', () => {
    const html = renderContent({ ...baseResponse, items: [account({ pseudonym: 'fresh-1', status: 'fresh' })] });
    expect(html).toContain('title="coworker.accounts.status_quota_hint"');
    expect(html).toMatch(/aria-describedby="[^"]+"/);
    expect(html).toContain('coworker.accounts.status_quota_hint</span>');
  });

  it('does not attach the quota hint to error or disabled statuses', () => {
    const html = renderContent({
      ...baseResponse,
      items: [account({ pseudonym: 'err-1', status: 'error' }), account({ pseudonym: 'off-1', disabled: true })],
    });
    expect(html).not.toContain('coworker.accounts.status_quota_hint');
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
    'coworker.accounts.window_generic',
    'coworker.accounts.window_limit_unknown',
    'coworker.accounts.window_remaining_unknown',
    'coworker.accounts.partial',
    'coworker.accounts.resets_at',
    'coworker.accounts.last_success',
    'coworker.accounts.inventory_incomplete',
    'coworker.accounts.quotas_incomplete',
    'coworker.accounts.kind_auth',
    'coworker.accounts.kind_ai_provider',
    'coworker.accounts.kind_unknown',
    'coworker.accounts.provider_generic',
    'coworker.accounts.provider_openai_compatible',
    'coworker.accounts.disabled',
    'coworker.accounts.status_fresh',
    'coworker.accounts.status_stale',
    'coworker.accounts.status_idle',
    'coworker.accounts.status_quota_hint',
    'coworker.accounts.status_disabled',
    'coworker.accounts.status_error',
    'coworker.accounts.status_pending',
    'coworker.accounts.status_refreshing',
    'coworker.accounts.status_active',
    'coworker.accounts.status_unavailable',
    'coworker.accounts.status_unknown',
    'coworker.accounts.status_other',
    'coworker.accounts.models',
    'coworker.accounts.models_show_all',
    'coworker.accounts.models_show_less',
    'coworker.accounts.routing_title',
    'coworker.accounts.routing_mode_aria',
    'coworker.accounts.routing_mode_configured',
    'coworker.accounts.routing_mode_observed',
    'coworker.accounts.routing_note',
    'coworker.accounts.routing_observed_caption',
    'coworker.accounts.routing_observed_empty',
    'coworker.accounts.routing_observed_requests',
    'coworker.accounts.routing_center_requests',
    'coworker.accounts.routing_tier_low',
    'coworker.accounts.routing_tier_med',
    'coworker.accounts.routing_tier_high',
    'coworker.accounts.routing_tier_xhigh',
    'coworker.accounts.routing_no_data',
    'coworker.accounts.routing_none_configured',
    'coworker.accounts.routing_no_share',
    'coworker.accounts.routing_none_active',
    'coworker.accounts.routing_inconsistent',
    'coworker.accounts.routing_standby',
    'coworker.accounts.routing_unavailable',
    'coworker.accounts.routing_covered',
    'coworker.accounts.routing_reason_no_login',
    'coworker.accounts.routing_reason_disabled',
    'coworker.accounts.routing_reason_not_registered',
    'coworker.accounts.routing_reason_zero_weight',
    'coworker.accounts.routing_reason_unavailable',
    'coworker.accounts.routing_priority',
    'coworker.accounts.routing_accounts',
    'coworker.accounts.routing_other_model',
    'coworker.accounts.routing_reason_shadowed',
    'coworker.accounts.product_generic',
    'coworker.accounts.quota_group_gemini',
    'coworker.accounts.quota_group_claude_gpt',
    'coworker.accounts.routing_unknown_backend',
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
