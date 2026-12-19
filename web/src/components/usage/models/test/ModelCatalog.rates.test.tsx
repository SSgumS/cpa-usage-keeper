// @vitest-environment happy-dom
import { act, createRef, forwardRef } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import i18n from '@/i18n'
import { ApiError } from '@/lib/api'
import type { CoworkerModelsResponse } from '@/lib/coworkerUsageApi'
import { ModelCatalog as ModelCatalogView, type ModelCatalogHandle } from '../ModelCatalog'
import { useModelCatalogData } from '../useModelCatalogData'
import { buildModelPriceCatalog, formatMicroUSDPerImage, formatMicroUSDPerMillion, MODEL_CATALOG_PREFERENCES_KEY } from '../modelCatalogUtils'

const mocks = vi.hoisted(() => ({ fetchCoworkerModels: vi.fn(), fetchAvailableModels: vi.fn() }))
vi.mock('@/lib/coworkerUsageApi', async (original) => ({ ...await original<typeof import('@/lib/coworkerUsageApi')>(), fetchCoworkerModels: mocks.fetchCoworkerModels }))
vi.mock('@/lib/api', async (original) => ({ ...await original<typeof import('@/lib/api')>(), fetchAvailableModels: mocks.fetchAvailableModels }))

const catalogPayload = (prices: CoworkerModelsResponse['prices']): CoworkerModelsResponse => ({
  object: 'list',
  data: [
    { id: 'gpt-4o', owned_by: 'openai' },
    { id: 'free-model', owned_by: '' },
    { id: 'no-rate-model', owned_by: 'custom' },
  ] as CoworkerModelsResponse['data'],
  prices,
})

const CoworkerCatalog = forwardRef<ModelCatalogHandle>(function CoworkerCatalog(_props, ref) {
  const catalog = useModelCatalogData({ transport: 'coworker' })
  return <ModelCatalogView ref={ref} catalog={catalog} coworker />
})

describe('coworker model catalog rates', () => {
  let container: HTMLDivElement
  let root: Root
  const ref = createRef<ModelCatalogHandle>()

  beforeEach(async () => {
    globalThis.IS_REACT_ACT_ENVIRONMENT = true
    await i18n.changeLanguage('en')
    localStorage.clear()
    mocks.fetchCoworkerModels.mockReset()
    mocks.fetchAvailableModels.mockReset()
    container = document.createElement('div')
    document.body.appendChild(container)
    root = createRoot(container)
  })
  afterEach(async () => {
    await act(async () => root.unmount())
    container.remove()
    vi.restoreAllMocks()
  })

  const ids = () => [...container.querySelectorAll('h3')].map((node) => node.textContent)
  const rates = () => [...container.querySelectorAll<HTMLElement>('[data-rate-state]')].map((node) => node.dataset.rateState)
  const text = () => container.textContent ?? ''

  it('uses the coworker catalog endpoint and never the Admin catalog endpoint', async () => {
    mocks.fetchCoworkerModels.mockResolvedValue(catalogPayload({ state: 'ok', items: [] }))
    await act(async () => root.render(<CoworkerCatalog ref={ref} />))
    expect(mocks.fetchCoworkerModels).toHaveBeenCalledTimes(1)
    expect(mocks.fetchAvailableModels).not.toHaveBeenCalled()
  })

  it('shows the full catalog and matches rates by model id, with free distinct from unavailable', async () => {
    mocks.fetchCoworkerModels.mockResolvedValue(catalogPayload({
      state: 'ok',
      items: [
        { provider: 'openai', model: 'gpt-4o', state: 'priced', price: { input: 2500000, output: 10000000 } },
        { provider: '', model: 'free-model', state: 'free' },
        { provider: 'custom', model: 'some-other-model', state: 'priced', price: { input: 1, output: 1 } },
      ],
    }))
    await act(async () => root.render(<CoworkerCatalog ref={ref} />))
    expect(ids()).toEqual(['free-model', 'gpt-4o', 'no-rate-model'])
    expect(rates()).toEqual(['free', 'priced', 'unavailable'])
    expect(text()).toContain('$2.50')
    expect(text()).toContain('$10.00')
    expect(text()).toContain('Free')
    expect(text()).toContain('Rate unavailable')
  })

  it('keeps the catalog visible with an explicit notice when the rate lookup is unavailable', async () => {
    mocks.fetchCoworkerModels.mockResolvedValue(catalogPayload({ state: 'unavailable', items: [] }))
    await act(async () => root.render(<CoworkerCatalog ref={ref} />))
    expect(ids()).toEqual(['free-model', 'gpt-4o', 'no-rate-model'])
    expect(text()).toContain('Rates are unavailable. The model list is still current.')
    expect(rates()).toEqual(['unavailable', 'unavailable', 'unavailable'])
    expect(text()).not.toContain('Free')
  })

  it('shows a catalog failure with retry instead of a rate table when the catalog endpoint is down', async () => {
    mocks.fetchCoworkerModels.mockRejectedValue(new ApiError('busy', 503))
    await act(async () => root.render(<CoworkerCatalog ref={ref} />))
    expect(ids()).toEqual([])
    expect(container.querySelector('[role="alert"]')?.textContent).toContain('Could not load the CPA model catalog.')
    expect([...container.querySelectorAll('button')].some((button) => button.textContent?.includes('Retry'))).toBe(true)
  })

  it('shows cached, reasoning, per-image and tier rates from the wire in expandable detail', async () => {
    mocks.fetchCoworkerModels.mockResolvedValue(catalogPayload({
      state: 'ok',
      items: [
        {
          provider: 'openai',
          model: 'gpt-4o',
          state: 'priced',
          price: { input: 2500000, output: 10000000, reasoning: 10000000, cached: 1250000, cache_read: 1250000, cache_creation: 3000000 },
          tiers: [{ kind: 'context', label: 'Over 200K', threshold: 200000, service: 'priority', price: { input: 5000000, output: 20000000, cache_read: 500000 } }],
        },
        { provider: 'custom', model: 'no-rate-model', state: 'priced', price: { input: 0, output: 0, per_image: 40000, billing_mode: 'per_image' } },
      ],
    }))
    await act(async () => root.render(<CoworkerCatalog ref={ref} />))
    expect(container.querySelectorAll('details')).toHaveLength(2)
    expect(text()).toContain('Cached input$1.25')
    expect(text()).toContain('Reasoning$10.00')
    expect(text()).toContain('Cache write$3.00')
    expect(text()).toContain('Tiered pricing')
    expect(text()).toContain('Over 200K (threshold 200,000) · priority')
    expect(text()).toContain('Cache read $0.50')
    expect(text()).toContain('Per image$0.0400')
  })

  it('keeps the provider filter in component state and never reads or writes the Admin preference', async () => {
    localStorage.setItem(MODEL_CATALOG_PREFERENCES_KEY, JSON.stringify({ version: 1, providerFilter: 'openai' }))
    const setItem = vi.spyOn(Storage.prototype, 'setItem')
    mocks.fetchCoworkerModels.mockResolvedValue(catalogPayload({ state: 'ok', items: [] }))
    await act(async () => root.render(<CoworkerCatalog ref={ref} />))
    expect(ids()).toEqual(['free-model', 'gpt-4o', 'no-rate-model'])

    const openai = [...container.querySelectorAll('button')].find((button) => button.textContent?.includes('OpenAI'))
    expect(openai).toBeDefined()
    await act(async () => openai?.click())
    expect(ids()).toEqual(['gpt-4o'])
    expect(setItem.mock.calls.some(([key]) => key === MODEL_CATALOG_PREFERENCES_KEY)).toBe(false)
  })

  it('exposes no pricing, sync or edit controls on the coworker catalog', async () => {
    mocks.fetchCoworkerModels.mockResolvedValue(catalogPayload({ state: 'ok', items: [] }))
    await act(async () => root.render(<CoworkerCatalog ref={ref} />))
    const labels = [...container.querySelectorAll('button')].map((button) => button.textContent ?? '')
    expect(labels.some((label) => /edit|save|delete|sync|recalc|apply/i.test(label))).toBe(false)
  })
})

describe('model price catalog helpers', () => {
  it('maps price items by the catalog model id and reports the lookup state', () => {
    const catalog = buildModelPriceCatalog({ state: 'ok', items: [{ provider: 'openai', model: 'gpt-4o', state: 'free' }] })
    expect(catalog.state).toBe('ok')
    expect(catalog.items.get('gpt-4o')?.state).toBe('free')
    expect(catalog.items.get('missing')).toBeUndefined()
  })

  it('formats micro-USD per million tokens as dollars', () => {
    expect(formatMicroUSDPerMillion(2500000)).toBe('$2.50')
    expect(formatMicroUSDPerMillion(0)).toBe('$0.00')
  })

  it('formats per-image micro-USD with four decimals', () => {
    expect(formatMicroUSDPerImage(40000)).toBe('$0.0400')
  })
})
