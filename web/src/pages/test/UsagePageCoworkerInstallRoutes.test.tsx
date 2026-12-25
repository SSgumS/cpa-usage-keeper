// @vitest-environment happy-dom

import { act } from 'react';
import { createRoot, type Root } from 'react-dom/client';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import i18n from '@/i18n';
import type { StatusResponse, UsageCredentialHealth, UsageIdentity } from '@/lib/types';
import { UsagePage } from '../UsagePage';

// Real requests are recorded at the fetch layer, so a page that calls a refused route is caught even when no button was clicked.
type RecordedRequest = { method: string; path: string };

const REFUSED_GET_PATTERN = /\/(quota\/reset-credits|claude-reset-grants|request-log|download-token|download-file|ranking|pricing\/(models|model-options|recalculations|sync))(\/|$)/;
const ALLOWED_WRITE_PATTERN = /\/(quota\/cache|auth\/sessions\/[^/]+|pricing\/rules)(\/|$)/;

const TABS = ['/overview', '/realtime', '/analysis', '/request-events', '/credentials', '/ai-provider', '/models', '/settings'];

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

const apiKey = { sourceType: 'plugin', accessProvider: '', id: 'key-1', keyAlias: 'Team', displayKey: 'tk-…1234', label: 'Team', lastSyncedAt: null };

const mainStatus = { running: true, sync_running: true, timezone: 'UTC' } as StatusResponse;
const coworkerInstallStatus = { ...mainStatus, coworker_install: true, read_only: true } as StatusResponse;

const json = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status, headers: { 'content-type': 'application/json' } });

function routeFor(path: string, installStatus: StatusResponse): Response {
  if (path.endsWith('/status')) return json(installStatus);
  if (path.endsWith('/models')) return json({ object: 'list', data: [{ id: 'model-a', owned_by: 'openai' }] });
  if (path.endsWith('/usage/identities/page')) return json({ identities: [credential], total_count: 1, total_pages: 1, type_counts: [] });
  if (path.endsWith('/usage/api-keys/settings')) return json({ items: [apiKey], hideApiKeyPlaintext: false });
  if (path.endsWith('/quota/cache')) return json({ items: [{ auth_index: 'fixture-1', file_name: 'fixture-1.json', status: 'completed', refreshed_at: '2026-12-25T10:00:00Z', quota: { id: 'fixture-1', quota: [] } }] });
  if (path.endsWith('/auth/sessions')) return json({ sessions: [] });
  return json({ error: 'not mocked' }, 500);
}

const settle = async () => {
  for (let index = 0; index < 4; index += 1) {
    await act(async () => { await new Promise((resolve) => setTimeout(resolve, 10)); });
  }
};

describe.each([
  ['coworker install', coworkerInstallStatus, true],
  ['main keeper', mainStatus, false],
])('UsagePage admin routes on the %s', (_name, installStatus, coworkerInstall) => {
  let container: HTMLDivElement;
  let root: Root;
  let requests: RecordedRequest[];

  beforeEach(async () => {
    globalThis.IS_REACT_ACT_ENVIRONMENT = true;
    await i18n.changeLanguage('en');
    localStorage.clear();
    requests = [];
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = new URL(String(input), 'http://localhost');
      const method = (init?.method ?? 'GET').toUpperCase();
      requests.push({ method, path: url.pathname });
      return routeFor(url.pathname, installStatus);
    });
    container = document.createElement('div');
    document.body.appendChild(container);
    root = createRoot(container);
    window.history.replaceState(null, '', '/models');
    await act(async () => root.render(<UsagePage />));
    await settle();
  });

  afterEach(async () => {
    await act(async () => root.unmount());
    container.remove();
    vi.restoreAllMocks();
  });

  const refusedRequests = () => requests.filter((request) => (
    request.method === 'GET' || request.method === 'HEAD'
      ? REFUSED_GET_PATTERN.test(request.path)
      : !ALLOWED_WRITE_PATTERN.test(request.path)
  ));

  const openTab = async (path: string) => {
    const link = container.querySelector<HTMLAnchorElement>(`a[href^="${path}"]`);
    expect(link, `tab link ${path}`).not.toBeNull();
    await act(async () => link!.click());
    await settle();
  };

  if (coworkerInstall) {
    it('opens every tab a coworker can see without requesting a refused route', async () => {
      for (const path of TABS) {
        await openTab(path);
      }
      expect(requests.some((request) => request.path.endsWith('/usage/api-keys/settings'))).toBe(true);
      expect(refusedRequests()).toEqual([]);
    });

    it('shows the quota last-observed time on credential cards', async () => {
      await openTab('/credentials');
      expect(container.querySelector('[data-quota-observed-at]')?.textContent).toContain('Last observed');
    });

    it('hides the API key alias edit on the settings tab', async () => {
      await openTab('/settings');
      expect(container.querySelector('button[aria-label="Edit credential"]')).toBeNull();
    });
  } else {
    it('keeps the API key alias edit and shows no observed time on the main keeper', async () => {
      await openTab('/settings');
      expect(container.querySelector('button[aria-label="Edit credential"]')).not.toBeNull();
      await openTab('/credentials');
      expect(container.querySelector('[data-quota-observed-at]')).toBeNull();
    });
  }
});
