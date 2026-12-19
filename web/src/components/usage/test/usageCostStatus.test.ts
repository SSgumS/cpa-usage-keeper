import { describe, expect, it } from 'vitest'
import { resolveUsageCost } from '../usageCostStatus'

describe('resolveUsageCost', () => {
  it('keeps Admin legacy rows as final with USD amount when cost_available is true', () => {
    expect(resolveUsageCost({ cost_available: true, cost_usd: 1.25 })).toEqual({ status: 'final', usd: 1.25 })
  })

  it('treats Admin legacy rows without a price as unknown with no amount', () => {
    expect(resolveUsageCost({ cost_available: false, cost_usd: 0 })).toEqual({ status: 'unknown', usd: null })
  })

  it('converts coworker micro-USD amounts exactly and keeps a final zero as a real zero', () => {
    expect(resolveUsageCost({ cost_status: 'final', cost_available: true, cost_micro_usd: 0 })).toEqual({ status: 'final', usd: 0 })
    expect(resolveUsageCost({ cost_status: 'final', cost_available: true, cost_micro_usd: 1_500_000 })).toEqual({ status: 'final', usd: 1.5 })
  })

  it('keeps provisional amounts visible while marking them provisional', () => {
    expect(resolveUsageCost({ cost_status: 'provisional', cost_available: true, cost_micro_usd: 500_000 })).toEqual({ status: 'provisional', usd: 0.5 })
  })

  it('never shows an amount for pending or unknown rows even when a stale value is present', () => {
    expect(resolveUsageCost({ cost_status: 'pending', cost_available: false, cost_micro_usd: 900_000 })).toEqual({ status: 'pending', usd: null })
    expect(resolveUsageCost({ cost_status: 'unknown', cost_available: false, cost_micro_usd: 900_000 })).toEqual({ status: 'unknown', usd: null })
  })
})
