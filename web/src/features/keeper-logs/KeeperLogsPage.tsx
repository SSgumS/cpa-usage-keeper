import { forwardRef, useCallback, useEffect, useImperativeHandle, useMemo, useRef, useState } from 'react'
import { useTranslation } from 'react-i18next'
import { Button } from '@/components/ui/Button'
import { ApiError } from '@/lib/api'
import { fetchKeeperLogs, type KeeperLogLevel, type KeeperLogPage, type KeeperLogQuery } from './keeperLogsApi'
import { MAX_LOG_LINES, appendNewer, groupLines, prependOlder, windowFromPage, type LogWindow } from './logWindow'
import styles from './KeeperLogsPage.module.scss'

const FOLLOW_INTERVAL_MS = 3000

const LEVEL_FILTERS: ReadonlyArray<{ value: KeeperLogLevel; labelKey: string }> = [
  { value: '', labelKey: 'keeper_logs.filter_all' },
  { value: 'warn', labelKey: 'keeper_logs.filter_warn' },
  { value: 'error', labelKey: 'keeper_logs.filter_error' },
]

export interface KeeperLogsHandle {
  refresh: () => Promise<void>
}

const EMPTY_WINDOW: LogWindow = { lines: [], older: null, newer: '' }

export const KeeperLogsPage = forwardRef<KeeperLogsHandle, { onAuthRequired?: () => void }>(function KeeperLogsPage({ onAuthRequired }, ref) {
  const { t } = useTranslation()
  const [level, setLevel] = useState<KeeperLogLevel>('')
  const [following, setFollowing] = useState(true)
  const [logs, setLogs] = useState<LogWindow>(EMPTY_WINDOW)
  const [state, setState] = useState<KeeperLogPage['state'] | null>(null)
  const [error, setError] = useState('')
  const [loadingOlder, setLoadingOlder] = useState(false)
  const newerRef = useRef('')
  // Following waits for an older page, which a reload or a trim would discard.
  const olderBusyRef = useRef(false)
  // A reload starts a new epoch; answers from an earlier one are dropped.
  const epochRef = useRef(0)
  const followBusyRef = useRef(false)
  // The epoch of the reload in flight, or 0.
  const reloadingRef = useRef(0)
  // Pausing starts a new generation; a follow from an earlier one is dropped.
  const pauseRef = useRef(0)
  const authRequiredRef = useRef(onAuthRequired)
  useEffect(() => { authRequiredRef.current = onAuthRequired }, [onAuthRequired])

  const request = useCallback(async (query: KeeperLogQuery, epoch: number, wanted: () => boolean = () => true) => {
    try {
      const page = await fetchKeeperLogs(query)
      if (epoch !== epochRef.current || !wanted()) return null
      setError('')
      setState(page.state)
      return page
    } catch (failure) {
      if (epoch !== epochRef.current || !wanted()) return null
      if (failure instanceof ApiError && failure.status === 401) authRequiredRef.current?.()
      else setError(failure instanceof Error ? failure.message : String(failure))
      return null
    }
  }, [])

  const replace = useCallback((page: KeeperLogPage) => {
    newerRef.current = page.newer
    setLogs(windowFromPage(page))
  }, [])

  const reload = useCallback(async (wanted?: () => boolean) => {
    const epoch = ++epochRef.current
    reloadingRef.current = epoch
    const page = await request(level ? { level } : {}, epoch, wanted)
    if (reloadingRef.current === epoch) reloadingRef.current = 0
    if (page) replace(page)
  }, [level, replace, request])

  useImperativeHandle(ref, () => ({ refresh: reload }), [reload])

  useEffect(() => {
    newerRef.current = ''
    setLogs(EMPTY_WINDOW)
    void reload()
    return () => { epochRef.current += 1 }
  }, [reload])

  const follow = useCallback(async () => {
    if (followBusyRef.current || olderBusyRef.current || reloadingRef.current || document.visibilityState === 'hidden') return
    followBusyRef.current = true
    const pause = pauseRef.current
    const wanted = () => pause === pauseRef.current && !olderBusyRef.current
    try {
      const after = newerRef.current
      if (!after) {
        await reload(wanted)
        return
      }
      const epoch = epochRef.current
      const page = await request({ after, ...(level && { level }) }, epoch, wanted)
      if (!page) return
      if (page.reset || page.state !== 'ok') replace(page)
      // More than one page is waiting: show the newest instead of leaving a gap.
      else if (page.more) await reload(wanted)
      else {
        newerRef.current = page.newer
        setLogs((current) => appendNewer(current, page))
      }
    } finally {
      followBusyRef.current = false
    }
  }, [level, reload, replace, request])

  // Resuming reads at once instead of waiting for the next tick.
  const resumedRef = useRef(false)
  useEffect(() => {
    if (!following) {
      resumedRef.current = true
      return undefined
    }
    if (resumedRef.current) {
      resumedRef.current = false
      void follow()
    }
    const poll = () => { void follow() }
    const timer = window.setInterval(poll, FOLLOW_INTERVAL_MS)
    document.addEventListener('visibilitychange', poll)
    return () => {
      window.clearInterval(timer)
      document.removeEventListener('visibilitychange', poll)
    }
  }, [follow, following])

  const loadOlder = async () => {
    const before = logs.older
    if (!before) return
    olderBusyRef.current = true
    setLoadingOlder(true)
    const page = await request({ before, ...(level && { level }) }, epochRef.current)
    // Following may have trimmed the window meanwhile, which moves the older position.
    if (page) setLogs((current) => current.older === before ? prependOlder(current, page) : current)
    olderBusyRef.current = false
    setLoadingOlder(false)
  }

  const rows = useMemo(() => groupLines(logs.lines).reverse(), [logs.lines])
  const full = logs.lines.length >= MAX_LOG_LINES

  return (
    <section className={styles.page} aria-label={t('keeper_logs.tab')}>
      <div className={styles.controls}>
        <div className={styles.filters} role="group" aria-label={t('keeper_logs.filter_label')}>
          {LEVEL_FILTERS.map((filter) => (
            <Button key={filter.value} variant={level === filter.value ? 'primary' : 'secondary'} aria-pressed={level === filter.value} onClick={() => setLevel(filter.value)}>
              {t(filter.labelKey)}
            </Button>
          ))}
        </div>
        <Button variant="secondary" onClick={() => {
          if (following) pauseRef.current += 1
          setFollowing(!following)
        }}>
          {t(following ? 'keeper_logs.pause' : 'keeper_logs.resume')}
        </Button>
      </div>
      {error && <div className={styles.error} role="alert">{error}</div>}
      {state === 'disabled' && <p className={styles.notice}>{t('keeper_logs.disabled')}</p>}
      {state === 'empty' && <p className={styles.notice}>{t('keeper_logs.empty')}</p>}
      {state === 'ok' && rows.length === 0 && <p className={styles.notice}>{t('keeper_logs.no_match')}</p>}
      {rows.length > 0 && (
        <ol className={styles.lines}>
          {rows.map((row) => (
            <li key={row.key} className={styles.line} data-level={row.level}>
              <span className={styles.time}>{row.count > 1 ? `${row.firstTime} – ${row.lastTime}` : row.firstTime}</span>
              <span className={styles.level}>{row.level}</span>
              <span className={styles.text}>
                <span data-log-text>{row.text}</span>
                {row.truncated && <span className={styles.mark}> {t('keeper_logs.truncated')}</span>}
                {row.count > 1 && <span className={styles.mark}> ×{row.count}</span>}
              </span>
            </li>
          ))}
        </ol>
      )}
      {full
        ? <p className={styles.notice}>{t('keeper_logs.limit_reached', { count: MAX_LOG_LINES })}</p>
        : logs.older && <Button variant="secondary" loading={loadingOlder} onClick={() => void loadOlder()}>{t('keeper_logs.load_older')}</Button>}
    </section>
  )
})
