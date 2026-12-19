export interface SessionCostSource {
  total_count: number
  unpriced_count: number
  known_cost_usd: number
  cost_provisional_count?: number
  cost_pending_count?: number
}

export interface SessionCostPresentation {
  amount: boolean
  partial: boolean
  provisional: boolean
  pending: boolean
}

// unpriced_count already includes pending rows, so pending is only a label refinement.
export function sessionCostPresentation(session: SessionCostSource): SessionCostPresentation {
  const amount = session.unpriced_count < session.total_count
  return {
    amount,
    partial: amount && session.unpriced_count > 0,
    provisional: amount && (session.cost_provisional_count ?? 0) > 0,
    pending: (session.cost_pending_count ?? 0) > 0,
  }
}
