import React, { useEffect, useMemo, useState } from 'react';
import { ArrowRight, PiggyBank } from 'lucide-react';
import { useAppState } from '../context/StateContext';
import { supabase } from '../lib/supabase';
import { canAdminister } from '../lib/security';
import { formatDate, formatMoney } from '../lib/format';
import { defaultPeriod, monthOptions, periodLabel } from '../lib/finopsReport';
import {
  ACTION_TEXT, FINDING_TEXT, RESULT_TEXT, doneOn, evidence, perThousand, resultText, savingFindings, savingText,
  type Finding, type Savings, type SavingsItem, type SavingsResult,
} from '../lib/savings';
import { EmptyState, InlineAlert, LoadingRows, PageHeader, Panel, StatusBadge } from './ui';
import { btn, fieldLabel, input, table } from './ui/styles';

// Where reported Claude API spend could be lower. Every figure comes from
// finops_savings and savings_results; this page lays it out. Members can read
// it; owners and admins record what they changed.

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

  // What was changed, and whether it worked. Not tied to the month shown.
  const [results, setResults] = useState<{ orgId: string; rows: SavingsResult[]; error: string | null } | null>(null);
  const [version, setVersion] = useState(0);
  useEffect(() => {
    let live = true;
    if (!orgId) return;
    void supabase.rpc('savings_results', { p_org_id: orgId }).then(({ data, error }) => {
      if (live) setResults({ orgId, rows: (data as SavingsResult[] | null) ?? [], error: error?.message ?? null });
    });
    return () => { live = false; };
  }, [orgId, version]);
  const own = results?.orgId === orgId ? results : null;

  /** Returns the reason it failed, or null. */
  const record = async (f: Finding, i: SavingsItem, day: string): Promise<string | null> => {
    const { error } = await supabase.rpc('savings_action_record', {
      p_org_id: orgId, p_from: period.from, p_to: period.to, p_rule: f.rule,
      p_principal_id: i.principal_id ?? null, p_scope_id: i.scope_id ?? null, p_model: i.model, p_acted_on: day,
    });
    if (!error) setVersion((v) => v + 1);
    return error?.message ?? null;
  };
  const undo = async (id: string): Promise<string | null> => {
    const { error } = await supabase.rpc('savings_action_undo', { p_org_id: orgId, p_action_id: id });
    if (!error) setVersion((v) => v + 1);
    return error?.message ?? null;
  };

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

      {own?.error && <InlineAlert tone="negative" title="Results could not be loaded">{own.error}</InlineAlert>}
      {own && own.rows.length > 0 && <ResultsPanel rows={own.rows} canManage={canManage} undo={undo} />}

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
              Peek checked {formatMoney(s.assessed, s.currency, 2)} of standard-rate Claude API cost for batching, caching and model choice.
            </InlineAlert>
          )}
          {savings.length > 1 && (
            <InlineAlert tone="neutral" title="Don't add these up">
              The findings can apply to the same spend, so making one change lowers what the others can save.
            </InlineAlert>
          )}
          {s.findings.map((f) => <FindingPanel key={f.rule} f={f} currency={s.currency} canManage={canManage} setScreen={setScreen}
            results={own?.rows ?? []} record={record} today={today} />)}
          <p className="text-body-sm text-on-surface-variant">
            Checked for savings: {formatMoney(s.assessed, s.currency, 2)} of {formatMoney(s.reported_usage, s.currency, 2)} usage spend
            {s.period.data_through ? `, with data through ${formatDate(s.period.data_through)}` : ''}. Only Claude API messages at the standard rate are checked;
            subscriptions, Claude Code and other vendors are not.
            {Number(s.without_tokens) > 0 && ` ${formatMoney(s.without_tokens, s.currency, 2)} had no token detail, so it was checked for batching only.`}
            {' '}Anthropic's prices were read on {formatDate(s.prices_read_on)}.
          </p>
        </>
      )}
    </div>
  );
};

const ResultsPanel: React.FC<{ rows: SavingsResult[]; canManage: boolean; undo: (id: string) => Promise<string | null> }> = ({ rows, canManage, undo }) => {
  const [error, setError] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const onUndo = async (id: string) => { setBusy(true); setError(await undo(id)); setBusy(false); };
  return (
    <Panel title="Did it work?" description="Cost per request on each key, in the 30 days before your change and up to 90 days after it. Using Claude less doesn't count as a saving.">
      {error && <InlineAlert tone="negative" title="The change could not be undone" className="mb-3">{error}</InlineAlert>}
      <div className="relative overflow-x-auto">
        <table className={table.root}>
          <thead className={table.head}>
            <tr>
              <th className={`${table.th} text-left`}>Key</th>
              <th className={`${table.th} text-left`}>What you changed</th>
              <th className={`${table.th} text-left`}>Result</th>
              <th className={`${table.th} text-right`}>Before<span className="block font-normal">per 1,000 requests</span></th>
              <th className={`${table.th} text-right`}>After<span className="block font-normal">per 1,000 requests</span></th>
            </tr>
          </thead>
          <tbody>
            {rows.map((r) => (
              <tr key={`${r.principal_id ?? ''}|${r.scope_id ?? ''}|${r.started_on}`} className={`${table.row} align-top`}>
                <td className={`${table.td} pr-4`}>
                  <span className="block text-on-surface">{r.label}</span>
                  <span className="block text-label-sm text-on-surface-variant">{r.workspace}</span>
                </td>
                <td className={`${table.td} pr-4`}>
                  {r.actions.map((a) => (
                    <span key={a.id} className="block">
                      {ACTION_TEXT[a.rule]} <span className="text-on-surface-variant">· {formatDate(a.acted_on)}</span>
                      {canManage && (
                        <button className="ml-2 rounded text-label-sm font-medium text-primary hover:underline disabled:opacity-50" disabled={busy}
                          aria-label={`Undo: ${ACTION_TEXT[a.rule]}, ${r.label}`} onClick={() => void onUndo(a.id)}>Undo</button>
                      )}
                    </span>
                  ))}
                </td>
                <td className={`${table.td} pr-4`}>
                  <StatusBadge tone={RESULT_TEXT[r.status].tone}>{RESULT_TEXT[r.status].label}</StatusBadge>
                  <span className="mt-1 block text-on-surface-variant">{resultText(r)}</span>
                </td>
                <td className={`${table.td} num text-right`}>{perThousand(r.before, r.currency)}</td>
                <td className={`${table.td} num text-right`}>{perThousand(r.after, r.currency)}</td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>
      <p className="mt-3 max-w-3xl text-body-sm text-on-surface-variant">
        The cost per request also moves when the work itself changes, for example to longer documents, so check a surprising result.
        A change that moves work to a different key can't be followed.
      </p>
    </Panel>
  );
};

/** "Mark as done" with the date of the change, or when it was done. */
const DoneCell: React.FC<{ done: string | null; canManage: boolean; today: string; label: string; record: (day: string) => Promise<string | null> }> = ({ done, canManage, today, label, record }) => {
  const [open, setOpen] = useState(false);
  const [day, setDay] = useState(today);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const min = new Date(Date.parse(today) - 90 * 86_400_000).toISOString().slice(0, 10);
  if (!open) {
    return (
      <div className="flex flex-col items-end gap-1">
        {done && <span className="text-label-sm text-on-surface-variant">Done {formatDate(done)}</span>}
        {/* After 90 days the comparison is over, so the same change can be made again. */}
        {canManage && (!done || done < min) && <button className={`${btn.secondary} h-8`} aria-label={`Mark as done: ${label}`} onClick={() => setOpen(true)}>Mark as done</button>}
      </div>
    );
  }
  return (
    <form className="flex flex-col items-end gap-1" onSubmit={(e) => {
      e.preventDefault();
      setBusy(true);
      void record(day).then((err) => { setBusy(false); setError(err); if (!err) setOpen(false); });
    }}>
      <label className="text-left"><span className={fieldLabel}>Date you changed it</span>
        <input type="date" required className={input} min={min} max={today} value={day} onChange={(e) => setDay(e.target.value)} />
      </label>
      <div className="flex gap-1">
        <button type="button" className={`${btn.ghost} h-8`} onClick={() => { setOpen(false); setError(null); }}>Cancel</button>
        <button type="submit" className={`${btn.primary} h-8`} disabled={busy}>Save</button>
      </div>
      {error && <span role="alert" className="max-w-52 text-right text-label-sm text-negative">{error}</span>}
    </form>
  );
};

const FindingPanel: React.FC<{
  f: Finding; currency: string; canManage: boolean; setScreen: (s: string) => void;
  results: SavingsResult[]; record: (f: Finding, i: SavingsItem, day: string) => Promise<string | null>; today: string;
}> = ({ f, currency, canManage, setScreen, results, record, today }) => {
  const text = FINDING_TEXT[f.rule];
  const saving = savingText(f, currency);
  const [all, setAll] = useState(false);
  const items = all ? f.items : f.items.slice(0, 5);
  return (
    <Panel title={text.title} description={text.action}
      actions={f.rule === 'unowned' && canManage
        ? <button className={btn.secondary} onClick={() => setScreen('bindings')}>Assign owners <ArrowRight aria-hidden className="size-4" /></button> : undefined}>
      <div className="flex flex-wrap items-baseline gap-x-3 gap-y-1">
        <span className="num text-headline-md font-semibold text-on-surface">{saving ? saving.max : formatMoney(f.spend, currency, 2)}</span>
        <span className="text-body-sm text-on-surface-variant">
          {saving ? `on ${formatMoney(f.spend, currency, 2)} of spend this month. ${saving.perTenth}.` : 'this month with no owner'}
        </span>
      </div>
      <p className="mt-1 max-w-3xl text-body-sm text-on-surface-variant">{text.limit}</p>
      <div className="relative mt-4 overflow-x-auto">
        <table className={table.root}>
          <thead className={table.head}>
            <tr>
              <th className={`${table.th} text-left`}>{f.rule === 'unowned' ? 'Key or workspace' : 'Key'}</th>
              {saving && <th className={`${table.th} text-left`}>Owner</th>}
              {saving && <th className={`${table.th} text-left`}>What we measured</th>}
              <th className={`${table.th} text-right`}>Spend</th>
              {saving && <th className={`${table.th} text-right`}>Up to</th>}
              {saving && <th className={`${table.th} text-right`}><span className="sr-only">Mark as done</span></th>}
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
                <td className={`${table.td} num text-right`}>{formatMoney(i.spend, currency, 2)}</td>
                {saving && <td className={`${table.td} num pl-4 text-right font-medium`}>{formatMoney(i.max_saving ?? 0, currency, 2)}</td>}
                {saving && (
                  <td className={`${table.td} pl-4`}>
                    <DoneCell done={doneOn(results, f.rule, i)} canManage={canManage} today={today} label={`${text.title}, ${i.label}`} record={(day) => record(f, i, day)} />
                  </td>
                )}
              </tr>
            ))}
          </tbody>
        </table>
      </div>
      {f.items.length > 5 && <button className={`${btn.ghost} mt-2`} onClick={() => setAll(!all)}>{all ? 'Show fewer' : `Show all ${f.items.length}`}</button>}
    </Panel>
  );
};
