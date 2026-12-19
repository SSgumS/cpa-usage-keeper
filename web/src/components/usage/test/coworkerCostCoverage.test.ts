import { describe, expect, it } from 'vitest'
import { summarizeCostCoverage } from '../coworkerCostCoverage'

describe('summarizeCostCoverage', () => {
  it('treats cost_unknown_count as inclusive of pending rows and reports them separately', () => {
    expect(summarizeCostCoverage({
      requests: 10,
      cost_covered: 6,
      cost_unknown_count: 4,
      cost_provisional_count: 1,
      cost_pending_count: 3,
    })).toEqual({ requests: 10, priced: 6, unknownOnly: 1, pending: 3, provisional: 1 })
  })

  it('never reports a negative unknown-only count when pending exceeds the unknown total', () => {
    expect(summarizeCostCoverage({
      requests: 2,
      cost_covered: 2,
      cost_unknown_count: 0,
      cost_provisional_count: 0,
      cost_pending_count: 1,
    }).unknownOnly).toBe(0)
  })

  it('keeps a range with no unknown or pending rows at zero for both', () => {
    expect(summarizeCostCoverage({
      requests: 5,
      cost_covered: 5,
      cost_unknown_count: 0,
      cost_provisional_count: 0,
      cost_pending_count: 0,
    })).toEqual({ requests: 5, priced: 5, unknownOnly: 0, pending: 0, provisional: 0 })
  })
})
