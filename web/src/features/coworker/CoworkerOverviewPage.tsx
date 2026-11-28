import { useEffect, useState } from 'react';
import { useTranslation } from 'react-i18next';
import { coworkerApi, startPolling, type CoworkerOverview, type CoworkerEvent, type SyncFreshness, type PersonalQuota, type ConnectedAccountsResponse } from './coworkerApi';
import { SyncFreshnessBanner, formatCost } from './CoworkerRequestEventsPage';

// All coworker pages share the same freshness and incomplete conventions:
// real last_success_at always visible, stale and incomplete states explicit,
// polling-only refresh.
// (ref: DL-001)
export function CoworkerOverviewPage({ onAuthRequired }: { onAuthRequired: () => void }) {
  const { t } = useTranslation();
  const [data, setData] = useState<CoworkerOverview | null>(null);

  useEffect(() => startPolling(() => {
    coworkerApi.overview()
      .then(setData)
      .catch((error) => { if (error?.status === 401) onAuthRequired(); });
  }, 30000), [onAuthRequired]);

  return (
    <section className="coworker-page coworker-overview">
      <h1>{t('coworker.overview.title')}</h1>
      <SyncFreshnessBanner sync={data?.sync} />
      {data && (
        <div className="stat-grid">
          <StatCard label={t('coworker.overview.requests')} value={String(data.summary.requests)} />
          <StatCard label={t('coworker.overview.tokens')} value={data.summary.total_tokens.toLocaleString()} />
          <StatCard label={t('coworker.overview.cost')} value={`$${(data.summary.cost_micro_usd / 1_000_000).toFixed(4)}`} />
          <StatCard label={t('coworker.overview.failed')} value={String(data.summary.failed)} />
        </div>
      )}
    </section>
  );
}

function StatCard({ label, value }: { label: string; value: string }) {
  return (
    <div className="stat-card">
      <div className="stat-card__value">{value}</div>
      <div className="stat-card__label">{label}</div>
    </div>
  );
}

export function CoworkerRealtimePage({ onAuthRequired }: { onAuthRequired: () => void }) {
  const { t } = useTranslation();
  const [items, setItems] = useState<CoworkerEvent[]>([]);
  const [sync, setSync] = useState<SyncFreshness | undefined>();

  // Polling only: the server exposes no SSE or WebSocket for coworkers.
  useEffect(() => startPolling(() => {
    coworkerApi.realtime()
      .then((data) => { setItems(data.items); setSync(data.sync); })
      .catch((error) => { if (error?.status === 401) onAuthRequired(); });
  }, 10000), [onAuthRequired]);

  return (
    <section className="coworker-page coworker-realtime">
      <h1>{t('coworker.realtime.title')}</h1>
      <SyncFreshnessBanner sync={sync} />
      <ul className="realtime-feed">
        {items.map((event) => (
          <li key={event.id} className={event.failed ? 'event--failed' : undefined}>
            <time>{new Date(event.timestamp).toLocaleTimeString()}</time>
            <span>{event.model}</span>
            <span>{event.total_tokens} tok</span>
            <span>{formatCost(event)}</span>
            <span>{event.latency_ms} ms</span>
          </li>
        ))}
      </ul>
    </section>
  );
}

export function CoworkerAnalysisPage({ onAuthRequired }: { onAuthRequired: () => void }) {
  const { t } = useTranslation();
  const [rows, setRows] = useState<{ model: string; requests: number; total_tokens: number; cost_micro_usd: number }[]>([]);
  const [sync, setSync] = useState<SyncFreshness | undefined>();

  useEffect(() => startPolling(() => {
    coworkerApi.analysis()
      .then((data) => { setRows(data.by_model); setSync(data.sync); })
      .catch((error) => { if (error?.status === 401) onAuthRequired(); });
  }, 30000), [onAuthRequired]);

  return (
    <section className="coworker-page coworker-analysis">
      <h1>{t('coworker.analysis.title')}</h1>
      <SyncFreshnessBanner sync={sync} />
      <table>
        <thead>
          <tr><th>{t('coworker.event.model')}</th><th>{t('coworker.overview.requests')}</th><th>{t('coworker.overview.tokens')}</th><th>{t('coworker.overview.cost')}</th></tr>
        </thead>
        <tbody>
          {rows.map((row) => (
            <tr key={row.model}>
              <td>{row.model}</td>
              <td>{row.requests}</td>
              <td>{row.total_tokens.toLocaleString()}</td>
              <td>${(row.cost_micro_usd / 1_000_000).toFixed(4)}</td>
            </tr>
          ))}
        </tbody>
      </table>
    </section>
  );
}

// Balance page: zero means unlimited, null means unknown — the two states
// render distinctly because collapsing them would lie about the key's limits.
export function CoworkerBalancePage({ onAuthRequired }: { onAuthRequired: () => void }) {
  const { t } = useTranslation();
  const [quota, setQuota] = useState<PersonalQuota | null>(null);
  const [unavailable, setUnavailable] = useState(false);

  useEffect(() => startPolling(() => {
    coworkerApi.quota()
      .then((data) => { setQuota(data); setUnavailable(false); })
      .catch((error) => {
        if (error?.status === 401) onAuthRequired();
        else if (error?.status === 503) setUnavailable(true);
      });
  }, 30000), [onAuthRequired]);

  const renderLimit = (microUSD: number | null) => {
    if (microUSD === null) return t('coworker.balance.unknown');
    if (microUSD === 0) return t('coworker.balance.unlimited');
    return `$${(microUSD / 1_000_000).toFixed(2)}`;
  };

  return (
    <section className="coworker-page coworker-balance">
      <h1>{t('coworker.balance.title')}</h1>
      {unavailable && <div className="banner banner--warn">{t('coworker.balance.unavailable')}</div>}
      {quota && (
        <dl className="quota-grid">
          <dt>{t('coworker.balance.quota')}</dt><dd>{renderLimit(quota.quota_micro_usd)}</dd>
          <dt>{t('coworker.balance.daily')}</dt><dd>{renderLimit(quota.daily_quota_micro_usd)}</dd>
          <dt>{t('coworker.balance.weekly')}</dt><dd>{renderLimit(quota.weekly_quota_micro_usd)}</dd>
          <dt>{t('coworker.balance.monthly')}</dt><dd>{renderLimit(quota.monthly_quota_micro_usd)}</dd>
          <dt>{t('coworker.balance.spent')}</dt><dd>${(quota.settled_spend_micro_usd / 1_000_000).toFixed(4)}</dd>
          <dt>{t('coworker.balance.held')}</dt><dd>${(quota.held_amount_micro_usd / 1_000_000).toFixed(4)}</dd>
          <dt>{t('coworker.balance.remaining')}</dt><dd>{renderLimit(quota.remaining_micro_usd)}</dd>
          <dt>{t('coworker.balance.concurrency')}</dt><dd>{quota.max_concurrent_requests}</dd>
          <dt>{t('coworker.balance.models')}</dt><dd>{quota.allowed_models.join(', ') || t('coworker.balance.all_models')}</dd>
        </dl>
      )}
    </section>
  );
}

// Connected accounts: pseudonyms only. Incomplete and stale states are
// first-class UI, because a silently truncated pool view would misrepresent
// capacity.
// (ref: DL-007)
export function CoworkerConnectedAccountsPage({ onAuthRequired }: { onAuthRequired: () => void }) {
  const { t } = useTranslation();
  const [data, setData] = useState<ConnectedAccountsResponse | null>(null);

  useEffect(() => startPolling(() => {
    coworkerApi.connectedAccounts()
      .then(setData)
      .catch((error) => { if (error?.status === 401) onAuthRequired(); });
  }, 60000), [onAuthRequired]);

  return (
    <section className="coworker-page coworker-connected-accounts">
      <h1>{t('coworker.accounts.title')}</h1>
      {data?.incomplete && <div className="banner banner--warn">{t('coworker.accounts.incomplete')}</div>}
      {data?.stale && <div className="banner banner--warn">{t('coworker.accounts.stale')}</div>}
      <div className="account-grid">
        {(data?.items ?? []).map((account) => (
          <div key={account.pseudonym} className="account-card">
            <h2>{account.pseudonym}</h2>
            <p>{account.provider} · {account.status}{account.plan ? ` · ${account.plan}` : ''}</p>
            <ul>
              {account.windows.map((window) => (
                <li key={window.id}>
                  {window.label}: {window.remaining != null ? `${window.remaining} ${window.unit}` : t('coworker.balance.unknown')}
                  {window.used_ratio != null && ` (${Math.round(window.used_ratio * 100)}%)`}
                  {window.partial && ` ${t('coworker.accounts.partial')}`}
                </li>
              ))}
            </ul>
          </div>
        ))}
      </div>
    </section>
  );
}
