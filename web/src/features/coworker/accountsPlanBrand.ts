import { resolveSubscriptionBadge, type SubscriptionBadgeModel } from '../../components/usage/shared/SubscriptionBadge';

// Brand spellings for providers the admin surface already knows. Anything else
// is shown with a generic label; the raw provider string is never a title.
const BRAND_NAMES: Readonly<Record<string, string>> = {
  aistudio: 'Google AI Studio',
  anthropic: 'Anthropic',
  antigravity: 'Antigravity',
  claude: 'Claude',
  cline: 'Cline',
  codebuddy: 'CodeBuddy',
  codex: 'Codex',
  cohere: 'Cohere',
  deepseek: 'DeepSeek',
  devin: 'Devin',
  doubao: 'Doubao',
  doubaowork: 'Doubao Work',
  gemini: 'Gemini',
  copilot: 'GitHub Copilot',
  githubcopilot: 'GitHub Copilot',
  'gemini-cli': 'Gemini CLI',
  'gemini-interactions': 'Gemini Interactions',
  hunyuan: 'Hunyuan',
  iflow: 'iFlow',
  interactions: 'Gemini Interactions',
  kimi: 'Kimi',
  'kimi-ai': 'Kimi',
  'kimi-code': 'Kimi Code',
  'kimi.ai': 'Kimi',
  'kimi.com': 'Kimi',
  meta: 'Meta',
  minimax: 'MiniMax',
  mistral: 'Mistral',
  muse: 'Muse',
  opencode: 'OpenCode',
  'opencode-zen-free': 'OpenCode Zen Free',
  openai: 'OpenAI',
  pi: 'Pi',
  qoder: 'Qoder',
  qwen: 'Qwen',
  roocode: 'Roo Code',
  stepfun: 'StepFun',
  trae: 'Trae',
  vertex: 'Vertex AI',
  'vertex-ai': 'Vertex AI',
  workbuddy: 'WorkBuddy',
  xai: 'xAI',
  xiaomimimo: 'Xiaomi MiMo',
  zai: 'Z.ai',
  zcode: 'ZCode',
};

// Feed plan names that Credit Manager does not spell like the badge map.
const PLAN_ALIASES: Readonly<Record<string, Readonly<Record<string, string>>>> = {
  codex: { pro: 'pro-20x' },
};

export type ProviderIdentity =
  | { kind: 'brand'; name: string }
  | { kind: 'openai-compatible' }
  | { kind: 'generic' };

export function providerIdentity(provider: string): ProviderIdentity {
  const normalized = provider.trim().toLowerCase();
  if (normalized === 'openai-compatibility' || normalized.startsWith('openai-compatibility/')) {
    return { kind: 'openai-compatible' };
  }
  if (Object.hasOwn(BRAND_NAMES, normalized)) return { kind: 'brand', name: BRAND_NAMES[normalized] };
  return { kind: 'generic' };
}

type Translate = (key: string) => string;

export function providerDisplayName(provider: string, translate: Translate): string {
  const identity = providerIdentity(provider);
  if (identity.kind === 'brand') return identity.name;
  if (identity.kind === 'openai-compatible') return translate('coworker.accounts.provider_openai_compatible');
  return translate('coworker.accounts.provider_generic');
}

function identityKey(provider: string): string {
  const identity = providerIdentity(provider);
  return identity.kind === 'brand' ? `brand:${identity.name}` : identity.kind;
}

// A provider identity with several distinct provider values (two OpenAI-compatible
// groups, say) numbers each value, in sorted order so every view agrees.
// Single-value identities stay unnumbered. Keys are the trimmed provider values.
export function providerGroupNumbers(providers: readonly string[]): Map<string, number> {
  const valuesByIdentity = new Map<string, Set<string>>();
  for (const provider of providers) {
    const value = provider.trim();
    if (value === '') continue;
    const key = identityKey(value);
    const values = valuesByIdentity.get(key) ?? new Set<string>();
    values.add(value);
    valuesByIdentity.set(key, values);
  }
  const numbers = new Map<string, number>();
  for (const values of valuesByIdentity.values()) {
    if (values.size < 2) continue;
    [...values].sort().forEach((value, index) => numbers.set(value, index + 1));
  }
  return numbers;
}

// Card titles: a repeated provider value takes its group number; other repeated
// identities (several logins under one provider) take a sequence per login.
export function numberedTitleIndexes(providers: readonly string[]): Array<number | undefined> {
  const groupNumbers = providerGroupNumbers(providers);
  const counts = new Map<string, number>();
  for (const provider of providers) counts.set(identityKey(provider), (counts.get(identityKey(provider)) ?? 0) + 1);
  const next = new Map<string, number>();
  return providers.map((provider) => {
    const group = groupNumbers.get(provider.trim());
    if (group !== undefined) return group;
    const key = identityKey(provider);
    if ((counts.get(key) ?? 0) < 2) return undefined;
    const value = (next.get(key) ?? 0) + 1;
    next.set(key, value);
    return value;
  });
}

// An empty provider means the login is not in the inventory. An unresolved model
// reads as "Other model" for a known provider, because the name was withheld.
export function backendLabel(
  provider: string,
  model: string,
  translate: Translate,
  groupNumbers: ReadonlyMap<string, number>,
): string {
  const value = provider.trim();
  const modelName = model.trim();
  if (value === '') {
    const unknown = translate('coworker.accounts.routing_unknown_backend');
    return modelName ? `${unknown} · ${modelName}` : unknown;
  }
  const number = groupNumbers.get(value);
  const name = providerDisplayName(value, translate);
  const title = number === undefined ? name : `${name} ${number}`;
  return `${title} · ${model.trim() || translate('coworker.accounts.routing_other_model')}`;
}

// Feed plans like max_20x are spelled with hyphens in the badge map; a feed
// plan that matches nothing becomes a neutral badge that keeps its text.
export function planBadgeModel(provider: string, plan: string | undefined): SubscriptionBadgeModel | undefined {
  const trimmed = plan?.trim() ?? '';
  if (!trimmed) return undefined;
  const providerKey = provider.trim().toLowerCase();
  const lower = trimmed.toLowerCase();
  const alias = PLAN_ALIASES[providerKey]?.[lower];
  const candidates = [trimmed, alias ?? lower.replace(/_/g, '-')];
  for (const candidate of candidates) {
    const badge = resolveSubscriptionBadge({ provider: providerKey, plan: candidate });
    if (badge) return badge;
  }
  return { kind: 'neutral', fallbackLabel: trimmed };
}
