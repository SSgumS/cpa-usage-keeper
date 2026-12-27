import type {
  ConnectedAccount,
  ConnectedAccountKind,
  ConnectedAccountsResponse,
  RoutingAlias,
  RoutingBackend,
  RoutingBackendState,
  RoutingTier,
} from './coworkerApi';

// Pure helpers for the connected-accounts page. They never invent values:
// invalid shares are counted and skipped, missing strategies are unknown,
// unresolved models stay empty, and rows without a share are never charted.

export const ROUTING_ALIASES: readonly RoutingAlias[] = ['low', 'med', 'high', 'xhigh'];

// Seven categorical slots are the validated palette ceiling for a doughnut.
export const MAX_CHART_SLICES = 7;

// Markers are decorative; the tier name carries the meaning for assistive tech.
export const TIER_MARKERS: Record<RoutingAlias, string> = { low: '⬜', med: '🟦', high: '🟧', xhigh: '🟥' };

// Strategy names that keep configured primary shares meaningful.
export const CM_NATIVE_STRATEGY = 'cpa-native';
export const CPA_WEIGHTED_STRATEGY = 'weighted-round-robin';

const BACKEND_STATES: readonly RoutingBackendState[] = ['active', 'standby', 'unavailable'];

export interface RoutingBackendView {
  key: string;
  // Stable identity across tiers and views; the same provider and model share a color.
  identity: string;
  provider: string;
  label: string;
  // Empty string means the real model is unresolved.
  model: string;
  // Configured share of an active, charted row. Standby, unavailable and covered
  // rows carry 0 and never display it.
  share: number;
  state: RoutingBackendState;
  // Set for unavailable rows only; the raw server value, mapped by the view.
  reason?: string;
  priority?: number;
  // Usable logins for active and standby rows; every login behind an unavailable row.
  accounts?: number;
}

// Slot numbers are 1-based categorical slots; null means no categorical slot.
export type BackendColorSlots = ReadonlyMap<string, number>;

export interface RoutingTierView {
  alias: RoutingAlias;
  // False when the response has no entry for this tier at all (older servers).
  reported: boolean;
  // Active rows that carry a configured share; these make up the doughnut.
  primary: RoutingBackendView[];
  // Active rows whose share is covered by another row (share 0): listed, not charted.
  covered: RoutingBackendView[];
  standby: RoutingBackendView[];
  unavailable: RoutingBackendView[];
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

const compareShares = (left: RoutingBackendView, right: RoutingBackendView) => (
  right.share - left.share || (left.key < right.key ? -1 : left.key > right.key ? 1 : 0)
);

const comparePriorities = (left: RoutingBackendView, right: RoutingBackendView) => (
  (right.priority ?? -Infinity) - (left.priority ?? -Infinity) || (left.key < right.key ? -1 : left.key > right.key ? 1 : 0)
);

// state is authoritative when the server sends it; older servers send only the standby flag.
function backendState(backend: RoutingBackend): RoutingBackendState {
  if (typeof backend.state === 'string' && BACKEND_STATES.includes(backend.state)) return backend.state;
  return backend.standby === true ? 'standby' : 'active';
}

export function buildRoutingTiers(tiers: RoutingTier[] | null | undefined): RoutingTierView[] {
  const list = Array.isArray(tiers) ? tiers : [];
  return ROUTING_ALIASES.map((alias) => {
    const primary: RoutingBackendView[] = [];
    const covered: RoutingBackendView[] = [];
    const standby: RoutingBackendView[] = [];
    const unavailable: RoutingBackendView[] = [];
    let invalidCount = 0;
    const entries = list.filter((tier) => tier?.alias === alias);
    const backends = entries.flatMap((tier) => (Array.isArray(tier.backends) ? tier.backends : []));

    backends.forEach((backend, index) => {
      const provider = trimmedString(backend?.provider);
      const state = backendState(backend);
      const isActive = state === 'active';
      if (!provider || (isActive && !isValidShare(backend?.share))) {
        invalidCount += 1;
        return;
      }
      const model = trimmedString(backend.model);
      const priority = Number.isInteger(backend.priority) ? backend.priority : undefined;
      const accounts = Number.isInteger(backend.accounts) && (backend.accounts ?? -1) >= 0 ? backend.accounts : undefined;
      const reason = typeof backend.reason === 'string' && backend.reason.trim() ? backend.reason.trim() : undefined;
      const view: RoutingBackendView = {
        key: `${alias}-${index}`,
        identity: `${provider}\u0000${model}`,
        provider,
        label: trimmedString(backend.label),
        model,
        share: isActive && backend.share > 0 ? backend.share : 0,
        state,
        reason: state === 'unavailable' ? reason : undefined,
        priority,
        accounts,
      };
      if (state === 'unavailable') {
        unavailable.push(view);
      } else if (state === 'standby') {
        standby.push(view);
      } else if (backend.share === 0) {
        covered.push(view);
      } else {
        primary.push(view);
      }
    });

    return {
      alias,
      reported: entries.length > 0,
      primary: primary.sort(compareShares),
      covered,
      standby: standby.sort(comparePriorities),
      unavailable,
      invalidCount,
    };
  });
}

// Colors follow the backend identity, not its rank in one doughnut: the first
// appearance across tiers (low, med, high, xhigh; then share order) takes the
// next slot, so the same provider and model keeps its color in every panel.
// Identities from other views (observed traffic) take slots after the configured ones.
// Seven distinct slots are used before any slot repeats.
export function buildBackendColorSlots(
  tiers: readonly Pick<RoutingTierView, 'primary'>[],
  extraIdentities: readonly string[] = [],
): BackendColorSlots {
  const slots = new Map<string, number>();
  const assign = (identity: string) => {
    if (!slots.has(identity)) slots.set(identity, (slots.size % MAX_CHART_SLICES) + 1);
  };
  for (const tier of tiers) {
    for (const view of tier.primary) assign(view.identity);
  }
  extraIdentities.forEach(assign);
  return slots;
}

// Every visible row of one doughnut gets its own slot, even when two rows share an
// identity (an older server can send both with the model withheld). A row keeps its
// shared slot when no earlier row in this chart took it; the rest take the lowest free slot.
export function buildRoutingChart(primary: RoutingBackendView[], colorSlots: BackendColorSlots): RoutingChartModel {
  const visible = primary.slice(0, MAX_CHART_SLICES);
  const usedSlots = new Set<number>();
  const slots: Array<number | null> = visible.map(() => null);
  visible.forEach((view, index) => {
    const preferred = colorSlots.get(view.identity);
    if (preferred === undefined || preferred > MAX_CHART_SLICES || usedSlots.has(preferred)) return;
    slots[index] = preferred;
    usedSlots.add(preferred);
  });
  visible.forEach((_, index) => {
    if (slots[index] !== null) return;
    const free = Array.from({ length: MAX_CHART_SLICES }, (_unused, offset) => offset + 1)
      .find((candidate) => !usedSlots.has(candidate));
    if (free === undefined) return;
    slots[index] = free;
    usedSlots.add(free);
  });
  const slices = visible.map((view, index) => ({ view, slot: slots[index] }));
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
