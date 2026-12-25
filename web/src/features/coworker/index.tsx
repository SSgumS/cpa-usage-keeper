// CoworkerShell renders the seven coworker pages behind one role-aware toolbar.
// The four usage views and Models are the shared Admin UsagePage in coworker
// mode; My Balance and Connected Accounts stay personal pages (ref: DL-001).
import { useCallback, useEffect, useState, type ReactNode } from 'react';
import { useTranslation } from 'react-i18next';
import { ApiError, appPath, logout } from '../../lib/api';
import { fetchCoworkerStatus, type CoworkerStatusResponse } from '../../lib/coworkerUsageApi';
import { DashboardHeader } from '../../components/dashboard/DashboardHeader';
import { DashboardToolbar } from '../../components/dashboard/DashboardToolbar';
import { PageShell } from '../../components/dashboard/PageShell';
import { UsagePage, type CoworkerUsageTab } from '../../pages/UsagePage';
import { CoworkerBalancePage } from './CoworkerBalancePage';
import { CoworkerConnectedAccountsPage } from './CoworkerAccountsPage';
import { SyncFreshnessBanner } from './shared';
import styles from './Coworker.module.scss';

export const COWORKER_PATHS = [
  '/coworker',
  '/coworker/realtime',
  '/coworker/analysis',
  '/coworker/events',
  '/coworker/models',
  '/coworker/balance',
  '/coworker/accounts',
] as const;
export type CoworkerPath = (typeof COWORKER_PATHS)[number];

export function isCoworkerPath(path: string): path is CoworkerPath {
  return (COWORKER_PATHS as readonly string[]).includes(path);
}

type CoworkerPageId = 'overview' | 'realtime' | 'analysis' | 'events' | 'models' | 'balance' | 'accounts';

const COWORKER_PAGE_PATHS: Record<CoworkerPageId, CoworkerPath> = {
  overview: '/coworker',
  realtime: '/coworker/realtime',
  analysis: '/coworker/analysis',
  events: '/coworker/events',
  models: '/coworker/models',
  balance: '/coworker/balance',
  accounts: '/coworker/accounts',
};

const COWORKER_PAGE_LABEL_KEYS: Record<CoworkerPageId, string> = {
  overview: 'coworker.overview.title',
  realtime: 'coworker.realtime.title',
  analysis: 'coworker.analysis.title',
  events: 'coworker.request_events.title',
  models: 'usage_stats.tab_models',
  balance: 'coworker.balance.title',
  accounts: 'coworker.accounts.title',
};

// Status drives the key label, freshness banner and display timezone; it is re-read on every poll.
const COWORKER_STATUS_POLL_MS = 10_000;

const USAGE_TABS: Partial<Record<CoworkerPageId, CoworkerUsageTab>> = {
  overview: 'overview',
  realtime: 'realtime',
  analysis: 'analysis',
  events: 'events',
  models: 'models',
};

const pageIdForPath = (path: CoworkerPath): CoworkerPageId => {
  for (const [id, candidate] of Object.entries(COWORKER_PAGE_PATHS) as [CoworkerPageId, CoworkerPath][]) {
    if (candidate === path) return id;
  }
  return 'overview';
};

export function CoworkerShell({ path, onNavigate, onAuthRequired }: {
  path: CoworkerPath;
  onNavigate: (path: CoworkerPath) => void;
  onAuthRequired: () => void;
}) {
  const { t } = useTranslation();
  const [loggingOut, setLoggingOut] = useState(false);
  // refreshNonce is bumped by the toolbar refresh button; the active view re-reads once per bump.
  const [refreshNonce, setRefreshNonce] = useState(0);
  const [coworkerStatus, setCoworkerStatus] = useState<CoworkerStatusResponse | null>(null);
  const [statusUnavailable, setStatusUnavailable] = useState(false);
  const activePage = pageIdForPath(path);
  const usageTab = USAGE_TABS[activePage];

  useEffect(() => {
    let controller: AbortController | null = null;
    const load = () => {
      controller?.abort();
      controller = new AbortController();
      const { signal } = controller;
      void fetchCoworkerStatus(signal)
        .then((nextStatus) => {
          if (!signal.aborted) {
            setCoworkerStatus(nextStatus);
            setStatusUnavailable(false);
          }
        })
        .catch((error: unknown) => {
          if (signal.aborted) return;
          if (error instanceof ApiError && error.status === 401) onAuthRequired();
          else setStatusUnavailable(true);
        });
    };
    load();
    const timer = window.setInterval(load, COWORKER_STATUS_POLL_MS);
    return () => {
      window.clearInterval(timer);
      controller?.abort();
    };
  }, [refreshNonce, onAuthRequired]);

  const handleLogout = useCallback(async () => {
    setLoggingOut(true);
    try {
      await logout();
    } finally {
      onAuthRequired();
      setLoggingOut(false);
    }
  }, [onAuthRequired]);

  const handleRefresh = useCallback(() => setRefreshNonce((nonce) => nonce + 1), []);

  const renderToolbar = (filters: ReactNode[]) => (
    <DashboardToolbar
      activeId={activePage}
      items={(Object.keys(COWORKER_PAGE_PATHS) as CoworkerPageId[]).map((page) => ({
        id: page,
        label: t(COWORKER_PAGE_LABEL_KEYS[page]),
        href: appPath(COWORKER_PAGE_PATHS[page]),
      }))}
      onNavigate={(page) => onNavigate(COWORKER_PAGE_PATHS[page])}
      filters={filters}
      onRefresh={handleRefresh}
    />
  );

  return (
    <PageShell
      page="coworker"
      mode="standalone"
      header={<DashboardHeader identity={coworkerStatus?.key_label || t('coworker.identity')} onLogout={() => void handleLogout()} loggingOut={loggingOut} />}
    >
      {usageTab
        ? <UsagePage coworker={{ activeTab: usageTab, refreshNonce, status: coworkerStatus, renderToolbar }} onAuthRequired={onAuthRequired} />
        : renderToolbar([])}
      {!usageTab && (statusUnavailable
        ? <div className={styles.bannerWarn} role="status">{t('coworker.sync_unavailable')}</div>
        : coworkerStatus?.sync && <SyncFreshnessBanner sync={{ ...coworkerStatus.sync, error: undefined }} />)}
      {path === '/coworker/balance' && <CoworkerBalancePage onAuthRequired={onAuthRequired} refreshNonce={refreshNonce} />}
      {path === '/coworker/accounts' && <CoworkerConnectedAccountsPage onAuthRequired={onAuthRequired} refreshNonce={refreshNonce} />}
    </PageShell>
  );
}
