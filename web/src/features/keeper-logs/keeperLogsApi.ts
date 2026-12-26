import { apiFetch, apiPath, parseApiError } from '@/lib/api'

export interface KeeperLogLine {
  at: string
  time: string
  level: string
  text: string
  truncated: boolean
}

export interface KeeperLogPage {
  state: 'ok' | 'empty' | 'disabled'
  lines: KeeperLogLine[] // oldest first
  older: string | null
  newer: string
  more: boolean
  reset: boolean
}

export type KeeperLogLevel = '' | 'warn' | 'error'

export interface KeeperLogQuery {
  before?: string
  after?: string
  level?: KeeperLogLevel
}

export async function fetchKeeperLogs(query: KeeperLogQuery, signal?: AbortSignal): Promise<KeeperLogPage> {
  const params = new URLSearchParams(Object.entries(query).filter(([, value]) => value))
  const response = await apiFetch(`${apiPath('/keeper-logs')}${params.size ? `?${params}` : ''}`, { signal, cache: 'no-store' })
  if (!response.ok) {
    await parseApiError(response, `Failed to load keeper logs: ${response.status}`)
  }
  return response.json()
}
