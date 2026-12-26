import { describe, expect, it } from 'vitest'
import type { KeeperLogLine, KeeperLogPage } from '../keeperLogsApi'
import { MAX_LOG_LINES, appendNewer, groupLines, prependOlder, windowFromPage } from '../logWindow'

const line = (offset: number, text = `m${offset}`, level = 'info'): KeeperLogLine => ({
  at: `2026-12-26:${offset}`, time: `2026-12-26T10:00:${String(offset % 60).padStart(2, '0')}Z`, level, text, truncated: false,
})
const page = (lines: KeeperLogLine[], patch: Partial<KeeperLogPage> = {}): KeeperLogPage => ({
  state: 'ok', lines, older: null, newer: '2026-12-26:999', more: false, reset: false, ...patch,
})
const range = (from: number, count: number) => Array.from({ length: count }, (_, index) => line(from + index))

describe('keeper log window', () => {
  it('merges followed and older lines without duplicates', () => {
    let window = windowFromPage(page([line(2), line(3)], { older: '2026-12-26:2', newer: '2026-12-26:4' }))
    window = appendNewer(window, page([line(3), line(4)], { newer: '2026-12-26:5' }))
    window = prependOlder(window, page([line(1), line(2)]))

    expect(window.lines.map((item) => item.text)).toEqual(['m1', 'm2', 'm3', 'm4'])
    expect(window.older).toBeNull()
    expect(window.newer).toBe('2026-12-26:5')
  })

  it('keeps the newest lines and moves the older position when trimming', () => {
    const window = appendNewer(windowFromPage(page(range(0, MAX_LOG_LINES))), page(range(MAX_LOG_LINES, 5)))

    expect(window.lines).toHaveLength(MAX_LOG_LINES)
    expect(window.lines[0].text).toBe('m5')
    expect(window.older).toBe('2026-12-26:5')

    const full = prependOlder(windowFromPage(page(range(10, MAX_LOG_LINES - 2), { older: '2026-12-26:10' })), page(range(5, 5), { older: '2026-12-26:5' }))
    expect(full.lines).toHaveLength(MAX_LOG_LINES)
    expect(full.lines[0].text).toBe('m8')
    expect(full.older).toBe('2026-12-26:8')
  })

  it('collapses only consecutive identical lines', () => {
    const rows = groupLines([line(1, 'a'), line(2, 'a'), line(3, 'b'), line(4, 'a'), line(5, 'a', 'error')])

    expect(rows.map((row) => [row.text, row.level, row.count])).toEqual([['a', 'info', 2], ['b', 'info', 1], ['a', 'info', 1], ['a', 'error', 1]])
    expect(rows[0]).toMatchObject({ firstTime: line(1).time, lastTime: line(2).time })
  })
})
