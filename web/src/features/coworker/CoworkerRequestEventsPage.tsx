import { useEffect, useState } from 'react';
import { useTranslation } from 'react-i18next';
import { coworkerApi, startPolling, type CoworkerEvent, type SyncFreshness, type PagedResponse } from './coworkerApi';

// Shared freshness banner: real last_success_at is always shown, even before
// the stale threshold; stale and incomplete states are explicit, never hidden.
export function SyncFreshnessBanner({ sync }: { sync?: SyncFreshness }) {
  const { t } = useTranslation();
  if (!sync) return null;
  const lanes = sync.lanes ?? [];
  return (
    <div className={`sync-freshness ${sync.stale ? 'sync-freshness--stale' : ''}`} role="status">
      {lanes.map((lane) => (
        <span key={lane.source_table} className="sync-freshness__lane">
          {lane.source_table}: {lane.last_success_at ? new Date(lane.last_success_at).toLocaleString() : t('coworker.sync.never')}
          {lane.stale && <strong> ({t('coworker.sync.stale')})</strong>}
        </span>
      ))}
      {sync.stale && <strong className="sync-freshness__warning">{t('coworker.sync.data_stale')}</strong>}
    </div>
  );
}

export function formatCost(event: CoworkerEvent): string {
  // Honest unavailable cost: cost_available=false renders as unavailable,
  // never zero, never estimated.
  if (!event.cost_available || event.cost_micro_usd == null) return '—';
  return `$${(event.cost_micro_usd / 1_000_000).toFixed(6)}`;
}

// Request Events page: every structured field of the user's own events.
// Raw request/response bodies are not in the keeper database and request-log
// is 404 for coworkers, so no preview/download affordance is rendered at all.
// (ref: DL-008)
export function CoworkerRequestEventsPage({ onAuthRequired }: { onAuthRequired: () => void }) {
  const { t } = useTranslation();
  const [data, setData] = useState<PagedResponse<CoworkerEvent> | null>(null);
  const [page, setPage] = useState(1);
  const pageSize = 50;

  useEffect(() => startPolling(() => {
    coworkerApi.events(page, pageSize)
      .then(setData)
      .catch((error) => { if (error?.status === 401) onAuthRequired(); });
  }, 15000), [page, onAuthRequired]);

  return (
    <section className="coworker-page coworker-request-events">
      <h1>{t('coworker.request_events.title')}</h1>
      <SyncFreshnessBanner sync={data?.sync} />
      <table className="coworker-events-table">
        <thead>
          <tr>
            <th>{t('coworker.event.time')}</th>
            <th>{t('coworker.event.model')}</th>
            <th>{t('coworker.event.response_model')}</th>
            <th>{t('coworker.event.result')}</th>
            <th>{t('coworker.event.latency')}</th>
            <th>{t('coworker.event.tokens')}</th>
            <th>{t('coworker.event.cost')}</th>
            <th>{t('coworker.event.ip')}</th>
            <th>{t('coworker.event.user_agent')}</th>
            <th>request_id</th>
            <th>auth_index</th>
            <th>{t('coworker.event.endpoint')}</th>
          </tr>
        </thead>
        <tbody>
          {(data?.items ?? []).map((event) => (
            <tr key={event.id} className={event.failed ? 'event--failed' : undefined}>
              <td>{new Date(event.timestamp).toLocaleString()}</td>
              <td>{event.model}{event.model_alias ? ` (${event.model_alias})` : ''}</td>
              <td>{event.response_model || '—'}</td>
              <td>{event.failed ? t('coworker.event.failed') : `${event.status_code ?? 200}`}</td>
              <td>{event.latency_ms} ms{event.ttft_ms != null ? ` / ttft ${event.ttft_ms} ms` : ''}</td>
              <td>
                {t('coworker.event.token_breakdown', {
                  input: event.input_tokens, output: event.output_tokens,
                  reasoning: event.reasoning_tokens, cacheRead: event.cache_read_tokens,
                  cacheCreation: event.cache_creation_tokens, total: event.total_tokens,
                })}
              </td>
              <td title={event.cost_available ? undefined : t('coworker.event.cost_unavailable_hint')}>
                {formatCost(event)}
                {!event.cost_available && <span className="cost-unavailable"> {t('coworker.event.cost_unavailable')}</span>}
              </td>
              <td>{event.client_ip ?? '—'}</td>
              <td className="user-agent-cell">{event.user_agent ?? '—'}</td>
              <td className="mono">{event.request_id}</td>
              <td className="mono">{event.auth_index}</td>
              <td>{event.endpoint}</td>
            </tr>
          ))}
        </tbody>
      </table>
      <nav className="pagination">
        <button disabled={page <= 1} onClick={() => setPage(page - 1)}>{t('pagination.prev')}</button>
        <span>{page}</span>
        <button disabled={(data?.items.length ?? 0) < pageSize} onClick={() => setPage(page + 1)}>{t('pagination.next')}</button>
      </nav>
    </section>
  );
}
