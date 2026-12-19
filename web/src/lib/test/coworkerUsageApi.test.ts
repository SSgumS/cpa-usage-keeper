// @vitest-environment happy-dom
import { afterEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '../api';
import {
  fetchCoworkerAnalysis,
  fetchCoworkerAnalysisLatency,
  fetchCoworkerCostCoverage,
  fetchCoworkerModels,
  fetchCoworkerStatus,
  fetchCoworkerUsageActivity,
  fetchCoworkerUsageEvents,
  fetchCoworkerUsageEventModelFilterOptions,
  fetchCoworkerUsageEventSourceFilterOptions,
  fetchCoworkerUsageOverview,
  fetchCoworkerUsageOverviewComparisons,
  fetchCoworkerUsageOverviewRealtime,
  fetchCoworkerUsageSessions,
} from '../coworkerUsageApi';

afterEach(() => {
  vi.restoreAllMocks();
  delete window.__APP_BASE_PATH__;
});

const requestedURL = (fetch: ReturnType<typeof vi.spyOn>, call = 0) => new URL(String(fetch.mock.calls[call][0]), 'https://keeper.test');

const emptyOverview = { summary: { requests: 0 }, sync: { lanes: [], stale: false } };

describe('coworker usage transport', () => {
  it('reads every Admin usage view under /coworker/usage/ with the same range parameters and no identity selector', async () => {
    window.__APP_BASE_PATH__ = '/keeper';
    const fetch = vi.spyOn(globalThis, 'fetch').mockImplementation(async () => Response.json(emptyOverview));
    const range = { range: 'custom' as const, unit: 'day' as const, start: '2026-11-01', end: '2026-11-10' };

    await fetchCoworkerUsageOverview(range);
    await fetchCoworkerUsageOverviewComparisons(range);
    await fetchCoworkerUsageActivity({ request: range });
    await fetchCoworkerUsageOverviewRealtime({ window: '15m' });
    await fetchCoworkerAnalysis(range);
    await fetchCoworkerAnalysisLatency(range);
    await fetchCoworkerUsageEvents(range, undefined, { pageSize: 50, cursorMode: true, model: 'gpt-4o' });
    await fetchCoworkerUsageEventModelFilterOptions();
    await fetchCoworkerUsageEventSourceFilterOptions();
    await fetchCoworkerUsageSessions(range, { cursor: 'opaque' });
    await fetchCoworkerStatus();
    await fetchCoworkerModels();
    await fetchCoworkerCostCoverage(range);

    const paths = fetch.mock.calls.map((_, index) => requestedURL(fetch, index).pathname);
    expect(paths).toEqual([
      '/keeper/api/v1/coworker/usage/overview',
      '/keeper/api/v1/coworker/usage/overview/comparisons',
      '/keeper/api/v1/coworker/usage/activity',
      '/keeper/api/v1/coworker/usage/overview/realtime',
      '/keeper/api/v1/coworker/usage/analysis',
      '/keeper/api/v1/coworker/usage/analysis/latency',
      '/keeper/api/v1/coworker/usage/events',
      '/keeper/api/v1/coworker/usage/events/filters/models',
      '/keeper/api/v1/coworker/usage/events/filters/sources',
      '/keeper/api/v1/coworker/usage/sessions',
      '/keeper/api/v1/coworker/usage/status',
      '/keeper/api/v1/coworker/usage/models',
      '/keeper/api/v1/coworker/usage/cost-coverage',
    ]);
    for (const index of paths.keys()) {
      expect(requestedURL(fetch, index).searchParams.has('api_key_id')).toBe(false);
      expect(paths[index].startsWith('/keeper/api/v1/usage/')).toBe(false);
      expect(paths[index].startsWith('/keeper/api/v1/models')).toBe(false);
    }
    expect(Object.fromEntries(requestedURL(fetch, 0).searchParams)).toEqual({ range: 'custom', unit: 'day', start: '2026-11-01', end: '2026-11-10' });
    expect(Object.fromEntries(requestedURL(fetch, 6).searchParams)).toEqual({ range: 'custom', unit: 'day', start: '2026-11-01', end: '2026-11-10', page_size: '50', cursor_mode: 'true', model: 'gpt-4o' });
    expect(Object.fromEntries(requestedURL(fetch, 9).searchParams)).toEqual({ range: 'custom', unit: 'day', start: '2026-11-01', end: '2026-11-10', cursor: 'opaque' });
  });

  it('never forwards an API key id even when the caller-facing event options carry one', async () => {
    const fetch = vi.spyOn(globalThis, 'fetch').mockImplementation(async () => Response.json({ items: [], total: 0 }));
    await fetchCoworkerUsageEvents({ range: 'today' }, undefined, { apiKeyId: '42' } as never);
    expect(requestedURL(fetch).searchParams.has('api_key_id')).toBe(false);
  });

  it('activity window requests send only the window parameter', async () => {
    const fetch = vi.spyOn(globalThis, 'fetch').mockImplementation(async () => Response.json({ window: '15m' }));
    await fetchCoworkerUsageActivity({ request: { window: '15m' } });
    expect(Object.fromEntries(requestedURL(fetch).searchParams)).toEqual({ window: '15m' });
  });

  it('keeps Admin error semantics: a 503 or 502 surfaces as ApiError with its status', async () => {
    vi.spyOn(globalThis, 'fetch').mockResolvedValueOnce(Response.json({ error: 'busy' }, { status: 503 }));
    await expect(fetchCoworkerUsageOverview({ range: 'today' })).rejects.toMatchObject({ status: 503 });
    vi.spyOn(globalThis, 'fetch').mockResolvedValueOnce(Response.json({ error: 'bad gateway' }, { status: 502 }));
    const failure = await fetchCoworkerModels().catch((error: unknown) => error);
    expect(failure).toBeInstanceOf(ApiError);
    expect(failure).toMatchObject({ status: 502 });
  });

  it('returns the model catalog with the price block unchanged for matching by model id', async () => {
    const payload = {
      object: 'list',
      data: [{ id: 'gpt-4o', object: 'model', owned_by: 'openai' }],
      prices: {
        state: 'ok',
        items: [{ provider: 'openai', model: 'gpt-4o', state: 'priced', price: { input: 2500000, output: 10000000, reasoning: 0, cached: 1250000, cache_read: 1250000, cache_creation: 0 }, tiers: [] }],
      },
    };
    vi.spyOn(globalThis, 'fetch').mockResolvedValueOnce(Response.json(payload));
    await expect(fetchCoworkerModels()).resolves.toEqual(payload);
  });
});
