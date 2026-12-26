// Writes the upload files that go with the larger synthetic organization
// (supabase/functions/_shared/anthropic/mockLarge.ts), so its invoices agree
// with what the mock reports. Everything is invented; seat prices and tax are
// examples, not vendor prices.
//
//   node scripts/make-large-demo-files.ts [output folder]

import { mkdirSync, writeFileSync } from 'node:fs';
import { LARGE_PEOPLE, largeMonthCost } from '../supabase/functions/_shared/anthropic/mockLarge.ts';

const out = process.argv[2] ?? 'src/test/fixtures/large';
mkdirSync(out, { recursive: true });
const write = (name: string, rows: Array<Array<string | number>>) =>
  writeFileSync(`${out}/${name}`, rows.map((r) => r.map((v) => (/[",]/.test(String(v)) ? `"${String(v).replace(/"/g, '""')}"` : v)).join(',')).join('\n') + '\n');

const CHATGPT = LARGE_PEOPLE.filter((p) => p.team === 'Sales' || p.team === 'Marketing');
const CLAUDE_SEAT = 40;
const CHATGPT_SEAT = 25;

write('seat_inventory.csv', [
  ['email', 'name', 'team', 'cost_centre', 'vendor', 'tool', 'plan', 'seat_type', 'assigned_on', 'removed_on'],
  ...LARGE_PEOPLE.map((p) => [p.email, p.name, p.team, p.cost_centre, 'Anthropic', 'Claude Enterprise', 'Enterprise', 'standard', '2026-09-01', '']),
  ...CHATGPT.map((p) => [p.email, p.name, p.team, p.cost_centre, 'OpenAI', 'ChatGPT', 'Business', 'standard', '2026-09-01', '']),
]);

for (const [month, lastDay, issued] of [['2026-10', '31', '2026-11-01'], ['2026-11', '30', '2026-12-01']]) {
  const from = `${month}-01`;
  const to = `${month}-${lastDay}`;
  const api = largeMonthCost('console', month);
  const credits = largeMonthCost('enterprise', month);
  const seats = LARGE_PEOPLE.length * CLAUDE_SEAT;
  const tax = Math.round((api.amount + credits.amount + seats) * 8) / 100;
  const total = (api.amount + credits.amount + seats + tax).toFixed(2);
  const chatgpt = (CHATGPT.length * CHATGPT_SEAT).toFixed(2);
  const ant = ['Anthropic, PBC', `SYNTHETIC-ANT-${month}`, issued, from, to, 'USD', total, 'meridian'];
  write(`invoices_${month}.csv`, [
    ['vendor', 'invoice_number', 'invoice_date', 'billing_period_start', 'billing_period_end', 'currency', 'invoice_total', 'account_id', 'line_number', 'description',
      'charge_category', 'charge_type', 'tool', 'plan', 'publisher', 'model', 'quantity', 'unit', 'unit_price', 'list_cost', 'line_amount', 'owner_email', 'owner_team'],
    [...ant, 1, 'Claude Enterprise seats', 'Purchase', 'seat_fee', 'Claude Enterprise', 'Enterprise', 'Anthropic', '', LARGE_PEOPLE.length, 'seat_month', CLAUDE_SEAT.toFixed(2), '', seats.toFixed(2), '', ''],
    [...ant, 2, 'API usage', 'Usage', 'usage', 'API', '', 'Anthropic', '', '', '', '', api.list.toFixed(2), api.amount.toFixed(2), '', ''],
    [...ant, 3, 'Usage credits', 'Usage', 'usage', 'Claude Enterprise', '', 'Anthropic', '', '', '', '', credits.list.toFixed(2), credits.amount.toFixed(2), '', ''],
    [...ant, 4, 'Sales tax', 'Tax', 'tax', '', '', '', '', '', '', '', '', tax.toFixed(2), '', ''],
    ['OpenAI LLC', `SYNTHETIC-OAI-${month}`, issued, from, to, 'USD', chatgpt, '', 1, 'ChatGPT Business seats', 'Purchase', 'seat_fee', 'ChatGPT Business', 'Business', 'OpenAI', '',
      CHATGPT.length, 'seat_month', CHATGPT_SEAT.toFixed(2), '', chatgpt, '', ''],
  ]);

  // Made-up message counts: weekdays only, and the last three people never used it.
  const usage: Array<Array<string | number>> = [];
  for (let d = 1; d <= Number(lastDay); d++) {
    const day = `${month}-${String(d).padStart(2, '0')}`;
    if ([0, 6].includes(new Date(`${day}T00:00:00Z`).getUTCDay())) continue;
    CHATGPT.slice(0, -3).forEach((p, i) => {
      if ((i * 7 + d * 5) % 4 === 0) return;
      usage.push(['daily', day, day, p.name, p.email, p.team, 'enabled', 3 + ((i * 11 + d * 3) % 25), 0, (i + d) % 3, 0]);
    });
  }
  write(`chatgpt_workspace_users_${month}.csv`, [
    ['cadence', 'period_start', 'period_end', 'name', 'email', 'department', 'user_status', 'messages', 'gpt_messages', 'tool_messages', 'project_messages'], ...usage]);
}
