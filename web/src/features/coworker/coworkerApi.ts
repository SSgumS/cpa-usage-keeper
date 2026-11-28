// Typed client for the six coworker endpoints. Polling helpers only:
// no EventSource and no WebSocket anywhere on the coworker surface,
// because the access contract is poll-only.
// Every endpoint renders only the session owner's data; ownership is enforced
// server-side before any read (ref: DL-008).
import { ApiError, appPath } from '../../lib/api';

export interface SyncFreshnessLane {
  source_table: string;
  last_success_at: string | null;
  stale: boolean;
}

export interface SyncFreshness {
  lanes: SyncFreshnessLane[];
  stale: boolean;
  error?: string;
}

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
  // cost_available=false means honestly unknown — the UI must render
  // "unavailable", never zero or an estimate.
  cost_available: boolean;
  service_tier: string;
  effective_service_tier: string;
  reasoning_effort: string;
  client_ip?: string;
  user_agent?: string;
  request_id: string;
  auth_index: string;
  session_id: string;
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
    cost_micro_usd: number;
    failed: number;
  };
  sync: SyncFreshness;
}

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

async function coworkerFetch<T>(path: string, signal?: AbortSignal): Promise<T> {
  const response = await fetch(appPath(`/api/v1/coworker${path}`), {
    credentials: 'same-origin',
    signal,
    headers: { 'X-Requested-With': 'fetch' },
  });
  if (!response.ok) {
    throw new ApiError(await response.text().catch(() => ''), response.status);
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
    coworkerFetch<{ by_model: { model: string; requests: number; total_tokens: number; cost_micro_usd: number }[]; sync: SyncFreshness }>('/analysis', signal),
  quota: (signal?: AbortSignal) => coworkerFetch<PersonalQuota>('/quota', signal),
  connectedAccounts: (signal?: AbortSignal) => coworkerFetch<ConnectedAccountsResponse>('/connected-accounts', signal),
};

// usePolling is the only realtime mechanism: fixed-interval refetch with
// cleanup, shared by Realtime and Request Events pages.
export function startPolling(callback: () => void, intervalMs: number): () => void {
  const timer = window.setInterval(callback, intervalMs);
  callback();
  return () => window.clearInterval(timer);
}
