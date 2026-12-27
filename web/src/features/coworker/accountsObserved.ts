import type { RoutingAlias, RoutingDistributionResponse, RoutingDistributionTier } from './coworkerApi';
import { ROUTING_ALIASES } from './accountsRouting';

// Observed traffic is the session owner's own requests (server-scoped). These
// helpers only normalize that response; they never widen it to pool-wide data.

const SHARE_TOLERANCE = 0.001;

export interface ObservedBackendView {
  key: string;
  identity: string;
  // Empty when the login is not in the inventory; rendered as "unknown backend".
  provider: string;
  unknownProvider: boolean;
  label: string;
  // Empty string means the real model is unresolved.
  model: string;
  requests: number;
  share: number;
}

export interface ObservedTierView {
  alias: RoutingAlias;
  requests: number;
  backends: ObservedBackendView[];
  invalidCount: number;
}

const finiteCount = (value: unknown): number => (
  typeof value === 'number' && Number.isFinite(value) && value >= 0 ? value : 0
);

const isValidShare = (share: unknown): share is number => (
  typeof share === 'number' && Number.isFinite(share) && share >= 0 && share <= 1
);

export function buildObservedTiers(response: RoutingDistributionResponse | null | undefined): ObservedTierView[] {
  const tiers = Array.isArray(response?.tiers) ? response.tiers : [];
  return ROUTING_ALIASES.map((alias) => {
    const matching: RoutingDistributionTier[] = tiers.filter((tier) => tier?.alias === alias);
    const requests = matching.reduce((sum, tier) => sum + finiteCount(tier.requests), 0);
    const backends: ObservedBackendView[] = [];
    let invalidCount = 0;

    matching
      .flatMap((tier) => (Array.isArray(tier.backends) ? tier.backends : []))
      .forEach((backend, index) => {
        const provider = typeof backend?.provider === 'string' ? backend.provider.trim() : '';
        const model = typeof backend?.model === 'string' ? backend.model.trim() : '';
        if (!isValidShare(backend?.share)) {
          invalidCount += 1;
          return;
        }
        const backendRequests = finiteCount(backend.requests);
        if (backendRequests === 0) return;
        backends.push({
          key: `${alias}-${index}`,
          identity: `${provider}\u0000${model}`,
          provider,
          unknownProvider: provider === '',
          label: typeof backend.label === 'string' ? backend.label.trim() : '',
          model,
          requests: backendRequests,
          share: backend.share,
        });
      });

    backends.sort((left, right) => (
      right.share - left.share || (left.key < right.key ? -1 : left.key > right.key ? 1 : 0)
    ));
    return { alias, requests, backends, invalidCount };
  });
}

// A doughnut is drawn only when the shares add up to one; otherwise the legend
// still lists every backend with its reported share.
export function observedChartable(tier: Pick<ObservedTierView, 'backends'>): boolean {
  if (tier.backends.length === 0) return false;
  const total = tier.backends.reduce((sum, backend) => sum + backend.share, 0);
  return Math.abs(total - 1) <= SHARE_TOLERANCE;
}
