import { describe, expect, it } from 'vitest';
import { backendLabel, planBadgeModel, providerDisplayName, providerGroupNumbers, providerIdentity, numberedTitleIndexes } from '../accountsPlanBrand';

describe('planBadgeModel', () => {
  it('maps Claude plans that arrive with underscores to the hyphenated badge keys', () => {
    expect(planBadgeModel('claude', 'max_20x')).toMatchObject({ kind: 'claude-max20x' });
    expect(planBadgeModel('claude', 'max_5x')).toMatchObject({ kind: 'claude-max5x' });
    expect(planBadgeModel('claude', 'max')).toMatchObject({ kind: 'claude-max' });
    expect(planBadgeModel('claude', 'pro')).toMatchObject({ kind: 'claude-pro' });
  });

  it('maps a Codex pro plan to pro-20x, the tier the feed means by it', () => {
    expect(planBadgeModel('codex', 'pro')).toMatchObject({ kind: 'codex-pro20x' });
    expect(planBadgeModel('codex', 'plus')).toMatchObject({ kind: 'codex-plus' });
  });

  it('maps underscored Antigravity tiers to their badge kinds', () => {
    expect(planBadgeModel('antigravity', 'ultra_lite')).toMatchObject({ kind: 'antigravity-ultra-lite' });
  });

  it('uses a neutral badge that keeps the plan text for unknown plans', () => {
    expect(planBadgeModel('kimi', 'Allegretto')).toEqual({ kind: 'neutral', fallbackLabel: 'Allegretto' });
    expect(planBadgeModel('claude', 'max_99x')).toEqual({ kind: 'neutral', fallbackLabel: 'max_99x' });
  });

  it('returns nothing when there is no plan text', () => {
    expect(planBadgeModel('claude', undefined)).toBeUndefined();
    expect(planBadgeModel('claude', '   ')).toBeUndefined();
  });
});

describe('providerIdentity', () => {
  it('spells known providers with their brand names', () => {
    expect(providerIdentity('claude')).toEqual({ kind: 'brand', name: 'Claude' });
    expect(providerIdentity('xai')).toEqual({ kind: 'brand', name: 'xAI' });
    expect(providerIdentity('devin')).toEqual({ kind: 'brand', name: 'Devin' });
    expect(providerIdentity('githubcopilot')).toEqual({ kind: 'brand', name: 'GitHub Copilot' });
    expect(providerIdentity(' Claude ')).toEqual({ kind: 'brand', name: 'Claude' });
  });

  it('shows a generic OpenAI-compatible label for compatibility groups and never the raw string', () => {
    expect(providerIdentity('openai-compatibility/secret-group-name')).toEqual({ kind: 'openai-compatible' });
    expect(providerIdentity('openai-compatibility')).toEqual({ kind: 'openai-compatible' });
  });

  it('shows a generic label for opaque or unknown providers and never the raw string', () => {
    expect(providerIdentity('pseudonym-7f3a')).toEqual({ kind: 'generic' });
    expect(providerIdentity('')).toEqual({ kind: 'generic' });
  });
});

describe('standard provider names', () => {
  it.each([
    ['gemini-cli', 'Gemini CLI'],
    ['aistudio', 'Google AI Studio'],
    ['copilot', 'GitHub Copilot'],
    ['kimi-ai', 'Kimi'],
    ['kimi-code', 'Kimi Code'],
    ['iflow', 'iFlow'],
    ['vertex', 'Vertex AI'],
    ['vertex-ai', 'Vertex AI'],
    ['qwen', 'Qwen'],
    ['meta', 'Meta'],
    ['xai', 'xAI'],
    ['interactions', 'Gemini Interactions'],
  ])('spells %s as %s', (provider, name) => {
    expect(providerDisplayName(provider, (key) => key)).toBe(name);
  });
});

describe('providerGroupNumbers', () => {
  it('numbers identities with several provider values by sorted value and leaves single values unnumbered', () => {
    const numbers = providerGroupNumbers([
      'openai-compatibility/group-9c1d',
      'openai-compatibility/group-7f3a',
      'openai-compatibility/group-9c1d',
      'claude',
    ]);
    expect(numbers.get('openai-compatibility/group-7f3a')).toBe(1);
    expect(numbers.get('openai-compatibility/group-9c1d')).toBe(2);
    expect(numbers.has('claude')).toBe(false);
  });
});

describe('backendLabel', () => {
  const translate = (key: string) => key;

  it('joins the provider name, its group number and the model, using other model for an unresolved model', () => {
    const numbers = providerGroupNumbers(['openai-compatibility/group-7f3a', 'openai-compatibility/group-9c1d']);
    expect(backendLabel('openai-compatibility/group-9c1d', 'glm-4.6', translate, numbers))
      .toBe('coworker.accounts.provider_openai_compatible 2 · glm-4.6');
    expect(backendLabel('claude', '', translate, numbers)).toBe('Claude · coworker.accounts.routing_other_model');
  });

  it('names an unknown provider with its model when the model is known', () => {
    expect(backendLabel('', 'gemini-2.5-flash', translate, new Map()))
      .toBe('coworker.accounts.routing_unknown_backend · gemini-2.5-flash');
  });

  it('names an unknown provider with no model as a plain unknown backend', () => {
    expect(backendLabel('', '', translate, new Map())).toBe('coworker.accounts.routing_unknown_backend');
  });
});

describe('numberedTitleIndexes', () => {
  it('numbers only providers that appear more than once, in feed order', () => {
    const providers = ['claude', 'devin', 'claude', 'kimi', 'devin', 'claude'];
    expect(numberedTitleIndexes(providers)).toEqual([1, 1, 2, undefined, 2, 3]);
  });

  it('numbers generic and compatibility groups with their own counters', () => {
    expect(numberedTitleIndexes(['pseudonym-a', 'openai-compatibility/x', 'pseudonym-b', 'openai-compatibility/y'])).toEqual([1, 1, 2, 2]);
  });
});
