import { useId, useState } from 'react';
import { useTranslation } from 'react-i18next';
import { SubscriptionBadge } from '@/components/usage/shared/SubscriptionBadge';
import type { UsageIdentity } from '@/lib/types';
import { CredentialCardShell } from '../../components/usage/credentials/cards/CredentialCardShell';
import type { CredentialRow, DisplayQuota } from '../../components/usage/credentials/credentialViewModels';
import { CredentialQuotaPanel } from '../../components/usage/credentials/quota/CredentialQuotaPanel';
import { accountStatusKey, normalizeModels, type AccountStatusKey } from './accountsRouting';
import { planBadgeModel } from './accountsPlanBrand';
import { AccountProviderIcon } from './AccountProviderIcon';
import { antigravityQuotaGroupKey, buildQuotaWindowView, toDisplayQuota, type QuotaWindowView } from './accountsWindows';
import type { ConnectedAccount, ConnectedAccountWindow } from './coworkerApi';
import styles from './ConnectedAccountCard.module.scss';

type PillTone = 'ok' | 'neutral' | 'warn' | 'error';

interface StatusPill {
  tone: PillTone;
  label: string;
  // Set for quota-freshness statuses only; explains what the status describes.
  hint?: string;
}

const STATUS_LABEL_KEYS: Record<AccountStatusKey, string> = {
  fresh: 'coworker.accounts.status_fresh',
  stale: 'coworker.accounts.status_stale',
  idle: 'coworker.accounts.status_idle',
  unavailable: 'coworker.accounts.status_unavailable',
  active: 'coworker.accounts.status_active',
  disabled: 'coworker.accounts.status_disabled',
  error: 'coworker.accounts.status_error',
  pending: 'coworker.accounts.status_pending',
  refreshing: 'coworker.accounts.status_refreshing',
  unknown: 'coworker.accounts.status_unknown',
  other: 'coworker.accounts.status_other',
};

const STATUS_TONE: Record<AccountStatusKey, PillTone> = {
  fresh: 'ok',
  active: 'ok',
  stale: 'warn',
  unavailable: 'warn',
  idle: 'neutral',
  pending: 'neutral',
  refreshing: 'neutral',
  unknown: 'neutral',
  other: 'neutral',
  disabled: 'error',
  error: 'error',
};

const QUOTA_FRESHNESS_STATUSES: ReadonlySet<AccountStatusKey> = new Set<AccountStatusKey>(['fresh', 'stale', 'idle']);

const MODEL_PREVIEW_COUNT = 4;

// The admin quota panel reads only the displayed rows and the identity's quota
// capability for this surface; the remaining CredentialRow fields are unused here.
function accountQuotaRow(displayQuotas: DisplayQuota[]): CredentialRow {
  return {
    identity: { plugin_quota_supported: true } as UsageIdentity,
    displayName: '',
    maskedIdentity: '',
    providerLabel: '',
    typeLabel: '',
    authTypeLabel: '',
    totalRequests: 0,
    successCount: 0,
    failureCount: 0,
    successRate: null,
    totalTokens: 0,
    inputTokens: 0,
    cacheReadTokens: 0,
    cacheReadRate: null,
    windowCacheReadRate: null,
    quota: [],
    quotaLoading: false,
    displayQuotas,
  };
}

interface QuotaNote {
  key: string;
  label: string;
  lines: string[];
}

function formatWindowValue(value: number, unit: string): string {
  return unit === 'percentage' ? `${value}%` : `${value} ${unit}`;
}

const ANTIGRAVITY_GROUP_LABEL_KEYS: Readonly<Record<string, string>> = {
  'antigravity-gemini-models': 'coworker.accounts.quota_group_gemini',
  'antigravity-claude-and-gpt-models': 'coworker.accounts.quota_group_claude_gpt',
};

// Windows with a computable remaining share become bars. Every other window
// stays visible as a note that says why no bar is drawn. Antigravity bars join
// their model group, which the quota panel renders under its heading.
function buildQuotaParts(
  windows: ConnectedAccountWindow[],
  provider: string,
  t: (key: string, options?: Record<string, unknown>) => string,
): { bars: DisplayQuota[]; notes: QuotaNote[] } {
  const bars: DisplayQuota[] = [];
  const notes: QuotaNote[] = [];
  windows.forEach((quotaWindow, index) => {
    const view = buildQuotaWindowView(quotaWindow, index, t);
    const baseLabel = view.label ?? t('coworker.accounts.window_generic', { number: index + 1 });
    const label = view.partial ? `${baseLabel} ${t('coworker.accounts.partial')}` : baseLabel;
    const bar = toDisplayQuota(view, label);
    if (bar) {
      const groupKey = provider.trim() === 'antigravity' ? antigravityQuotaGroupKey(quotaWindow.id) : undefined;
      const groupLabelKey = groupKey ? ANTIGRAVITY_GROUP_LABEL_KEYS[groupKey] : undefined;
      bars.push(groupKey && groupLabelKey
        ? { ...bar, scope: 'quota_group', groupKey, groupLabel: t(groupLabelKey) }
        : bar);
      return;
    }
    notes.push({ key: view.key, label, lines: noteLines(view, t) });
  });
  // The quota panel draws a group once per run of its bars, so each group's bars must be adjacent.
  bars.sort((left, right) => groupRank(left.groupKey) - groupRank(right.groupKey));
  return { bars, notes };
}

const ANTIGRAVITY_GROUP_ORDER: readonly string[] = ['antigravity-gemini-models', 'antigravity-claude-and-gpt-models'];

function groupRank(groupKey: string | undefined): number {
  return groupKey === undefined ? 0 : ANTIGRAVITY_GROUP_ORDER.indexOf(groupKey) + 1;
}

function noteLines(
  view: QuotaWindowView,
  t: (key: string, options?: Record<string, unknown>) => string,
): string[] {
  const lines: string[] = [];
  const format = (value: number) => formatWindowValue(value, view.unit);
  if (view.capacity === 'inconsistent') {
    lines.push(t('coworker.accounts.window_inconsistent'));
    if (view.remaining !== undefined && view.limit !== undefined) {
      lines.push(`${t('coworker.balance.remaining')}: ${format(view.remaining)} / ${format(view.limit)}`);
    }
    if (view.reportedUsedPercent !== undefined) {
      lines.push(`${t('coworker.accounts.reported_usage')}: ${Number(view.reportedUsedPercent.toFixed(2))}%`);
    }
  } else if (view.used !== undefined) {
    lines.push(`${t('coworker.used')}: ${format(view.used)}`);
    lines.push(t('coworker.accounts.window_limit_unknown'));
  } else if (view.remaining !== undefined) {
    lines.push(`${t('coworker.balance.remaining')}: ${format(view.remaining)}`);
    lines.push(t('coworker.accounts.window_limit_unknown'));
  } else {
    lines.push(t('coworker.accounts.window_remaining_unknown'));
  }
  if (view.resetsAt) {
    lines.push(`${t('coworker.accounts.resets_at')}: ${new Date(view.resetsAt).toLocaleString()}`);
  }
  return lines;
}

function AccountModels({ models }: { models: string[] }) {
  const { t } = useTranslation();
  const [expanded, setExpanded] = useState(false);
  const collapsible = models.length > MODEL_PREVIEW_COUNT;
  const visible = expanded || !collapsible ? models : models.slice(0, MODEL_PREVIEW_COUNT);
  return (
    <div className={styles.modelBlock}>
      <span className={styles.modelHeading}>{t('coworker.accounts.models')} ({models.length})</span>
      <ul className={styles.modelList}>
        {visible.map((model) => (
          <li key={model} className={styles.modelChip} title={model}>{model}</li>
        ))}
      </ul>
      {collapsible && (
        <button
          type="button"
          className={styles.modelToggle}
          aria-expanded={expanded}
          onClick={() => setExpanded((current) => !current)}
        >
          {expanded
            ? t('coworker.accounts.models_show_less')
            : t('coworker.accounts.models_show_all', { count: models.length })}
        </button>
      )}
    </div>
  );
}

export function ConnectedAccountCard({
  account,
  index,
  title,
  timeZone,
}: {
  account: ConnectedAccount;
  index: number;
  // Display title: brand name, numbered when the same provider appears more than once.
  title: string;
  timeZone?: string;
}) {
  const { t } = useTranslation();
  const hintId = useId();
  const statusKey = accountStatusKey(account.status);
  const pill: StatusPill = account.disabled === true
    ? { tone: 'error', label: t('coworker.accounts.disabled') }
    : {
      tone: STATUS_TONE[statusKey],
      label: t(STATUS_LABEL_KEYS[statusKey]),
      hint: QUOTA_FRESHNESS_STATUSES.has(statusKey) ? t('coworker.accounts.status_quota_hint') : undefined,
    };
  const badgeModel = planBadgeModel(account.provider, account.plan);
  const windows = Array.isArray(account.windows) ? account.windows : [];
  const { bars, notes } = buildQuotaParts(windows, account.provider, t);
  const models = normalizeModels(account.models);
  const lastSuccess = account.last_success_at && Number.isFinite(Date.parse(account.last_success_at))
    ? new Date(account.last_success_at).toLocaleString()
    : undefined;

  const quota = bars.length > 0 || notes.length > 0 ? (
    <div className={styles.quotaArea}>
      {bars.length > 0 && (
        <CredentialQuotaPanel variant="compact" row={accountQuotaRow(bars)} quotaUsageMode="current" timeZone={timeZone} />
      )}
      {notes.length > 0 && (
        <ul className={styles.windowNotes}>
          {notes.map((note) => (
            <li key={note.key} className={styles.windowNote}>
              <span className={styles.windowNoteLabel}>{note.label}</span>
              {note.lines.map((line) => <span key={line} className={styles.windowNoteLine}>{line}</span>)}
            </li>
          ))}
        </ul>
      )}
    </div>
  ) : undefined;

  const footer = lastSuccess || models.length > 0 ? (
    <div className={styles.footerBody}>
      {lastSuccess && (
        <span className={styles.lastSuccess}>{t('coworker.accounts.last_success')}: {lastSuccess}</span>
      )}
      {models.length > 0 && <AccountModels models={models} />}
    </div>
  ) : undefined;

  return (
    <CredentialCardShell
      identityId={`account-${index}`}
      icon={<AccountProviderIcon provider={account.provider} size={30} />}
      title={(
        <>
          <span className={styles.titleName}>{title}</span>
          {account.pseudonym && <span className={styles.pseudonym}>{account.pseudonym}</span>}
        </>
      )}
      badges={badgeModel ? <SubscriptionBadge model={badgeModel} /> : undefined}
      status={(
        <>
          <span
            className={styles.statusPill}
            data-tone={pill.tone}
            title={pill.hint}
            aria-describedby={pill.hint ? hintId : undefined}
          >
            {pill.label}
          </span>
          {pill.hint && <span id={hintId} hidden>{pill.hint}</span>}
        </>
      )}
      metrics={null}
      health={null}
      quota={quota}
      footerLeft={footer}
    />
  );
}
