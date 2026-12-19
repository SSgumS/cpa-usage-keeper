// Shared cost reading for Admin and coworker rows. Admin rows carry USD and
// cost_available; coworker rows carry micro-USD and cost_status. Only final and
// provisional rows expose an amount; pending and unknown never render as zero.
export type UsageCostStatus = 'final' | 'provisional' | 'unknown' | 'pending'

export interface UsageCostInput {
  cost_status?: UsageCostStatus
  cost_available?: boolean
  cost_usd?: number
  cost_micro_usd?: number
}

export interface UsageCostView {
  status: UsageCostStatus
  usd: number | null
}

export function resolveUsageCost(input: UsageCostInput): UsageCostView {
  const status = input.cost_status ?? (input.cost_available === true ? 'final' : 'unknown')
  const usd = typeof input.cost_micro_usd === 'number'
    ? input.cost_micro_usd / 1_000_000
    : typeof input.cost_usd === 'number' ? input.cost_usd : null
  return { status, usd: status === 'final' || status === 'provisional' ? usd : null }
}
