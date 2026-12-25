import { forwardRef, useEffect, useImperativeHandle, useMemo, useRef, useState } from 'react'
import { createPortal } from 'react-dom'
import { useTranslation } from 'react-i18next'
import { ProviderBrandIcon } from '@/components/ProviderBrandIcon'
import { Button } from '@/components/ui/Button'
import { FilterPillBar } from '@/components/ui/FilterPillBar'
import { SearchInput } from '@/components/ui/SearchInput'
import { IconCopy, IconFilterAll, IconSearch } from '@/components/ui/icons'
import { copyTextToClipboard } from '@/utils/clipboard'
import type { CoworkerRatePrice, CoworkerRateTier } from '@/lib/coworkerUsageApi'
import { formatMicroUSDPerImage, formatMicroUSDPerMillion, loadModelProviderFilter, modelProviderFromFilter, persistModelProviderFilter, type CatalogModel, type ModelPriceCatalog, type ModelProvider } from './modelCatalogUtils'
import type { ModelCatalogData } from './useModelCatalogData'
import styles from './ModelCatalog.module.scss'

export interface ModelCatalogHandle { refresh: () => Promise<void> }

function RateLine({ view }: { view: RateView }) {
  const { t } = useTranslation()
  const label = view.state === 'free' ? t('usage_stats.models_rate_free')
    : view.state === 'priced' ? view.text
      : t('usage_stats.models_rate_unavailable')
  return (
    <div data-rate-state={view.state}>
      <p>{label}{view.tiered ? <span> · {t('usage_stats.models_rate_tiers')}</span> : null}</p>
      {view.details.length > 0 && (
        <details>
          <summary>{t('usage_stats.models_rate_details')}</summary>
          <dl>
            {view.details.map((detail, index) => (
              <div key={`${index}-${detail.label}`}>
                <dt>{detail.label}</dt>
                <dd>{detail.value}</dd>
              </div>
            ))}
          </dl>
        </details>
      )}
    </div>
  )
}

type RateDetail = { label: string; value: string }
type RateView = { state: 'priced' | 'free' | 'unavailable'; text?: string; tiered: boolean; details: RateDetail[] }
type Translate = (key: string, options?: Record<string, unknown>) => string

// Effective rates from the price catalog; no control here edits or syncs anything.
function rateView(model: CatalogModel, prices: ModelPriceCatalog, t: Translate): RateView {
  if (prices.state !== 'ok') return { state: 'unavailable', tiered: false, details: [] }
  const item = prices.items.get(model.id)
  if (!item || item.state === 'unavailable') return { state: 'unavailable', tiered: false, details: [] }
  if (item.state === 'free') return { state: 'free', tiered: false, details: [] }
  const tiers = item.tiers ?? []
  return {
    state: 'priced',
    text: rateSummary(item.price, t),
    tiered: tiers.length > 0,
    details: [...rateDetails(item.price, t), ...tiers.map((tier) => tierDetail(tier, t))],
  }
}

function rateSummary(price: CoworkerRatePrice | undefined, t: Translate): string {
  return t('usage_stats.models_rate_priced', {
    input: formatMicroUSDPerMillion(price?.input ?? 0),
    output: formatMicroUSDPerMillion(price?.output ?? 0),
  })
}

function rateDetails(price: CoworkerRatePrice | undefined, t: Translate): RateDetail[] {
  if (!price) return []
  const details: RateDetail[] = []
  const perMillion: Array<[string, number | undefined]> = [
    [t('usage_stats.models_rate_reasoning'), price.reasoning],
    [t('usage_stats.models_rate_cached'), price.cached],
    [t('usage_stats.models_rate_cache_read'), price.cache_read],
    [t('usage_stats.models_rate_cache_creation'), price.cache_creation],
  ]
  for (const [label, microUSD] of perMillion) {
    if (typeof microUSD === 'number') details.push({ label, value: formatMicroUSDPerMillion(microUSD) })
  }
  if (price.billing_mode === 'per_image' || typeof price.per_image === 'number') {
    details.push({
      label: t('usage_stats.models_rate_per_image'),
      value: typeof price.per_image === 'number' ? formatMicroUSDPerImage(price.per_image) : '-',
    })
  }
  return details
}

function tierDetail(tier: CoworkerRateTier, t: Translate): RateDetail {
  const name = tier.label || tier.kind
  const named = typeof tier.threshold === 'number'
    ? t('usage_stats.models_rate_tier_threshold', { name, threshold: tier.threshold.toLocaleString() })
    : name
  const label = tier.service ? `${named} · ${tier.service}` : named
  const extras = rateDetails(tier.price, t).map((detail) => `${detail.label} ${detail.value}`)
  return { label, value: [rateSummary(tier.price, t), ...extras].join(' · ') }
}

export const ModelCatalog = forwardRef<ModelCatalogHandle, { catalog: ModelCatalogData; coworker?: boolean }>(function ModelCatalog({ catalog, coworker = false }, ref) {
  const { t } = useTranslation()
  const { models, loading, loaded, error, refresh, prices } = catalog
  // Coworker sessions keep the provider filter in component state; the Admin preference key is never read or written.
  const [provider, setProvider] = useState(() => (coworker ? 'all' : loadModelProviderFilter()))
  const [search, setSearch] = useState('')
  const [copyNotice, setCopyNotice] = useState('')
  const listViewport = useRef<HTMLDivElement | null>(null)
  const searchInput = useRef<HTMLInputElement>(null)

  useImperativeHandle(ref, () => ({ refresh }), [refresh])
  useEffect(() => {
    if (!copyNotice) return
    const timer = setTimeout(() => setCopyNotice(''), 2500)
    return () => clearTimeout(timer)
  }, [copyNotice])

  const providers = useMemo(() => {
    const groups = new Map<string, ModelProvider & { count: number }>()
    for (const model of models) {
      if (!model.provider.icon) continue
      const existing = groups.get(model.provider.key)
      groups.set(model.provider.key, { ...model.provider, count: (existing?.count ?? 0) + 1 })
    }
    // 有图标的筛选暂时没有结果也保留选择；无图标的模型只计入 All。
    const selected = modelProviderFromFilter(provider)
    if (selected && !groups.has(selected.key)) groups.set(selected.key, { ...selected, count: 0 })
    return [...groups.values()].sort((a, b) => a.label.localeCompare(b.label))
  }, [models, provider])
  const filtered = useMemo(() => {
    const query = search.trim().toLowerCase()
    return models.filter((model) => (provider === 'all' || model.provider.key === provider) &&
      (!query || `${model.id} ${model.provider.icon ? model.provider.label : ''}`.toLowerCase().includes(query)))
  }, [models, provider, search])
  const resetScroll = () => { if (listViewport.current) listViewport.current.scrollTop = 0 }
  const selectProvider = (value: string) => { setProvider(value); if (!coworker) persistModelProviderFilter(value); resetScroll() }
  const copy = async (id: string) => {
    try { await copyTextToClipboard(id); setCopyNotice(t('usage_stats.models_copied', { model: id })) }
    catch { setCopyNotice(t('usage_stats.models_copy_failed')) }
  }

  const filterOptions = useMemo(
    () =>
      [{ key: 'all', label: t('usage_stats.models_all'), count: models.length }, ...providers].map((item) => ({
        key: item.key,
        label: item.label,
        count: loaded ? item.count : '—',
        icon: item.key === 'all'
          ? <IconFilterAll size={30} />
          : 'icon' in item && item.icon
            ? <ProviderBrandIcon providerType={item.icon} size="100%" />
            : undefined,
      })),
    [loaded, models.length, providers, t],
  )

  const ratesNotice = prices && prices.state !== 'ok' ? <p role="status">{t('usage_stats.models_rates_unavailable')}</p> : null
  // Admin on a coworker install: the rates come from Credit Manager, not from the local price list.
  const priceSourceNotice = prices && !coworker ? <p>{t('usage_stats.models_prices_source')}</p> : null
  const copyNoticeNode = copyNotice ? <span className={styles.copyNotice} role="status">{copyNotice}</span> : null

  return <section className={styles.catalog} aria-label={t('usage_stats.models_catalog_title')}>
    <h2 className={styles.title}>{t('usage_stats.models_catalog_title')}</h2>
    <FilterPillBar
      ariaLabel={t('usage_stats.models_filter_label')}
      options={filterOptions}
      value={provider}
      onChange={selectProvider}
    />
    <div className={styles.tools}>
      <SearchInput ref={searchInput} value={search} placeholder={t('usage_stats.models_search')}
        onChange={(value) => { setSearch(value); resetScroll() }} />
    </div>
    {error ? <div className={styles.error} role="alert">
      <span>{t(loaded ? 'usage_stats.models_refresh_failed' : 'usage_stats.models_load_failed')}</span>
      <Button variant="secondary" appearance="action" disabled={loading} onClick={() => void refresh()}>{t('common.retry')}</Button>
    </div> : null}
    {ratesNotice}
    {priceSourceNotice}
    <div ref={listViewport} className={styles.listViewport} aria-busy={loading}
      role="region" aria-label={t('usage_stats.models_list_label')} tabIndex={0}>
      {loading && !loaded ? <div className={styles.grid} aria-label={t('common.loading')}>
        {Array.from({ length: 12 }, (_, index) => <div key={index} className={styles.skeleton} />)}
      </div> : filtered.length ? <div className={styles.grid}>
        {filtered.map((model) => <article key={model.id} className={styles.model}>
          <div className={styles.modelTop}>
            {model.provider.icon ? <ProviderBrandIcon providerType={model.provider.icon} size={28} />
              : <span className={styles.unknownIcon} aria-hidden="true">{model.provider.label.slice(0, 1).toUpperCase() || '?'}</span>}
            <span className={styles.owner}>{model.provider.label}</span>
            <button type="button" className={styles.copy} aria-label={t('usage_stats.models_copy', { model: model.id })}
              title={t('usage_stats.models_copy', { model: model.id })} onClick={() => void copy(model.id)}><IconCopy size={16} /></button>
          </div>
          <h3 title={model.id}>{model.id}</h3>
          {prices ? <RateLine view={rateView(model, prices, t)} /> : null}
        </article>)}
      </div> : !error || loaded ? <div className={styles.empty}>
        <IconSearch size={26} />
        <strong>{t(models.length ? 'usage_stats.models_no_matches' : 'usage_stats.models_empty')}</strong>
        <span>{t('usage_stats.models_empty_hint')}</span>
        {provider !== 'all' || search ? <Button variant="secondary" appearance="action" onClick={() => { selectProvider('all'); setSearch(''); searchInput.current?.focus() }}>{t('usage_stats.models_clear_filters')}</Button> : null}
      </div> : null}
    </div>
    {copyNoticeNode ? (typeof document !== 'undefined' ? createPortal(copyNoticeNode, document.body) : copyNoticeNode) : null}
  </section>
})
