// @vitest-environment happy-dom

import { act } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, describe, expect, it } from 'vitest'
import i18n from '@/i18n'
import { LoginPage } from '../LoginPage'

const noop = async () => undefined

describe('LoginPage tabs', () => {
  let container: HTMLDivElement
  let root: Root

  beforeEach(async () => {
    globalThis.IS_REACT_ACT_ENVIRONMENT = true
    await i18n.changeLanguage('en')
    container = document.createElement('div')
    document.body.appendChild(container)
    root = createRoot(container)
  })

  afterEach(async () => {
    await act(async () => root.unmount())
    container.remove()
  })

  const tabLabels = () => Array.from(container.querySelectorAll('[role="tab"]')).map((tab) => tab.textContent?.trim())

  const selectedTab = () => container.querySelector(`[role="tablist"][aria-label="${i18n.t('auth.login_method')}"] [aria-selected="true"]`)?.textContent?.trim()

  it('opens on the coworker tab', async () => {
    await act(async () => root.render(<LoginPage onPasswordSubmit={noop} onAPIKeySubmit={noop} onCoworkerKeySubmit={noop} />))
    expect(selectedTab()).toBe(i18n.t('auth.coworker_tab'))
  })

  it('opens on the administrator tab when an administrator sign-in error must be shown', async () => {
    await act(async () => root.render(<LoginPage adminError="sso denied" onPasswordSubmit={noop} onAPIKeySubmit={noop} onCoworkerKeySubmit={noop} />))
    expect(selectedTab()).toBe(i18n.t('auth.admin_tab'))
    expect(container.textContent).toContain('sso denied')
  })

  it('offers the API key tab by default', async () => {
    await act(async () => root.render(<LoginPage onPasswordSubmit={noop} onAPIKeySubmit={noop} onCoworkerKeySubmit={noop} />))
    expect(tabLabels()).toContain(i18n.t('auth.api_key_tab'))
  })

  it('hides the API key tab when the instance refuses API key login', async () => {
    await act(async () => root.render(<LoginPage apiKeyLoginEnabled={false} onPasswordSubmit={noop} onAPIKeySubmit={noop} onCoworkerKeySubmit={noop} />))
    expect(tabLabels()).not.toContain(i18n.t('auth.api_key_tab'))
    expect(tabLabels()).toContain(i18n.t('auth.coworker_tab'))
  })
})
