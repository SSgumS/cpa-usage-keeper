import { useCallback, useEffect, useRef, useState } from 'react';
import { ApiError } from '../../lib/api';

// Visibility-aware, cancellation-safe polling for the coworker surface.
// Same mechanics as the key-viewer pages: the interval pauses while the
// tab is hidden, a becoming-visible event refetches immediately, in-flight
// requests never overlap (a new tick is skipped while one is running, and
// dependency changes abort the previous request), and unmount aborts.
export interface CoworkerResource<T> {
  data: T | null;
  initialLoading: boolean;
  refreshing: boolean;
  error: string;
  refresh: () => void;
}

interface UseCoworkerResourceOptions {
  intervalMs: number;
  refreshNonce?: number;
  onAuthRequired?: () => void;
  deps?: readonly unknown[];
}

export function useCoworkerResource<T>(
  load: (signal: AbortSignal) => Promise<T>,
  { intervalMs, refreshNonce = 0, onAuthRequired, deps = [] }: UseCoworkerResourceOptions,
): CoworkerResource<T> {
  const [data, setData] = useState<T | null>(null);
  const [initialLoading, setInitialLoading] = useState(true);
  const [refreshing, setRefreshing] = useState(false);
  const [error, setError] = useState('');
  const controllerRef = useRef<AbortController | null>(null);
  const callbacksRef = useRef({ load, onAuthRequired });
  callbacksRef.current = { load, onAuthRequired };
  const [reloadToken, setReloadToken] = useState(0);

  const refresh = useCallback(() => setReloadToken((token) => token + 1), []);

  useEffect(() => {
    let disposed = false;

    const run = () => {
      if (disposed) return;
      if (controllerRef.current) {
        // Never overlap in-flight requests; the next tick retries.
        return;
      }
      const controller = new AbortController();
      controllerRef.current = controller;
      setRefreshing(true);
      setError('');
      callbacksRef.current.load(controller.signal)
        .then((next) => {
          if (disposed || controller.signal.aborted) return;
          setData(next);
          setInitialLoading(false);
        })
        .catch((nextError: unknown) => {
          if (disposed || controller.signal.aborted) return;
          if (nextError instanceof ApiError && nextError.status === 401) {
            callbacksRef.current.onAuthRequired?.();
            return;
          }
          setError(nextError instanceof Error ? nextError.message : 'load failed');
          setInitialLoading(false);
        })
        .finally(() => {
          if (controllerRef.current === controller) {
            controllerRef.current = null;
            if (!disposed) setRefreshing(false);
          }
        });
    };

    const abortInFlight = () => {
      controllerRef.current?.abort();
      controllerRef.current = null;
    };

    // Dependency changes replace the in-flight request instead of skipping.
    abortInFlight();
    run();

    const refreshIfVisible = () => {
      if (typeof document !== 'undefined' && document.visibilityState === 'hidden') return;
      run();
    };
    const timer = window.setInterval(refreshIfVisible, intervalMs);
    const handleVisibilityChange = () => {
      if (document.visibilityState === 'hidden') return;
      abortInFlight();
      run();
    };
    document.addEventListener('visibilitychange', handleVisibilityChange);

    return () => {
      disposed = true;
      window.clearInterval(timer);
      document.removeEventListener('visibilitychange', handleVisibilityChange);
      abortInFlight();
    };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [intervalMs, refreshNonce, reloadToken, ...deps]);

  return { data, initialLoading, refreshing, error, refresh };
}
