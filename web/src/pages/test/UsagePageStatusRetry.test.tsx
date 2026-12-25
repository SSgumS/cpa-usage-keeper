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

const adminStatus = {
  running: true, sync_running: false, timezone: 'UTC', coworker_install: false, read_only: false,
} as unknown as StatusResponse

describe('admin status read on an incumbent install', () => {
  let container: HTMLDivElement
  let root: Root

  beforeEach(async () => {
    globalThis.IS_REACT_ACT_ENVIRONMENT = true
    await i18n.changeLanguage('en')
    localStorage.clear()
    window.history.replaceState(null, '', '/models')
    api.fetchStatus.mockReset()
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

  // A single failed status read must not leave the page without its controls until
  // reload: the status is read again after a short delay.
  it('retries a failed status read until the status arrives', async () => {
    api.fetchStatus
      .mockRejectedValueOnce(new Error('network down'))
      .mockResolvedValue(adminStatus)

    await act(async () => root.render(<UsagePage />))
    expect(api.fetchStatus.mock.calls.length).toBe(1)

    await act(async () => { await new Promise((resolve) => setTimeout(resolve, 1500)) })
    expect(api.fetchStatus.mock.calls.length).toBeGreaterThanOrEqual(2)
  })

  // Until a status answer arrives the install is unknown, so the import button must stay hidden like the other write controls.
  it('keeps the events import button hidden until the status answers', async () => {
    api.fetchStatus.mockReturnValue(new Promise(() => undefined))
    window.history.replaceState(null, '', '/request-events')

    await act(async () => root.render(<UsagePage />))
    await act(async () => undefined)
    expect(container.querySelector('[data-request-events-import-trigger="true"]')).toBeNull()
  })
})
