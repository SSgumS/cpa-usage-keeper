import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

const admin = vi.hoisted(() => ({
  fetchUsageOverview: vi.fn(),
  fetchUsageOverviewRealtime: vi.fn(),
}));
const coworker = vi.hoisted(() => ({
  fetchCoworkerUsageOverview: vi.fn(),
  fetchCoworkerUsageOverviewRealtime: vi.fn(),
}));

vi.mock('@/lib/api', async (importOriginal) => ({
  ...(await importOriginal<typeof import('@/lib/api')>()),
  fetchUsageOverview: admin.fetchUsageOverview,
  fetchUsageOverviewRealtime: admin.fetchUsageOverviewRealtime,
}));
vi.mock('@/lib/coworkerUsageApi', () => ({
  fetchCoworkerUsageOverview: coworker.fetchCoworkerUsageOverview,
  fetchCoworkerUsageOverviewRealtime: coworker.fetchCoworkerUsageOverviewRealtime,
}));

import { buildUsageStatsQueryKey, useUsageStatsStore } from '../useUsageStatsStore';

const overview = { summary: { requests: 1 } } as never;
const realtime = { window: '15m' } as never;

beforeEach(() => {
  vi.clearAllMocks();
  admin.fetchUsageOverview.mockResolvedValue(overview);
  admin.fetchUsageOverviewRealtime.mockResolvedValue(realtime);
  coworker.fetchCoworkerUsageOverview.mockResolvedValue(overview);
  coworker.fetchCoworkerUsageOverviewRealtime.mockResolvedValue(realtime);
  useUsageStatsStore.getState().clearUsageStats();
});

afterEach(() => {
  useUsageStatsStore.getState().clearUsageStats();
});

describe('usage stats store transport', () => {
  it('loads overview through the coworker transport and never through the Admin endpoint', async () => {
    await useUsageStatsStore.getState().loadUsageStats({ range: 'today', force: true, transport: 'coworker' });
    expect(coworker.fetchCoworkerUsageOverview).toHaveBeenCalledTimes(1);
    expect(admin.fetchUsageOverview).not.toHaveBeenCalled();
  });

  it('loads realtime through the coworker transport without forwarding an identity', async () => {
    await useUsageStatsStore.getState().loadUsageStatsRealtime({ force: true, realtimeWindow: '15m', transport: 'coworker' });
    expect(coworker.fetchCoworkerUsageOverviewRealtime).toHaveBeenCalledWith(expect.objectContaining({ window: '15m' }));
    expect(coworker.fetchCoworkerUsageOverviewRealtime.mock.calls[0][0]).not.toHaveProperty('apiKeyId');
    expect(admin.fetchUsageOverviewRealtime).not.toHaveBeenCalled();
  });

  it('keeps Admin reads on the Admin endpoint by default', async () => {
    await useUsageStatsStore.getState().loadUsageStats({ range: 'today', force: true });
    expect(admin.fetchUsageOverview).toHaveBeenCalledTimes(1);
    expect(coworker.fetchCoworkerUsageOverview).not.toHaveBeenCalled();
  });

  it('separates coworker cache keys from Admin cache keys for the same range', () => {
    const request = { range: 'today' as const };
    expect(buildUsageStatsQueryKey(request, undefined, 'coworker')).not.toBe(buildUsageStatsQueryKey(request, undefined, 'admin'));
    expect(buildUsageStatsQueryKey(request)).toBe(buildUsageStatsQueryKey(request, undefined, 'admin'));
  });

  it('does not reuse a fresh Admin snapshot for a coworker request of the same range', async () => {
    await useUsageStatsStore.getState().loadUsageStats({ range: 'today' });
    await useUsageStatsStore.getState().loadUsageStats({ range: 'today', transport: 'coworker' });
    expect(admin.fetchUsageOverview).toHaveBeenCalledTimes(1);
    expect(coworker.fetchCoworkerUsageOverview).toHaveBeenCalledTimes(1);
  });

  it('clears coworker snapshots with the session so the next owner starts empty', async () => {
    await useUsageStatsStore.getState().loadUsageStats({ range: 'today', transport: 'coworker' });
    useUsageStatsStore.getState().clearUsageStats();
    expect(useUsageStatsStore.getState().usage).toBeNull();
    expect(useUsageStatsStore.getState().lastQueryKey).toBeNull();
  });

  it('drops a coworker load that resolves after the session was cleared', async () => {
    let resolveOverview: (value: unknown) => void = () => {};
    coworker.fetchCoworkerUsageOverview.mockReturnValueOnce(new Promise((resolve) => {
      resolveOverview = resolve;
    }));
    const pending = useUsageStatsStore.getState().loadUsageStats({ range: 'today', force: true, transport: 'coworker' });
    useUsageStatsStore.getState().clearUsageStats();
    resolveOverview(overview);
    await pending;
    expect(useUsageStatsStore.getState().usage).toBeNull();
    expect(useUsageStatsStore.getState().lastQueryKey).toBeNull();
  });
});
