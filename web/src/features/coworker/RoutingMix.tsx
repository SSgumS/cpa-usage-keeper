import { useId, useState } from 'react';
import { useTranslation } from 'react-i18next';
import { PillSwitcher } from '@/components/ui/PillSwitcher';
import {
  buildBackendColorSlots,
  buildRoutingChart,
  TIER_MARKERS,
  type BackendColorSlots,
  type RoutingBackendView,
  type RoutingFlag,
  type RoutingTierView,
} from './accountsRouting';
import { backendLabel, providerGroupNumbers } from './accountsPlanBrand';
import { AccountProviderIcon } from './AccountProviderIcon';
import { LegendGroup, LegendRow } from './RoutingLegend';
import { RoutingDonut, percentText } from './RoutingDonut';
import { ObservedMix } from './RoutingObserved';
import styles from './Coworker.module.scss';
import accountStyles from './CoworkerAccountsPage.module.scss';

export type RoutingViewMode = 'configured' | 'observed';

const TIER_LABEL_KEYS = {
  low: 'coworker.accounts.routing_tier_low',
  med: 'coworker.accounts.routing_tier_med',
  high: 'coworker.accounts.routing_tier_high',
  xhigh: 'coworker.accounts.routing_tier_xhigh',
} as const;

const FLAG_LABEL_KEYS: Record<RoutingFlag, string> = {
  cm_not_native: 'coworker.accounts.flag_cm_not_native',
  cpa_not_weighted: 'coworker.accounts.flag_cpa_not_weighted',
  cm_unknown: 'coworker.accounts.flag_cm_unknown',
  cpa_unknown: 'coworker.accounts.flag_cpa_unknown',
};

const UNAVAILABLE_REASON_KEYS: Record<string, string> = {
  no_login: 'coworker.accounts.routing_reason_no_login',
  disabled: 'coworker.accounts.routing_reason_disabled',
  not_registered: 'coworker.accounts.routing_reason_not_registered',
  zero_weight: 'coworker.accounts.routing_reason_zero_weight',
  shadowed: 'coworker.accounts.routing_reason_shadowed',
};

const MAX_LEGEND_SLOTS = 7;

export function RoutingMix({
  configured,
  flags,
  providers,
  refreshNonce,
  onAuthRequired,
}: {
  configured: RoutingTierView[];
  flags: RoutingFlag[];
  // Provider values of every login on the page; with the configured rows they set group numbers.
  providers: readonly string[];
  refreshNonce: number;
  onAuthRequired?: () => void;
}) {
  const { t } = useTranslation();
  const headingId = useId();
  const [mode, setMode] = useState<RoutingViewMode>('configured');
  const configuredSlots = buildBackendColorSlots(configured);
  const knownProviders = [
    ...providers,
    ...configured.flatMap((tier) => [...tier.primary, ...tier.covered, ...tier.standby, ...tier.unavailable].map((view) => view.provider)),
  ];
  const providerNumbers = providerGroupNumbers(knownProviders);

  return (
    <section className={accountStyles.routingSection} aria-labelledby={headingId}>
      <h2 id={headingId} className={styles.sectionHeading}>{t('coworker.accounts.routing_title')}</h2>
      <div className={accountStyles.routingToolbar}>
        <PillSwitcher<RoutingViewMode>
          variant="toolbar"
          ariaLabel={t('coworker.accounts.routing_mode_aria')}
          value={mode}
          onChange={setMode}
          options={[
            { value: 'configured', label: t('coworker.accounts.routing_mode_configured') },
            { value: 'observed', label: t('coworker.accounts.routing_mode_observed') },
          ]}
        />
        <p className={accountStyles.routingHint}>
          {mode === 'configured' ? t('coworker.accounts.routing_note') : t('coworker.accounts.routing_observed_caption')}
        </p>
      </div>
      {flags.length > 0 && (
        <ul className={accountStyles.flagList}>
          {flags.map((flag) => <li key={flag}>{t(FLAG_LABEL_KEYS[flag])}</li>)}
        </ul>
      )}
      {mode === 'configured' ? (
        <div className={accountStyles.routingGrid}>
          {configured.map((tier) => (
            <RoutingTierPanel key={tier.alias} tier={tier} colorSlots={configuredSlots} providerNumbers={providerNumbers} />
          ))}
        </div>
      ) : (
        <ObservedMix configured={configured} providers={knownProviders} refreshNonce={refreshNonce} onAuthRequired={onAuthRequired} />
      )}
    </section>
  );
}

function unavailableReason(reason: string | undefined, translate: (key: string) => string): string {
  const key = reason ? UNAVAILABLE_REASON_KEYS[reason] : undefined;
  return translate(key ?? 'coworker.accounts.routing_reason_unavailable');
}

function accountsDetail(view: RoutingBackendView, translate: (key: string, options?: Record<string, unknown>) => string): string | undefined {
  return view.accounts !== undefined && view.accounts > 1
    ? translate('coworker.accounts.routing_accounts', { count: view.accounts })
    : undefined;
}

// The group title already says "Standby", so the row carries only its priority.
function standbyDetail(view: RoutingBackendView, translate: (key: string, options?: Record<string, unknown>) => string) {
  const priority = view.priority !== undefined ? translate('coworker.accounts.routing_priority', { value: view.priority }) : undefined;
  const accounts = accountsDetail(view, translate);
  if (!priority && !accounts) return undefined;
  return (
    <>
      {priority && <span className={accountStyles.noWrap}>{priority}</span>}
      {priority && accounts && ' · '}
      {accounts}
    </>
  );
}

const NO_GROUP_NUMBERS: ReadonlyMap<string, number> = new Map();

export function RoutingTierPanel({
  tier,
  colorSlots,
  providerNumbers = NO_GROUP_NUMBERS,
}: {
  tier: RoutingTierView;
  colorSlots: BackendColorSlots;
  providerNumbers?: ReadonlyMap<string, number>;
}) {
  const { t } = useTranslation();
  const titleId = useId();
  const [activeKey, setActiveKey] = useState<string | null>(null);
  const tierLabel = t(TIER_LABEL_KEYS[tier.alias]);
  const translate = (key: string) => t(key);
  const labelFor = (view: RoutingBackendView) => backendLabel(view.provider, view.model, translate, providerNumbers);

  const candidate = tier.primary.length > 0 ? buildRoutingChart(tier.primary, colorSlots) : null;
  const inconsistent = candidate !== null && Math.abs(candidate.total - 1) > 1e-9;
  const chart = inconsistent ? null : candidate;
  const slotByKey = new Map((chart?.slices ?? []).map((slice) => [slice.view.key, slice.slot]));
  const legendSlot = (view: RoutingBackendView): number | null => {
    if (chart) return slotByKey.get(view.key) ?? null;
    const slot = colorSlots.get(view.identity);
    return slot !== undefined && slot <= MAX_LEGEND_SLOTS ? slot : null;
  };

  const hasBackends = tier.primary.length + tier.covered.length + tier.standby.length + tier.unavailable.length > 0;
  const noActiveShare = tier.primary.length === 0;

  return (
    <section className={accountStyles.routingPanel} aria-labelledby={titleId}>
      <h3 id={titleId} className={accountStyles.routingPanelTitle}>
        <span aria-hidden="true">{TIER_MARKERS[tier.alias]}</span> {tierLabel}
      </h3>
      {!tier.reported || !hasBackends ? (
        <p className={accountStyles.routingEmptyText}>
          {t(tier.reported ? 'coworker.accounts.routing_none_configured' : 'coworker.accounts.routing_no_data')}
        </p>
      ) : (
        <div className={accountStyles.routingBody}>
          <RoutingDonut
            tierLabel={tierLabel}
            chart={chart}
            labelFor={labelFor}
            centerValue={String(chart?.count ?? tier.primary.length)}
            centerCaption={t('coworker.accounts.routing_center_backends')}
            activeKey={activeKey}
            onActiveChange={setActiveKey}
          />
          <div className={accountStyles.routingLegendColumn}>
            {inconsistent && <p className={accountStyles.routingEmptyText}>{t('coworker.accounts.routing_inconsistent')}</p>}
            {noActiveShare && tier.covered.length > 0 && (
              <p className={accountStyles.routingEmptyText}>{t('coworker.accounts.routing_no_share')}</p>
            )}
            {noActiveShare && tier.covered.length === 0 && (
              <p className={accountStyles.routingEmptyText}>{t('coworker.accounts.routing_none_active')}</p>
            )}
            {tier.primary.length + tier.covered.length > 0 && (
              <ul className={accountStyles.legend}>
                {tier.primary.map((view) => (
                  <LegendRow
                    key={view.key}
                    name={labelFor(view)}
                    detail={accountsDetail(view, t)}
                    value={percentText(view.share)}
                    slot={legendSlot(view)}
                    icon={<AccountProviderIcon provider={view.provider} size={16} />}
                    active={activeKey === view.key}
                    onActiveChange={(active) => setActiveKey(active ? view.key : null)}
                  />
                ))}
                {tier.covered.map((view) => (
                  <LegendRow
                    key={view.key}
                    name={labelFor(view)}
                    detail={t('coworker.accounts.routing_covered')}
                    value="—"
                    slot={null}
                    icon={<AccountProviderIcon provider={view.provider} size={16} />}
                    dashedSwatch
                    muted
                  />
                ))}
              </ul>
            )}
            {tier.standby.length > 0 && (
              <LegendGroup title={t('coworker.accounts.routing_standby')}>
                {tier.standby.map((view) => (
                  <LegendRow
                    key={view.key}
                    name={labelFor(view)}
                    detail={standbyDetail(view, t)}
                    slot={null}
                    icon={<AccountProviderIcon provider={view.provider} size={16} />}
                    dashedSwatch
                    muted
                  />
                ))}
              </LegendGroup>
            )}
            {tier.unavailable.length > 0 && (
              <LegendGroup title={t('coworker.accounts.routing_unavailable')}>
                {tier.unavailable.map((view) => (
                  <LegendRow
                    key={view.key}
                    name={labelFor(view)}
                    detail={[unavailableReason(view.reason, translate), accountsDetail(view, t)].filter(Boolean).join(' · ')}
                    slot={null}
                    icon={<AccountProviderIcon provider={view.provider} size={16} />}
                    dashedSwatch
                    muted
                  />
                ))}
              </LegendGroup>
            )}
          </div>
        </div>
      )}
      {tier.invalidCount > 0 && (
        <p className={accountStyles.routingNote}>
          {t('coworker.accounts.routing_invalid_share', { count: tier.invalidCount })}
        </p>
      )}
    </section>
  );
}
