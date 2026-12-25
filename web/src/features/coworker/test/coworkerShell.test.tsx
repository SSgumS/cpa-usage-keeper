// @vitest-environment happy-dom
import { act } from 'react';
import { createRoot, type Root } from 'react-dom/client';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import i18n from '../../../i18n';
import { ApiError } from '../../../lib/api';
import { CoworkerShell, COWORKER_PATHS, type CoworkerPath } from '../index';

const mocks = vi.hoisted(() => ({
  admin: {
    fetchUsageOverview: vi.fn(),
    fetchUsageOverviewRealtime: vi.fn(),
    fetchUsageOverviewComparisons: vi.fn(),
    fetchUsageActivity: vi.fn(),
    fetchAvailableModels: vi.fn(),
    fetchStatus: vi.fn(),
    fetchVersion: vi.fn(),
    fetchUpdateCheck: vi.fn(),
    fetchCpaApiKeyOptions: vi.fn(),
    fetchCpaApiKeys: vi.fn(),
    fetchCpaApiKeySettings: vi.fn(),
    fetchAuthSessions: vi.fn(),
    fetchPricingModels: vi.fn(),
    fetchPricingModelOptions: vi.fn(),
    fetchAnalysis: vi.fn(),
    fetchAnalysisLatency: vi.fn(),
    fetchAnalysisSubscriptionQuotas: vi.fn(),
    fetchUsageEvents: vi.fn(),
    fetchUsageSessions: vi.fn(),
    fetchUsageEventModelFilterOptions: vi.fn(),
    fetchUsageEventSourceFilterOptions: vi.fn(),
    openUsageEventsLive: vi.fn(),
    exportUsageEvents: vi.fn(),
    fetchUsageIdentities: vi.fn(),
  },
  coworker: {
    fetchCoworkerUsageOverview: vi.fn(),
    fetchCoworkerUsageOverviewComparisons: vi.fn(),
    fetchCoworkerUsageActivity: vi.fn(),
    fetchCoworkerUsageOverviewRealtime: vi.fn(),
    fetchCoworkerAnalysis: vi.fn(),
    fetchCoworkerAnalysisLatency: vi.fn(),
    fetchCoworkerUsageEvents: vi.fn(),
    fetchCoworkerUsageEventModelFilterOptions: vi.fn(),
    fetchCoworkerUsageEventSourceFilterOptions: vi.fn(),
    fetchCoworkerUsageSessions: vi.fn(),
    fetchCoworkerCostCoverage: vi.fn(),
    fetchCoworkerStatus: vi.fn(),
    fetchCoworkerModels: vi.fn(),
  },
  personal: {
    quota: vi.fn(),
    connectedAccounts: vi.fn(),
  },
}));

vi.mock('../../../lib/api', async (original) => ({ ...await original<typeof import('../../../lib/api')>(), ...mocks.admin }));
vi.mock('../../../lib/coworkerUsageApi', async (original) => ({ ...await original<typeof import('../../../lib/coworkerUsageApi')>(), ...mocks.coworker }));
vi.mock('../coworkerApi', async (original) => ({
  ...await original<typeof import('../coworkerApi')>(),
  coworkerApi: { quota: mocks.personal.quota, connectedAccounts: mocks.personal.connectedAccounts },
}));

globalThis.IS_REACT_ACT_ENVIRONMENT = true;

const ADMIN_KEY_FILTER_STORAGE_KEY = 'cli-proxy-usage-api-key-filter-v1';
const ADMIN_TAB_STORAGE_KEY = 'cli-proxy-usage-tab-v2';

const unavailable = () => Promise.reject(new ApiError('unavailable', 503));
const adminSurfaceCalled = (name: keyof typeof mocks.admin) => mocks.admin[name].mock.calls.length > 0;

const statusPayload = {
  timezone: 'UTC',
  key_label: 'My key',
  sync: { state: 'awaiting_first_sync', source_available: false, last_attempt_at: null, lanes: [], stale: false },
};

let container: HTMLDivElement;
let root: Root;

beforeEach(async () => {
  await i18n.changeLanguage('en');
  localStorage.clear();
  for (const fn of [...Object.values(mocks.admin), ...Object.values(mocks.coworker), ...Object.values(mocks.personal)]) {
    fn.mockReset();
    fn.mockImplementation(unavailable);
  }
  mocks.coworker.fetchCoworkerStatus.mockResolvedValue(statusPayload);
  mocks.coworker.fetchCoworkerModels.mockResolvedValue({ object: 'list', data: [], prices: { state: 'ok', items: [] } });
  container = document.createElement('div');
  document.body.append(container);
  root = createRoot(container);
});

afterEach(async () => {
  await act(async () => root.unmount());
  container.remove();
  window.__APP_BASE_PATH__ = undefined;
  localStorage.clear();
});

async function renderShell(path: CoworkerPath) {
  await act(async () => {
    root.render(<CoworkerShell path={path} onNavigate={() => {}} onAuthRequired={() => {}} />);
  });
  await act(async () => { await Promise.resolve(); await Promise.resolve(); });
}

describe('coworker shell navigation', () => {
  it('lists the seven coworker pages with direct links under the configured base path', async () => {
    window.__APP_BASE_PATH__ = '/keeper';
    await renderShell('/coworker');
    const hrefs = [...container.querySelectorAll<HTMLAnchorElement>('a')].map((link) => link.getAttribute('href') ?? '');
    for (const path of COWORKER_PATHS) {
      expect(hrefs).toContain(`/keeper${path}`);
    }
    expect(COWORKER_PATHS).toHaveLength(7);
  });
});

describe('coworker usage pages use the shared Admin views on the coworker transport', () => {
  it('overview reads only coworker endpoints and never the Admin usage endpoints', async () => {
    await renderShell('/coworker');
    expect(mocks.coworker.fetchCoworkerUsageOverview).toHaveBeenCalled();
    expect(mocks.coworker.fetchCoworkerStatus).toHaveBeenCalled();
    expect(mocks.coworker.fetchCoworkerCostCoverage).toHaveBeenCalled();
    const [coverageRequest] = mocks.coworker.fetchCoworkerCostCoverage.mock.calls[0];
    expect(coverageRequest).not.toHaveProperty('apiKeyId');
    for (const name of ['fetchUsageOverview', 'fetchUsageOverviewComparisons', 'fetchUsageActivity', 'fetchUsageOverviewRealtime'] as const) {
      expect(adminSurfaceCalled(name), name).toBe(false);
    }
  });

  it('keeps every Admin-only surface silent in a coworker session', async () => {
    await renderShell('/coworker');
    await renderShell('/coworker/realtime');
    await renderShell('/coworker/analysis');
    await renderShell('/coworker/events');
    await renderShell('/coworker/models');
    const adminOnly = [
      'fetchStatus', 'fetchVersion', 'fetchUpdateCheck', 'fetchCpaApiKeyOptions', 'fetchCpaApiKeys',
      'fetchCpaApiKeySettings', 'fetchAuthSessions', 'fetchPricingModels', 'fetchPricingModelOptions',
      'fetchAnalysisSubscriptionQuotas', 'fetchAnalysis', 'fetchAnalysisLatency', 'fetchUsageEvents',
      'fetchUsageSessions', 'fetchUsageEventModelFilterOptions', 'fetchUsageEventSourceFilterOptions',
      'openUsageEventsLive', 'exportUsageEvents', 'fetchUsageIdentities', 'fetchAvailableModels',
    ] as const;
    for (const name of adminOnly) {
      expect(adminSurfaceCalled(name), name).toBe(false);
    }
  });

  it('analysis uses the coworker analysis endpoints and no global subscription quota', async () => {
    await renderShell('/coworker/analysis');
    expect(mocks.coworker.fetchCoworkerAnalysis).toHaveBeenCalled();
    expect(mocks.coworker.fetchCoworkerAnalysisLatency).toHaveBeenCalled();
    expect(adminSurfaceCalled('fetchAnalysisSubscriptionQuotas')).toBe(false);
  });

  it('request events poll over HTTP only and never open the live stream', async () => {
    await renderShell('/coworker/events');
    expect(mocks.coworker.fetchCoworkerUsageEvents).toHaveBeenCalled();
    expect(mocks.coworker.fetchCoworkerUsageEventModelFilterOptions).toHaveBeenCalled();
    expect(adminSurfaceCalled('openUsageEventsLive')).toBe(false);
  });

  it('sends no identity and ignores any Admin key or tab preference left in the browser', async () => {
    localStorage.setItem(ADMIN_KEY_FILTER_STORAGE_KEY, 'admin-selected-key');
    localStorage.setItem(ADMIN_TAB_STORAGE_KEY, 'ranking');
    await renderShell('/coworker');
    const [request] = mocks.coworker.fetchCoworkerUsageOverview.mock.calls[0];
    expect(request).not.toHaveProperty('apiKeyId');
    expect(JSON.stringify(mocks.coworker.fetchCoworkerUsageOverview.mock.calls)).not.toContain('admin-selected-key');
    expect(localStorage.getItem(ADMIN_KEY_FILTER_STORAGE_KEY)).toBe('admin-selected-key');
  });

  it('models reads the coworker catalog and never the Admin catalog', async () => {
    await renderShell('/coworker/models');
    expect(mocks.coworker.fetchCoworkerModels).toHaveBeenCalled();
    expect(adminSurfaceCalled('fetchAvailableModels')).toBe(false);
  });
});

describe('coworker personal pages stay separate from usage reads', () => {
  it.each(['/coworker/balance', '/coworker/accounts'] as const)('shows failed sync status and recovers on %s', async (path) => {
    vi.useFakeTimers();
    mocks.coworker.fetchCoworkerStatus
      .mockResolvedValueOnce({ ...statusPayload, sync: { state: 'fresh', lanes: [], stale: false } })
      .mockRejectedValueOnce(new Error('private upstream error'))
      .mockResolvedValueOnce({ ...statusPayload, sync: { state: 'fresh', lanes: [], stale: false } });
    try {
      await renderShell(path);
      expect(container.textContent).toContain(i18n.t('coworker.sync.state_fresh'));
      await act(async () => { await vi.advanceTimersByTimeAsync(10_000); });
      expect(container.textContent).toContain(i18n.t('coworker.sync_unavailable'));
      expect(container.textContent).not.toContain(i18n.t('coworker.sync.state_fresh'));
      expect(container.textContent).not.toContain('private upstream error');
      await act(async () => { await vi.advanceTimersByTimeAsync(10_000); });
      expect(container.textContent).toContain(i18n.t('coworker.sync.state_fresh'));
      expect(container.textContent).not.toContain(i18n.t('coworker.sync_unavailable'));
    } finally {
      vi.useRealTimers();
    }
  });

  it.each(['/coworker/balance', '/coworker/accounts'] as const)('shows initial sync status failure on %s', async (path) => {
    mocks.coworker.fetchCoworkerStatus.mockRejectedValueOnce(new Error('private upstream error'));
    await renderShell(path);
    expect(container.textContent).toContain(i18n.t('coworker.sync_unavailable'));
    expect(container.textContent).not.toContain('private upstream error');
  });

  it('balance loads the personal quota and no usage endpoint', async () => {
    await renderShell('/coworker/balance');
    expect(mocks.personal.quota).toHaveBeenCalled();
    expect(mocks.coworker.fetchCoworkerUsageOverview).not.toHaveBeenCalled();
  });

  it('connected accounts loads pseudonymous accounts and no usage endpoint', async () => {
    await renderShell('/coworker/accounts');
    expect(mocks.personal.connectedAccounts).toHaveBeenCalled();
    expect(mocks.coworker.fetchCoworkerUsageOverview).not.toHaveBeenCalled();
  });
});

describe('coworker range filter sits in the shared toolbar', () => {
  // TimeRangeControl renders one desktop and one mobile trigger; count the control once.
  const rangeControls = () => [...container.querySelectorAll('[data-time-range-trigger="desktop"]')];

  it.each(['/coworker', '/coworker/analysis', '/coworker/events'] as const)('puts the range control inside the only toolbar on %s', async (path) => {
    await renderShell(path);
    expect(container.querySelectorAll('[data-dashboard-toolbar]')).toHaveLength(1);
    expect(rangeControls()).toHaveLength(1);
    expect(rangeControls()[0].closest('[data-dashboard-filter]')).not.toBeNull();
  });

  it.each(['/coworker/realtime', '/coworker/models', '/coworker/balance', '/coworker/accounts'] as const)('shows one toolbar without a range control on %s', async (path) => {
    await renderShell(path);
    expect(container.querySelectorAll('[data-dashboard-toolbar]')).toHaveLength(1);
    expect(rangeControls()).toHaveLength(0);
  });

  it.each(['/coworker', '/coworker/balance'] as const)('places the toolbar above the sync banner on %s', async (path) => {
    await renderShell(path);
    const toolbar = container.querySelector('[data-dashboard-toolbar]')!;
    const banner = [...container.querySelectorAll('[role="status"]')].find((node) => node.textContent?.includes(i18n.t('coworker.sync.awaiting_first_sync')))!;
    expect(banner).toBeDefined();
    expect(toolbar.compareDocumentPosition(banner) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
  });
});
