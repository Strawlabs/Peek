import React, { useEffect, useMemo, useState } from 'react';
import { ArrowRight, PiggyBank } from 'lucide-react';
import { useAppState } from '../context/StateContext';
import { supabase } from '../lib/supabase';
import { canAdminister } from '../lib/security';
import { formatDate, formatMoney } from '../lib/format';
import { defaultPeriod, monthOptions, periodLabel } from '../lib/finopsReport';
import { FINDING_TEXT, evidence, savingFindings, savingText, type Finding, type Savings } from '../lib/savings';
import { EmptyState, InlineAlert, LoadingRows, PageHeader, Panel, StatusBadge } from './ui';
import { btn, fieldLabel, input, table } from './ui/styles';

// Where reported Claude API spend could be lower. Every figure comes from
// finops_savings; this page lays it out. Members can read it.

export const SavingsScreen: React.FC<{ setScreen: (s: string) => void }> = ({ setScreen }) => {
  const { currentOrganization, currentMemberRole } = useAppState();
  const orgId = currentOrganization.id;
  const canManage = canAdminister(currentMemberRole);
  const today = new Date().toISOString().slice(0, 10);
  const months = useMemo(() => monthOptions(today), [today]);
  const [from, setFrom] = useState(() => defaultPeriod(today).from);
  const period = months.find((m) => m.value === from) ?? months[1];
  const [state, setState] = useState<{ key: string; data: Savings | null; error: string | null } | null>(null);
  const key = `${orgId}|${period.from}`;

  useEffect(() => {
    let live = true;
    if (!orgId) return;
    void supabase.rpc('finops_savings', { p_org_id: orgId, p_from: period.from, p_to: period.to }).then(({ data, error }) => {
      if (live) setState({ key: `${orgId}|${period.from}`, data: error ? null : (data as Savings), error: error?.message ?? null });
    });
    return () => { live = false; };
  }, [orgId, period.from, period.to]);

  const current = state?.key === key ? state : null;
  const s = current?.data ?? null;
  const savings = savingFindings(s);

  return (
    <div className="space-y-6">
      <PageHeader
        eyebrow="Analyze"
        title="Savings"
        description="Where your Claude API spend could be lower, worked out from your own reported costs and Anthropic's published prices."
        actions={(
          <div className="w-52">
            <label htmlFor="savings-month" className={fieldLabel}>Month</label>
            <select id="savings-month" className={input} value={period.value} onChange={(e) => setFrom(e.target.value)}>
              {months.map((m) => <option key={m.value} value={m.value}>{m.label}</option>)}
            </select>
          </div>
        )}
      />

      {!current && <LoadingRows rows={4} label="Looking for savings" />}
      {current?.error && <InlineAlert tone="negative" title="Savings could not be loaded">{current.error}</InlineAlert>}

      {s && Number(s.reported_usage) === 0 && (
        <EmptyState icon={PiggyBank} title={`No Claude API spend in ${periodLabel(period.from, period.to)}`}
          action={canManage ? <button className={btn.primary} onClick={() => setScreen('anthropic-connect')}>Connect Anthropic</button> : undefined}>
          Findings appear once usage and cost are synced for this month.
        </EmptyState>
      )}

      {s && Number(s.reported_usage) > 0 && (
        <>
          {savings.length === 0 && (
            <InlineAlert tone="neutral" title="No saving worth at least 1% of spend was found">
              Peek checked {formatMoney(s.assessed, s.currency)} of standard-rate Claude API cost for batching, caching and model choice.
            </InlineAlert>
          )}
          {savings.length > 1 && (
            <InlineAlert tone="neutral" title="Don't add these up">
              The findings can apply to the same spend, so making one change lowers what the others can save.
            </InlineAlert>
          )}
          {s.findings.map((f) => <FindingPanel key={f.rule} f={f} currency={s.currency} canManage={canManage} setScreen={setScreen} />)}
          <p className="text-body-sm text-on-surface-variant">
            Checked for savings: {formatMoney(s.assessed, s.currency)} of {formatMoney(s.reported_usage, s.currency)} usage spend
            {s.period.data_through ? `, with data through ${formatDate(s.period.data_through)}` : ''}. Only Claude API messages at the standard rate are checked;
            subscriptions, Claude Code and other vendors are not.
            {Number(s.without_tokens) > 0 && ` ${formatMoney(s.without_tokens, s.currency)} had no token detail, so it was checked for batching only.`}
            {' '}Anthropic's prices were read on {formatDate(s.prices_read_on)}.
          </p>
        </>
      )}
    </div>
  );
};

const FindingPanel: React.FC<{ f: Finding; currency: string; canManage: boolean; setScreen: (s: string) => void }> = ({ f, currency, canManage, setScreen }) => {
  const text = FINDING_TEXT[f.rule];
  const saving = savingText(f, currency);
  const [all, setAll] = useState(false);
  const items = all ? f.items : f.items.slice(0, 5);
  return (
    <Panel title={text.title} description={text.action}
      actions={f.rule === 'unowned' && canManage
        ? <button className={btn.secondary} onClick={() => setScreen('bindings')}>Assign owners <ArrowRight aria-hidden className="size-4" /></button> : undefined}>
      <div className="flex flex-wrap items-baseline gap-x-3 gap-y-1">
        <span className="num text-headline-md font-semibold text-on-surface">{saving ? saving.max : formatMoney(f.spend, currency)}</span>
        <span className="text-body-sm text-on-surface-variant">
          {saving ? `on ${formatMoney(f.spend, currency)} of spend this month. ${saving.perTenth}.` : 'this month with no owner'}
        </span>
      </div>
      <p className="mt-1 max-w-3xl text-body-sm text-on-surface-variant">{text.limit}</p>
      <div className="mt-4 overflow-x-auto">
        <table className={table.root}>
          <thead className={table.head}>
            <tr>
              <th className={`${table.th} text-left`}>{f.rule === 'unowned' ? 'Key or workspace' : 'Key'}</th>
              {saving && <th className={`${table.th} text-left`}>Owner</th>}
              {saving && <th className={`${table.th} text-left`}>What we measured</th>}
              <th className={`${table.th} text-right`}>Spend</th>
              {saving && <th className={`${table.th} text-right`}>Up to</th>}
            </tr>
          </thead>
          <tbody>
            {items.map((i) => (
              <tr key={`${i.principal_id ?? ''}|${i.scope_id ?? ''}|${i.model ?? ''}`} className={table.row}>
                <td className={`${table.td} pr-4`}>
                  <span className="block text-on-surface">{i.label}</span>
                  {i.model && <span className="block text-label-sm text-on-surface-variant">{i.model} · {i.workspace}</span>}
                </td>
                {saving && <td className={`${table.td} pr-4`}>{i.owners?.length ? i.owners.join(', ') : <StatusBadge tone="warning">No owner</StatusBadge>}</td>}
                {saving && <td className={`${table.td} pr-4 text-on-surface-variant`}>{evidence(f.rule, i)}</td>}
                <td className={`${table.td} num text-right`}>{formatMoney(i.spend, currency)}</td>
                {saving && <td className={`${table.td} num text-right font-medium`}>{formatMoney(i.max_saving ?? 0, currency)}</td>}
              </tr>
            ))}
          </tbody>
        </table>
      </div>
      {f.items.length > 5 && <button className={`${btn.ghost} mt-2`} onClick={() => setAll(!all)}>{all ? 'Show fewer' : `Show all ${f.items.length}`}</button>}
    </Panel>
  );
};
