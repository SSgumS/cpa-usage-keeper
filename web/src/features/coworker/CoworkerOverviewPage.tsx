import type { CSSProperties, ReactNode } from 'react';
import { useTranslation } from 'react-i18next';
import { Card } from '../../components/ui/Card';
import { coworkerApi, type PersonalQuota } from './coworkerApi';
import { useCoworkerResource } from './useCoworkerResource';
import { CoworkerResourceView, CostValue, SyncFreshnessBanner, costCounters, formatMicroUsd } from './shared';
import styles from './Coworker.module.scss';

// All coworker pages share the same freshness and incomplete conventions:
// real last_success_at always visible, stale and incomplete states explicit,
// polling-only refresh.
// (ref: DL-001)

interface CoworkerPageProps {
  onAuthRequired: () => void;
  refreshNonce: number;
}

export function formatOverviewCost(summary: {
  cost_available?: boolean;
  cost_micro_usd?: number;
  cost_covered?: number;
  cost_unknown_count?: number;
}): string {
  if (summary.cost_available === false || summary.cost_micro_usd == null) return '—';
  if ((summary.cost_covered ?? 0) === 0 && (summary.cost_unknown_count ?? 0) > 0) return '—';
  return formatMicroUsd(summary.cost_micro_usd);
}

export function formatAnalysisRowCost(row: {
  cost_micro_usd: number;
  cost_covered?: number;
  cost_unknown_count?: number;
}): string {
  if ((row.cost_covered ?? 0) === 0 && (row.cost_unknown_count ?? 0) > 0) return '—';
  return formatMicroUsd(row.cost_micro_usd);
}

function StatCard({ label, value, meta, accent }: { label: string; value: string; meta?: ReactNode; accent?: string }) {
  return (
    <div className={styles.statCard} style={accent ? { '--accent': accent } as CSSProperties : undefined}>
      <div className={styles.statValue}>{value}</div>
      <div className={styles.statLabel}>{label}</div>
      {meta && <div className={styles.statMeta}>{meta}</div>}
    </div>
  );
}

export function CoworkerOverviewPage({ onAuthRequired, refreshNonce }: CoworkerPageProps) {
  const { t } = useTranslation();
  const resource = useCoworkerResource(
    (signal) => coworkerApi.overview(signal),
    { intervalMs: 30000, refreshNonce, onAuthRequired },
  );

  return (
    <section className={styles.pageSection}>
      <h1 className={styles.pageTitle}>{t('coworker.overview.title')}</h1>
      <SyncFreshnessBanner sync={resource.data?.sync} />
      <CoworkerResourceView
        resource={resource}
        isEmpty={(data) => data.summary.requests === 0}
        emptyTitle={t('coworker.overview.empty')}
      >
        {(data) => (
          <div className={styles.statGrid}>
            <StatCard
              label={t('coworker.overview.requests')}
              value={data.summary.requests.toLocaleString()}
              accent="#3b82f6"
              meta={<span>{t('coworker.overview.failed')}: {data.summary.failed.toLocaleString()}</span>}
            />
            <StatCard
              label={t('coworker.overview.tokens')}
              value={data.summary.total_tokens.toLocaleString()}
              accent="#8b5cf6"
              meta={
                <>
                  <span>{t('coworker.overview.input_tokens')}: {data.summary.input_tokens.toLocaleString()}</span>
                  <span>{t('coworker.overview.output_tokens')}: {data.summary.output_tokens.toLocaleString()}</span>
                </>
              }
            />
            <StatCard
              label={t('coworker.overview.cost')}
              value={formatOverviewCost(data.summary)}
              accent="#f59e0b"
              meta={(() => {
                const counters = costCounters(data.summary);
                const parts = [];
                if (counters.provisional > 0) {
                  parts.push(
                    <span key="provisional" title={t('coworker.overview.cost_provisional_hint')}>
                      {t('coworker.overview.cost_provisional', { count: counters.provisional })}
                    </span>,
                  );
                }
                if (counters.pending > 0) {
                  parts.push(
                    <span key="pending" title={t('coworker.overview.cost_pending_hint')}>
                      {t('coworker.overview.cost_pending', { count: counters.pending })}
                    </span>,
                  );
                }
                if (counters.unknown > 0) {
                  parts.push(
                    <span key="unknown" title={t('coworker.overview.cost_partial_hint')}>
                      {t('coworker.overview.cost_partial', { count: counters.unknown })}
                    </span>,
                  );
                }
                return parts.length > 0 ? <>{parts}</> : undefined;
              })()}
            />
            <StatCard
              label={t('coworker.overview.failed')}
              value={data.summary.failed.toLocaleString()}
              accent="#c65746"
            />
          </div>
        )}
      </CoworkerResourceView>
    </section>
  );
}

export function CoworkerRealtimePage({ onAuthRequired, refreshNonce }: CoworkerPageProps) {
  const { t } = useTranslation();
  // Polling only: the server exposes no SSE or WebSocket for coworkers.
  const resource = useCoworkerResource(
    (signal) => coworkerApi.realtime(signal),
    { intervalMs: 10000, refreshNonce, onAuthRequired },
  );

  return (
    <section className={styles.pageSection}>
      <h1 className={styles.pageTitle}>{t('coworker.realtime.title')}</h1>
      <SyncFreshnessBanner sync={resource.data?.sync} />
      <CoworkerResourceView
        resource={resource}
        isEmpty={(data) => data.items.length === 0}
        emptyTitle={t('coworker.realtime.empty')}
      >
        {(data) => (
          <ul className={styles.feedList}>
            {data.items.map((event) => (
              <li key={event.id} className={`${styles.feedItem} ${event.failed ? styles.feedItemFailed : ''}`}>
                <time className={styles.feedTime}>{new Date(event.timestamp).toLocaleTimeString()}</time>
                <span className={styles.feedModel}>{event.model}</span>
                <span className={styles.feedMetric}>{t('coworker.units.tokens', { value: event.total_tokens.toLocaleString() })}</span>
                <span className={styles.feedMetric}><CostValue event={event} /></span>
                <span className={styles.feedMetric}>{t('coworker.units.ms', { value: event.latency_ms.toLocaleString() })}</span>
                {event.failed && <span className={styles.statusFailed}>{t('coworker.event.failed')}{event.status_code != null ? ` · ${event.status_code}` : ''}</span>}
              </li>
            ))}
          </ul>
        )}
      </CoworkerResourceView>
    </section>
  );
}

export function CoworkerAnalysisPage({ onAuthRequired, refreshNonce }: CoworkerPageProps) {
  const { t } = useTranslation();
  const resource = useCoworkerResource(
    (signal) => coworkerApi.analysis(signal),
    { intervalMs: 30000, refreshNonce, onAuthRequired },
  );

  return (
    <section className={styles.pageSection}>
      <h1 className={styles.pageTitle}>{t('coworker.analysis.title')}</h1>
      <SyncFreshnessBanner sync={resource.data?.sync} />
      <CoworkerResourceView
        resource={resource}
        isEmpty={(data) => data.by_model.length === 0}
        emptyTitle={t('coworker.analysis.empty')}
      >
        {(data) => {
          const groupedByDay = data.by_model.some((row) => row.day);
          return (
            <div className={styles.tableScroll}>
              <table className={styles.table}>
                <thead>
                  <tr>
                    {groupedByDay && <th>{t('coworker.analysis.day')}</th>}
                    <th>{t('coworker.event.model')}</th>
                    <th>{t('coworker.overview.requests')}</th>
                    <th>{t('coworker.overview.tokens')}</th>
                    <th>{t('coworker.overview.cost')}</th>
                  </tr>
                </thead>
                <tbody>
                  {data.by_model.map((row) => (
                    <tr key={groupedByDay ? `${row.day ?? ''}|${row.model}` : row.model}>
                      {groupedByDay && <td>{row.day ?? '—'}</td>}
                      <td>{row.model}</td>
                      <td>{row.requests.toLocaleString()}</td>
                      <td>{row.total_tokens.toLocaleString()}</td>
                      <td>
                        {formatAnalysisRowCost(row)}
                        {(() => {
                          const counters = costCounters(row);
                          return (
                            <>
                              {counters.provisional > 0 && (
                                <span className={styles.costStatus} title={t('coworker.overview.cost_provisional_hint')}>
                                  {' '}· {t('coworker.overview.cost_provisional', { count: counters.provisional })}
                                </span>
                              )}
                              {counters.pending > 0 && (
                                <span className={styles.costStatus} title={t('coworker.overview.cost_pending_hint')}>
                                  {' '}· {t('coworker.overview.cost_pending', { count: counters.pending })}
                                </span>
                              )}
                              {counters.unknown > 0 && (
                                <span className={styles.costPartial} title={t('coworker.overview.cost_partial_hint')}>
                                  {' '}· {t('coworker.overview.cost_partial', { count: counters.unknown })}
                                </span>
                              )}
                            </>
                          );
                        })()}
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          );
        }}
      </CoworkerResourceView>
    </section>
  );
}

// Balance page quota-cap contract: zero means unlimited, null means unknown.
// remaining_micro_usd differs: null means unknown/unset, and zero with a
// bounded quota means EXHAUSTED — never rendered as unlimited.
function renderCap(microUSD: number | null, t: (key: string) => string): string {
  if (microUSD === null) return t('coworker.balance.unknown');
  if (microUSD === 0) return t('coworker.balance.unlimited');
  return formatMicroUsd(microUSD, 2);
}

export function renderRemaining(quota: PersonalQuota, t: (key: string) => string): { text: string; exhausted: boolean } {
  const bounded = quota.quota_micro_usd !== null && quota.quota_micro_usd > 0;
  if (quota.remaining_micro_usd === null) {
    return { text: bounded ? t('coworker.balance.unknown') : t('coworker.balance.unlimited'), exhausted: false };
  }
  if (quota.remaining_micro_usd === 0 && bounded) {
    return { text: t('coworker.balance.exhausted'), exhausted: true };
  }
  if (quota.remaining_micro_usd === 0) {
    return { text: t('coworker.balance.unlimited'), exhausted: false };
  }
  return { text: formatMicroUsd(quota.remaining_micro_usd, 2), exhausted: false };
}

export function CoworkerBalancePage({ onAuthRequired, refreshNonce }: CoworkerPageProps) {
  const { t } = useTranslation();
  const resource = useCoworkerResource(
    (signal) => coworkerApi.quota(signal),
    { intervalMs: 30000, refreshNonce, onAuthRequired },
  );

  const upstreamUnavailable = resource.error !== '';

  return (
    <section className={styles.pageSection}>
      <h1 className={styles.pageTitle}>{t('coworker.balance.title')}</h1>
      {upstreamUnavailable && !resource.data && (
        <div className={styles.bannerWarn} role="alert">{t('coworker.balance.unavailable')}</div>
      )}
      <CoworkerResourceView
        resource={resource}
        isEmpty={() => false}
        emptyTitle=""
      >
        {(quota) => {
          const remaining = renderRemaining(quota, t);
          return (
            <>
              <Card>
                <dl className={styles.quotaGrid}>
                  <div><dt>{t('coworker.balance.quota')}</dt><dd>{renderCap(quota.quota_micro_usd, t)}</dd></div>
                  <div><dt>{t('coworker.balance.daily')}</dt><dd>{renderCap(quota.daily_quota_micro_usd, t)}</dd></div>
                  <div><dt>{t('coworker.balance.weekly')}</dt><dd>{renderCap(quota.weekly_quota_micro_usd, t)}</dd></div>
                  <div><dt>{t('coworker.balance.monthly')}</dt><dd>{renderCap(quota.monthly_quota_micro_usd, t)}</dd></div>
                  <div><dt>{t('coworker.balance.spent')}</dt><dd>{formatMicroUsd(quota.settled_spend_micro_usd)}</dd></div>
                  <div><dt>{t('coworker.balance.held')}</dt><dd>{formatMicroUsd(quota.held_amount_micro_usd)}</dd></div>
                  <div>
                    <dt>{t('coworker.balance.remaining')}</dt>
                    <dd className={remaining.exhausted ? styles.quotaExhausted : undefined}>{remaining.text}</dd>
                  </div>
                  <div><dt>{t('coworker.balance.concurrency')}</dt><dd>{quota.max_concurrent_requests.toLocaleString()}</dd></div>
                  <div><dt>{t('coworker.balance.models')}</dt><dd>{quota.allowed_models.join(', ') || t('coworker.balance.all_models')}</dd></div>
                  {quota.expires_at && <div><dt>{t('coworker.balance.expires_at')}</dt><dd>{new Date(quota.expires_at).toLocaleString()}</dd></div>}
                </dl>
              </Card>

              {quota.usage_summary && (
                <>
                  <h2 className={styles.sectionHeading}>{t('coworker.balance.usage_title')}</h2>
                  <Card>
                    <dl className={styles.quotaGrid}>
                      <div><dt>{t('coworker.overview.requests')}</dt><dd>{quota.usage_summary.request_count.toLocaleString()}</dd></div>
                      <div><dt>{t('coworker.overview.tokens')}</dt><dd>{quota.usage_summary.total_tokens.toLocaleString()}</dd></div>
                      <div><dt>{t('coworker.overview.cost')}</dt><dd>{formatMicroUsd(quota.usage_summary.cost_micro_usd)}</dd></div>
                      <div><dt>{t('coworker.balance.cache_read')}</dt><dd>{quota.usage_summary.cache_read_tokens.toLocaleString()}</dd></div>
                    </dl>
                  </Card>
                </>
              )}

              {quota.model_token_usage && quota.model_token_usage.length > 0 && (
                <>
                  <h2 className={styles.sectionHeading}>{t('coworker.balance.model_usage_title')}</h2>
                  <Card variant="flush">
                    <div className={styles.tableScroll}>
                      <table className={styles.table}>
                        <thead>
                          <tr>
                            <th>{t('coworker.event.model')}</th>
                            <th>{t('coworker.balance.daily_used')}</th>
                            <th>{t('coworker.balance.weekly_used')}</th>
                            <th>{t('coworker.balance.monthly_used')}</th>
                          </tr>
                        </thead>
                        <tbody>
                          {quota.model_token_usage.map((row) => (
                            <tr key={row.model}>
                              <td>{row.model}</td>
                              <td>{row.daily_used.toLocaleString()}</td>
                              <td>{row.weekly_used.toLocaleString()}</td>
                              <td>{row.monthly_used.toLocaleString()}</td>
                            </tr>
                          ))}
                        </tbody>
                      </table>
                    </div>
                  </Card>
                </>
              )}
            </>
          );
        }}
      </CoworkerResourceView>
    </section>
  );
}

// Connected accounts: pseudonyms only. Incomplete and stale states are
// first-class UI, because a silently truncated pool view would misrepresent
// capacity.
// (ref: DL-007)
export function CoworkerConnectedAccountsPage({ onAuthRequired, refreshNonce }: CoworkerPageProps) {
  const { t } = useTranslation();
  const resource = useCoworkerResource(
    (signal) => coworkerApi.connectedAccounts(signal),
    { intervalMs: 60000, refreshNonce, onAuthRequired },
  );

  return (
    <section className={styles.pageSection}>
      <h1 className={styles.pageTitle}>{t('coworker.accounts.title')}</h1>
      {resource.data?.incomplete && <div className={styles.bannerWarn} role="status">{t('coworker.accounts.incomplete')}</div>}
      {resource.data?.stale && <div className={styles.bannerWarn} role="status">{t('coworker.accounts.stale')}</div>}
      <CoworkerResourceView
        resource={resource}
        isEmpty={(data) => data.items.length === 0}
        emptyTitle={t('coworker.accounts.empty')}
      >
        {(data) => (
          <div className={styles.accountGrid}>
            {data.items.map((account) => (
              <Card key={account.pseudonym} title={account.pseudonym}>
                <p className={styles.accountMeta}>
                  {account.provider} · {account.status}{account.plan ? ` · ${account.plan}` : ''}
                </p>
                {account.last_success_at && (
                  <p className={styles.accountMeta}>
                    {t('coworker.accounts.last_success')}: {new Date(account.last_success_at).toLocaleString()}
                  </p>
                )}
                {account.windows.length === 0 ? (
                  <p className={styles.accountMeta}>{t('coworker.accounts.no_windows')}</p>
                ) : (
                  <ul className={styles.windowList}>
                    {account.windows.map((window) => (
                      <li key={window.id}>
                        <span className={styles.windowLabel}>{window.label}</span>
                        <span>
                          {window.remaining != null ? `${window.remaining} ${window.unit}` : t('coworker.balance.unknown')}
                          {window.limit != null && ` / ${window.limit} ${window.unit}`}
                          {window.used_ratio != null && ` (${Math.round(window.used_ratio * 100)}%)`}
                        </span>
                        {window.resets_at && (
                          <span className={styles.windowDetail}>
                            {t('coworker.accounts.resets_at')}: {new Date(window.resets_at).toLocaleString()}
                          </span>
                        )}
                        {window.partial && <span className={styles.windowDetail}>{t('coworker.accounts.partial')}</span>}
                      </li>
                    ))}
                  </ul>
                )}
              </Card>
            ))}
          </div>
        )}
      </CoworkerResourceView>
    </section>
  );
}
