import type { ReactNode } from 'react';
import styles from './CoworkerAccountsPage.module.scss';
import { slotColor } from './RoutingDonut';

export interface LegendRowProps {
  name: string;
  detail?: ReactNode;
  // Right-hand value: a percentage, or a dash for rows without their own share.
  value?: string;
  slot: number | null;
  // Provider mark placed after the swatch; decorative, the name carries the meaning.
  icon?: ReactNode;
  // Interactive rows highlight their doughnut slice on hover or focus.
  onActiveChange?: (active: boolean) => void;
  active?: boolean;
  muted?: boolean;
  dashedSwatch?: boolean;
}

export function LegendRow({ name, detail, value, slot, icon, onActiveChange, active = false, muted = false, dashedSwatch = false }: LegendRowProps) {
  const interactive = onActiveChange !== undefined;
  return (
    <li
      className={styles.legendItem}
      data-active={active}
      data-muted={muted || undefined}
      tabIndex={interactive ? 0 : undefined}
      onFocus={interactive ? () => onActiveChange(true) : undefined}
      onBlur={interactive ? () => onActiveChange(false) : undefined}
      onMouseEnter={interactive ? () => onActiveChange(true) : undefined}
      onMouseLeave={interactive ? () => onActiveChange(false) : undefined}
    >
      <span
        className={dashedSwatch ? styles.swatchDashed : styles.swatch}
        style={dashedSwatch ? undefined : { background: slotColor(slot) }}
        aria-hidden="true"
      />
      {icon && <span className={styles.legendIcon} aria-hidden="true">{icon}</span>}
      <span className={styles.legendText}>
        <span className={styles.legendName}>{name}</span>
        {detail && <span className={styles.legendDetail}>{detail}</span>}
      </span>
      {value !== undefined && <span className={styles.legendPercent}>{value}</span>}
    </li>
  );
}

export function LegendGroup({ title, children }: { title: string; children: ReactNode }) {
  return (
    <div className={styles.legendGroup}>
      <p className={styles.legendGroupTitle}>{title}</p>
      <ul className={styles.legend}>{children}</ul>
    </div>
  );
}
