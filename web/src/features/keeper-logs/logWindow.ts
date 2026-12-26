import type { KeeperLogLine, KeeperLogPage } from './keeperLogsApi'

export const MAX_LOG_LINES = 2000

// The loaded lines, oldest first, with the positions that extend them.
export interface LogWindow {
  lines: KeeperLogLine[]
  older: string | null
  newer: string
}

export const windowFromPage = (page: KeeperLogPage): LogWindow => ({ lines: page.lines, older: page.older, newer: page.newer })

// Trimming drops the oldest lines, so the first kept line becomes the older position.
const trim = (window: LogWindow): LogWindow => {
  if (window.lines.length <= MAX_LOG_LINES) return window
  const lines = window.lines.slice(-MAX_LOG_LINES)
  return { ...window, lines, older: lines[0].at }
}

const unseen = (lines: KeeperLogLine[], loaded: KeeperLogLine[]) => {
  const positions = new Set(loaded.map((line) => line.at))
  return lines.filter((line) => !positions.has(line.at))
}

export const appendNewer = (window: LogWindow, page: KeeperLogPage): LogWindow => (
  trim({ ...window, lines: [...window.lines, ...unseen(page.lines, window.lines)], newer: page.newer })
)

export const prependOlder = (window: LogWindow, page: KeeperLogPage): LogWindow => (
  trim({ ...window, lines: [...unseen(page.lines, window.lines), ...window.lines], older: page.older })
)

export interface LogRow {
  key: string
  level: string
  text: string
  truncated: boolean
  count: number
  firstTime: string
  lastTime: string
}

export const groupLines = (lines: KeeperLogLine[]): LogRow[] => {
  const rows: LogRow[] = []
  for (const line of lines) {
    const last = rows.at(-1)
    if (last && last.text === line.text && last.level === line.level && last.truncated === line.truncated) {
      last.count += 1
      last.lastTime = line.time
      continue
    }
    rows.push({ key: line.at, level: line.level, text: line.text, truncated: line.truncated, count: 1, firstTime: line.time, lastTime: line.time })
  }
  return rows
}
