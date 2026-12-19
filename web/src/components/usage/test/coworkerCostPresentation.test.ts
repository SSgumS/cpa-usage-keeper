import { describe, expect, it } from 'vitest'
import { overviewCostPresentation } from '../coworkerCostPresentation'
import { sessionCostPresentation } from '../sessionCostPresentation'

describe('overviewCostPresentation', () => {
  it('never shows an amount when every request in range is unknown or pending', () => {
    const presentation = overviewCostPresentation({
      costAvailable: false,
      coverage: { requests: 4, priced: 0, unknownOnly: 1, pending: 3, provisional: 0 },
    })
    expect(presentation).toEqual({ amount: false, partial: false, provisional: false })
  })

  it('marks a priced total as partial when some requests remain unpriced', () => {
    expect(overviewCostPresentation({
      costAvailable: true,
      coverage: { requests: 4, priced: 2, unknownOnly: 1, pending: 1, provisional: 0 },
    })).toEqual({ amount: true, partial: true, provisional: false })
  })

  it('keeps an explicit zero as a real amount when every request is priced at zero', () => {
    expect(overviewCostPresentation({
      costAvailable: true,
      coverage: { requests: 3, priced: 3, unknownOnly: 0, pending: 0, provisional: 0 },
    })).toEqual({ amount: true, partial: false, provisional: false })
  })

  it('flags provisional amounts without hiding them', () => {
    expect(overviewCostPresentation({
      costAvailable: true,
      coverage: { requests: 2, priced: 2, unknownOnly: 0, pending: 0, provisional: 1 },
    })).toEqual({ amount: true, partial: false, provisional: true })
  })

  it('hides an amount while coworker coverage has not loaded, even when the total looks priced', () => {
    expect(overviewCostPresentation({ costAvailable: true, coverage: null, coverageRequired: true })).toEqual({ amount: false, partial: false, provisional: false })
  })

  it('hides an amount while coverage has not loaded and the total is unavailable', () => {
    expect(overviewCostPresentation({ costAvailable: false, coverage: null })).toEqual({ amount: false, partial: false, provisional: false })
  })

  it('keeps the Admin availability rule when no coverage applies', () => {
    expect(overviewCostPresentation({ costAvailable: true, coverage: null })).toEqual({ amount: true, partial: false, provisional: false })
  })
})

describe('sessionCostPresentation', () => {
  it('shows no amount for a session whose requests are all unpriced, including pending', () => {
    expect(sessionCostPresentation({ total_count: 3, unpriced_count: 3, known_cost_usd: 0, cost_pending_count: 2, cost_provisional_count: 0 }))
      .toEqual({ amount: false, partial: false, provisional: false, pending: true })
  })

  it('shows the known amount with a partial marker when only some requests are unpriced', () => {
    expect(sessionCostPresentation({ total_count: 4, unpriced_count: 1, known_cost_usd: 1.25, cost_pending_count: 0, cost_provisional_count: 0 }))
      .toEqual({ amount: true, partial: true, provisional: false, pending: false })
  })

  it('flags provisional rows on a fully priced session', () => {
    expect(sessionCostPresentation({ total_count: 2, unpriced_count: 0, known_cost_usd: 0.5, cost_pending_count: 0, cost_provisional_count: 2 }))
      .toEqual({ amount: true, partial: false, provisional: true, pending: false })
  })

  it('treats a session with no unpriced rows and no coverage fields as a plain amount', () => {
    expect(sessionCostPresentation({ total_count: 2, unpriced_count: 0, known_cost_usd: 0 }))
      .toEqual({ amount: true, partial: false, provisional: false, pending: false })
  })
})
