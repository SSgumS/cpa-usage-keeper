import { useEffect, useState, type ReactNode } from 'react';
import { useTranslation } from 'react-i18next';
import { Button } from '../../components/ui/Button';
import { EmptyState } from '../../components/ui/EmptyState';
import { LoadingSpinner } from '../../components/ui/LoadingSpinner';
import type { CoworkerSyncStatus, SyncFreshness } from '../../lib/types';
import type { CoworkerResource } from './useCoworkerResource';
import styles from './Coworker.module.scss';

// Admin status of a coworker install mapped onto the shared banner shape. Tables
// keep their error class only; raw error text never leaves the server.
export function adminSyncFreshness(sync: CoworkerSyncStatus): SyncFreshness {
  return {
    state: sync.state,
    stale: sync.stale,
    source_available: sync.source_available,
    last_attempt_at: sync.last_attempt_at,
    lanes: sync.tables.map((table) => ({ source_table: table.name, last_success_at: table.last_success_at, stale: table.state === 'stale' })),
    error: sync.last_error_class || undefined,
    tables: sync.tables,
    pricing: sync.pricing,
  };
}

// Shared freshness banner: real last_success_at is always shown, even before
// the stale threshold; stale and incomplete states are explicit, never hidden.
export function SyncFreshnessBanner({ sync, detailed = false }: { sync?: SyncFreshness; detailed?: boolean }) {
  const { t } = useTranslation();
  if (!sync) return null;
  if (detailed) return <AdminSyncBanner sync={sync} />;
  const lanes = sync.lanes ?? [];
  const awaiting = sync.state === 'awaiting_first_sync';
  return (
    <div className={`${styles.syncFreshness} ${sync.stale ? styles.syncFreshnessStale : ''}`} role="status">
      {sync.state && (
        <span className={styles.syncFreshnessState}>{t(`coworker.sync.state_${sync.state}`)}</span>
      )}
      {sync.source_available === false && (
        <strong className={styles.syncFreshnessWarning}>{t('coworker.sync.source_unavailable')}</strong>
      )}
      {awaiting && <span className={styles.syncFreshnessLane}>{t('coworker.sync.awaiting_first_sync')}</span>}
      {sync.last_attempt_at ? (
        <span className={styles.syncFreshnessLane}>
          {t('coworker.sync.last_attempt')}: {new Date(sync.last_attempt_at).toLocaleString()}
        </span>
      ) : awaiting ? (
        <span className={styles.syncFreshnessLane}>{t('coworker.sync.last_attempt_none')}</span>
      ) : null}
      {lanes.map((lane) => (
        <span key={lane.source_table} className={styles.syncFreshnessLane}>
          {lane.source_table}: {lane.last_success_at ? new Date(lane.last_success_at).toLocaleString() : t('coworker.sync.never')}
          {lane.stale && <strong> ({t('coworker.sync.stale')})</strong>}
        </span>
      ))}
      {sync.error && <span className={styles.syncFreshnessLane}>{sync.error}</span>}
      {sync.stale && <strong className={styles.syncFreshnessWarning}>{t('coworker.sync.data_stale')}</strong>}
    </div>
  );
}

// Admin variant: one line when healthy; a warning names what failed; the details
// list each copied table, the last attempt, the last error class and the price age.
function AdminSyncBanner({ sync }: { sync: SyncFreshness }) {
  const { t, i18n } = useTranslation();
  const relative = new Intl.RelativeTimeFormat(i18n.language, { numeric: 'auto' });
  // Relative times refresh every 30 s; the clock is never read during render.
  const [now, setNow] = useState(() => Date.now());
  useEffect(() => {
    const timer = window.setInterval(() => setNow(Date.now()), 30_000);
    return () => window.clearInterval(timer);
  }, []);
  const formatAge = (iso: string | null | undefined): string => {
    if (!iso) return '';
    const seconds = Math.max(0, Math.round((now - new Date(iso).getTime()) / 1000));
    if (seconds < 60) return relative.format(-seconds, 'second');
    if (seconds < 3600) return relative.format(-Math.round(seconds / 60), 'minute');
    if (seconds < 86400) return relative.format(-Math.round(seconds / 3600), 'hour');
    return relative.format(-Math.round(seconds / 86400), 'day');
  };
  const tables = sync.tables ?? [];
  const failedTables = tables.filter((table) => table.error_class !== '');
  const newestSuccess = tables.reduce<string | null>((newest, table) => (
    table.last_success_at && (!newest || table.last_success_at > newest) ? table.last_success_at : newest
  ), null);
  const healthy = sync.state === 'fresh' && !sync.stale && sync.source_available !== false && failedTables.length === 0 && newestSuccess !== null;
  const awaiting = sync.state === 'awaiting_first_sync';
  return (
    <div className={`${styles.syncFreshness} ${sync.stale ? styles.syncFreshnessStale : ''}`} role="status">
      {healthy ? (
        <span className={styles.syncFreshnessState}>{t('coworker.sync.admin_synced', { ago: formatAge(newestSuccess) })}</span>
      ) : (
        <>
          {sync.state && <span className={styles.syncFreshnessState}>{t(`coworker.sync.state_${sync.state}`)}</span>}
          {sync.source_available === false && <strong className={styles.syncFreshnessWarning}>{t('coworker.sync.source_unavailable')}</strong>}
          {awaiting && <span className={styles.syncFreshnessLane}>{t('coworker.sync.awaiting_first_sync')}</span>}
          {failedTables.length > 0 && <strong className={styles.syncFreshnessWarning}>{t('coworker.sync.tables_failed', { count: failedTables.length })}</strong>}
          {sync.stale && <strong className={styles.syncFreshnessWarning}>{t('coworker.sync.data_stale')}</strong>}
        </>
      )}
      <details className={styles.syncDetails} data-sync-details>
        <summary>{t('coworker.sync.sync_details')}</summary>
        <span className={styles.syncFreshnessLane}>
          {t('coworker.sync.last_attempt')}: {sync.last_attempt_at ? new Date(sync.last_attempt_at).toLocaleString() : t('coworker.sync.last_attempt_none')}
        </span>
        {sync.error && <span className={styles.syncFreshnessLane}>{t('coworker.sync.last_error')}: {sync.error}</span>}
        {tables.map((table) => (
          <span key={table.name} className={styles.syncFreshnessLane}>
            {table.name}: {table.last_success_at ? new Date(table.last_success_at).toLocaleString() : t('coworker.sync.never')}
            {' · '}{table.state}{table.error_class ? ` · ${table.error_class}` : ''}
          </span>
        ))}
        <span className={styles.syncFreshnessLane}>
          {sync.pricing?.fetched_at ? t('coworker.sync.price_fetched', { ago: formatAge(sync.pricing.fetched_at) }) : t('coworker.sync.price_never')}
          {sync.pricing?.stale && <strong> ({t('coworker.sync.price_stale')})</strong>}
        </span>
      </details>
    </div>
  );
}

export function RemainingMeter({ remaining, limit, showLabel = true, showPercent = true }: { remaining: number | null | undefined; limit: number | null | undefined; showLabel?: boolean; showPercent?: boolean }) {
  const { t } = useTranslation();
  if (remaining == null || limit == null || !Number.isFinite(remaining) || !Number.isFinite(limit) || limit <= 0) return null;
  const rawPercent = remaining / limit * 100;
  if (!Number.isFinite(rawPercent)) return null;
  const percent = Math.max(0, Math.min(100, rawPercent));
  let text = `${Number(percent.toFixed(2))}%`;
  if (percent > 0 && percent < 0.01) text = '<0.01%';
  if (percent < 100 && percent > 99.99) text = '>99.99%';
  return (
    <div className={styles.remainingMeter}>
      {showPercent && <span>{showLabel ? `${t('coworker.remaining_percent')}: ${text}` : `${text} ${t('coworker.left')}`}</span>}
      <div className={styles.remainingTrack} aria-hidden="true"><div className={styles.remainingFill} style={{ width: `${percent}%` }} /></div>
    </div>
  );
}

export function SnapshotTime({ value, page }: { value?: string | null; page: 'balance' | 'accounts' }) {
  const { t, i18n } = useTranslation();
  if (!value || !Number.isFinite(Date.parse(value))) return null;
  return <p className={styles.snapshotTime}>{t(`coworker.${page}.updated_at`)}: {new Date(value).toLocaleString(i18n?.resolvedLanguage || i18n?.language)}</p>;
}

export function formatMicroUsd(microUsd: number, digits = 4): string {
  return `$${(microUsd / 1_000_000).toFixed(digits)}`;
}

// Shared page-state gate: initial load spinner, error with retry, empty copy,
// then the real content. Every coworker page routes through this so a blank
// section is never the failure mode.
export function CoworkerResourceView<T>({
  resource,
  isEmpty,
  emptyTitle,
  children,
}: {
  resource: CoworkerResource<T>;
  isEmpty: (data: T) => boolean;
  emptyTitle: string;
  children: (data: T) => ReactNode;
}) {
  const { t } = useTranslation();
  if (resource.initialLoading && !resource.data) {
    return (
      <div className={styles.stateBox} aria-busy="true">
        <LoadingSpinner size={24} />
        <span className={styles.stateText}>{t('common.loading')}</span>
      </div>
    );
  }
  if (resource.error && !resource.data) {
    return (
      <div className={styles.errorBox} role="alert">
        <span>{t('coworker.load_failed')}</span>
        <Button variant="secondary" size="sm" onClick={resource.refresh}>{t('common.retry')}</Button>
      </div>
    );
  }
  if (!resource.data) return null;
  if (isEmpty(resource.data)) {
    return <EmptyState title={emptyTitle} />;
  }
  return (
    <>
      {resource.error && (
        <div className={styles.errorBox} role="alert">
          <span>{t('coworker.refresh_failed')}</span>
          <Button variant="secondary" size="sm" onClick={resource.refresh}>{t('common.retry')}</Button>
        </div>
      )}
      {children(resource.data)}
    </>
  );
}
