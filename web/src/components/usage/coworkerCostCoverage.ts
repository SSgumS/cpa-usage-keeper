// Coworker cost coverage for one range. cost_unknown_count includes pending rows,
// so the unknown-only figure subtracts them to keep each row in exactly one bucket.
export interface CoworkerCostCoverageCounts {
  requests: number
  cost_covered: number
  cost_unknown_count: number
  cost_provisional_count: number
  cost_pending_count: number
}

export interface CostCoverageSummary {
  requests: number
  priced: number
  unknownOnly: number
  pending: number
  provisional: number
}

export function summarizeCostCoverage(counts: CoworkerCostCoverageCounts): CostCoverageSummary {
  const pending = Math.max(counts.cost_pending_count, 0)
  return {
    requests: counts.requests,
    priced: counts.cost_covered,
    unknownOnly: Math.max(counts.cost_unknown_count - pending, 0),
    pending,
    provisional: counts.cost_provisional_count,
  }
}
