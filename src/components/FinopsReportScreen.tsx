import React, { useEffect, useMemo, useState } from 'react';
import { ArrowRight, CircleHelp, FileBarChart2, Lightbulb } from 'lucide-react';
import { useAppState } from '../context/StateContext';
import { supabase } from '../lib/supabase';
import { formatDate, formatMoney, formatPct } from '../lib/format';
import {
  DIMENSIONS, defaultPeriod, headline, monthOptions, monthPeriod, periodLabel, rowLabel, stepText,
  type Dimension, type FinopsReport, type Step,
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
  const { currentOrganization } = useAppState();
  const orgId = currentOrganization.id;
  const today = todayUtc();
  const months = useMemo(() => monthOptions(today), [today]);
  const [period, setPeriod] = useState(() => defaultPeriod(today));
  const [custom, setCustom] = useState(false);
  const [report, setReport] = useState<FinopsReport | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [loading, setLoading] = useState(true);
  const [dim, setDim] = useState<Dimension>('model');

  useEffect(() => {
    let live = true;
    if (!orgId || !period.from || !period.to || period.to < period.from) return;
    void (async () => {
      setLoading(true);
      const { data, error: e } = await supabase.rpc('finops_report', { p_org_id: orgId, p_from: period.from, p_to: period.to });
      if (!live) return;
      setLoading(false);
      setError(e ? e.message : null);
      setReport(e ? null : (data as FinopsReport));
    })();
    return () => { live = false; };
  }, [orgId, period.from, period.to]);

  const r = report;

  return (
    <div className="space-y-6">
      <PageHeader eyebrow="Verify" title="AI FinOps report"
        description="What your AI usage cost, where it went, how much of it Peek can attribute to an owner, and what to do next. Figures come from the provider's reported cost; billed figures come from reconciled invoices."
        actions={(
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
          </div>
        )} />

      {period.to < period.from && <InlineAlert tone="warning">The end date is before the start date.</InlineAlert>}
      {error && <InlineAlert tone="negative" title="Could not build the report">{error}</InlineAlert>}
      {loading && !r && <LoadingRows rows={6} label="Building the report" />}

      {r && (
        <div className={`space-y-6 ${loading ? 'opacity-60' : ''}`} aria-busy={loading}>
          <section aria-label="Headline" className="rounded-xl border border-outline-variant bg-surface-container-low p-5">
            <p className="text-title-md text-on-surface">{headline(r)}</p>
            <p className="mt-2 text-label-sm text-on-surface-variant">
              {periodLabel(r.period.from, r.period.to)} · {r.currency} · built {formatDate(r.generated_at, true)}
              {r.alloc_epoch ? ` · allocation epoch ${r.alloc_epoch}` : ' · no allocation run yet'}
            </p>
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
          </Panel>

          <div className="grid grid-cols-1 gap-6 xl:grid-cols-2">
            <Coverage r={r} setScreen={setScreen} />
            <TokenMix r={r} />
          </div>
          <Models r={r} />
          <div className="grid grid-cols-1 gap-6 xl:grid-cols-2">
            <PricingAndRecon r={r} setScreen={setScreen} />
            <Freshness r={r} />
          </div>
        </div>
      )}
      {!loading && !error && !r && <EmptyState icon={FileBarChart2} title="No report">Pick a period.</EmptyState>}
    </div>
  );
};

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
        {r.next_steps.map((s, i) => {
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
  const rows = r.breakdowns[dim] ?? [];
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

const Coverage: React.FC<{ r: FinopsReport; setScreen: (s: string) => void }> = ({ r, setScreen }) => {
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
                      {x.bound_from && <span className="block text-label-sm text-on-surface-variant">Bound from {formatDate(x.bound_from)}: earlier days stay unattributed</span>}</td>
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
