import { useTranslation } from 'react-i18next';
import type { RoutingBackendView, RoutingChartModel } from './accountsRouting';
import styles from './CoworkerAccountsPage.module.scss';

const RING_RADIUS = 46;
const RING_STROKE = 12;
const RING_CIRCUMFERENCE = 2 * Math.PI * RING_RADIUS;
// Gap between adjacent slices, in viewBox units, so boundaries stay visible.
const SLICE_GAP = 2.5;
const OTHER_KEY = 'other';
const DIMMED_OPACITY = 0.35;

export const percentText = (share: number) => {
  const percent = share * 100;
  if (percent > 0 && percent < 0.01) return '<0.01%';
  if (percent < 100 && percent > 99.99) return '>99.99%';
  return `${Number(percent.toFixed(2))}%`;
};

export const slotColor = (slot: number | null) => (slot ? `var(--routing-slot-${slot})` : 'var(--routing-other)');

interface RingSegment {
  key: string;
  label: string;
  slot: number | null;
  length: number;
  offset: number;
  share: number;
}

function layoutRing(chart: RoutingChartModel, labelFor: (view: RoutingBackendView) => string, otherLabel: string): RingSegment[] {
  const denominator = Math.max(1, chart.total);
  const parts: Array<Omit<RingSegment, 'length' | 'offset'>> = chart.slices.map(({ view, slot }) => ({
    key: view.key,
    label: labelFor(view),
    slot,
    share: view.share,
  }));
  if (chart.other.length > 0) {
    parts.push({ key: OTHER_KEY, label: otherLabel, slot: null, share: chart.other.reduce((sum, view) => sum + view.share, 0) });
  }
  // A gap centered on each boundary separates adjacent slices; a single slice
  // is drawn whole.
  const segments: RingSegment[] = [];
  let cursor = 0;
  for (const part of parts) {
    const span = (part.share / denominator) * RING_CIRCUMFERENCE;
    const gap = parts.length > 1 ? Math.min(SLICE_GAP, span * 0.1) : 0;
    const length = Math.max(0, span - gap);
    if (length > 0) segments.push({ ...part, length, offset: cursor + gap / 2 });
    cursor += span;
  }
  return segments;
}

export interface RoutingDonutProps {
  tierLabel: string;
  chart: RoutingChartModel | null;
  labelFor: (view: RoutingBackendView) => string;
  // Shown in the center when no slice is selected.
  centerValue: string;
  centerCaption: string;
  activeKey: string | null;
  onActiveChange: (key: string | null) => void;
}

export function RoutingDonut({ tierLabel, chart, labelFor, centerValue, centerCaption, activeKey, onActiveChange }: RoutingDonutProps) {
  const { t } = useTranslation();

  if (!chart) {
    return (
      <svg viewBox="0 0 120 120" className={styles.routingChart} aria-hidden="true" focusable="false">
        <circle cx="60" cy="60" r={RING_RADIUS} fill="none" className={styles.ringTrack} strokeWidth={RING_STROKE} />
        <text x="60" y="66" textAnchor="middle" className={styles.chartValue}>—</text>
      </svg>
    );
  }

  const otherLabel = t('coworker.accounts.routing_other', { count: chart.other.length });
  const segments = layoutRing(chart, labelFor, otherLabel);
  const activeSegment = segments.find((segment) => segment.key === activeKey);
  const shownValue = activeSegment ? percentText(activeSegment.share) : centerValue;
  const shownCaption = activeSegment ? t('coworker.accounts.routing_center_selected') : centerCaption;
  const details = segments.map((segment) => `${segment.label} ${percentText(segment.share)}`).join(', ');

  return (
    <svg
      viewBox="0 0 120 120"
      className={styles.routingChart}
      role="img"
      aria-label={`${t('coworker.accounts.routing_chart_aria', { tier: tierLabel, details })}. ${centerCaption}: ${centerValue}`}
      focusable="false"
    >
      <circle cx="60" cy="60" r={RING_RADIUS} fill="none" className={styles.ringTrack} strokeWidth={RING_STROKE} />
      <g transform="rotate(-90 60 60)">
        {segments.map((segment) => (
          <circle
            key={segment.key}
            cx="60"
            cy="60"
            r={RING_RADIUS}
            fill="none"
            strokeWidth={RING_STROKE}
            strokeDasharray={`${segment.length} ${RING_CIRCUMFERENCE}`}
            strokeDashoffset={-segment.offset}
            style={{ stroke: slotColor(segment.slot) }}
            opacity={activeKey && activeKey !== segment.key ? DIMMED_OPACITY : 1}
            onMouseEnter={() => onActiveChange(segment.key)}
            onMouseLeave={() => onActiveChange(null)}
          >
            <title>{`${segment.label} ${percentText(segment.share)}`}</title>
          </circle>
        ))}
      </g>
      <text x="60" y="58" textAnchor="middle" className={styles.chartValue}>{shownValue}</text>
      <text x="60" y="74" textAnchor="middle" className={styles.chartCaption}>{shownCaption}</text>
    </svg>
  );
}
