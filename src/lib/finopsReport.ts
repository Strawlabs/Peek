// The AI FinOps report (Phase 1 W4.4): types for finops_report's JSON and
// the words around its numbers. The database computes every figure; these
// helpers only choose how to say them. Spec: docs/architecture/finops-report.md.
import { formatMoney, formatPct, type Money } from './format';

export interface Row { key: string | null; label: string; spend: Money; share: Money | null; tokens?: Money | null }
export interface UnattributedKey { principal_id: string; label: string; amount: Money; share: Money | null; bound_from: string | null }
export interface UnattributedScope { scope_id: string | null; label: string; amount: Money; share: Money | null; bound_from: string | null }
export interface NoInvoiceMonth { month: string; vendor: string; amount: Money; provider_account_id: string }
export type BindItem = (UnattributedKey | UnattributedScope);

export type Step =
  | { rule: 'bind_unbound'; amount: Money; share: Money; explained_after: Money; items: BindItem[] }
  | { rule: 'split_shared_key'; amount: Money; items: Array<{ principal_id: string; label: string; applications: number; amount: Money }> }
  | { rule: 'add_contract_terms'; amount: null }
  | { rule: 'upload_invoice'; amount: Money; items: NoInvoiceMonth[] }
  | { rule: 'claude_code_telemetry'; amount: Money }
  | { rule: 'agent_keys'; amount: null };

export interface Connector {
  connector_id: string; name: string; family: string; status: string; credential_status: string | null;
  complete_through: string | null; last_sync_at: string | null; data_refreshed_at: string | null;
  limits: Array<{ adapter: string; status: string; note: string | null }>;
}

export interface FinopsReport {
  version: string;
  period: { from: string; to: string; days: number; previous_from: string; previous_to: string; data_through: string | null };
  currency: string;
  generated_at: string;
  alloc_epoch: number | null;
  summary: {
    reported_spend: Money; reported_usage: Money; reported_other: Money; previous_spend: Money; change: Money | null;
    billed: { reconciled_total: Money | null; invoices: number; reconciled: number };
    seat_estimate: { amount: Money | null; months: Array<{ month: string; amount: Money; computed_at: string }> } | null;
    explained: Money; explained_share: Money | null; unexplained: Money; unexplained_keys: number; unexplained_workspaces: number;
  };
  trends: {
    daily: Array<{ day: string; spend: Money; tokens: Money | null }>;
    weekly: Array<{ week: string; spend: Money }>;
    monthly: Array<{ month: string; spend: Money }>;
    run_rate: { label: 'projection'; month: string; through: string; days_of_data: number; days_in_month: number; spend_to_date: Money; projected: Money } | null;
  };
  breakdowns: Partial<Record<Dimension, Row[]>>;
  tokens: { input: Money; output: Money; cache_read: Money; cache_write_5m: Money; cache_write_1h: Money; cache_write: Money; requests: Money };
  models: Array<{
    model: string; label: string; spend: Money; list_spend: Money | null; spend_with_list: Money | null; effective_rate: Money | null;
    input: Money; output: Money; cache_read: Money; cache_write: Money; cache_read_share: Money | null; output_share: Money | null;
  }>;
  coverage: {
    reported_usage: Money; not_allocated: Money; cells_not_allocated: number;
    application: { attributed: Money; share: Money | null }; person: { attributed: Money; share: Money | null };
    overall: { attributed: Money; share: Money | null };
    unattributed_keys: UnattributedKey[]; unattributed_workspaces: UnattributedScope[];
  };
  pricing: { reported_basis: Array<{ basis: string; spend: Money }>; models: Array<{ model: string; priced: boolean }> };
  reconciliation: Array<{
    invoice_id: string; invoice_number: string; vendor: string; period_start: string; period_end: string; total: Money; currency: string;
    status: string; variance: Money | null; variance_owner: string | null; revision: number | null;
  }>;
  months_without_invoice: NoInvoiceMonth[];
  freshness: { connectors: Connector[]; other_currencies: Array<{ currency: string; rows: number; amount: Money }>; gaps: string[] };
  next_steps: Step[];
}

export type Dimension = 'provider' | 'model' | 'product' | 'service_tier' | 'workspace' | 'api_key' | 'person' | 'application';
export const DIMENSIONS: Array<[Dimension, string]> = [
  ['provider', 'Provider'], ['model', 'Model'], ['product', 'Product'], ['service_tier', 'Service tier'],
  ['workspace', 'Workspace'], ['api_key', 'API key'], ['application', 'Application'], ['person', 'Person'],
];

const PRODUCT: Record<string, string> = { messages_api: 'Messages API', message_batches_api: 'Message Batches API', claude_code: 'Claude Code' };
/** A breakdown row's display name: provider and product ids get their product name. */
/**
 * The rows of a breakdown worth showing. Usage that Anthropic later moved to
 * another product or key leaves a row with no spend and no tokens.
 */
export function breakdownRows(r: Pick<FinopsReport, 'breakdowns'>, dim: Dimension): Row[] {
  return (r.breakdowns[dim] ?? []).filter((x) =>
    Number(x.spend) !== 0 || x.tokens === undefined || x.tokens === null || Number(x.tokens) !== 0);
}

export function rowLabel(dim: Dimension, r: Row): string {
  if (dim === 'product' && r.key && PRODUCT[r.key]) return PRODUCT[r.key];
  if (dim === 'provider' && r.key) return r.key[0].toUpperCase() + r.key.slice(1);
  return r.label;
}

const MONTHS = ['January', 'February', 'March', 'April', 'May', 'June', 'July', 'August', 'September', 'October', 'November', 'December'];
const iso = (y: number, m: number, d: number) => `${y}-${String(m).padStart(2, '0')}-${String(d).padStart(2, '0')}`;
const lastDay = (y: number, m: number) => new Date(Date.UTC(y, m, 0)).getUTCDate();

/** A calendar month as a period: [first day, last day]. m is 1–12. */
export function monthPeriod(y: number, m: number): { from: string; to: string } {
  return { from: iso(y, m, 1), to: iso(y, m, lastDay(y, m)) };
}

/** The default period: the last whole month before today (UTC date string). */
export function defaultPeriod(today: string): { from: string; to: string } {
  const [y, m] = today.split('-').map(Number);
  return m === 1 ? monthPeriod(y - 1, 12) : monthPeriod(y, m - 1);
}

/** The month choices: this month (to date) and the 12 before it. */
export function monthOptions(today: string): Array<{ value: string; label: string; from: string; to: string }> {
  const [y0, m0] = today.split('-').map(Number);
  const out = [];
  for (let i = 0; i < 13; i += 1) {
    const t = y0 * 12 + (m0 - 1) - i;
    const y = Math.floor(t / 12);
    const m = (t % 12) + 1;
    const p = monthPeriod(y, m);
    out.push({ value: p.from, label: `${MONTHS[m - 1]} ${y}${i === 0 ? ' (to date)' : ''}`, ...p });
  }
  return out;
}

/** "November 2026" for a whole month, "September – November 2026" for whole months, else a date range. */
export function periodLabel(from: string, to: string): string {
  const [y1, m1, d1] = from.split('-').map(Number);
  const [y2, m2, d2] = to.split('-').map(Number);
  if (d1 === 1 && d2 === lastDay(y2, m2)) {
    if (y1 === y2 && m1 === m2) return `${MONTHS[m1 - 1]} ${y1}`;
    return `${MONTHS[m1 - 1]}${y1 === y2 ? '' : ` ${y1}`} – ${MONTHS[m2 - 1]} ${y2}`;
  }
  const short = (m: number) => MONTHS[m - 1].slice(0, 3);
  return `${short(m1)} ${d1}${y1 === y2 ? '' : `, ${y1}`} – ${short(m2)} ${d2}, ${y2}`;
}

const n = (v: Money | null | undefined) => Number(v ?? 0);
const plural = (k: number, one: string, many = `${one}s`) => `${k} ${k === 1 ? one : many}`;

/** A re-allocation the worker has not finished: an `allocate` task, queued or running. */
export interface Reallocation { window_start: string; window_end: string; status: 'queued' | 'leased' }

/**
 * The pending re-allocation that touches a period, if any. A binding change
 * queues one (migration 20270116000000); until it runs, the report's
 * attribution is from the previous allocation run.
 */
export function pendingReallocation(tasks: Reallocation[], from: string, to: string): Reallocation | null {
  const hits = tasks.filter((t) => (t.status === 'queued' || t.status === 'leased') && t.window_start <= to && t.window_end >= from);
  if (hits.length === 0) return null;
  return {
    window_start: hits.map((t) => t.window_start).sort()[0],
    window_end: hits.map((t) => t.window_end).sort().at(-1)!,
    status: hits.some((t) => t.status === 'leased') ? 'leased' : 'queued',
  };
}

/**
 * The headline (v3.2.1 §4.2): explained spend is the union over dimensions,
 * never their sum. While a re-allocation is pending it does not say the
 * spend has no owner: a binding may now cover it.
 */
export function headline(r: FinopsReport, reallocating = false): string {
  const c = r.currency;
  const usage = n(r.summary.reported_usage);
  const when = periodLabel(r.period.from, r.period.to);
  if (usage === 0) return `No AI usage spend is reported for ${when}.`;
  const first = `Peek can explain ${formatMoney(r.summary.explained, c, 2)} (${formatPct(r.summary.explained_share, 0)}) of your ${formatMoney(usage, c, 2)} ${when} AI spend.`;
  const un = n(r.summary.unexplained);
  if (un <= 0) return first;
  const keys = r.summary.unexplained_keys;
  const ws = r.summary.unexplained_workspaces;
  const where = [keys ? plural(keys, 'key') : null, ws ? plural(ws, 'workspace') : null].filter(Boolean).join(' and ');
  if (reallocating) return `${first} ${formatMoney(un, c, 2)} (${formatPct(un / usage, 0)}) is not attributed yet: Peek is re-allocating after a binding change.`;
  return `${first} ${formatMoney(un, c, 2)} (${formatPct(un / usage, 0)}) is not attributed${where ? `: it is on ${where} with no owner for those days` : ''}.`;
}

const list = (xs: string[]) => (xs.length <= 1 ? xs.join('') : `${xs.slice(0, -1).join(', ')} and ${xs[xs.length - 1]}`);
const isKey = (i: BindItem): i is UnattributedKey => 'principal_id' in i;

/**
 * The steps to show. The database also reports Claude Code spend for a
 * telemetry step; it stays hidden, in saved reports too, until Peek can read
 * that telemetry.
 */
export const shownSteps = (r: Pick<FinopsReport, 'next_steps'>) =>
  r.next_steps.filter((s): s is Exclude<Step, { rule: 'claude_code_telemetry' }> => s.rule !== 'claude_code_telemetry');

/** One next step in words, with the spend it would explain (v3.2 P1). */
export function stepText(s: Exclude<Step, { rule: 'claude_code_telemetry' }>, r: FinopsReport): { title: string; detail?: string } {
  const c = r.currency;
  switch (s.rule) {
    case 'bind_unbound': {
      const keys = s.items.filter(isKey).map((i) => `\`${i.label}\``);
      const ws = s.items.filter((i) => !isKey(i)).map((i) => `workspace \`${i.label}\``);
      const what = `${keys.length ? `${keys.length === 1 ? 'key' : 'keys'} ${list(keys)}` : ''}${keys.length && ws.length ? ' and ' : ''}${list(ws)}`;
      return {
        title: `Bind ${what} (${formatMoney(s.amount, c, 2)}, ${formatPct(s.share, 0)}) to an application`,
        detail: `Explained spend ${formatPct(r.summary.explained_share, 0)} → ${formatPct(s.explained_after, 0)}.`,
      };
    }
    case 'split_shared_key':
      return {
        title: `Split traffic on ${list(s.items.map((i) => `\`${i.label}\` (${formatMoney(i.amount, c, 2)}, ${i.applications} applications)`))}: one key per application or agent`,
        detail: 'Then bind each key to its owner, and their costs show separately.',
      };
    case 'add_contract_terms':
      return { title: 'Add your seat price to include seat cost', detail: 'Seat fees are not in Anthropic\'s API. Add them under Invoices and contract.' };
    case 'upload_invoice':
      return {
        title: `Upload the invoice to reconcile ${list(s.items.map((i) => `${periodLabel(i.month, monthPeriod(Number(i.month.slice(0, 4)), Number(i.month.slice(5, 7))).to)} (${i.vendor}, ${formatMoney(i.amount, c, 2)} reported)`))}`,
      };
    case 'agent_keys':
      return { title: 'Give each production agent its own API key', detail: 'Then bind each key to its owner, and each agent\'s cost shows separately in this report.' };
  }
}

// ---------------------------------------------------------------------------
// Saved snapshots (W4.5, v3.2.1 §3.3). The core is finops_report's JSON with
// the person view reduced to two aggregate lines and the variance owner
// replaced by has_variance_owner; the person lines and the owners are read
// live, so an erasure shows here without touching the core.
// ---------------------------------------------------------------------------
export interface SnapshotListItem { id: string; period_start: string; period_end: string; created_at: string; alloc_epoch: number | null; superseded: boolean }

export interface SnapshotView {
  id: string; period_start: string; period_end: string; created_at: string; created_by: string | null;
  alloc_epoch: number | null; currency: string; persons_total: Money; supersedes_id: string | null; superseded_by: string | null;
  report: FinopsReport;
  core_hash: string; core_hash_ok: boolean; person_hash: string | null; person_hash_ok: boolean; persons_total_ok: boolean; erasures: number;
  people: Array<{ person_id: string | null; label: string; amount: Money }>;
  variance_owners: Record<string, string>;
}

/** The snapshot as a report to lay out: the variance owners put back from their live reading. */
export function snapshotReport(v: SnapshotView): FinopsReport {
  return {
    ...v.report,
    reconciliation: v.report.reconciliation.map((i) => ({ ...i, variance_owner: v.variance_owners[i.invoice_id] ?? null })),
  };
}

/** Whether a reader can trust the snapshot as saved. */
export function snapshotIntegrity(v: SnapshotView): { ok: boolean; text: string } {
  if (!v.core_hash_ok) return { ok: false, text: 'The saved figures do not match their fingerprint. Do not rely on this snapshot; tell your Peek admin.' };
  if (!v.person_hash_ok || !v.persons_total_ok) return { ok: false, text: 'The per-person detail does not match its fingerprint. The report figures are intact; tell your Peek admin.' };
  return { ok: true, text: `Figures verified against their fingerprint (${v.core_hash.slice(0, 12)}…)${v.erasures ? `. ${v.erasures === 1 ? 'One erasure has' : `${v.erasures} erasures have`} been applied to the person detail` : ''}.` };
}

/** The link to a snapshot, for copying: the app's own address with ?report=. */
export function snapshotLink(origin: string, pathname: string, id: string): string {
  const url = new URL(origin + pathname);
  url.search = '';
  url.searchParams.set('report', id);
  return url.toString();
}

/** The snapshot id in a URL's query, if it looks like one. */
export function snapshotIdFromSearch(search: string): string | null {
  const id = new URLSearchParams(search).get('report');
  return id && /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(id) ? id.toLowerCase() : null;
}
