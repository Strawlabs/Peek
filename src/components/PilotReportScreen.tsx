import React, { useEffect, useState } from 'react';
import { useAppState } from '../context/StateContext';
import { supabase } from '../lib/supabase';
import { canAdminister } from '../lib/security';
import { ChevronDown, CircleCheck, CircleX, FileCheck2, Play, RefreshCw, Scale } from 'lucide-react';
import { formatDate, formatMoney, formatPct, formatPeriod, type Money } from '../lib/format';
import { BarList, EmptyState, InlineAlert, LoadingRows, Meter, Metric, PageHeader, Panel, ShareBar, StatusBadge, type BarRow } from './ui';
import { btn, fieldLabel, input, table } from './ui/styles';

// S3 pilot report. Every figure is computed in Postgres (build_pilot_report,
// pilot_conservation_check); this screen only displays the stored snapshot.

interface PilotReport {
  period: { start: string; end: string };
  run_id: string;
  calc_version: string;
  currency: string;
  totals: { invoice_total: Money; billed_cost: Money; effective_cost: Money; reconciled_to_invoices: boolean };
  by_vendor: { vendor: string; cost: Money }[];
  by_model_maker: { publisher: string; cost: Money }[];
  by_tool: { tool: string; cost: Money }[];
  by_team: { team: string; cost: Money }[];
  idle_seats: { tool: string; plan: string; email: string; team: string | null; seat_rate: Money | null; status: string }[];
  unassigned: { cost: Money; share: Money | null };
  coverage: {
    spend_with_usage_data: Money;
    spend_with_usage_data_share: Money | null;
    identities_seen: number;
    identities_matched: number;
    identity_match_share: Money | null;
    unmatched_identities: { vendor: string; subject: string }[];
  };
  unit_metric: null | {
    unit: string; count: Money; scope: string;
    marginal_cost: Money; fully_loaded_cost: Money; marginal_per_unit: Money; fully_loaded_per_unit: Money;
  };
  gate: { reconciled_to_the_cent: boolean; unassigned_share_at_most_20pct: boolean };
}
interface Snapshot { id: string; period_start: string; period_end: string; run_id: string; created_at: string; report: PilotReport }
interface Check { invariant: string; checked: number; pass: boolean; failures: Record<string, unknown>[] }

const INVARIANT_LABELS: Record<string, string> = {
  invoice_charges_sum_to_total: "Each invoice's charges add up to its total",
  assignments_sum_to_charge: "Each charge's assignments add up to the charge",
  run_covers_every_charge: 'The assignment run covers every charge in the period',
};


export const PilotReportScreen: React.FC = () => {
  const { currentOrganization, currentMemberRole } = useAppState();
  const orgId = currentOrganization.id;
  const canRun = canAdminister(currentMemberRole);

  const [start, setStart] = useState('2026-10-01');
  const [end, setEnd] = useState('2026-10-31');
  const [unitName, setUnitName] = useState('tickets resolved');
  const [unitCount, setUnitCount] = useState('400');
  const [unitTeam, setUnitTeam] = useState('');
  const [snapshots, setSnapshots] = useState<Snapshot[]>([]);
  const [selected, setSelected] = useState<string | null>(null);
  const [checks, setChecks] = useState<{ snapshotId: string; checks: Check[] } | null>(null);
  const [busy, setBusy] = useState(false);
  const [message, setMessage] = useState<string | null>(null);
  const [loaded, setLoaded] = useState(false);

  const [version, setVersion] = useState<{ n: number; selectId?: string }>({ n: 0 });

  useEffect(() => {
    let live = true;
    if (orgId) {
      void supabase.from('report_snapshot')
        .select('id, period_start, period_end, run_id, created_at, report')
        .eq('org_id', orgId).order('created_at', { ascending: false }).limit(20)
        .then(({ data, error }) => {
          if (!live) return;
          setLoaded(true);
          if (error) { setMessage(error.message); return; }
          const rows = (data ?? []) as Snapshot[];
          setSnapshots(rows);
          setSelected((cur) => version.selectId ?? (rows.some((r) => r.id === cur) ? cur : rows[0]?.id ?? null));
        });
    }
    return () => { live = false; };
  }, [orgId, version]);

  const snapshot = snapshots.find((s) => s.id === selected) ?? null;
  const report = snapshot?.report ?? null;

  // Conservation checks are recomputed live for the selected snapshot's period and run.
  useEffect(() => {
    let live = true;
    if (snapshot) {
      void supabase.rpc('pilot_conservation_check', {
        p_org_id: orgId, p_period_start: snapshot.period_start, p_period_end: snapshot.period_end, p_run_id: snapshot.run_id,
      }).then(({ data, error }) => {
        if (!live) return;
        if (error) setMessage(error.message);
        else setChecks({ snapshotId: snapshot.id, checks: (data as { checks: Check[] | null })?.checks ?? [] });
      });
    }
    return () => { live = false; };
  }, [orgId, snapshot]);
  const visibleChecks = checks && snapshot && checks.snapshotId === snapshot.id ? checks.checks : [];

  const runAndBuild = async () => {
    setBusy(true);
    setMessage(null);
    const run = await supabase.rpc('run_assignment_v0', { p_org_id: orgId, p_period_start: start, p_period_end: end });
    if (run.error) { setMessage(run.error.message); setBusy(false); return; }
    const built = await supabase.rpc('build_pilot_report', {
      p_org_id: orgId, p_period_start: start, p_period_end: end, p_run_id: run.data as string,
      p_unit_name: unitName || null, p_unit_count: unitCount ? Number(unitCount) : null, p_unit_team: unitTeam || null,
    });
    if (built.error) { setMessage(built.error.message); setBusy(false); return; }
    setVersion((v) => ({ n: v.n + 1, selectId: built.data as string }));
    setBusy(false);
  };

  const money = (v: Money | null | undefined) => formatMoney(v, report?.currency ?? 'USD');

  return (
    <div className="space-y-6">
      <PageHeader
        eyebrow="Pilot"
        title="Pilot report"
        description="Spend reconciled to invoices, then assigned to teams and tools. Every figure comes from a stored snapshot computed in the ledger."
        actions={snapshots.length > 0 && (
          <label className="flex items-center gap-2 text-label-md text-on-surface-variant">
            <span className="hidden sm:inline">Snapshot</span>
            <select value={selected ?? ''} onChange={(e) => setSelected(e.target.value)} className={`${input} w-auto max-w-[19rem] pr-8`}>
              {snapshots.map((s) => (
                <option key={s.id} value={s.id}>
                  {formatPeriod(s.period_start, s.period_end)} · built {formatDate(s.created_at, true)}
                </option>
              ))}
            </select>
          </label>
        )}
      />

      {message && <InlineAlert tone="negative" title="Something went wrong">{message}</InlineAlert>}

      {canRun && (
        <details open={loaded && !report} className="group rounded-xl border border-outline-variant bg-surface-container">
          <summary className="flex cursor-pointer list-none items-center justify-between gap-3 rounded-xl px-5 py-3.5 [&::-webkit-details-marker]:hidden">
            <span className="flex items-center gap-2.5">
              <Play aria-hidden className="size-4 text-primary" />
              <span className="text-headline-sm font-semibold text-on-surface">Build a snapshot</span>
              <span className="hidden text-body-sm text-on-surface-variant sm:inline">Run assignment v0 for a period and store the report</span>
            </span>
            <ChevronDown aria-hidden className="size-4 text-outline transition-transform group-open:rotate-180" />
          </summary>
          <div className="grid grid-cols-2 gap-3 border-t border-outline-variant px-5 py-4 md:grid-cols-6">
            <Field label="Period start"><input type="date" value={start} onChange={(e) => setStart(e.target.value)} className={input} /></Field>
            <Field label="Period end"><input type="date" value={end} onChange={(e) => setEnd(e.target.value)} className={input} /></Field>
            <Field label="Business unit"><input value={unitName} onChange={(e) => setUnitName(e.target.value)} className={input} /></Field>
            <Field label="Units in period"><input type="number" min="0" value={unitCount} onChange={(e) => setUnitCount(e.target.value)} className={`${input} num`} /></Field>
            <Field label="Team (blank = org)"><input value={unitTeam} onChange={(e) => setUnitTeam(e.target.value)} className={input} /></Field>
            <div className="flex items-end">
              <button onClick={runAndBuild} disabled={busy || !orgId} className={`${btn.primary} w-full`}>
                {busy ? <RefreshCw aria-hidden className="size-4 animate-spin" /> : <Play aria-hidden className="size-4" />}
                {busy ? 'Running…' : 'Run'}
              </button>
            </div>
          </div>
        </details>
      )}

      {!loaded ? (
        <Panel><LoadingRows rows={4} label="Loading report" /></Panel>
      ) : !report ? (
        <Panel>
          <EmptyState icon={FileCheck2} title="No report yet">
            {canRun ? 'Load the files on Import files, then build a snapshot for the period above.' : 'Ask an owner or admin to build one.'}
          </EmptyState>
        </Panel>
      ) : (
        <ReportBody report={report} snapshot={snapshot!} checks={visibleChecks} checksLoaded={!!checks && checks.snapshotId === snapshot?.id} money={money} />
      )}
    </div>
  );
};

/* ── Report body ─────────────────────────────────────────────── */

const ReportBody: React.FC<{
  report: PilotReport;
  snapshot: Snapshot;
  checks: Check[];
  checksLoaded: boolean;
  money: (v: Money | null | undefined) => string;
}> = ({ report, snapshot, checks, checksLoaded, money }) => {
  const reconciled = report.gate.reconciled_to_the_cent;
  const underGate = report.gate.unassigned_share_at_most_20pct;
  const gatePassed = reconciled && underGate;
  // Display-only: the gap between the two backend totals, rounded to the shown precision.
  const difference = Math.round((Number(report.totals.invoice_total) - Number(report.totals.billed_cost)) * 10000) / 10000;
  const unassignedShare = Number(report.unassigned.share ?? 0);
  const headroomPts = (GATE - unassignedShare) * 100;
  const checksPassed = checks.filter((c) => c.pass).length;
  const idle = report.idle_seats.filter((s) => s.status === 'idle').length;
  const rows = (list: [string, Money][]): BarRow[] =>
    list.map(([name, v]) => ({ name, value: Number(v), display: money(v), tone: name === 'Unassigned' ? 'warning' : name === 'Not stated' || name === 'unspecified' ? 'muted' : undefined }));

  return (
    <>
      {/* Hero: the reconciliation story */}
      <div className="grid grid-cols-1 gap-4 lg:grid-cols-3">
        <Panel
          className="lg:col-span-2"
          title="Reconciliation"
          description={`${formatPeriod(report.period.start, report.period.end)} · ${report.currency}`}
          actions={reconciled
            ? <StatusBadge tone="positive">Reconciled to the cent</StatusBadge>
            : <StatusBadge tone="negative">Does not match invoices</StatusBadge>}
        >
          <div className="grid grid-cols-1 items-end gap-x-6 gap-y-4 sm:grid-cols-3 xl:grid-cols-[1fr_auto_1fr_auto_1fr]">
            <Metric size="lg" label="Invoice total" value={money(report.totals.invoice_total)} detail="Authority for money" />
            <Equals ok={reconciled} />
            <Metric size="lg" label="Charges billed" value={money(report.totals.billed_cost)} detail="Sum of invoice lines" />
            <Equals ok={reconciled} minus />
            <Metric size="lg" label="Difference" value={money(difference)} tone={difference === 0 ? 'positive' : 'negative'} detail={difference === 0 ? 'Nothing unexplained' : 'Investigate before sharing'} />
          </div>

          <div className="mt-6 grid grid-cols-1 gap-6 border-t border-outline-variant pt-5 md:grid-cols-2">
            <div>
              <div className="flex items-baseline justify-between gap-3">
                <span className="text-label-md text-on-surface-variant">Unassigned share</span>
                <span className="num text-body-md font-semibold text-on-surface">{formatPct(report.unassigned.share)} <span className="font-normal text-on-surface-variant">· {money(report.unassigned.cost)}</span></span>
              </div>
              <div className="mt-3">
                <Meter
                  value={unassignedShare} threshold={GATE} scaleMax={Math.max(0.4, unassignedShare * 1.15)}
                  tone={underGate ? 'positive' : 'negative'} label="Unassigned share of spend" thresholdLabel="20% gate"
                />
              </div>
              <p className={`mt-1 text-body-sm ${underGate ? 'text-on-surface-variant' : 'text-negative'}`}>
                {underGate ? `${headroomPts.toFixed(1)} pts under the gate` : `${Math.abs(headroomPts).toFixed(1)} pts over the gate`}
              </p>
            </div>
            <div>
              <div className="flex items-baseline justify-between gap-3">
                <span className="text-label-md text-on-surface-variant">Spend with usage data</span>
                <span className="num text-body-md font-semibold text-on-surface">{formatPct(report.coverage.spend_with_usage_data_share)}</span>
              </div>
              <div className="mt-3">
                <Meter value={Number(report.coverage.spend_with_usage_data_share ?? 0)} label="Share of spend with usage data" />
              </div>
              <p className="mt-5 text-body-sm text-on-surface-variant">
                <span className="num font-medium text-on-surface">{report.coverage.identities_matched}/{report.coverage.identities_seen}</span> identities matched to people
                {report.coverage.unmatched_identities.length > 0 && <> · unmatched: {report.coverage.unmatched_identities.map((u) => u.subject).join(', ')}</>}
              </p>
            </div>
          </div>
        </Panel>

        <Panel
          title="Pilot gate"
          actions={gatePassed ? <StatusBadge tone="positive">Passed</StatusBadge> : <StatusBadge tone="negative">Not met</StatusBadge>}
        >
          <ul className="space-y-2.5">
            <GateRow ok={reconciled} label="Charges reconcile to invoices to the cent" />
            <GateRow ok={underGate} label="Unassigned share is at most 20%" />
          </ul>
          <div className="mt-5 border-t border-outline-variant pt-4">
            <div className="mb-2.5 flex items-baseline justify-between">
              <h3 className="text-label-md font-semibold text-on-surface">Conservation checks</h3>
              {checksLoaded && <span className="num text-label-sm text-on-surface-variant">{checksPassed}/{checks.length} pass · live</span>}
            </div>
            {!checksLoaded ? <LoadingRows rows={3} label="Running conservation checks" /> : (
              <ul className="space-y-2.5">
                {checks.map((c) => (
                  <GateRow key={c.invariant} ok={c.pass} label={INVARIANT_LABELS[c.invariant] ?? c.invariant}
                    detail={`${c.checked} checked${c.failures.length ? ` · ${c.failures.length} failing` : ''}`} />
                ))}
              </ul>
            )}
          </div>
        </Panel>
      </div>

      {/* Where the money went */}
      <div className="grid grid-cols-1 gap-4 lg:grid-cols-2">
        <Panel title="By vendor" description="Who issued the invoice">
          <ShareBar rows={rows(report.by_vendor.map((r) => [r.vendor, r.cost]))} label="Spend by vendor" />
        </Panel>
        <Panel title="By model maker" description="Who published the model">
          <ShareBar rows={rows(report.by_model_maker.map((r) => [r.publisher, r.cost]))} label="Spend by model maker" />
        </Panel>
        <Panel title="By team" description="Assigned through seats and usage">
          <BarList rows={rows(report.by_team.map((r) => [r.team, r.cost]))} label="Spend by team" />
        </Panel>
        <Panel title="By tool">
          <BarList rows={rows(report.by_tool.map((r) => [r.tool, r.cost]))} label="Spend by tool" />
        </Panel>
      </div>

      <div className="grid grid-cols-1 gap-4 lg:grid-cols-5">
        <Panel className="lg:col-span-2" title="Unit economics"
          description={report.unit_metric ? `${Number(report.unit_metric.count).toLocaleString()} ${report.unit_metric.unit} · scope: ${report.unit_metric.scope}` : undefined}>
          {report.unit_metric ? (
            <div className="grid grid-cols-2 gap-6">
              <Metric label="Marginal per unit" value={money(report.unit_metric.marginal_per_unit)} detail={`Usage charges ${money(report.unit_metric.marginal_cost)}`} />
              <Metric label="Fully loaded per unit" value={money(report.unit_metric.fully_loaded_per_unit)} detail={`All charges ${money(report.unit_metric.fully_loaded_cost)}`} />
            </div>
          ) : (
            <EmptyState compact icon={Scale} title="No business unit for this snapshot">Add one when building the next snapshot.</EmptyState>
          )}
        </Panel>

        <Panel className="lg:col-span-3" title="Idle seats"
          description={report.idle_seats.length ? `${idle} idle · ${report.idle_seats.length - idle} with no usage data` : undefined}>
          {report.idle_seats.length === 0 ? (
            <EmptyState compact icon={CircleCheck} title="No idle seats in this period" />
          ) : (
            <div className="-mx-5 overflow-x-auto px-5">
              <table className={`${table.root} min-w-[32rem]`}>
                <thead className={table.head}>
                  <tr><th className={`${table.th} text-left`}>Person</th><th className={`${table.th} text-left`}>Seat</th><th className={`${table.th} text-right`}>Seat rate</th><th className={`${table.th} text-right`}>Status</th></tr>
                </thead>
                <tbody>
                  {report.idle_seats.map((s) => (
                    <tr key={`${s.email}-${s.tool}`} className={table.row}>
                      <td className={table.td}>
                        <div className="text-on-surface">{s.email}</div>
                        <div className="text-label-sm text-on-surface-variant">{s.team ?? 'No team'}</div>
                      </td>
                      <td className={`${table.td} text-on-surface-variant`}>{s.tool} · {s.plan}</td>
                      <td className={`${table.td} num text-right text-on-surface`}>{money(s.seat_rate)}</td>
                      <td className={`${table.td} text-right`}>
                        {s.status === 'idle' ? <StatusBadge tone="warning">Idle</StatusBadge> : <StatusBadge tone="neutral">No usage data</StatusBadge>}
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          )}
        </Panel>
      </div>

      <Panel title="Evidence" description="Identifiers to trace any figure back to the ledger">
        <dl className="grid grid-cols-1 gap-x-6 gap-y-3 text-body-sm sm:grid-cols-2 lg:grid-cols-4">
          <Evidence label="Snapshot" value={snapshot.id} />
          <Evidence label="Assignment run" value={report.run_id} />
          <Evidence label="Calculation" value={report.calc_version} />
          <Evidence label="Built" value={formatDate(snapshot.created_at, true)} plain />
        </dl>
      </Panel>
    </>
  );
};

const GATE = 0.2;

const Field: React.FC<{ label: string; children: React.ReactNode }> = ({ label, children }) => (
  <label className="block">
    <span className={fieldLabel}>{label}</span>
    {children}
  </label>
);

const Equals: React.FC<{ ok: boolean; minus?: boolean }> = ({ ok, minus }) => (
  <div aria-hidden className={`hidden pb-8 text-headline-md font-light xl:block ${ok ? 'text-outline' : 'text-negative'}`}>
    {minus ? '−' : ok ? '=' : '≠'}
  </div>
);

const GateRow: React.FC<{ ok: boolean; label: string; detail?: string }> = ({ ok, label, detail }) => (
  <li className="flex items-start gap-2.5">
    {ok
      ? <CircleCheck aria-label="Pass" className="mt-0.5 size-4 shrink-0 text-positive" strokeWidth={2} />
      : <CircleX aria-label="Fail" className="mt-0.5 size-4 shrink-0 text-negative" strokeWidth={2} />}
    <div className="min-w-0">
      <div className="text-body-sm text-on-surface">{label}</div>
      {detail && <div className="num text-label-sm text-on-surface-variant">{detail}</div>}
    </div>
  </li>
);

const Evidence: React.FC<{ label: string; value: string; plain?: boolean }> = ({ label, value, plain }) => (
  <div className="min-w-0">
    <dt className="text-label-sm text-on-surface-variant">{label}</dt>
    <dd className={`truncate text-on-surface ${plain ? '' : 'font-mono text-label-md'}`} title={value}>{value}</dd>
  </div>
);
