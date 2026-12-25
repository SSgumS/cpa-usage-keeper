import { ProviderBrandIcon, providerBrandIconKey } from '@/components/ProviderBrandIcon';
import { IconBot } from '@/components/ui/icons';
import styles from './AccountProviderIcon.module.scss';

// Providers without a brand mark get a neutral app icon, so the slot never reads as empty.
export function AccountProviderIcon({ provider, size }: { provider: string; size: number }) {
  if (providerBrandIconKey(provider) !== undefined) {
    return <ProviderBrandIcon providerType={provider} size={size} />;
  }
  return (
    <span className={styles.fallback} style={{ width: size, height: size }}>
      <IconBot size={Math.round(size * 0.6)} />
    </span>
  );
}
