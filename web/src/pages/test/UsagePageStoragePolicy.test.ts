// @vitest-environment happy-dom
import { describe, expect, it, vi } from 'vitest'
import { clearLegacyUsageRangeKey } from '../UsagePage'

const LEGACY_CUSTOM_RANGE_KEY = 'cli-proxy-usage-custom-range-v1'

describe('UsagePage legacy Admin custom-range key', () => {
  it('removes the legacy key for Admin sessions', () => {
    const storage = { removeItem: vi.fn() }
    clearLegacyUsageRangeKey(storage, false)
    expect(storage.removeItem).toHaveBeenCalledWith(LEGACY_CUSTOM_RANGE_KEY)
  })

  it('never removes the Admin legacy key during a coworker session', () => {
    const storage = { removeItem: vi.fn() }
    clearLegacyUsageRangeKey(storage, true)
    expect(storage.removeItem).not.toHaveBeenCalled()
  })

  it('tolerates storage that refuses removal', () => {
    const storage = { removeItem: vi.fn(() => { throw new Error('blocked') }) }
    expect(() => clearLegacyUsageRangeKey(storage, false)).not.toThrow()
  })

  it('does nothing when storage is unavailable', () => {
    expect(() => clearLegacyUsageRangeKey(undefined, false)).not.toThrow()
  })
})
