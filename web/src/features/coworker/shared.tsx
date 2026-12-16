import type { ReactNode } from 'react';
import { useTranslation } from 'react-i18next';
import { Button } from '../../components/ui/Button';
import { EmptyState } from '../../components/ui/EmptyState';
import { LoadingSpinner } from '../../components/ui/LoadingSpinner';
import type { CostStatus, CoworkerEvent, SyncFreshness } from './coworkerApi';
import type { CoworkerResource } from './useCoworkerResource';
import styles from './Coworker.module.scss';

// Shared freshness banner: real last_success_at is always shown, even before
// the stale threshold; stale and incomplete states are explicit, never hidden.
export function SyncFreshnessBanner({ sync }: { sync?: SyncFreshness }) {
  const { t } = useTranslation();
  if (!sync) return null;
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

export function eventCostStatus(event: Pick<CoworkerEvent, 'cost_status' | 'cost_available'>): CostStatus {
  return event.cost_status ?? (event.cost_available ? 'final' : 'unknown');
}

export function formatCost(event: CoworkerEvent): string {
  const status = eventCostStatus(event);
  if ((status === 'unknown' || status === 'pending') || event.cost_micro_usd == null) return '—';
  if (status === 'final' && !event.cost_available) return '—';
  return `$${(event.cost_micro_usd / 1_000_000).toFixed(6)}`;
}

export function CostValue({ event }: { event: CoworkerEvent }) {
  const { t } = useTranslation();
  const status = eventCostStatus(event);
  if (status === 'provisional') {
    return (
      <span className={styles.costStatus} title={t('coworker.cost.provisional_hint')}>
        {formatCost(event)}
        <span className={styles.costBadge}>{t('coworker.cost.provisional')}</span>
      </span>
    );
  }
  if (status === 'pending') {
    return (
      <span className={styles.costStatus} title={t('coworker.cost.pending_hint')}>
        {t('coworker.cost.pending')}
      </span>
    );
  }
  if (status === 'unknown') {
    return (
      <span className={styles.costStatus} title={t('coworker.cost.unknown_hint')}>
        {t('coworker.cost.unknown')}
      </span>
    );
  }
  return <span>{formatCost(event)}</span>;
}

export function costCounters(counters: {
  cost_provisional_count?: number;
  cost_pending_count?: number;
  cost_unknown_count?: number;
}) {
  const provisional = counters.cost_provisional_count ?? 0;
  const pending = counters.cost_pending_count ?? 0;
  const unknown = Math.max(0, (counters.cost_unknown_count ?? 0) - pending);
  return { provisional, pending, unknown };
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
