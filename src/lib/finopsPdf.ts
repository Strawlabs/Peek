// The PDF of a saved FinOps report snapshot (W4.5). Built in the browser
// from the snapshot as read (finops_snapshot), so the PDF says exactly what
// the saved report says, with its fingerprint. pdfModel lays the content out
// as plain blocks (tested); renderPdf draws them with pdf-lib, loaded only
// when someone downloads.
//
// The standard PDF fonts cover Windows-1252 only: other characters (for
// example CJK key names) print as "?". Embedding a Unicode font is a
// follow-up if a pilot needs it.
import { formatDate, formatMoney, formatPct } from './format';
import { DIMENSIONS, breakdownRows, headline, periodLabel, rowLabel, snapshotIntegrity, shownSteps, snapshotReport, stepText, type SnapshotView } from './finopsReport';

export type Block =
  | { kind: 'title'; text: string }
  | { kind: 'meta'; text: string }
  | { kind: 'heading'; text: string }
  | { kind: 'para'; text: string; tone?: 'muted' | 'warning' }
  | { kind: 'table'; columns: string[]; align: Array<'left' | 'right'>; rows: string[][] };

const n = (v: unknown) => Number(v ?? 0);

/** The report as blocks, in reading order. */
export function pdfModel(v: SnapshotView, orgName: string): Block[] {
  const r = snapshotReport(v);
  const c = r.currency;
  const m = (x: unknown) => formatMoney(x as number, c, 2);
  const s = r.summary;
  const out: Block[] = [];
  const integrity = snapshotIntegrity(v);

  out.push({ kind: 'title', text: `AI FinOps report: ${periodLabel(r.period.from, r.period.to)}` });
  out.push({ kind: 'meta', text: `${orgName} · ${c} · saved ${formatDate(v.created_at, true)} · ${r.alloc_epoch ? `allocation epoch ${r.alloc_epoch}` : 'no allocation run'}` });
  out.push({ kind: 'meta', text: `Snapshot ${v.id} · fingerprint ${v.core_hash}` });
  if (!integrity.ok) out.push({ kind: 'para', text: integrity.text, tone: 'warning' });
  if (v.superseded_by) out.push({ kind: 'para', text: 'A newer snapshot of this period has been saved since. This one is kept as it was.', tone: 'warning' });
  out.push({ kind: 'para', text: headline(r) });

  out.push({ kind: 'heading', text: 'Summary' });
  const change = s.change === null ? 'no spend in the previous period' : `${n(s.change) >= 0 ? '+' : ''}${formatPct(s.change)} vs ${periodLabel(r.period.previous_from, r.period.previous_to)} (${m(s.previous_spend)})`;
  out.push({ kind: 'table', columns: ['', ''], align: ['left', 'right'], rows: [
    ['Reported spend', m(s.reported_spend)],
    ['  of which usage', m(s.reported_usage)],
    ['  of which other charges', m(s.reported_other)],
    ['Change', change],
    ['Billed (reconciled invoices)', s.billed.reconciled ? `${m(s.billed.reconciled_total)} (${s.billed.reconciled} of ${s.billed.invoices})` : s.billed.invoices ? `none of ${s.billed.invoices} reconciled` : 'no invoice'],
    ['Estimated seat cost', s.seat_estimate?.amount != null ? `${m(s.seat_estimate.amount)} (estimate)` : 'not computed'],
    ['Explained spend', `${m(s.explained)} (${formatPct(s.explained_share, 0)})`],
    ['Not attributed', m(s.unexplained)],
  ] });

  const steps = shownSteps(r);
  if (steps.length) {
    out.push({ kind: 'heading', text: 'Next steps' });
    steps.forEach((st, i) => {
      const t = stepText(st, r);
      const title = t.title.replace(/`/g, '');
      out.push({ kind: 'para', text: `${i + 1}. ${title}${t.detail ? `${/[.!?]$/.test(title) ? '' : '.'} ${t.detail}` : ''}` });
    });
  }

  if (r.trends.monthly.length) {
    out.push({ kind: 'heading', text: 'Monthly spend' });
    out.push({ kind: 'table', columns: ['Month', 'Spend'], align: ['left', 'right'],
      rows: r.trends.monthly.map((x) => [x.month.slice(0, 7), m(x.spend)]) });
    if (r.trends.run_rate) out.push({ kind: 'para', tone: 'muted',
      text: `Projection for ${r.trends.run_rate.month.slice(0, 7)}: ${m(r.trends.run_rate.projected)} at the current daily rate (${r.trends.run_rate.days_of_data} of ${r.trends.run_rate.days_in_month} days). A projection, not a forecast.` });
  }

  for (const [dim, label] of DIMENSIONS) {
    const rows = breakdownRows(r, dim);
    if (!rows.length) continue;
    out.push({ kind: 'heading', text: `Spend by ${/^[A-Z]{2}/.test(label) ? label : label.toLowerCase()}` });
    out.push({ kind: 'table', columns: [label, 'Spend', 'Share'], align: ['left', 'right', 'right'],
      rows: rows.slice(0, 15).map((x) => [rowLabel(dim, x), m(x.spend), formatPct(x.share, 0)]) });
    if (rows.length > 15) out.push({ kind: 'para', tone: 'muted', text: `${rows.length - 15} more rows in the app.` });
  }
  if (v.people.length) {
    out.push({ kind: 'heading', text: 'People (per-person detail)' });
    out.push({ kind: 'table', columns: ['Person', 'Spend'], align: ['left', 'right'], rows: v.people.slice(0, 25).map((p) => [p.label, m(p.amount)]) });
    if (v.people.length > 25) out.push({ kind: 'para', tone: 'muted', text: `${v.people.length - 25} more people in the app.` });
  }

  out.push({ kind: 'heading', text: 'Attribution coverage' });
  const cov = r.coverage;
  out.push({ kind: 'table', columns: ['', 'Attributed', 'Share'], align: ['left', 'right', 'right'], rows: [
    ['Applications', m(cov.application.attributed), formatPct(cov.application.share, 0)],
    ['People', m(cov.person.attributed), formatPct(cov.person.share, 0)],
    ['Overall (each cell once)', m(cov.overall.attributed), formatPct(cov.overall.share, 0)],
  ] });
  if (n(cov.not_allocated) > 0) out.push({ kind: 'para', tone: 'warning', text: `${m(cov.not_allocated)} was not allocated yet when this was saved.` });

  if (r.models.length) {
    out.push({ kind: 'heading', text: 'Model mix and efficiency' });
    out.push({ kind: 'table', columns: ['Model', 'Spend', 'Rate vs list', 'Cache read', 'Output'], align: ['left', 'right', 'right', 'right', 'right'],
      rows: r.models.map((x) => [x.label, m(x.spend), x.effective_rate === null ? '-' : formatPct(x.effective_rate, 1), formatPct(x.cache_read_share, 1), formatPct(x.output_share, 1)]) });
  }

  out.push({ kind: 'heading', text: 'Invoices' });
  if (r.reconciliation.length === 0) out.push({ kind: 'para', tone: 'muted', text: 'No invoice overlaps this period.' });
  else out.push({ kind: 'table', columns: ['Invoice', 'Total', 'Status', 'Variance'], align: ['left', 'right', 'left', 'right'],
    rows: r.reconciliation.map((i) => [`${i.vendor} ${i.invoice_number}`, formatMoney(i.total, i.currency, 2), i.status.replace(/_/g, ' '),
      i.variance === null ? '-' : `${formatMoney(i.variance, i.currency, 2)}${i.variance_owner ? ` (${i.variance_owner})` : ''}`]) });

  out.push({ kind: 'heading', text: 'Data freshness and limits' });
  for (const k of r.freshness.connectors) {
    out.push({ kind: 'para', text: `${k.name}: complete through ${formatDate(k.complete_through, true)}; last sync ${formatDate(k.last_sync_at, true)}.` });
  }
  for (const g of r.freshness.gaps) out.push({ kind: 'para', tone: 'muted', text: g });
  out.push({ kind: 'para', tone: 'muted', text: `Built ${formatDate(r.generated_at, true)} from the provider's reported cost. Explained spend counts each cell once across applications and people.` });
  return out;
}

const CP1252_EXTRA = new Set('€‚ƒ„…†‡ˆ‰Š‹ŒŽ‘’“”•–—˜™š›œžŸ');
const SUBSTITUTE: Record<string, string> = { '→': '->', '≈': '~', '×': 'x', '÷': '/', '≤': '<=', '≥': '>=', ' ': ' ' };

/** Text the standard PDF fonts can encode. */
export function pdfSafe(s: string): string {
  let out = '';
  for (const ch of s) {
    if (SUBSTITUTE[ch]) out += SUBSTITUTE[ch];
    else if (ch === '\n' || ch === '\t') out += ' ';
    else if ((ch >= ' ' && ch <= '~') || (ch >= '¡' && ch <= 'ÿ') || CP1252_EXTRA.has(ch)) out += ch;
    else out += '?';
  }
  return out;
}

/** Draw the blocks on A4 pages. Returns the PDF bytes. */
export async function renderPdf(blocks: Block[], title: string): Promise<Uint8Array> {
  const { PDFDocument, StandardFonts, rgb } = await import('pdf-lib');
  const doc = await PDFDocument.create();
  doc.setTitle(pdfSafe(title));
  doc.setProducer('Peek');
  doc.setCreator('Peek');
  const font = await doc.embedFont(StandardFonts.Helvetica);
  const bold = await doc.embedFont(StandardFonts.HelveticaBold);
  const W = 595.28, H = 841.89, M = 48, width = W - 2 * M;
  const ink = rgb(0.07, 0.07, 0.07), muted = rgb(0.38, 0.38, 0.38), warn = rgb(0.6, 0.33, 0), rule = rgb(0.82, 0.82, 0.82);
  let page = doc.addPage([W, H]);
  let y = H - M;

  const ensure = (h: number) => { if (y - h < M) { page = doc.addPage([W, H]); y = H - M; } };
  const wrap = (text: string, f: typeof font, size: number, max: number): string[] => {
    const lines: string[] = [];
    let line = '';
    for (const word of pdfSafe(text).split(' ')) {
      const next = line ? `${line} ${word}` : word;
      if (f.widthOfTextAtSize(next, size) <= max || !line) line = next;
      else { lines.push(line); line = word; }
    }
    if (line) lines.push(line);
    return lines.map((l) => {
      let t = l;
      while (t.length > 1 && f.widthOfTextAtSize(t, size) > max) t = t.slice(0, -2) + '…';
      return t;
    });
  };
  const text = (lines: string[], f: typeof font, size: number, color = ink, lead = 1.35) => {
    for (const l of lines) {
      ensure(size * lead);
      page.drawText(l, { x: M, y: y - size, size, font: f, color });
      y -= size * lead;
    }
  };

  for (const b of blocks) {
    if (b.kind === 'title') { text(wrap(b.text, bold, 18, width), bold, 18); y -= 4; }
    else if (b.kind === 'meta') text(wrap(b.text, font, 8, width), font, 8, muted);
    else if (b.kind === 'heading') { y -= 10; ensure(30); text(wrap(b.text, bold, 12, width), bold, 12); y -= 2; }
    else if (b.kind === 'para') { text(wrap(b.text, font, 10, width), font, 10, b.tone === 'warning' ? warn : b.tone === 'muted' ? muted : ink); y -= 3; }
    else {
      const k = b.columns.length;
      const first = k === 1 ? width : k === 2 ? width * 0.55 : Math.max(width * 0.4, width - (k - 1) * 90);
      const colW = [first, ...Array(k - 1).fill((width - first) / Math.max(1, k - 1))];
      const size = 9, lead = size * 1.45;
      const drawRow = (cells: string[], f: typeof font, color = ink) => {
        ensure(lead);
        let x = M;
        cells.forEach((cell, i) => {
          const t = wrap(cell, f, size, colW[i] - 6)[0] ?? '';
          const w = f.widthOfTextAtSize(t, size);
          page.drawText(t, { x: b.align[i] === 'right' ? x + colW[i] - w : x, y: y - size, size, font: f, color });
          x += colW[i];
        });
        y -= lead;
      };
      if (b.columns.some((c) => c)) {
        drawRow(b.columns, bold, muted);
        page.drawLine({ start: { x: M, y: y + 3 }, end: { x: W - M, y: y + 3 }, thickness: 0.5, color: rule });
      }
      b.rows.forEach((row) => drawRow(row, font));
      y -= 4;
    }
  }

  const pages = doc.getPages();
  pages.forEach((p, i) => {
    p.drawText(pdfSafe(`${title} · page ${i + 1} of ${pages.length}`), { x: M, y: M / 2, size: 7, font, color: muted });
  });
  return doc.save();
}

/** File name for the download: peek-finops-2026-11-01_2026-11-30-<id8>.pdf */
export function pdfFileName(v: Pick<SnapshotView, 'id' | 'period_start' | 'period_end'>): string {
  return `peek-finops-${v.period_start}_${v.period_end}-${v.id.slice(0, 8)}.pdf`;
}
