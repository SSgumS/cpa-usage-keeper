import { useId } from 'react';
import { useTranslation } from 'react-i18next';
import { EmptyState } from '../../components/ui/EmptyState';
import cardStyles from '../../components/usage/credentials/cards/CredentialCards.module.scss';
import { coworkerApi, type ConnectedAccount, type ConnectedAccountsResponse } from './coworkerApi';
import { accountKind, buildRoutingTiers, routingFlags, type AccountKindKey } from './accountsRouting';
import { numberedTitleIndexes, providerDisplayName } from './accountsPlanBrand';
import { ConnectedAccountCard } from './ConnectedAccountCard';
import { RoutingMix } from './RoutingMix';
import { useCoworkerResource } from './useCoworkerResource';
import { CoworkerResourceView, SnapshotTime } from './shared';
import styles from './Coworker.module.scss';
import accountStyles from './CoworkerAccountsPage.module.scss';

interface CoworkerPageProps {
  onAuthRequired: () => void;
  refreshNonce: number;
}

const KIND_LABEL_KEYS: Record<AccountKindKey, string> = {
  auth: 'coworker.accounts.kind_auth',
  ai_provider: 'coworker.accounts.kind_ai_provider',
  unknown: 'coworker.accounts.kind_unknown',
};

// Pseudonyms and provider identifiers are the only account labels rendered.
export function CoworkerConnectedAccountsPage({ onAuthRequired, refreshNonce }: CoworkerPageProps) {
  const { t } = useTranslation();
  const resource = useCoworkerResource(
    (signal) => coworkerApi.connectedAccounts(signal),
    { intervalMs: 60000, refreshNonce, onAuthRequired },
  );

  return (
    <section className={styles.pageSection}>
      <h1 className={styles.pageTitle}>{t('coworker.accounts.title')}</h1>
      <ConnectedAccountsBanners data={resource.data} />
      <CoworkerResourceView
        resource={resource}
        isEmpty={() => false}
        emptyTitle={t('coworker.accounts.empty')}
      >
        {(data) => (
          <>
            <SnapshotTime value={data.fetched_at} page="accounts" />
            <ConnectedAccountsContent data={data} refreshNonce={refreshNonce} onAuthRequired={onAuthRequired} />
          </>
        )}
      </CoworkerResourceView>
    </section>
  );
}

export function ConnectedAccountsBanners({ data }: { data: ConnectedAccountsResponse | null | undefined }) {
  const { t } = useTranslation();
  if (!data) return null;
  return (
    <>
      {data.incomplete && <div className={styles.bannerWarn} role="status">{t('coworker.accounts.incomplete')}</div>}
      {data.stale && <div className={styles.bannerWarn} role="status">{t('coworker.accounts.stale')}</div>}
      {data.inventory_incomplete === true && (
        <div className={styles.bannerWarn} role="status">{t('coworker.accounts.inventory_incomplete')}</div>
      )}
      {data.quotas_incomplete === true && (
        <div className={styles.bannerWarn} role="status">{t('coworker.accounts.quotas_incomplete')}</div>
      )}
    </>
  );
}

export function ConnectedAccountsContent({
  data,
  refreshNonce = 0,
  onAuthRequired,
}: {
  data: ConnectedAccountsResponse;
  refreshNonce?: number;
  onAuthRequired?: () => void;
}) {
  const configured = buildRoutingTiers(data.tiers);
  const flags = routingFlags(data);

  return (
    <div className={accountStyles.contentStack}>
      <RoutingMix
        configured={configured}
        flags={flags}
        providers={data.items.map((item) => item.provider)}
        refreshNonce={refreshNonce}
        onAuthRequired={onAuthRequired}
      />
      <AccountGroups items={data.items} />
    </div>
  );
}

function AccountGroups({ items }: { items: ConnectedAccount[] }) {
  const { t } = useTranslation();
  if (items.length === 0) {
    return <EmptyState title={t('coworker.accounts.empty')} />;
  }
  // Numbers are assigned across the whole feed so a provider keeps one sequence on the page.
  const numbers = numberedTitleIndexes(items.map((item) => item.provider));
  const entries = items.map((item, index) => ({ item, index, number: numbers[index] }));
  const timeZone = Intl.DateTimeFormat().resolvedOptions().timeZone;
  return (
    <>
      {(['auth', 'ai_provider', 'unknown'] as AccountKindKey[]).map((kind) => {
        const group = entries.filter((entry) => accountKind(entry.item.kind) === kind);
        if (group.length === 0) return null;
        return <AccountGroupSection key={kind} kind={kind} entries={group} timeZone={timeZone} />;
      })}
    </>
  );
}

function AccountGroupSection({
  kind,
  entries,
  timeZone,
}: {
  kind: AccountKindKey;
  entries: Array<{ item: ConnectedAccount; index: number; number: number | undefined }>;
  timeZone: string;
}) {
  const { t } = useTranslation();
  const headingId = useId();
  return (
    <section className={accountStyles.accountGroup} aria-labelledby={headingId}>
      <h2 id={headingId} className={styles.sectionHeading}>
        {t(KIND_LABEL_KEYS[kind])} <span className={accountStyles.groupCount}>{entries.length}</span>
      </h2>
      <div className={`${cardStyles.cardContent} ${accountStyles.accountCards}`}>
        <div className={`${cardStyles.credentialCardGrid} ${accountStyles.accountGrid}`}>
          {entries.map(({ item, index, number }) => (
            <ConnectedAccountCard
              key={index}
              account={item}
              index={index}
              title={accountTitle(item.provider, number, (key) => t(key))}
              timeZone={timeZone}
            />
          ))}
        </div>
      </div>
    </section>
  );
}

function accountTitle(provider: string, number: number | undefined, translate: (key: string) => string): string {
  const name = providerDisplayName(provider, translate);
  return number === undefined ? name : `${name} ${number}`;
}
