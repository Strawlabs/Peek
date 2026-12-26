// Savings findings: types for finops_savings' JSON and the words around its
// numbers. The database computes every figure. Spec: docs/architecture/savings-findings.md.
import { formatMoney, type Money } from './format';

export type SavingsRule = 'batch' | 'cache' | 'model' | 'unowned';

export interface SavingsItem {
  principal_id?: string | null; scope_id?: string | null; label: string; workspace?: string; model?: string; owners?: string[];
  spend: Money; max_saving?: Money; requests?: Money | null;
  input_per_request?: Money | null; output_per_request?: Money | null; cache_read_share?: Money | null;
}
export interface Finding { rule: SavingsRule; spend: Money; max_saving: Money | null; items: SavingsItem[] }
export interface Savings {
  version: string; currency: string; reported_usage: Money; assessed: Money; without_tokens: Money; prices_read_on: string;
  period: { from: string; to: string; data_through: string | null };
  findings: Finding[];
}

export interface FindingText { title: string; action: string; limit: string }

export const FINDING_TEXT: Record<SavingsRule, FindingText> = {
  batch: {
    title: 'Run work that can wait in batches',
    action: 'Anthropic charges half price for requests sent through the Batch API. Most batches finish within an hour; the limit is 24 hours.',
    limit: 'The most you could save if all of this work could wait. Live chat and other instant answers can\'t, nor can fast mode, which Peek doesn\'t see yet.',
  },
  cache: {
    title: 'Cache long prompts that repeat',
    action: 'These keys send long prompts and rarely read from the cache. Repeated instructions or documents cost 5–10% of the input price, or less, when cached.',
    limit: 'The most you could save if every prompt repeated in full. Only the repeated part saves, and storing it costs a little. Peek can\'t see prompts, so check how much repeats.',
  },
  model: {
    title: 'Test a cheaper model on short tasks',
    action: 'These keys use a premium model for many short requests. Try Claude Sonnet 5.6 on a sample and compare the answers.',
    limit: 'The saving if all of it moved to Claude Sonnet 5.6 at the same discount. Peek can\'t judge answer quality, so test before switching.',
  },
  unowned: {
    title: 'Give this spend an owner',
    action: 'No application or person is responsible for these keys or workspaces, so nobody is asked about their cost.',
    limit: 'Not a saving by itself. Assign an owner, or turn off what nobody claims.',
  },
};

/** "Up to $40.00", and what each tenth of the work is worth. Null when the finding claims no saving. */
export function savingText(f: Pick<Finding, 'max_saving'>, currency: string): { max: string; perTenth: string } | null {
  if (f.max_saving === null) return null;
  return { max: `Up to ${formatMoney(f.max_saving, currency, 2)}`, perTenth: `${formatMoney(Number(f.max_saving) / 10, currency, 2)} for every 10% you change` };
}

/** The measured facts behind an item, in words. */
export function evidence(rule: SavingsRule, i: SavingsItem): string {
  const n = (v: Money | null | undefined) => Number(v ?? 0).toLocaleString('en-US');
  if (rule === 'cache') return `${n(i.input_per_request)} uncached input tokens per request, ${Math.round(Number(i.cache_read_share ?? 0) * 100)}% read from cache`;
  if (rule === 'model') return `${n(i.requests)} requests, about ${n(i.output_per_request)} output tokens each`;
  if (rule === 'batch') return i.requests == null ? 'Paid at the standard rate' : `${n(i.requests)} requests at the standard rate`;
  return '';
}

export const savingFindings = (s: Savings | null): Finding[] => (s?.findings ?? []).filter((f) => f.max_saving !== null);

// ── Act and prove (savings_results) ─────────────────────────────

export type ResultStatus = 'lower' | 'same' | 'higher' | 'waiting' | 'no_baseline';
export interface SavingsAction { id: string; rule: Exclude<SavingsRule, 'unowned'>; model: string; acted_on: string; max_saving: Money | null }
interface Window { days: number; spend: Money; requests: Money; per_request: Money | null; through?: string | null }
export interface SavingsResult {
  label: string; workspace: string; principal_id: string | null; scope_id: string | null; started_on: string; currency: string;
  actions: SavingsAction[]; before: Window; after: Window; status: ResultStatus; change: Money | null; saved: Money | null;
}

/** Days of data needed after a change before Peek says whether it worked. */
export const RESULT_DAYS = 7;

export const ACTION_TEXT: Record<SavingsAction['rule'], string> = {
  batch: 'Moved work to batches', cache: 'Cached repeated prompts', model: 'Changed the model',
};

export const RESULT_TEXT: Record<ResultStatus, { label: string; tone: 'positive' | 'negative' | 'warning' | 'neutral' }> = {
  lower: { label: 'Cheaper', tone: 'positive' },
  same: { label: 'No clear change', tone: 'neutral' },
  higher: { label: 'Dearer', tone: 'negative' },
  waiting: { label: 'Too early', tone: 'neutral' },
  no_baseline: { label: 'Can\'t compare', tone: 'warning' },
};

/** The result in one sentence. */
export function resultText(r: SavingsResult): string {
  const pct = `${Math.abs(Math.round(Number(r.change ?? 0) * 100))}%`;
  const amount = formatMoney(Math.abs(Number(r.saved ?? 0)), r.currency, 2);
  switch (r.status) {
    case 'lower': return `Each request costs ${pct} less. That's ${amount} saved so far.`;
    case 'higher': return `Each request costs ${pct} more. That's ${amount} extra so far.`;
    case 'same': return 'The cost per request moved by less than 5%.';
    case 'waiting': return `${r.after.days} of the ${RESULT_DAYS} days of data needed after the change.`;
    case 'no_baseline': return 'Too little usage in the 30 days before the change.';
  }
}

/** Cost per 1,000 requests: a single request is usually a fraction of a cent. */
export const perThousand = (w: Pick<Window, 'per_request'>, currency: string): string =>
  w.per_request === null ? '—' : formatMoney(Number(w.per_request) * 1000, currency);

/** The recorded change that matches a finding, if any: the latest one. */
export function doneOn(results: SavingsResult[], rule: SavingsRule, i: SavingsItem): string | null {
  return results
    .filter((r) => r.principal_id === (i.principal_id ?? null) && r.scope_id === (i.scope_id ?? null))
    .flatMap((r) => r.actions).filter((a) => a.rule === rule && a.model === i.model)
    .map((a) => a.acted_on).sort().at(-1) ?? null;
}
