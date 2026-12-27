// Typed client for the personal coworker endpoints (quota and connected accounts).
// Polling helpers only: no EventSource and no WebSocket anywhere on the coworker
// surface, because the access contract is poll-only.
// Every endpoint renders only the session owner's data; ownership is enforced
// server-side before any read (ref: DL-008).
import { apiFetch, apiPath, ApiError } from '../../lib/api';

// Token period view mirrors upstream PersonalPeriodTokenView. tokens > 0 is a
// hard cap; tokens == 0 carries no cap regardless of mode.
export interface PersonalPeriodTokenView {
  tokens: number;
  mode: string;
  unlimited: boolean;
  available: boolean;
}

export interface PersonalModelTokenLimit {
  model: string;
  total: PersonalPeriodTokenView;
  daily: PersonalPeriodTokenView;
  weekly: PersonalPeriodTokenView;
  monthly: PersonalPeriodTokenView;
}

// Consumed tokens per configured pattern, matched by exact model name.
// *_used already includes outstanding holds.
export interface PersonalModelTokenUsage {
  model: string;
  total_used: number;
  daily_used: number;
  weekly_used: number;
  monthly_used: number;
}

// Overview is optional upstream. Period spend includes holds.
export interface PersonalOverview {
  active_reservations: number;
  daily_micro_usd: number;
  weekly_micro_usd: number;
  monthly_micro_usd: number;
}

// Quota caps keep the zero-versus-null contract: zero means unlimited,
// null means unknown. remaining_micro_usd is different: null means
// unknown/unset, and zero or negative with a bounded quota means exhausted;
// the UI must never render an exhausted bounded key as unlimited.
// Nil upstream slices arrive as null, so list fields are nullable.
export interface PersonalQuota {
  quota_micro_usd: number | null;
  daily_quota_micro_usd: number | null;
  weekly_quota_micro_usd: number | null;
  monthly_quota_micro_usd: number | null;
  settled_spend_micro_usd: number;
  held_amount_micro_usd: number;
  remaining_micro_usd: number | null;
  max_concurrent_requests: number;
  allowed_models: string[] | null;
  model_token_limits: PersonalModelTokenLimit[] | null;
  unmatched_models_mode: string;
  expires_at: string | null;
  overview?: PersonalOverview;
  model_token_usage?: PersonalModelTokenUsage[];
  fetched_at: string;
}

// 'auth' is an OAuth or auth-file account; 'ai_provider' is an AI provider
// credential. Missing kind renders as unclassified, never guessed.
export type ConnectedAccountKind = 'auth' | 'ai_provider';

export type RoutingAlias = 'low' | 'med' | 'high' | 'xhigh';

// share is the configured primary weight (0..1), not observed traffic.
// An empty model string means the real backend model is unresolved.
// state is authoritative when present; older servers send only the standby flag.
// reason is set only for unavailable rows. accounts counts the usable logins
// for active and standby rows, and every login or key behind an unavailable row.
export interface RoutingBackend {
  provider: string;
  // Display name built by the server; provider only picks icons and colors.
  label?: string;
  model: string;
  share: number;
  standby?: boolean;
  state?: RoutingBackendState;
  reason?: string;
  priority?: number;
  accounts?: number;
}

export type RoutingBackendState = 'active' | 'standby' | 'unavailable';

export type RoutingUnavailableReason = 'no_login' | 'disabled' | 'not_registered' | 'zero_weight' | 'shadowed';

export interface RoutingDistributionBackend {
  provider: string;
  label?: string;
  model: string;
  requests: number;
  share: number;
}

export interface RoutingDistributionTier {
  alias: RoutingAlias;
  requests: number;
  backends: RoutingDistributionBackend[];
}

// The session owner's own successful requests over the last 7 days.
export interface RoutingDistributionResponse {
  window_days?: number;
  from?: string;
  to?: string;
  tiers: RoutingDistributionTier[];
}

export interface RoutingTier {
  alias: RoutingAlias;
  backends: RoutingBackend[];
}

export interface ConnectedAccount {
  pseudonym: string;
  provider: string;
  status: string;
  kind?: ConnectedAccountKind;
  models?: string[];
  disabled?: boolean;
  plan?: string;
  last_success_at?: string;
  windows: {
    id: string;
    label: string;
    unit: string;
    used?: number;
    remaining?: number;
    limit?: number;
    used_ratio?: number;
    resets_at?: string;
    partial?: boolean;
    duration_seconds?: number;
    scope?: 'account' | 'model' | 'model_pool' | 'product';
  }[];
}

export type ConnectedAccountWindow = ConnectedAccount['windows'][number];

export interface ConnectedAccountsResponse {
  items: ConnectedAccount[];
  total?: number;
  incomplete: boolean;
  stale: boolean;
  fetched_at?: string;
  // message is an untrusted backend string and is never rendered.
  message?: string;
  tiers?: RoutingTier[];
  // Credit Manager strategy; only 'cpa-native' keeps configured shares honest.
  routing_strategy?: string;
  routing_strategy_incomplete?: boolean;
  // CPA strategy; only 'weighted-round-robin' makes shares weight-based.
  cpa_strategy?: string;
  inventory_incomplete?: boolean;
  quotas_incomplete?: boolean;
}

async function coworkerFetch<T>(path: string, signal?: AbortSignal): Promise<T> {
  // Transport goes through shared apiFetch: embed session headers, mutating
  // request marker, credentials 'include', and migration-in-progress
  // handling stay identical to the key-viewer surface.
  const response = await apiFetch(apiPath(`/coworker${path}`), { signal });
  if (!response.ok) {
    let message = `Coworker request failed: ${response.status}`;
    try {
      const payload = await response.json() as { error?: string };
      if (payload.error) message = payload.error;
    } catch {
      // non-JSON error payloads keep the fallback message
    }
    throw new ApiError(message, response.status);
  }
  return response.json() as Promise<T>;
}

export const coworkerApi = {
  quota: (signal?: AbortSignal) => coworkerFetch<PersonalQuota>('/quota', signal),
  connectedAccounts: (signal?: AbortSignal) => coworkerFetch<ConnectedAccountsResponse>('/connected-accounts', signal),
  routingDistribution: (signal?: AbortSignal) => coworkerFetch<RoutingDistributionResponse>('/routing-distribution', signal),
};
