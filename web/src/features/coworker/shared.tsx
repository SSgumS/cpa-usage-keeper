import type { ReactNode } from 'react';
import { useTranslation } from 'react-i18next';
import { Button } from '../../components/ui/Button';
import { EmptyState } from '../../components/ui/EmptyState';
import { LoadingSpinner } from '../../components/ui/LoadingSpinner';
import type { CoworkerEvent, SyncFreshness } from './coworkerApi';
import type { CoworkerResource } from './useCoworkerResource';
import styles from './Coworker.module.scss';

// Shared freshness banner: real last_success_at is always shown, even before
// the stale threshold; stale and incomplete states are explicit, never hidden.
export function SyncFreshnessBanner({ sync }: { sync?: SyncFreshness }) {
  const { t } = useTranslation();
  if (!sync) return null;
  const lanes = sync.lanes ?? [];
  return (
    <div className={`${styles.syncFreshness} ${sync.stale ? styles.syncFreshnessStale : ''}`} role="status">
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

export function formatCost(event: CoworkerEvent): string {
  // Honest unavailable cost: cost_available=false renders as unavailable,
  // never zero, never estimated.
  if (!event.cost_available || event.cost_micro_usd == null) return '—';
  return `$${(event.cost_micro_usd / 1_000_000).toFixed(6)}`;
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
