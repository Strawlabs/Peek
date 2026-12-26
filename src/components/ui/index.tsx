import React from 'react';
import type { LucideIcon } from 'lucide-react';
import { CircleCheck, CircleX, TriangleAlert, Info, Circle } from 'lucide-react';

// Shared building blocks for the refreshed screens. Spec: docs/design/ui-refresh.md

export type Tone = 'positive' | 'negative' | 'warning' | 'neutral' | 'accent';

const toneText: Record<Tone, string> = {
  positive: 'text-positive',
  negative: 'text-negative',
  warning: 'text-warning',
  neutral: 'text-on-surface-variant',
  accent: 'text-primary',
};
const toneSoft: Record<Tone, string> = {
  positive: 'bg-positive-soft text-positive',
  negative: 'bg-negative-soft text-negative',
  warning: 'bg-warning-soft text-warning',
  neutral: 'bg-surface-container-high text-on-surface-variant',
  accent: 'bg-primary/12 text-primary',
};
const toneIcon: Record<Tone, LucideIcon> = {
  positive: CircleCheck,
  negative: CircleX,
  warning: TriangleAlert,
  neutral: Circle,
  accent: Info,
};

/* ── Page header ─────────────────────────────────────────────── */

export const PageHeader: React.FC<{
  eyebrow?: string;
  title: string;
  description?: React.ReactNode;
  actions?: React.ReactNode;
}> = ({ eyebrow, title, description, actions }) => (
  <header className="flex flex-col gap-4 md:flex-row md:items-end md:justify-between">
    <div className="min-w-0 max-w-3xl">
      {eyebrow && <p className="text-label-sm font-medium text-outline mb-1">{eyebrow}</p>}
      <h1 className="text-headline-lg font-semibold text-on-surface">{title}</h1>
      {description && <p className="text-body-md text-on-surface-variant mt-1.5">{description}</p>}
    </div>
    {actions && <div className="flex flex-wrap items-center gap-2 shrink-0">{actions}</div>}
  </header>
);

/* ── Panel ───────────────────────────────────────────────────── */

export const Panel: React.FC<{
  title?: React.ReactNode;
  description?: React.ReactNode;
  actions?: React.ReactNode;
  children?: React.ReactNode;
  className?: string;
  bodyClassName?: string;
  id?: string;
}> = ({ title, description, actions, children, className = '', bodyClassName = '', id }) => (
  <section id={id} className={`rounded-xl border border-outline-variant bg-surface-container shadow-[var(--shadow-panel)] ${className}`}>
    {(title || actions) && (
      <div className="flex items-start justify-between gap-4 px-5 pt-4">
        <div className="min-w-0">
          {title && <h2 className="text-headline-sm font-semibold text-on-surface">{title}</h2>}
          {description && <p className="text-body-sm text-on-surface-variant mt-0.5">{description}</p>}
        </div>
        {actions && <div className="flex items-center gap-2 shrink-0">{actions}</div>}
      </div>
    )}
    <div className={`px-5 pb-5 ${title || actions ? 'pt-3' : 'pt-5'} ${bodyClassName}`}>{children}</div>
  </section>
);

/* ── Status badge: icon + word, never colour alone ─────────────── */

export const StatusBadge: React.FC<{ tone: Tone; children: React.ReactNode; icon?: LucideIcon; title?: string }> = ({ tone, children, icon, title }) => {
  const Icon = icon ?? toneIcon[tone];
  return (
    <span title={title} className={`inline-flex items-center gap-1 rounded-md px-1.5 py-0.5 text-label-sm font-medium whitespace-nowrap ${toneSoft[tone]}`}>
      <Icon aria-hidden className="size-3.5 shrink-0" strokeWidth={2} />
      {children}
    </span>
  );
};

/* ── Metric: label, big tabular number, optional detail and sparkline ── */

export const Metric: React.FC<{
  label: string;
  value: React.ReactNode;
  detail?: React.ReactNode;
  tone?: Tone;
  spark?: number[];
  size?: 'md' | 'lg';
  className?: string;
}> = ({ label, value, detail, tone, spark, size = 'md', className = '' }) => (
  <div className={`min-w-0 ${className}`}>
    <div className="text-label-md text-on-surface-variant">{label}</div>
    {/* The trend moves below the figure rather than splitting it when both do not fit. */}
    <div className="mt-1 flex flex-wrap items-end justify-between gap-x-3 gap-y-1">
      <div className={`num font-semibold tracking-tight text-on-surface ${size === 'lg' ? 'text-[1.75rem] leading-9 xl:text-[2rem] xl:leading-10 [overflow-wrap:anywhere]' : 'truncate text-[1.375rem] leading-8'}`}>
        {value}
      </div>
      {spark && spark.length > 1 && <Sparkline values={spark} label={`${label} trend`} />}
    </div>
    {detail && <div className={`mt-1 text-body-sm ${tone ? toneText[tone] : 'text-on-surface-variant'}`}>{detail}</div>}
  </div>
);

/* ── Sparkline ───────────────────────────────────────────────── */

export const Sparkline: React.FC<{ values: number[]; width?: number; height?: number; label: string }> = ({ values, width = 96, height = 28, label }) => {
  const max = Math.max(...values);
  const min = Math.min(...values);
  const span = max - min || 1;
  const step = width / Math.max(values.length - 1, 1);
  const pts = values.map((v, i) => [i * step, height - 2 - ((v - min) / span) * (height - 4)] as const);
  const line = pts.map(([x, y]) => `${x.toFixed(1)},${y.toFixed(1)}`).join(' ');
  const area = `0,${height} ${line} ${width},${height}`;
  const last = pts[pts.length - 1];
  return (
    <svg width={width} height={height} viewBox={`0 0 ${width} ${height}`} role="img" aria-label={`${label}: ${values.length} points, latest ${values[values.length - 1].toLocaleString()}`} className="shrink-0 overflow-visible text-primary">
      <title>{`${label}: min ${min.toLocaleString()}, max ${max.toLocaleString()}`}</title>
      <polygon points={area} fill="currentColor" opacity={0.1} />
      <polyline points={line} fill="none" stroke="currentColor" strokeWidth={1.5} strokeLinejoin="round" strokeLinecap="round" />
      <circle cx={last[0]} cy={last[1]} r={2.5} fill="currentColor" />
    </svg>
  );
};

/* ── Meter: a share against a threshold (e.g. the 20% unassigned gate) ── */

export const Meter: React.FC<{
  value: number; // 0–1
  threshold?: number; // 0–1
  scaleMax?: number; // 0–1, the right edge of the track
  tone?: Tone;
  label: string;
  thresholdLabel?: string;
}> = ({ value, threshold, scaleMax = 1, tone = 'accent', label, thresholdLabel }) => {
  const clamp = (n: number) => Math.max(0, Math.min(100, (n / scaleMax) * 100));
  const fill: Record<Tone, string> = {
    positive: 'bg-positive', negative: 'bg-negative', warning: 'bg-warning', neutral: 'bg-outline', accent: 'bg-primary',
  };
  return (
    <div>
      <div
        role="meter" aria-label={label} aria-valuemin={0} aria-valuemax={scaleMax * 100} aria-valuenow={Number((value * 100).toFixed(1))}
        className="relative h-2 rounded-full bg-[var(--color-viz-track)]"
      >
        <div className={`absolute inset-y-0 left-0 rounded-full ${fill[tone]}`} style={{ width: `${clamp(value)}%` }} />
        {threshold !== undefined && (
          <div className="absolute -top-1 -bottom-1 w-0.5 rounded-full bg-on-surface" style={{ left: `calc(${clamp(threshold)}% - 1px)` }} aria-hidden />
        )}
      </div>
      {threshold !== undefined && thresholdLabel && (
        <div className="relative h-4 mt-1 text-label-sm text-on-surface-variant">
          <span className="absolute -translate-x-1/2 whitespace-nowrap" style={{ left: `${clamp(threshold)}%` }}>{thresholdLabel}</span>
        </div>
      )}
    </div>
  );
};

/* ── Bar list: ranked horizontal bars with amount and share ───── */

export interface BarRow { name: string; value: number; display: string; tone?: 'muted' | 'warning' }

export const BarList: React.FC<{ rows: BarRow[]; label: string }> = ({ rows, label }) => {
  const total = rows.reduce((s, r) => s + Math.abs(r.value), 0) || 1;
  const max = Math.max(...rows.map((r) => Math.abs(r.value)), 1e-9);
  return (
    <ul aria-label={label} className="space-y-3">
      {rows.map((r) => {
        const share = Math.abs(r.value) / total;
        return (
          <li key={r.name} title={`${r.name}: ${r.display} (${(share * 100).toFixed(1)}% of ${label.toLowerCase()})`}>
            <div className="flex items-baseline justify-between gap-3 text-body-sm">
              <span className={`truncate ${r.tone === 'warning' ? 'text-warning font-medium' : 'text-on-surface'}`}>{r.name}</span>
              <span className="flex items-baseline gap-3 shrink-0">
                <span className="num text-on-surface font-medium">{r.display}</span>
                <span className="num w-12 text-right text-on-surface-variant">{(share * 100).toFixed(1)}%</span>
              </span>
            </div>
            <div className="mt-1.5 h-1.5 rounded-full bg-[var(--color-viz-track)]">
              <div
                className={`h-full rounded-full ${r.tone === 'warning' ? 'bg-warning' : r.tone === 'muted' ? 'bg-outline' : 'bg-primary'}`}
                style={{ width: `${Math.max((Math.abs(r.value) / max) * 100, r.value ? 1 : 0)}%` }}
              />
            </div>
          </li>
        );
      })}
    </ul>
  );
};

/* ── Share bar: one 100% stacked bar with a legend that carries the numbers ── */

const VIZ = ['var(--color-viz-1)', 'var(--color-viz-2)', 'var(--color-viz-3)', 'var(--color-viz-4)', 'var(--color-viz-5)', 'var(--color-viz-6)'];

export const ShareBar: React.FC<{ rows: BarRow[]; label: string }> = ({ rows, label }) => {
  const total = rows.reduce((s, r) => s + Math.max(r.value, 0), 0) || 1;
  // Colour follows the row's position in the backend's order, folded past six into "Other" colour.
  const colour = (i: number, r: BarRow) => (r.tone === 'muted' ? 'var(--color-outline)' : VIZ[Math.min(i, VIZ.length - 1)]);
  return (
    <div>
      <div role="img" aria-label={`${label}: ${rows.map((r) => `${r.name} ${r.display}`).join(', ')}`} className="flex h-3 gap-0.5 overflow-hidden rounded-full">
        {rows.filter((r) => r.value > 0).map((r) => (
          <div key={r.name} title={`${r.name}: ${r.display}`} style={{ flexGrow: r.value / total, background: colour(rows.indexOf(r), r) }} className="min-w-[3px] first:rounded-l-full last:rounded-r-full" />
        ))}
      </div>
      <ul className="mt-4 space-y-2">
        {rows.map((r, i) => (
          <li key={r.name} className="flex items-center justify-between gap-3 text-body-sm">
            <span className="flex items-center gap-2 min-w-0">
              <span aria-hidden className="size-2.5 shrink-0 rounded-sm" style={{ background: colour(i, r) }} />
              <span className="truncate text-on-surface">{r.name}</span>
            </span>
            <span className="flex items-baseline gap-3 shrink-0">
              <span className="num font-medium text-on-surface">{r.display}</span>
              <span className="num w-12 text-right text-on-surface-variant">{((Math.max(r.value, 0) / total) * 100).toFixed(1)}%</span>
            </span>
          </li>
        ))}
      </ul>
    </div>
  );
};

/* ── Empty, loading and error states ─────────────────────────── */

export const EmptyState: React.FC<{ icon: LucideIcon; title: string; children?: React.ReactNode; action?: React.ReactNode; compact?: boolean }> = ({ icon: Icon, title, children, action, compact }) => (
  <div className={`flex flex-col items-center text-center ${compact ? 'py-6' : 'py-12'} px-4`}>
    <div className="mb-3 grid size-10 place-items-center rounded-full bg-surface-container-high text-on-surface-variant">
      <Icon aria-hidden className="size-5" strokeWidth={1.75} />
    </div>
    <p className="text-body-md font-medium text-on-surface">{title}</p>
    {children && <div className="mt-1 max-w-md text-body-sm text-on-surface-variant">{children}</div>}
    {action && <div className="mt-4">{action}</div>}
  </div>
);

export const InlineAlert: React.FC<{ tone: Tone; title?: string; children?: React.ReactNode; className?: string }> = ({ tone, title, children, className = '' }) => {
  const Icon = toneIcon[tone];
  return (
    <div role={tone === 'negative' ? 'alert' : 'status'} className={`flex gap-3 rounded-lg px-4 py-3 text-body-sm ${toneSoft[tone]} ${className}`}>
      <Icon aria-hidden className="mt-0.5 size-4 shrink-0" strokeWidth={2} />
      <div className="min-w-0 space-y-0.5">
        {title && <p className="font-medium">{title}</p>}
        {children && <div className="text-on-surface [overflow-wrap:anywhere]">{children}</div>}
      </div>
    </div>
  );
};

export const Skeleton: React.FC<{ className?: string }> = ({ className = '' }) => <div aria-hidden className={`skeleton ${className}`} />;

export const LoadingRows: React.FC<{ rows?: number; label?: string }> = ({ rows = 3, label = 'Loading' }) => (
  <div role="status" aria-label={label} className="space-y-3">
    {Array.from({ length: rows }, (_, i) => <Skeleton key={i} className="h-5" />)}
  </div>
);
