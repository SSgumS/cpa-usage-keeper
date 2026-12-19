import { useCallback, useEffect } from 'react';
import { ApiError } from '@/lib/api';
import type { OverviewRealtimeBlock, OverviewRealtimeWindow } from '@/lib/types';
import { USAGE_STATS_STALE_TIME_MS, useUsageStatsStore, type UsageTransport } from '@/stores/useUsageStatsStore';

export interface UseOverviewRealtimeDataReturn {
  realtime: OverviewRealtimeBlock | null;
  loading: boolean;
  error: string;
  loadRealtime: (onLoaded?: (response: OverviewRealtimeBlock) => void) => Promise<void>;
}

export interface UseOverviewRealtimeDataOptions {
  onAuthRequired?: () => void;
  enabled?: boolean;
  apiKeyId?: string;
  realtimeWindow?: OverviewRealtimeWindow;
  transport?: UsageTransport;
}

interface ResolveDisplayRealtimeOptions {
  realtime: OverviewRealtimeBlock | null;
  lastRealtimeQueryKey: string | null;
  lastRealtimeErrorQueryKey?: string | null;
  realtimeQueryKey: string;
}

const realtimeQueryScope = (queryKey: string | null): string | null => {
  if (queryKey === null) return null;
  const separatorIndex = queryKey.lastIndexOf(':');
  return separatorIndex === -1 ? queryKey : queryKey.slice(0, separatorIndex);
};

export function resolveDisplayRealtime({
  realtime,
  lastRealtimeQueryKey,
  lastRealtimeErrorQueryKey,
  realtimeQueryKey,
}: ResolveDisplayRealtimeOptions): OverviewRealtimeBlock | null {
  if (lastRealtimeQueryKey === realtimeQueryKey) return realtime;
  if (lastRealtimeErrorQueryKey === realtimeQueryKey) return null;
  if (realtime && realtimeQueryScope(lastRealtimeQueryKey) === realtimeQueryScope(realtimeQueryKey)) {
    return realtime;
  }
  return null;
}

export function useOverviewRealtimeData(options: UseOverviewRealtimeDataOptions = {}): UseOverviewRealtimeDataReturn {
  const { onAuthRequired, enabled = true, apiKeyId, realtimeWindow, transport = 'admin' } = options;
  const realtime = useUsageStatsStore((state) => state.realtime);
  const loading = useUsageStatsStore((state) => state.realtimeLoading);
  const storeError = useUsageStatsStore((state) => state.realtimeError);
  const lastRealtimeQueryKey = useUsageStatsStore((state) => state.lastRealtimeQueryKey);
  const lastRealtimeErrorQueryKey = useUsageStatsStore((state) => state.lastRealtimeErrorQueryKey);
  const loadUsageStatsRealtime = useUsageStatsStore((state) => state.loadUsageStatsRealtime);
  const realtimeQueryKey = `${transport === 'coworker' ? 'coworker|' : ''}${apiKeyId ?? ''}:${realtimeWindow ?? ''}`;
  const currentRealtime = resolveDisplayRealtime({
    realtime,
    lastRealtimeQueryKey,
    lastRealtimeErrorQueryKey,
    realtimeQueryKey,
  });

  const loadRealtime = useCallback(async (onLoaded?: (response: OverviewRealtimeBlock) => void) => {
    try {
      await loadUsageStatsRealtime({
        force: true,
        staleTimeMs: USAGE_STATS_STALE_TIME_MS,
        apiKeyId,
        realtimeWindow,
        transport,
        onLoaded,
      });
    } catch (error) {
      if (error instanceof ApiError && error.status === 401) {
        onAuthRequired?.();
      }
      throw error;
    }
  }, [apiKeyId, loadUsageStatsRealtime, onAuthRequired, realtimeWindow, transport]);

  useEffect(() => {
    if (!enabled) {
      return;
    }
    void loadUsageStatsRealtime({
      // 页面进入／恢复显示必须实际取数；跨页面不依赖费用标记或广播。
      force: true,
      staleTimeMs: USAGE_STATS_STALE_TIME_MS,
      apiKeyId,
      realtimeWindow,
      transport,
    }).catch((error) => {
      if (error instanceof ApiError && error.status === 401) {
        onAuthRequired?.();
      }
    });
  }, [apiKeyId, enabled, loadUsageStatsRealtime, onAuthRequired, realtimeWindow, transport]);

  return {
    realtime: currentRealtime,
    loading,
    error: lastRealtimeErrorQueryKey === realtimeQueryKey ? storeError || '' : '',
    loadRealtime,
  };
}
