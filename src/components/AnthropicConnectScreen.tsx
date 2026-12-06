import React, { useEffect, useState } from 'react';
import { useAppState } from '../context/StateContext';
import { supabase } from '../lib/supabase';
import type { LucideIcon } from 'lucide-react';
import { Activity, Eye, History, KeyRound, Lock, Plug, Receipt, RefreshCw } from 'lucide-react';
import { formatDate, formatPeriod } from '../lib/format';
import { EmptyState, InlineAlert, PageHeader, Panel, StatusBadge, type Tone } from './ui';
import { btn, fieldLabel, input, table } from './ui/styles';
import { SetupChecklist } from './SetupChecklist';
import { useSetupProgress } from '../lib/useSetupProgress';

// Connect a Claude Console or Claude Enterprise organization and sync its
// usage and cost through the anthropic-sync edge function. Owners and admins
// only (the function and RLS enforce this too).
//
// The key lives only in this page's memory: it is sent over HTTPS for each
// action and never stored by Peek or the browser.

type CapabilityStatus = 'ok' | 'forbidden' | 'not_available' | 'unauthorized' | 'hipaa_unsupported' | 'error';
interface Capability { adapter: string; status: CapabilityStatus; http_status: number | null; note: string | null }
interface AdapterRun {
  adapter: string; window_start: string; window_end: string; status: string;
  pages: number; rows_read: number; data_refreshed_at: string | null;
  error: { kind: string; status: number | null; message: string } | null;
}
interface ActionResult {
  error?: string; kind?: string; detail?: string;
  connector_id?: string; family?: string; fingerprint?: string;
  organization?: { id: string | null; name: string | null };
  capabilities?: Capability[]; data_refreshed_at?: string | null;
  status?: string; complete_through?: string | null; runs?: AdapterRun[]; warnings?: string[];
  window_start?: string; window_end?: string;
  rows?: { consumption: number; activity: number; summaries: number };
  [key: string]: unknown;
}
interface ConnectorRow {
  id: string; name: string; family: string; key_fingerprint: string; status: string;
  last_probe_at: string | null; last_sync_at: string | null; complete_through: string | null; capabilities: Capability[];
}
interface SyncRunRow {
  id: string; adapter: string; window_start: string; window_end: string; status: string; rows_read: number; created_at: string;
}

const ADAPTER_LABELS: Record<string, string> = {
  analytics_usage: 'Usage (tokens, requests)',
  analytics_cost: 'Cost (USD, reported)',
  enterprise_activity: 'Enterprise user activity',
  enterprise_summaries: 'Enterprise seats and active users',
  organization_info: 'Organization name',
};
const STATUS_LABELS: Record<string, { text: string; tone: Tone }> = {
  ok: { text: 'Available', tone: 'positive' },
  forbidden: { text: 'No access', tone: 'negative' },
  not_available: { text: 'Not offered for this org type', tone: 'neutral' },
  unauthorized: { text: 'Key rejected', tone: 'negative' },
  hipaa_unsupported: { text: 'Unavailable (HIPAA org)', tone: 'warning' },
  error: { text: 'Error', tone: 'negative' },
  failed: { text: 'Failed', tone: 'negative' },
  unchanged: { text: 'Unchanged', tone: 'neutral' },
  connected: { text: 'Connected', tone: 'positive' },
  limited: { text: 'Limited', tone: 'warning' },
  skipped: { text: 'Skipped', tone: 'neutral' },
  loaded: { text: 'Loaded', tone: 'positive' },
};
const FAMILY_LABELS: Record<string, string> = { anthropic_console: 'Claude Console (API)', claude_enterprise: 'Claude Enterprise' };
const SUMMARY_KEYS = ['consumption_new', 'consumption_unchanged', 'consumption_revised', 'export_rows_superseded', 'new_unmatched_identities', 'summary_days'];

function previousMonth(): { start: string; end: string } {
  const now = new Date();
  const first = new Date(Date.UTC(now.getUTCFullYear(), now.getUTCMonth() - 1, 1));
  const last = new Date(Date.UTC(now.getUTCFullYear(), now.getUTCMonth(), 0));
  return { start: first.toISOString().slice(0, 10), end: last.toISOString().slice(0, 10) };
}
const fmtTime = (iso: string | null) => (iso ? new Date(iso).toLocaleString() : '—');

async function invoke(body: Record<string, unknown>): Promise<ActionResult> {
  const { data, error } = await supabase.functions.invoke('anthropic-sync', { body });
  if (!error) return (data ?? {}) as ActionResult;
  const ctx = (error as { context?: Response }).context;
  try {
    return ctx ? ((await ctx.json()) as ActionResult) : { error: error.message };
  } catch {
    return { error: error.message };
  }
}

export const AnthropicConnectScreen: React.FC<{ setScreen: (screen: string) => void }> = ({ setScreen }) => {
  const { currentOrganization } = useAppState();
  const orgId = currentOrganization.id;
  const range = previousMonth();
  const [credType, setCredType] = useState<'api_key' | 'oauth_token'>('api_key');
  const [secret, setSecret] = useState('');
  const [name, setName] = useState('');
  const [start, setStart] = useState(range.start);
  const [end, setEnd] = useState(range.end);
  const [busy, setBusy] = useState<'probe' | 'sync' | null>(null);
  const [result, setResult] = useState<{ action: 'probe' | 'sync'; data: ActionResult } | null>(null);
  const [connectors, setConnectors] = useState<ConnectorRow[]>([]);
  const [runs, setRuns] = useState<SyncRunRow[]>([]);
  const [version, setVersion] = useState(0);
  const setup = useSetupProgress(orgId, version);

  // Default the sync window to the loaded invoices' period until the user edits the dates.
  const [datesTouched, setDatesTouched] = useState(false);
  const [appliedPeriod, setAppliedPeriod] = useState<string | null>(null);
  const invoicePeriod = setup.invoicePeriod;
  const periodKey = invoicePeriod ? `${invoicePeriod.start}/${invoicePeriod.end}` : null;
  if (invoicePeriod && periodKey !== appliedPeriod && !datesTouched) {
    setAppliedPeriod(periodKey);
    setStart(invoicePeriod.start);
    setEnd(invoicePeriod.end);
  }

  // Forget the key when leaving the page.
  useEffect(() => () => setSecret(''), []);

  useEffect(() => {
    let live = true;
    if (orgId) {
      void Promise.all([
        supabase.from('connector')
          .select('id, name, family, key_fingerprint, status, last_probe_at, last_sync_at, complete_through, capabilities')
          .eq('org_id', orgId).eq('provider', 'anthropic').order('created_at'),
        supabase.from('sync_run')
          .select('id, adapter, window_start, window_end, status, rows_read, created_at')
          .eq('org_id', orgId).order('created_at', { ascending: false }).limit(12),
      ]).then(([c, r]) => {
        if (!live) return;
        setConnectors((c.data ?? []) as ConnectorRow[]);
        setRuns((r.data ?? []) as SyncRunRow[]);
      });
    }
    return () => { live = false; };
  }, [orgId, version]);

  const run = async (action: 'probe' | 'sync') => {
    if (!secret.trim()) return;
    setBusy(action);
    setResult(null);
    const data = await invoke({
      action, org_id: orgId, credential: { type: credType, value: secret.trim() },
      ...(name.trim() ? { name: name.trim() } : {}),
      ...(action === 'sync' ? { starting_date: start, ending_date: end } : {}),
    });
    setResult({ action, data });
    setBusy(null);
    setVersion((v) => v + 1);
  };

  const r = result?.data;
  const failed = !!r?.error;
  const status = (s: string) => STATUS_LABELS[s] ?? { text: s, tone: 'neutral' as Tone };

  return (
    <div className="space-y-6">
      <PageHeader
        eyebrow="Data sources"
        title="Anthropic"
        description="Connect your Claude Console or Claude Enterprise organization to pull daily token usage and reported cost per key, workspace and person."
      />

      {!setup.loading && <SetupChecklist {...setup} setScreen={setScreen} currentScreen="anthropic-connect" />}

      <div className="grid grid-cols-1 gap-4 lg:grid-cols-5">
        <Panel className="lg:col-span-3" title="Credential" description="Used for this session only">
          <div className="space-y-4">
            <div role="radiogroup" aria-label="Credential type" className="inline-flex rounded-lg bg-surface-container-high p-0.5">
              {([['api_key', 'API key'], ['oauth_token', 'OAuth token']] as const).map(([v, label]) => (
                <button key={v} type="button" role="radio" aria-checked={credType === v} onClick={() => setCredType(v)}
                  className={`h-8 rounded-md px-3 text-label-md font-medium transition-colors ${credType === v ? 'bg-surface-container text-on-surface shadow-[var(--shadow-panel)]' : 'text-on-surface-variant hover:text-on-surface'}`}>
                  {label}
                </button>
              ))}
            </div>

            <div className="grid grid-cols-1 gap-3 md:grid-cols-5">
              <label className="md:col-span-3">
                <span className={fieldLabel}>Key or token</span>
                <span className="relative block">
                  <KeyRound aria-hidden className="pointer-events-none absolute left-3 top-1/2 size-4 -translate-y-1/2 text-outline" />
                  <input type="password" value={secret} onChange={(e) => setSecret(e.target.value)} autoComplete="off" spellCheck={false}
                    placeholder={credType === 'api_key' ? 'sk-ant-…' : 'OAuth bearer token'}
                    className={`${input} pl-9 font-mono`} />
                </span>
              </label>
              <label className="md:col-span-2">
                <span className={fieldLabel}>Name (optional)</span>
                <input value={name} onChange={(e) => setName(e.target.value)} placeholder="Detected from the organization" className={input} />
              </label>
            </div>

            <p className="flex items-start gap-2 text-body-sm text-on-surface-variant">
              <Lock aria-hidden className="mt-0.5 size-4 shrink-0 text-positive" />
              <span>Peek does not store this key. It is sent for each action and kept only while this page is open; Peek saves a fingerprint (<code className="font-mono text-label-sm">sk-ant-admin01-…1234</code>) to recognise the connection.</span>
            </p>

            <div className="flex flex-wrap items-end gap-3 border-t border-outline-variant pt-4">
              <button type="button" onClick={() => void run('probe')} disabled={!secret.trim() || !!busy || !orgId} className={btn.secondary}>
                {busy === 'probe' ? <RefreshCw aria-hidden className="size-4 animate-spin" /> : <Activity aria-hidden className="size-4" />}
                {busy === 'probe' ? 'Testing…' : 'Test connection'}
              </button>
              <div className="flex flex-1 flex-wrap items-end justify-end gap-3">
              <label>
                <span className={fieldLabel}>From</span>
                <input type="date" value={start} onChange={(e) => { setDatesTouched(true); setStart(e.target.value); }} min="2026-01-01" className={`${input} w-40`} />
              </label>
              <label>
                <span className={fieldLabel}>To</span>
                <input type="date" value={end} onChange={(e) => { setDatesTouched(true); setEnd(e.target.value); }} min="2026-01-01" className={`${input} w-40`} />
              </label>
              <button type="button" onClick={() => void run('sync')} disabled={!secret.trim() || !!busy || !orgId || !start || !end} className={btn.primary}>
                <RefreshCw aria-hidden className={`size-4 ${busy === 'sync' ? 'animate-spin' : ''}`} />
                {busy === 'sync' ? 'Syncing…' : 'Sync usage and cost'}
              </button>
              </div>
              {invoicePeriod && !datesTouched && (
                <p className="w-full text-right text-label-sm text-on-surface-variant">Matches your invoice period, {formatPeriod(invoicePeriod.start, invoicePeriod.end)}</p>
              )}
            </div>
          </div>
        </Panel>

        <Panel className="lg:col-span-2" title="What Peek needs">
          <dl className="space-y-3 text-body-sm">
            <div>
              <dt className="font-medium text-on-surface">Claude Console (API)</dt>
              <dd className="text-on-surface-variant">An Admin API key (<code className="font-mono text-label-sm">sk-ant-admin01-…</code>) created by an organization admin in Console settings, or an OAuth token with <code className="font-mono text-label-sm">org:admin</code>. Set an expiry of 90 days or less.</dd>
            </div>
            <div>
              <dt className="font-medium text-on-surface">Claude Enterprise</dt>
              <dd className="text-on-surface-variant">The primary owner turns on the Analytics API in claude.ai and creates a key with only <code className="font-mono text-label-sm">read:analytics</code> (optionally <code className="font-mono text-label-sm">read:members</code>). Peek never needs a write scope.</dd>
            </div>
          </dl>
          <ul className="mt-4 space-y-2.5 border-t border-outline-variant pt-4 text-body-sm">
            <Assurance icon={Lock} text="The key is never stored, only its fingerprint" />
            <Assurance icon={Eye} text="Read-only scopes; Peek changes nothing in Anthropic" />
            <Assurance icon={Receipt} text="Invoices stay the authority for money: reported cost is a measure, never added to spend" />
          </ul>
        </Panel>
      </div>

      {result && r && (
        <div aria-live="polite">
          <Panel
            title={result.action === 'probe' ? 'Connection test' : 'Sync'}
            description={[r.organization?.name, r.family ? FAMILY_LABELS[r.family] ?? r.family : null].filter(Boolean).join(' · ') || undefined}
            actions={failed
              ? <StatusBadge tone="negative">Failed</StatusBadge>
              : result.action === 'probe' ? <StatusBadge tone="positive">Done</StatusBadge>
                : <StatusBadge tone={status(r.status ?? '').tone}>{status(r.status ?? '').text}</StatusBadge>}
          >
            <div className="space-y-4">
              {r.fingerprint && <p className="text-body-sm text-on-surface-variant">Key fingerprint <span className="font-mono text-on-surface">{r.fingerprint}</span></p>}
              {r.error && (
                <InlineAlert tone="negative" title={r.error}>
                  {r.detail && <>Anthropic said: {r.detail}</>}
                </InlineAlert>
              )}
              {!r.error && r.detail && <p className="text-body-sm text-on-surface-variant">Anthropic said: {r.detail}</p>}

              {r.capabilities && (
                <ul className="divide-y divide-outline-variant rounded-lg border border-outline-variant">
                  {r.capabilities.map((c) => (
                    <li key={c.adapter} className="flex flex-wrap items-center justify-between gap-2 px-4 py-2.5 text-body-sm">
                      <span className="text-on-surface">{ADAPTER_LABELS[c.adapter] ?? c.adapter}</span>
                      <span className="flex items-center gap-3">
                        <span className="text-label-sm text-on-surface-variant">{c.note ?? (c.http_status ? `HTTP ${c.http_status}` : '')}</span>
                        <StatusBadge tone={status(c.status).tone}>{status(c.status).text}</StatusBadge>
                      </span>
                    </li>
                  ))}
                </ul>
              )}

              {result.action === 'sync' && !failed && (
                <>
                  <dl className="grid grid-cols-2 gap-x-6 gap-y-4 md:grid-cols-4">
                    <Stat label="Period" value={`${formatDate(r.window_start)} – ${formatDate(r.window_end)}`} small />
                    <Stat label="Usage rows" value={r.rows?.consumption ?? 0} />
                    {r.rows?.activity ? <Stat label="Activity rows" value={r.rows.activity} /> : null}
                    {r.rows?.summaries ? <Stat label="Seat summary days" value={r.rows.summaries} /> : null}
                    <Stat label="Complete through" value={fmtTime(r.complete_through ?? null)} small />
                    {SUMMARY_KEYS.filter((k) => typeof r[k] === 'number' && r[k] !== 0).map((k) => (
                      <Stat key={k} label={sentence(k)} value={r[k] as number} />
                    ))}
                  </dl>
                  {r.status === 'unchanged' && (
                    <p className="text-body-sm text-on-surface-variant">Anthropic returned exactly the same data as the last sync, so nothing changed.</p>
                  )}
                  <RunTable runs={r.runs ?? []} />
                  {(r.warnings ?? []).length > 0 && (
                    <InlineAlert tone="warning" title="Warnings">
                      <ul className="space-y-0.5">{(r.warnings ?? []).map((w, i) => <li key={i}>{w}</li>)}</ul>
                    </InlineAlert>
                  )}
                </>
              )}
            </div>
          </Panel>
        </div>
      )}

      <div className="grid grid-cols-1 gap-4 lg:grid-cols-5">
        <Panel className="lg:col-span-2" title="Connections">
          {connectors.length === 0 ? (
            <EmptyState compact icon={Plug} title="No Anthropic organization connected yet">Test a key above to add one.</EmptyState>
          ) : (
            <ul className="divide-y divide-outline-variant">
              {connectors.map((c) => (
                <li key={c.id} className="space-y-1 py-3 first:pt-0 last:pb-0 text-body-sm">
                  <div className="flex items-center justify-between gap-2">
                    <span className="font-medium text-on-surface">{c.name}</span>
                    <StatusBadge tone={status(c.status).tone}>{status(c.status).text}</StatusBadge>
                  </div>
                  <div className="text-label-sm text-on-surface-variant">
                    {FAMILY_LABELS[c.family] ?? c.family} · <span className="font-mono">{c.key_fingerprint}</span>
                  </div>
                  <div className="text-label-sm text-on-surface-variant">
                    Last sync {fmtTime(c.last_sync_at)} · complete through {fmtTime(c.complete_through)}
                  </div>
                </li>
              ))}
            </ul>
          )}
        </Panel>

        <Panel className="lg:col-span-3" title="Recent sync runs">
          {runs.length === 0 ? (
            <EmptyState compact icon={History} title="No syncs yet" />
          ) : (
            <div className="-mx-5 overflow-x-auto px-5">
              <table className={`${table.root} min-w-[30rem]`}>
                <thead className={table.head}>
                  <tr><th className={`${table.th} text-left`}>Data</th><th className={`${table.th} text-left`}>Window</th><th className={`${table.th} text-right`}>Rows</th><th className={`${table.th} text-right`}>Status</th></tr>
                </thead>
                <tbody>
                  {runs.map((s) => (
                    <tr key={s.id} className={table.row}>
                      <td className={`${table.td} text-on-surface`}>{ADAPTER_LABELS[s.adapter] ?? s.adapter}</td>
                      <td className={`${table.td} num text-label-sm text-on-surface-variant`}>{s.window_start} → {s.window_end}</td>
                      <td className={`${table.td} num text-right text-on-surface`}>{s.rows_read}</td>
                      <td className={`${table.td} text-right`}>
                        {s.status === 'ok' ? <StatusBadge tone="positive">OK</StatusBadge> : <StatusBadge tone={status(s.status).tone}>{status(s.status).text}</StatusBadge>}
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          )}
        </Panel>
      </div>
    </div>
  );
};

const sentence = (k: string) => { const t = k.replace(/_/g, ' '); return t[0].toUpperCase() + t.slice(1); };

const Assurance: React.FC<{ icon: LucideIcon; text: string }> = ({ icon: Icon, text }) => (
  <li className="flex items-start gap-2.5 text-on-surface-variant">
    <Icon aria-hidden className="mt-0.5 size-4 shrink-0 text-primary" />
    <span>{text}</span>
  </li>
);

const Stat: React.FC<{ label: string; value: React.ReactNode; small?: boolean }> = ({ label, value, small }) => (
  <div className="min-w-0">
    <dt className="text-label-sm text-on-surface-variant">{label}</dt>
    <dd className={`num break-words font-semibold text-on-surface ${small ? 'text-body-md' : 'text-headline-md'}`}>{value}</dd>
  </div>
);

const RunTable: React.FC<{ runs: AdapterRun[] }> = ({ runs }) =>
  runs.length === 0 ? null : (
    <div className="overflow-x-auto">
      <table className={`${table.root} min-w-[30rem]`}>
        <thead className={table.head}>
          <tr><th className={`${table.th} text-left`}>Data</th><th className={`${table.th} text-left`}>Window</th><th className={`${table.th} text-right`}>Pages</th><th className={`${table.th} text-right`}>Rows</th><th className={`${table.th} text-right`}>Status</th></tr>
        </thead>
        <tbody>
          {runs.map((x, i) => (
            <tr key={i} className={table.row}>
              <td className={`${table.td} text-on-surface`}>{ADAPTER_LABELS[x.adapter] ?? x.adapter}</td>
              <td className={`${table.td} num text-label-sm text-on-surface-variant`}>{x.window_start} → {x.window_end}</td>
              <td className={`${table.td} num text-right`}>{x.pages}</td>
              <td className={`${table.td} num text-right`}>{x.rows_read}</td>
              <td className={`${table.td} text-right`} title={x.error?.message}>
                {x.status === 'ok' ? <StatusBadge tone="positive">OK</StatusBadge> : <StatusBadge tone="negative">{`Failed${x.error ? ` (${x.error.kind})` : ''}`}</StatusBadge>}
              </td>
            </tr>
          ))}
        </tbody>
      </table>
    </div>
  );
