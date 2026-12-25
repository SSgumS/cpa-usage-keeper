import { useId, useState } from 'react';
import { useTranslation } from 'react-i18next';
import {
  buildBackendColorSlots,
  buildRoutingChart,
  TIER_MARKERS,
  type BackendColorSlots,
  type RoutingBackendView,
  type RoutingTierView,
} from './accountsRouting';
import { buildObservedTiers, observedChartable, type ObservedBackendView, type ObservedTierView } from './accountsObserved';
import { backendLabel, providerGroupNumbers } from './accountsPlanBrand';
import { AccountProviderIcon } from './AccountProviderIcon';
import { coworkerApi, type RoutingAlias, type RoutingDistributionResponse } from './coworkerApi';
import { CoworkerResourceView } from './shared';
import { LegendRow } from './RoutingLegend';
import { RoutingDonut, percentText } from './RoutingDonut';
import { useCoworkerResource } from './useCoworkerResource';
import accountStyles from './CoworkerAccountsPage.module.scss';

const TIER_LABEL_KEYS: Record<RoutingAlias, string> = {
  low: 'coworker.accounts.routing_tier_low',
  med: 'coworker.accounts.routing_tier_med',
  high: 'coworker.accounts.routing_tier_high',
  xhigh: 'coworker.accounts.routing_tier_xhigh',
};

const MAX_LEGEND_SLOTS = 7;

// Mounted only while the Observed view is selected, so polling starts and stops with it.
export function ObservedMix({
  configured,
  providers,
  refreshNonce,
  onAuthRequired,
}: {
  configured: RoutingTierView[];
  providers: readonly string[];
  refreshNonce: number;
  onAuthRequired?: () => void;
}) {
  const resource = useCoworkerResource<RoutingDistributionResponse>(
    (signal) => coworkerApi.routingDistribution(signal),
    { intervalMs: 60000, refreshNonce, onAuthRequired },
  );
  return (
    <CoworkerResourceView resource={resource} isEmpty={() => false} emptyTitle="">
      {(data) => <ObservedTiers data={data} configured={configured} providers={providers} />}
    </CoworkerResourceView>
  );
}

function ObservedTiers({
  data,
  configured,
  providers,
}: {
  data: RoutingDistributionResponse;
  configured: RoutingTierView[];
  providers: readonly string[];
}) {
  const tiers = buildObservedTiers(data);
  // Observed identities take color slots after the configured ones so the same backend keeps its color.
  const colorSlots = buildBackendColorSlots(configured, tiers.flatMap((tier) => tier.backends.map((backend) => backend.identity)));
  // Group numbers match the configured view: same provider values, plus any seen only in traffic.
  const providerNumbers = providerGroupNumbers([...providers, ...tiers.flatMap((tier) => tier.backends.map((backend) => backend.provider))]);
  return (
    <div className={accountStyles.routingGrid}>
      {tiers.map((tier) => (
        <ObservedTierPanel key={tier.alias} tier={tier} colorSlots={colorSlots} providerNumbers={providerNumbers} />
      ))}
    </div>
  );
}

function toRoutingView(backend: ObservedBackendView): RoutingBackendView {
  return {
    key: backend.key,
    identity: backend.identity,
    provider: backend.provider,
    model: backend.model,
    share: backend.share,
    state: 'active',
  };
}

function ObservedTierPanel({
  tier,
  colorSlots,
  providerNumbers,
}: {
  tier: ObservedTierView;
  colorSlots: BackendColorSlots;
  providerNumbers: ReadonlyMap<string, number>;
}) {
  const { t } = useTranslation();
  const titleId = useId();
  const [activeKey, setActiveKey] = useState<string | null>(null);
  const tierLabel = t(TIER_LABEL_KEYS[tier.alias]);
  const translate = (key: string) => t(key);
  const views = tier.backends.map(toRoutingView);
  const labelFor = (view: RoutingBackendView) => backendLabel(view.provider, view.model, translate, providerNumbers);
  const chart = observedChartable(tier) ? buildRoutingChart(views, colorSlots) : null;
  const slotByKey = new Map((chart?.slices ?? []).map((slice) => [slice.view.key, slice.slot]));
  const legendSlot = (view: RoutingBackendView): number | null => {
    if (chart) return slotByKey.get(view.key) ?? null;
    const slot = colorSlots.get(view.identity);
    return slot !== undefined && slot <= MAX_LEGEND_SLOTS ? slot : null;
  };
  const backendByKey = new Map(tier.backends.map((backend) => [backend.key, backend]));

  return (
    <section className={accountStyles.routingPanel} aria-labelledby={titleId}>
      <h3 id={titleId} className={accountStyles.routingPanelTitle}>
        <span aria-hidden="true">{TIER_MARKERS[tier.alias]}</span> {tierLabel}
      </h3>
      {views.length === 0 ? (
        <p className={accountStyles.routingEmptyText}>{t('coworker.accounts.routing_observed_empty')}</p>
      ) : (
        <div className={accountStyles.routingBody}>
          <RoutingDonut
            tierLabel={tierLabel}
            chart={chart}
            labelFor={labelFor}
            centerValue={tier.requests.toLocaleString()}
            centerCaption={t('coworker.accounts.routing_center_requests')}
            activeKey={activeKey}
            onActiveChange={setActiveKey}
          />
          <div className={accountStyles.routingLegendColumn}>
            {!chart && <p className={accountStyles.routingEmptyText}>{t('coworker.accounts.routing_inconsistent')}</p>}
            <ul className={accountStyles.legend}>
              {views.map((view) => (
                <LegendRow
                  key={view.key}
                  name={labelFor(view)}
                  detail={t('coworker.accounts.routing_observed_requests', { count: backendByKey.get(view.key)?.requests ?? 0 })}
                  value={percentText(view.share)}
                  slot={legendSlot(view)}
                  icon={<AccountProviderIcon provider={view.provider} size={16} />}
                  active={activeKey === view.key}
                  onActiveChange={(active) => setActiveKey(active ? view.key : null)}
                />
              ))}
            </ul>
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
