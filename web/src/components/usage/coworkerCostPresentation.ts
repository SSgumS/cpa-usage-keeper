import type { CostCoverageSummary } from './coworkerCostCoverage'

export interface OverviewCostPresentation {
  amount: boolean
  partial: boolean
  provisional: boolean
}

// Coverage is authoritative when present: a range with requests but no priced rows must not show a $0 total.
export function overviewCostPresentation({
  costAvailable,
  coverage,
  coverageRequired = false,
}: {
  costAvailable: boolean
  coverage: CostCoverageSummary | null
  coverageRequired?: boolean
}): OverviewCostPresentation {
  if (!coverage) {
    return { amount: costAvailable && !coverageRequired, partial: false, provisional: false }
  }
  if (coverage.requests > 0 && coverage.priced === 0) {
    return { amount: false, partial: false, provisional: false }
  }
  const unpricedRequests = coverage.unknownOnly + coverage.pending
  return {
    amount: true,
    partial: unpricedRequests > 0,
    provisional: coverage.provisional > 0,
  }
}
