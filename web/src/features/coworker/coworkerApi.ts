// Typed client for the six coworker endpoints. Polling helpers only:
// no EventSource and no WebSocket anywhere on the coworker surface,
// because the access contract is poll-only.
// Every endpoint renders only the session owner's data; ownership is enforced
// server-side before any read (ref: DL-008).
import { apiFetch, apiPath, ApiError } from '../../lib/api';

export interface SyncFreshnessLane {
  source_table: string;
  last_success_at: string | null;
  stale: boolean;
}

export type SyncFreshnessState = 'awaiting_first_sync' | 'fresh' | 'stale';

export interface SyncFreshness {
  state?: SyncFreshnessState;
  source_available?: boolean;
  last_attempt_at?: string | null;
  lanes: SyncFreshnessLane[];
  stale: boolean;
  error?: string;
}

export type CostStatus = 'final' | 'provisional' | 'unknown' | 'pending';

// CoworkerEvent mirrors coworkerEventView in internal/api/coworker_usage.go
// exactly; fields the backend does not send are never invented here.
export interface CoworkerEvent {
  id: number;
  timestamp: string;
  model: string;
  model_alias?: string;
  response_model: string;
  provider: string;
  endpoint: string;
  failed: boolean;
  status_code?: number;
  latency_ms: number;
  ttft_ms?: number;
  input_tokens: number;
  output_tokens: number;
  reasoning_tokens: number;
  cached_tokens: number;
  cache_read_tokens: number;
  cache_creation_tokens: number;
  total_tokens: number;
  cost_micro_usd?: number;
  cost_status?: CostStatus;
  // cost_available=false means honestly unknown — the UI must render
  // "unavailable", never zero or an estimate.
  cost_available: boolean;
  service_tier: string;
  effective_service_tier: string;
  response_service_tier: string;
  reasoning_effort: string;
  client_ip?: string;
  x_forwarded_for?: string;
  user_agent?: string;
  request_id: string;
  execution_id?: string;
  trace_id?: string;
  event_key: string;
  is_native_key?: boolean;
  access_provider?: string;
  auth_index: string;
  session_id: string;
  parent_session_id?: string;
  node_kind?: string;
  is_fork?: boolean;
  is_compaction?: boolean;
  stream?: boolean;
  generate?: boolean;
  executor_type: string;
}

export interface PagedResponse<T> {
  items: T[];
  page: number;
  page_size: number;
  total: number;
  sync: SyncFreshness;
}

export interface CoworkerOverview {
  summary: {
    requests: number;
    input_tokens: number;
    output_tokens: number;
    total_tokens: number;
    cost_micro_usd?: number;
    // Present only when the backend exposes cost honesty for the rollup;
    // absent or false cost data renders as '—', never $0.
    cost_available?: boolean;
    // Coverage counters: rows without available cost are NOT zero cost.
    cost_covered?: number;
    cost_unknown_count?: number;
    cost_provisional_count?: number;
    cost_pending_count?: number;
    failed: number;
  };
  sync: SyncFreshness;
}

// PersonalUsageSummary mirrors lookupUsageSummaryView upstream: the caller
// key's own usage totals for the active filter window.
export interface PersonalUsageSummary {
  request_count: number;
  input_tokens: number;
  output_tokens: number;
  reasoning_tokens: number;
  cached_tokens: number;
  cache_read_tokens: number;
  cache_creation_tokens: number;
  total_tokens: number;
  cost_micro_usd: number;
}

export interface PersonalModelTokenUsage {
  model: string;
  total: unknown;
  daily: unknown;
  weekly: unknown;
  monthly: unknown;
  total_used: number;
  daily_used: number;
  weekly_used: number;
  monthly_used: number;
}

// Quota caps keep the zero-versus-null contract: zero means unlimited,
// null means unknown. remaining_micro_usd is different: null means
// unknown/unset, and zero with a bounded quota means exhausted — the UI
// must never render an exhausted bounded key as unlimited.
export interface PersonalQuota {
  quota_micro_usd: number | null;
  daily_quota_micro_usd: number | null;
  weekly_quota_micro_usd: number | null;
  monthly_quota_micro_usd: number | null;
  settled_spend_micro_usd: number;
  held_amount_micro_usd: number;
  remaining_micro_usd: number | null;
  max_concurrent_requests: number;
  allowed_models: string[];
  model_token_limits: unknown;
  unmatched_models_mode: string;
  expires_at: string | null;
  usage_summary?: PersonalUsageSummary;
  model_token_usage?: PersonalModelTokenUsage[];
  fetched_at: string;
}

export interface ConnectedAccount {
  pseudonym: string;
  provider: string;
  status: string;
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
  }[];
}

export interface ConnectedAccountsResponse {
  items: ConnectedAccount[];
  total?: number;
  incomplete: boolean;
  stale: boolean;
  fetched_at?: string;
  message?: string;
}

export interface CoworkerAnalysisRow {
  model: string;
  // day is present only when the backend groups by model AND day; the
  // analysis page falls back to per-model rows when it is absent.
  day?: string;
  requests: number;
  total_tokens: number;
  cost_micro_usd: number;
  // Coverage counters: rows without available cost are NOT zero cost —
  // cost_unknown_count above zero means the cost total is partial.
  cost_covered?: number;
  cost_unknown_count?: number;
  cost_provisional_count?: number;
  cost_pending_count?: number;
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
  events: (page: number, pageSize: number, signal?: AbortSignal) =>
    coworkerFetch<PagedResponse<CoworkerEvent>>(`/events?page=${page}&page_size=${pageSize}`, signal),
  overview: (signal?: AbortSignal) => coworkerFetch<CoworkerOverview>('/overview', signal),
  realtime: (signal?: AbortSignal) =>
    coworkerFetch<{ items: CoworkerEvent[]; served_at: string; sync: SyncFreshness }>('/realtime', signal),
  analysis: (signal?: AbortSignal) =>
    coworkerFetch<{ by_model: CoworkerAnalysisRow[]; sync: SyncFreshness }>('/analysis', signal),
  quota: (signal?: AbortSignal) => coworkerFetch<PersonalQuota>('/quota', signal),
  connectedAccounts: (signal?: AbortSignal) => coworkerFetch<ConnectedAccountsResponse>('/connected-accounts', signal),
};
