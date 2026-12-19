import type { ConnectedAccount, ConnectedAccountKind, ConnectedAccountsResponse, RoutingAlias, RoutingTier } from './coworkerApi';

// Pure helpers for the connected-accounts page. They never invent values:
// invalid shares are counted and skipped, missing strategies are unknown,
// and unresolved models stay empty.

export const ROUTING_ALIASES: readonly RoutingAlias[] = ['low', 'med', 'high', 'xhigh'];

// Seven categorical slots are the validated palette ceiling for a doughnut.
export const MAX_CHART_SLICES = 7;

// Strategy names that keep configured primary shares meaningful.
export const CM_NATIVE_STRATEGY = 'cpa-native';
export const CPA_WEIGHTED_STRATEGY = 'weighted-round-robin';

export interface RoutingBackendView {
  key: string;
  // Stable identity across tiers; the same provider and model share a color.
  identity: string;
  provider: string;
  // Empty string means the real model is unresolved.
  model: string;
  share: number;
}

// Slot numbers are 1-based categorical slots; null means no categorical slot.
export type BackendColorSlots = ReadonlyMap<string, number>;

export interface RoutingTierView {
  alias: RoutingAlias;
  primary: RoutingBackendView[];
  standby: RoutingBackendView[];
  invalidCount: number;
}

export interface RoutingChartSlice {
  view: RoutingBackendView;
  slot: number | null;
}

export interface RoutingChartModel {
  slices: RoutingChartSlice[];
  other: RoutingBackendView[];
  otherShare: number;
  total: number;
  // Primary backend count, including folded ones; shown in the doughnut center.
  count: number;
}

export type RoutingFlag = 'cm_not_native' | 'cpa_not_weighted' | 'cm_unknown' | 'cpa_unknown';

export type AccountKindKey = ConnectedAccountKind | 'unknown';

// Credit Manager statuses (fresh, stale, idle, unavailable) and CPA statuses
// (active, disabled, error, pending, refreshing) share one local vocabulary.
export type AccountStatusKey =
  | 'fresh'
  | 'stale'
  | 'idle'
  | 'unavailable'
  | 'active'
  | 'disabled'
  | 'error'
  | 'pending'
  | 'refreshing'
  | 'unknown'
  | 'other';

export interface AccountKindGroup {
  kind: AccountKindKey;
  items: ConnectedAccount[];
}

const KNOWN_ACCOUNT_STATUSES: readonly AccountStatusKey[] = [
  'fresh',
  'stale',
  'idle',
  'unavailable',
  'active',
  'disabled',
  'error',
  'pending',
  'refreshing',
];

const isValidShare = (share: unknown): share is number => (
  typeof share === 'number' && Number.isFinite(share) && share >= 0 && share <= 1
);

const trimmedString = (value: unknown): string => (typeof value === 'string' ? value.trim() : '');

const compareKeys = (left: RoutingBackendView, right: RoutingBackendView) => (
  right.share - left.share || (left.key < right.key ? -1 : left.key > right.key ? 1 : 0)
);

export function buildRoutingTiers(tiers: RoutingTier[] | null | undefined): RoutingTierView[] {
  const list = Array.isArray(tiers) ? tiers : [];
  return ROUTING_ALIASES.map((alias) => {
    const primary: RoutingBackendView[] = [];
    const standby: RoutingBackendView[] = [];
    let invalidCount = 0;
    const backends = list
      .filter((tier) => tier?.alias === alias)
      .flatMap((tier) => (Array.isArray(tier.backends) ? tier.backends : []));

    backends.forEach((backend, index) => {
      const provider = trimmedString(backend?.provider);
      if (!provider || !isValidShare(backend?.share)) {
        invalidCount += 1;
        return;
      }
      const model = trimmedString(backend.model);
      const view: RoutingBackendView = {
        key: `${alias}-${index}`,
        identity: `${provider}\u0000${model}`,
        provider,
        model,
        share: backend.share,
      };
      (backend.standby === true ? standby : primary).push(view);
    });

    return { alias, primary: primary.sort(compareKeys), standby, invalidCount };
  });
}

// Colors follow the backend identity, not its rank in one doughnut: the first
// appearance across tiers (low, med, high, xhigh; then share order) takes the
// next slot, so the same provider and model keeps its color in every panel.
export function buildBackendColorSlots(tiers: readonly RoutingTierView[]): BackendColorSlots {
  const slots = new Map<string, number>();
  for (const tier of tiers) {
    for (const view of tier.primary) {
      if (!slots.has(view.identity)) slots.set(view.identity, slots.size + 1);
    }
  }
  return slots;
}

export function buildRoutingChart(primary: RoutingBackendView[], colorSlots: BackendColorSlots): RoutingChartModel {
  const visible = primary.slice(0, MAX_CHART_SLICES);
  const localSlots = new Map<string, number>();
  for (const view of visible) {
    const slot = colorSlots.get(view.identity);
    if (slot !== undefined && slot <= MAX_CHART_SLICES) localSlots.set(view.identity, slot);
  }
  const usedSlots = new Set(localSlots.values());
  const slices = visible.map((view) => {
    let slot = localSlots.get(view.identity);
    if (slot === undefined) {
      slot = Array.from({ length: MAX_CHART_SLICES }, (_, index) => index + 1)
        .find((candidate) => !usedSlots.has(candidate));
      if (slot !== undefined) {
        localSlots.set(view.identity, slot);
        usedSlots.add(slot);
      }
    }
    return { view, slot: slot ?? null };
  });
  const other = primary.slice(MAX_CHART_SLICES);
  return {
    slices,
    other,
    otherShare: other.reduce((sum, view) => sum + view.share, 0),
    total: primary.reduce((sum, view) => sum + view.share, 0),
    count: primary.length,
  };
}

export function routingFlags(response: Pick<ConnectedAccountsResponse, 'routing_strategy' | 'routing_strategy_incomplete' | 'cpa_strategy'>): RoutingFlag[] {
  const flags: RoutingFlag[] = [];
  const credit = trimmedString(response.routing_strategy);
  const cpa = trimmedString(response.cpa_strategy);
  if (response.routing_strategy_incomplete === true || !credit) flags.push('cm_unknown');
  else if (credit !== CM_NATIVE_STRATEGY) flags.push('cm_not_native');
  if (!cpa) flags.push('cpa_unknown');
  else if (cpa !== CPA_WEIGHTED_STRATEGY) flags.push('cpa_not_weighted');
  return flags;
}

export function accountKind(kind: unknown): AccountKindKey {
  return kind === 'auth' || kind === 'ai_provider' ? kind : 'unknown';
}

export function accountStatusKey(status: unknown): AccountStatusKey {
  if (typeof status !== 'string' || status.trim() === '' || status.trim() === 'unknown') return 'unknown';
  const normalized = status.trim() as AccountStatusKey;
  return KNOWN_ACCOUNT_STATUSES.includes(normalized) ? normalized : 'other';
}

export function normalizeModels(models: unknown): string[] {
  if (!Array.isArray(models)) return [];
  const seen = new Set<string>();
  const unique: string[] = [];
  for (const model of models) {
    const value = trimmedString(model);
    if (value && !seen.has(value)) {
      seen.add(value);
      unique.push(value);
    }
  }
  return unique;
}

export function groupAccountsByKind(items: ConnectedAccount[]): AccountKindGroup[] {
  const order: AccountKindKey[] = ['auth', 'ai_provider', 'unknown'];
  return order
    .map((kind) => ({ kind, items: items.filter((item) => accountKind(item.kind) === kind) }))
    .filter((group) => group.items.length > 0);
}
