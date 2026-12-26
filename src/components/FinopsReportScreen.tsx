import React, { useEffect, useMemo, useState } from 'react';
import { ArrowLeft, ArrowRight, CircleHelp, Download, FileBarChart2, Lightbulb, Link2, Mail, Save, ShieldAlert, ShieldCheck } from 'lucide-react';
import { useAppState } from '../context/StateContext';
import { supabase } from '../lib/supabase';
import { formatDate, formatMoney, formatPct } from '../lib/format';
import {
  DIMENSIONS, breakdownRows, defaultPeriod, headline, monthOptions, monthPeriod, pendingReallocation, periodLabel, rowLabel, snapshotIdFromSearch, snapshotIntegrity,
  shownSteps, snapshotLink, snapshotReport, stepText, type Dimension, type Reallocation, type FinopsReport, type SnapshotListItem, type SnapshotView, type Step,
} from '../lib/finopsReport';
import { BarList, EmptyState, InlineAlert, LoadingRows, Meter, Metric, PageHeader, Panel, Sparkline, StatusBadge, type Tone } from './ui';
import { btn, fieldLabel, input, table } from './ui/styles';
import { STATUS_BADGE, type ReconStatus } from '../lib/reconciliation';

// The AI FinOps report (Phase 1 W4.4, target architecture v3.2 P1 and
// v3.2.1 §4). Every figure comes from finops_report; this page lays it out.
// Members can read it. Spec: docs/architecture/finops-report.md.

const todayUtc = () => new Date().toISOString().slice(0, 10);
const num = (v: unknown) => Number(v ?? 0);
const tokens = (v: unknown) => num(v).toLocaleString();

/** Text with `code` spans, as stepText writes key names. */
const Code: React.FC<{ text: string }> = ({ text }) => (
  <>{text.split('`').map((part, i) => (i % 2 ? <code key={i} className="rounded bg-surface-container-high px-1 font-mono text-[0.9em]">{part}</code> : part))}</>
);

export const FinopsReportScreen: React.FC<{ setScreen: (s: string) => void }> = ({ setScreen }) => {
  const { currentOrganization, currentMemberRole } = useAppState();
  const orgId = currentOrganization.id;
  const canManage = currentMemberRole === 'owner' || currentMemberRole === 'admin';
  const today = todayUtc();
  const months = useMemo(() => monthOptions(today), [today]);
  const [period, setPeriod] = useState(() => defaultPeriod(today));
  const [custom, setCustom] = useState(false);
  const [report, setReport] = useState<FinopsReport | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [loading, setLoading] = useState(true);
  const [dim, setDim] = useState<Dimension>('model');

  // Saved snapshots (W4.5). ?report=<id> opens one; the live report stays a click away.
  const [snapshotId, setSnapshotId] = useState<string | null>(() => snapshotIdFromSearch(window.location.search));
  const [snap, setSnap] = useState<SnapshotView | null>(null);
  const [snapError, setSnapError] = useState<string | null>(null);
  const [snapshots, setSnapshots] = useState<SnapshotListItem[]>([]);
  const [listVersion, setListVersion] = useState(0);
  const [saving, setSaving] = useState(false);
  const [saveError, setSaveError] = useState<string | null>(null);

  // A binding change queues a re-allocation (an `allocate` task). While one
  // touches this period the figures are from the previous run: say so, poll,
  // and rebuild the report once it has finished.
  const [realloc, setRealloc] = useState<Reallocation | null>(null);
  const [rebuild, setRebuild] = useState(0);

  useEffect(() => {
    let live = true;
    if (!orgId || !period.from || !period.to || period.to < period.from) return;
    void (async () => {
      setLoading(true);
      const [{ data, error: e }, tasks] = await Promise.all([
        supabase.rpc('finops_report', { p_org_id: orgId, p_from: period.from, p_to: period.to }),
        supabase.from('ingest_task').select('window_start, window_end, status')
          .eq('org_id', orgId).eq('kind', 'allocate').in('status', ['queued', 'leased']),
      ]);
      if (!live) return;
      setLoading(false);
      setError(e ? e.message : null);
      setReport(e ? null : (data as FinopsReport));
      setRealloc(pendingReallocation((tasks.data ?? []) as Reallocation[], period.from, period.to));
    })();
    return () => { live = false; };
  }, [orgId, period.from, period.to, rebuild]);

  useEffect(() => {
    if (!realloc || !orgId) return;
    const h = setInterval(() => {
      void supabase.from('ingest_task').select('window_start, window_end, status')
        .eq('org_id', orgId).eq('kind', 'allocate').in('status', ['queued', 'leased'])
        .then(({ data, error: e }) => {
          if (!e && !pendingReallocation((data ?? []) as Reallocation[], period.from, period.to)) setRebuild((x) => x + 1);
        });
    }, 10_000);
    return () => clearInterval(h);
  }, [realloc, orgId, period.from, period.to]);

  useEffect(() => {
    let live = true;
    if (!orgId) return;
    void (async () => {
      const { data } = await supabase.rpc('finops_snapshots', { p_org_id: orgId });
      if (live) setSnapshots((data as SnapshotListItem[] | null) ?? []);
    })();
    return () => { live = false; };
  }, [orgId, listVersion]);

  useEffect(() => {
    let live = true;
    if (!orgId || !snapshotId) return;
    void (async () => {
      const { data, error: e } = await supabase.rpc('finops_snapshot', { p_org_id: orgId, p_snapshot_id: snapshotId });
      if (!live) return;
      setSnapError(e ? (e.code === 'P0002' || e.code === '42501'
        ? `This saved report is not in ${currentOrganization.name}. If it belongs to another of your organizations, switch to it and open the link again.`
        : e.message) : null);
      setSnap(e ? null : (data as SnapshotView));
    })();
    return () => { live = false; };
  }, [orgId, snapshotId, currentOrganization.name]);

  // The address bar follows the open snapshot, so the link can be copied from it.
  useEffect(() => {
    const url = new URL(window.location.href);
    if (snapshotId) url.searchParams.set('report', snapshotId); else url.searchParams.delete('report');
    window.history.replaceState(window.history.state, '', url.pathname + url.search + url.hash);
  }, [snapshotId]);

  const openSnapshot = (id: string | null) => { setSnap(null); setSnapError(null); setSnapshotId(id); };

  const save = async () => {
    setSaving(true);
    setSaveError(null);
    const { data, error: e } = await supabase.rpc('finops_snapshot_create', { p_org_id: orgId, p_from: period.from, p_to: period.to });
    setSaving(false);
    if (e) { setSaveError(e.message); return; }
    setListVersion((x) => x + 1);
    openSnapshot(data as string);
  };

  const viewing = snapshotId !== null;
  const r = viewing ? (snap ? snapshotReport(snap) : null) : report;
  const forPeriod = snapshots.filter((x) => x.period_start === period.from && x.period_end === period.to);

  return (
    <div className="space-y-6">
      <PageHeader eyebrow="Verify" title="AI FinOps report"
        description="What your AI usage cost, where it went, how much of it Peek can attribute to an owner, and what to do next. Figures come from the provider's reported cost; billed figures come from reconciled invoices."
        actions={viewing ? (
          <button type="button" className={btn.secondary} onClick={() => openSnapshot(null)}><ArrowLeft aria-hidden className="size-4" /> Live report</button>
        ) : (
          <div className="flex flex-wrap items-end gap-2">
            {!custom ? (
              <label>
                <span className="sr-only">Period</span>
                <select className={`${input} h-9 w-56`} value={months.find((m) => m.from === period.from && m.to === period.to)?.value ?? ''}
                  onChange={(e) => { const m = months.find((x) => x.value === e.target.value); if (m) setPeriod({ from: m.from, to: m.to }); }}>
                  {!months.some((m) => m.from === period.from && m.to === period.to) && <option value="">{periodLabel(period.from, period.to)}</option>}
                  {months.map((m) => <option key={m.value} value={m.value}>{m.label}</option>)}
                </select>
              </label>
            ) : (
              <>
                <label><span className={fieldLabel}>From</span><input type="date" className={`${input} h-9`} value={period.from} onChange={(e) => setPeriod({ ...period, from: e.target.value })} /></label>
                <label><span className={fieldLabel}>To</span><input type="date" className={`${input} h-9`} value={period.to} min={period.from} onChange={(e) => setPeriod({ ...period, to: e.target.value })} /></label>
              </>
            )}
            <button type="button" className={`${btn.ghost} h-9`} onClick={() => setCustom(!custom)}>{custom ? 'Pick a month' : 'Custom dates'}</button>
            {canManage && (
              <button type="button" className={btn.primary} disabled={saving || loading || !report || period.to < period.from} onClick={() => { void save(); }}>
                <Save aria-hidden className="size-4" /> {saving ? 'Saving…' : 'Save snapshot'}
              </button>
            )}
          </div>
        )} />

      {saveError && <InlineAlert tone="negative" title="Could not save the snapshot">{saveError}</InlineAlert>}
      {!viewing && snapshots.length > 0 && (
        <SavedList items={snapshots} forPeriod={forPeriod.length} onOpen={openSnapshot} />
      )}

      {viewing && snapError && <InlineAlert tone="negative" title="Could not open the saved report">{snapError}</InlineAlert>}
      {viewing && !snap && !snapError && <LoadingRows rows={6} label="Opening the saved report" />}
      {viewing && snap && (
        <SnapshotBar v={snap} orgName={currentOrganization.name} orgId={orgId} canManage={canManage} onOpen={openSnapshot} />
      )}

      {!viewing && period.to < period.from && <InlineAlert tone="warning">The end date is before the start date.</InlineAlert>}
      {!viewing && error && <InlineAlert tone="negative" title="Could not build the report">{error}</InlineAlert>}
      {!viewing && loading && !r && <LoadingRows rows={6} label="Building the report" />}

      {r && (
        <div className={`space-y-6 ${!viewing && loading ? 'opacity-60' : ''}`} aria-busy={!viewing && loading}>
          <section aria-label="Headline" className="rounded-xl border border-outline-variant bg-surface-container-low p-5">
            <p className="text-title-md text-on-surface">{headline(r, !viewing && !!realloc)}</p>
            <p className="mt-2 text-label-sm text-on-surface-variant">
              {periodLabel(r.period.from, r.period.to)} · {r.currency} · built {formatDate(r.generated_at, true)}
              {r.alloc_epoch ? ` · allocation epoch ${r.alloc_epoch}` : ' · no allocation run yet'}
            </p>
            {!viewing && realloc && (
              <p className="mt-3 text-body-sm text-on-surface" role="status">
                {realloc.status === 'leased' ? 'Re-allocating' : 'Re-allocation queued for'} {formatDate(realloc.window_start)} – {formatDate(realloc.window_end)} after
                a binding change. Explained spend updates here when it finishes, usually within a few minutes; save a snapshot after that to keep the new figures.
              </p>
            )}
          </section>

          <Summary r={r} setScreen={setScreen} />
          <NextSteps r={r} setScreen={setScreen} />
          <Trends r={r} />

          <Panel title="Breakdown" description="Reported spend by one dimension at a time. Application and person are separate views of the same spend: they are never added together.">
            <div className="mb-4 flex flex-wrap gap-1" role="tablist" aria-label="Dimension">
              {DIMENSIONS.map(([d, label]) => (
                <button key={d} type="button" role="tab" aria-selected={dim === d}
                  className={`h-8 rounded-full px-3 text-label-md ${dim === d ? 'bg-primary text-on-primary' : 'bg-surface-container-high text-on-surface-variant hover:text-on-surface'}`}
                  onClick={() => setDim(d)}>{label}</button>
              ))}
            </div>
            <Breakdown r={r} dim={dim} />
            {viewing && snap && dim === 'person' && <SnapshotPeople v={snap} />}
          </Panel>

          <div className="grid grid-cols-1 gap-6 xl:grid-cols-2">
            <Coverage r={r} setScreen={setScreen} reallocating={!viewing && !!realloc} />
            <TokenMix r={r} />
          </div>
          <Models r={r} />
          <div className="grid grid-cols-1 gap-6 xl:grid-cols-2">
            <PricingAndRecon r={r} setScreen={setScreen} />
            <Freshness r={r} />
          </div>
        </div>
      )}
      {!viewing && !loading && !error && !r && <EmptyState icon={FileBarChart2} title="No report">Pick a period.</EmptyState>}
    </div>
  );
};

// ---------------------------------------------------------------------------
// Saved snapshots
// ---------------------------------------------------------------------------
const SavedList: React.FC<{ items: SnapshotListItem[]; forPeriod: number; onOpen: (id: string) => void }> = ({ items, forPeriod, onOpen }) => (
  <details className="rounded-xl border border-outline-variant px-4 py-3">
    <summary className="cursor-pointer text-label-md text-on-surface">
      Saved snapshots ({items.length}){forPeriod ? ` · ${forPeriod} for this period` : ''}
    </summary>
    <table className={`${table.root} mt-2`}>
      <thead className={table.head}><tr>
        <th className={`${table.th} text-left`}>Period</th><th className={`${table.th} text-left`}>Saved</th>
        <th className={`${table.th} text-left`}>Epoch</th><th className={table.th}><span className="sr-only">Open</span></th>
      </tr></thead>
      <tbody>
        {items.map((x) => (
          <tr key={x.id} className={table.row}>
            <td className={table.td}>{periodLabel(x.period_start, x.period_end)}{x.superseded && <span className="ml-2"><StatusBadge tone="neutral">Superseded</StatusBadge></span>}</td>
            <td className={`${table.td} text-on-surface-variant`}>{formatDate(x.created_at, true)}</td>
            <td className={`${table.td} num text-on-surface-variant`}>{x.alloc_epoch ?? '—'}</td>
            <td className={`${table.td} text-right`}><button type="button" className={`${btn.ghost} h-8 px-2 text-label-md`} onClick={() => onOpen(x.id)}>Open <ArrowRight aria-hidden className="size-3.5" /></button></td>
          </tr>
        ))}
      </tbody>
    </table>
  </details>
);

const SnapshotBar: React.FC<{ v: SnapshotView; orgName: string; orgId: string; canManage: boolean; onOpen: (id: string) => void }> = ({ v, orgName, orgId, canManage, onOpen }) => {
  const integrity = snapshotIntegrity(v);
  const [busy, setBusy] = useState(false);
  const [pdfError, setPdfError] = useState<string | null>(null);
  const [copied, setCopied] = useState(false);
  const [sharing, setSharing] = useState(false);
  const link = snapshotLink(window.location.origin, window.location.pathname, v.id);

  const download = async () => {
    setBusy(true);
    setPdfError(null);
    try {
      const { pdfModel, renderPdf, pdfFileName } = await import('../lib/finopsPdf');
      const bytes = await renderPdf(pdfModel(v, orgName), `AI FinOps report: ${periodLabel(v.period_start, v.period_end)}`);
      const url = URL.createObjectURL(new Blob([bytes as Uint8Array<ArrayBuffer>], { type: 'application/pdf' }));
      const a = document.createElement('a');
      a.href = url;
      a.download = pdfFileName(v);
      a.click();
      setTimeout(() => URL.revokeObjectURL(url), 1000);
    } catch {
      setPdfError('Could not build the PDF.');
    } finally {
      setBusy(false);
    }
  };
  const copy = async () => {
    try { await navigator.clipboard.writeText(link); setCopied(true); setTimeout(() => setCopied(false), 2000); } catch { setCopied(false); }
  };

  return (
    <section aria-label="Saved snapshot" className="space-y-3 rounded-xl border border-primary/40 bg-primary/5 p-4">
      <div className="flex flex-wrap items-start justify-between gap-3">
        <div className="min-w-0">
          <p className="text-label-md text-on-surface">Saved snapshot · {periodLabel(v.period_start, v.period_end)}</p>
          <p className="text-label-sm text-on-surface-variant">
            Saved {formatDate(v.created_at, true)} · {v.alloc_epoch ? `allocation epoch ${v.alloc_epoch}` : 'no allocation run'} · these figures do not change
          </p>
        </div>
        <div className="flex flex-wrap gap-2">
          <button type="button" className={btn.secondary} disabled={busy} onClick={() => { void download(); }}><Download aria-hidden className="size-4" /> {busy ? 'Building…' : 'Download PDF'}</button>
          <button type="button" className={btn.secondary} onClick={() => { void copy(); }}><Link2 aria-hidden className="size-4" /> {copied ? 'Copied' : 'Copy link'}</button>
          {canManage && <button type="button" className={btn.secondary} aria-expanded={sharing} onClick={() => setSharing(!sharing)}><Mail aria-hidden className="size-4" /> Email link</button>}
        </div>
      </div>
      <p className={`flex items-start gap-1.5 text-body-sm ${integrity.ok ? 'text-on-surface-variant' : 'text-negative'}`}>
        {integrity.ok ? <ShieldCheck aria-hidden className="mt-0.5 size-4 shrink-0 text-positive" /> : <ShieldAlert aria-hidden className="mt-0.5 size-4 shrink-0" />}
        {integrity.text}
      </p>
      {v.superseded_by && (
        <InlineAlert tone="warning">
          A newer snapshot of this period was saved after this one. This one is kept as it was.{' '}
          <button type="button" className="underline underline-offset-2" onClick={() => onOpen(v.superseded_by!)}>Open the newer one</button>
        </InlineAlert>
      )}
      {pdfError && <InlineAlert tone="negative">{pdfError}</InlineAlert>}
      {sharing && <ShareLink orgId={orgId} snapshotId={v.id} link={link} onDone={() => setSharing(false)} />}
    </section>
  );
};

interface Candidate { user_id: string; email: string; role: string }
interface Outcome { id: string; email: string; status: 'sent' | 'not_sent'; reason: string | null }

const ShareLink: React.FC<{ orgId: string; snapshotId: string; link: string; onDone: () => void }> = ({ orgId, snapshotId, link, onDone }) => {
  const [people, setPeople] = useState<Candidate[] | null>(null);
  const [picked, setPicked] = useState<Set<string>>(new Set());
  const [error, setError] = useState<string | null>(null);
  const [sending, setSending] = useState(false);
  const [outcomes, setOutcomes] = useState<Outcome[] | null>(null);

  useEffect(() => {
    let live = true;
    void (async () => {
      const { data, error: e } = await supabase.rpc('report_share_candidates', { p_org_id: orgId });
      if (!live) return;
      setError(e ? e.message : null);
      setPeople((data as Candidate[] | null) ?? []);
    })();
    return () => { live = false; };
  }, [orgId]);

  const send = async () => {
    setSending(true);
    setError(null);
    const { data, error: e } = await supabase.functions.invoke('report-link-email', {
      body: { org_id: orgId, snapshot_id: snapshotId, recipient_user_ids: [...picked] },
    });
    setSending(false);
    if (e) {
      let msg = 'Could not share the report.';
      try { msg = ((await (e as { context?: Response }).context?.json()) as { error?: string })?.error ?? msg; } catch { /* keep the default */ }
      setError(msg);
      return;
    }
    setOutcomes((data as { deliveries: Outcome[] }).deliveries);
  };

  const toggle = (id: string) => setPicked((p) => { const n = new Set(p); if (n.has(id)) n.delete(id); else n.add(id); return n; });

  return (
    <div className="rounded-lg border border-outline-variant bg-surface p-3">
      <p className="text-label-md text-on-surface">Email a link to members of this organization</p>
      <p className="text-body-sm text-on-surface-variant">The email holds only the organization, the period and the link. Opening it needs sign-in as a member.</p>
      {error && <InlineAlert tone="negative" className="mt-2">{error}</InlineAlert>}
      {outcomes ? (
        <div className="mt-2 space-y-2">
          <ul className="space-y-1 text-body-sm">
            {outcomes.map((o) => (
              <li key={o.id} className="flex flex-wrap items-center gap-2">
                <StatusBadge tone={o.status === 'sent' ? 'positive' : 'warning'}>{o.status === 'sent' ? 'Sent' : 'Not sent'}</StatusBadge>
                <span>{o.email}</span>{o.reason && <span className="text-on-surface-variant">({o.reason})</span>}
              </li>
            ))}
          </ul>
          {outcomes.some((o) => o.status === 'not_sent') && (
            <p className="text-body-sm text-on-surface-variant">Not sent: copy the link instead and send it yourself: <code className="break-all font-mono text-[0.9em]">{link}</code></p>
          )}
          <button type="button" className={btn.ghost} onClick={onDone}>Done</button>
        </div>
      ) : people === null ? <LoadingRows rows={2} label="Loading members" /> : (
        <fieldset className="mt-2">
          <legend className="sr-only">Recipients</legend>
          <ul className="max-h-48 space-y-1 overflow-y-auto">
            {people.map((p) => (
              <li key={p.user_id}>
                <label className="flex items-center gap-2 text-body-sm">
                  <input type="checkbox" checked={picked.has(p.user_id)} onChange={() => toggle(p.user_id)} />
                  <span className="text-on-surface">{p.email}</span><span className="text-label-sm text-on-surface-variant">{p.role}</span>
                </label>
              </li>
            ))}
          </ul>
          <div className="mt-3 flex gap-2">
            <button type="button" className={btn.primary} disabled={sending || picked.size === 0 || picked.size > 50} onClick={() => { void send(); }}>
              {sending ? 'Sending…' : `Send to ${picked.size || ''} ${picked.size === 1 ? 'member' : 'members'}`.replace('  ', ' ')}
            </button>
            <button type="button" className={btn.ghost} onClick={onDone}>Cancel</button>
          </div>
        </fieldset>
      )}
    </div>
  );
};

const SnapshotPeople: React.FC<{ v: SnapshotView }> = ({ v }) => (
  <div className="mt-4 border-t border-outline-variant pt-3">
    <p className="mb-2 text-label-md text-on-surface-variant">Per-person detail ({formatMoney(v.persons_total, v.currency, 2)} in all)</p>
    {v.people.length === 0 ? <p className="text-body-sm text-on-surface-variant">No spend was attributed to a person.</p> : (
      <table className={table.root}>
        <tbody>
          {v.people.map((p, i) => (
            <tr key={p.person_id ?? `erased-${i}`} className={table.row}>
              <td className={`${table.td} ${p.person_id ? 'text-on-surface' : 'italic text-on-surface-variant'}`}>{p.label}</td>
              <td className={`${table.td} num text-right`}>{formatMoney(p.amount, v.currency, 2)}</td>
            </tr>
          ))}
        </tbody>
      </table>
    )}
  </div>
);

// ---------------------------------------------------------------------------
const Summary: React.FC<{ r: FinopsReport; setScreen: (s: string) => void }> = ({ r, setScreen }) => {
  const c = r.currency;
  const s = r.summary;
  const change = s.change === null ? null : num(s.change);
  const seat = s.seat_estimate?.amount;
  return (
    <section aria-label="Spend summary" className="grid grid-cols-1 gap-4 rounded-xl border border-outline-variant p-5 sm:grid-cols-2 xl:grid-cols-4">
      <Metric label="Reported spend" size="lg" value={formatMoney(s.reported_spend, c, 2)}
        spark={r.trends.daily.map((d) => num(d.spend))}
        detail={change === null ? 'No spend in the previous period' : `${change >= 0 ? '+' : ''}${formatPct(change)} vs ${periodLabel(r.period.previous_from, r.period.previous_to)} (${formatMoney(s.previous_spend, c, 2)})`} />
      <Metric label="Billed (reconciled invoices)" size="lg"
        value={s.billed.reconciled ? formatMoney(s.billed.reconciled_total, c, 2) : '—'}
        detail={s.billed.invoices === 0 ? 'No invoice for this period'
          : `${s.billed.reconciled} of ${s.billed.invoices} invoice${s.billed.invoices === 1 ? '' : 's'} reconciled`}
        tone={s.billed.invoices > s.billed.reconciled ? 'warning' : undefined} />
      <Metric label="Estimated seat cost" size="lg" value={seat !== null && seat !== undefined ? formatMoney(seat, c, 2) : '—'}
        detail={seat !== null && seat !== undefined ? 'Estimated: seat count × seat price, not invoice money'
          : <button type="button" className="underline underline-offset-2" onClick={() => setScreen('spend-view')}>Not computed: open Spend overview</button>} />
      <Metric label="Explained spend" size="lg" value={formatPct(s.explained_share, 0)}
        detail={`${formatMoney(s.explained, c, 2)} attributed to an application or a person`}
        tone={num(s.explained_share) >= 0.8 ? 'positive' : 'warning'} />
    </section>
  );
};

const NextSteps: React.FC<{ r: FinopsReport; setScreen: (s: string) => void }> = ({ r, setScreen }) => {
  const go: Partial<Record<Step['rule'], [string, string]>> = {
    bind_unbound: ['bindings', 'Key ownership'], split_shared_key: ['bindings', 'Key ownership'],
    add_contract_terms: ['reconciliation', 'Invoices and contract'], upload_invoice: ['pilot-import', 'Upload files'],
  };
  return (
    <Panel title="Next steps" description="Computed from the gaps above, each with the spend it would explain.">
      <ol className="space-y-3">
        {shownSteps(r).map((s, i) => {
          const t = stepText(s, r);
          const target = go[s.rule];
          return (
            <li key={i} className="flex flex-wrap items-start gap-3 rounded-lg border border-outline-variant p-3">
              <Lightbulb aria-hidden className="mt-0.5 size-4 shrink-0 text-primary" />
              <div className="min-w-0 flex-1">
                <p className="text-body-md text-on-surface"><Code text={t.title} /></p>
                {t.detail && <p className="mt-0.5 text-body-sm text-on-surface-variant">{t.detail}</p>}
              </div>
              {target && (
                <button type="button" className={`${btn.ghost} h-8 px-2 text-label-md`} onClick={() => setScreen(target[0])}>
                  {target[1]} <ArrowRight aria-hidden className="size-3.5" />
                </button>
              )}
            </li>
          );
        })}
      </ol>
    </Panel>
  );
};

const Trends: React.FC<{ r: FinopsReport }> = ({ r }) => {
  const c = r.currency;
  const rr = r.trends.run_rate;
  const daily = r.trends.daily;
  const max = Math.max(...daily.map((d) => num(d.spend)), 0);
  return (
    <Panel title="Trends" description="Daily reported spend in the period, and spend by month for the last twelve months.">
      <div className="grid grid-cols-1 gap-6 lg:grid-cols-3">
        <div className="lg:col-span-2">
          <p className="mb-2 text-label-md text-on-surface-variant">Daily spend</p>
          {max === 0 ? <p className="text-body-sm text-on-surface-variant">No spend reported in the period.</p> : (
            <div role="img" aria-label={`Daily spend, ${daily.length} days, highest ${formatMoney(max, c, 2)}`} className="flex h-32 items-end gap-px">
              {daily.map((d) => (
                <div key={d.day} title={`${formatDate(d.day)}: ${formatMoney(d.spend, c, 2)}${d.tokens ? ` · ${tokens(d.tokens)} tokens` : ''}`}
                  className="flex-1 rounded-t-sm bg-primary/80 hover:bg-primary" style={{ height: `${Math.max((num(d.spend) / max) * 100, num(d.spend) ? 2 : 0)}%` }} />
              ))}
            </div>
          )}
          <div className="mt-1 flex justify-between text-label-sm text-on-surface-variant"><span>{formatDate(r.period.from)}</span><span>{formatDate(r.period.to)}</span></div>
        </div>
        <div className="space-y-4">
          {rr && (
            <div className="rounded-lg border border-outline-variant p-3">
              <p className="flex items-center gap-2 text-label-md text-on-surface-variant">Run-rate <StatusBadge tone="neutral">Projection</StatusBadge></p>
              <p className="num mt-1 text-title-lg font-semibold text-on-surface">{formatMoney(rr.projected, c, 2)}</p>
              <p className="text-body-sm text-on-surface-variant">
                {formatMoney(rr.spend_to_date, c, 2)} over {rr.days_of_data} of {rr.days_in_month} days, through {formatDate(rr.through)}, scaled to the month. Not a forecast.
              </p>
            </div>
          )}
          {r.trends.weekly.length > 1 && (
            <div>
              <p className="mb-2 text-label-md text-on-surface-variant">By week (Monday start, days in the period only)</p>
              <ul className="space-y-1 text-body-sm">
                {r.trends.weekly.map((w) => (
                  <li key={w.week} className="flex justify-between"><span className="text-on-surface-variant">Week of {formatDate(w.week)}</span><span className="num text-on-surface">{formatMoney(w.spend, c, 2)}</span></li>
                ))}
              </ul>
            </div>
          )}
          <div>
            <p className="mb-2 flex items-center justify-between text-label-md text-on-surface-variant">By month
              {r.trends.monthly.length > 1 && <Sparkline values={r.trends.monthly.map((m) => num(m.spend))} label="Monthly spend" />}
            </p>
            <ul className="max-h-48 space-y-1 overflow-y-auto text-body-sm">
              {[...r.trends.monthly].reverse().map((m) => (
                <li key={m.month} className="flex justify-between"><span className="text-on-surface-variant">{periodLabel(m.month, monthPeriod(Number(m.month.slice(0, 4)), Number(m.month.slice(5, 7))).to)}</span><span className="num text-on-surface">{formatMoney(m.spend, c, 2)}</span></li>
              ))}
            </ul>
          </div>
        </div>
      </div>
    </Panel>
  );
};

const Breakdown: React.FC<{ r: FinopsReport; dim: Dimension }> = ({ r, dim }) => {
  const rows = breakdownRows(r, dim);
  const c = r.currency;
  if (rows.length === 0) {
    return <p className="text-body-sm text-on-surface-variant">{dim === 'application' || dim === 'person'
      ? 'Nothing allocated in this period yet. Allocation runs after each sync.' : 'Nothing reported for this dimension.'}</p>;
  }
  return (
    <>
      <BarList label={`Spend by ${dim.replace('_', ' ')}`} rows={rows.slice(0, 12).map((x) => ({
        name: rowLabel(dim, x), value: num(x.spend), display: formatMoney(x.spend, c, 2),
        tone: x.label === 'Unattributed' || x.key === null ? 'muted' : undefined,
      }))} />
      {rows.length > 12 && <p className="mt-3 text-label-sm text-on-surface-variant">{rows.length - 12} more not shown.</p>}
      {(dim === 'application' || dim === 'person') && (
        <p className="mt-3 text-label-sm text-on-surface-variant">Shares are of usage spend that is allocated; spend not allocated yet is left out of this view.</p>
      )}
    </>
  );
};

const Coverage: React.FC<{ r: FinopsReport; setScreen: (s: string) => void; reallocating: boolean }> = ({ r, setScreen, reallocating }) => {
  const c = r.currency;
  const cov = r.coverage;
  const line = (label: string, v: { attributed: unknown; share: unknown }, tone: Tone) => (
    <div>
      <div className="mb-1 flex justify-between text-body-sm"><span className="text-on-surface">{label}</span>
        <span className="num text-on-surface">{formatMoney(v.attributed as number, c, 2)} · {formatPct(v.share as number, 0)}</span></div>
      <Meter value={num(v.share)} label={`${label} coverage`} tone={tone} />
    </div>
  );
  const items = [...cov.unattributed_keys.map((k) => ({ ...k, kind: 'Key' })), ...cov.unattributed_workspaces.map((w) => ({ ...w, kind: 'Workspace' }))]
    .sort((a, b) => num(b.amount) - num(a.amount)).slice(0, 8);
  return (
    <Panel title="Attribution coverage" description="Share of reported usage spend attributed in each dimension. The overall figure counts each cell once.">
      <div className="space-y-4">
        {line('Applications', cov.application, 'accent')}
        {line('People', cov.person, 'accent')}
        {line('Overall (explained)', cov.overall, num(cov.overall.share) >= 0.8 ? 'positive' : 'warning')}
        {num(cov.not_allocated) > 0 && (
          <InlineAlert tone="warning">{formatMoney(cov.not_allocated, c, 2)} is not allocated yet (new or revised since the last allocation run). It counts as not explained until the next sync allocates it.</InlineAlert>
        )}
        {items.length > 0 && (
          <div>
            <p className="mb-2 text-label-md text-on-surface-variant">Not attributed: top keys and workspaces</p>
            <table className={table.root}>
              <tbody>
                {items.map((x) => (
                  <tr key={`${x.kind}:${'principal_id' in x ? x.principal_id : x.scope_id}`} className={table.row}>
                    <td className={table.td}><span className="text-label-sm text-on-surface-variant">{x.kind}</span> <span className="text-on-surface">{x.label}</span>
                      {x.bound_from && <span className="block text-label-sm text-on-surface-variant">Bound from {formatDate(x.bound_from)}: {reallocating ? 'being re-allocated' : 'earlier days stay unattributed'}</span>}</td>
                    <td className={`${table.td} num text-right`}>{formatMoney(x.amount, c, 2)}</td>
                    <td className={`${table.td} num text-right text-on-surface-variant`}>{formatPct(x.share, 0)}</td>
                  </tr>
                ))}
              </tbody>
            </table>
            <button type="button" className={`${btn.ghost} mt-2 h-8 px-2 text-label-md`} onClick={() => setScreen('bindings')}>Bind keys and workspaces <ArrowRight aria-hidden className="size-3.5" /></button>
          </div>
        )}
      </div>
    </Panel>
  );
};

const TokenMix: React.FC<{ r: FinopsReport }> = ({ r }) => {
  const t = r.tokens;
  const rows: Array<[string, unknown]> = [['Input (uncached)', t.input], ['Output', t.output], ['Cache read', t.cache_read],
    ['Cache write (5 min)', t.cache_write_5m], ['Cache write (1 hour)', t.cache_write_1h]];
  const other = num(t.cache_write) - num(t.cache_write_5m) - num(t.cache_write_1h);
  if (other > 0) rows.push(['Cache write (duration not reported)', other]);
  return (
    <Panel title="Token categories" description={`${tokens(t.requests)} requests in the period.`}>
      {rows.every(([, v]) => num(v) === 0) ? <p className="text-body-sm text-on-surface-variant">No token usage reported.</p> : (
        <BarList label="Tokens by category" rows={rows.map(([name, v]) => ({ name, value: num(v), display: tokens(v) }))} />
      )}
    </Panel>
  );
};

const Models: React.FC<{ r: FinopsReport }> = ({ r }) => {
  const c = r.currency;
  if (r.models.length === 0) return null;
  return (
    <Panel title="Model mix and efficiency" description="Spend per model, how much input came from cache, the output share, and the rate you pay against the provider's list price (reported ÷ list, on the rows that report both).">
      <div className="-mx-5 overflow-x-auto px-5">
        <table className={`${table.root} min-w-[44rem]`}>
          <thead className={table.head}><tr>
            <th className={`${table.th} text-left`}>Model</th><th className={`${table.th} text-right`}>Spend</th>
            <th className={`${table.th} text-right`}>List</th><th className={`${table.th} text-right`}>Effective rate</th>
            <th className={`${table.th} text-right`}>Cache-read share</th><th className={`${table.th} text-right`}>Output share</th>
          </tr></thead>
          <tbody>
            {r.models.map((m) => (
              <tr key={m.model} className={table.row}>
                <td className={`${table.td} text-on-surface`}>{m.label}</td>
                <td className={`${table.td} num text-right`}>{formatMoney(m.spend, c, 2)}</td>
                <td className={`${table.td} num text-right text-on-surface-variant`}>{m.list_spend === null ? '—' : formatMoney(m.list_spend, c, 2)}</td>
                <td className={`${table.td} num text-right`} title={m.effective_rate === null ? 'No list amount reported' : undefined}>
                  {m.effective_rate === null ? '—' : `${formatPct(m.effective_rate, 1)} of list`}</td>
                <td className={`${table.td} num text-right`}>{formatPct(m.cache_read_share, 1)}</td>
                <td className={`${table.td} num text-right`}>{formatPct(m.output_share, 1)}</td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>
    </Panel>
  );
};

const BASIS: Record<string, string> = { contracted: 'Contracted (your rates)', list: 'List price', unknown: 'Unknown' };

const PricingAndRecon: React.FC<{ r: FinopsReport; setScreen: (s: string) => void }> = ({ r, setScreen }) => {
  const c = r.currency;
  const unpriced = r.pricing.models.filter((m) => !m.priced);
  return (
    <Panel title="Pricing and reconciliation" description="Whether Peek's price book covers the models used, the basis the provider reports cost on, and each invoice's status.">
      <div className="space-y-4 text-body-sm">
        <div>
          <p className="text-label-md text-on-surface-variant">Price book</p>
          {r.pricing.models.length === 0 ? <p className="text-on-surface-variant">No models used.</p>
            : unpriced.length === 0 ? <p className="text-on-surface">Every model used is priced.</p>
            : <p className="text-warning">No price-book entry for {unpriced.map((m) => m.model).join(', ')}. Reported cost is unaffected; list-price comparisons use the provider's own list amount.</p>}
        </div>
        <div>
          <p className="text-label-md text-on-surface-variant">Reported basis</p>
          <ul>{r.pricing.reported_basis.map((b) => <li key={b.basis} className="flex justify-between"><span>{BASIS[b.basis] ?? b.basis}</span><span className="num">{formatMoney(b.spend, c, 2)}</span></li>)}</ul>
        </div>
        <div>
          <p className="text-label-md text-on-surface-variant">Invoices</p>
          {r.reconciliation.length === 0 ? <p className="text-on-surface-variant">No invoice overlaps this period.</p> : (
            <ul className="space-y-1">
              {r.reconciliation.map((i) => {
                const b = STATUS_BADGE[i.status as ReconStatus];
                return (
                  <li key={i.invoice_id} className="flex flex-wrap items-center justify-between gap-2">
                    <span>{i.vendor} {i.invoice_number} <span className="text-on-surface-variant">· {formatMoney(i.total, i.currency, 2)}</span></span>
                    <span className="flex items-center gap-2">
                      {i.variance !== null && <span className="num text-label-sm text-on-surface-variant">variance {formatMoney(i.variance, i.currency, 2)}{i.variance_owner ? `, owner ${i.variance_owner}` : ''}</span>}
                      {b ? <StatusBadge tone={b.tone}>{b.text}</StatusBadge> : i.status}
                    </span>
                  </li>
                );
              })}
            </ul>
          )}
          <button type="button" className={`${btn.ghost} mt-2 h-8 px-2 text-label-md`} onClick={() => setScreen('reconciliation')}>Invoices and contract <ArrowRight aria-hidden className="size-3.5" /></button>
        </div>
      </div>
    </Panel>
  );
};

const Freshness: React.FC<{ r: FinopsReport }> = ({ r }) => (
  <Panel title="Data freshness and limits" description="How current the data is, and what this report cannot see.">
    <div className="space-y-4 text-body-sm">
      {r.freshness.connectors.length === 0 ? <p className="text-on-surface-variant">No connector.</p> : r.freshness.connectors.map((k) => (
        <div key={k.connector_id} className="rounded-lg border border-outline-variant p-3">
          <p className="font-medium text-on-surface">{k.name}</p>
          <dl className="mt-1 grid grid-cols-2 gap-x-4 gap-y-1 text-label-sm">
            <dt className="text-on-surface-variant">Complete through</dt><dd>{formatDate(k.complete_through, true)}</dd>
            <dt className="text-on-surface-variant">Anthropic data as of</dt><dd>{formatDate(k.data_refreshed_at, true)}</dd>
            <dt className="text-on-surface-variant">Last sync</dt><dd>{formatDate(k.last_sync_at, true)}</dd>
          </dl>
          {k.limits.length > 0 && (
            <ul className="mt-2 space-y-0.5 text-label-sm text-on-surface-variant">
              {k.limits.map((l) => <li key={l.adapter}><CircleHelp aria-hidden className="mr-1 inline size-3" />{l.adapter.replace(/_/g, ' ')}: {l.note ?? l.status.replace(/_/g, ' ')}</li>)}
            </ul>
          )}
        </div>
      ))}
      {r.freshness.gaps.length > 0 && (
        <ul className="list-disc space-y-1 pl-5 text-on-surface-variant">{r.freshness.gaps.map((g) => <li key={g}>{g}</li>)}</ul>
      )}
    </div>
  </Panel>
);
