// Display formatting only. Every figure is computed by the backend; these helpers
// never round money before it is shown, they only choose how many digits to show.

export type Money = number | string;

export function formatMoney(v: Money | null | undefined, currency = 'USD', maxDigits = 4): string {
  if (v === null || v === undefined || v === '') return '—';
  return Number(v).toLocaleString(undefined, {
    style: 'currency', currency, minimumFractionDigits: 2, maximumFractionDigits: maxDigits,
  });
}

/** Share given as a 0–1 fraction. */
export function formatPct(v: Money | null | undefined, digits = 1): string {
  if (v === null || v === undefined || v === '') return '—';
  return `${(Number(v) * 100).toFixed(digits)}%`;
}

export function formatDate(iso: string | null | undefined, withTime = false): string {
  if (!iso) return '—';
  const d = new Date(iso.length === 10 ? `${iso}T00:00:00` : iso);
  if (Number.isNaN(d.getTime())) return iso;
  return d.toLocaleString(undefined, withTime
    ? { month: 'short', day: 'numeric', year: 'numeric', hour: '2-digit', minute: '2-digit' }
    : { month: 'short', day: 'numeric', year: 'numeric' });
}

export function formatPeriod(start: string, end: string): string {
  return `${formatDate(start)} – ${formatDate(end)}`;
}
