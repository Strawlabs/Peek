// The three reports on the Reports screen, built only from what the gateway
// recorded: requests, team budgets and policies. No projections and no
// estimates. Every value that comes from the database is escaped, for HTML in
// the printed report and for spreadsheets in the CSV.
import type { Budget, Policy, TelemetryRequest } from '../context/StateContext';
import { escapeHtml } from './security';

export type GatewayReportId = 'exec' | 'spend' | 'gov';

// The titles match REPORT_TITLES in supabase/functions/_shared/scheduledNotice.ts (a test checks this).
export const GATEWAY_REPORTS: { id: GatewayReportId; title: string; desc: string }[] = [
  { id: 'exec', title: 'Executive Summary Report', desc: 'Gateway spend, requests and team budgets.' },
  { id: 'spend', title: 'Detailed Spend Report', desc: 'Cost by provider, and the requests behind it.' },
  { id: 'gov', title: 'Governance Compliance Report', desc: 'Policies, and the requests they blocked or flagged.' },
];

export interface GatewayData {
  requests: TelemetryRequest[];
  budgets: Record<string, Budget>;
  policies: Policy[];
  /** True when older requests exist in the database but were not loaded. */
  truncated: boolean;
}

export const isBlocked = (r: Pick<TelemetryRequest, 'status'>) => r.status.includes('Blocked');
export const isFlagged = (r: Pick<TelemetryRequest, 'status'>) => r.status.includes('Flagged');

/** Quotes a CSV value, and stops a spreadsheet from running text as a formula. */
export const csvCell = (v: string | number | boolean): string => {
  if (typeof v !== 'string') return String(v);
  const safe = /^[=+\-@\t\r]/.test(v) ? `'${v}` : v;
  return `"${safe.replace(/"/g, '""')}"`;
};
const csv = (rows: (string | number | boolean)[][]) => rows.map((r) => r.map(csvCell).join(',')).join('\n') + '\n';

/** Which requests the figures cover, in words. */
export function coverage({ requests, truncated }: GatewayData): string {
  if (requests.length === 0) return 'No gateway requests recorded.';
  let from = Infinity, to = -Infinity;
  for (const r of requests) { from = Math.min(from, r.timestamp); to = Math.max(to, r.timestamp); }
  const day = (t: number) => new Date(t).toISOString().slice(0, 10);
  const n = requests.length.toLocaleString('en-US');
  return `${truncated ? `The newest ${n} gateway requests` : `All ${n} recorded gateway requests`}, ${day(from)} to ${day(to)} (UTC).`;
}

export function reportCsv(id: GatewayReportId, d: GatewayData): string {
  if (id === 'exec') {
    return csv([
      ['Team', 'Budget limit (USD)', 'Budget spent (USD)', 'Used (%)'],
      ...Object.entries(d.budgets).map(([team, b]) => [team, b.limit, b.spent, b.limit > 0 ? Number(((b.spent / b.limit) * 100).toFixed(1)) : '']),
    ]);
  }
  if (id === 'spend') {
    return csv([
      ['Request ID', 'Time (UTC)', 'Team', 'Workflow', 'Provider', 'Model', 'Input tokens', 'Output tokens', 'Cost (USD)', 'Latency (s)', 'Status'],
      ...d.requests.map((r) => [r.id, new Date(r.timestamp).toISOString(), r.team, r.workflow, r.provider, r.model, r.tokens_in, r.tokens_out, r.cost, r.latency, r.status]),
    ]);
  }
  return csv([
    ['Policy', 'Description', 'Type', 'Action', 'Active'],
    ...d.policies.map((p) => [p.name, p.description, p.type, p.action, p.active]),
  ]);
}

const usd = (n: number, digits = 2) => `$${n.toLocaleString('en-US', { minimumFractionDigits: 2, maximumFractionDigits: digits })}`;
const count = (n: number) => n.toLocaleString('en-US');
const card = (title: string, value: string) => `<div class="card"><div class="card-title">${escapeHtml(title)}</div><div class="card-value">${escapeHtml(value)}</div></div>`;
/** Every cell is escaped here, so callers pass plain text. */
const table = (head: string[], rows: string[][], empty: string) => `<table><thead><tr>${head.map((h) => `<th>${escapeHtml(h)}</th>`).join('')}</tr></thead><tbody>${
  rows.length
    ? rows.map((r) => `<tr>${r.map((c) => `<td>${escapeHtml(c)}</td>`).join('')}</tr>`).join('')
    : `<tr><td colspan="${head.length}">${escapeHtml(empty)}</td></tr>`
}</tbody></table>`;

function body(id: GatewayReportId, d: GatewayData): string {
  const { requests, budgets, policies } = d;
  const cost = requests.reduce((s, r) => s + r.cost, 0);
  const sent = requests.filter((r) => !isBlocked(r));
  const latency = sent.length ? `${(sent.reduce((s, r) => s + r.latency, 0) / sent.length).toFixed(2)}s` : '—';
  const blocked = requests.filter(isBlocked).length;
  const flagged = requests.filter(isFlagged).length;
  const active = policies.filter((p) => p.active).length;
  const newest = [...requests].sort((a, b) => b.timestamp - a.timestamp);
  const time = (t: number) => new Date(t).toISOString().slice(0, 16).replace('T', ' ');

  if (id === 'exec') {
    return `<div class="grid">${card('Gateway spend', usd(cost, 4))}${card('Requests', count(requests.length))}${card('Average latency', latency)}${card('Blocked or flagged', count(blocked + flagged))}</div>
<h3>Team budgets</h3><p>Spent is the running total the gateway keeps for each team.</p>${table(['Team', 'Limit', 'Spent', 'Used'],
    Object.entries(budgets).map(([team, b]) => [team, usd(b.limit), usd(b.spent, 4), b.limit > 0 ? `${((b.spent / b.limit) * 100).toFixed(1)}%` : '—']), 'No team budgets set.')}
<h3>Policies</h3><p>${count(active)} of ${count(policies.length)} active. ${count(blocked)} requests blocked, ${count(flagged)} flagged.</p>`;
  }
  if (id === 'spend') {
    const by = new Map<string, { cost: number; n: number; lat: number }>();
    for (const r of requests) {
      const p = by.get(r.provider) ?? { cost: 0, n: 0, lat: 0 };
      p.cost += r.cost; p.n += 1; p.lat += r.latency;
      by.set(r.provider, p);
    }
    return `<div class="grid">${card('Gateway spend', usd(cost, 4))}${card('Average cost per request', requests.length ? usd(cost / requests.length, 5) : '—')}${card('Tokens', count(requests.reduce((s, r) => s + r.tokens_in + r.tokens_out, 0)))}${card('Average latency', latency)}</div>
<h3>By provider</h3>${table(['Provider', 'Requests', 'Cost', 'Average latency'],
    [...by].sort((a, b) => b[1].cost - a[1].cost).map(([p, s]) => [p, count(s.n), usd(s.cost, 4), `${(s.lat / s.n).toFixed(2)}s`]), 'No gateway requests recorded.')}
<h3>Newest 15 requests</h3>${table(['Time (UTC)', 'Team', 'Provider', 'Model', 'Cost', 'Latency', 'Status'],
    newest.slice(0, 15).map((r) => [time(r.timestamp), r.team, r.provider, r.model, usd(r.cost, 5), `${r.latency.toFixed(2)}s`, r.status]), 'No gateway requests recorded.')}`;
  }
  return `<div class="grid">${card('Active policies', `${active} of ${policies.length}`)}${card('Requests', count(requests.length))}${card('Blocked', count(blocked))}${card('Flagged', count(flagged))}</div>
<h3>Policies</h3>${table(['Policy', 'Type', 'Action', 'Status'],
    policies.map((p) => [p.name, p.type.replace(/_/g, ' '), p.action, p.active ? 'Active' : 'Off']), 'No policies set.')}
<h3>Newest 10 blocked or flagged requests</h3>${table(['Time (UTC)', 'Team', 'Model', 'Result'],
    newest.filter((r) => isBlocked(r) || isFlagged(r)).slice(0, 10).map((r) => [time(r.timestamp), r.team, r.model, r.status]), 'None recorded.')}`;
}

/** The printable report: a full HTML page that opens the print dialog. */
export function reportHtml(id: GatewayReportId, d: GatewayData, orgName: string, now = new Date()): string {
  const title = GATEWAY_REPORTS.find((r) => r.id === id)!.title;
  return `<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>${escapeHtml(title)}</title><style>
body{font-family:Inter,system-ui,sans-serif;color:#1f2937;padding:40px;background:#fff}
.title{font-size:22px;font-weight:700;color:#111827}
.meta{font-size:12px;color:#6b7280;margin-top:4px}
.head{border-bottom:2px solid #e5e7eb;padding-bottom:16px;margin-bottom:24px}
.grid{display:grid;grid-template-columns:repeat(4,1fr);gap:16px}
.card{padding:14px;border:1px solid #e5e7eb;border-radius:8px}
.card-title{font-size:11px;color:#6b7280}
.card-value{font-size:19px;font-weight:700;margin-top:4px;color:#111827}
table{width:100%;border-collapse:collapse;font-size:12px}
th{text-align:left;padding:8px 10px;border-bottom:2px solid #e5e7eb;color:#374151}
td{padding:8px 10px;border-bottom:1px solid #f3f4f6}
h3{font-size:14px;margin:28px 0 8px}
p{font-size:12px;color:#4b5563}
@media print{body{padding:10px}}
</style></head><body>
<div class="head"><div class="title">${escapeHtml(title)}</div>
<div class="meta">${escapeHtml(orgName)} · Peek · Made ${escapeHtml(now.toISOString().slice(0, 16).replace('T', ' '))} UTC</div>
<div class="meta">${escapeHtml(coverage(d))} Gateway traffic only, not your whole AI bill.</div></div>
${body(id, d)}
<script>window.onload=function(){window.print()}</script></body></html>`;
}
