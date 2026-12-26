import React from 'react';
import type { LucideIcon } from 'lucide-react';
import {
  ArrowRight, Ban, CircleCheck, Download, FileCheck2, Gauge, Info, Radio, ShieldAlert, ShieldCheck, TriangleAlert, Upload,
  CircleDollarSign, FileWarning,
} from 'lucide-react';
import { useAppState } from '../context/StateContext';
import { supabase } from '../lib/supabase';
import { canAdminister } from '../lib/security';
import { GATEWAY_SCREENS_ENABLED } from '../lib/features';
import { formatMoney, formatPct, formatPeriod, type Money } from '../lib/format';
import { EmptyState, LoadingRows, Meter, Metric, PageHeader, Panel, ShareBar, StatusBadge } from './ui';
import { btn, table } from './ui/styles';
import { SetupChecklist } from './SetupChecklist';
import { useSetupProgress } from '../lib/useSetupProgress';
import { defaultPeriod } from '../lib/finopsReport';
import { FINDING_TEXT, savingFindings, type Finding, type Savings } from '../lib/savings';

interface OverviewScreenProps {
  setScreen: (screen: string) => void;
}

// The subset of the stored verification report the overview shows (see PilotReportScreen).
interface LatestSnapshot {
  id: string;
  period_start: string;
  period_end: string;
  report: {
    currency: string;
    totals: { invoice_total: Money; billed_cost: Money };
    by_vendor: { vendor: string; cost: Money }[];
    unassigned: { cost: Money; share: Money | null };
    idle_seats: { status: string }[];
    unit_metric: null | { unit: string; fully_loaded_per_unit: Money };
    gate: { reconciled_to_the_cent: boolean; unassigned_share_at_most_20pct: boolean };
  };
}

const RANGES = [
  { id: '7d', label: '7 days' },
  { id: '30d', label: '30 days' },
  { id: 'all', label: 'All time' },
] as const;
type Range = typeof RANGES[number]['id'];
const DAY = 24 * 60 * 60 * 1000;

export const OverviewScreen: React.FC<OverviewScreenProps> = ({ setScreen }) => {
  const { requests, policies, currentOrganization, currentMemberRole } = useAppState();
  const orgId = currentOrganization.id;
  const [toast, setToast] = React.useState<{ message: string; type: 'success' | 'info' } | null>(null);
  const [timeRange, setTimeRange] = React.useState<Range>('30d');
  const [latest, setLatest] = React.useState<{ orgId: string; snapshot: LatestSnapshot | null } | null>(null);

  const showToast = (message: string, type: 'success' | 'info') => {
    setToast({ message, type });
    setTimeout(() => setToast(null), 3000);
  };

  const [now] = React.useState(() => Date.now());

  // Latest stored pilot snapshot: the reconciled, invoice-backed view of spend.
  React.useEffect(() => {
    let live = true;
    if (orgId) {
      void supabase.from('report_snapshot')
        .select('id, period_start, period_end, report')
        .eq('org_id', orgId).eq('kind', 'pilot').order('created_at', { ascending: false }).limit(1)
        .then(({ data }) => {
          if (live) setLatest({ orgId, snapshot: ((data ?? [])[0] as LatestSnapshot | undefined) ?? null });
        });
    }
    return () => { live = false; };
  }, [orgId]);
  const snapshot = latest?.orgId === orgId ? latest.snapshot : undefined;

  // The largest saving found in the last whole month; the findings overlap, so they are never added up.
  const [saving, setSaving] = React.useState<{ orgId: string; top: Finding | null; currency: string } | null>(null);
  React.useEffect(() => {
    let live = true;
    if (orgId) {
      const p = defaultPeriod(new Date().toISOString().slice(0, 10));
      void supabase.rpc('finops_savings', { p_org_id: orgId, p_from: p.from, p_to: p.to }).then(({ data }) => {
        const s = data as Savings | null;
        if (live) setSaving({ orgId, top: savingFindings(s)[0] ?? null, currency: s?.currency ?? 'USD' });
      });
    }
    return () => { live = false; };
  }, [orgId]);
  const topSaving = saving?.orgId === orgId ? saving.top : null;
  const isAdmin = canAdminister(currentMemberRole);
  const setup = useSetupProgress(orgId);

  const filteredRequests = React.useMemo(() => {
    return requests.filter(r => {
      if (timeRange === 'all') return true;
      const daysInMs = (timeRange === '30d' ? 30 : 7) * DAY;
      return (now - r.timestamp) <= daysInMs;
    });
  }, [requests, timeRange, now]);

  const totalRequests = filteredRequests.length;
  const totalCost = filteredRequests.reduce((sum, r) => sum + r.cost, 0);
  const activePolicies = policies.filter(p => p.active).length;

  const averageLatency = totalRequests > 0
    ? filteredRequests.reduce((sum, r) => sum + r.latency, 0) / totalRequests
    : 0;

  // Daily buckets for the sparklines (last 7 or 30 days; "all" shows the last 30).
  const daily = React.useMemo(() => {
    const days = timeRange === '7d' ? 7 : 30;
    const cost = new Array(days).fill(0) as number[];
    const count = new Array(days).fill(0) as number[];
    for (const r of filteredRequests) {
      const age = Math.floor((now - r.timestamp) / DAY);
      if (age >= 0 && age < days) { cost[days - 1 - age] += r.cost; count[days - 1 - age] += 1; }
    }
    return { cost, count };
  }, [filteredRequests, timeRange, now]);

  const latestRequests = [...filteredRequests]
    .sort((a, b) => b.timestamp - a.timestamp)
    .slice(0, 5);

  const handleExportCSV = () => {
    const headers = ['Time', 'Team', 'Workflow', 'Provider', 'Model', 'Cost', 'Latency', 'Status'];
    const rows = filteredRequests.map(r => [
      new Date(r.timestamp).toISOString(),
      r.team,
      r.workflow,
      r.provider,
      r.model,
      r.cost.toString(),
      r.latency.toString(),
      r.status
    ]);
    const csvContent = [headers.join(','), ...rows.map(e => e.join(','))].join('\n');
    const blob = new Blob([csvContent], { type: 'text/csv;charset=utf-8;' });
    const url = URL.createObjectURL(blob);
    const link = document.createElement('a');
    link.href = url;
    link.setAttribute('download', `peek-telemetry-${timeRange}.csv`);
    document.body.appendChild(link);
    link.click();
    document.body.removeChild(link);
    showToast(`Exported ${filteredRequests.length} records to CSV.`, 'success');
  };

  const changeTimeRange = (next: Range) => {
    if (next === timeRange) return;
    setTimeRange(next);
    showToast(`Date range updated to ${next === '30d' ? 'Last 30 Days' : next === '7d' ? 'Last 7 Days' : 'All Time'}.`, 'info');
  };

  const timeRangeLabel = timeRange === '30d' ? 'Last 30 Days' : timeRange === '7d' ? 'Last 7 Days' : 'All Time';

  return (
    <div className="space-y-6">
      {toast && (
        <div role="status" className="fixed bottom-6 right-6 z-50 flex max-w-sm items-start gap-3 rounded-xl bg-surface-container-lowest px-4 py-3 text-body-sm text-on-surface shadow-[var(--shadow-overlay)]">
          {toast.type === 'success'
            ? <CircleCheck aria-hidden className="mt-0.5 size-4 shrink-0 text-positive" />
            : <Info aria-hidden className="mt-0.5 size-4 shrink-0 text-primary" />}
          {toast.message}
        </div>
      )}

      <PageHeader
        eyebrow="Overview"
        title="AI spend at a glance"
        description="What AI costs, where it goes, and what needs attention, starting from spend reconciled to invoices."
      />

      {isAdmin && !setup.loading && setup.next && (
        <SetupChecklist {...setup} setScreen={setScreen} variant="card" />
      )}

      {!(isAdmin && snapshot === null) && <ReconciledSpend snapshot={snapshot} canImport={isAdmin} setScreen={setScreen} />}

      {topSaving && (
        <Panel title="Largest saving found" description="In last month's Claude API spend"
          actions={<button onClick={() => setScreen('intelligence')} className={`${btn.ghost} h-8 text-primary`}>View savings <ArrowRight aria-hidden className="size-4" /></button>}>
          <p className="text-body-md text-on-surface">
            <span className="num font-semibold">Up to {formatMoney(topSaving.max_saving ?? 0, saving?.currency ?? 'USD', 2)}</span>: {FINDING_TEXT[topSaving.rule].title.toLowerCase()}.
          </p>
        </Panel>
      )}

      {GATEWAY_SCREENS_ENABLED && (requests.length === 0 ? (
        <p className="flex items-center gap-2 text-body-sm text-on-surface-variant">
          <Radio aria-hidden className="size-4 shrink-0" />
          Live gateway telemetry appears here once requests go through the Peek proxy.
        </p>
      ) : (<>
      <section aria-labelledby="telemetry-heading" className="space-y-4">
        <div className="flex flex-col gap-3 sm:flex-row sm:items-end sm:justify-between">
          <div>
            <h2 id="telemetry-heading" className="text-headline-md font-semibold text-on-surface">Gateway telemetry</h2>
            <p className="text-body-sm text-on-surface-variant">Requests routed through the Peek proxy · {timeRangeLabel.toLowerCase()}</p>
          </div>
          <div className="flex items-center gap-2">
            <div role="radiogroup" aria-label="Date range" className="inline-flex rounded-lg bg-surface-container-high p-0.5">
              {RANGES.map((r) => (
                <button key={r.id} role="radio" aria-checked={timeRange === r.id} onClick={() => changeTimeRange(r.id)}
                  className={`h-8 rounded-md px-3 text-label-md font-medium transition-colors ${timeRange === r.id ? 'bg-surface-container text-on-surface shadow-[var(--shadow-panel)]' : 'text-on-surface-variant hover:text-on-surface'}`}>
                  {r.label}
                </button>
              ))}
            </div>
            <button onClick={handleExportCSV} className={btn.secondary}>
              <Download aria-hidden className="size-4" /> Export CSV
            </button>
          </div>
        </div>

        <div className="grid grid-cols-1 divide-y divide-outline-variant rounded-xl border border-outline-variant bg-surface-container sm:grid-cols-2 sm:divide-y-0 lg:grid-cols-3 lg:divide-x">
          <MetricCell onClick={() => setScreen('spend')} cta="Analyze spend">
            <Metric label="Spend" value={`$${totalCost.toLocaleString(undefined, { minimumFractionDigits: 2, maximumFractionDigits: 4 })}`} spark={totalRequests ? daily.cost : undefined} />
          </MetricCell>
          <MetricCell onClick={() => setScreen('spend')} cta="View requests">
            <Metric label="Requests" value={totalRequests.toLocaleString()} spark={totalRequests ? daily.count : undefined} />
          </MetricCell>
          <MetricCell onClick={() => setScreen('governance')} cta="Manage rules">
            <Metric label="Active policies" value={<>{activePolicies}<span className="text-on-surface-variant font-normal"> / {policies.length}</span></>} />
          </MetricCell>
        </div>

        <div className="grid grid-cols-1 gap-4 lg:grid-cols-3">
          <Panel className="lg:col-span-2" title="Recent activity"
            actions={<button onClick={() => setScreen('spend')} className={`${btn.ghost} h-8 text-primary`}>All requests <ArrowRight aria-hidden className="size-4" /></button>}>
            {latestRequests.length === 0 ? (
              <EmptyState compact icon={Radio} title="No gateway traffic in this range">
                Route a request through the proxy to see live cost, latency and policy results here.
              </EmptyState>
            ) : (
              <div className="-mx-5 overflow-x-auto px-5">
                <table className={`${table.root} min-w-[36rem] text-left`}>
                  <thead className={table.head}>
                    <tr>
                      <th className={table.th}>Time</th>
                      <th className={table.th}>Account / user</th>
                      <th className={table.th}>Team & workflow</th>
                      <th className={table.th}>Model</th>
                      <th className={`${table.th} text-right`}>Cost</th>
                      <th className={`${table.th} text-right`}>Status</th>
                    </tr>
                  </thead>
                  <tbody className="text-on-surface-variant">
                    {latestRequests.map((r) => (
                      <tr key={r.id} className={table.row}>
                        <td className={`${table.td} num`}>{new Date(r.timestamp).toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' })}</td>
                        <td className={`${table.td} text-on-surface`}>{r.customer || 'Default User'}</td>
                        <td className={table.td}>
                          <div className="text-on-surface">{r.team}</div>
                          <div className="text-label-sm">{r.workflow}</div>
                        </td>
                        <td className={`${table.td} font-mono text-label-sm`}>{r.provider}/{r.model}</td>
                        <td className={`${table.td} num text-right text-on-surface`}>${r.cost.toFixed(4)}</td>
                        <td className={`${table.td} text-right`}>
                          <StatusBadge tone={
                            r.status.includes('Leak') || r.status.includes('Blocked') ? 'negative'
                              : r.status.includes('Flagged') ? 'warning'
                                : r.status === 'High Cost' ? 'accent' : 'positive'
                          }>{r.status}</StatusBadge>
                        </td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
            )}
          </Panel>

          <Panel title="Key insights">
            <div className="space-y-5">
              <Insight icon={Gauge} label="Average latency" value={`${averageLatency.toFixed(2)}s`} detail={`Across ${timeRangeLabel.toLowerCase()} of production data flow.`} />
              <Insight icon={ShieldCheck} label="Security breaches blocked"
                value={`${filteredRequests.filter(r => r.status.includes('Blocked')).length} requests`} detail="PII leakage prevented by Gateway rules." />
            </div>
          </Panel>
        </div>
      </section>

      <RiskAlertsPanel requests={filteredRequests} setScreen={setScreen} />
      </>))}
    </div>
  );
};

/* ─── Reconciled spend (latest verification) ─── */

const ReconciledSpend: React.FC<{ snapshot: LatestSnapshot | null | undefined; canImport: boolean; setScreen: (s: string) => void }> = ({ snapshot, canImport, setScreen }) => {
  if (snapshot === undefined) return <Panel><LoadingRows rows={4} label="Loading reconciled spend" /></Panel>;
  if (snapshot === null) {
    return (
      <Panel>
        <EmptyState icon={FileCheck2} title="No reconciled period yet"
          action={canImport
            ? <button onClick={() => setScreen('pilot-import')} className={btn.primary}><Upload aria-hidden className="size-4" /> Upload invoices</button>
            : <button onClick={() => setScreen('pilot-report')} className={btn.secondary}>Open spend verification</button>}>
          Upload invoices and usage, then run a verification. Spend shown here always reconciles to your invoices.
        </EmptyState>
      </Panel>
    );
  }
  const r = snapshot.report;
  const money = (v: Money | null | undefined) => formatMoney(v, r.currency, 2);
  const share = Number(r.unassigned.share ?? 0);
  const idle = r.idle_seats.filter((s) => s.status === 'idle').length;
  return (
    <Panel
      title="Reconciled AI spend"
      description={`${formatPeriod(snapshot.period_start, snapshot.period_end)} · latest verification`}
      actions={<button onClick={() => setScreen('pilot-report')} className={`${btn.ghost} h-8 text-primary`}>Open verification <ArrowRight aria-hidden className="size-4" /></button>}
    >
      <div className="grid grid-cols-1 gap-8 lg:grid-cols-5">
        <div className="lg:col-span-2">
          <Metric size="lg" label="Invoice total" value={money(r.totals.invoice_total)} />
          <div className="mt-2">
            {r.gate.reconciled_to_the_cent
              ? <StatusBadge tone="positive">Charges match invoices to the cent</StatusBadge>
              : <StatusBadge tone="negative">Charges do not match invoices</StatusBadge>}
          </div>
          <dl className="mt-6 grid grid-cols-2 gap-x-6 gap-y-4 border-t border-outline-variant pt-4">
            <div>
              <dt className="text-label-sm text-on-surface-variant">Unattributed</dt>
              <dd className="num text-body-md font-semibold text-on-surface">{formatPct(r.unassigned.share)}</dd>
              <dd className={`text-label-sm ${r.gate.unassigned_share_at_most_20pct ? 'text-on-surface-variant' : 'text-negative'}`}>{r.gate.unassigned_share_at_most_20pct ? 'Within the 20% limit' : 'Over the 20% limit'}</dd>
              <div className="mt-2"><Meter value={share} threshold={0.2} scaleMax={Math.max(0.4, share * 1.15)} tone={r.gate.unassigned_share_at_most_20pct ? 'positive' : 'negative'} label="Unattributed share against the 20% limit" /></div>
            </div>
            <div>
              <dt className="text-label-sm text-on-surface-variant">Idle seats</dt>
              <dd className="num text-body-md font-semibold text-on-surface">{idle}</dd>
            </div>
            {r.unit_metric && (
              <div className="col-span-2">
                <dt className="text-label-sm text-on-surface-variant">All-in cost per outcome · {r.unit_metric.unit}</dt>
                <dd className="num text-body-md font-semibold text-on-surface">{formatMoney(r.unit_metric.fully_loaded_per_unit, r.currency)}</dd>
              </div>
            )}
          </dl>
        </div>
        <div className="lg:col-span-3">
          <h3 className="mb-3 text-label-md font-medium text-on-surface-variant">By vendor</h3>
          <ShareBar rows={r.by_vendor.map((v) => ({ name: v.vendor, value: Number(v.cost), display: money(v.cost) }))} label="Reconciled spend by vendor" />
        </div>
      </div>
    </Panel>
  );
};

const MetricCell: React.FC<{ children: React.ReactNode; onClick: () => void; cta: string }> = ({ children, onClick, cta }) => (
  <div className="flex flex-col justify-between gap-3 p-5">
    {children}
    <button onClick={onClick} className="inline-flex w-fit items-center gap-1 rounded text-label-md font-medium text-primary hover:underline">
      {cta} <ArrowRight aria-hidden className="size-3.5" />
    </button>
  </div>
);

const Insight: React.FC<{ icon: LucideIcon; label: string; value: string; detail: string }> = ({ icon: Icon, label, value, detail }) => (
  <div className="flex gap-3">
    <div className="grid size-8 shrink-0 place-items-center rounded-lg bg-surface-container-high text-on-surface-variant">
      <Icon aria-hidden className="size-4" />
    </div>
    <div className="min-w-0">
      <div className="text-label-md text-on-surface-variant">{label}</div>
      <div className="num text-headline-md font-semibold text-on-surface">{value}</div>
      <div className="text-body-sm text-on-surface-variant">{detail}</div>
    </div>
  </div>
);

/* ─── Risk Alerts Panel ─── */
const RiskAlertsPanel: React.FC<{
  requests: ReturnType<typeof useAppState>['requests'];
  setScreen: (s: string) => void;
}> = ({ requests, setScreen }) => {
  const piiLeaks = requests.filter(r => r.status.includes('PII'));
  const modelViolations = requests.filter(r => r.status.includes('Policy'));
  const highCost = requests.filter(r => r.status === 'High Cost');
  const blocked = requests.filter(r => r.status.includes('Blocked'));

  const alerts = [
    {
      id: 'risk-pii',
      severity: 'critical' as const,
      icon: ShieldAlert,
      title: 'PII Exposure Events Detected',
      count: piiLeaks.length,
      detail: `${piiLeaks.length} request${piiLeaks.length !== 1 ? 's' : ''} flagged for PII leakage (SSN, email, credit card patterns) in prompt payloads.`,
      action: 'View Audit Logs',
      screen: 'governance',
    },
    {
      id: 'risk-block',
      severity: 'critical' as const,
      icon: Ban,
      title: 'Gateway Blocked Requests',
      count: blocked.length,
      detail: `${blocked.length} request${blocked.length !== 1 ? 's' : ''} rejected by Gateway policy enforcement before reaching downstream providers.`,
      action: 'Review Policies',
      screen: 'governance',
    },
    {
      id: 'risk-model',
      severity: 'warning' as const,
      icon: FileWarning,
      title: 'Model Restriction Violations',
      count: modelViolations.length,
      detail: `${modelViolations.length} request${modelViolations.length !== 1 ? 's' : ''} used non-approved models in restricted environments.`,
      action: 'Manage Policies',
      screen: 'governance',
    },
    {
      id: 'risk-cost',
      severity: 'info' as const,
      icon: CircleDollarSign,
      title: 'High-Cost Requests Logged',
      count: highCost.length,
      detail: `${highCost.length} request${highCost.length !== 1 ? 's' : ''} exceeded the per-request cost threshold. Review model selection.`,
      action: 'View Intelligence',
      screen: 'intelligence',
    },
  ].filter(a => a.count > 0);

  if (alerts.length === 0) {
    return (
      <div className="flex items-center gap-3 rounded-xl border border-outline-variant bg-surface-container px-5 py-4">
        <ShieldCheck aria-hidden className="size-5 shrink-0 text-positive" />
        <div>
          <h3 className="text-label-md font-semibold text-on-surface">All systems nominal</h3>
          <p className="text-body-sm text-on-surface-variant">No active risk alerts. Gateway policies are operating within expected parameters.</p>
        </div>
      </div>
    );
  }

  const tone = { critical: 'negative', warning: 'warning', info: 'accent' } as const;
  const iconTone = { critical: 'text-negative', warning: 'text-warning', info: 'text-primary' } as const;

  return (
    <section aria-labelledby="risk-heading" className="space-y-3">
      <div className="flex items-center justify-between">
        <h2 id="risk-heading" className="flex items-center gap-2 text-headline-md font-semibold text-on-surface">
          <TriangleAlert aria-hidden className="size-5 text-negative" />
          Active risk alerts
          <StatusBadge tone="negative">{alerts.length} active</StatusBadge>
        </h2>
        <button onClick={() => setScreen('governance')} className="inline-flex items-center gap-1 rounded text-label-md font-medium text-primary hover:underline">
          View all in audit logs <ArrowRight aria-hidden className="size-3.5" />
        </button>
      </div>

      <div className="grid grid-cols-1 gap-4 md:grid-cols-2">
        {alerts.map((alert) => {
          const Icon = alert.icon;
          return (
            <div key={alert.id} className="flex flex-col gap-3 rounded-xl border border-outline-variant bg-surface-container p-5">
              <div className="flex items-start gap-3">
                <Icon aria-hidden className={`mt-0.5 size-5 shrink-0 ${iconTone[alert.severity]}`} />
                <div className="min-w-0 space-y-1">
                  <h3 className="text-label-md font-semibold text-on-surface">{alert.title}</h3>
                  <StatusBadge tone={tone[alert.severity]}>{alert.severity} · {alert.count} event{alert.count !== 1 ? 's' : ''}</StatusBadge>
                </div>
              </div>
              <p className="text-body-sm text-on-surface-variant">{alert.detail}</p>
              <button onClick={() => setScreen(alert.screen)} className="inline-flex w-fit items-center gap-1 rounded text-label-md font-medium text-primary hover:underline">
                {alert.action} <ArrowRight aria-hidden className="size-3.5" />
              </button>
            </div>
          );
        })}
      </div>
    </section>
  );
};
