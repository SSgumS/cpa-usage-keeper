import type { DisplayQuota } from '../../components/usage/credentials/credentialViewModels';
import { quotaRemainingStatus } from '../../components/usage/credentials/credentialViewModels';
import type { ConnectedAccountWindow } from './coworkerApi';

// Labels mirror internal/quota/normalize.go for the keeper's own windows and
// the Credit Manager window ids in credit-manager/internal/service/auth_quota_*.go.
// Raw ids and upstream labels are never shown; unknown ids are humanised.
const KNOWN_WINDOW_LABELS: Readonly<Record<string, string>> = {
  extra_usage: 'Extra usage',
  'on-demand': 'On demand',
  // Antigravity windows sit under a model-group heading, so the period alone names them.
  'gemini-5h': '5h',
  'gemini-weekly': 'Weekly',
  '3p-5h': '5h',
  '3p-weekly': 'Weekly',
};

// Codename windows the backend no longer sends. They get no label, since humanising
// the id would print the codename.
const RETIRED_WINDOW_IDS: ReadonlySet<string> = new Set(['seven_day_omelette', 'iguana_necktie']);

// Claude limits are named by translated labels; without a translator they have no label.
const CLAUDE_WINDOW_LABEL_KEYS: Readonly<Record<string, string>> = {
  five_hour: 'coworker.accounts.claude_session',
  seven_day: 'coworker.accounts.claude_weekly_all',
  seven_day_oauth_apps: 'coworker.accounts.claude_weekly_oauth_apps',
  seven_day_cowork: 'coworker.accounts.claude_weekly_cowork',
};

// Opus and Sonnet weekly windows name their model in the id itself.
const CLAUDE_FIXED_MODEL_NAMES: Readonly<Record<string, string>> = {
  seven_day_opus: 'Opus',
  seven_day_sonnet: 'Sonnet',
};

const CLAUDE_MODEL_WINDOW = /^seven_day_model_/;

// Account-level periods follow the reported duration; the id is only a fallback.
const PERIOD_LABELS: Readonly<Record<string, string>> = {
  weekly: 'Weekly',
  monthly: 'Monthly',
};

// Antigravity quota groups, keyed the way the quota panel expects them.
const ANTIGRAVITY_GROUP_PREFIXES: ReadonlyArray<readonly [string, string]> = [
  ['gemini-', 'antigravity-gemini-models'],
  ['3p-', 'antigravity-claude-and-gpt-models'],
];

const HOUR_SECONDS = 3600;
const DAY_SECONDS = 24 * HOUR_SECONDS;
const WEEK_SECONDS = 7 * DAY_SECONDS;
const MONTH_SECONDS_SET = new Set([30 * DAY_SECONDS, 365 * DAY_SECONDS / 12]);
const FIVE_HOUR_SECONDS = 5 * HOUR_SECONDS;
const ROLE_SUFFIX = /-(primary|secondary)$/;
const ADDITIONAL_LIMIT = /^additional-/;
// Upstream limit names pass only in a plain ASCII shape, without account-like punctuation.
const SAFE_LIMIT_NAME = /^[A-Za-z0-9][A-Za-z0-9 .+()-]{0,39}$/;
// Credit Manager labels a Codex additional window "<name> primary" or "<name> secondary".
const CREDIT_MANAGER_ROLE = /\s+(primary|secondary)$/;
// Credit Manager names a limit without a feature as "additional-<number>"; that is no name.
const UNNAMED_ADDITIONAL = /^additional-\d+$/;
const NUMBERED_LIMIT = /^limit-(\d+)$/;
const ASCII_ONLY = /^[\x20-\x7e]*$/;

export type QuotaCapacity = 'known' | 'unknown' | 'inconsistent';

export interface QuotaWindowView {
  key: string;
  // Null when the id cannot be made readable; the caller shows a generic label.
  label: string | undefined;
  durationSeconds?: number;
  partial: boolean;
  capacity: QuotaCapacity;
  // Remaining share of the window, 0-100. Null unless capacity is known.
  remainingPercent: number | null;
  unit: string;
  remaining?: number;
  limit?: number;
  used?: number;
  // Reported used ratio as a percentage, only when it is in range.
  reportedUsedPercent?: number;
  resetsAt?: string;
}

const isValidCount = (value: unknown): value is number => (
  typeof value === 'number' && Number.isFinite(value) && value >= 0
);

const durationLabel = (seconds: number): string | undefined => {
  if (seconds === FIVE_HOUR_SECONDS) return '5h';
  if (seconds === WEEK_SECONDS) return 'Weekly';
  if (MONTH_SECONDS_SET.has(seconds)) return 'Monthly';
  if (seconds > 0 && seconds % HOUR_SECONDS === 0) return `${seconds / HOUR_SECONDS}h`;
  return undefined;
};

const humanise = (id: string): string | undefined => {
  const words = id.split(/[-_]+/).filter(Boolean);
  if (words.length === 0 || !ASCII_ONLY.test(id)) return undefined;
  const [first, ...rest] = words;
  return [first.charAt(0).toUpperCase() + first.slice(1), ...rest].join(' ');
};

// xAI product ids are "weekly-<slug>" or "monthly-<slug>"; the slug is never shown.
const PRODUCT_PERIOD = /^(weekly|monthly)-/;

type Translate = (key: string, options?: Record<string, unknown>) => string;

// Credit Manager names an unnamed xAI product "产品 N"; the page shows it translated.
const PRODUCT_FALLBACK_LABEL = /^产品 (\d+)$/;

// xAI product windows carry the product in their label; the id prefix is never shown.
function productWindowLabel(window: ConnectedAccountWindow, duration: string | undefined, translate?: Translate): string | undefined {
  const raw = typeof window.label === 'string' ? window.label.trim() : '';
  const fallback = PRODUCT_FALLBACK_LABEL.exec(raw);
  const product = fallback
    ? translate?.('coworker.accounts.product_generic', { number: Number(fallback[1]) })
    : raw;
  if (!product) return undefined;
  const period = duration ?? PERIOD_LABELS[PRODUCT_PERIOD.exec(window.id.trim())?.[1] ?? ''];
  return period ? `${product} · ${period}` : product;
}

// Codex additional limits are named by an upstream id that must never be shown.
// A plain upstream name is used without Credit Manager's role suffix; otherwise the generic name is.
function additionalLimitBase(window: ConnectedAccountWindow, translate?: Translate): string | undefined {
  const raw = typeof window.label === 'string' ? window.label.trim() : '';
  const name = raw.replace(CREDIT_MANAGER_ROLE, '').trim();
  if (SAFE_LIMIT_NAME.test(name) && !UNNAMED_ADDITIONAL.test(name)) return name;
  return translate?.('coworker.accounts.additional_limit');
}

// A per-model weekly window names its model from the upstream label only when that label is a plain name.
function claudeModelWindowLabel(window: ConnectedAccountWindow, id: string, translate?: Translate): string | undefined {
  const raw = typeof window.label === 'string' ? window.label.trim() : '';
  const model = Object.hasOwn(CLAUDE_FIXED_MODEL_NAMES, id)
    ? CLAUDE_FIXED_MODEL_NAMES[id]
    : (SAFE_LIMIT_NAME.test(raw) ? raw : undefined);
  return model
    ? translate?.('coworker.accounts.claude_weekly_model', { model })
    : translate?.('coworker.accounts.claude_weekly_one_model');
}

export function antigravityQuotaGroupKey(id: string): string | undefined {
  const trimmed = id.trim();
  return ANTIGRAVITY_GROUP_PREFIXES.find(([prefix]) => trimmed.startsWith(prefix))?.[1];
}

export function windowLabel(window: ConnectedAccountWindow, translate?: Translate): string | undefined {
  const id = window.id.trim();
  if (!id || RETIRED_WINDOW_IDS.has(id)) return undefined;
  const duration = isValidCount(window.duration_seconds) ? durationLabel(window.duration_seconds) : undefined;
  if (window.scope === 'product') return productWindowLabel(window, duration, translate);
  if (Object.hasOwn(PERIOD_LABELS, id)) return duration ?? PERIOD_LABELS[id];
  if (Object.hasOwn(CLAUDE_WINDOW_LABEL_KEYS, id)) return translate?.(CLAUDE_WINDOW_LABEL_KEYS[id]);
  if (Object.hasOwn(CLAUDE_FIXED_MODEL_NAMES, id) || CLAUDE_MODEL_WINDOW.test(id)) {
    return claudeModelWindowLabel(window, id, translate);
  }
  if (Object.hasOwn(KNOWN_WINDOW_LABELS, id)) return KNOWN_WINDOW_LABELS[id];

  const role = ROLE_SUFFIX.exec(id);
  const family = role ? id.slice(0, role.index) : id;
  // Numbered limits (limit-1) are anonymous; the duration alone names them when known.
  const numbered = NUMBERED_LIMIT.exec(family);
  if (duration && numbered) return duration;
  const base = ADDITIONAL_LIMIT.test(family) ? additionalLimitBase(window, translate)
    : numbered ? translate?.('coworker.accounts.quota_numbered', { number: Number(numbered[1]) })
      : humanise(family);
  if (!base) return undefined;
  if (duration) return `${base} ${duration}`;
  if (role) return `${base} ${role[1].charAt(0).toUpperCase()}${role[1].slice(1)}`;
  return base;
}

interface CapacityResult {
  capacity: QuotaCapacity;
  remainingPercent: number | null;
}

// Remaining, used and limit must agree. Any contradiction makes the window
// inconsistent: no percentage is drawn, and the reported values stay visible.
function windowCapacity(window: ConnectedAccountWindow): CapacityResult {
  const inconsistent: CapacityResult = { capacity: 'inconsistent', remainingPercent: null };
  const { remaining, used, limit, used_ratio: usedRatio, unit } = window;
  const present = [remaining, used, limit, usedRatio].filter((value) => value != null);
  if (present.some((value) => !isValidCount(value))) return inconsistent;
  if (limit != null && (limit === 0 || (unit === 'percentage' && limit > 100))) return inconsistent;
  if (usedRatio != null && usedRatio > 1) return inconsistent;

  const denominator = limit ?? (unit === 'percentage' ? 100 : undefined);
  if (denominator !== undefined && ((remaining ?? 0) > denominator || (used ?? 0) > denominator)) {
    return inconsistent;
  }

  const ratios: number[] = [];
  if (denominator !== undefined && remaining != null) ratios.push(remaining / denominator);
  if (denominator !== undefined && used != null) ratios.push(1 - used / denominator);
  if (usedRatio != null) ratios.push(1 - usedRatio);
  if (ratios.length === 0) return { capacity: 'unknown', remainingPercent: null };
  if (ratios.some((ratio) => Math.abs(ratio - ratios[0]) > 0.000001)) return inconsistent;
  return { capacity: 'known', remainingPercent: ratios[0] * 100 };
}

export function buildQuotaWindowView(window: ConnectedAccountWindow, index: number, translate?: Translate): QuotaWindowView {
  const { capacity, remainingPercent } = windowCapacity(window);
  const reportedUsed = window.used_ratio;
  const resetsAt = window.resets_at && Number.isFinite(Date.parse(window.resets_at)) ? window.resets_at : undefined;
  return {
    // Position-based so raw window ids never reach the DOM through row keys.
    key: `window-${index}`,
    label: windowLabel(window, translate),
    durationSeconds: isValidCount(window.duration_seconds) ? window.duration_seconds : undefined,
    partial: window.partial === true,
    capacity,
    remainingPercent,
    unit: window.unit,
    remaining: isValidCount(window.remaining) ? window.remaining : undefined,
    limit: isValidCount(window.limit) ? window.limit : undefined,
    used: isValidCount(window.used) ? window.used : undefined,
    reportedUsedPercent: isValidCount(reportedUsed) && reportedUsed <= 1 ? reportedUsed * 100 : undefined,
    resetsAt,
  };
}

// Only windows with a computable remaining percentage become bars.
export function toDisplayQuota(view: QuotaWindowView, label: string): DisplayQuota | undefined {
  if (view.capacity !== 'known' || view.remainingPercent === null) return undefined;
  return {
    key: view.key,
    label,
    percent: view.remainingPercent,
    barPercent: view.remainingPercent,
    percentKind: 'remaining',
    status: quotaRemainingStatus(view.remainingPercent),
    resetText: view.resetsAt,
    windowSeconds: view.durationSeconds,
  };
}
