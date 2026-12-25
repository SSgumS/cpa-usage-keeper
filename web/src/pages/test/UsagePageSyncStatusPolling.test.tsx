// @vitest-environment happy-dom

import { act } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import i18n from '@/i18n'
import type { StatusResponse } from '@/lib/types'
import { requestEventsBaselinePage, requestEventsLiveReady } from './requestEventsLiveFixture'

const api = vi.hoisted(() => ({
  fetchStatus: vi.fn(),
  fetchAvailableModels: vi.fn(),
  fetchUsageEvents: vi.fn(),
  openUsageEventsLive: vi.fn(),
  fetchAnalysis: vi.fn(),
  fetchAnalysisLatency: vi.fn(),
  fetchAnalysisSubscriptionQuotas: vi.fn(),
  fetchPricingModels: vi.fn(),
  fetchPricingModelOptions: vi.fn(),
  fetchCurrentPricingRecalculation: vi.fn(),
}))

vi.mock('react-chartjs-2', () => ({ Bar: () => null, Chart: () => null, Doughnut: () => null, Line: () => null, Scatter: () => null }))
vi.mock('@/lib/api', async (original) => ({
  ...await original<typeof import('@/lib/api')>(),
  ...api,
  fetchVersion: async () => ({ version: 'test' }),
  fetchCpaApiKeyOptions: async () => ({ options: [] }),
  fetchUsageEventModelFilterOptions: async () => ({ models: [] }),
  fetchUsageEventSourceFilterOptions: async () => ({ sources: [] }),
  fetchCpaApiKeySettings: async () => ({ items: [], hideApiKeyPlaintext: false }),
  fetchAuthSessions: async () => ({ sessions: [] }),
  fetchUsageIdentitiesPage: async () => ({ identities: [], total_count: 0, total_pages: 0, type_counts: [] }),
  fetchUsageQuotaCache: async () => ({ results: [] }),
  fetchUsageQuotaInspectionStatus: async () => ({}),
  fetchQuotaAutoRefreshSettings: async () => ({}),
  fetchUsageQuotaResetCredits: async () => ({}),
}))

import { UsagePage } from '../UsagePage'

const installStatus = (state: 'fresh' | 'stale') => ({
  running: true, sync_running: true, timezone: 'UTC', coworker_install: true, read_only: true,
  coworker_sync: { state, stale: state === 'stale', source_available: true, last_attempt_at: null, tables: [], pricing: { fetched_at: null, stale: false } },
}) as unknown as StatusResponse

describe('admin sync status refresh on a coworker install', () => {
  let container: HTMLDivElement
  let root: Root

  beforeEach(async () => {
    globalThis.IS_REACT_ACT_ENVIRONMENT = true
    await i18n.changeLanguage('en')
    localStorage.clear()
    window.history.replaceState(null, '', '/models')
    api.fetchStatus.mockReset().mockResolvedValue(installStatus('fresh'))
    api.fetchAvailableModels.mockReset().mockResolvedValue({ object: 'list', data: [] })
    api.fetchUsageEvents.mockReset().mockResolvedValue(requestEventsBaselinePage({ events: [], total_count: 0, page: 1, page_size: 50, total_pages: 0, has_more: false, next_cursor: undefined }))
    api.openUsageEventsLive.mockReset().mockImplementation(async (_request, _options, signal) => requestEventsLiveReady(signal))
    api.fetchAnalysis.mockReset().mockResolvedValue({ granularity: 'hourly', timezone: 'UTC', token_usage: [], api_key_composition: [], model_composition: [], credentials_composition: [], ai_provider_composition: [], cost_summary: { total_cost_usd: 0, cost_available: true }, model_efficiency: [], heatmap: { api_keys: [], api_key_labels: {}, models: [], cells: [] } })
    api.fetchAnalysisLatency.mockReset().mockResolvedValue({ total_points: 0 })
    api.fetchPricingModels.mockReset().mockResolvedValue({ models: [], config_revision: 1 })
    api.fetchPricingModelOptions.mockReset().mockResolvedValue({ models: [] })
    api.fetchCurrentPricingRecalculation.mockReset().mockResolvedValue(null)
    api.fetchAnalysisSubscriptionQuotas.mockReset().mockResolvedValue({ generated_at: '2026-12-01T00:00:00Z', timezone: 'UTC', items: [] })
    container = document.createElement('div')
    document.body.appendChild(container)
    root = createRoot(container)
  })

  afterEach(async () => {
    await act(async () => root.unmount())
    container.remove()
    vi.restoreAllMocks()
  })

  it('re-reads the status every minute and shows the newer state', async () => {
    const intervals: Array<{ handler: TimerHandler; delay: number | undefined }> = []
    const setIntervalSpy = vi.spyOn(window, 'setInterval').mockImplementation(((handler: TimerHandler, delay?: number) => {
      intervals.push({ handler, delay })
      return 0
    }) as typeof window.setInterval)
    await act(async () => root.render(<UsagePage />))
    const callsAfterMount = api.fetchStatus.mock.calls.length
    const statusPoll = intervals.find((interval) => interval.delay === 60_000)
    expect(statusPoll).toBeDefined()
    api.fetchStatus.mockResolvedValue(installStatus('stale'))
    await act(async () => { (statusPoll!.handler as () => void)() })
    expect(api.fetchStatus.mock.calls.length).toBe(callsAfterMount + 1)
    await act(async () => undefined)
    expect(container.querySelector('details[data-sync-details]')?.closest('[role="status"]')?.textContent).toContain(i18n.t('coworker.sync.state_stale'))
    setIntervalSpy.mockRestore()
  })
})
