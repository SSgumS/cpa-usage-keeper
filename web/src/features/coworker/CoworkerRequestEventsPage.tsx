import { Fragment, useState } from 'react';
import { useTranslation } from 'react-i18next';
import { Button } from '../../components/ui/Button';
import { coworkerApi, type CoworkerEvent } from './coworkerApi';
import { useCoworkerResource } from './useCoworkerResource';
import { CoworkerResourceView, SyncFreshnessBanner, formatCost } from './shared';
import styles from './Coworker.module.scss';

// Re-exports keep the existing import surface stable for tests and pages.
export { SyncFreshnessBanner, formatCost };

// Request Events page: every structured field of the user's own events.
// Raw request/response bodies are not in the keeper database and request-log
// is 404 for coworkers, so no preview/download affordance is rendered at all.
// (ref: DL-008)

// Honest status: never invent a code. Absent status renders '—'; failed
// events are visibly marked with the real status code when one exists.
function renderStatus(event: CoworkerEvent, t: (key: string) => string) {
  if (event.failed) {
    return `${t('coworker.event.failed')}${event.status_code != null ? ` · ${event.status_code}` : ''}`;
  }
  return event.status_code != null ? String(event.status_code) : '—';
}

function EventDetailGrid({ event }: { event: CoworkerEvent }) {
  const { t } = useTranslation();
  const entries: [string, string][] = [
    [t('coworker.event.request_id'), event.request_id || '—'],
    [t('coworker.event.execution_id'), event.execution_id ?? '—'],
    [t('coworker.event.trace_id'), event.trace_id ?? '—'],
    [t('coworker.event.event_key'), event.event_key || '—'],
    [t('coworker.event.auth_index'), event.auth_index || '—'],
    [t('coworker.event.session_id'), event.session_id || '—'],
    [t('coworker.event.parent_session_id'), event.parent_session_id ?? '—'],
    [t('coworker.event.provider'), event.provider || '—'],
    [t('coworker.event.endpoint'), event.endpoint || '—'],
    [t('coworker.event.executor_type'), event.executor_type || '—'],
    [t('coworker.event.service_tier'), event.service_tier || '—'],
    [t('coworker.event.effective_service_tier'), event.effective_service_tier || '—'],
    [t('coworker.event.response_service_tier'), event.response_service_tier || '—'],
    [t('coworker.event.reasoning_effort'), event.reasoning_effort || '—'],
    [t('coworker.event.model_alias'), event.model_alias ?? '—'],
    [t('coworker.event.node_kind'), event.node_kind ?? '—'],
    [t('coworker.event.is_fork'), event.is_fork == null ? '—' : event.is_fork ? t('coworker.event.yes') : t('coworker.event.no')],
    [t('coworker.event.is_compaction'), event.is_compaction == null ? '—' : event.is_compaction ? t('coworker.event.yes') : t('coworker.event.no')],
    [t('coworker.event.stream'), event.stream == null ? '—' : event.stream ? t('coworker.event.yes') : t('coworker.event.no')],
    [t('coworker.event.generate'), event.generate == null ? '—' : event.generate ? t('coworker.event.yes') : t('coworker.event.no')],
    [t('coworker.event.ip'), event.client_ip ?? '—'],
    [t('coworker.event.x_forwarded_for'), event.x_forwarded_for ?? '—'],
    [t('coworker.event.user_agent'), event.user_agent ?? '—'],
    [t('coworker.event.latency_ms'), t('coworker.units.ms', { value: event.latency_ms.toLocaleString() })],
    [t('coworker.event.input_tokens'), event.input_tokens.toLocaleString()],
    [t('coworker.event.output_tokens'), event.output_tokens.toLocaleString()],
    [t('coworker.event.reasoning_tokens'), event.reasoning_tokens.toLocaleString()],
    [t('coworker.event.cached_tokens'), event.cached_tokens.toLocaleString()],
    [t('coworker.event.cache_read_tokens'), event.cache_read_tokens.toLocaleString()],
    [t('coworker.event.cache_creation_tokens'), event.cache_creation_tokens.toLocaleString()],
    [t('coworker.event.total_tokens'), event.total_tokens.toLocaleString()],
    [t('coworker.event.ttft'), event.ttft_ms != null ? t('coworker.units.ms', { value: event.ttft_ms.toLocaleString() }) : '—'],
  ];
  return (
    <dl className={styles.detailGrid}>
      {entries.map(([label, value]) => (
        <div key={label}>
          <dt>{label}</dt>
          <dd>{value}</dd>
        </div>
      ))}
    </dl>
  );
}

export function CoworkerRequestEventsPage({ onAuthRequired, refreshNonce }: { onAuthRequired: () => void; refreshNonce: number }) {
  const { t } = useTranslation();
  const [page, setPage] = useState(1);
  const [expandedId, setExpandedId] = useState<number | null>(null);
  const pageSize = 50;
  const resource = useCoworkerResource(
    (signal) => coworkerApi.events(page, pageSize, signal),
    { intervalMs: 15000, refreshNonce, onAuthRequired, deps: [page] },
  );

  const total = resource.data?.total ?? 0;
  const totalPages = Math.max(1, Math.ceil(total / pageSize));

  return (
    <section className={styles.pageSection}>
      <h1 className={styles.pageTitle}>{t('coworker.request_events.title')}</h1>
      <SyncFreshnessBanner sync={resource.data?.sync} />
      <CoworkerResourceView
        resource={resource}
        isEmpty={(data) => data.items.length === 0}
        emptyTitle={t('coworker.request_events.empty')}
      >
        {(data) => (
          <>
            <div className={styles.tableScroll}>
              <table className={styles.table}>
                <thead>
                  <tr>
                    <th aria-label={t('coworker.event.expand_details')} />
                    <th>{t('coworker.event.time')}</th>
                    <th>{t('coworker.event.model')}</th>
                    <th>{t('coworker.event.result')}</th>
                    <th>{t('coworker.event.latency')}</th>
                    <th>{t('coworker.event.tokens')}</th>
                    <th>{t('coworker.event.cost')}</th>
                  </tr>
                </thead>
                <tbody>
                  {data.items.map((event) => {
                    const expanded = expandedId === event.id;
                    return (
                      <Fragment key={event.id}>
                        <tr
                          className={`${styles.rowExpandable} ${event.failed ? styles.rowFailed : ''}`}
                          onClick={() => setExpandedId(expanded ? null : event.id)}
                        >
                          <td>
                            <button
                              type="button"
                              className={styles.expandButton}
                              aria-expanded={expanded}
                              aria-label={t(expanded ? 'coworker.event.collapse_details' : 'coworker.event.expand_details')}
                              onClick={(click) => {
                                click.stopPropagation();
                                setExpandedId(expanded ? null : event.id);
                              }}
                            >
                              {expanded ? '▾' : '▸'}
                            </button>
                          </td>
                          <td className={styles.cellMuted}>{new Date(event.timestamp).toLocaleString()}</td>
                          <td>{event.model}{event.model_alias ? ` (${event.model_alias})` : ''}</td>
                          <td className={event.failed ? styles.statusFailed : undefined}>{renderStatus(event, t)}</td>
                          <td>
                            {t('coworker.units.ms', { value: event.latency_ms.toLocaleString() })}
                            {event.ttft_ms != null && <span className={styles.cellMuted}> · ttft {t('coworker.units.ms', { value: event.ttft_ms.toLocaleString() })}</span>}
                          </td>
                          <td title={t('coworker.event.token_breakdown', {
                            input: event.input_tokens, output: event.output_tokens,
                            reasoning: event.reasoning_tokens, cacheRead: event.cache_read_tokens,
                            cacheCreation: event.cache_creation_tokens, total: event.total_tokens,
                          })}>
                            {event.total_tokens.toLocaleString()}
                          </td>
                          <td title={event.cost_available ? undefined : t('coworker.event.cost_unavailable_hint')}>
                            {formatCost(event)}
                          </td>
                        </tr>
                        {expanded && (
                          <tr className={styles.detailRow}>
                            <td colSpan={7}>
                              <EventDetailGrid event={event} />
                            </td>
                          </tr>
                        )}
                      </Fragment>
                    );
                  })}
                </tbody>
              </table>
            </div>
            <nav className={styles.pagination}>
              <Button variant="secondary" size="sm" disabled={page <= 1} onClick={() => setPage(page - 1)}>{t('pagination.prev')}</Button>
              <span>{t('coworker.request_events.page_of', { page, totalPages })}</span>
              <Button variant="secondary" size="sm" disabled={page >= totalPages} onClick={() => setPage(page + 1)}>{t('pagination.next')}</Button>
            </nav>
          </>
        )}
      </CoworkerResourceView>
    </section>
  );
}
