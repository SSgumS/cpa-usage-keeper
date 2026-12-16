// @vitest-environment happy-dom
import React, { act } from 'react';
import { createRoot, type Root } from 'react-dom/client';
import { renderToStaticMarkup } from 'react-dom/server';
import { afterEach, describe, expect, it, vi } from 'vitest';
import i18n, { SUPPORTED_LANGUAGES } from '../../../i18n';
import {
  CoworkerAnalysisPage,
  CoworkerOverviewPage,
  formatAnalysisRowCost,
  formatOverviewCost,
  renderRemaining,
} from '../CoworkerOverviewPage';
import { CoworkerRequestEventsPage, formatCost } from '../CoworkerRequestEventsPage';
import { coworkerApi, type CoworkerEvent, type CoworkerOverview, type PersonalQuota, type SyncFreshness } from '../coworkerApi';
import { CostValue, SyncFreshnessBanner, costCounters, eventCostStatus } from '../shared';

vi.mock('react-i18next', async (importOriginal) => ({
  ...await importOriginal<typeof import('react-i18next')>(),
  useTranslation: () => ({
    t: (key: string, options?: Record<string, unknown>) => {
      if (typeof options?.count === 'number') return `${key}:${options.count}`;
      if (typeof options?.time === 'string') return `${key}:${options.time}`;
      return key;
    },
  }),
}));

globalThis.IS_REACT_ACT_ENVIRONMENT = true;

// Page tests pin the honesty contract: unavailable cost never renders as zero,
// freshness banners always render real timestamps, incomplete states visible,
// and an exhausted bounded quota never renders as unlimited.
// (ref: DL-006)
const fakeT = (key: string) => key;

afterEach(() => {
  vi.restoreAllMocks();
  vi.useRealTimers();
  document.body.innerHTML = '';
});

async function renderElement(element: React.ReactNode): Promise<{ container: HTMLDivElement; root: Root }> {
  const container = document.createElement('div');
  document.body.append(container);
  const root = createRoot(container);
  await act(async () => { root.render(element); });
  await act(async () => { await Promise.resolve(); await Promise.resolve(); });
  return { container, root };
}

async function unmount(root: Root) {
  await act(async () => root.unmount());
}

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

const eventBase: CoworkerEvent = {
  id: 1,
  timestamp: '2026-12-16T10:00:00Z',
  model: 'claude',
  response_model: 'claude',
  provider: 'anthropic',
  endpoint: 'messages',
  failed: false,
  latency_ms: 100,
  input_tokens: 1,
  output_tokens: 1,
  reasoning_tokens: 0,
  cached_tokens: 0,
  cache_read_tokens: 0,
  cache_creation_tokens: 0,
  total_tokens: 2,
  cost_micro_usd: undefined,
  cost_available: false,
  service_tier: '',
  effective_service_tier: '',
  response_service_tier: '',
  reasoning_effort: '',
  request_id: 'req-1',
  event_key: 'event-1',
  auth_index: 'auth-1',
  session_id: 'session-1',
  executor_type: 'executor',
};

const freshSync: SyncFreshness = {
  state: 'fresh',
  source_available: true,
  last_attempt_at: '2026-12-16T10:00:00Z',
  lanes: [{ source_table: 'usage_events', last_success_at: '2026-12-16T09:59:00Z', stale: false }],
  stale: false,
};

const awaitingSync: SyncFreshness = {
  state: 'awaiting_first_sync',
  source_available: false,
  last_attempt_at: null,
  lanes: [],
  stale: false,
};

const emptyOverview: CoworkerOverview = {
  summary: {
    requests: 0,
    input_tokens: 0,
    output_tokens: 0,
    total_tokens: 0,
    cost_available: false,
    cost_covered: 0,
    cost_unknown_count: 0,
    cost_provisional_count: 0,
    cost_pending_count: 0,
    failed: 0,
  },
  sync: awaitingSync,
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

describe('coworker cost status contract', () => {
  it('derives legacy rows from cost_available and honors explicit status', () => {
    expect(eventCostStatus({ ...eventBase, cost_available: true, cost_micro_usd: 1_000_000 })).toBe('final');
    expect(eventCostStatus({ ...eventBase, cost_available: false })).toBe('unknown');
    expect(eventCostStatus({ ...eventBase, cost_status: 'provisional', cost_available: true, cost_micro_usd: 1_000_000 })).toBe('provisional');
    expect(eventCostStatus({ ...eventBase, cost_status: 'pending', cost_available: false })).toBe('pending');
    expect(eventCostStatus({ ...eventBase, cost_status: 'unknown', cost_available: false })).toBe('unknown');
  });

  it('keeps provisional amounts and never reports zero for absent pending or unknown data', () => {
    expect(formatCost({ ...eventBase, cost_status: 'provisional', cost_available: true, cost_micro_usd: 3_000_000 })).toBe('$3.000000');
    expect(formatCost({ ...eventBase, cost_status: 'pending', cost_micro_usd: 0 })).toBe('—');
    expect(formatCost({ ...eventBase, cost_status: 'unknown', cost_micro_usd: 0 })).toBe('—');
    expect(formatCost({ ...eventBase, cost_status: 'final', cost_available: true, cost_micro_usd: 0 })).toBe('$0.000000');
  });

  it('renders a provisional badge beside the provisional amount', () => {
    const html = renderToStaticMarkup(
      <CostValue event={{ ...eventBase, cost_status: 'provisional', cost_available: true, cost_micro_usd: 3_000_000 }} />,
    );
    expect(html).toContain('$3.000000');
    expect(html).toContain('coworker.cost.provisional');
    expect(html).toContain('coworker.cost.provisional_hint');
  });

  it('renders pending as awaiting price and unknown as unknown with no zero amount', () => {
    const pendingHtml = renderToStaticMarkup(<CostValue event={{ ...eventBase, cost_status: 'pending' }} />);
    expect(pendingHtml).toContain('coworker.cost.pending');
    expect(pendingHtml).toContain('coworker.cost.pending_hint');
    expect(pendingHtml).not.toContain('$');

    const unknownHtml = renderToStaticMarkup(<CostValue event={{ ...eventBase, cost_status: 'unknown' }} />);
    expect(unknownHtml).toContain('coworker.cost.unknown');
    expect(unknownHtml).toContain('coworker.cost.unknown_hint');
    expect(unknownHtml).not.toContain('$');
  });

  it('renders a final zero amount as a real zero', () => {
    const html = renderToStaticMarkup(
      <CostValue event={{ ...eventBase, cost_status: 'final', cost_available: true, cost_micro_usd: 0 }} />,
    );
    expect(html).toContain('$0.000000');
    expect(html).not.toContain('coworker.cost.provisional');
  });

  it('separates unknown from pending while keeping unknown total inclusive', () => {
    expect(costCounters({ cost_provisional_count: 2, cost_pending_count: 3, cost_unknown_count: 5 })).toEqual({
      provisional: 2,
      pending: 3,
      unknown: 2,
    });
    expect(costCounters({})).toEqual({ provisional: 0, pending: 0, unknown: 0 });
  });

  it('renders overview rollup without zero for absent cost and with provisional/pending labels', async () => {
    expect(formatOverviewCost({ ...emptyOverview.summary })).toBe('—');
    expect(formatOverviewCost({ ...emptyOverview.summary, cost_available: true, cost_micro_usd: 0, cost_covered: 0, cost_unknown_count: 4 })).toBe('—');
    expect(formatOverviewCost({ ...emptyOverview.summary, cost_available: true, cost_micro_usd: 1_250_000, cost_covered: 5 })).toBe('$1.2500');

    const overviewSpy = vi.spyOn(coworkerApi, 'overview').mockResolvedValue({
      summary: {
        ...emptyOverview.summary,
        requests: 10,
        cost_available: true,
        cost_micro_usd: 4_500_000,
        cost_covered: 7,
        cost_provisional_count: 2,
        cost_pending_count: 3,
        cost_unknown_count: 5,
      },
      sync: freshSync,
    });
    const { container, root } = await renderElement(<CoworkerOverviewPage onAuthRequired={() => {}} refreshNonce={0} />);
    try {
      expect(overviewSpy).toHaveBeenCalled();
      expect(container.textContent).toContain('$4.5000');
      expect(container.textContent).toContain('coworker.overview.cost_provisional:2');
      expect(container.textContent).toContain('coworker.overview.cost_pending:3');
      expect(container.textContent).toContain('coworker.overview.cost_partial:2');
    } finally {
      await unmount(root);
    }
  });

  it('renders analysis row without zero when no row has covered cost', async () => {
    expect(formatAnalysisRowCost({ model: 'm', requests: 2, total_tokens: 4, cost_micro_usd: 0, cost_covered: 0, cost_unknown_count: 2, cost_pending_count: 2 })).toBe('—');
    expect(formatAnalysisRowCost({ model: 'm', requests: 1, total_tokens: 4, cost_micro_usd: 3_000_000, cost_covered: 1, cost_provisional_count: 1 })).toBe('$3.0000');

    vi.spyOn(coworkerApi, 'analysis').mockResolvedValue({
      by_model: [
        { model: 'pending-model', requests: 2, total_tokens: 4, cost_micro_usd: 0, cost_covered: 0, cost_unknown_count: 2, cost_pending_count: 2 },
        { model: 'provisional-model', requests: 1, total_tokens: 4, cost_micro_usd: 3_000_000, cost_covered: 1, cost_unknown_count: 0, cost_provisional_count: 1 },
      ],
      sync: freshSync,
    });
    const { container, root } = await renderElement(<CoworkerAnalysisPage onAuthRequired={() => {}} refreshNonce={0} />);
    try {
      expect(container.textContent).not.toContain('$0.0000');
      expect(container.textContent).toContain('$3.0000');
      expect(container.textContent).toContain('coworker.overview.cost_provisional:1');
      expect(container.textContent).toContain('coworker.overview.cost_pending:2');
    } finally {
      await unmount(root);
    }
  });

  it('renders provisional and awaiting-price event cells on the request events page', async () => {
    vi.spyOn(coworkerApi, 'events').mockResolvedValue({
      items: [
        { ...eventBase, id: 1, cost_status: 'provisional', cost_available: true, cost_micro_usd: 3_000_000 },
        { ...eventBase, id: 2, cost_status: 'pending', cost_available: false, cost_micro_usd: 0 },
      ],
      page: 1,
      page_size: 50,
      total: 2,
      sync: freshSync,
    });
    const { container, root } = await renderElement(<CoworkerRequestEventsPage onAuthRequired={() => {}} refreshNonce={0} />);
    try {
      expect(container.textContent).toContain('$3.000000');
      expect(container.textContent).toContain('coworker.cost.provisional');
      expect(container.textContent).toContain('coworker.cost.pending');
      expect(container.textContent).not.toContain('$0.000000');
    } finally {
      await unmount(root);
    }
  });
});

describe('coworker freshness state contract', () => {
  it('renders awaiting-first-sync and source-unavailable banners with no stale warning when fresh', () => {
    const html = renderToStaticMarkup(<SyncFreshnessBanner sync={awaitingSync} />);
    expect(html).toContain('coworker.sync.awaiting_first_sync');
    expect(html).toContain('coworker.sync.source_unavailable');
    expect(html).toContain('coworker.sync.last_attempt_none');
    expect(html).not.toContain('coworker.sync.data_stale');
  });

  it('renders real timestamps and last attempt for fresh sync', () => {
    const html = renderToStaticMarkup(<SyncFreshnessBanner sync={freshSync} />);
    expect(html).toContain('usage_events');
    expect(html).toContain('coworker.sync.last_attempt:');
    expect(html).not.toContain('coworker.sync.awaiting_first_sync');
    expect(html).not.toContain('coworker.sync.source_unavailable');
    expect(html).not.toContain('coworker.sync.data_stale');
  });

  it('treats stale as a warning after the threshold and keeps source-unavailable independent', () => {
    const staleHtml = renderToStaticMarkup(<SyncFreshnessBanner sync={{ ...freshSync, state: 'stale', stale: true }} />);
    expect(staleHtml).toContain('coworker.sync.data_stale');

    const unavailableHtml = renderToStaticMarkup(<SyncFreshnessBanner sync={{ ...freshSync, source_available: false }} />);
    expect(unavailableHtml).toContain('coworker.sync.source_unavailable');
    expect(unavailableHtml).not.toContain('coworker.sync.data_stale');
  });

  it('shows awaiting-first-sync status on empty results and recovers through polling', async () => {
    vi.useFakeTimers();
    vi.spyOn(coworkerApi, 'overview')
      .mockResolvedValueOnce(emptyOverview)
      .mockResolvedValueOnce({
        summary: {
          ...emptyOverview.summary,
          requests: 1,
          cost_available: true,
          cost_micro_usd: 500_000,
          cost_covered: 1,
        },
        sync: freshSync,
      });
    const { container, root } = await renderElement(<CoworkerOverviewPage onAuthRequired={() => {}} refreshNonce={0} />);
    try {
      expect(container.textContent).toContain('coworker.sync.awaiting_first_sync');
      expect(container.textContent).toContain('coworker.overview.empty');

      await act(async () => { await vi.advanceTimersByTimeAsync(30000); });
      await act(async () => { await Promise.resolve(); await Promise.resolve(); });

      expect(container.textContent).not.toContain('coworker.sync.awaiting_first_sync');
      expect(container.textContent).toContain('usage_events');
      expect(container.textContent).toContain('$0.5000');
    } finally {
      await unmount(root);
    }
  });
});

describe('coworker status translations', () => {
  const keys = [
    'coworker.cost.provisional',
    'coworker.cost.unknown',
    'coworker.cost.pending',
    'coworker.cost.provisional_hint',
    'coworker.cost.unknown_hint',
    'coworker.cost.pending_hint',
    'coworker.sync.awaiting_first_sync',
    'coworker.sync.source_unavailable',
    'coworker.sync.last_attempt',
    'coworker.sync.last_attempt_none',
    'coworker.overview.cost_provisional',
    'coworker.overview.cost_provisional_hint',
    'coworker.overview.cost_pending',
    'coworker.overview.cost_pending_hint',
  ];

  it.each(SUPPORTED_LANGUAGES)('defines cost status and sync state strings in %s', (language) => {
    for (const key of keys) {
      const message = i18n.getResource(language, 'translation', key);
      expect(typeof message, `${language}:${key}`).toBe('string');
      expect(String(message).trim(), `${language}:${key}`).not.toBe('');
    }
  });
});
