// @vitest-environment happy-dom
import { act, type ComponentProps } from 'react';
import { createRoot, type Root } from 'react-dom/client';
import { afterEach, beforeEach, describe, expect, it } from 'vitest';
import i18n from '@/i18n';
import type { UsageSession } from '@/lib/types';
import { RequestSessionsCard } from '../RequestSessionsCard';

const session = (overrides: Partial<UsageSession> & Pick<UsageSession, 'id'>): UsageSession => ({
  root_session_id: overrides.id,
  last_activity: '2026-12-19T10:00:00Z',
  api_key: 'owner',
  client: null,
  total_count: 1,
  success_count: 1,
  failed_count: 0,
  latency_avg_ms: null,
  ttft_avg_ms: null,
  tokens: { input_tokens: 0, output_tokens: 0, reasoning_tokens: 0, cache_read_tokens: 0, cache_creation_tokens: 0, total_tokens: 0 },
  cache_read_rate: null,
  known_cost_usd: 0,
  unpriced_count: 0,
  sources: [],
  models: [],
  ...overrides,
} as UsageSession);

const unpricedOnly = session({
  id: 'unpriced-only',
  total_count: 3,
  unpriced_count: 3,
  known_cost_usd: 0,
  cost_pending_count: 2,
  cost_provisional_count: 0,
});

const partialProvisional = session({
  id: 'partial-provisional',
  total_count: 4,
  unpriced_count: 1,
  known_cost_usd: 1.25,
  cost_pending_count: 0,
  cost_provisional_count: 1,
});

describe('RequestSessionsCard coworker cost cells', () => {
  let container: HTMLDivElement;
  let root: Root;

  beforeEach(async () => {
    globalThis.IS_REACT_ACT_ENVIRONMENT = true;
    await i18n.changeLanguage('en');
    container = document.createElement('div');
    document.body.appendChild(container);
    root = createRoot(container);
  });

  afterEach(async () => {
    await act(async () => root.unmount());
    container.remove();
  });

  const render = async (props: Partial<ComponentProps<typeof RequestSessionsCard>>) => {
    await act(async () => {
      root.render(
        <RequestSessionsCard
          active
          sessions={[unpricedOnly, partialProvisional]}
          totalCount={2}
          loading={false}
          loadingMore={false}
          hasMore={false}
          error={null}
          loadMoreError={null}
          onLoadMore={() => {}}
          onRetry={() => {}}
          onCopyNotice={() => {}}
          {...props}
        />,
      );
    });
    return container.textContent ?? '';
  };

  it('shows no amount, the unpriced count and the awaiting-price count for an unpriced-only session', async () => {
    const text = await render({ coworker: true, sessions: [unpricedOnly] });
    expect(text).toContain('3 unpriced');
    expect(text).toContain('2 awaiting price');
    expect(text).not.toContain('$0.00');
    expect(text).not.toContain('Partial');
  });

  it('shows the known amount with partial and provisional labels when some requests are unpriced', async () => {
    const text = await render({ coworker: true, sessions: [partialProvisional] });
    expect(text).toContain('$1.25');
    expect(text).toContain('1 unpriced');
    expect(text).toContain('Partial');
    expect(text).toContain('Provisional');
  });

  it('keeps Admin session cost cells free of the coworker-only labels', async () => {
    const text = await render({ coworker: false, sessions: [partialProvisional] });
    expect(text).toContain('$1.25');
    expect(text).toContain('1 unpriced');
    expect(text).not.toContain('Partial');
    expect(text).not.toContain('Provisional');
  });
});
