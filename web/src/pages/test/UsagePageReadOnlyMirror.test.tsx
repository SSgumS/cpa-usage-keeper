// @vitest-environment happy-dom

import { act } from 'react';
import { createRoot, type Root } from 'react-dom/client';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { CREDENTIAL_LIST_PREFERENCES_STORAGE_KEYS } from '@/components/usage/credentials/credentialListPreferences';
import i18n from '@/i18n';
import type { StatusResponse, UsageCredentialHealth, UsageIdentity } from '@/lib/types';

const api = vi.hoisted(() => ({
  fetchStatus: vi.fn(),
  fetchUsageIdentitiesPage: vi.fn(),
  fetchUsageIdentity: vi.fn(),
  fetchUsageIdentityModels: vi.fn(),
  fetchUsageQuotaInspectionStatus: vi.fn(),
}));

vi.mock('@/lib/api', async (importOriginal) => ({
  ...await importOriginal<typeof import('@/lib/api')>(),
  ...api,
  fetchVersion: async () => ({ version: 'test' }),
  fetchCpaApiKeyOptions: async () => ({ options: [] }),
  fetchUsageQuotaCache: async () => ({ results: [] }),
  fetchQuotaAutoRefreshSettings: async () => ({}),
  fetchUsageQuotaResetCredits: async () => ({}),
}));

import { UsagePage } from '../UsagePage';

function health(): UsageCredentialHealth {
  const end = '2026-09-11T16:00:00+08:00';
  return {
    window_seconds: 18000, bucket_seconds: 600, window_start: new Date(Date.parse(end) - 18000_000).toISOString(), window_end: end,
    total_success: 10, total_failure: 0, success_rate: 100, input_tokens: 100, cache_read_tokens: 20,
    buckets: [{ start_time: new Date(Date.parse(end) - 600_000).toISOString(), end_time: end, success: 10, failure: 0, rate: 1 }],
  };
}

const credential = {
  id: '1', auth_type: 1, identity: 'fixture-1', name: 'Fixture 1', displayName: 'Fixture 1', type: 'openai', provider: 'OpenAI',
  total_requests: 10, success_count: 10, total_tokens: 100, disabled: false, priority: 0,
  period_stats: { total_requests: 10, success_count: 10, failure_count: 0, total_tokens: 100, input_tokens: 80, cache_read_tokens: 20 },
  credential_health: health(),
} as unknown as UsageIdentity;

const mainStatus = { running: true, sync_running: true, timezone: 'UTC' } as StatusResponse;
const coworkerInstallStatus = { ...mainStatus, coworker_install: true, read_only: true } as StatusResponse;

describe.each([
  ['main keeper', mainStatus, { editable: true }],
  ['coworker install', coworkerInstallStatus, { editable: false }],
])('credentials controls on the %s', (_name, status, { editable }) => {
  let container: HTMLDivElement;
  let root: Root;

  beforeEach(async () => {
    globalThis.IS_REACT_ACT_ENVIRONMENT = true;
    await i18n.changeLanguage('en');
    localStorage.clear();
    Object.values(api).forEach((mock) => mock.mockReset());
    api.fetchStatus.mockResolvedValue(status);
    api.fetchUsageIdentitiesPage.mockResolvedValue({ identities: [credential], total_count: 1, total_pages: 1 });
    api.fetchUsageIdentity.mockResolvedValue(credential);
    api.fetchUsageIdentityModels.mockResolvedValue({ models: [], summary: { total_tokens: 0 } });
    api.fetchUsageQuotaInspectionStatus.mockResolvedValue({ running: false, total: 0, cached: 0, unknown: 0, normal: 0, limit_reached: 0, unauthorized_401_402: 0, other_failed: 0, results: [] });
    window.history.replaceState(null, '', '/credentials');
    container = document.createElement('div');
    document.body.appendChild(container);
    root = createRoot(container);
    await act(async () => root.render(<UsagePage />));
  });

  afterEach(async () => {
    await act(async () => root.unmount());
    container.remove();
    vi.restoreAllMocks();
  });

  // The inspection modal is portalled to document.body, so buttons are searched document-wide.
  const findButton = (label: string) => Array.from(document.querySelectorAll<HTMLButtonElement>('button'))
    .find((node) => node.textContent?.trim() === label || node.getAttribute('aria-label') === label) ?? null;

  it(`${editable ? 'shows' : 'hides'} the edit, status, quota refresh and inspection-start controls`, async () => {
    expect(container.querySelector('[data-credential-status-toggle]') !== null).toBe(editable);
    expect(findButton('Edit credential') !== null).toBe(editable);
    expect(findButton('Update Quotas') !== null).toBe(editable);
    expect(findButton('Refresh quota for Fixture 1') !== null).toBe(editable);
  });

  it('keeps the details drawer reachable in both modes', () => {
    expect(container.querySelector('[data-credential-detail-trigger]')).not.toBeNull();
  });

  it(editable ? 'offers the inspection start button' : 'replaces the inspection panel with a note and no start button', async () => {
    await act(async () => findButton('Inspect')!.click());
    if (editable) {
      expect(findButton('Start Inspection') !== null).toBe(true);
      return;
    }
    expect(document.querySelector('[role="note"]')?.textContent).toContain('Quota inspection runs on the main keeper');
    expect(findButton('Start Inspection')).toBeNull();
  });
});

describe.each([
  ['cards', undefined],
  ['list', 'list'],
] as const)('priority editor on the %s view', (_view, storedViewMode) => {
  let container: HTMLDivElement;
  let root: Root;

  const priorityEditButton = () => document.querySelector<HTMLButtonElement>('button[aria-label^="Edit priority for Fixture 1"]');

  // Pending status keeps the page in its before-/status state, where readOnly is true.
  const mount = async (status: StatusResponse | null) => {
    api.fetchStatus.mockImplementation(() => (status ? Promise.resolve(status) : new Promise<StatusResponse>(() => {})));
    await act(async () => root.render(<UsagePage />));
    for (let attempt = 0; attempt < 50 && !container.querySelector('[data-credential-detail-trigger]'); attempt += 1) {
      await act(async () => new Promise((resolve) => setTimeout(resolve, 10)));
    }
  };

  beforeEach(() => {
    globalThis.IS_REACT_ACT_ENVIRONMENT = true;
    localStorage.clear();
    if (storedViewMode) {
      localStorage.setItem(CREDENTIAL_LIST_PREFERENCES_STORAGE_KEYS.credentials, JSON.stringify({ version: 1, viewMode: storedViewMode }));
    }
    Object.values(api).forEach((mock) => mock.mockReset());
    api.fetchUsageIdentitiesPage.mockResolvedValue({ identities: [credential], total_count: 1, total_pages: 1 });
    api.fetchUsageIdentity.mockResolvedValue(credential);
    api.fetchUsageIdentityModels.mockResolvedValue({ models: [], summary: { total_tokens: 0 } });
    api.fetchUsageQuotaInspectionStatus.mockResolvedValue({ running: false, total: 0, cached: 0, unknown: 0, normal: 0, limit_reached: 0, unauthorized_401_402: 0, other_failed: 0, results: [] });
    window.history.replaceState(null, '', '/credentials');
    container = document.createElement('div');
    document.body.appendChild(container);
    root = createRoot(container);
  });

  afterEach(async () => {
    await act(async () => root.unmount());
    container.remove();
    vi.restoreAllMocks();
  });

  it('shows the editable priority on a main keeper', async () => {
    await mount(mainStatus);
    expect(priorityEditButton()).not.toBeNull();
  });

  it('hides the editable priority on a coworker install', async () => {
    await mount(coworkerInstallStatus);
    expect(container.querySelector('[data-credential-detail-trigger]')).not.toBeNull();
    expect(priorityEditButton()).toBeNull();
  });

  it('hides the editable priority before /status answers', async () => {
    await mount(null);
    expect(container.querySelector('[data-credential-detail-trigger]')).not.toBeNull();
    expect(priorityEditButton()).toBeNull();
  });
});
