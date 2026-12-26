// File adapters: turn validated rows into the batch that public.pilot_ingest
// loads. Header sets are versioned; the provider export layouts are our best
// reading of the vendor docs and must be checked against the pilot's real
// files (bump the version rather than editing a released schema).

import { compareDecimals, sumDecimals } from './decimal.ts';
import type { FileRecord, FileSchema, Issue } from './schema.ts';

export type SourceKind =
  | 'generic_invoice_csv'
  | 'claude_team_spend_csv'
  | 'chatgpt_workspace_users_csv'
  | 'seat_inventory_csv';

export type PriceType = 'seat_fee' | 'included_pool' | 'prepaid_credit' | 'usage_rate';

export interface InvoiceLine {
  line_number: number;
  description: string | null;
  charge_category: 'Usage' | 'Purchase' | 'Tax' | 'Credit' | 'Adjustment';
  // The file's own line type (discount, credit, tax, …); the reconciler uses it
  // to tell a discount from a credit. null: the file did not say.
  charge_type: ChargeType | null;
  charge_frequency: 'one_time' | 'recurring' | 'usage_based';
  price_type: PriceType | null;
  tool: string | null;
  plan_name: string | null;
  publisher: string | null;
  provider: string | null;
  model: string | null;
  pricing_quantity: string | null;
  pricing_unit: string | null;
  unit_price: string | null;
  list_cost: string | null;
  billed_cost: string;
  owner_email: string | null;
  owner_team: string | null;
  corrects_invoice_number: string | null;
  corrects_line_number: string | null;
  charge_period_start: string | null;
  charge_period_end: string | null;
}

export interface InvoiceBatch {
  invoice_issuer: string;
  account_external_id: string | null;
  invoice_number: string;
  issued_on: string;
  billing_period_start: string;
  billing_period_end: string;
  currency: string;
  total: string;
  lines: InvoiceLine[];
}

export interface ConsumptionRow {
  vendor: string;
  usage_date: string;
  tool: string;
  publisher: string | null;
  product: string | null;
  model: string | null;
  actor_email: string | null;
  input_tokens: string | null;
  output_tokens: string | null;
  cache_read_tokens: string | null;
  cache_write_tokens: string | null;
  requests: string | null;
  messages: string | null;
  consumed_quantity: string | null;
  consumed_unit: string | null;
  reported_cost: string | null;
  reported_currency: string | null;
  attrs: Record<string, string>;
  dedupe_key: string;
}

export interface SeatRow {
  vendor: string;
  tool: string;
  plan_name: string | null;
  seat_type: string | null;
  email: string;
  name: string | null;
  team: string | null;
  cost_centre: string | null;
  effective_from: string;
  effective_to: string | null;
}

export interface AdapterOutput {
  invoices?: InvoiceBatch[];
  consumption?: ConsumptionRow[];
  seats?: SeatRow[];
  errors: Issue[];
  warnings: Issue[];
  period_start: string | null;
  period_end: string | null;
}

export interface Adapter {
  kind: SourceKind;
  label: string;
  schema: FileSchema;
  toBatch(records: FileRecord[]): AdapterOutput;
}

// ---------------------------------------------------------------------------
// Vocabulary shared with the database: party names and tool slugs
// ---------------------------------------------------------------------------
const VENDOR_ALIASES: Record<string, string> = {
  anthropic: 'Anthropic',
  'anthropic pbc': 'Anthropic',
  openai: 'OpenAI',
  'openai llc': 'OpenAI',
  'openai opco llc': 'OpenAI',
  'openai l l c': 'OpenAI',
  github: 'GitHub',
  'github inc': 'GitHub',
  cursor: 'Cursor',
  anysphere: 'Cursor',
  'anysphere inc': 'Cursor',
  google: 'Google',
  microsoft: 'Microsoft',
  'amazon web services': 'AWS',
  aws: 'AWS',
};

export function canonicalVendor(name: string): string {
  const key = name.toLowerCase().replace(/[.,]/g, ' ').replace(/\s+/g, ' ').trim();
  return VENDOR_ALIASES[key] ?? name.trim();
}

const TOOL_ALIASES: Record<string, string> = {
  claude: 'claude_app',
  claude_ai: 'claude_app',
  claude_team: 'claude_app',
  claude_enterprise: 'claude_app',
  chatgpt_business: 'chatgpt',
  chatgpt_team: 'chatgpt',
  chatgpt_enterprise: 'chatgpt',
  github_copilot: 'copilot',
  anthropic_api: 'api',
  openai_api: 'api',
};

export function canonicalTool(name: string): string {
  const slug = name.toLowerCase().replace(/[^a-z0-9]+/g, '_').replace(/^_+|_+$/g, '');
  return TOOL_ALIASES[slug] ?? slug;
}

function datesRange(dates: Array<string | null>): { period_start: string | null; period_end: string | null } {
  const ds = dates.filter((d): d is string => !!d).sort();
  return { period_start: ds[0] ?? null, period_end: ds[ds.length - 1] ?? null };
}

const v = (r: FileRecord, k: string) => r.values[k] ?? null;

// ---------------------------------------------------------------------------
// Generic invoice CSV (one row per invoice line)
// ---------------------------------------------------------------------------
const CHARGE_TYPES = ['seat_fee', 'included_pool', 'prepaid_credit', 'usage', 'tax', 'credit', 'discount', 'adjustment', 'other'] as const;
export type ChargeType = (typeof CHARGE_TYPES)[number];

export const genericInvoice: Adapter = {
  kind: 'generic_invoice_csv',
  label: 'Invoice lines (generic CSV)',
  schema: {
    id: 'generic_invoice',
    version: 1,
    columns: [
      { key: 'vendor', type: 'text', required: true, aliases: ['invoice_issuer', 'supplier'] },
      { key: 'invoice_number', type: 'text', required: true, aliases: ['invoice_no', 'invoice_id', 'invoice'] },
      { key: 'invoice_date', type: 'date', required: true, aliases: ['issued_on', 'issue_date'] },
      { key: 'billing_period_start', type: 'date', required: true, aliases: ['period_start', 'service_period_start'] },
      { key: 'billing_period_end', type: 'date', required: true, aliases: ['period_end', 'service_period_end'] },
      { key: 'currency', type: 'currency', required: true },
      { key: 'invoice_total', type: 'decimal', required: true, aliases: ['total', 'amount_due'] },
      { key: 'account_id', type: 'text', aliases: ['billing_account', 'workspace_id', 'organization_id'] },
      { key: 'line_number', type: 'integer', required: true, aliases: ['line', 'line_no'] },
      { key: 'description', type: 'text', aliases: ['line_description'] },
      { key: 'charge_category', type: 'enum', required: true, values: ['Usage', 'Purchase', 'Tax', 'Credit', 'Adjustment'], aliases: ['category'] },
      { key: 'charge_type', type: 'enum', values: CHARGE_TYPES },
      { key: 'charge_frequency', type: 'enum', values: ['one_time', 'recurring', 'usage_based'], aliases: ['frequency'] },
      { key: 'tool', type: 'text', aliases: ['product'] },
      { key: 'plan', type: 'text', aliases: ['plan_name'] },
      { key: 'publisher', type: 'text', aliases: ['model_publisher', 'model_maker'] },
      { key: 'provider', type: 'text' },
      { key: 'model', type: 'text' },
      { key: 'quantity', type: 'decimal', aliases: ['pricing_quantity', 'qty'] },
      { key: 'unit', type: 'text', aliases: ['pricing_unit'] },
      { key: 'unit_price', type: 'decimal', aliases: ['rate'] },
      { key: 'list_cost', type: 'decimal', aliases: ['list_amount'] },
      { key: 'line_amount', type: 'decimal', required: true, aliases: ['amount', 'billed_cost', 'line_total'] },
      { key: 'owner_email', type: 'email' },
      { key: 'owner_team', type: 'text', aliases: ['team'] },
      { key: 'charge_period_start', type: 'date' },
      { key: 'charge_period_end', type: 'date' },
      { key: 'corrects_invoice_number', type: 'text' },
      { key: 'corrects_line_number', type: 'integer' },
    ],
  },
  toBatch(records) {
    const errors: Issue[] = [];
    const warnings: Issue[] = [];
    const groups = new Map<string, FileRecord[]>();
    for (const r of records) {
      const key = `${canonicalVendor(v(r, 'vendor') ?? '')}\u0000${v(r, 'invoice_number')}`;
      groups.set(key, [...(groups.get(key) ?? []), r]);
    }

    const invoices: InvoiceBatch[] = [];
    for (const rows of groups.values()) {
      const first = rows[0];
      const number = v(first, 'invoice_number')!;
      for (const k of ['invoice_date', 'billing_period_start', 'billing_period_end', 'currency', 'invoice_total', 'account_id']) {
        const distinct = new Set(rows.map((r) => v(r, k)));
        if (distinct.size > 1) errors.push({ row: rows[1].row, column: k, message: `invoice ${number} has different ${k} values on different rows` });
      }
      if ((v(first, 'billing_period_end') ?? '') < (v(first, 'billing_period_start') ?? '')) {
        errors.push({ row: first.row, message: `invoice ${number}: billing period ends before it starts` });
      }

      const seenLines = new Set<string>();
      const lines: InvoiceLine[] = [];
      for (const r of rows) {
        const lineNo = v(r, 'line_number')!;
        if (seenLines.has(lineNo)) errors.push({ row: r.row, column: 'line_number', message: `invoice ${number} repeats line ${lineNo}` });
        seenLines.add(lineNo);

        const category = v(r, 'charge_category') as InvoiceLine['charge_category'];
        const chargeType = v(r, 'charge_type');
        const amount = v(r, 'line_amount')!;
        const tool = v(r, 'tool') ? canonicalTool(v(r, 'tool')!) : null;
        const quantity = v(r, 'quantity');
        const priceType: PriceType | null =
          chargeType === 'usage' ? 'usage_rate'
            : chargeType === 'seat_fee' || chargeType === 'included_pool' || chargeType === 'prepaid_credit' ? chargeType
              : null;

        if (category === 'Credit' && compareDecimals(amount, '0') > 0) {
          errors.push({ row: r.row, column: 'line_amount', message: 'Credit lines must be zero or negative' });
        }
        if (priceType && priceType !== 'usage_rate' && (!tool || quantity === null)) {
          errors.push({ row: r.row, message: `${chargeType} lines need a tool and a quantity` });
        }
        if ((v(r, 'corrects_invoice_number') === null) !== (v(r, 'corrects_line_number') === null)) {
          errors.push({ row: r.row, message: 'corrections need both corrects_invoice_number and corrects_line_number' });
        }
        const defaultUnit = priceType === 'seat_fee' ? 'seat_month' : priceType === 'prepaid_credit' ? 'credit' : quantity !== null ? 'unit' : null;

        lines.push({
          line_number: Number(lineNo),
          description: v(r, 'description'),
          charge_category: category,
          charge_type: (chargeType as ChargeType | null) ?? null,
          charge_frequency: (v(r, 'charge_frequency') as InvoiceLine['charge_frequency'] | null)
            ?? (priceType === 'seat_fee' || priceType === 'included_pool' ? 'recurring' : priceType === 'usage_rate' ? 'usage_based' : 'one_time'),
          price_type: priceType,
          tool,
          plan_name: v(r, 'plan'),
          publisher: v(r, 'publisher') ? canonicalVendor(v(r, 'publisher')!) : null,
          provider: v(r, 'provider') ? canonicalVendor(v(r, 'provider')!) : null,
          model: v(r, 'model'),
          pricing_quantity: quantity,
          pricing_unit: v(r, 'unit') ?? defaultUnit,
          unit_price: v(r, 'unit_price'),
          list_cost: v(r, 'list_cost'),
          billed_cost: amount,
          owner_email: v(r, 'owner_email'),
          owner_team: v(r, 'owner_team'),
          corrects_invoice_number: v(r, 'corrects_invoice_number'),
          corrects_line_number: v(r, 'corrects_line_number'),
          charge_period_start: v(r, 'charge_period_start'),
          charge_period_end: v(r, 'charge_period_end'),
        });
      }

      const total = v(first, 'invoice_total')!;
      const sum = sumDecimals(lines.map((l) => l.billed_cost));
      if (compareDecimals(sum, total) !== 0) {
        errors.push({ row: first.row, message: `invoice ${number}: lines sum to ${sum} but the invoice total is ${total}` });
      }
      invoices.push({
        invoice_issuer: canonicalVendor(v(first, 'vendor')!),
        account_external_id: v(first, 'account_id'),
        invoice_number: number,
        issued_on: v(first, 'invoice_date')!,
        billing_period_start: v(first, 'billing_period_start')!,
        billing_period_end: v(first, 'billing_period_end')!,
        currency: v(first, 'currency')!,
        total,
        lines: lines.sort((a, b) => a.line_number - b.line_number),
      });
    }
    return {
      invoices,
      errors,
      warnings,
      ...datesRange(invoices.flatMap((i) => [i.billing_period_start, i.billing_period_end])),
    };
  },
};

// ---------------------------------------------------------------------------
// Claude Team spend report (Settings > Analytics > Export spend report):
// one row per user, model and day. Spend is what Anthropic's console shows;
// it is kept as a measure and never treated as money.
// ---------------------------------------------------------------------------
export const claudeTeamSpend: Adapter = {
  kind: 'claude_team_spend_csv',
  label: 'Claude Team spend report',
  schema: {
    id: 'claude_team_spend',
    version: 1,
    columns: [
      { key: 'date', type: 'date', required: true, aliases: ['day', 'usage_date'] },
      { key: 'user_email', type: 'email', required: true, aliases: ['email', 'member_email', 'user'] },
      { key: 'model', type: 'text', required: true },
      { key: 'product', type: 'text', aliases: ['surface', 'source'] },
      { key: 'input_tokens', type: 'integer', aliases: ['uncached_input_tokens'] },
      { key: 'output_tokens', type: 'integer' },
      { key: 'cache_read_tokens', type: 'integer', aliases: ['cache_read_input_tokens'] },
      { key: 'cache_write_tokens', type: 'integer', aliases: ['cache_creation_tokens', 'cache_creation_input_tokens'] },
      { key: 'requests', type: 'integer', aliases: ['messages', 'request_count'] },
      { key: 'spend', type: 'decimal', aliases: ['spend_usd', 'cost', 'cost_usd', 'amount_usd'] },
      { key: 'currency', type: 'currency' },
    ],
  },
  toBatch(records) {
    const errors: Issue[] = [];
    const seen = new Set<string>();
    const consumption: ConsumptionRow[] = records.map((r) => {
      const dedupe = [v(r, 'date'), v(r, 'user_email'), v(r, 'model'), v(r, 'product') ?? ''].join('|');
      if (seen.has(dedupe)) errors.push({ row: r.row, message: `duplicate row for ${dedupe}` });
      seen.add(dedupe);
      const input = v(r, 'input_tokens');
      const output = v(r, 'output_tokens');
      return {
        vendor: 'Anthropic',
        usage_date: v(r, 'date')!,
        tool: 'claude_app',
        publisher: 'Anthropic',
        product: v(r, 'product'),
        model: v(r, 'model'),
        actor_email: v(r, 'user_email'),
        input_tokens: input,
        output_tokens: output,
        cache_read_tokens: v(r, 'cache_read_tokens'),
        cache_write_tokens: v(r, 'cache_write_tokens'),
        requests: v(r, 'requests'),
        messages: null,
        // Basis for splitting seat fees: input + output tokens, only when both are reported.
        consumed_quantity: input !== null && output !== null ? sumDecimals([input, output]) : null,
        consumed_unit: input !== null && output !== null ? 'tokens' : null,
        reported_cost: v(r, 'spend'),
        reported_currency: v(r, 'spend') !== null ? v(r, 'currency') ?? 'USD' : null,
        attrs: {},
        dedupe_key: dedupe,
      };
    });
    return { consumption, errors, warnings: [], ...datesRange(consumption.map((c) => c.usage_date)) };
  },
};

// ---------------------------------------------------------------------------
// ChatGPT workspace user report (Admin console > Usage > Export). Messages,
// not money. Only the daily cadence fits the daily consumption table.
// ---------------------------------------------------------------------------
export const chatgptWorkspaceUsers: Adapter = {
  kind: 'chatgpt_workspace_users_csv',
  label: 'ChatGPT workspace user report',
  schema: {
    id: 'chatgpt_workspace_users',
    version: 1,
    columns: [
      { key: 'period_start', type: 'date', required: true, aliases: ['date', 'day'] },
      { key: 'period_end', type: 'date' },
      { key: 'cadence', type: 'text' },
      { key: 'email', type: 'email', required: true, aliases: ['user_email'] },
      { key: 'name', type: 'text' },
      { key: 'department', type: 'text' },
      { key: 'user_status', type: 'text' },
      { key: 'messages', type: 'integer', required: true, aliases: ['total_messages'] },
      { key: 'gpt_messages', type: 'integer' },
      { key: 'tool_messages', type: 'integer' },
      { key: 'project_messages', type: 'integer' },
    ],
  },
  toBatch(records) {
    const errors: Issue[] = [];
    const seen = new Set<string>();
    const consumption: ConsumptionRow[] = [];
    for (const r of records) {
      const start = v(r, 'period_start')!;
      const cadence = v(r, 'cadence');
      if ((cadence && cadence.toLowerCase() !== 'daily') || (v(r, 'period_end') && v(r, 'period_end') !== start)) {
        errors.push({ row: r.row, message: 'only daily exports are supported: export with a daily cadence' });
        continue;
      }
      const dedupe = `${start}|${v(r, 'email')}`;
      if (seen.has(dedupe)) errors.push({ row: r.row, message: `duplicate row for ${dedupe}` });
      seen.add(dedupe);
      const attrs: Record<string, string> = {};
      for (const k of ['name', 'department', 'user_status', 'gpt_messages', 'tool_messages', 'project_messages']) {
        const x = v(r, k);
        if (x !== null) attrs[k] = x;
      }
      consumption.push({
        vendor: 'OpenAI',
        usage_date: start,
        tool: 'chatgpt',
        publisher: 'OpenAI',
        product: null,
        model: null,
        actor_email: v(r, 'email'),
        input_tokens: null,
        output_tokens: null,
        cache_read_tokens: null,
        cache_write_tokens: null,
        requests: null,
        messages: v(r, 'messages'),
        consumed_quantity: v(r, 'messages'),
        consumed_unit: 'messages',
        reported_cost: null,
        reported_currency: null,
        attrs,
        dedupe_key: dedupe,
      });
    }
    return { consumption, errors, warnings: [], ...datesRange(consumption.map((c) => c.usage_date)) };
  },
};

// ---------------------------------------------------------------------------
// Seat inventory: who holds which seat, plus their team. This is the people list.
// ---------------------------------------------------------------------------
export const seatInventory: Adapter = {
  kind: 'seat_inventory_csv',
  label: 'Seat inventory',
  schema: {
    id: 'seat_inventory',
    version: 1,
    columns: [
      { key: 'email', type: 'email', required: true, aliases: ['user_email'] },
      { key: 'vendor', type: 'text', required: true },
      { key: 'tool', type: 'text', required: true, aliases: ['product'] },
      { key: 'plan', type: 'text', aliases: ['plan_name'] },
      { key: 'seat_type', type: 'text' },
      { key: 'name', type: 'text', aliases: ['full_name', 'display_name'] },
      { key: 'team', type: 'text', aliases: ['department'] },
      { key: 'cost_centre', type: 'text', aliases: ['cost_center'] },
      { key: 'assigned_on', type: 'date', required: true, aliases: ['effective_from', 'start_date'] },
      { key: 'removed_on', type: 'date', aliases: ['effective_to', 'end_date'] },
    ],
  },
  toBatch(records) {
    const errors: Issue[] = [];
    const seen = new Set<string>();
    const seats: SeatRow[] = [];
    for (const r of records) {
      const from = v(r, 'assigned_on')!;
      const to = v(r, 'removed_on');
      if (to && to < from) errors.push({ row: r.row, message: 'removed_on is before assigned_on' });
      const seat: SeatRow = {
        vendor: canonicalVendor(v(r, 'vendor')!),
        tool: canonicalTool(v(r, 'tool')!),
        plan_name: v(r, 'plan'),
        seat_type: v(r, 'seat_type'),
        email: v(r, 'email')!,
        name: v(r, 'name'),
        team: v(r, 'team'),
        cost_centre: v(r, 'cost_centre'),
        effective_from: from,
        effective_to: to,
      };
      const key = [seat.vendor, seat.tool, seat.plan_name ?? '', seat.email, from].join('|');
      if (seen.has(key)) errors.push({ row: r.row, message: `duplicate seat for ${seat.email} on ${seat.tool}` });
      seen.add(key);
      seats.push(seat);
    }
    return { seats, errors, warnings: [], ...datesRange(seats.flatMap((s) => [s.effective_from, s.effective_to])) };
  },
};

export const ADAPTERS: Record<SourceKind, Adapter> = {
  generic_invoice_csv: genericInvoice,
  claude_team_spend_csv: claudeTeamSpend,
  chatgpt_workspace_users_csv: chatgptWorkspaceUsers,
  seat_inventory_csv: seatInventory,
};
