import { useId, useState } from 'react';
import { useTranslation } from 'react-i18next';
import { Card } from '../../components/ui/Card';
import { EmptyState } from '../../components/ui/EmptyState';
import { coworkerApi, type ConnectedAccount, type ConnectedAccountsResponse, type RoutingAlias } from './coworkerApi';
import {
  accountKind,
  accountStatusKey,
  buildBackendColorSlots,
  buildRoutingChart,
  buildRoutingTiers,
  groupAccountsByKind,
  normalizeModels,
  routingFlags,
  type AccountKindKey,
  type AccountStatusKey,
  type BackendColorSlots,
  type RoutingBackendView,
  type RoutingChartModel,
  type RoutingFlag,
  type RoutingTierView,
} from './accountsRouting';
import { useCoworkerResource } from './useCoworkerResource';
import { CoworkerResourceView, RemainingMeter, SnapshotTime } from './shared';
import styles from './Coworker.module.scss';
import accountStyles from './CoworkerAccountsPage.module.scss';

interface CoworkerPageProps {
  onAuthRequired: () => void;
  refreshNonce: number;
}

const RING_RADIUS = 46;
const RING_STROKE = 12;
const RING_CIRCUMFERENCE = 2 * Math.PI * RING_RADIUS;
// Gap between adjacent slices, in viewBox units, so boundaries stay visible.
const SLICE_GAP = 2.5;
const MODEL_PREVIEW_COUNT = 4;
const OTHER_KEY = 'other';
const DIMMED_OPACITY = 0.35;

const TIER_LABEL_KEYS: Record<RoutingAlias, string> = {
  low: 'coworker.accounts.routing_tier_low',
  med: 'coworker.accounts.routing_tier_med',
  high: 'coworker.accounts.routing_tier_high',
  xhigh: 'coworker.accounts.routing_tier_xhigh',
};

// Markers are decorative; the tier name carries the meaning for assistive tech.
const TIER_MARKERS: Record<RoutingAlias, string> = { low: '⬜', med: '🟦', high: '🟧', xhigh: '🟥' };

const KIND_LABEL_KEYS: Record<AccountKindKey, string> = {
  auth: 'coworker.accounts.kind_auth',
  ai_provider: 'coworker.accounts.kind_ai_provider',
  unknown: 'coworker.accounts.kind_unknown',
};

const STATUS_LABEL_KEYS: Record<AccountStatusKey, string> = {
  fresh: 'coworker.accounts.status_fresh',
  stale: 'coworker.accounts.status_stale',
  idle: 'coworker.accounts.status_idle',
  unavailable: 'coworker.accounts.status_unavailable',
  active: 'coworker.accounts.status_active',
  disabled: 'coworker.accounts.status_disabled',
  error: 'coworker.accounts.status_error',
  pending: 'coworker.accounts.status_pending',
  refreshing: 'coworker.accounts.status_refreshing',
  unknown: 'coworker.accounts.status_unknown',
  other: 'coworker.accounts.status_other',
};

const FLAG_LABEL_KEYS: Record<RoutingFlag, string> = {
  cm_not_native: 'coworker.accounts.flag_cm_not_native',
  cpa_not_weighted: 'coworker.accounts.flag_cpa_not_weighted',
  cm_unknown: 'coworker.accounts.flag_cm_unknown',
  cpa_unknown: 'coworker.accounts.flag_cpa_unknown',
};

const percentText = (share: number) => {
  const percent = share * 100;
  if (percent > 0 && percent < 0.01) return '<0.01%';
  if (percent < 100 && percent > 99.99) return '>99.99%';
  return `${Number(percent.toFixed(2))}%`;
};

// Pseudonyms and provider identifiers are the only account labels rendered.
export function CoworkerConnectedAccountsPage({ onAuthRequired, refreshNonce }: CoworkerPageProps) {
  const { t } = useTranslation();
  const resource = useCoworkerResource(
    (signal) => coworkerApi.connectedAccounts(signal),
    { intervalMs: 60000, refreshNonce, onAuthRequired },
  );

  return (
    <section className={styles.pageSection}>
      <h1 className={styles.pageTitle}>{t('coworker.accounts.title')}</h1>
      <ConnectedAccountsBanners data={resource.data} />
      <CoworkerResourceView
        resource={resource}
        isEmpty={() => false}
        emptyTitle={t('coworker.accounts.empty')}
      >
        {(data) => <><SnapshotTime value={data.fetched_at} page="accounts" /><ConnectedAccountsContent data={data} /></>}
      </CoworkerResourceView>
    </section>
  );
}

export function ConnectedAccountsBanners({ data }: { data: ConnectedAccountsResponse | null | undefined }) {
  const { t } = useTranslation();
  if (!data) return null;
  return (
    <>
      {data.incomplete && <div className={styles.bannerWarn} role="status">{t('coworker.accounts.incomplete')}</div>}
      {data.stale && <div className={styles.bannerWarn} role="status">{t('coworker.accounts.stale')}</div>}
      {data.inventory_incomplete === true && (
        <div className={styles.bannerWarn} role="status">{t('coworker.accounts.inventory_incomplete')}</div>
      )}
      {data.quotas_incomplete === true && (
        <div className={styles.bannerWarn} role="status">{t('coworker.accounts.quotas_incomplete')}</div>
      )}
    </>
  );
}

export function ConnectedAccountsContent({ data }: { data: ConnectedAccountsResponse }) {
  const { t } = useTranslation();
  const headingId = useId();
  const tierViews = buildRoutingTiers(data.tiers);
  const colorSlots = buildBackendColorSlots(tierViews);
  const flags = routingFlags(data);

  return (
    <>
      <section className={accountStyles.routingSection} aria-labelledby={headingId}>
        <h2 id={headingId} className={styles.sectionHeading}>{t('coworker.accounts.routing_title')}</h2>
        <p className={accountStyles.routingHint}>{t('coworker.accounts.routing_note')}</p>
        {flags.length > 0 && (
          <ul className={accountStyles.flagList}>
            {flags.map((flag) => <li key={flag}>{t(FLAG_LABEL_KEYS[flag])}</li>)}
          </ul>
        )}
        <div className={accountStyles.routingGrid}>
          {tierViews.map((tier) => <RoutingTierPanel key={tier.alias} tier={tier} colorSlots={colorSlots} />)}
        </div>
      </section>
      <AccountGroups items={data.items} />
    </>
  );
}

export function RoutingTierPanel({ tier, colorSlots }: { tier: RoutingTierView; colorSlots: BackendColorSlots }) {
  const { t } = useTranslation();
  const titleId = useId();
  const [activeKey, setActiveKey] = useState<string | null>(null);
  const tierLabel = t(TIER_LABEL_KEYS[tier.alias]);
  const candidate = tier.primary.length > 0 ? buildRoutingChart(tier.primary, colorSlots) : null;
  const inconsistent = candidate !== null && Math.abs(candidate.total - 1) > 1e-9;
  const chart = inconsistent ? null : candidate;

  return (
    <section className={accountStyles.routingPanel} aria-labelledby={titleId}>
      <h3 id={titleId} className={accountStyles.routingPanelTitle}>
        <span aria-hidden="true">{TIER_MARKERS[tier.alias]}</span> {tierLabel}
      </h3>
      <div className={accountStyles.routingBody}>
        <RoutingDonut tierLabel={tierLabel} chart={chart} activeKey={activeKey} onActiveChange={setActiveKey} />
        {chart ? (
          <RoutingLegend chart={chart} activeKey={activeKey} onActiveChange={setActiveKey} />
        ) : (
          <p className={accountStyles.routingEmptyText}>{t(inconsistent ? 'coworker.accounts.routing_inconsistent' : 'coworker.accounts.routing_no_data')}</p>
        )}
      </div>
      {tier.invalidCount > 0 && (
        <p className={accountStyles.routingNote}>
          {t('coworker.accounts.routing_invalid_share', { count: tier.invalidCount })}
        </p>
      )}
      {tier.standby.length > 0 && <RoutingStandby backends={tier.standby} />}
    </section>
  );
}

function backendName(view: RoutingBackendView, unresolvedLabel: string) {
  return `${view.provider} · ${view.model || unresolvedLabel}`;
}

interface RingSegment {
  key: string;
  label: string;
  slot: number | null;
  length: number;
  offset: number;
  share: number;
}

function layoutRing(chart: RoutingChartModel, unresolvedLabel: string, otherLabel: string): RingSegment[] {
  const denominator = Math.max(1, chart.total);
  const parts: Array<Omit<RingSegment, 'length' | 'offset'>> = chart.slices.map(({ view, slot }) => ({
    key: view.key,
    label: backendName(view, unresolvedLabel),
    slot,
    share: view.share,
  }));
  if (chart.other.length > 0) {
    parts.push({ key: OTHER_KEY, label: otherLabel, slot: null, share: chart.otherShare });
  }
  // A gap centered on each boundary separates adjacent slices; a single slice
  // is drawn whole.
  const segments: RingSegment[] = [];
  let cursor = 0;
  for (const part of parts) {
    const span = (part.share / denominator) * RING_CIRCUMFERENCE;
    const gap = parts.length > 1 ? Math.min(SLICE_GAP, span * 0.1) : 0;
    const length = Math.max(0, span - gap);
    if (length > 0) segments.push({ ...part, length, offset: cursor + gap / 2 });
    cursor += span;
  }
  return segments;
}

function RoutingDonut({
  tierLabel,
  chart,
  activeKey,
  onActiveChange,
}: {
  tierLabel: string;
  chart: RoutingChartModel | null;
  activeKey: string | null;
  onActiveChange: (key: string | null) => void;
}) {
  const { t } = useTranslation();
  const unresolvedLabel = t('coworker.accounts.routing_unresolved_model');
  const otherLabel = chart ? t('coworker.accounts.routing_other', { count: chart.other.length }) : '';

  if (!chart) {
    return (
      <svg viewBox="0 0 120 120" className={accountStyles.routingChart} aria-hidden="true" focusable="false">
        <circle cx="60" cy="60" r={RING_RADIUS} fill="none" className={accountStyles.ringTrack} strokeWidth={RING_STROKE} />
        <text x="60" y="66" textAnchor="middle" className={accountStyles.chartValue}>—</text>
      </svg>
    );
  }

  const segments = layoutRing(chart, unresolvedLabel, otherLabel);
  const activeSegment = segments.find((segment) => segment.key === activeKey);
  const centerValue = activeSegment ? percentText(activeSegment.share) : String(chart.count);
  const centerCaption = activeSegment
    ? t('coworker.accounts.routing_center_selected')
    : t('coworker.accounts.routing_center_backends');
  const ariaDetails = segments
    .map((segment) => `${segment.label} ${percentText(segment.share)}`)
    .join(', ');

  return (
    <svg
      viewBox="0 0 120 120"
      className={accountStyles.routingChart}
      role="img"
      aria-label={`${t('coworker.accounts.routing_chart_aria', { tier: tierLabel, details: ariaDetails })}. ${t('coworker.accounts.routing_center_backends')}: ${chart.count}`}
      focusable="false"
    >
      <circle cx="60" cy="60" r={RING_RADIUS} fill="none" className={accountStyles.ringTrack} strokeWidth={RING_STROKE} />
      <g transform="rotate(-90 60 60)">
        {segments.map((segment) => (
          <circle
            key={segment.key}
            cx="60"
            cy="60"
            r={RING_RADIUS}
            fill="none"
            strokeWidth={RING_STROKE}
            strokeDasharray={`${segment.length} ${RING_CIRCUMFERENCE}`}
            strokeDashoffset={-segment.offset}
            style={{ stroke: segment.slot ? `var(--routing-slot-${segment.slot})` : 'var(--routing-other)' }}
            opacity={activeKey && activeKey !== segment.key ? DIMMED_OPACITY : 1}
            onMouseEnter={() => onActiveChange(segment.key)}
            onMouseLeave={() => onActiveChange(null)}
          >
            <title>{`${segment.label} ${percentText(segment.share)}`}</title>
          </circle>
        ))}
      </g>
      <text x="60" y="58" textAnchor="middle" className={accountStyles.chartValue}>{centerValue}</text>
      <text x="60" y="74" textAnchor="middle" className={accountStyles.chartCaption}>{centerCaption}</text>
    </svg>
  );
}

function RoutingLegend({
  chart,
  activeKey,
  onActiveChange,
}: {
  chart: RoutingChartModel;
  activeKey: string | null;
  onActiveChange: (key: string | null) => void;
}) {
  const { t } = useTranslation();
  const unresolvedLabel = t('coworker.accounts.routing_unresolved_model');
  const hasOther = chart.other.length > 0;

  return (
    <ul className={accountStyles.legend}>
      {chart.slices.map(({ view, slot }) => (
        <li
          key={view.key}
          tabIndex={0}
          className={accountStyles.legendItem}
          data-active={activeKey === view.key}
          title={backendName(view, unresolvedLabel)}
          onFocus={() => onActiveChange(view.key)}
          onBlur={() => onActiveChange(null)}
          onMouseEnter={() => onActiveChange(view.key)}
          onMouseLeave={() => onActiveChange(null)}
        >
          <span
            className={accountStyles.swatch}
            style={{ background: slot ? `var(--routing-slot-${slot})` : 'var(--routing-other)' }}
            aria-hidden="true"
          />
          <span className={accountStyles.legendName}>{backendName(view, unresolvedLabel)}</span>
          <span className={accountStyles.legendPercent}>{percentText(view.share)}</span>
        </li>
      ))}
      {hasOther && (
        <li
          className={accountStyles.legendItem}
          data-active={activeKey === OTHER_KEY}
          onMouseEnter={() => onActiveChange(OTHER_KEY)}
          onMouseLeave={() => onActiveChange(null)}
        >
          <details className={accountStyles.otherGroup}>
            <summary className={accountStyles.otherSummary}>
              <span className={accountStyles.swatch} style={{ background: 'var(--routing-other)' }} aria-hidden="true" />
              <span className={accountStyles.legendName}>
                {t('coworker.accounts.routing_other', { count: chart.other.length })}
              </span>
              <span className={accountStyles.legendPercent}>{percentText(chart.otherShare)}</span>
            </summary>
            <ul className={accountStyles.otherList}>
              {chart.other.map((view) => (
                <li key={view.key} title={backendName(view, unresolvedLabel)} className={accountStyles.otherItem}>
                  <span className={accountStyles.legendName}>{backendName(view, unresolvedLabel)}</span>
                  <span className={accountStyles.legendPercent}>{percentText(view.share)}</span>
                </li>
              ))}
            </ul>
          </details>
        </li>
      )}
    </ul>
  );
}

function RoutingStandby({ backends }: { backends: RoutingBackendView[] }) {
  const { t } = useTranslation();
  const unresolvedLabel = t('coworker.accounts.routing_unresolved_model');
  return (
    <div className={accountStyles.standby}>
      <p className={accountStyles.standbyTitle}>{t('coworker.accounts.routing_standby')}</p>
      <ul className={accountStyles.legend}>
        {backends.map((view) => (
          <li key={view.key} className={accountStyles.legendItem} title={backendName(view, unresolvedLabel)}>
            <span className={accountStyles.legendName}>{backendName(view, unresolvedLabel)}</span>
            <span className={accountStyles.legendPercent}>{percentText(view.share)}</span>
          </li>
        ))}
      </ul>
    </div>
  );
}

function AccountGroups({ items }: { items: ConnectedAccount[] }) {
  const { t } = useTranslation();
  if (items.length === 0) {
    return <EmptyState title={t('coworker.accounts.empty')} />;
  }
  return (
    <>
      {groupAccountsByKind(items).map((group) => (
        <AccountGroupSection key={group.kind} kind={group.kind} items={group.items} />
      ))}
    </>
  );
}

function AccountGroupSection({ kind, items }: { kind: AccountKindKey; items: ConnectedAccount[] }) {
  const { t } = useTranslation();
  const headingId = useId();
  return (
    <section className={accountStyles.accountGroup} aria-labelledby={headingId}>
      <h2 id={headingId} className={styles.sectionHeading}>
        {t(KIND_LABEL_KEYS[kind])} <span className={accountStyles.groupCount}>{items.length}</span>
      </h2>
      <div className={styles.accountGrid}>
        {items.map((item, index) => (
          <ConnectedAccountCard key={`${index}-${item.pseudonym}`} account={item} />
        ))}
      </div>
    </section>
  );
}

function ConnectedAccountCard({ account }: { account: ConnectedAccount }) {
  const { t } = useTranslation();
  const kindKey = accountKind(account.kind);
  const statusKey = accountStatusKey(account.status);
  return (
    <Card title={account.pseudonym} className={accountStyles.accountCard}>
      <div className={accountStyles.badgeRow}>
        <span className={accountStyles.badge}>{t(KIND_LABEL_KEYS[kindKey])}</span>
        <span className={accountStyles.badge} data-status={statusKey}>{t(STATUS_LABEL_KEYS[statusKey])}</span>
        {account.disabled === true && statusKey !== 'disabled' && (
          <span className={`${accountStyles.badge} ${accountStyles.badgeDisabled}`}>{t('coworker.accounts.disabled')}</span>
        )}
      </div>
      <p className={styles.accountMeta}>
        {account.provider}{account.plan ? ` · ${account.plan}` : ''}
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
          {account.windows.map((window) => <AccountWindow key={window.id} window={window} />)}
        </ul>
      )}
      <AccountModels models={normalizeModels(account.models)} />
    </Card>
  );
}

type QuotaWindow = ConnectedAccount['windows'][number];

function windowCapacity(window: QuotaWindow): { ratio?: number; inconsistent: boolean } {
  const { remaining, used, limit, used_ratio: usedRatio } = window;
  const valid = (value: number) => Number.isFinite(value) && value >= 0;
  const values = [remaining, used, limit, usedRatio];
  if (values.some((value) => value != null && !valid(value))) return { inconsistent: true };
  if (limit != null && (limit === 0 || (window.unit === 'percentage' && limit > 100))) return { inconsistent: true };
  if (usedRatio != null && usedRatio > 1) return { inconsistent: true };
  const denominator = limit ?? (window.unit === 'percentage' ? 100 : undefined);
  if (denominator !== undefined && ((remaining != null && remaining > denominator) || (used != null && used > denominator))) {
    return { inconsistent: true };
  }
  const ratios: number[] = [];
  if (denominator !== undefined && remaining != null) ratios.push(remaining / denominator);
  if (denominator !== undefined && used != null) ratios.push(1 - used / denominator);
  if (usedRatio != null) ratios.push(1 - usedRatio);
  if (ratios.some((ratio) => Math.abs(ratio - ratios[0]) > 0.000001)) return { inconsistent: true };
  return { ratio: ratios[0], inconsistent: false };
}

function AccountWindow({ window }: { window: QuotaWindow }) {
  const { t } = useTranslation();
  const { remaining, limit, used } = window;
  const { ratio, inconsistent } = windowCapacity(window);
  const valid = (value: number | undefined): value is number => value != null && Number.isFinite(value) && value >= 0;
  const format = (value: number) => window.unit === 'percentage' ? `${value}%` : `${value} ${window.unit}`;
  const remainingKnown = valid(remaining);
  return (
    <li>
      <span className={styles.windowLabel}>{window.label}</span>
      {remainingKnown && <span>{t('coworker.balance.remaining')}: {valid(limit) && window.unit !== 'percentage' ? `${remaining} / ${format(limit)}` : <>{format(remaining)}{valid(limit) && ` / ${format(limit)}`}</>}</span>}
      {!remainingKnown && ratio === undefined && <span>{t('coworker.balance.remaining')}: {t('coworker.balance.unknown')}</span>}
      {ratio !== undefined && <RemainingMeter remaining={ratio} limit={1} showLabel={!remainingKnown} showPercent={!(remainingKnown && window.unit === 'percentage')} />}
      {!remainingKnown && valid(limit) && <span className={styles.windowDetail}>{t('coworker.balance.quota')}: {format(limit)}</span>}
      {valid(used) && <span className={styles.windowDetail}>{t('coworker.used')}: {format(used)}</span>}
      {inconsistent && valid(window.used_ratio) && window.used_ratio <= 1 && <span className={styles.windowDetail}>{t('coworker.accounts.reported_usage')}: {percentText(window.used_ratio)}</span>}
      {inconsistent && <span className={styles.windowDetail}>{t('coworker.accounts.window_inconsistent')}</span>}
      {window.resets_at && Number.isFinite(Date.parse(window.resets_at)) && <span className={styles.windowDetail}>{t('coworker.accounts.resets_at')}: {new Date(window.resets_at).toLocaleString()}</span>}
      {window.partial && <span className={styles.windowDetail}>{t('coworker.accounts.partial')}</span>}
    </li>
  );
}

function AccountModels({ models }: { models: string[] }) {
  const { t } = useTranslation();
  const [expanded, setExpanded] = useState(false);
  if (models.length === 0) {
    return <p className={styles.accountMeta}>{t('coworker.accounts.models_none')}</p>;
  }
  const collapsible = models.length > MODEL_PREVIEW_COUNT;
  const visible = expanded || !collapsible ? models : models.slice(0, MODEL_PREVIEW_COUNT);
  return (
    <div className={accountStyles.modelBlock}>
      <span className={styles.windowLabel}>{t('coworker.accounts.models')} ({models.length})</span>
      <ul className={accountStyles.modelList}>
        {visible.map((model) => (
          <li key={model} className={accountStyles.modelChip} title={model}>{model}</li>
        ))}
      </ul>
      {collapsible && (
        <button
          type="button"
          className={accountStyles.modelToggle}
          aria-expanded={expanded}
          onClick={() => setExpanded((current) => !current)}
        >
          {expanded
            ? t('coworker.accounts.models_show_less')
            : t('coworker.accounts.models_show_all', { count: models.length })}
        </button>
      )}
    </div>
  );
}
