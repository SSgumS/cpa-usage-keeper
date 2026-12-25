import { useCallback, useEffect, useRef, useState } from 'react'
import { ApiError, fetchAvailableModels } from '@/lib/api'
import { fetchCoworkerModels } from '@/lib/coworkerUsageApi'
import type { UsageTransport } from '@/stores/useUsageStatsStore'
import { buildModelPriceCatalog, normalizeCatalog, type CatalogModel, type ModelPriceCatalog } from './modelCatalogUtils'

export interface ModelCatalogData {
  models: CatalogModel[]
  loading: boolean
  loaded: boolean
  error: boolean
  refresh: () => Promise<void>
  // Present only for the coworker transport, where effective rates are read alongside the catalog.
  prices: ModelPriceCatalog | null
}

// Polling is opt-in: only the coworker models tab passes an interval, and only while that tab is visible.
export function useModelCatalogData({ enabled = true, onAuthRequired, transport = 'admin', pollIntervalMs }: { enabled?: boolean; onAuthRequired?: () => void; transport?: UsageTransport; pollIntervalMs?: number } = {}): ModelCatalogData {
  const [models, setModels] = useState<CatalogModel[]>([])
  const [prices, setPrices] = useState<ModelPriceCatalog | null>(null)
  const [loading, setLoading] = useState(true)
  const [loaded, setLoaded] = useState(false)
  const [error, setError] = useState(false)
  const loadedRef = useRef(false)
  const lastAttemptAtRef = useRef(0)
  const request = useRef<AbortController | null>(null)
  const onAuthRequiredRef = useRef(onAuthRequired)

  useEffect(() => { onAuthRequiredRef.current = onAuthRequired }, [onAuthRequired])

  const refresh = useCallback(async () => {
    request.current?.abort()
    const controller = new AbortController()
    request.current = controller
    lastAttemptAtRef.current = Date.now()
    setLoading(true)
    setError(false)
    try {
      if (transport === 'coworker') {
        const result = await fetchCoworkerModels(controller.signal)
        if (controller.signal.aborted) return
        setModels(normalizeCatalog(result.data))
        setPrices(buildModelPriceCatalog(result.prices))
      } else {
        const result = await fetchAvailableModels(controller.signal)
        if (controller.signal.aborted) return
        setModels(normalizeCatalog(result.data))
        setPrices(result.prices ? buildModelPriceCatalog(result.prices) : null)
      }
      loadedRef.current = true
      setLoaded(true)
    } catch (failure) {
      if (controller.signal.aborted) return
      if (failure instanceof ApiError && failure.status === 401) onAuthRequiredRef.current?.()
      setError(true)
    } finally {
      if (request.current === controller) request.current = null
      if (!controller.signal.aborted) setLoading(false)
    }
  }, [transport])

  // 切走时取消未完成的读取；成功加载过的目录留在页面内，切回时不再做首次读取。
  useEffect(() => {
    if (enabled && !loadedRef.current) void refresh()
    else if (!enabled && loadedRef.current) setLoading(false)
    return () => request.current?.abort()
  }, [enabled, refresh])

  // Hidden or unmounted pages stop polling. Re-enabling or returning to a visible page reads once when a loaded catalog is at least one interval old.
  useEffect(() => {
    if (!enabled || !pollIntervalMs) return
    const interval = pollIntervalMs
    let timer: ReturnType<typeof setInterval> | undefined
    const stop = () => {
      if (timer !== undefined) clearInterval(timer)
      timer = undefined
    }
    const start = () => {
      stop()
      timer = setInterval(() => void refresh(), interval)
    }
    const refreshIfStale = () => {
      const inFlight = request.current !== null && !request.current.signal.aborted
      if (!inFlight && Date.now() - lastAttemptAtRef.current >= interval) void refresh()
    }
    const handleVisibilityChange = () => {
      if (document.visibilityState !== 'visible') {
        stop()
        return
      }
      refreshIfStale()
      start()
    }
    if (document.visibilityState === 'visible') {
      refreshIfStale()
      start()
    }
    document.addEventListener('visibilitychange', handleVisibilityChange)
    return () => {
      stop()
      document.removeEventListener('visibilitychange', handleVisibilityChange)
    }
  }, [enabled, pollIntervalMs, refresh])

  return { models, loading, loaded, error, refresh, prices }
}
