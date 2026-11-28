// CoworkerShell renders the six coworker pages behind role-aware navigation.
// The coworker surface is additive inside the forked keeper: one binary serves
// admin and coworker roles (ref: DL-001).
import { useCallback, useState } from 'react';
import { useTranslation } from 'react-i18next';
import { appPath, logout } from '../../lib/api';
import { DashboardHeader } from '../../components/dashboard/DashboardHeader';
import { DashboardToolbar } from '../../components/dashboard/DashboardToolbar';
import shellStyles from '../key-viewer/KeyViewerShell.module.scss';
import { CoworkerOverviewPage, CoworkerRealtimePage, CoworkerAnalysisPage, CoworkerBalancePage, CoworkerConnectedAccountsPage } from './CoworkerOverviewPage';
import { CoworkerRequestEventsPage } from './CoworkerRequestEventsPage';

export const COWORKER_PATHS = ['/coworker', '/coworker/realtime', '/coworker/analysis', '/coworker/events', '/coworker/balance', '/coworker/accounts'] as const;
export type CoworkerPath = (typeof COWORKER_PATHS)[number];

export function isCoworkerPath(path: string): path is CoworkerPath {
  return (COWORKER_PATHS as readonly string[]).includes(path);
}

type CoworkerPageId = 'overview' | 'realtime' | 'analysis' | 'events' | 'balance' | 'accounts';

const COWORKER_PAGE_PATHS: Record<CoworkerPageId, CoworkerPath> = {
  overview: '/coworker',
  realtime: '/coworker/realtime',
  analysis: '/coworker/analysis',
  events: '/coworker/events',
  balance: '/coworker/balance',
  accounts: '/coworker/accounts',
};

const COWORKER_PAGE_LABEL_KEYS: Record<CoworkerPageId, string> = {
  overview: 'coworker.overview.title',
  realtime: 'coworker.realtime.title',
  analysis: 'coworker.analysis.title',
  events: 'coworker.request_events.title',
  balance: 'coworker.balance.title',
  accounts: 'coworker.accounts.title',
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
  // refreshNonce is bumped by the toolbar refresh button; each page includes
  // it in its polling dependencies, so a manual refresh refetches immediately.
  const [refreshNonce, setRefreshNonce] = useState(0);
  const activePage = pageIdForPath(path);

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

  return (
    <div className={shellStyles.pageShell} data-keeper-page="coworker">
      <div className={shellStyles.pageFrame}>
        <DashboardHeader identity={t('coworker.identity')} onLogout={() => void handleLogout()} loggingOut={loggingOut} />

        <main className={shellStyles.contentColumn}>
          <div className={shellStyles.container}>
            <DashboardToolbar
              activeId={activePage}
              items={(Object.keys(COWORKER_PAGE_PATHS) as CoworkerPageId[]).map((page) => ({
                id: page,
                label: t(COWORKER_PAGE_LABEL_KEYS[page]),
                href: appPath(COWORKER_PAGE_PATHS[page]),
              }))}
              onNavigate={(page) => onNavigate(COWORKER_PAGE_PATHS[page])}
              onRefresh={handleRefresh}
            />

            {path === '/coworker' && <CoworkerOverviewPage onAuthRequired={onAuthRequired} refreshNonce={refreshNonce} />}
            {path === '/coworker/realtime' && <CoworkerRealtimePage onAuthRequired={onAuthRequired} refreshNonce={refreshNonce} />}
            {path === '/coworker/analysis' && <CoworkerAnalysisPage onAuthRequired={onAuthRequired} refreshNonce={refreshNonce} />}
            {path === '/coworker/events' && <CoworkerRequestEventsPage onAuthRequired={onAuthRequired} refreshNonce={refreshNonce} />}
            {path === '/coworker/balance' && <CoworkerBalancePage onAuthRequired={onAuthRequired} refreshNonce={refreshNonce} />}
            {path === '/coworker/accounts' && <CoworkerConnectedAccountsPage onAuthRequired={onAuthRequired} refreshNonce={refreshNonce} />}
          </div>
        </main>
      </div>
    </div>
  );
}
