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
  return { max: `Up to ${formatMoney(f.max_saving, currency)}`, perTenth: `${formatMoney(Number(f.max_saving) / 10, currency)} for every 10% you change` };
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
