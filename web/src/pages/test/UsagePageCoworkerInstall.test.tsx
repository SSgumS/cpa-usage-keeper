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
  fetchPricingModels: vi.fn(),
  fetchPricingModelOptions: vi.fn(),
  fetchPricingSync: vi.fn(),
  fetchCurrentPricingRecalculation: vi.fn(),
  fetchUsageEvents: vi.fn(),
  openUsageEventsLive: vi.fn(),
  fetchAnalysis: vi.fn(),
  fetchAnalysisLatency: vi.fn(),
  fetchAnalysisSubscriptionQuotas: vi.fn(),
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

const coworkerInstallStatus = {
  running: true,
  sync_running: true,
  timezone: 'America/New_York',
  coworker_install: true,
  read_only: true,
  coworker_sync: {
    state: 'fresh',
    stale: false,
    source_available: true,
    last_attempt_at: '2026-12-25T12:00:00Z',
    last_error_class: '',
    tables: [
      { name: 'cpa_api_keys', last_success_at: '2026-12-25T12:00:00Z', state: 'fresh', error_class: '' },
      { name: 'usage_identities', last_success_at: '2026-12-25T11:00:00Z', state: 'fresh', error_class: '' },
    ],
    pricing: { fetched_at: '2026-12-25T11:30:00Z', stale: false },
  },
} as unknown as StatusResponse

const modelsWithPrices = {
  object: 'list',
  data: [{ id: 'model-a', owned_by: 'openai' }],
  prices: { state: 'ok', items: [{ provider: 'openai', model: 'model-a', state: 'priced', price: { input: 1_000_000, output: 2_000_000 } }] },
}

describe('UsagePage on a coworker install', () => {
  let container: HTMLDivElement
  let root: Root

  beforeEach(async () => {
    globalThis.IS_REACT_ACT_ENVIRONMENT = true
    await i18n.changeLanguage('en')
    localStorage.clear()
    window.history.replaceState(null, '', '/models')
    api.fetchStatus.mockReset().mockResolvedValue(coworkerInstallStatus)
    api.fetchAvailableModels.mockReset().mockResolvedValue(modelsWithPrices)
    api.fetchPricingModels.mockReset().mockResolvedValue({ models: [], config_revision: 1 })
    api.fetchPricingModelOptions.mockReset().mockResolvedValue({ models: [] })
    api.fetchPricingSync.mockReset()
    api.fetchCurrentPricingRecalculation.mockReset().mockResolvedValue(null)
    api.fetchUsageEvents.mockReset().mockResolvedValue(requestEventsBaselinePage({ events: [], total_count: 0, page: 1, page_size: 50, total_pages: 0, has_more: false, next_cursor: undefined }))
    api.openUsageEventsLive.mockReset().mockImplementation(async (_request, _options, signal) => requestEventsLiveReady(signal))
    api.fetchAnalysis.mockReset().mockResolvedValue({
      granularity: 'hourly', timezone: 'America/New_York', token_usage: [],
      api_key_composition: [], model_composition: [], credentials_composition: [], ai_provider_composition: [],
      cost_summary: { total_cost_usd: 0, cost_available: true }, model_efficiency: [],
      heatmap: { api_keys: [], api_key_labels: {}, models: [], cells: [] },
    })
    api.fetchAnalysisLatency.mockReset().mockResolvedValue({ total_points: 0 })
    api.fetchAnalysisSubscriptionQuotas.mockReset().mockResolvedValue({ generated_at: '2026-12-01T00:00:00Z', timezone: 'America/New_York', items: [] })
    container = document.createElement('div')
    document.body.appendChild(container)
    root = createRoot(container)
  })

  afterEach(async () => {
    await act(async () => root.unmount())
    container.remove()
    vi.restoreAllMocks()
    vi.unstubAllGlobals()
  })

  const keeperLogsLink = () => container.querySelector('a[href$="/keeper-logs"]')
  const requestedKeeperLogs = () => vi.mocked(fetch).mock.calls.filter(([input]) => String(input).includes('/keeper-logs')).length

  it('serves the Keeper Logs tab and reloads it from the Refresh button', async () => {
    vi.stubGlobal('fetch', vi.fn(async () => Response.json({ state: 'empty', lines: [], older: null, newer: '', more: false, reset: false })))
    window.history.replaceState(null, '', '/keeper-logs')
    await act(async () => root.render(<UsagePage />))
    expect(keeperLogsLink()?.textContent).toBe('Keeper Logs')
    expect(container.textContent).toContain('No log files yet')
    const before = requestedKeeperLogs()
    await act(async () => container.querySelector<HTMLButtonElement>('button[aria-label="Refresh"]')!.click())
    expect(requestedKeeperLogs()).toBe(before + 1)
  })

  it('has no Keeper Logs tab on a main install and leaves its path', async () => {
    // The overview this lands on reads endpoints the module mock leaves real.
    vi.stubGlobal('fetch', vi.fn(async () => Response.json({}, { status: 503 })))
    api.fetchStatus.mockResolvedValue({ ...coworkerInstallStatus, coworker_install: false, read_only: false, coworker_sync: undefined })
    window.history.replaceState(null, '', '/keeper-logs')
    await act(async () => root.render(<UsagePage />))
    expect(keeperLogsLink()).toBeNull()
    expect(window.location.pathname).toBe('/')
  })

  it('shows the catalog with Credit Manager prices and no editable pricing on the models tab', async () => {
    await act(async () => root.render(<UsagePage />))
    const catalog = container.querySelector<HTMLElement>('section[aria-label="Models"]')
    expect(catalog?.textContent).toContain('model-a')
    expect(catalog?.textContent).toContain('Prices from Credit Manager')
    expect(catalog?.textContent).toContain('$1.00')
    expect(container.querySelector('section[aria-label="Model Pricing Settings"]')).toBeNull()
    expect(api.fetchPricingModels).not.toHaveBeenCalled()
    expect(api.fetchPricingModelOptions).not.toHaveBeenCalled()
  })

  it('shows the healthy sync line with per-table, error-class and price detail', async () => {
    await act(async () => root.render(<UsagePage />))
    const banner = container.querySelector<HTMLElement>('[role="status"]')
    expect(banner?.textContent).toContain('Synced from main')
    const details = container.querySelector<HTMLDetailsElement>('details[data-sync-details]')
    expect(details?.textContent).toContain('cpa_api_keys')
    expect(details?.textContent).toContain('Prices fetched')
  })

  it('names a failed table in the warning and shows its error class, not the raw error', async () => {
    api.fetchStatus.mockResolvedValue({
      ...coworkerInstallStatus,
      coworker_sync: {
        ...coworkerInstallStatus.coworker_sync,
        tables: [
          { name: 'cpa_api_keys', last_success_at: '2026-12-25T12:00:00Z', state: 'fresh', error_class: '' },
          { name: 'usage_identities', last_success_at: '2026-12-25T11:00:00Z', state: 'failed', error_class: 'unknown_source_schema' },
        ],
      },
    })
    await act(async () => root.render(<UsagePage />))
    const banner = container.querySelector<HTMLElement>('[role="status"]')
    expect(banner?.textContent).toContain('1 table(s) failed to sync')
    expect(banner?.textContent).not.toContain('Synced from main')
    expect(container.querySelector('details[data-sync-details]')?.textContent).toContain('unknown_source_schema')
  })
})
