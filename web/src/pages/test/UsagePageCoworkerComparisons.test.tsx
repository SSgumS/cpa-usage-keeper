// @vitest-environment happy-dom

import { act } from 'react';
import { createRoot, type Root } from 'react-dom/client';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import i18n from '@/i18n';
import { UsagePage } from '../UsagePage';

const json = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status, headers: { 'content-type': 'application/json' } });

// Server-side step 3: the coworker comparisons carry pseudonymized credentials and AI providers.
const comparisons = {
  granularity: 'hourly',
  timezone: 'UTC',
  buckets: [],
  models: [],
  api_keys: [{ key: 'own-key', label: 'Team', series: [] }],
  credentials: [{ key: 'account-1', label: 'Account A', series: [] }],
  ai_providers: [{ key: 'provider-1', label: 'Provider A', series: [] }],
};

describe('coworker overview comparisons', () => {
  let container: HTMLDivElement;
  let root: Root;

  beforeEach(async () => {
    globalThis.IS_REACT_ACT_ENVIRONMENT = true;
    await i18n.changeLanguage('en');
    localStorage.clear();
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = new URL(String(input), 'http://localhost');
      if (url.pathname.endsWith('/coworker/usage/overview/comparisons')) return json(comparisons);
      return json({ error: 'not mocked' }, 500);
    });
    container = document.createElement('div');
    document.body.appendChild(container);
    root = createRoot(container);
  });

  afterEach(async () => {
    await act(async () => root.unmount());
    container.remove();
    vi.restoreAllMocks();
  });

  it('offers every comparison dimension a coworker can see, including credentials and AI providers', async () => {
    const status = { sync: { state: 'fresh', stale: false, lanes: [] }, timezone: 'UTC' };
    await act(async () => root.render(<UsagePage coworker={{ activeTab: 'overview', refreshNonce: 0, status: status as never, renderToolbar: () => null }} />));
    for (let index = 0; index < 4; index += 1) {
      await act(async () => { await new Promise((resolve) => setTimeout(resolve, 10)); });
    }
    for (const dimension of ['models', 'api_keys', 'credentials', 'ai_providers']) {
      expect(container.querySelector(`[data-dimension="${dimension}"]`), dimension).not.toBeNull();
    }
  });
});
