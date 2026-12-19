// @vitest-environment happy-dom
import { act, createRef, forwardRef, useImperativeHandle } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import type { CoworkerModelsResponse } from '@/lib/coworkerUsageApi'
import { useModelCatalogData, type ModelCatalogData } from '../useModelCatalogData'

const mocks = vi.hoisted(() => ({ fetchCoworkerModels: vi.fn(), fetchAvailableModels: vi.fn() }))
vi.mock('@/lib/coworkerUsageApi', async (original) => ({ ...await original<typeof import('@/lib/coworkerUsageApi')>(), fetchCoworkerModels: mocks.fetchCoworkerModels }))
vi.mock('@/lib/api', async (original) => ({ ...await original<typeof import('@/lib/api')>(), fetchAvailableModels: mocks.fetchAvailableModels }))

const THREE_MINUTES = 3 * 60_000
const coworkerPayload = { object: 'list', data: [], prices: { state: 'ok', items: [] } } as unknown as CoworkerModelsResponse

type ProbeProps = Parameters<typeof useModelCatalogData>[0]
const Probe = forwardRef<ModelCatalogData, ProbeProps>(function Probe(props, ref) {
  const catalog = useModelCatalogData(props)
  useImperativeHandle(ref, () => catalog, [catalog])
  return null
})

const probe = createRef<ModelCatalogData>()
let container: HTMLDivElement
let root: Root
let visibility: DocumentVisibilityState = 'visible'

const coworkerCalls = () => mocks.fetchCoworkerModels.mock.calls.length
const adminCalls = () => mocks.fetchAvailableModels.mock.calls.length
const advance = async (ms: number) => { await act(async () => { vi.advanceTimersByTime(ms) }) }
const setVisibility = async (state: DocumentVisibilityState) => {
  visibility = state
  await act(async () => { document.dispatchEvent(new Event('visibilitychange')) })
}
const renderProbe = async (props: ProbeProps) => {
  await act(async () => { root.render(<Probe ref={probe} {...props} />) })
}

describe('models catalog polling', () => {
  beforeEach(() => {
    globalThis.IS_REACT_ACT_ENVIRONMENT = true
    vi.useFakeTimers()
    visibility = 'visible'
    Object.defineProperty(document, 'visibilityState', { configurable: true, get: () => visibility })
    mocks.fetchCoworkerModels.mockReset()
    mocks.fetchCoworkerModels.mockResolvedValue(coworkerPayload)
    mocks.fetchAvailableModels.mockReset()
    mocks.fetchAvailableModels.mockResolvedValue({ object: 'list', data: [] })
    container = document.createElement('div')
    document.body.appendChild(container)
    root = createRoot(container)
  })

  afterEach(async () => {
    await act(async () => root.unmount())
    container.remove()
    vi.useRealTimers()
    delete (document as { visibilityState?: DocumentVisibilityState }).visibilityState
  })

  it('polls the coworker catalog every three minutes while the tab is visible', async () => {
    await renderProbe({ transport: 'coworker', pollIntervalMs: THREE_MINUTES })
    expect(coworkerCalls()).toBe(1)
    await advance(THREE_MINUTES - 1)
    expect(coworkerCalls()).toBe(1)
    await advance(1)
    expect(coworkerCalls()).toBe(2)
    await advance(THREE_MINUTES)
    expect(coworkerCalls()).toBe(3)
  })

  it('pauses polling while the page is hidden and resumes with one catch-up read when visible', async () => {
    await renderProbe({ transport: 'coworker', pollIntervalMs: THREE_MINUTES })
    await setVisibility('hidden')
    await advance(THREE_MINUTES * 2)
    expect(coworkerCalls()).toBe(1)

    await setVisibility('visible')
    expect(coworkerCalls()).toBe(2)
    await advance(THREE_MINUTES)
    expect(coworkerCalls()).toBe(3)
  })

  it('stops polling once the models tab unmounts', async () => {
    await renderProbe({ transport: 'coworker', pollIntervalMs: THREE_MINUTES })
    await act(async () => root.unmount())
    root = createRoot(container)
    await advance(THREE_MINUTES * 3)
    expect(coworkerCalls()).toBe(1)
  })

  it('does not poll or read while the models tab is disabled', async () => {
    await renderProbe({ enabled: false, transport: 'coworker', pollIntervalMs: THREE_MINUTES })
    await advance(THREE_MINUTES * 2)
    expect(coworkerCalls()).toBe(0)
  })

  it('keeps the manual refresh path available between polls', async () => {
    await renderProbe({ transport: 'coworker', pollIntervalMs: THREE_MINUTES })
    await act(async () => { await probe.current?.refresh() })
    expect(coworkerCalls()).toBe(2)
  })

  it('re-enabling the tab within one interval reads nothing and resumes the cadence from the switch', async () => {
    await renderProbe({ transport: 'coworker', pollIntervalMs: THREE_MINUTES })
    await renderProbe({ enabled: false, transport: 'coworker', pollIntervalMs: THREE_MINUTES })
    await advance(2 * 60_000)
    await renderProbe({ transport: 'coworker', pollIntervalMs: THREE_MINUTES })
    expect(coworkerCalls()).toBe(1)
    await advance(THREE_MINUTES - 1)
    expect(coworkerCalls()).toBe(1)
    await advance(1)
    expect(coworkerCalls()).toBe(2)
  })

  it('re-enabling the tab after a full interval reads exactly once, then resumes polling', async () => {
    await renderProbe({ transport: 'coworker', pollIntervalMs: THREE_MINUTES })
    await renderProbe({ enabled: false, transport: 'coworker', pollIntervalMs: THREE_MINUTES })
    await advance(THREE_MINUTES)
    await renderProbe({ transport: 'coworker', pollIntervalMs: THREE_MINUTES })
    expect(coworkerCalls()).toBe(2)
    await advance(THREE_MINUTES - 1)
    expect(coworkerCalls()).toBe(2)
    await advance(1)
    expect(coworkerCalls()).toBe(3)
  })

  it('re-enabling while hidden defers the single catch-up read until the page is visible', async () => {
    await renderProbe({ transport: 'coworker', pollIntervalMs: THREE_MINUTES })
    await renderProbe({ enabled: false, transport: 'coworker', pollIntervalMs: THREE_MINUTES })
    await setVisibility('hidden')
    await advance(THREE_MINUTES * 2)
    await renderProbe({ transport: 'coworker', pollIntervalMs: THREE_MINUTES })
    expect(coworkerCalls()).toBe(1)
    await setVisibility('visible')
    expect(coworkerCalls()).toBe(2)
    await advance(THREE_MINUTES)
    expect(coworkerCalls()).toBe(3)
  })

  it('retries a failed initial load once when the page returns to visible after a full interval', async () => {
    mocks.fetchCoworkerModels.mockRejectedValueOnce(new Error('unavailable'))
    await renderProbe({ transport: 'coworker', pollIntervalMs: THREE_MINUTES })
    expect(coworkerCalls()).toBe(1)
    expect(probe.current?.error).toBe(true)
    await setVisibility('hidden')
    await advance(THREE_MINUTES)
    expect(coworkerCalls()).toBe(1)
    await setVisibility('visible')
    expect(coworkerCalls()).toBe(2)
    expect(probe.current?.error).toBe(false)
    expect(probe.current?.loaded).toBe(true)
    await advance(THREE_MINUTES)
    expect(coworkerCalls()).toBe(3)
  })

  it('does not start a second read on return to visible while the first read is still in flight', async () => {
    mocks.fetchCoworkerModels.mockReturnValueOnce(new Promise(() => {}))
    await renderProbe({ transport: 'coworker', pollIntervalMs: THREE_MINUTES })
    await setVisibility('hidden')
    await advance(THREE_MINUTES * 2)
    await setVisibility('visible')
    expect(coworkerCalls()).toBe(1)
  })

  it('keeps Admin re-enabling free of catch-up reads when no interval is requested', async () => {
    await renderProbe({ transport: 'admin' })
    await renderProbe({ enabled: false, transport: 'admin' })
    await advance(THREE_MINUTES * 2)
    await renderProbe({ transport: 'admin' })
    expect(adminCalls()).toBe(1)
    expect(coworkerCalls()).toBe(0)
  })

  it('never polls the Admin catalog when no interval is requested', async () => {
    await renderProbe({ transport: 'admin' })
    await advance(THREE_MINUTES * 2)
    expect(adminCalls()).toBe(1)
    expect(coworkerCalls()).toBe(0)
  })
})
