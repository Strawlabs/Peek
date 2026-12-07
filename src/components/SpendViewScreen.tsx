import React, { useEffect, useMemo, useState } from 'react';
import { CalendarClock, History, Plus, ReceiptText, RefreshCw, Scale, Tags } from 'lucide-react';
import { useAppState } from '../context/StateContext';
import { supabase } from '../lib/supabase';
import { canAdminister } from '../lib/security';
import { formatDate, formatMoney } from '../lib/format';
import {
  CATEGORY_LABEL, CLASS_META, PRICE_BASIS_LABEL, byVendor, classTotals, freshnessParts, comparedVariance, monthBounds,
  reconciliationGroups, sourceLabel,
  type EvidenceClass, type ReconciliationRow, type SpendViewLine, type SpendViewSnapshot,
} from '../lib/spendView';
import { EmptyState, InlineAlert, PageHeader, Panel, StatusBadge } from './ui';
import { btn, fieldLabel, input, table } from './ui/styles';

// Spend overview: the month's AI spend from day one. Before a vendor's invoice
// arrives its usage is provisional (provider cost API) and its seats estimated
// (seat count x seat price); once the invoice is in, only billed charges show
// and the early figures are reconciled against it. The three kinds of figure
// are never added together. Everything is computed by build_spend_view().

interface SeatPrice {
  id: string; vendor_party_id: string; tool: string; plan_name: string; seat_type: string; unit_price: string | number;
  currency: string; basis: 'contract' | 'published_list'; source_note: string; effective_from: string; effective_to: string | null;
  retired_at: string | null; created_at: string;
}

const thisMonth = () => new Date().toISOString().slice(0, 7);
const money = (v: number | string | null | undefined, ccy: string | null | undefined) => (ccy ? formatMoney(v, ccy, 2) : '—');
const amountsText = (a: Record<string, number | string>) => {
  const e = Object.entries(a);
  return e.length === 0 ? '—' : e.map(([c, v]) => formatMoney(v, c, 2)).join(' + ');
};

export const SpendViewScreen: React.FC<{ setScreen: (screen: string) => void }> = ({ setScreen }) => {
  const { currentOrganization, currentMemberRole } = useAppState();
  const orgId = currentOrganization.id;
  const canRun = canAdminister(currentMemberRole);

  const [monthState, setMonthState] = useState<{ orgId: string; month: string } | null>(null);
  const month = monthState?.orgId === orgId ? monthState.month : null;
  const setMonth = (m: string) => setMonthState({ orgId, month: m });
  const [data, setData] = useState<{
    key: string; snapshots: SpendViewSnapshot[]; recs: ReconciliationRow[]; prices: SeatPrice[];
    vendors: Record<string, string>; error: string | null;
  } | null>(null);
  const [picked, setPicked] = useState<{ key: string; id: string } | null>(null);
  const [lineState, setLineState] = useState<{ id: string; lines: SpendViewLine[] } | null>(null);
  const [version, setVersion] = useState(0);

  // Default month: the latest month with reported cost or an invoice, else this month.
  useEffect(() => {
    let live = true;
    void Promise.all([
      supabase.from('cost_fact').select('cost_date').eq('org_id', orgId).order('cost_date', { ascending: false }).limit(1),
      supabase.from('invoice').select('billing_period_start').eq('org_id', orgId).order('billing_period_start', { ascending: false }).limit(1),
    ]).then(([c, i]) => {
      if (!live) return;
      const candidates = [c.data?.[0]?.cost_date, i.data?.[0]?.billing_period_start].filter(Boolean) as string[];
      setMonthState({ orgId, month: candidates.length ? candidates.sort().pop()!.slice(0, 7) : thisMonth() });
    });
    return () => { live = false; };
  }, [orgId]);

  const period = month ? monthBounds(month) : null;
  const key = period ? `${orgId}|${period.start}|${version}` : null;
  const busy = !!key && data?.key !== key;

  // Opening the page, changing the month or pressing Refresh rebuilds the view
  // (a new snapshot is written only when something changed), then reads it.
  useEffect(() => {
    if (!key || !period) return;
    let live = true;
    void (async () => {
      const built = canRun ? await supabase.rpc('build_spend_view', { p_org_id: orgId, p_month: period.start }) : null;
      const [s, r, p, v] = await Promise.all([
        supabase.from('spend_view_snapshot').select('id, period_start, period_end, calc_version, totals, notes, supersedes_id, created_at')
          .eq('org_id', orgId).eq('period_start', period.start).order('created_at', { ascending: false }).limit(50),
        supabase.from('spend_view_reconciliation').select('*').eq('org_id', orgId).eq('period_start', period.start).order('created_at', { ascending: false }),
        supabase.from('seat_price').select('*').eq('org_id', orgId).order('created_at', { ascending: false }),
        supabase.from('party').select('id, name').eq('org_id', orgId),
      ]);
      if (!live) return;
      setData({
        key,
        snapshots: (s.data ?? []) as SpendViewSnapshot[],
        recs: (r.data ?? []) as ReconciliationRow[],
        prices: (p.data ?? []) as SeatPrice[],
        vendors: Object.fromEntries(((v.data ?? []) as { id: string; name: string }[]).map((x) => [x.id, x.name])),
        error: built?.error?.message ?? s.error?.message ?? null,
      });
    })();
    return () => { live = false; };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [key, canRun]);

  const snapshots = useMemo(() => data?.snapshots ?? [], [data]);
  const recs = useMemo(() => data?.recs ?? [], [data]);
  const prices = data?.prices ?? [];
  const vendors = data?.vendors ?? {};
  const error = data?.error ?? null;
  const selected = picked && picked.key === data?.key && snapshots.some((x) => x.id === picked.id) ? picked.id : snapshots[0]?.id ?? null;
  const setSelected = (id: string) => data && setPicked({ key: data.key, id });

  useEffect(() => {
    if (!selected) return;
    let live = true;
    void supabase.from('spend_view_line').select('*').eq('org_id', orgId).eq('snapshot_id', selected).order('line_no')
      .then(({ data: rows }) => { if (live) setLineState({ id: selected, lines: (rows ?? []) as SpendViewLine[] }); });
    return () => { live = false; };
  }, [orgId, selected]);
  const lines = useMemo(() => (lineState && lineState.id === selected ? lineState.lines : []), [lineState, selected]);

  const snap = snapshots.find((x) => x.id === selected) ?? null;
  const isLatest = !!snap && snap.id === snapshots[0]?.id;
  const totals = useMemo(() => classTotals(lines), [lines]);
  const groups = useMemo(() => byVendor(lines), [lines]);
  const recGroups = useMemo(() => reconciliationGroups(recs), [recs]);
  const snapLabel = (id: string) => {
    const s = snapshots.find((x) => x.id === id);
    return s ? formatDate(s.created_at, true) : 'an earlier snapshot';
  };
  const notCounted = (snap?.notes ?? []).filter((n) => n.kind === 'reported_not_counted');

  return (
    <div className="space-y-6">
      <PageHeader
        eyebrow="Verify"
        title="Spend overview"
        description="This month's AI spend from day one. Until a vendor's invoice arrives, usage is provisional and seats are estimated; the invoice then replaces them and Peek shows the difference."
        actions={<>
          <label className="sr-only" htmlFor="sv-month">Month</label>
          <input id="sv-month" type="month" value={month ?? ''} onChange={(e) => e.target.value && setMonth(e.target.value)} className={`${input} w-44`} />
          {canRun && (
            <button type="button" onClick={() => setVersion((n) => n + 1)} disabled={busy || !period} className={btn.secondary}>
              <RefreshCw aria-hidden className={`size-4 ${busy ? 'animate-spin' : ''}`} />{busy ? 'Refreshing…' : 'Refresh'}
            </button>
          )}
        </>}
      />

      {error && <InlineAlert tone="negative" title="The view could not be refreshed">{error}</InlineAlert>}

      <div className="grid grid-cols-1 gap-4 md:grid-cols-3" aria-label="Totals by kind of figure">
        {(['billed', 'provisional', 'estimated'] as EvidenceClass[]).map((c) => (
          <Panel key={c} className="h-full">
            <div className="flex items-center justify-between gap-2">
              <span className="text-label-md text-on-surface-variant">{c === 'billed' ? 'Billed spend' : c === 'provisional' ? 'Provisional usage' : 'Estimated seats'}</span>
              <StatusBadge tone={CLASS_META[c].tone}>{CLASS_META[c].label}</StatusBadge>
            </div>
            <div className="num mt-1 text-[1.375rem] font-semibold leading-8 text-on-surface">{amountsText(totals[c].amounts)}</div>
            <p className="mt-1 text-body-sm text-on-surface-variant">
              {CLASS_META[c].short}
              {totals[c].unpriced > 0 && <> · {totals[c].unpriced} line{totals[c].unpriced > 1 ? 's' : ''} without a price</>}
            </p>
          </Panel>
        ))}
      </div>
      <p className="-mt-2 text-label-sm text-on-surface-variant">
        These are three different kinds of figure and are never added together. Only billed spend is actual spend.
      </p>

      {snap && (
        <p className="flex flex-wrap items-center gap-x-2 gap-y-1 text-body-sm text-on-surface-variant">
          <CalendarClock aria-hidden className="size-4" />
          <span>Snapshot of {formatDate(snap.created_at, true)} for {formatDate(snap.period_start)} – {formatDate(snap.period_end)}</span>
          {!isLatest && <StatusBadge tone="neutral">Earlier snapshot</StatusBadge>}
          {!isLatest && <button type="button" className="text-primary underline-offset-2 hover:underline" onClick={() => setSelected(snapshots[0].id)}>Show latest</button>}
        </p>
      )}

      {!snap && !busy && (
        <EmptyState icon={ReceiptText} title={canRun ? 'Nothing to show for this month yet' : 'No spend view for this month yet'}
          action={canRun ? <button type="button" className={btn.primary} onClick={() => setScreen('anthropic-connect')}>Connect Anthropic</button> : undefined}>
          Connect Anthropic or upload a seat list to see provisional and estimated spend before your invoice arrives.
        </EmptyState>
      )}

      {groups.map((g) => (
        <Panel key={g.vendorId} title={g.vendor}
          description={g.invoiced ? 'Invoice received: billed charges only' : 'No invoice for this month yet: early figures, not billed'}
          actions={<StatusBadge tone={g.invoiced ? 'positive' : 'warning'}>{g.invoiced ? 'Invoice-backed' : 'Awaiting invoice'}</StatusBadge>}>
          <div className="-mx-5 overflow-x-auto px-5">
            <table className={`${table.root} min-w-[46rem] [&_td:not(:last-child)]:pr-4 [&_th:not(:last-child)]:pr-4`}>
              <thead className={table.head}>
                <tr>
                  <th className={`${table.th} text-left`}>Kind</th>
                  <th className={`${table.th} text-left`}>What</th>
                  <th className={`${table.th} text-left`}>How it is calculated</th>
                  <th className={`${table.th} text-left`}>Source and freshness</th>
                  <th className={`${table.th} text-right`}>Amount</th>
                </tr>
              </thead>
              <tbody>
                {g.lines.map((l) => <LineRow key={l.line_no} l={l} />)}
              </tbody>
            </table>
          </div>
        </Panel>
      ))}

      {notCounted.length > 0 && (
        <InlineAlert tone="neutral" title="Reported but not counted">
          The cost API also reported {notCounted.map((n) => `${formatMoney(n.amount ?? 0, n.currency ?? 'USD', 2)} in ${n.rows} negative row${n.rows === 1 ? '' : 's'}`).join(', ')}.
          Negative amounts are not documented for this API, so they are kept as evidence and left out of provisional usage.
        </InlineAlert>
      )}

      {recGroups.length > 0 && (
        <Panel title="Early view against the invoice" description="When an invoice arrives, the last early view is compared with it. History is kept; nothing is overwritten."
          actions={<Scale aria-hidden className="size-4 text-outline" />}>
          <div className="space-y-5">
            {recGroups.map((rg) => {
              const net = comparedVariance(rg.rows);
              return (
                <div key={rg.key}>
                  <p className="mb-2 text-body-sm text-on-surface-variant">
                    <span className="font-medium text-on-surface">{vendors[rg.vendorId] ?? 'Vendor'}</span>: {rg.invoiceIds.length} invoice{rg.invoiceIds.length === 1 ? '' : 's'} compared with the early view of {snapLabel(rg.earlySnapshotId)}
                    {' '}· recorded {formatDate(rg.createdAt, true)}
                    {Object.keys(net).length > 0 && <> · net difference on compared lines {Object.entries(net).map(([c, v]) => signed(v, c)).join(', ')}</>}
                  </p>
                  <div className="-mx-5 overflow-x-auto px-5">
                    <table className={`${table.root} min-w-[40rem] [&_td:not(:last-child)]:pr-4 [&_th:not(:last-child)]:pr-4`}>
                      <thead className={table.head}>
                        <tr>
                          <th className={`${table.th} text-left`}>Category</th>
                          <th className={`${table.th} text-right`}>Early view</th>
                          <th className={`${table.th} text-right`}>Billed</th>
                          <th className={`${table.th} text-right`}>Difference</th>
                        </tr>
                      </thead>
                      <tbody>
                        {rg.rows.map((r) => (
                          <tr key={r.id} className={table.row}>
                            <td className={`${table.td} text-on-surface`}>{CATEGORY_LABEL[r.category] ?? r.category}</td>
                            <td className={`${table.td} num text-right`}>
                              {r.early_class
                                ? <span className="inline-flex items-center gap-2">{money(r.early_amount, r.currency)}<StatusBadge tone={CLASS_META[r.early_class].tone}>{CLASS_META[r.early_class].label}</StatusBadge></span>
                                : <span className="text-on-surface-variant">Not estimated</span>}
                              {!r.early_complete && <span className="block text-label-sm text-warning">Some lines had no price</span>}
                            </td>
                            <td className={`${table.td} num text-right text-on-surface`}>{money(r.billed_amount, r.currency)}</td>
                            <td className={`${table.td} num text-right`}>
                              {r.variance === null ? <span className="text-on-surface-variant">—</span> : (
                                <span className={Number(r.variance) === 0 ? 'text-on-surface-variant' : 'text-on-surface'}>
                                  {signed(Number(r.variance), r.currency ?? 'USD')}
                                  {r.variance_pct !== null && <span className="ml-1 text-label-sm text-on-surface-variant">({Number(r.variance_pct) > 0 ? '+' : ''}{Number(r.variance_pct).toFixed(1)}%)</span>}
                                </span>
                              )}
                            </td>
                          </tr>
                        ))}
                      </tbody>
                    </table>
                  </div>
                </div>
              );
            })}
          </div>
        </Panel>
      )}

      <div className="grid grid-cols-1 gap-4 lg:grid-cols-5">
        <SeatPrices className="lg:col-span-3" orgId={orgId} prices={prices} vendors={vendors} canEdit={canRun}
          defaultFrom={period?.start ?? ''} onChange={() => setVersion((n) => n + 1)} />

        <Panel className="lg:col-span-2" title="Snapshots this month" description="Each refresh that changes a figure is kept"
          actions={<History aria-hidden className="size-4 text-outline" />}>
          {snapshots.length === 0 ? <p className="text-body-sm text-on-surface-variant">None yet.</p> : (
            <ul className="divide-y divide-outline-variant">
              {snapshots.map((s, i) => (
                <li key={s.id}>
                  <button type="button" onClick={() => setSelected(s.id)} aria-current={s.id === selected}
                    className={`flex w-full items-start justify-between gap-3 rounded-md px-2 py-2.5 text-left text-body-sm hover:bg-surface-container-high ${s.id === selected ? 'bg-surface-container-high' : ''}`}>
                    <span>
                      <span className="block text-on-surface">{formatDate(s.created_at, true)}{i === 0 && <span className="ml-2 text-label-sm text-primary">Latest</span>}</span>
                      <span className="block text-label-sm text-on-surface-variant">
                        {(['billed', 'provisional', 'estimated'] as EvidenceClass[]).filter((c) => s.totals?.[c])
                          .map((c) => `${CLASS_META[c].label} ${amountsText(s.totals[c]!.amounts)}`).join(' · ') || 'Empty'}
                      </span>
                    </span>
                  </button>
                </li>
              ))}
            </ul>
          )}
        </Panel>
      </div>
    </div>
  );
};

const signed = (v: number, ccy: string) => `${v > 0 ? '+' : v < 0 ? '−' : ''}${formatMoney(Math.abs(v), ccy, 2)}`;

const LineRow: React.FC<{ l: SpendViewLine }> = ({ l }) => {
  const meta = CLASS_META[l.evidence_class];
  const what = [CATEGORY_LABEL[l.category] ?? l.category, l.tool, l.plan_name || null, l.seat_type || null].filter(Boolean).join(' · ');
  const ref = l.source_ref ?? {};
  const how: React.ReactNode = l.evidence_class === 'estimated' ? (
      <>
        {String(l.quantity)} seats × {l.unit_price !== null ? `${money(l.unit_price, l.currency)} / seat / month` : 'no price'}
        <span className="block text-label-sm text-on-surface-variant">
          {l.price_basis ? PRICE_BASIS_LABEL[l.price_basis] : 'Price missing'}{l.note ? ` · ${l.note}` : ''}
          {ref.count_basis ? ` · count: ${String(ref.count_basis)}` : ''}
        </span>
      </>
  ) : l.evidence_class === 'provisional' ? (
      <>
        Sum of reported cost, {String(ref.days ?? '?')} day{ref.days === 1 ? '' : 's'}
        <span className="block text-label-sm text-on-surface-variant">
          Post-discount, pre-credit{ref.list_amount ? ` · list ${money(ref.list_amount as string, l.currency)}` : ''}
          {Number(ref.partial_rows ?? 0) > 0 ? ` · ${String(ref.partial_rows)} rows still filling in` : ''}
        </span>
      </>
  ) : <>Invoice lines</>;
  return (
    <tr className={table.row}>
      <td className={`${table.td} align-top`}><StatusBadge tone={meta.tone} title={meta.long}>{meta.label}</StatusBadge></td>
      <td className={`${table.td} align-top text-on-surface`}>{what}</td>
      <td className={`${table.td} align-top text-on-surface`}>{how}</td>
      <td className={`${table.td} align-top`}>
        <span className="text-on-surface">{sourceLabel(l)}</span>
        <span className="block text-label-sm text-on-surface-variant">
          {freshnessParts(l, formatDate).join(' · ')}
        </span>
      </td>
      <td className={`${table.td} num align-top text-right font-medium text-on-surface`}>
        {l.amount === null ? <span className="text-on-surface-variant">Not priced</span> : money(l.amount, l.currency)}
      </td>
    </tr>
  );
};

const SeatPrices: React.FC<{
  orgId: string; prices: SeatPrice[]; vendors: Record<string, string>; canEdit: boolean; defaultFrom: string; className?: string;
  onChange: () => void;
}> = ({ orgId, prices, vendors, canEdit, defaultFrom, className, onChange }) => {
  const empty = { vendor: 'Anthropic', tool: 'claude_app', plan: '', seatType: '', price: '', currency: 'USD', basis: 'contract', note: '', from: '' };
  const [open, setOpen] = useState(false);
  const [f, setF] = useState(empty);
  const [err, setErr] = useState<string | null>(null);
  const [saving, setSaving] = useState(false);
  const set = (k: keyof typeof empty) => (e: React.ChangeEvent<HTMLInputElement | HTMLSelectElement>) => setF((x) => ({ ...x, [k]: e.target.value }));

  const save = async (e: React.FormEvent) => {
    e.preventDefault();
    setSaving(true); setErr(null);
    const { error } = await supabase.rpc('seat_price_add', {
      p_org_id: orgId, p_vendor: f.vendor, p_tool: f.tool, p_plan_name: f.plan, p_seat_type: f.seatType,
      p_unit_price: Number(f.price), p_currency: f.currency, p_basis: f.basis, p_source_note: f.note,
      p_effective_from: f.from || defaultFrom,
    });
    setSaving(false);
    if (error) { setErr(error.message); return; }
    setF(empty); setOpen(false); onChange();
  };
  const retire = async (id: string) => {
    const { error } = await supabase.rpc('seat_price_retire', { p_org_id: orgId, p_id: id });
    if (error) setErr(error.message); else onChange();
  };

  return (
    <Panel className={className} title="Seat prices" description="Used only to estimate seats before the invoice. Never billed spend."
      actions={canEdit && !open ? <button type="button" className={btn.secondary} onClick={() => setOpen(true)}><Plus aria-hidden className="size-4" />Add price</button> : <Tags aria-hidden className="size-4 text-outline" />}>
      {err && <InlineAlert tone="negative" className="mb-3">{err}</InlineAlert>}
      {open && (
        <form onSubmit={(e) => void save(e)} className="mb-4 grid grid-cols-2 gap-3 rounded-lg border border-outline-variant p-4 md:grid-cols-4" aria-label="Add a seat price">
          <label><span className={fieldLabel}>Vendor</span><input required value={f.vendor} onChange={set('vendor')} className={input} /></label>
          <label><span className={fieldLabel}>Tool</span><input required value={f.tool} onChange={set('tool')} pattern="[a-z0-9_]+" className={`${input} font-mono`} /></label>
          <label><span className={fieldLabel}>Plan (blank = any)</span><input value={f.plan} onChange={set('plan')} placeholder="e.g. Enterprise" className={input} /></label>
          <label><span className={fieldLabel}>Seat type (blank = any)</span><input value={f.seatType} onChange={set('seatType')} placeholder="e.g. premium" className={input} /></label>
          <label><span className={fieldLabel}>Price per seat per month</span><input required type="number" min="0" step="0.01" value={f.price} onChange={set('price')} className={input} /></label>
          <label><span className={fieldLabel}>Currency</span><input required value={f.currency} onChange={set('currency')} maxLength={3} className={`${input} uppercase`} /></label>
          <label><span className={fieldLabel}>Basis</span>
            <select value={f.basis} onChange={set('basis')} className={input}>
              <option value="contract">Contract price</option>
              <option value="published_list">Published list price</option>
            </select>
          </label>
          <label><span className={fieldLabel}>Effective from</span><input type="date" value={f.from || defaultFrom} onChange={set('from')} className={input} /></label>
          <label className="col-span-2 md:col-span-4"><span className={fieldLabel}>Where this price comes from</span>
            <input required value={f.note} onChange={set('note')} placeholder="e.g. Order form 2026-09, section 3 · or the vendor's pricing page and the date you read it" className={input} />
          </label>
          <div className="col-span-2 flex justify-end gap-2 md:col-span-4">
            <button type="button" className={btn.ghost} onClick={() => { setOpen(false); setErr(null); }}>Cancel</button>
            <button type="submit" className={btn.primary} disabled={saving}>{saving ? 'Saving…' : 'Save price'}</button>
          </div>
        </form>
      )}
      {prices.length === 0 ? (
        <p className="text-body-sm text-on-surface-variant">
          No seat prices yet. Without one, seats are counted but not priced until the first invoice, whose seat rate is then reused for later months.
        </p>
      ) : (
        <div className="-mx-5 overflow-x-auto px-5">
          <table className={`${table.root} min-w-[36rem] [&_td:not(:last-child)]:pr-4 [&_th:not(:last-child)]:pr-4`}>
            <thead className={table.head}>
              <tr>
                <th className={`${table.th} text-left`}>Seat</th>
                <th className={`${table.th} text-right`}>Price</th>
                <th className={`${table.th} text-left pl-4`}>Basis and source</th>
                <th className={`${table.th} text-right`}></th>
              </tr>
            </thead>
            <tbody>
              {prices.map((p) => (
                <tr key={p.id} className={`${table.row} ${p.retired_at ? 'opacity-60' : ''}`}>
                  <td className={`${table.td} text-on-surface`}>
                    {vendors[p.vendor_party_id] ?? 'Vendor'} · {p.tool}{p.plan_name ? ` · ${p.plan_name}` : ''}{p.seat_type ? ` · ${p.seat_type}` : ''}
                    <span className="block text-label-sm text-on-surface-variant">From {formatDate(p.effective_from)}{p.effective_to ? ` to ${formatDate(p.effective_to)}` : ''}</span>
                  </td>
                  <td className={`${table.td} num text-right`}>{formatMoney(p.unit_price, p.currency, 2)}</td>
                  <td className={`${table.td} pl-4`}>
                    {PRICE_BASIS_LABEL[p.basis]}
                    <span className="block text-label-sm text-on-surface-variant">{p.source_note}</span>
                  </td>
                  <td className={`${table.td} text-right`}>
                    {p.retired_at ? <StatusBadge tone="neutral">Retired</StatusBadge>
                      : canEdit ? <button type="button" className={`${btn.ghost} h-8`} onClick={() => void retire(p.id)}>Retire</button> : null}
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}
    </Panel>
  );
};
