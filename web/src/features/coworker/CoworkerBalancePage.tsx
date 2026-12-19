import type { ReactNode } from 'react';
import { useTranslation } from 'react-i18next';
import { Card } from '../../components/ui/Card';
import { coworkerApi, type PersonalModelTokenLimit, type PersonalQuota } from './coworkerApi';
import { useCoworkerResource } from './useCoworkerResource';
import { CoworkerResourceView, RemainingMeter, SnapshotTime, formatMicroUsd } from './shared';
import sharedStyles from './Coworker.module.scss';
import styles from './CoworkerBalancePage.module.scss';

interface CoworkerBalancePageProps {
  onAuthRequired: () => void;
  refreshNonce: number;
}

type Translate = (key: string) => string;
type TokenPeriod = 'total' | 'daily' | 'weekly' | 'monthly';

const TOKEN_PERIODS: TokenPeriod[] = ['total', 'daily', 'weekly', 'monthly'];

const TOKEN_PERIOD_LABEL_KEYS: Record<TokenPeriod, string> = {
  total: 'coworker.balance.period.total',
  daily: 'coworker.balance.period.daily',
  weekly: 'coworker.balance.period.weekly',
  monthly: 'coworker.balance.period.monthly',
};

// Zero-versus-null contract: zero means unlimited and is hidden, null means
// unknown and renders compactly. remaining_micro_usd is authoritative upstream.
export function renderRemaining(quota: PersonalQuota, t: Translate): { text: string; exhausted: boolean } {
  const bounded = quota.quota_micro_usd !== null && quota.quota_micro_usd > 0;
  if (quota.remaining_micro_usd === null) {
    return { text: bounded ? t('coworker.balance.unknown') : t('coworker.balance.unlimited'), exhausted: false };
  }
  if (bounded && quota.remaining_micro_usd <= 0) {
    return { text: t('coworker.balance.exhausted'), exhausted: true };
  }
  if (quota.remaining_micro_usd === 0) {
    return { text: t('coworker.balance.unlimited'), exhausted: false };
  }
  return { text: formatMicroUsd(quota.remaining_micro_usd, 2), exhausted: false };
}

// Exact integer arithmetic on micro-USD: at least two decimals, trailing zeros
// beyond cents trimmed ($5.00, $0.0025, $0.000001). Negative amounts keep sign.
function formatAmount(microUsd: number): string {
  const sign = microUsd < 0 ? '-' : '';
  const absolute = Math.abs(microUsd);
  const whole = Math.floor(absolute / 1_000_000);
  const fraction = (absolute % 1_000_000).toString().padStart(6, '0').replace(/0+$/, '');
  return `${sign}$${whole}.${fraction.padEnd(2, '0')}`;
}

function formatTokens(tokens: number, t: Translate): string {
  return `${tokens.toLocaleString()} ${t('coworker.balance.token_unit')}`;
}

// Upstream emits only canonical modes; any other value must not claim a block.
function blocksUnmatchedModels(mode: string): boolean {
  return mode.trim().toLowerCase() === 'disabled';
}

function unknownNode(t: Translate): ReactNode {
  return <span className={styles.unknown}>{t('coworker.balance.unknown')}</span>;
}

// Missing usage stays unknown; a known zero is rendered as zero.
function measured(used: number | undefined, format: (value: number) => string, t: Translate): ReactNode {
  return used === undefined ? unknownNode(t) : format(used);
}

function ExhaustedBadge({ t }: { t: Translate }) {
  return <span className={styles.badge}>{t('coworker.balance.exhausted')}</span>;
}

function BalanceRow({ label, detail, children }: { label: string; detail?: ReactNode; children: ReactNode }) {
  return (
    <div className={styles.row}>
      <dt className={styles.label}>{label}</dt>
      <dd className={styles.value}>
        <div>{children}</div>
        {detail && <div className={styles.detail}>{detail}</div>}
      </dd>
    </div>
  );
}

function SpendingTile({ label, remaining, cap, used, breakdown, t }: { label: string; remaining: number | null | undefined; cap: number; used: number | undefined; breakdown?: ReactNode; t: Translate }) {
  return (
    <div className={styles.spendingTile}>
      <dt className={styles.label}>{label}</dt>
      <dd className={styles.spendingContent}>
        <div className={styles.remainingLabel}>{t('coworker.balance.remaining')}</div>
        <div className={styles.spendingAmount}>
          {remaining == null ? unknownNode(t) : formatAmount(remaining)}
          {remaining != null && remaining <= 0 && <ExhaustedBadge t={t} />}
        </div>
        <div className={styles.detail}>{t('coworker.used')} / {t('coworker.cap')}: {measured(used, formatAmount, t)} / {formatAmount(cap)}</div>
        {breakdown && <div className={styles.detail}>{breakdown}</div>}
        <div className={styles.tileMeter}><RemainingMeter remaining={used !== undefined && used < 0 ? undefined : remaining} limit={cap} showLabel={false} /></div>
      </dd>
    </div>
  );
}

function spendingRows(quota: PersonalQuota, t: Translate): ReactNode[] {
  const rows: ReactNode[] = [];
  const cap = quota.quota_micro_usd;
  const spent = quota.settled_spend_micro_usd;
  const held = quota.held_amount_micro_usd;

  if (cap === null) {
    rows.push(<BalanceRow key="quota" label={t('coworker.balance.quota')}>{unknownNode(t)}</BalanceRow>);
  } else if (cap > 0) {
    rows.push(<SpendingTile key="quota" label={t('coworker.balance.quota')} remaining={quota.remaining_micro_usd} cap={cap} used={spent + held} t={t}
      breakdown={held > 0 ? <>{t('coworker.balance.spent')} {formatAmount(spent)} · {t('coworker.balance.held')} {formatAmount(held)}</> : undefined} />);
  }

  const periods = [
    { key: 'daily', label: t('coworker.balance.daily'), cap: quota.daily_quota_micro_usd, used: quota.overview?.daily_micro_usd },
    { key: 'weekly', label: t('coworker.balance.weekly'), cap: quota.weekly_quota_micro_usd, used: quota.overview?.weekly_micro_usd },
    { key: 'monthly', label: t('coworker.balance.monthly'), cap: quota.monthly_quota_micro_usd, used: quota.overview?.monthly_micro_usd },
  ];
  for (const period of periods) {
    if (period.cap === null) {
      rows.push(<BalanceRow key={period.key} label={period.label}>{unknownNode(t)}</BalanceRow>);
    } else if (period.cap > 0) {
      rows.push(<SpendingTile key={period.key} label={period.label} cap={period.cap} used={period.used}
        remaining={period.used === undefined ? undefined : period.cap - period.used} t={t} />);
    }
  }
  return rows;
}

function TokenPeriodLine({ period, limit, used, t }: { period: TokenPeriod; limit: number; used: number | undefined; t: Translate }) {
  const exhausted = used !== undefined && used >= limit;
  return (
    <li className={styles.period}>
      <span className={styles.periodLabel}>{t(TOKEN_PERIOD_LABEL_KEYS[period])}</span>
      <div className={styles.tokenUsage}>
        {t('coworker.used')}: {measured(used, (value) => formatTokens(value, t), t)} / {formatTokens(limit, t)}
        {exhausted && <ExhaustedBadge t={t} />}
      </div>
      <div className={styles.tokenRemaining}>
        {used !== undefined && <>{t('coworker.balance.remaining')} {formatTokens(Math.max(0, limit - used), t)}{used >= 0 && <RemainingMeter remaining={limit - used} limit={limit} showLabel={false} />}</>}
      </div>
    </li>
  );
}

function tokenUsedFor(limit: PersonalModelTokenLimit, period: TokenPeriod, quota: PersonalQuota): number | undefined {
  const usage = quota.model_token_usage?.find((row) => row.model === limit.model);
  if (usage === undefined) return undefined;
  const usedByPeriod: Record<TokenPeriod, number> = {
    total: usage.total_used,
    daily: usage.daily_used,
    weekly: usage.weekly_used,
    monthly: usage.monthly_used,
  };
  return usedByPeriod[period];
}

function tokenLimitRows(quota: PersonalQuota, t: Translate): ReactNode[] {
  const rows: ReactNode[] = [];
  const blocked = blocksUnmatchedModels(quota.unmatched_models_mode);

  for (const limit of quota.model_token_limits ?? []) {
    const cappedPeriods = TOKEN_PERIODS.filter((period) => limit[period].tokens > 0);
    // Uncapped patterns restrict nothing, except as exceptions under a blocked unmatched mode.
    if (cappedPeriods.length === 0 && !blocked) continue;

    rows.push(
      <BalanceRow key={limit.model} label={limit.model}>
        {cappedPeriods.length === 0 ? (
          <span className={styles.noCap}>{t('coworker.balance.no_token_cap')}</span>
        ) : (
          <ul className={styles.periods}>
            {cappedPeriods.map((period) => (
              <TokenPeriodLine
                key={period}
                period={period}
                limit={limit[period].tokens}
                used={tokenUsedFor(limit, period, quota)}
                t={t}
              />
            ))}
          </ul>
        )}
      </BalanceRow>,
    );
  }
  return rows;
}

function accessRows(quota: PersonalQuota, t: Translate): ReactNode[] {
  const rows: ReactNode[] = [];

  if (quota.max_concurrent_requests > 0) {
    const active = quota.overview?.active_reservations;
    rows.push(
      <BalanceRow key="concurrency" label={t('coworker.balance.concurrency')}>
        {measured(active, (value) => value.toLocaleString(), t)} / {quota.max_concurrent_requests.toLocaleString()} {t('coworker.balance.request_unit')}
        {active !== undefined && Number.isFinite(active) && <div className={styles.detail}>{t('coworker.free_slots')}: {Math.max(0, quota.max_concurrent_requests - active).toLocaleString()}</div>}
      </BalanceRow>,
    );
  }

  const allowedModels = quota.allowed_models ?? [];
  if (allowedModels.length > 0) {
    rows.push(<BalanceRow key="models" label={t('coworker.balance.models')}><span className={styles.chips}>{allowedModels.map((model) => <span className={styles.chip} key={model}>{model}</span>)}</span></BalanceRow>);
  }

  if (quota.expires_at) {
    rows.push(
      <BalanceRow key="expires" label={t('coworker.balance.expires_at')}>
        {new Date(quota.expires_at).toLocaleString()}
      </BalanceRow>,
    );
  }

  if (blocksUnmatchedModels(quota.unmatched_models_mode)) {
    rows.push(
      <BalanceRow key="unmatched" label={t('coworker.balance.unmatched_models')}>
        {t('coworker.balance.unmatched_blocked')}
      </BalanceRow>,
    );
  }
  return rows;
}

function BalanceGroups({ quota }: { quota: PersonalQuota }) {
  const { t } = useTranslation();
  const spending = spendingRows(quota, t);
  const tokens = tokenLimitRows(quota, t);
  const access = accessRows(quota, t);

  if (spending.length + tokens.length + access.length === 0) {
    return (
      <Card>
        <p className={styles.noLimits}>{t('coworker.balance.no_limits')}</p>
      </Card>
    );
  }

  return (
    <>
      {spending.length > 0 && (
        <Card title={t('coworker.balance.spending_title')}>
          <dl className={styles.statTiles}>{spending}</dl>
        </Card>
      )}
      {tokens.length > 0 && (
        <Card title={t('coworker.balance.tokens_title')}>
          <dl className={styles.rows}>{tokens}</dl>
        </Card>
      )}
      {access.length > 0 && (
        <Card title={t('coworker.balance.access_title')}>
          <dl className={styles.rows}>{access}</dl>
        </Card>
      )}
    </>
  );
}

export function CoworkerBalancePage({ onAuthRequired, refreshNonce }: CoworkerBalancePageProps) {
  const { t } = useTranslation();
  const resource = useCoworkerResource(
    (signal) => coworkerApi.quota(signal),
    { intervalMs: 30000, refreshNonce, onAuthRequired },
  );

  return (
    <section className={sharedStyles.pageSection}>
      <h1 className={sharedStyles.pageTitle}>{t('coworker.balance.title')}</h1>
      <CoworkerResourceView
        resource={resource}
        isEmpty={() => false}
        emptyTitle=""
      >
        {(quota) => <><SnapshotTime value={quota.fetched_at} page="balance" /><BalanceGroups quota={quota} /></>}
      </CoworkerResourceView>
    </section>
  );
}
