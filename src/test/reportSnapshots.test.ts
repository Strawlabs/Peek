// @vitest-environment node
import { describe, expect, it, vi } from 'vitest';
import { PDFDocument } from 'pdf-lib';
import { pdfFileName, pdfModel, pdfSafe, renderPdf } from '../lib/finopsPdf';
import { snapshotIdFromSearch, snapshotIntegrity, snapshotLink, snapshotReport, type FinopsReport, type SnapshotView } from '../lib/finopsReport';
import {
  NO_APP_URL, NO_PROVIDER, buildLinkEmail, deliverLinks, periodText, reportUrl, resendSender, type ShareResult,
} from '../../supabase/functions/_shared/reportLink';

const ID = '3f2a9c1e-5b7d-4e8f-9a0b-1c2d3e4f5a6b';

const report: FinopsReport = {
  version: 'finops-v1', currency: 'USD', generated_at: '2026-12-01T10:00:00Z', alloc_epoch: 2,
  period: { from: '2026-11-01', to: '2026-11-30', days: 30, previous_from: '2026-10-01', previous_to: '2026-10-31', data_through: '2026-11-30' },
  summary: {
    reported_spend: 6.25, reported_usage: 6.25, reported_other: 0, previous_spend: 0, change: null,
    billed: { reconciled_total: 10, invoices: 1, reconciled: 1 }, seat_estimate: null,
    explained: 4, explained_share: 0.64, unexplained: 2.25, unexplained_keys: 1, unexplained_workspaces: 1,
  },
  trends: { daily: [], weekly: [], monthly: [{ month: '2026-11-01', spend: 6.25 }], run_rate: null },
  breakdowns: {
    model: [{ key: 'claude-test-model', label: 'claude-test-model', spend: 6.25, share: 1 }],
    person: [{ key: 'persons_total', label: 'People', spend: 4, share: 0.64 }, { key: null, label: 'Unattributed', spend: 2.25, share: 0.36 }],
  },
  tokens: { input: 0, output: 0, cache_read: 0, cache_write_5m: 0, cache_write_1h: 0, cache_write: 0, requests: 0 },
  models: [],
  coverage: { reported_usage: 6.25, not_allocated: 0, cells_not_allocated: 0, application: { attributed: 4, share: 0.64 },
    person: { attributed: 4, share: 0.64 }, overall: { attributed: 4, share: 0.64 }, unattributed_keys: [], unattributed_workspaces: [] },
  pricing: { reported_basis: [], models: [] },
  reconciliation: [{ invoice_id: 'inv-1', invoice_number: 'RS-11', vendor: 'Anthropic', period_start: '2026-11-01', period_end: '2026-11-30',
    total: 10, currency: 'USD', status: 'reconciled', variance: 3.75, variance_owner: null, revision: 1 }],
  months_without_invoice: [],
  freshness: { connectors: [], other_currencies: [], gaps: ['Seat fees are not in the API.'] },
  next_steps: [{ rule: 'agent_keys', amount: null }],
};

const view = (over: Partial<SnapshotView> = {}): SnapshotView => ({
  id: ID, period_start: '2026-11-01', period_end: '2026-11-30', created_at: '2026-12-01T10:00:00Z', created_by: null,
  alloc_epoch: 2, currency: 'USD', persons_total: 4, supersedes_id: null, superseded_by: null, report,
  core_hash: 'a'.repeat(64), core_hash_ok: true, person_hash: 'b'.repeat(64), person_hash_ok: true, persons_total_ok: true, erasures: 0,
  people: [{ person_id: 'p1', label: 'Pat Example', amount: 4 }],
  variance_owners: { 'inv-1': 'finance@rs.test' },
  ...over,
});

describe('reading a snapshot', () => {
  it('puts the variance owner back from its live reading, and only there', () => {
    expect(snapshotReport(view()).reconciliation[0].variance_owner).toBe('finance@rs.test');
    expect(snapshotReport(view({ variance_owners: {} })).reconciliation[0].variance_owner).toBeNull();
  });
  it('says whether the figures hold, and which part does not', () => {
    expect(snapshotIntegrity(view())).toEqual({ ok: true, text: 'Figures verified against their fingerprint (aaaaaaaaaaaa…).' });
    expect(snapshotIntegrity(view({ erasures: 1 })).text).toContain('One erasure has been applied to the person detail');
    expect(snapshotIntegrity(view({ core_hash_ok: false }))).toMatchObject({ ok: false, text: expect.stringContaining('Do not rely on this snapshot') });
    expect(snapshotIntegrity(view({ persons_total_ok: false }))).toMatchObject({ ok: false, text: expect.stringContaining('report figures are intact') });
  });
  it('builds and reads the ?report= link', () => {
    expect(snapshotLink('https://app.peek.test', '/', ID)).toBe(`https://app.peek.test/?report=${ID}`);
    expect(snapshotIdFromSearch(`?report=${ID.toUpperCase()}&x=1`)).toBe(ID);
    expect(snapshotIdFromSearch('?report=../../etc')).toBeNull();
    expect(snapshotIdFromSearch('')).toBeNull();
  });
});

describe('the PDF', () => {
  it('lays out the saved report: fingerprint, headline, aggregate person view, live person lines, owner', () => {
    const blocks = pdfModel(view(), 'Snapshot Org');
    const text = JSON.stringify(blocks);
    expect(blocks[0]).toEqual({ kind: 'title', text: 'AI FinOps report: November 2026' });
    expect(text).toContain(`Snapshot ${ID} · fingerprint ${'a'.repeat(64)}`);
    expect(text).toContain('Peek can explain $4.00 (64%) of your $6.25 November 2026 AI spend.');
    expect(blocks).toContainEqual({ kind: 'table', columns: ['Person', 'Spend', 'Share'], align: ['left', 'right', 'right'],
      rows: [['People', '$4.00', '64%'], ['Unattributed', '$2.25', '36%']] });
    expect(blocks).toContainEqual({ kind: 'table', columns: ['Person', 'Spend'], align: ['left', 'right'], rows: [['Pat Example', '$4.00']] });
    expect(text).toContain('$3.75 (finance@rs.test)');
    expect(text).not.toContain('Do not rely');
  });
  it('warns when the figures do not hold or a newer snapshot exists', () => {
    const blocks = pdfModel(view({ core_hash_ok: false, superseded_by: 'x' }), 'Snapshot Org');
    const warnings = blocks.filter((b) => b.kind === 'para' && b.tone === 'warning').map((b) => (b as { text: string }).text);
    expect(warnings).toEqual([expect.stringContaining('Do not rely on this snapshot'), expect.stringContaining('A newer snapshot of this period')]);
  });
  it('only uses characters the standard fonts can draw', () => {
    expect(pdfSafe('81% → 100% · café – “ok” 東京')).toBe('81% -> 100% · café – “ok” ??');
  });
  it('renders a readable PDF, onto more pages when it is long', async () => {
    const short = await renderPdf(pdfModel(view(), 'Snapshot Org'), 'AI FinOps report: November 2026');
    expect(new TextDecoder().decode(short.slice(0, 5))).toBe('%PDF-');
    const doc = await PDFDocument.load(short);
    expect(doc.getTitle()).toBe('AI FinOps report: November 2026');
    const many = view({ people: Array.from({ length: 25 }, (_, i) => ({ person_id: `p${i}`, label: `Person ${i} 東`, amount: 1 })),
      report: { ...report, models: Array.from({ length: 120 }, (_, i) => ({ model: `m${i}`, label: `model ${i}`, spend: 1, list_spend: 2, spend_with_list: 1,
        effective_rate: 0.5, input: 1, output: 1, cache_read: 0, cache_write: 0, cache_read_share: 0, output_share: 0.5 })) } });
    const long = await PDFDocument.load(await renderPdf(pdfModel(many, 'Snapshot Org'), 't'));
    expect(long.getPageCount()).toBeGreaterThan(doc.getPageCount());
  });
  it('names the file by period and snapshot', () => {
    expect(pdfFileName(view())).toBe('peek-finops-2026-11-01_2026-11-30-3f2a9c1e.pdf');
  });
});

const share: ShareResult = {
  org_name: 'Snapshot <Org>', snapshot_id: ID, period_start: '2026-11-01', period_end: '2026-11-30',
  deliveries: [{ id: 'd1', email: 'a@rs.test' }, { id: 'd2', email: 'b@rs.test' }],
};

describe('the emailed link', () => {
  it('links to the app address from the server setting, never anything else', () => {
    expect(reportUrl('https://app.peek.test/', ID)).toBe(`https://app.peek.test/?report=${ID}`);
    expect(reportUrl('http://localhost:5173', ID)).toBe(`http://localhost:5173/?report=${ID}`);
    expect(reportUrl('http://app.peek.test', ID)).toBeNull();
    expect(reportUrl('javascript:alert(1)', ID)).toBeNull();
    expect(reportUrl('https://app.peek.test', 'not-an-id')).toBeNull();
  });
  it('carries the org, the period and the link, no figures, and escapes the org name', () => {
    const e = buildLinkEmail(share, 'a@rs.test', `https://app.peek.test/?report=${ID}`);
    expect(e.subject).toBe('AI FinOps report for November 2026: Snapshot <Org>');
    expect(e.text).toContain(`Open it: https://app.peek.test/?report=${ID}`);
    expect(e.html).toContain('Snapshot &lt;Org&gt;');
    expect(e.html).not.toContain('<Org>');
    expect(`${e.text}${e.html}`).not.toMatch(/\$\d/);
    expect(periodText('2026-11-03', '2026-11-20')).toBe('2026-11-03 to 2026-11-20');
  });
  it('with no provider, records every delivery as not sent and says why', async () => {
    const mark = vi.fn(async () => undefined);
    const out = await deliverLinks(share, { appUrl: 'https://app.peek.test', send: null, mark });
    expect(out.map((o) => [o.status, o.reason])).toEqual([['not_sent', NO_PROVIDER], ['not_sent', NO_PROVIDER]]);
    expect(mark.mock.calls).toEqual([['d1', 'not_sent', NO_PROVIDER, null], ['d2', 'not_sent', NO_PROVIDER, null]]);
  });
  it('with no app address, sends nothing', async () => {
    const send = vi.fn();
    const out = await deliverLinks(share, { appUrl: undefined, send, mark: async () => undefined });
    expect(send).not.toHaveBeenCalled();
    expect(out.every((o) => o.reason === NO_APP_URL)).toBe(true);
  });
  it('sends through Resend, recording the message id or the failure', async () => {
    const fetchFn = vi.fn()
      .mockResolvedValueOnce(new Response(JSON.stringify({ id: 'msg_1' }), { status: 200 }))
      .mockResolvedValueOnce(new Response('{"message":"invalid key re_123"}', { status: 401 }));
    const mark = vi.fn(async () => undefined);
    const out = await deliverLinks(share, { appUrl: 'https://app.peek.test', send: resendSender('re_test', 'Peek <reports@peek.test>', fetchFn), mark });
    expect(out.map((o) => o.status)).toEqual(['sent', 'not_sent']);
    expect(mark.mock.calls).toEqual([['d1', 'sent', null, 'msg_1'], ['d2', 'not_sent', 'email provider returned 401', null]]);
    const [url, init] = fetchFn.mock.calls[0];
    expect(url).toBe('https://api.resend.com/emails');
    expect(JSON.parse(init.body)).toMatchObject({ from: 'Peek <reports@peek.test>', to: ['a@rs.test'] });
    const unreachable = await resendSender('k', 'f', vi.fn().mockRejectedValue(new Error('down')))(buildLinkEmail(share, 'x', 'https://a/'));
    expect(unreachable).toEqual({ ok: false, reason: 'email provider unreachable' });
  });
});
