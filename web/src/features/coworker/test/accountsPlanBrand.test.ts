import { describe, expect, it } from 'vitest';
import { backendLabel, planBadgeModel } from '../accountsPlanBrand';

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

describe('backendLabel', () => {
  const translate = (key: string) => key;

  it('joins the server label and the model, using other model for an unresolved model', () => {
    expect(backendLabel('OpenAI-compatible 1', 'glm-4.6', translate)).toBe('OpenAI-compatible 1 · glm-4.6');
    expect(backendLabel('Claude', '', translate)).toBe('Claude · coworker.accounts.routing_other_model');
  });

  it('names a backend without a label as unknown, with its model when that is known', () => {
    expect(backendLabel('', 'gemini-2.5-flash', translate))
      .toBe('coworker.accounts.routing_unknown_backend · gemini-2.5-flash');
    expect(backendLabel('', '', translate)).toBe('coworker.accounts.routing_unknown_backend');
  });
});
