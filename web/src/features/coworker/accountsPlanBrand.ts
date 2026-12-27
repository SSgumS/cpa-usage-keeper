import { resolveSubscriptionBadge, type SubscriptionBadgeModel } from '../../components/usage/shared/SubscriptionBadge';

// Feed plan names that Credit Manager does not spell like the badge map.
const PLAN_ALIASES: Readonly<Record<string, Readonly<Record<string, string>>>> = {
  codex: { pro: 'pro-20x' },
};

type Translate = (key: string) => string;

// An empty label means the login is not in the inventory. An unresolved model
// reads as "Other model" for a named backend, because the name was withheld.
export function backendLabel(label: string, model: string, translate: Translate): string {
  const modelName = model.trim();
  if (label.trim() === '') {
    const unknown = translate('coworker.accounts.routing_unknown_backend');
    return modelName ? `${unknown} · ${modelName}` : unknown;
  }
  return `${label.trim()} · ${modelName || translate('coworker.accounts.routing_other_model')}`;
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
