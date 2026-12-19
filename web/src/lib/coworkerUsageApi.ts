// Coworker read transport. Each function mirrors its Admin counterpart in api.ts
// on the /coworker/usage/ prefix and shares the same parameter and response
// helpers. No function accepts an identity: the server derives the session
// owner from the authenticated cookie, so a browser-supplied key is never sent.
import {
  apiFetch,
  apiPath,
  buildUsageActivityParams,
  buildUsageEventsParams,
  buildUsageRangeParams,
  normalizeOverviewRealtimeBlock,
  parseApiError,
  type AvailableModel,
  type FetchUsageEventsOptions,
  type FetchUsageSessionsOptions,
} from './api';
import type {
  AnalysisLatencyDiagnostics,
  AnalysisResponse,
  OverviewRealtimeBlock,
  OverviewRealtimeWindow,
  SyncFreshness,
  UsageActivityRequest,
  UsageActivityResponse,
  UsageEventModelFilterOptionsResponse,
  UsageEventSourceFilterOptionsResponse,
  UsageEventsResponse,
  UsageOverviewComparisons,
  UsageOverviewResponse,
  UsageRangeRequest,
  UsageSessionsResponse,
} from './types';

const coworkerUsagePath = (suffix: string): string => apiPath(`/coworker/usage${suffix}`);

export interface CoworkerStatusResponse {
  sync: SyncFreshness;
  key_label?: string;
  timezone: string;
}

export type CoworkerRatePrice = {
  input?: number;
  output?: number;
  reasoning?: number;
  cached?: number;
  cache_read?: number;
  cache_creation?: number;
  per_image?: number;
  accounting_mode?: string;
  billing_mode?: string;
};

export interface CoworkerRateTier {
  kind: string;
  label?: string;
  threshold?: number;
  service?: string;
  price: CoworkerRatePrice;
}

export type CoworkerPriceState = 'priced' | 'free' | 'unavailable';

export interface CoworkerModelPrice {
  provider: string;
  model: string;
  state: CoworkerPriceState;
  price?: CoworkerRatePrice;
  tiers?: CoworkerRateTier[];
}

export interface CoworkerModelsResponse {
  object: 'list';
  data: AvailableModel[];
  prices: {
    state: 'ok' | 'unavailable';
    items: CoworkerModelPrice[];
  };
}

const getJSON = async <T>(path: string, init: RequestInit = {}): Promise<T> => {
  const response = await apiFetch(path, init);
  if (!response.ok) await parseApiError(response, `Coworker usage request failed: ${response.status}`);
  return response.json() as Promise<T>;
};

const withQuery = (path: string, params: URLSearchParams): string => {
  const query = params.toString();
  return query ? `${path}?${query}` : path;
};

export function fetchCoworkerUsageOverview(request: UsageRangeRequest, signal?: AbortSignal): Promise<UsageOverviewResponse> {
  return getJSON(withQuery(coworkerUsagePath('/overview'), buildUsageRangeParams(request)), { signal });
}

export function fetchCoworkerUsageOverviewComparisons(request: UsageRangeRequest, options: { signal?: AbortSignal } = {}): Promise<UsageOverviewComparisons> {
  return getJSON(withQuery(coworkerUsagePath('/overview/comparisons'), buildUsageRangeParams(request)), { signal: options.signal });
}

export function fetchCoworkerUsageActivity({ request, signal }: { request: UsageActivityRequest; signal?: AbortSignal }): Promise<UsageActivityResponse> {
  return getJSON(withQuery(coworkerUsagePath('/activity'), buildUsageActivityParams(request)), { signal });
}

export async function fetchCoworkerUsageOverviewRealtime(options: { window?: OverviewRealtimeWindow; signal?: AbortSignal } = {}): Promise<OverviewRealtimeBlock> {
  const params = new URLSearchParams();
  if (options.window) params.set('window', options.window);
  const payload = await getJSON<Parameters<typeof normalizeOverviewRealtimeBlock>[0]>(
    withQuery(coworkerUsagePath('/overview/realtime'), params),
    { signal: options.signal },
  );
  return normalizeOverviewRealtimeBlock(payload, options.window);
}

export function fetchCoworkerAnalysis(request: UsageRangeRequest, signal?: AbortSignal): Promise<AnalysisResponse> {
  return getJSON(withQuery(coworkerUsagePath('/analysis'), buildUsageRangeParams(request)), { signal });
}

export function fetchCoworkerAnalysisLatency(request: UsageRangeRequest, signal?: AbortSignal): Promise<AnalysisLatencyDiagnostics> {
  return getJSON(withQuery(coworkerUsagePath('/analysis/latency'), buildUsageRangeParams(request)), { signal });
}

export function fetchCoworkerUsageEvents(request: UsageRangeRequest | undefined, signal?: AbortSignal, options?: FetchUsageEventsOptions): Promise<UsageEventsResponse> {
  const params = buildUsageEventsParams(request, options);
  // The shared builder forwards api_key_id from caller options; a coworker read never carries one.
  params.delete('api_key_id');
  return getJSON(withQuery(coworkerUsagePath('/events'), params), { signal });
}

export function fetchCoworkerUsageEventModelFilterOptions(signal?: AbortSignal): Promise<UsageEventModelFilterOptionsResponse> {
  return getJSON(coworkerUsagePath('/events/filters/models'), { signal, cache: 'no-store' });
}

export function fetchCoworkerUsageEventSourceFilterOptions(signal?: AbortSignal): Promise<UsageEventSourceFilterOptionsResponse> {
  return getJSON(coworkerUsagePath('/events/filters/sources'), { signal, cache: 'no-store' });
}

export function fetchCoworkerUsageSessions(request: UsageRangeRequest, options: Pick<FetchUsageSessionsOptions, 'cursor' | 'signal'> = {}): Promise<UsageSessionsResponse> {
  const params = buildUsageRangeParams(request);
  if (options.cursor) params.set('cursor', options.cursor);
  return getJSON(withQuery(coworkerUsagePath('/sessions'), params), { signal: options.signal, cache: 'no-store' });
}

export interface CoworkerCostCoverageResponse {
  requests: number;
  cost_covered: number;
  cost_unknown_count: number;
  cost_provisional_count: number;
  cost_pending_count: number;
  sync: SyncFreshness;
}

// Same range as the overview; unknown counts include pending rows.
export function fetchCoworkerCostCoverage(request: UsageRangeRequest, signal?: AbortSignal): Promise<CoworkerCostCoverageResponse> {
  return getJSON(withQuery(coworkerUsagePath('/cost-coverage'), buildUsageRangeParams(request)), { signal });
}

export function fetchCoworkerStatus(signal?: AbortSignal): Promise<CoworkerStatusResponse> {
  return getJSON(coworkerUsagePath('/status'), { signal });
}

export function fetchCoworkerModels(signal?: AbortSignal): Promise<CoworkerModelsResponse> {
  return getJSON(coworkerUsagePath('/models'), { signal, cache: 'no-store' });
}
