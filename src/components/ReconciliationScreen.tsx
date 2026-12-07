import React, { useEffect, useState } from 'react';
import { Check, FileSignature, Plus, Receipt, RefreshCw, Scale, Trash2 } from 'lucide-react';
import { useAppState } from '../context/StateContext';
import { supabase } from '../lib/supabase';
import { formatDate, formatMoney, formatPeriod } from '../lib/format';
import { EmptyState, InlineAlert, PageHeader, Panel, StatusBadge, type Tone } from './ui';
import { btn, fieldLabel, input, table } from './ui/styles';
import {
  ALLOWED, CATEGORY_LABEL, STATUS_BADGE, TREATMENT_LABEL, contractPayload, emptyContract, formFromContract, lineStates, needsOwner, priceHistory,
  type AdjustmentRow, type Category, type ChargeRow, type ContractForm, type CurrentTerms, type ReconStatus, type SavedContract, type Treatment,
} from '../lib/reconciliation';

// Invoices and contract (Phase 1 W4.3): the order form's terms, and the
// review that reconciles each invoice against reported usage: link the
// provider account, propose adjustments, confirm or reclassify each line that
// is not usage, set the variance owner, close. Owners and admins. The
// database runs every rule (reconcile_propose, adjustment_confirm,
// reconcile_close); this page shows what it decided and why.
// Spec: docs/architecture/reconciliation.md, contract-terms.md.

interface InvoiceRow {
  id: string; invoice_number: string; issued_on: string; billing_period_start: string; billing_period_end: string;
  total: number | string; currency: string; billing_account_id: string;
}
interface StatusRow {
  invoice_id: string; status: ReconStatus; provider_account_id: string | null;
  lines: { usage: number; adjustments: number; not_proposed: number; proposed: number; changed: number };
  current: (CurrentTerms & { reported_basis: string; other_currency_facts: number }) | null;
  reconciliation: { id: string; status: string; revision: number; variance: number | string; tolerance: number | string; variance_owner: string | null; created_at: string } | null;
}
interface ProviderAccount { id: string; provider: string; display_name: string | null; external_account_id: string | null }

const TOOLS: Array<[string, string]> = [['claude_app', 'Claude (Team or Enterprise seats)'], ['api', 'API usage'], ['chatgpt', 'ChatGPT'], ['copilot', 'GitHub Copilot']];
const toolName = (t: string) => TOOLS.find(([id]) => id === t)?.[1] ?? t;
const vendorName = (p: string | null | undefined) => (p ? p[0].toUpperCase() + p.slice(1) : 'Provider');
const errText = (m: string) => (m ? m[0].toUpperCase() + m.slice(1) : m);
const todayUtc = () => new Date().toISOString().slice(0, 10);

export const ReconciliationScreen: React.FC<{ setScreen: (s: string) => void }> = ({ setScreen }) => {
  const { currentOrganization } = useAppState();
  const orgId = currentOrganization.id;
  const [version, setVersion] = useState(0);
  const [invoices, setInvoices] = useState<InvoiceRow[]>([]);
  const [statuses, setStatuses] = useState<Record<string, StatusRow>>({});
  const [contracts, setContracts] = useState<SavedContract[]>([]);
  const [accounts, setAccounts] = useState<ProviderAccount[]>([]);
  const [selected, setSelected] = useState<string | null>(null);
  const [loadError, setLoadError] = useState<string | null>(null);
  const reload = () => setVersion((v) => v + 1);

  useEffect(() => {
    let live = true;
    if (!orgId) return;
    void (async () => {
      const [inv, k, pa] = await Promise.all([
        supabase.from('invoice').select('id, invoice_number, issued_on, billing_period_start, billing_period_end, total, currency, billing_account_id')
          .eq('org_id', orgId).order('billing_period_start', { ascending: false }).limit(50),
        supabase.rpc('contract_terms', { p_org_id: orgId }),
        supabase.from('provider_account').select('id, provider, display_name, external_account_id').eq('org_id', orgId),
      ]);
      const rows = (inv.data ?? []) as InvoiceRow[];
      const st = await Promise.all(rows.map((i) => supabase.rpc('reconciliation_status', { p_org_id: orgId, p_invoice_id: i.id })));
      if (!live) return;
      const err = inv.error ?? k.error ?? pa.error ?? st.find((x) => x.error)?.error;
      setLoadError(err ? errText(err.message) : null);
      setInvoices(rows);
      setStatuses(Object.fromEntries(st.filter((x) => x.data).map((x) => [(x.data as StatusRow).invoice_id, x.data as StatusRow])));
      setContracts((k.data ?? []) as SavedContract[]);
      setAccounts((pa.data ?? []) as ProviderAccount[]);
    })();
    return () => { live = false; };
  }, [orgId, version]);

  const current = invoices.find((i) => i.id === selected) ?? null;

  return (
    <div className="space-y-6">
      <PageHeader eyebrow="Data sources" title="Invoices and contract"
        description="Record your order form's terms, then reconcile each invoice against reported usage: every line that is not usage is classified, and whatever is left is the unexplained variance, owned and never spread."
        actions={<button type="button" className={btn.secondary} onClick={() => setScreen('pilot-import')}><Receipt aria-hidden className="size-4" /> Upload an invoice</button>} />
      {loadError && <InlineAlert tone="negative" title="Could not load">{loadError}</InlineAlert>}

      <Panel title="Invoices" description="Pick an invoice to review it.">
        {invoices.length === 0 ? (
          <EmptyState compact icon={Receipt} title="No invoices yet" action={<button type="button" className={btn.primary} onClick={() => setScreen('pilot-import')}>Upload an invoice</button>}>
            Upload the vendor's invoice file; Peek keeps every line.
          </EmptyState>
        ) : (
          <div className="-mx-5 overflow-x-auto px-5">
            <table className={`${table.root} min-w-[40rem]`}>
              <thead className={table.head}>
                <tr><th className={`${table.th} text-left`}>Invoice</th><th className={`${table.th} text-left`}>Period</th><th className={`${table.th} text-right`}>Total</th><th className={`${table.th} text-right`}>Status</th><th className={table.th} /></tr>
              </thead>
              <tbody>
                {invoices.map((i) => {
                  const s = statuses[i.id];
                  const b = s ? STATUS_BADGE[s.status] : null;
                  return (
                    <tr key={i.id} className={`${table.row} ${i.id === selected ? 'bg-surface-container-high/60' : ''}`}>
                      <td className={`${table.td} font-medium text-on-surface`}>{i.invoice_number}<span className="block text-label-sm font-normal text-on-surface-variant">issued {formatDate(i.issued_on)}</span></td>
                      <td className={`${table.td} text-on-surface-variant`}>{formatPeriod(i.billing_period_start, i.billing_period_end)}</td>
                      <td className={`${table.td} num text-right`}>{formatMoney(i.total, i.currency, 2)}</td>
                      <td className={`${table.td} text-right`}>{b ? <StatusBadge tone={b.tone}>{b.text}</StatusBadge> : '—'}</td>
                      <td className={`${table.td} text-right`}>
                        <button type="button" className={`${btn.ghost} h-7 px-2 text-label-sm`} onClick={() => setSelected(i.id)} aria-pressed={i.id === selected}>Review</button>
                      </td>
                    </tr>
                  );
                })}
              </tbody>
            </table>
          </div>
        )}
      </Panel>

      {current && statuses[current.id] && (
        <InvoiceReview key={current.id} version={version} orgId={orgId} invoice={current} status={statuses[current.id]} accounts={accounts} onChanged={reload} />
      )}

      <ContractPanel orgId={orgId} contracts={contracts} onSaved={reload} />
    </div>
  );
};

// ---------------------------------------------------------------------------
// Review one invoice
// ---------------------------------------------------------------------------
const InvoiceReview: React.FC<{ version: number; orgId: string; invoice: InvoiceRow; status: StatusRow; accounts: ProviderAccount[]; onChanged: () => void }> = ({ version, orgId, invoice, status, accounts, onChanged }) => {
  const [charges, setCharges] = useState<ChargeRow[]>([]);
  const [adjs, setAdjs] = useState<AdjustmentRow[]>([]);
  const [busy, setBusy] = useState<string | null>(null);
  const [msg, setMsg] = useState<{ text: string; tone: Tone } | null>(null);
  const [owner, setOwner] = useState(status.reconciliation?.variance_owner ?? '');
  const [linkTo, setLinkTo] = useState('');
  const [edits, setEdits] = useState<Record<string, { category: Category; treatment: Treatment }>>({});

  useEffect(() => {
    let live = true;
    void (async () => {
      const [c, a] = await Promise.all([
        supabase.from('charge').select('id, line_number, description, charge_category, charge_type, effective_cost, billing_currency')
          .eq('org_id', orgId).eq('invoice_id', invoice.id).order('line_number'),
        supabase.from('financial_adjustment').select('id, charge_id, category, treatment, suggested_treatment, status, amount, currency, reason')
          .eq('org_id', orgId).eq('invoice_id', invoice.id).is('superseded_by', null),
      ]);
      if (!live) return;
      const err = c.error ?? a.error;
      if (err) setMsg({ text: errText(err.message), tone: 'negative' });
      setCharges((c.data ?? []) as ChargeRow[]);
      setAdjs((a.data ?? []) as AdjustmentRow[]);
    })();
    return () => { live = false; };
  }, [orgId, invoice.id, version]);

  const call = async (key: string, fn: () => PromiseLike<{ data: unknown; error: { message: string } | null }>, ok: (d: unknown) => string) => {
    setBusy(key); setMsg(null);
    const { data, error } = await fn();
    setBusy(null);
    setMsg(error ? { text: errText(error.message), tone: 'negative' } : { text: ok(data), tone: 'positive' });
    if (!error) onChanged();
  };

  const rows = lineStates(charges, adjs);
  const c = status.current;
  const ownerNeeded = needsOwner(c);
  const sb = STATUS_BADGE[status.status];
  const open = status.lines.not_proposed + status.lines.changed;

  return (
    <Panel title={`Invoice ${invoice.invoice_number}`} description={`${formatPeriod(invoice.billing_period_start, invoice.billing_period_end)} · ${formatMoney(invoice.total, invoice.currency, 2)}`}
      actions={<StatusBadge tone={sb.tone}>{sb.text}</StatusBadge>}>
      <div className="space-y-4">
        <p className="text-body-sm text-on-surface-variant">{sb.next}</p>
        {msg && <InlineAlert tone={msg.tone}>{msg.text}</InlineAlert>}

        {status.status === 'not_linked' ? (
          <div className="flex flex-wrap items-end gap-2 rounded-lg border border-outline-variant p-3">
            <label className="min-w-64 flex-1">
              <span className={fieldLabel}>Provider account this invoice bills</span>
              <select className={input} value={linkTo} onChange={(e) => setLinkTo(e.target.value)}>
                <option value="">Choose…</option>
                {accounts.map((a) => <option key={a.id} value={a.id}>{vendorName(a.provider)}: {a.display_name ?? 'account'}{a.external_account_id ? ` (${a.external_account_id})` : ''}</option>)}
              </select>
            </label>
            <button type="button" className={btn.primary} disabled={!linkTo || !!busy}
              onClick={() => void call('link', () => supabase.rpc('billing_account_link', { p_org_id: orgId, p_billing_account_id: invoice.billing_account_id, p_provider_account_id: linkTo }), () => 'Linked. Propose the adjustments next.')}>
              Link account
            </button>
            <p className="w-full text-label-sm text-on-surface-variant">Only an account of the invoice's vendor (or, for a reseller's invoice, of a line's provider) can be linked. Peek connects to Anthropic today; other vendors' invoices stay not linked.</p>
            {accounts.length === 0 && <p className="w-full text-label-sm text-on-surface-variant">No provider account is connected. Connect the vendor first; an invoice is reconciled against the usage that account reports.</p>}
          </div>
        ) : (
          <div className="flex flex-wrap items-center gap-2">
            <button type="button" className={open > 0 || status.lines.adjustments === 0 ? btn.primary : btn.secondary} disabled={!!busy}
              onClick={() => void call('propose', () => supabase.rpc('reconcile_propose', { p_org_id: orgId, p_invoice_id: invoice.id }), (d) => {
                const r = d as { status: string; proposed?: number; unchanged?: number };
                return r.status === 'not_linked' ? 'This invoice is not linked to a provider account yet.' : `Proposed ${r.proposed ?? 0} line${r.proposed === 1 ? '' : 's'}; ${r.unchanged ?? 0} unchanged.`;
              })}>
              <RefreshCw aria-hidden className={`size-4 ${busy === 'propose' ? 'animate-spin' : ''}`} /> Propose adjustments
            </button>
            <span className="text-label-sm text-on-surface-variant">
              {status.lines.usage} usage line{status.lines.usage === 1 ? '' : 's'} · {status.lines.adjustments} other · {status.lines.proposed} to confirm{open ? ` · ${open} not proposed or changed` : ''}
            </span>
          </div>
        )}

        <div className="-mx-5 overflow-x-auto px-5">
          <table className={`${table.root} min-w-[52rem]`}>
            <thead className={table.head}>
              <tr>
                <th className={`${table.th} text-left`}>#</th><th className={`${table.th} text-left`}>Line</th><th className={`${table.th} text-right`}>Amount</th>
                <th className={`${table.th} text-left pl-4`}>Classified as</th><th className={`${table.th} text-left`}>Treatment</th><th className={`${table.th} text-right`} />
              </tr>
            </thead>
            <tbody>
              {rows.map(({ charge, adjustment, state }) => {
                const e = adjustment ? edits[adjustment.id] : undefined;
                const cat = (e?.category ?? adjustment?.category) as Category | undefined;
                const tr = e?.treatment ?? (adjustment?.status === 'proposed' ? adjustment.suggested_treatment ?? adjustment.treatment : adjustment?.treatment);
                const allowed = cat && ALLOWED[cat] ? ALLOWED[cat] : [];
                return (
                  <tr key={charge.id} className={table.row}>
                    <td className={`${table.td} num text-on-surface-variant`}>{charge.line_number ?? '—'}</td>
                    <td className={table.td}>
                      <span className="block text-on-surface">{charge.description ?? charge.charge_type ?? charge.charge_category}</span>
                      {adjustment?.reason && state === 'proposed' && <span className="block text-label-sm text-on-surface-variant">{adjustment.reason}</span>}
                    </td>
                    <td className={`${table.td} num text-right`}>{formatMoney(charge.effective_cost, charge.billing_currency, 2)}</td>
                    {state === 'usage' ? (
                      <td className={`${table.td} pl-4 text-on-surface-variant`} colSpan={3}>Usage: compared with reported usage</td>
                    ) : state === 'unproposed' ? (
                      <td className={`${table.td} pl-4 text-on-surface-variant`} colSpan={3}>Not proposed yet</td>
                    ) : (
                      <>
                        <td className={`${table.td} pl-4`}>
                          {state === 'confirmed' ? CATEGORY_LABEL[cat as Category] ?? cat : (
                            <select className={`${input} h-8`} aria-label={`Category for line ${charge.line_number ?? ''}`} value={cat}
                              onChange={(x) => { const nc = x.target.value as Category; setEdits({ ...edits, [adjustment!.id]: { category: nc, treatment: ALLOWED[nc][0] } }); }}>
                              {(Object.keys(ALLOWED) as Category[]).map((k) => <option key={k} value={k}>{CATEGORY_LABEL[k]}</option>)}
                            </select>
                          )}
                        </td>
                        <td className={table.td} title={tr ? TREATMENT_LABEL[tr].hint : undefined}>
                          {state === 'confirmed' ? (tr ? TREATMENT_LABEL[tr].text : '—') : (
                            <select className={`${input} h-8`} aria-label={`Treatment for line ${charge.line_number ?? ''}`} value={tr ?? ''}
                              onChange={(x) => setEdits({ ...edits, [adjustment!.id]: { category: cat!, treatment: x.target.value as Treatment } })}>
                              {allowed.map((t) => <option key={t} value={t}>{TREATMENT_LABEL[t].text}</option>)}
                            </select>
                          )}
                        </td>
                        <td className={`${table.td} text-right`}>
                          {state === 'confirmed' ? <StatusBadge tone="positive">Confirmed</StatusBadge>
                            : state === 'changed' ? <StatusBadge tone="warning">Changed: propose again</StatusBadge> : (
                            <button type="button" className={`${btn.ghost} h-7 px-2 text-label-sm`} disabled={!!busy}
                              onClick={() => void call(adjustment!.id, () => supabase.rpc('adjustment_confirm', {
                                p_org_id: orgId, p_adjustment_id: adjustment!.id,
                                p_category: e ? e.category : null, p_treatment: e ? e.treatment : null, p_scope: null,
                              }), () => `Line ${charge.line_number ?? ''} confirmed.`)}>
                              <Check aria-hidden className="size-3.5" /> Confirm
                            </button>
                          )}
                        </td>
                      </>
                    )}
                  </tr>
                );
              })}
            </tbody>
          </table>
        </div>

        {c && (
          <div className="rounded-lg border border-outline-variant p-3">
            <p className="mb-2 flex items-center gap-2 text-body-sm font-medium text-on-surface"><Scale aria-hidden className="size-4" /> The equation</p>
            <dl className="grid grid-cols-2 gap-x-6 gap-y-2 text-body-sm md:grid-cols-5">
              <Term label="Invoice total" value={formatMoney(invoice.total, invoice.currency, 2)} />
              <Term label={`Reported usage (${c.reported_basis})`} value={formatMoney(c.reported_usage, invoice.currency, 2)} />
              <Term label="Confirmed adjustments" value={formatMoney(c.adjustments_total, invoice.currency, 2)} />
              <Term label="Unexplained variance" value={formatMoney(c.variance, invoice.currency, 2)} tone={ownerNeeded ? 'text-warning' : undefined} />
              <Term label="Tolerance" value={`± ${formatMoney(c.tolerance, invoice.currency, 2)}`} />
            </dl>
            {Number(c.other_currency_facts) > 0 && <p className="mt-2 text-label-sm text-warning">{c.other_currency_facts} usage rows are in another currency and are not counted.</p>}
            <p className="mt-2 text-label-sm text-on-surface-variant">Variance counts only confirmed lines; it is final once every line is confirmed.</p>
          </div>
        )}

        {(status.status === 'ready' || status.status === 'stale') && (
          <form className="flex flex-wrap items-end gap-2" onSubmit={(e) => {
            e.preventDefault();
            void call('close', () => supabase.rpc('reconcile_close', { p_org_id: orgId, p_invoice_id: invoice.id, p_variance_owner: owner.trim() || null }), (d) => {
              const r = d as { status: string; unchanged: boolean; revision?: number };
              return r.unchanged ? 'Nothing changed since the last close.' : `${STATUS_BADGE[r.status as ReconStatus]?.text ?? r.status}${r.revision && r.revision > 1 ? ` (restated, revision ${r.revision})` : ''}.`;
            });
          }}>
            <label className="min-w-64 flex-1">
              <span className={fieldLabel}>Variance owner {ownerNeeded ? '(required: outside tolerance)' : '(optional)'}</span>
              <input className={input} value={owner} onChange={(e) => setOwner(e.target.value)} placeholder="e.g. finance@acme.com, who follows up with the vendor" />
            </label>
            <button type="submit" className={btn.primary} disabled={!!busy || (ownerNeeded && !owner.trim())}>
              <Scale aria-hidden className="size-4" /> {status.status === 'stale' ? 'Close again (restate)' : 'Close reconciliation'}
            </button>
          </form>
        )}
        {status.reconciliation && (
          <p className="text-label-sm text-on-surface-variant">
            Closed {formatDate(status.reconciliation.created_at, true)} · revision {status.reconciliation.revision} · variance {formatMoney(status.reconciliation.variance, invoice.currency, 2)}
            {status.reconciliation.variance_owner ? ` · owner ${status.reconciliation.variance_owner}` : ''}
          </p>
        )}
      </div>
    </Panel>
  );
};

const Term: React.FC<{ label: string; value: string; tone?: string }> = ({ label, value, tone }) => (
  <div className="min-w-0"><dt className="text-label-sm text-on-surface-variant">{label}</dt><dd className={`num font-semibold ${tone ?? 'text-on-surface'}`}>{value}</dd></div>
);

// ---------------------------------------------------------------------------
// Contract terms
// ---------------------------------------------------------------------------
const ContractPanel: React.FC<{ orgId: string; contracts: SavedContract[]; onSaved: () => void }> = ({ orgId, contracts, onSaved }) => {
  const [form, setForm] = useState<ContractForm | null>(null);
  const [errors, setErrors] = useState<Record<string, string>>({});
  const [msg, setMsg] = useState<{ text: string; tone: Tone } | null>(null);
  const [busy, setBusy] = useState(false);

  const save = async () => {
    if (!form) return;
    const { payload, errors: e } = contractPayload(form);
    setErrors(e);
    if (!payload) return;
    setBusy(true);
    const { error } = await supabase.rpc('contract_terms_save', { p_org_id: orgId, p_terms: payload });
    setBusy(false);
    if (error) { setMsg({ text: errText(error.message), tone: 'negative' }); return; }
    setMsg({ text: 'Contract terms saved. Seat estimates now use them where the price book has no price.', tone: 'positive' });
    setForm(null);
    onSaved();
  };
  const set = (p: Partial<ContractForm>) => form && setForm({ ...form, ...p });

  return (
    <Panel title="Contract terms" description="The order form: term, commitment, seat prices and usage discounts. Used to estimate seat cost before the invoice arrives; the invoice stays the authority for money."
      actions={!form && <button type="button" className={btn.secondary} onClick={() => { setForm(emptyContract(todayUtc())); setErrors({}); setMsg(null); }}><Plus aria-hidden className="size-4" /> New order form</button>}>
      <div className="space-y-4">
        {msg && <InlineAlert tone={msg.tone}>{msg.text}</InlineAlert>}
        {!form && (contracts.length === 0 ? (
          <EmptyState compact icon={FileSignature} title="No order form yet">Add the terms from your signed order form.</EmptyState>
        ) : (
          <ul className="divide-y divide-outline-variant">
            {contracts.map((k) => {
              const f = formFromContract(k);
              return (
                <li key={k.contract_id} className="flex flex-wrap items-start gap-3 py-3 text-body-sm first:pt-0 last:pb-0">
                  <span className="min-w-0 flex-1">
                    <span className="block font-medium text-on-surface">{k.vendor} · from {formatDate(k.term_start)}{k.term_end ? ` to ${formatDate(k.term_end)}` : ''}</span>
                    {k.commitment && <span className="block text-label-sm text-on-surface-variant">Commitment {formatMoney(k.commitment.amount, k.commitment.currency, 2)}</span>}
                    {k.prices.length === 0 ? <span className="block text-label-sm text-on-surface-variant">No prices yet</span> : (
                      <ul className="mt-1 space-y-0.5 text-label-sm text-on-surface-variant">
                        {priceHistory(k).map((p, i) => (
                          <li key={i}>
                            {toolName(p.tool)}{p.plan_name ? ` ${p.plan_name}` : ''}{': '}
                            {p.type === 'seat_fee' ? `${formatMoney(p.rate, p.currency ?? 'USD', 2)} per seat per month` : `${Number(p.rate)}% usage discount`}
                            {` from ${formatDate(p.effective_from)}${p.effective_to ? ` to ${formatDate(p.effective_to)}` : ''}`}
                          </li>
                        ))}
                      </ul>
                    )}
                  </span>
                  <button type="button" className={`${btn.ghost} h-7 px-2 text-label-sm`} onClick={() => { setForm(f); setErrors({}); setMsg(null); }}>Edit</button>
                </li>
              );
            })}
          </ul>
        ))}

        {form && (
          <form className="space-y-4" onSubmit={(e) => { e.preventDefault(); void save(); }}>
            <div className="grid grid-cols-1 gap-3 md:grid-cols-4">
              <label>
                <span className={fieldLabel}>Vendor</span>
                <input className={input} value={form.vendor} disabled={!!form.contract_id} onChange={(e) => set({ vendor: e.target.value })} />
                {errors.vendor && <Err text={errors.vendor} />}
              </label>
              <label>
                <span className={fieldLabel}>Vendor account ID (optional)</span>
                <input className={input} value={form.account_external_id} disabled={!!form.contract_id} onChange={(e) => set({ account_external_id: e.target.value })} placeholder="As on the invoice" />
              </label>
              <label>
                <span className={fieldLabel}>Term start</span>
                <input type="date" className={input} value={form.term_start} disabled={!!form.contract_id} onChange={(e) => set({ term_start: e.target.value })} />
                {errors.term_start && <Err text={errors.term_start} />}
              </label>
              <label>
                <span className={fieldLabel}>Term end</span>
                <input type="date" className={input} value={form.term_end} min={form.term_start} onChange={(e) => set({ term_end: e.target.value })} />
                {errors.term_end && <Err text={errors.term_end} />}
              </label>
            </div>
            <div className="grid grid-cols-1 gap-3 md:grid-cols-4">
              <label>
                <span className={fieldLabel}>Payment terms</span>
                <select className={input} value={form.payment_terms} onChange={(e) => set({ payment_terms: e.target.value as ContractForm['payment_terms'] })}>
                  <option value="">Not stated</option><option value="arrears">Monthly in arrears</option><option value="prepaid">Prepaid</option><option value="annual_upfront">Annual upfront</option>
                </select>
              </label>
              <label className="md:col-span-2">
                <span className={fieldLabel}>Commitment (optional)</span>
                <span className="flex gap-2">
                  <input className={input} value={form.commitment_amount} onChange={(e) => set({ commitment_amount: e.target.value })} placeholder="120000.00" inputMode="decimal" />
                  <input className={`${input} w-20`} value={form.commitment_currency} maxLength={3} onChange={(e) => set({ commitment_currency: e.target.value.toUpperCase() })} aria-label="Commitment currency" />
                </span>
                {errors.commitment && <Err text={errors.commitment} />}
              </label>
              <label className="flex items-center gap-2 self-end pb-2 text-body-sm text-on-surface">
                <input type="checkbox" checked={form.auto_renew} onChange={(e) => set({ auto_renew: e.target.checked })} /> Renews automatically
              </label>
            </div>

            <fieldset className="space-y-2">
              <legend className="text-body-sm font-medium text-on-surface">Seat prices</legend>
              {form.seats.map((s, i) => (
                <div key={i} className="flex flex-wrap items-end gap-2">
                  <label className="min-w-48 flex-1"><span className={fieldLabel}>Product</span>
                    <select className={input} value={s.tool} onChange={(e) => set({ seats: form.seats.map((x, j) => (j === i ? { ...x, tool: e.target.value } : x)) })}>
                      {TOOLS.filter(([t]) => t !== 'api').map(([t, n]) => <option key={t} value={t}>{n}</option>)}
                    </select></label>
                  <label className="w-36"><span className={fieldLabel}>Plan</span><input className={input} value={s.plan_name} placeholder="Enterprise" onChange={(e) => set({ seats: form.seats.map((x, j) => (j === i ? { ...x, plan_name: e.target.value } : x)) })} /></label>
                  <label className="w-32"><span className={fieldLabel}>Per seat / month</span><input className={input} value={s.unit_price} inputMode="decimal" onChange={(e) => set({ seats: form.seats.map((x, j) => (j === i ? { ...x, unit_price: e.target.value } : x)) })} /></label>
                  <label className="w-20"><span className={fieldLabel}>Currency</span><input className={input} value={s.currency} maxLength={3} onChange={(e) => set({ seats: form.seats.map((x, j) => (j === i ? { ...x, currency: e.target.value.toUpperCase() } : x)) })} /></label>
                  <label className="w-40"><span className={fieldLabel}>Price from</span><input type="date" className={input} value={s.effective_from} min={form.term_start} onChange={(e) => set({ seats: form.seats.map((x, j) => (j === i ? { ...x, effective_from: e.target.value } : x)) })} /></label>
                  {!form.contract_id && <button type="button" className={btn.icon} aria-label="Remove seat price" onClick={() => set({ seats: form.seats.filter((_, j) => j !== i) })}><Trash2 aria-hidden className="size-4" /></button>}
                  {errors[`seats.${i}`] && <Err text={errors[`seats.${i}`]} full />}
                </div>
              ))}
              {errors.seats && <Err text={errors.seats} />}
              <button type="button" className={`${btn.ghost} h-8`} onClick={() => set({ seats: [...form.seats, { tool: 'claude_app', plan_name: '', unit_price: '', currency: 'USD', effective_from: '' }] })}><Plus aria-hidden className="size-4" /> Add a seat price</button>
            </fieldset>

            <fieldset className="space-y-2">
              <legend className="text-body-sm font-medium text-on-surface">Usage discounts</legend>
              {form.usage_discounts.map((d, i) => (
                <div key={i} className="flex flex-wrap items-end gap-2">
                  <label className="min-w-48 flex-1"><span className={fieldLabel}>Product</span>
                    <select className={input} value={d.tool} onChange={(e) => set({ usage_discounts: form.usage_discounts.map((x, j) => (j === i ? { ...x, tool: e.target.value } : x)) })}>
                      {TOOLS.map(([t, n]) => <option key={t} value={t}>{n}</option>)}
                    </select></label>
                  <label className="w-28"><span className={fieldLabel}>Discount %</span><input className={input} value={d.pct} inputMode="decimal" onChange={(e) => set({ usage_discounts: form.usage_discounts.map((x, j) => (j === i ? { ...x, pct: e.target.value } : x)) })} /></label>
                  <label className="w-40"><span className={fieldLabel}>From</span><input type="date" className={input} value={d.effective_from} min={form.term_start} onChange={(e) => set({ usage_discounts: form.usage_discounts.map((x, j) => (j === i ? { ...x, effective_from: e.target.value } : x)) })} /></label>
                  {!form.contract_id && <button type="button" className={btn.icon} aria-label="Remove discount" onClick={() => set({ usage_discounts: form.usage_discounts.filter((_, j) => j !== i) })}><Trash2 aria-hidden className="size-4" /></button>}
                  {errors[`discounts.${i}`] && <Err text={errors[`discounts.${i}`]} full />}
                </div>
              ))}
              {errors.discounts && <Err text={errors.discounts} />}
              <button type="button" className={`${btn.ghost} h-8`} onClick={() => set({ usage_discounts: [...form.usage_discounts, { tool: 'api', pct: '', effective_from: '' }] })}><Plus aria-hidden className="size-4" /> Add a usage discount</button>
            </fieldset>

            {form.contract_id && <p className="text-label-sm text-on-surface-variant">To change a price, set the date the new price starts: the old one ends the day before, and its history is kept. A price that is not changed adds nothing. Lines are never removed; end the term instead.</p>}
            <div className="flex justify-end gap-2">
              <button type="button" className={btn.ghost} onClick={() => setForm(null)}>Cancel</button>
              <button type="submit" className={btn.primary} disabled={busy}>{busy ? 'Saving…' : 'Save contract terms'}</button>
            </div>
          </form>
        )}
      </div>
    </Panel>
  );
};

const Err: React.FC<{ text: string; full?: boolean }> = ({ text, full }) => <span className={`block text-label-sm text-negative ${full ? 'w-full' : 'mt-1'}`}>{text}</span>;
