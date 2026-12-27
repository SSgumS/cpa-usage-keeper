// @vitest-environment happy-dom
import { readFileSync } from 'node:fs'
import { resolve } from 'node:path'
import { act, createRef } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { ApiError } from '@/lib/api'
import { KeeperLogsPage, type KeeperLogsHandle } from '../KeeperLogsPage'
import type { KeeperLogPage } from '../keeperLogsApi'

const api = vi.hoisted(() => ({ fetchKeeperLogs: vi.fn() }))
vi.mock('../keeperLogsApi', () => api)
vi.mock('react-i18next', async (importOriginal) => ({
  ...await importOriginal<typeof import('react-i18next')>(),
  useTranslation: () => ({ t: (key: string) => key }),
}))

const logPage = (texts: string[], patch: Partial<KeeperLogPage> = {}): KeeperLogPage => ({
  state: 'ok',
  lines: texts.map((text) => ({ at: `2026-12-26:${text}`, time: '2026-12-26T10:00:00Z', level: 'info', text, truncated: false })),
  older: null, newer: `newer-${texts.at(-1) ?? 'none'}`, more: false, reset: false,
  ...patch,
})

describe('KeeperLogsPage', () => {
  // The theme's warning and error tokens are the same red, so warn needs its own color.
  it('colors warn amber in both themes and leaves error red', () => {
    const styles = readFileSync(resolve(process.cwd(), 'src/features/keeper-logs/KeeperLogsPage.module.scss'), 'utf8')

    expect(styles).toContain("&[data-level='warn'] .level {\n    color: #b45309;")
    expect(styles).toContain(":global([data-theme='dark']) .line[data-level='warn'] .level {\n  color: #fbbf24;")
    expect(styles).toContain("&[data-level='panic'] .level {\n    color: var(--error-color);")
  })

  let container: HTMLDivElement
  let root: Root
  let visibility: DocumentVisibilityState

  beforeEach(() => {
    globalThis.IS_REACT_ACT_ENVIRONMENT = true
    vi.useFakeTimers()
    visibility = 'visible'
    vi.spyOn(document, 'visibilityState', 'get').mockImplementation(() => visibility)
    api.fetchKeeperLogs.mockReset().mockResolvedValue(logPage(['1', '2'], { older: 'older-1' }))
    container = document.createElement('div')
    document.body.appendChild(container)
    root = createRoot(container)
  })

  afterEach(async () => {
    await act(async () => root.unmount())
    container.remove()
    vi.useRealTimers()
    vi.restoreAllMocks()
  })

  const mount = async (onAuthRequired = vi.fn(), ref = createRef<KeeperLogsHandle>()) => {
    await act(async () => root.render(<KeeperLogsPage ref={ref} onAuthRequired={onAuthRequired} />))
  }
  const tick = async (ms = 3000) => act(async () => { await vi.advanceTimersByTimeAsync(ms) })
  const rows = () => [...container.querySelectorAll('[data-log-text]')].map((node) => node.textContent)
  const button = (label: string) => [...container.querySelectorAll('button')].find((node) => node.textContent === label)
  const click = async (label: string) => act(async () => button(label)!.click())
  const lastQuery = () => api.fetchKeeperLogs.mock.lastCall![0]

  it('lists newest first, follows new lines and loads older ones', async () => {
    await mount()
    expect(rows()).toEqual(['2', '1'])

    api.fetchKeeperLogs.mockResolvedValue(logPage(['3']))
    await tick()
    expect(lastQuery()).toEqual({ after: 'newer-2' })
    expect(rows()).toEqual(['3', '2', '1'])

    api.fetchKeeperLogs.mockResolvedValue(logPage(['0']))
    await click('keeper_logs.load_older')
    expect(lastQuery()).toEqual({ before: 'older-1' })
    expect(rows()).toEqual(['3', '2', '1', '0'])
    expect(button('keeper_logs.load_older')).toBeUndefined()
  })

  it('jumps to the newest lines when more than one page is waiting', async () => {
    await mount()
    api.fetchKeeperLogs.mockResolvedValueOnce(logPage(['3'], { more: true })).mockResolvedValueOnce(logPage(['8', '9']))
    await tick()

    expect(lastQuery()).toEqual({})
    expect(rows()).toEqual(['9', '8'])
  })

  it('replaces the lines on reset', async () => {
    await mount()
    api.fetchKeeperLogs.mockResolvedValue(logPage(['7'], { reset: true }))
    await tick()

    expect(rows()).toEqual(['7'])
  })

  it('stops polling while paused or hidden', async () => {
    await mount()
    await click('keeper_logs.pause')
    await tick(9000)
    expect(api.fetchKeeperLogs).toHaveBeenCalledTimes(1)

    await click('keeper_logs.resume')
    expect(api.fetchKeeperLogs).toHaveBeenCalledTimes(2)

    visibility = 'hidden'
    await tick(9000)
    expect(api.fetchKeeperLogs).toHaveBeenCalledTimes(2)

    visibility = 'visible'
    await act(async () => { document.dispatchEvent(new Event('visibilitychange')) })
    expect(api.fetchKeeperLogs).toHaveBeenCalledTimes(3)
  })

  it('reloads on a level change and on refresh', async () => {
    const ref = createRef<KeeperLogsHandle>()
    await mount(vi.fn(), ref)
    api.fetchKeeperLogs.mockResolvedValue(logPage(['5']))
    await click('keeper_logs.filter_error')
    expect(lastQuery()).toEqual({ level: 'error' })
    expect(rows()).toEqual(['5'])

    await act(async () => { await ref.current!.refresh() })
    expect(lastQuery()).toEqual({ level: 'error' })
    expect(api.fetchKeeperLogs).toHaveBeenCalledTimes(3)
  })

  it('shows the logging state', async () => {
    api.fetchKeeperLogs.mockResolvedValue(logPage([], { state: 'disabled', newer: '' }))
    await mount()

    expect(container.textContent).toContain('keeper_logs.disabled')
  })

  const deferred = () => {
    let resolve!: (page: KeeperLogPage) => void
    return { promise: new Promise<KeeperLogPage>((done) => { resolve = done }), resolve }
  }
  const settle = async (pending: ReturnType<typeof deferred>, page: KeeperLogPage) => act(async () => pending.resolve(page))

  it('does not follow while a reload is in flight', async () => {
    const initial = deferred()
    api.fetchKeeperLogs.mockReturnValueOnce(initial.promise)
    await mount()
    await tick(9000)
    expect(api.fetchKeeperLogs).toHaveBeenCalledTimes(1)
    await settle(initial, logPage(['1']))
    expect(rows()).toEqual(['1'])

    const filtered = deferred()
    api.fetchKeeperLogs.mockReturnValueOnce(filtered.promise)
    await click('keeper_logs.filter_error')
    await tick(9000)
    expect(api.fetchKeeperLogs).toHaveBeenCalledTimes(2)
    await settle(filtered, logPage(['5']))
    expect(rows()).toEqual(['5'])
  })

  it('discards a follow that answers after Pause', async () => {
    await mount()
    const pending = deferred()
    api.fetchKeeperLogs.mockReturnValueOnce(pending.promise)
    await tick()
    await click('keeper_logs.pause')
    await settle(pending, logPage(['3'], { more: true }))

    expect(api.fetchKeeperLogs).toHaveBeenCalledTimes(2)
    expect(rows()).toEqual(['2', '1'])
  })

  it('discards a jump to newest that answers after Pause', async () => {
    await mount()
    const jump = deferred()
    api.fetchKeeperLogs.mockResolvedValueOnce(logPage(['3'], { more: true })).mockReturnValueOnce(jump.promise)
    await tick()
    await click('keeper_logs.pause')
    await settle(jump, logPage(['9']))

    expect(rows()).toEqual(['2', '1'])
  })

  it('does not follow while older lines are loading', async () => {
    await mount()
    const older = deferred()
    api.fetchKeeperLogs.mockReturnValueOnce(older.promise).mockResolvedValue(logPage(['9'], { more: true }))
    await click('keeper_logs.load_older')
    await tick(9000)
    expect(api.fetchKeeperLogs).toHaveBeenCalledTimes(2)
    await settle(older, logPage(['0']))

    expect(rows()).toEqual(['2', '1', '0'])
  })

  it('discards a follow that answers while older lines are loading', async () => {
    await mount()
    const poll = deferred()
    const older = deferred()
    api.fetchKeeperLogs.mockReturnValueOnce(poll.promise).mockReturnValueOnce(older.promise)
    await tick()
    await click('keeper_logs.load_older')
    await settle(poll, logPage(['3'], { more: true }))
    await settle(older, logPage(['0']))

    expect(api.fetchKeeperLogs).toHaveBeenCalledTimes(3)
    expect(rows()).toEqual(['2', '1', '0'])
  })

  it('returns to login on a 401', async () => {
    const onAuthRequired = vi.fn()
    api.fetchKeeperLogs.mockRejectedValue(new ApiError('authentication required', 401))
    await mount(onAuthRequired)

    expect(onAuthRequired).toHaveBeenCalled()
  })
})
