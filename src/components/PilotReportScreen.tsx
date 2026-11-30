import React, { useEffect, useState } from 'react';
import { useAppState } from '../context/StateContext';
import { supabase } from '../lib/supabase';
import { canAdminister } from '../lib/security';

// S3 pilot report. Every figure is computed in Postgres (build_pilot_report,
// pilot_conservation_check); this screen only displays the stored snapshot.

type Money = number | string;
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

const pct = (v: Money | null | undefined) => (v === null || v === undefined ? '—' : `${(Number(v) * 100).toFixed(1)}%`);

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

  const [version, setVersion] = useState<{ n: number; selectId?: string }>({ n: 0 });

  useEffect(() => {
    let live = true;
    if (orgId) {
      void supabase.from('report_snapshot')
        .select('id, period_start, period_end, run_id, created_at, report')
        .eq('org_id', orgId).order('created_at', { ascending: false }).limit(20)
        .then(({ data, error }) => {
          if (!live) return;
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

  const money = (v: Money | null | undefined) =>
    v === null || v === undefined ? '—'
      : Number(v).toLocaleString(undefined, { style: 'currency', currency: report?.currency ?? 'USD', minimumFractionDigits: 2, maximumFractionDigits: 4 });

  return (
    <div className="space-y-6">
      <header className="mb-8 flex flex-col md:flex-row justify-between items-start md:items-end gap-4">
        <div>
          <nav className="flex items-center gap-2 text-body-sm text-on-surface-variant mb-2">
            <span>Pilot</span>
            <span className="material-symbols-outlined text-[14px]">chevron_right</span>
            <span className="text-primary font-bold">Report</span>
          </nav>
          <h2 className="font-headline-lg text-headline-lg text-on-surface">Pilot Report</h2>
          <p className="font-body-md text-body-md text-on-surface-variant mt-1">
            Spend reconciled to invoices, assigned to teams and tools, with every number from a stored snapshot.
          </p>
        </div>
        {snapshots.length > 0 && (
          <select
            value={selected ?? ''}
            onChange={(e) => setSelected(e.target.value)}
            className="bg-surface-container border border-outline-variant rounded-lg px-3 py-2 text-body-sm text-on-surface"
          >
            {snapshots.map((s) => (
              <option key={s.id} value={s.id}>
                {s.period_start} → {s.period_end} · {new Date(s.created_at).toLocaleString()}
              </option>
            ))}
          </select>
        )}
      </header>

      {canRun && (
        <section className="glass-card rounded-xl p-6 space-y-4">
          <h3 className="font-headline-sm text-headline-sm text-on-surface">Run assignment v0 and build a snapshot</h3>
          <div className="grid grid-cols-2 md:grid-cols-6 gap-3">
            <Field label="Period start"><input type="date" value={start} onChange={(e) => setStart(e.target.value)} className={inputCls} /></Field>
            <Field label="Period end"><input type="date" value={end} onChange={(e) => setEnd(e.target.value)} className={inputCls} /></Field>
            <Field label="Business unit"><input value={unitName} onChange={(e) => setUnitName(e.target.value)} className={inputCls} /></Field>
            <Field label="Units in period"><input type="number" min="0" value={unitCount} onChange={(e) => setUnitCount(e.target.value)} className={inputCls} /></Field>
            <Field label="Team (blank = org)"><input value={unitTeam} onChange={(e) => setUnitTeam(e.target.value)} className={inputCls} /></Field>
            <div className="flex items-end">
              <button
                onClick={runAndBuild}
                disabled={busy || !orgId}
                className="w-full flex items-center justify-center gap-2 bg-primary text-on-primary px-4 py-2 rounded-lg font-label-md text-label-md hover:opacity-90 disabled:opacity-50 transition-all"
              >
                <span className="material-symbols-outlined text-[18px]">play_arrow</span>
                {busy ? 'Running…' : 'Run'}
              </button>
            </div>
          </div>
        </section>
      )}

      {message && <div className="p-3 rounded-lg text-body-sm bg-rose-950/80 border border-rose-700/50 text-rose-300">{message}</div>}

      {!report ? (
        <section className="glass-card rounded-xl p-6 text-body-md text-on-surface-variant">
          No report yet. {canRun ? 'Load the files on Pilot Import, then run the period above.' : 'Ask an owner or admin to build one.'}
        </section>
      ) : (
        <>
          <section className="grid grid-cols-1 md:grid-cols-4 gap-4">
            <Kpi label="Invoice total" value={money(report.totals.invoice_total)} />
            <Kpi label="Charges (billed)" value={money(report.totals.billed_cost)} ok={report.gate.reconciled_to_the_cent} okText="Matches invoices to the cent" badText="Does not match invoices" />
            <Kpi label="Unassigned share" value={pct(report.unassigned.share)} ok={report.gate.unassigned_share_at_most_20pct} okText={`${money(report.unassigned.cost)} · gate ≤ 20%`} badText={`${money(report.unassigned.cost)} · above 20%`} />
            <Kpi label="Spend with usage data" value={pct(report.coverage.spend_with_usage_data_share)} okText={`${report.coverage.identities_matched}/${report.coverage.identities_seen} identities matched`} />
          </section>

          <section className="glass-card rounded-xl p-6 space-y-3">
            <h3 className="font-headline-sm text-headline-sm text-on-surface">Conservation checks</h3>
            {visibleChecks.map((c) => (
              <div key={c.invariant} className="flex items-start justify-between gap-4 border-t border-outline-variant/30 pt-2">
                <div>
                  <div className="text-body-sm text-on-surface">{INVARIANT_LABELS[c.invariant] ?? c.invariant}</div>
                  <div className="text-xs text-on-surface-variant">{c.checked} checked{c.failures.length ? ` · ${c.failures.length} failing` : ''}</div>
                </div>
                <span className={`px-2 py-0.5 rounded text-[11px] font-extrabold border ${c.pass ? 'text-emerald-400 border-emerald-700/50 bg-emerald-950/40' : 'text-rose-400 border-rose-700/50 bg-rose-950/40'}`}>
                  {c.pass ? 'PASS' : 'FAIL'}
                </span>
              </div>
            ))}
          </section>

          <div className="grid grid-cols-1 lg:grid-cols-2 gap-6">
            <Breakdown title="By vendor (invoice issuer)" rows={report.by_vendor.map((r) => [r.vendor, r.cost])} money={money} />
            <Breakdown title="By model maker (publisher)" rows={report.by_model_maker.map((r) => [r.publisher, r.cost])} money={money} />
            <Breakdown title="By team" rows={report.by_team.map((r) => [r.team, r.cost])} money={money} />
            <Breakdown title="By tool" rows={report.by_tool.map((r) => [r.tool, r.cost])} money={money} />
          </div>

          <div className="grid grid-cols-1 lg:grid-cols-2 gap-6">
            <section className="glass-card rounded-xl p-6 space-y-3">
              <h3 className="font-headline-sm text-headline-sm text-on-surface">Unit metric</h3>
              {report.unit_metric ? (
                <>
                  <p className="text-body-sm text-on-surface-variant">
                    {Number(report.unit_metric.count).toLocaleString()} {report.unit_metric.unit} · scope: {report.unit_metric.scope}
                  </p>
                  <div className="grid grid-cols-2 gap-3">
                    <Kpi label="Marginal per unit" value={money(report.unit_metric.marginal_per_unit)} okText={`usage charges ${money(report.unit_metric.marginal_cost)}`} />
                    <Kpi label="Fully loaded per unit" value={money(report.unit_metric.fully_loaded_per_unit)} okText={`all charges ${money(report.unit_metric.fully_loaded_cost)}`} />
                  </div>
                </>
              ) : (
                <p className="text-body-sm text-on-surface-variant">No business unit was given for this snapshot.</p>
              )}
            </section>

            <section className="glass-card rounded-xl p-6 space-y-3">
              <h3 className="font-headline-sm text-headline-sm text-on-surface">Idle seats</h3>
              {report.idle_seats.length === 0 ? (
                <p className="text-body-sm text-emerald-400">No idle seats in this period.</p>
              ) : (
                <table className="w-full text-body-sm">
                  <thead className="text-xs uppercase text-outline">
                    <tr><th className="text-left py-2">Person</th><th className="text-left">Tool</th><th className="text-right">Seat rate</th><th className="text-right">Status</th></tr>
                  </thead>
                  <tbody>
                    {report.idle_seats.map((s) => (
                      <tr key={`${s.email}-${s.tool}`} className="border-t border-outline-variant/30">
                        <td className="py-2 text-on-surface">{s.email}<span className="text-on-surface-variant"> · {s.team ?? 'no team'}</span></td>
                        <td className="text-on-surface-variant">{s.tool} {s.plan}</td>
                        <td className="text-right text-on-surface">{money(s.seat_rate)}</td>
                        <td className={`text-right font-bold ${s.status === 'idle' ? 'text-amber-400' : 'text-outline'}`}>{s.status === 'idle' ? 'idle' : 'no usage data'}</td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              )}
              {report.coverage.unmatched_identities.length > 0 && (
                <p className="text-xs text-on-surface-variant">
                  Unmatched identities: {report.coverage.unmatched_identities.map((u) => `${u.subject} (${u.vendor})`).join(', ')}
                </p>
              )}
            </section>
          </div>

          <p className="text-xs text-outline font-mono">
            snapshot {snapshot?.id} · run {report.run_id} · {report.calc_version} · {report.currency}
          </p>
        </>
      )}
    </div>
  );
};

const inputCls = 'w-full bg-surface-container border border-outline-variant rounded-lg px-3 py-2 text-body-sm text-on-surface focus:outline-none focus:border-primary';

const Field: React.FC<{ label: string; children: React.ReactNode }> = ({ label, children }) => (
  <label className="block">
    <span className="block text-xs font-bold text-on-surface-variant uppercase mb-1">{label}</span>
    {children}
  </label>
);

const Kpi: React.FC<{ label: string; value: string; ok?: boolean; okText?: string; badText?: string }> = ({ label, value, ok, okText, badText }) => (
  <div className="glass-card rounded-xl p-4 border border-outline-variant">
    <div className="text-[11px] uppercase font-bold text-outline">{label}</div>
    <div className="font-headline-md text-headline-md text-on-surface">{value}</div>
    {(okText || badText) && (
      <div className={`text-xs mt-1 ${ok === undefined ? 'text-on-surface-variant' : ok ? 'text-emerald-400' : 'text-rose-400'}`}>
        {ok === false ? badText ?? okText : okText}
      </div>
    )}
  </div>
);

const Breakdown: React.FC<{ title: string; rows: [string, Money][]; money: (v: Money) => string }> = ({ title, rows, money }) => {
  const max = Math.max(...rows.map(([, v]) => Math.abs(Number(v))), 1);
  return (
    <section className="glass-card rounded-xl p-6 space-y-3">
      <h3 className="font-headline-sm text-headline-sm text-on-surface">{title}</h3>
      {rows.map(([name, v]) => (
        <div key={name} className="space-y-1">
          <div className="flex justify-between text-body-sm">
            <span className={name === 'Unassigned' ? 'text-amber-400' : 'text-on-surface'}>{name}</span>
            <span className="text-on-surface font-mono">{money(v)}</span>
          </div>
          <div className="h-1.5 bg-surface-container rounded-full overflow-hidden">
            <div className={`h-full ${name === 'Unassigned' ? 'bg-amber-500' : 'bg-primary'}`} style={{ width: `${(Math.abs(Number(v)) / max) * 100}%` }} />
          </div>
        </div>
      ))}
    </section>
  );
};
