// @vitest-environment node
/// <reference types="node" />
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { describe, expect, it } from 'vitest';
import {
  canonicalTool,
  canonicalVendor,
  compareDecimals,
  normalizeHeader,
  parseCsv,
  parseDecimal,
  parseUpload,
  readXlsx,
  sumDecimals,
  validateTable,
  type FileSchema,
  type SourceKind,
} from '../../../supabase/functions/_shared/pilot/index.ts';

const fixture = (name: string) =>
  new Uint8Array(readFileSync(fileURLToPath(new URL(`../fixtures/pilot/${name}`, import.meta.url))));
const bytes = (text: string) => new TextEncoder().encode(text);
const parse = (kind: SourceKind, fileName: string, data: Uint8Array) => parseUpload({ kind, fileName, bytes: data });

describe('parseDecimal', () => {
  it.each([
    ['1234.50', '1234.50'],
    ['$1,290.00', '1290.00'],
    ['(12.00)', '-12.00'],
    ['-0.0012', '-0.0012'],
    ['+7', '7'],
    ['USD 15', '15'],
    ['1.5E-3', '0.0015'],
    ['2.5e2', '250'],
    ['007', '7'],
  ])('%s -> %s', (raw, want) => expect(parseDecimal(raw)).toBe(want));

  it.each(['', 'abc', '1,23', '1.2.3', '12-', '0x10'])('rejects %j', (raw) => expect(parseDecimal(raw)).toBeNull());

  it('adds exactly where floats would not', () => {
    expect(sumDecimals(['0.1', '0.2'])).toBe('0.3');
    expect(sumDecimals(['1000.00', '150', '140.005', '-0.005'])).toBe('1290.000');
    expect(compareDecimals('1290.000', '1290.00')).toBe(0);
    expect(compareDecimals('-1', '0')).toBe(-1);
  });
});

describe('parseCsv', () => {
  it('handles quotes, embedded commas, quotes and newlines, CRLF and a BOM', () => {
    const rows = parseCsv('﻿a,b,c\r\n"x, y","say ""hi""","line1\nline2"\r\n1,,3\r\n');
    expect(rows).toEqual([
      ['a', 'b', 'c'],
      ['x, y', 'say "hi"', 'line1\nline2'],
      ['1', '', '3'],
    ]);
  });

  it('detects semicolon and tab delimiters', () => {
    expect(parseCsv('a;b\n1;2')).toEqual([['a', 'b'], ['1', '2']]);
    expect(parseCsv('a\tb\n1\t2')).toEqual([['a', 'b'], ['1', '2']]);
  });

  it('reports an unterminated quote with its line', () => {
    expect(() => parseCsv('a,b\n1,"open\n2,3')).toThrow(/line 2: a quoted field is never closed/);
  });
});

describe('validateTable (versioned header schema)', () => {
  const schema: FileSchema = {
    id: 'demo',
    version: 3,
    columns: [
      { key: 'email', type: 'email', required: true, aliases: ['User Email'] },
      { key: 'day', type: 'date', required: true },
      { key: 'tokens', type: 'integer' },
    ],
  };

  it('normalizes header spelling', () => {
    expect(normalizeHeader('  Spend (USD) ')).toBe('spend_usd');
    expect(normalizeHeader('﻿User-Email')).toBe('user_email');
  });

  it('names the schema version and missing columns when the header does not match', () => {
    const t = validateTable([['mail', 'day'], ['a@b.co', '2026-10-01']], schema);
    expect(t.errors[0].message).toBe('header does not match demo.v3: missing required column(s) email');
    expect(t.records).toHaveLength(0);
  });

  it('keeps empty cells as null and zero as zero', () => {
    const t = validateTable([['User Email', 'day', 'tokens'], ['a@b.co', '2026-10-01', ''], ['c@d.co', '2026-10-02', '0']], schema);
    expect(t.errors).toEqual([]);
    expect(t.records.map((r) => r.values.tokens)).toEqual([null, '0']);
  });

  it('reports typed errors per row and column', () => {
    const t = validateTable([['email', 'day', 'tokens'], ['nope', '10/03/2026', '-1']], schema);
    expect(t.errors).toEqual([
      { row: 2, column: 'email', message: '"nope" is not an email address' },
      { row: 2, column: 'day', message: '"10/03/2026" is not a date (use YYYY-MM-DD)' },
      { row: 2, column: 'tokens', message: '"-1" is not a whole number of 0 or more' },
    ]);
  });

  it('rejects impossible dates and duplicate column mappings', () => {
    expect(validateTable([['email', 'day'], ['a@b.co', '2026-02-30']], schema).errors[0].message).toMatch(/not a date/);
    expect(validateTable([['email', 'User Email', 'day'], ['a@b.co', 'a@b.co', '2026-02-01']], schema).errors[0].message).toMatch(
      /both map to email/,
    );
  });

  it('warns about unknown columns instead of failing', () => {
    const t = validateTable([['email', 'day', 'notes'], ['a@b.co', '2026-10-01', 'x']], schema);
    expect(t.errors).toEqual([]);
    expect(t.warnings[0].message).toMatch(/"notes" is not in demo.v3/);
  });
});

describe('generic invoice adapter', () => {
  it('groups lines into invoices that balance to the cent', async () => {
    const b = await parse('generic_invoice_csv', 'invoices_2026-10.csv', fixture('invoices_2026-10.csv'));
    expect(b.errors).toEqual([]);
    expect(b.manifest).toMatchObject({
      source_kind: 'generic_invoice_csv',
      schema_version: 'generic_invoice.v1',
      row_count: 4,
      period_start: '2026-10-01',
      period_end: '2026-10-31',
    });
    expect(b.manifest.sha256).toMatch(/^[0-9a-f]{64}$/);
    expect(b.invoices).toHaveLength(2);
    const ant = b.invoices!.find((i) => i.invoice_number === 'INV-ANT-1001')!;
    expect(ant.invoice_issuer).toBe('Anthropic');
    expect(ant.total).toBe('1290.00');
    expect(ant.lines.map((l) => l.billed_cost)).toEqual(['150.00', '1000.00', '140.00']);
    expect(ant.lines[0]).toMatchObject({ price_type: 'seat_fee', charge_frequency: 'recurring', tool: 'claude_app', pricing_unit: 'seat_month' });
    expect(ant.lines[1]).toMatchObject({ price_type: 'usage_rate', tool: 'api', owner_team: 'Platform', list_cost: '1250.00', description: 'API usage, project "search"' });
    expect(ant.lines[2]).toMatchObject({ price_type: null, charge_category: 'Tax', charge_frequency: 'one_time' });
    expect(b.invoices!.find((i) => i.invoice_number === 'INV-OAI-77')!.invoice_issuer).toBe('OpenAI');
  });

  it("keeps each line's charge_type for the reconciler, and null when the file has no such column", async () => {
    const typed = [
      'vendor,invoice_number,invoice_date,billing_period_start,billing_period_end,currency,invoice_total,line_number,charge_category,charge_type,line_amount',
      'Anthropic,A-1,2026-12-01,2026-11-01,2026-11-30,USD,9325.00,1,Usage,usage,10000.00',
      'Anthropic,A-1,2026-12-01,2026-11-01,2026-11-30,USD,9325.00,2,Credit,discount,-500.00',
      'Anthropic,A-1,2026-12-01,2026-11-01,2026-11-30,USD,9325.00,3,Credit,credit,-300.00',
      'Anthropic,A-1,2026-12-01,2026-11-01,2026-11-30,USD,9325.00,4,Tax,,125.00',
    ].join('\n');
    const b = await parse('generic_invoice_csv', 'typed.csv', bytes(typed));
    expect(b.errors).toEqual([]);
    expect(b.invoices![0].lines.map((l) => [l.charge_category, l.charge_type])).toEqual([
      ['Usage', 'usage'],
      ['Credit', 'discount'],
      ['Credit', 'credit'],
      ['Tax', null],
    ]);

    const untyped = [
      'vendor,invoice_number,invoice_date,billing_period_start,billing_period_end,currency,invoice_total,line_number,charge_category,line_amount',
      'Cursor,C-9,2026-11-01,2026-10-01,2026-10-31,USD,10.00,1,Usage,10.00',
    ].join('\n');
    const u = await parse('generic_invoice_csv', 'untyped.csv', bytes(untyped));
    expect(u.invoices![0].lines[0].charge_type).toBeNull();
  });

  it('rejects an invoice whose lines do not add up to its total', async () => {
    const csv = [
      'vendor,invoice_number,invoice_date,billing_period_start,billing_period_end,currency,invoice_total,line_number,charge_category,line_amount',
      'Cursor,C-1,2026-11-01,2026-10-01,2026-10-31,USD,100.00,1,Purchase,60.00',
      'Cursor,C-1,2026-11-01,2026-10-01,2026-10-31,USD,100.00,2,Usage,39.99',
    ].join('\n');
    const b = await parse('generic_invoice_csv', 'bad.csv', bytes(csv));
    expect(b.errors.map((e) => e.message)).toContain('invoice C-1: lines sum to 99.99 but the invoice total is 100.00');
  });

  it('rejects inconsistent invoice headers, repeated lines, positive credits and seat lines without a tool', async () => {
    const csv = [
      'vendor,invoice_number,invoice_date,billing_period_start,billing_period_end,currency,invoice_total,line_number,charge_category,charge_type,line_amount',
      'Cursor,C-2,2026-11-01,2026-10-01,2026-10-31,USD,10,1,Purchase,seat_fee,10',
      'Cursor,C-2,2026-11-01,2026-10-01,2026-10-31,EUR,10,1,Credit,credit,0',
      'Cursor,C-3,2026-11-01,2026-10-01,2026-10-31,USD,5,1,Credit,credit,5',
    ].join('\n');
    const msgs = (await parse('generic_invoice_csv', 'bad.csv', bytes(csv))).errors.map((e) => e.message);
    expect(msgs).toEqual(
      expect.arrayContaining([
        'invoice C-2 has different currency values on different rows',
        'invoice C-2 repeats line 1',
        'seat_fee lines need a tool and a quantity',
        'Credit lines must be zero or negative',
      ]),
    );
  });

  it('rejects a file with the wrong header and keeps the manifest for the audit trail', async () => {
    const b = await parse('generic_invoice_csv', 'wrong.csv', fixture('seat_inventory_2026-10.csv'));
    expect(b.errors[0].message).toMatch(/^header does not match generic_invoice.v1: missing required column\(s\) invoice_number/);
    expect(b.invoices).toBeUndefined();
    expect(b.manifest.byte_size).toBeGreaterThan(0);
  });
});

describe('Claude Team spend adapter', () => {
  it('skips the title row, keeps NULL apart from zero, and never treats spend as money', async () => {
    const b = await parse('claude_team_spend_csv', 'claude.csv', fixture('claude_team_spend_2026-10.csv'));
    expect(b.errors).toEqual([]);
    expect(b.warnings.map((w) => w.message)).toContain('skipped 1 row(s) above the header');
    expect(b.consumption).toHaveLength(5);
    const [alice, bob, carol, dave] = b.consumption!;
    expect(alice).toMatchObject({
      vendor: 'Anthropic', publisher: 'Anthropic', tool: 'claude_app', actor_email: 'alice@acme.test',
      input_tokens: '2000', output_tokens: '1000', consumed_quantity: '3000', consumed_unit: 'tokens',
      reported_cost: '4.10', reported_currency: 'USD', dedupe_key: '2026-10-03|alice@acme.test|claude-sonnet|Claude',
    });
    expect(bob.cache_read_tokens).toBeNull();
    expect(carol).toMatchObject({ input_tokens: '0', consumed_quantity: '0', cache_read_tokens: '0' });
    expect(dave).toMatchObject({ input_tokens: null, output_tokens: null, consumed_quantity: null, consumed_unit: null, reported_cost: null, reported_currency: null });
    expect(b.manifest).toMatchObject({ period_start: '2026-10-03', period_end: '2026-10-05' });
  });

  it('rejects duplicate user-day-model rows', async () => {
    const csv = 'date,user_email,model,input_tokens,output_tokens\n2026-10-01,a@b.co,m,1,1\n2026-10-01,A@b.co,m,2,2\n';
    const b = await parse('claude_team_spend_csv', 'dup.csv', bytes(csv));
    expect(b.errors.map((e) => e.message)).toEqual(['duplicate row for 2026-10-01|a@b.co|m|']);
  });
});

describe('ChatGPT workspace user adapter', () => {
  it('loads daily message counts as consumption with no money', async () => {
    const b = await parse('chatgpt_workspace_users_csv', 'chatgpt.csv', fixture('chatgpt_workspace_users_2026-10.csv'));
    expect(b.errors).toEqual([]);
    expect(b.consumption!.map((c) => [c.actor_email, c.messages, c.consumed_unit])).toEqual([
      ['alice@acme.test', '1', 'messages'],
      ['frank@acme.test', '1', 'messages'],
      ['gina@acme.test', '0', 'messages'],
    ]);
    expect(b.consumption![0]).toMatchObject({ vendor: 'OpenAI', tool: 'chatgpt', reported_cost: null, attrs: { department: 'Engineering', gpt_messages: '0' } });
    expect(b.consumption![0].attrs).not.toHaveProperty('project_messages');
  });

  it('rejects weekly exports because consumption is daily grain', async () => {
    const csv = 'cadence,period_start,period_end,email,messages\nweekly,2026-10-05,2026-10-11,a@b.co,40\n';
    const b = await parse('chatgpt_workspace_users_csv', 'weekly.csv', bytes(csv));
    expect(b.errors.map((e) => e.message)).toEqual(['only daily exports are supported: export with a daily cadence']);
  });
});

describe('seat inventory adapter', () => {
  it('reads seats from CSV with canonical vendor and tool names', async () => {
    const b = await parse('seat_inventory_csv', 'seats.csv', fixture('seat_inventory_2026-10.csv'));
    expect(b.errors).toEqual([]);
    expect(b.seats).toHaveLength(9);
    expect(b.seats![0]).toMatchObject({ vendor: 'Anthropic', tool: 'claude_app', plan_name: 'Team Standard', team: 'Engineering', effective_to: null });
    expect(b.seats![4]).toMatchObject({ email: 'erin@acme.test', effective_to: '2026-10-20' });
    expect(b.seats![5]).toMatchObject({ vendor: 'OpenAI', tool: 'chatgpt' });
  });

  it('reads the same layout from an .xlsx workbook, converting Excel serial dates', async () => {
    const b = await parse('seat_inventory_csv', 'seats.xlsx', fixture('seat_inventory_2026-10.xlsx'));
    expect(b.errors).toEqual([]);
    expect(b.manifest.media_type).toBe('application/vnd.openxmlformats-officedocument.spreadsheetml.sheet');
    expect(b.warnings.map((w) => w.message)).toContain('read sheet "Seats"');
    expect(b.seats).toEqual([
      expect.objectContaining({ email: 'alice@acme.test', name: 'Alice Example', tool: 'claude_app', effective_from: '2026-09-01', effective_to: null }),
      expect.objectContaining({ email: 'bob@acme.test', name: 'Bob & Co', effective_from: '2026-09-01', effective_to: '2026-10-20' }),
    ]);
  });

  it('rejects a seat removed before it was assigned', async () => {
    const csv = 'email,vendor,tool,assigned_on,removed_on\na@b.co,Cursor,Cursor,2026-10-10,2026-10-01\n';
    const b = await parse('seat_inventory_csv', 's.csv', bytes(csv));
    expect(b.errors.map((e) => e.message)).toEqual(['removed_on is before assigned_on']);
  });
});

describe('readXlsx', () => {
  it('returns raw cell text without float conversion', async () => {
    const sheet = await readXlsx(fixture('seat_inventory_2026-10.xlsx'));
    expect(sheet.rows[0].slice(0, 3)).toEqual(['email', 'name', 'team']);
    expect(sheet.rows[1][6]).toBe('46266');
  });

  it('refuses something that is not a workbook', async () => {
    const b = await parse('seat_inventory_csv', 'fake.xlsx', new Uint8Array([0x50, 0x4b, 0x03, 0x04, 0, 0, 0, 0]));
    expect(b.errors[0].message).toMatch(/not a valid .xlsx file/);
  });
});

describe('vocabulary', () => {
  it('maps vendor and tool spellings onto the names the ledger uses', () => {
    expect(canonicalVendor('Anthropic, PBC')).toBe('Anthropic');
    expect(canonicalVendor('OpenAI OpCo, LLC')).toBe('OpenAI');
    expect(canonicalVendor('Anysphere Inc.')).toBe('Cursor');
    expect(canonicalVendor('Some New Vendor')).toBe('Some New Vendor');
    expect(canonicalTool('Claude Team')).toBe('claude_app');
    expect(canonicalTool('ChatGPT Enterprise')).toBe('chatgpt');
    expect(canonicalTool('GitHub Copilot')).toBe('copilot');
  });

  it('gives the same sha256 for the same bytes, so a re-upload is detected', async () => {
    const a = await parse('seat_inventory_csv', 'a.csv', fixture('seat_inventory_2026-10.csv'));
    const b = await parse('seat_inventory_csv', 'renamed.csv', fixture('seat_inventory_2026-10.csv'));
    expect(a.manifest.sha256).toBe(b.manifest.sha256);
  });
});
