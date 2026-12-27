// @vitest-environment happy-dom
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import React from 'react';
import { renderToStaticMarkup } from 'react-dom/server';
import { afterEach, describe, expect, it, vi } from 'vitest';
import i18n, { SUPPORTED_LANGUAGES } from '../../../i18n';
import type { SyncFreshness } from '../../../lib/types';
import { renderRemaining } from '../CoworkerBalancePage';
import { type PersonalQuota } from '../coworkerApi';
import { SyncFreshnessBanner } from '../shared';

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

// Personal page contracts: an exhausted bounded quota never renders as unlimited,
// and freshness banners always render real timestamps with incomplete states visible.
// Cost amounts and statuses are covered by the shared usageCostStatus contract.
const fakeT = (key: string) => key;

afterEach(() => {
  vi.restoreAllMocks();
  vi.useRealTimers();
  document.body.innerHTML = '';
});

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

describe('coworker balance contract', () => {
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
});

describe('admin sync details layout', () => {
  // Inline nowrap rows have no break point between them and run out of the banner.
  it('stacks the detail rows and lets them wrap', () => {
    const styles = readFileSync(resolve(process.cwd(), 'src/features/coworker/Coworker.module.scss'), 'utf8');

    expect(styles).toContain('> .syncFreshnessLane {\n    display: block;');
    expect(styles).toMatch(/\.syncDetails \{[^}]*min-width: 0;/);
    expect(styles).toContain('white-space: normal;\n    overflow-wrap: anywhere;');
  });
});

describe('coworker status translations', () => {
  const keys = [
    'coworker.cost.provisional',
    'coworker.cost.unknown',
    'coworker.cost.pending',
    'coworker.sync.awaiting_first_sync',
    'coworker.sync.source_unavailable',
    'coworker.sync.last_attempt',
    'coworker.sync.last_attempt_none',
  ];

  it.each(SUPPORTED_LANGUAGES)('defines cost status and sync state strings in %s', (language) => {
    for (const key of keys) {
      const message = i18n.getResource(language, 'translation', key);
      expect(typeof message, `${language}:${key}`).toBe('string');
      expect(String(message).trim(), `${language}:${key}`).not.toBe('');
    }
  });
});
