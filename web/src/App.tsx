import { useCallback, useEffect, useState, type ReactNode } from 'react';
import { useTranslation } from 'react-i18next';
import './App.css';
import './embed/cpamcEmbed.css';
import { ApiError, appPath, clearEmbedSessionToken, getSession, login, loginWithCPAAPIKey, startOIDCLogin } from './lib/api';
import type { AuthRole, AuthSessionAPIKeySummary } from './lib/types';
import { AppFooter } from './components/AppFooter';
import { isKeyViewerPath, type KeyViewerPath } from './features/key-viewer';
import { KeyRankingPage } from './pages/KeyRankingPage';
import { CoworkerShell, isCoworkerPath, type CoworkerPath } from './features/coworker';
import { loginWithCoworkerKey } from './lib/api';
import { KeyAnalysisPage } from './pages/KeyAnalysisPage';
import { KeyOverviewPage } from './pages/KeyOverviewPage';
import { useFirstRevealRegistry } from './components/usage/FirstRevealMotion';
import { LoginBackdrop, LoginPage } from './pages/LoginPage';
import { UsagePage } from './pages/UsagePage';
import { cpamcEmbedSearch, isCPAMCEmbed } from './embed/cpamcEmbed';
import { getUsageTabPath, resolveUsageTabFromPath, stripAppBasePath } from './lib/usageNavigation';
import { useUsageStatsStore } from './stores/useUsageStatsStore';

type AuthState = 'checking' | 'authenticated' | 'unauthenticated';
const getInitialKeyViewerPath = (): KeyViewerPath => {
  if (typeof window === 'undefined') return '/key-overview';
  const currentPath = stripAppBasePath(window.location.pathname, window.__APP_BASE_PATH__) ?? '/';
  return isKeyViewerPath(currentPath) ? currentPath : '/key-overview';
};

// coworker 初始落点只认六个 coworker 路径；其他路径一律回 coworker 首页。
const getInitialCoworkerPath = (): CoworkerPath => {
  if (typeof window === 'undefined') return '/coworker';
  const currentPath = stripAppBasePath(window.location.pathname, window.__APP_BASE_PATH__) ?? '/';
  return isCoworkerPath(currentPath) ? currentPath : '/coworker';
};

// 后端下发的角色先验合法性再进会话状态：缺失或未知角色绝不默认成 admin。
// (ref: DL-008)
const isKnownRole = (role: AuthRole | undefined): role is AuthRole => (
  role === 'admin' || role === 'api_key_viewer' || role === 'coworker'
);

export const getRoleHomePath = (role: AuthRole): '/' | '/key-overview' | '/coworker' => (
  role === 'api_key_viewer' ? '/key-overview' : role === 'coworker' ? '/coworker' : '/'
);

export const getRoleTargetPath = (
  role: AuthRole,
  currentPath: string,
  rankingEnabled = false,
): string => {
  // 路径白名单与会话角色共同决定落点；未知路径只回到该角色自己的首页。
  if (!rankingEnabled && (currentPath === '/ranking' || currentPath === '/key-ranking')) return getRoleHomePath(role);
  if (role === 'api_key_viewer') {
    return isKeyViewerPath(currentPath) ? currentPath : '/key-overview';
  }
  // coworker 落在六个 coworker 页面之一；其他路径一律回到 coworker 首页。
  if (role === 'coworker') {
    return isCoworkerPath(currentPath) ? currentPath : '/coworker';
  }
  if (currentPath === '/') return '/';

  const usageTab = resolveUsageTabFromPath(currentPath);
  if (!usageTab) return '/';
  return getUsageTabPath(usageTab);
};

export const shouldNormalizeRolePath = (
  role: AuthRole,
  currentPath: string,
  rankingEnabled = false,
): boolean => currentPath !== getRoleTargetPath(role, currentPath, rankingEnabled);

export const getOIDCLoginErrorKey = (code: string): string => {
  const allowed = ['oidc_canceled', 'oidc_expired', 'oidc_denied', 'oidc_unavailable', 'oidc_public_origin', 'login_rate_limited'];
  return allowed.includes(code) ? `auth.${code}` : 'auth.oidc_failed';
};

function App() {
  const { t } = useTranslation();
  const [authState, setAuthState] = useState<AuthState>('checking');
  const [authRole, setAuthRole] = useState<AuthRole | null>(null);
  const [sessionAPIKey, setSessionAPIKey] = useState<AuthSessionAPIKeySummary | undefined>();
  const [rankingEnabled, setRankingEnabled] = useState(false);
  const [apiKeyLoginEnabled, setAPIKeyLoginEnabled] = useState(true);
  const [keyViewerPath, setKeyViewerPath] = useState<KeyViewerPath>(getInitialKeyViewerPath);
  const [coworkerPath, setCoworkerPath] = useState<CoworkerPath>(getInitialCoworkerPath);
  const [adminLoginErrorKey, setAdminLoginErrorKey] = useState('');
  const [apiKeyLoginError, setAPIKeyLoginError] = useState('');
  const [submitting, setSubmitting] = useState(false);
  const [oidcLoginEnabled, setOIDCLoginEnabled] = useState(false);
  const clearUsageStats = useUsageStatsStore((state) => state.clearUsageStats);
  const keyViewerFirstRevealRegistry = useFirstRevealRegistry();
  const resetKeyViewerFirstReveal = keyViewerFirstRevealRegistry.reset;
  const isEmbeddedInCPAMC = isCPAMCEmbed();

  const clearSession = useCallback(() => {
    clearEmbedSessionToken();
    clearUsageStats();
    resetKeyViewerFirstReveal();
    setAuthState('unauthenticated');
    setAuthRole(null);
    setRankingEnabled(false);
    setSessionAPIKey(undefined);
  }, [clearUsageStats, resetKeyViewerFirstReveal]);

  const applySession = useCallback((session: Awaited<ReturnType<typeof getSession>>) => {
    setOIDCLoginEnabled(Boolean(session.oidc_login_enabled));
    setAPIKeyLoginEnabled(session.api_key_login_enabled !== false);
    if (!session.authenticated) {
      clearSession();
      return;
    }
    setRankingEnabled(session.ranking_enabled === true);
    setAuthState('authenticated');
    // 缺失或未知角色绝不默认为 admin；auth-disabled 模式下后端不下发 coworker 身份。
    // 只有后端明确返回的合法角色才进入会话状态。
    if (session.authenticated && !isKnownRole(session.role)) {
      clearSession();
      return;
    }
    setAuthRole(session.role ?? null);
    setSessionAPIKey(session.api_key);
  }, [clearSession]);

  const loadSession = useCallback(async () => {
    const session = await getSession();
    applySession(session);
    return session;
  }, [applySession]);

  useEffect(() => {
    void loadSession().catch(() => {
      clearSession();
    });
  }, [clearSession, loadSession]);

  useEffect(() => {
    const current = new URL(window.location.href);
    const errorCode = current.searchParams.get('oidc_error');
    if (!errorCode) return;
    // 回调只传本地错误枚举；消费后立即移除，刷新不会重复显示，也不展示 IdP 原文。
    setAdminLoginErrorKey(getOIDCLoginErrorKey(errorCode));
    current.searchParams.delete('oidc_error');
    window.history.replaceState(null, '', current.pathname + current.search + current.hash);
  }, []);

  useEffect(() => {
    if (authState !== 'authenticated' || !authRole) return;
    const strippedPath = stripAppBasePath(window.location.pathname, window.__APP_BASE_PATH__);
    const targetPath = getRoleTargetPath(authRole, strippedPath ?? '/', rankingEnabled);
    if (authRole === 'api_key_viewer') {
      setKeyViewerPath(targetPath as KeyViewerPath);
    }
    if (authRole === 'coworker') {
      setCoworkerPath(targetPath as CoworkerPath);
    }
    if (strippedPath === targetPath) return;
    window.history.replaceState(null, '', appPath(targetPath) + cpamcEmbedSearch());
  }, [authRole, authState, rankingEnabled]);

  const handlePasswordLogin = useCallback(async (password: string) => {
    setSubmitting(true);
    setAdminLoginErrorKey('');
    try {
      await login(password);
      const session = await loadSession();
      if (!session.authenticated) {
        setAdminLoginErrorKey('auth.login_failed');
        clearSession();
        return;
      }
      const currentPath = stripAppBasePath(window.location.pathname, window.__APP_BASE_PATH__) ?? '/';
      const targetPath = getRoleTargetPath(session.role ?? 'admin', currentPath, session.ranking_enabled);
      // 管理员凭据直达链接需跨登录保留；发生角色或路由重定向时仍只携带嵌入标记。
      const keepSearch = targetPath === currentPath && (targetPath === '/credentials' || targetPath === '/ai-provider' || targetPath === '/ranking');
      const suffix = keepSearch ? window.location.search + window.location.hash : cpamcEmbedSearch();
      window.history.replaceState(null, '', appPath(targetPath) + suffix);
    } catch (error) {
      if (error instanceof ApiError && error.status === 401) {
        setAdminLoginErrorKey('auth.invalid_password');
      } else {
        setAdminLoginErrorKey('auth.login_failed');
      }
      clearSession();
    } finally {
      setSubmitting(false);
    }
  }, [clearSession, loadSession]);

  const handleAPIKeyLogin = useCallback(async (apiKey: string) => {
    setSubmitting(true);
    setAPIKeyLoginError('');
    try {
      await loginWithCPAAPIKey(apiKey);
      const session = await loadSession();
      if (!session.authenticated || session.role !== 'api_key_viewer') {
        setAPIKeyLoginError(t('auth.api_key_login_failed'));
        clearSession();
        return;
      }
      const currentPath = stripAppBasePath(window.location.pathname, window.__APP_BASE_PATH__) ?? '/';
      const targetPath = getRoleTargetPath(session.role, currentPath, session.ranking_enabled) as KeyViewerPath;
      setKeyViewerPath(targetPath);
      window.history.replaceState(null, '', appPath(targetPath) + cpamcEmbedSearch());
    } catch (error) {
      if (error instanceof ApiError && error.status === 401) {
        setAPIKeyLoginError(t('auth.invalid_api_key'));
      } else if (error instanceof ApiError && error.status === 429) {
        setAPIKeyLoginError(t('auth.login_rate_limited'));
      } else {
        setAPIKeyLoginError(t('auth.api_key_login_failed'));
      }
      clearSession();
    } finally {
      setSubmitting(false);
    }
  }, [clearSession, loadSession, t]);

  // coworker 密钥走独立端点；tk- 前缀密钥与 CPA api_key 永不混用。
  const handleCoworkerKeyLogin = useCallback(async (key: string) => {
    setSubmitting(true);
    setAPIKeyLoginError('');
    try {
      await loginWithCoworkerKey(key);
      const session = await loadSession();
      if (!session.authenticated || session.role !== 'coworker') {
        setAPIKeyLoginError(t('auth.coworker_login_failed'));
        clearSession();
        return;
      }
      window.history.replaceState(null, '', appPath('/coworker') + cpamcEmbedSearch());
    } catch (error) {
      if (error instanceof ApiError && error.status === 401) {
        setAPIKeyLoginError(t('auth.invalid_coworker_key'));
      } else {
        setAPIKeyLoginError(t('auth.coworker_login_failed'));
      }
      clearSession();
    } finally {
      setSubmitting(false);
    }
  }, [clearSession, loadSession, t]);

  const handleOIDCLogin = useCallback(async () => {
    setSubmitting(true);
    setAdminLoginErrorKey('');
    try {
      const target = window.location.pathname + window.location.search + window.location.hash;
      const { authorization_url: authorizationURL } = await startOIDCLogin(target);
      window.location.assign(authorizationURL);
    } catch (error) {
      const code = error instanceof ApiError && error.status === 429
        ? 'login_rate_limited'
        : error instanceof ApiError ? error.code ?? 'oidc_failed' : 'oidc_unavailable';
      setAdminLoginErrorKey(getOIDCLoginErrorKey(code));
      setSubmitting(false);
    }
  }, []);

  const handleKeyViewerNavigate = useCallback((path: KeyViewerPath) => {
    if (path === keyViewerPath) return;
    window.history.replaceState(null, '', appPath(path) + cpamcEmbedSearch());
    setKeyViewerPath(path);
  }, [keyViewerPath]);

  const handleCoworkerNavigate = useCallback((path: CoworkerPath) => {
    if (path === coworkerPath) return;
    window.history.replaceState(null, '', appPath(path) + cpamcEmbedSearch());
    setCoworkerPath(path);
  }, [coworkerPath]);

  let page: ReactNode;
  if (authState === 'checking') {
    page = <div className="app-checking" aria-busy="true" />;
  } else if (authState === 'unauthenticated') {
    // 登录页同时提供密码管理员流程与 coworker 密钥流程。
    page = <LoginPage loading={submitting} apiKeyLoginEnabled={apiKeyLoginEnabled} oidcEnabled={oidcLoginEnabled && !isEmbeddedInCPAMC} onOIDCLogin={handleOIDCLogin} adminError={adminLoginErrorKey ? t(adminLoginErrorKey) : ''} apiKeyError={apiKeyLoginError} onPasswordSubmit={handlePasswordLogin} onAPIKeySubmit={handleAPIKeyLogin} onCoworkerKeySubmit={handleCoworkerKeyLogin} />;
  } else if (authRole === 'api_key_viewer') {
    const viewerProps = { rankingEnabled, apiKey: sessionAPIKey, onNavigate: handleKeyViewerNavigate, onAuthRequired: clearSession };
    page = rankingEnabled && keyViewerPath === '/key-ranking' ? <KeyRankingPage {...viewerProps} />
      : keyViewerPath === '/key-analysis' ? <KeyAnalysisPage {...viewerProps} />
      : <KeyOverviewPage page={keyViewerPath === '/key-realtime' ? 'realtime' : 'overview'} firstRevealRegistry={keyViewerFirstRevealRegistry} {...viewerProps} />;
  } else if (authRole === 'coworker') {
    page = <CoworkerShell path={coworkerPath} onNavigate={handleCoworkerNavigate} onAuthRequired={clearSession} />;
  } else {
    page = <UsagePage rankingEnabled={rankingEnabled} onAuthRequired={clearSession} />;
  }

  return (
    <div className="app-frame" data-embed={isEmbeddedInCPAMC ? 'cpamc' : undefined} data-page={authState === 'unauthenticated' ? 'login' : undefined}>
      {authState === 'unauthenticated' && <LoginBackdrop />}
      <main className="app-main">{page}</main>
      <AppFooter loadVersion={authState === 'authenticated' && authRole !== 'coworker'} />
    </div>
  );
}

export default App;
