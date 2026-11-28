// CoworkerShell renders the six coworker pages behind role-aware navigation.
// The coworker surface is additive inside the forked keeper: one binary serves
// admin and coworker roles (ref: DL-001).
import { useTranslation } from 'react-i18next';
import { CoworkerOverviewPage, CoworkerRealtimePage, CoworkerAnalysisPage, CoworkerBalancePage, CoworkerConnectedAccountsPage } from './CoworkerOverviewPage';
import { CoworkerRequestEventsPage } from './CoworkerRequestEventsPage';

export const COWORKER_PATHS = ['/coworker', '/coworker/realtime', '/coworker/analysis', '/coworker/events', '/coworker/balance', '/coworker/accounts'] as const;
export type CoworkerPath = (typeof COWORKER_PATHS)[number];

export function isCoworkerPath(path: string): path is CoworkerPath {
  return (COWORKER_PATHS as readonly string[]).includes(path);
}

const NAV_ITEMS: { path: CoworkerPath; labelKey: string }[] = [
  { path: '/coworker', labelKey: 'coworker.overview.title' },
  { path: '/coworker/realtime', labelKey: 'coworker.realtime.title' },
  { path: '/coworker/analysis', labelKey: 'coworker.analysis.title' },
  { path: '/coworker/events', labelKey: 'coworker.request_events.title' },
  { path: '/coworker/balance', labelKey: 'coworker.balance.title' },
  { path: '/coworker/accounts', labelKey: 'coworker.accounts.title' },
];

export function CoworkerShell({ path, onNavigate, onAuthRequired }: {
  path: CoworkerPath;
  onNavigate: (path: CoworkerPath) => void;
  onAuthRequired: () => void;
}) {
  const { t } = useTranslation();
  return (
    <div className="coworker-shell">
      <nav className="coworker-nav">
        {NAV_ITEMS.map((item) => (
          <button key={item.path} className={item.path === path ? 'active' : undefined} onClick={() => onNavigate(item.path)}>
            {t(item.labelKey)}
          </button>
        ))}
      </nav>
      {path === '/coworker' && <CoworkerOverviewPage onAuthRequired={onAuthRequired} />}
      {path === '/coworker/realtime' && <CoworkerRealtimePage onAuthRequired={onAuthRequired} />}
      {path === '/coworker/analysis' && <CoworkerAnalysisPage onAuthRequired={onAuthRequired} />}
      {path === '/coworker/events' && <CoworkerRequestEventsPage onAuthRequired={onAuthRequired} />}
      {path === '/coworker/balance' && <CoworkerBalancePage onAuthRequired={onAuthRequired} />}
      {path === '/coworker/accounts' && <CoworkerConnectedAccountsPage onAuthRequired={onAuthRequired} />}
    </div>
  );
}
