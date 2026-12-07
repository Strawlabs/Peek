import React, { useEffect, useState } from 'react';
import { useAppState } from '../context/StateContext';
import { supabase } from '../lib/supabase';

// Connect a Claude Console or Claude Enterprise organization and sync its
// usage and cost through the anthropic-sync edge function. An Enterprise
// organization can add a second, Compliance key for groups and the Activity
// Feed (metadata only: never chats, files or transcripts). Owners and admins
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
  rows?: { usage?: number; costs?: number; attribution?: number; activity?: number; summaries?: number;
          groups?: number; group_members?: number; activities?: number };
  directory?: Record<string, unknown> | null;
  activity_window?: { since: string; until: string } | null;
  checks?: CheckResult[];
  [key: string]: unknown;
}
interface CheckResult {
  check: string; window_start: string; window_end: string; status: string; mismatch_count: number; note: string | null;
}
// A check result is not a capability: 'ok' means the figures reconcile.
const CHECK_STATUS: Record<string, { text: string; tone: string }> = {
  ok: { text: 'Reconciles', tone: 'text-emerald-400' },
  mismatch: { text: 'Does not reconcile', tone: 'text-rose-400' },
  not_run: { text: 'Not run', tone: 'text-amber-300' },
};
const CHECK_LABELS: Record<string, string> = {
  cost_type_vs_combined: 'Cost components add up to the combined cost',
  actor_vs_primary: 'Actor attribution adds up to the primary pull',
};
interface ConnectorRow {
  id: string; name: string; family: string; key_fingerprint: string; status: string;
  last_probe_at: string | null; last_sync_at: string | null; complete_through: string | null; capabilities: Capability[];
}
interface SyncRunRow {
  id: string; adapter: string; window_start: string; window_end: string; status: string; rows_read: number; created_at: string;
}

const ADAPTER_LABELS: Record<string, string> = {
  analytics_usage: 'Usage (tokens, requests)',
  analytics_cost: 'Cost by component (USD, reported)',
  analytics_cost_combined: 'Combined cost (check only)',
  actor_usage: 'Usage by actor (attribution only)',
  actor_cost: 'Cost by actor (attribution only)',
  enterprise_activity: 'Enterprise user activity',
  enterprise_summaries: 'Enterprise seats and active users',
  organization_info: 'Organization name',
  directory_members: 'Members (read:members)',
  directory_groups: 'RBAC groups (read:rbac_groups)',
  directory_group_members: 'Group members (read:rbac_groups)',
  compliance_organizations: 'Organizations (read:compliance_org_data)',
  compliance_activities: 'Activity Feed, metadata only (read:compliance_activities)',
};
const STATUS_LABELS: Record<string, { text: string; tone: string }> = {
  ok: { text: 'Available', tone: 'text-emerald-400' },
  forbidden: { text: 'No access', tone: 'text-rose-400' },
  not_available: { text: 'Not offered for this org type', tone: 'text-outline' },
  unauthorized: { text: 'Key rejected', tone: 'text-rose-400' },
  hipaa_unsupported: { text: 'Unavailable (HIPAA org)', tone: 'text-amber-300' },
  error: { text: 'Error', tone: 'text-rose-400' },
  failed: { text: 'Failed', tone: 'text-rose-400' },
  unchanged: { text: 'Unchanged', tone: 'text-on-surface-variant' },
  connected: { text: 'Connected', tone: 'text-emerald-400' },
  limited: { text: 'Limited', tone: 'text-amber-300' },
};
const FAMILY_LABELS: Record<string, string> = {
  anthropic_console: 'Claude Console (API)', claude_enterprise: 'Claude Enterprise', claude_compliance: 'Claude Enterprise Compliance',
};
const SUMMARY_KEYS = ['consumption_new', 'consumption_unchanged', 'consumption_revised', 'cost_new', 'cost_unchanged', 'cost_revised',
  'attribution_new', 'attribution_revised', 'older_mapping_superseded', 'export_rows_superseded', 'new_unmatched_identities', 'summary_days',
  'members_new', 'members_removed', 'groups_new', 'groups_removed', 'memberships_new', 'memberships_ended',
  'activities_new', 'activities_already_loaded'];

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

export const AnthropicConnectScreen: React.FC = () => {
  const { currentOrganization } = useAppState();
  const orgId = currentOrganization.id;
  const range = previousMonth();
  const [credType, setCredType] = useState<'api_key' | 'oauth_token'>('api_key');
  const [kind, setKind] = useState<'analytics' | 'compliance'>('analytics');
  const [secret, setSecret] = useState('');
  const [name, setName] = useState('');
  const [start, setStart] = useState(range.start);
  const [end, setEnd] = useState(range.end);
  const [busy, setBusy] = useState<'probe' | 'sync' | null>(null);
  const [result, setResult] = useState<{ action: 'probe' | 'sync'; data: ActionResult } | null>(null);
  const [connectors, setConnectors] = useState<ConnectorRow[]>([]);
  const [runs, setRuns] = useState<SyncRunRow[]>([]);
  const [version, setVersion] = useState(0);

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
      action, org_id: orgId, credential: { type: kind === 'compliance' ? 'api_key' : credType, value: secret.trim() }, kind,
      ...(name.trim() ? { name: name.trim() } : {}),
      // The Activity Feed is read incrementally from the last stored record.
      ...(action === 'sync' && kind === 'analytics' ? { starting_date: start, ending_date: end } : {}),
    });
    setResult({ action, data });
    setBusy(null);
    setVersion((v) => v + 1);
  };

  const r = result?.data;
  const failed = !!r?.error;
  // An Enterprise sync also returns the members load; show its counts too.
  const summary: Record<string, unknown> = { ...(r ?? {}), ...((r?.directory as Record<string, unknown> | null) ?? {}) };

  return (
    <div className="space-y-6">
      <header className="mb-8">
        <nav className="flex items-center gap-2 text-body-sm text-on-surface-variant mb-2">
          <span>Pilot</span>
          <span className="material-symbols-outlined text-[14px]">chevron_right</span>
          <span className="text-primary font-bold">Connect Anthropic</span>
        </nav>
        <h2 className="font-headline-lg text-headline-lg text-on-surface">Connect Anthropic</h2>
        <p className="font-body-md text-body-md text-on-surface-variant mt-1">
          Pull daily token usage and reported cost from the Claude Console or Claude Enterprise Usage and Cost Analytics API,
          plus Enterprise seat activity. Invoices stay the authority for money: reported cost is a measure, never added to spend.
        </p>
      </header>

      <section className="glass-card rounded-xl p-6 space-y-4">
        <div className="grid grid-cols-1 md:grid-cols-2 gap-4 text-body-sm text-on-surface-variant">
          <div className="bg-surface-container rounded-lg p-4 border border-outline-variant">
            <div className="font-bold text-on-surface mb-1">Claude Console (API)</div>
            An Admin API key (<code>sk-ant-admin01-…</code>) created by an organization admin in Console settings, or an OAuth token with
            <code> org:admin</code>. Set an expiry of 90 days or less.
          </div>
          <div className="bg-surface-container rounded-lg p-4 border border-outline-variant">
            <div className="font-bold text-on-surface mb-1">Claude Enterprise</div>
            The primary owner turns on the Analytics API in claude.ai and creates a key with only <code>read:analytics</code>
            {' '}(add <code>read:members</code> to attribute usage to people). Peek never needs a write scope.
          </div>
          <div className="md:col-span-2 bg-surface-container rounded-lg p-4 border border-outline-variant">
            <div className="font-bold text-on-surface mb-1">Claude Enterprise Compliance (optional, second key)</div>
            For teams and the Activity Feed, create a key for <em>all organizations</em> with <code>read:compliance_activities</code>,
            <code> read:rbac_groups</code> and <code>read:compliance_org_data</code>. Do <strong>not</strong> add
            <code> read:compliance_user_data</code>: Peek reads metadata only (who did what, when, and IDs), never chats, files or transcripts.
          </div>
        </div>

        <div className="grid grid-cols-1 md:grid-cols-6 gap-3 items-end">
          <label className="md:col-span-1 text-xs uppercase font-bold text-outline">
            Key type
            <select value={kind} onChange={(e) => { setKind(e.target.value as 'analytics' | 'compliance'); setResult(null); }}
              className="mt-1 w-full bg-surface-container border border-outline-variant rounded-lg px-3 py-2 text-body-sm text-on-surface normal-case font-normal">
              <option value="analytics">Usage and cost</option>
              <option value="compliance">Compliance (metadata)</option>
            </select>
          </label>
          <label className="md:col-span-1 text-xs uppercase font-bold text-outline">
            Credential
            <select value={credType} onChange={(e) => setCredType(e.target.value as 'api_key' | 'oauth_token')} disabled={kind === 'compliance'}
              className="mt-1 w-full bg-surface-container border border-outline-variant rounded-lg px-3 py-2 text-body-sm text-on-surface normal-case font-normal">
              <option value="api_key">API key</option>
              <option value="oauth_token">OAuth token</option>
            </select>
          </label>
          <label className="md:col-span-2 text-xs uppercase font-bold text-outline">
            Key or token
            <input type="password" value={secret} onChange={(e) => setSecret(e.target.value)} autoComplete="off" spellCheck={false}
              placeholder={credType === 'api_key' ? 'sk-ant-…' : 'OAuth bearer token'}
              className="mt-1 w-full bg-surface-container border border-outline-variant rounded-lg px-3 py-2 text-body-sm text-on-surface font-mono normal-case font-normal" />
          </label>
          <label className="md:col-span-2 text-xs uppercase font-bold text-outline">
            Name (optional)
            <input value={name} onChange={(e) => setName(e.target.value)} placeholder="Detected from the organization"
              className="mt-1 w-full bg-surface-container border border-outline-variant rounded-lg px-3 py-2 text-body-sm text-on-surface normal-case font-normal" />
          </label>
        </div>
        <p className="text-xs text-on-surface-variant flex items-center gap-1">
          <span className="material-symbols-outlined text-[14px]">lock</span>
          Peek does not store this key. It is sent for each action and kept only while this page is open; Peek saves a fingerprint
          (<code>sk-ant-admin01-…1234</code>) to recognise the connection.
        </p>

        <div className="flex flex-col md:flex-row gap-3 md:items-end">
          <button type="button" onClick={() => void run('probe')} disabled={!secret.trim() || !!busy || !orgId}
            className="flex items-center justify-center gap-2 border border-primary text-primary px-5 py-2 rounded-lg font-label-md text-label-md hover:bg-primary/10 disabled:opacity-50">
            <span className="material-symbols-outlined text-[18px]">network_check</span>
            {busy === 'probe' ? 'Testing…' : 'Test connection'}
          </button>
          {kind === 'analytics' && <>
          <label className="text-xs uppercase font-bold text-outline">
            From
            <input type="date" value={start} onChange={(e) => setStart(e.target.value)} min="2026-01-01"
              className="mt-1 block bg-surface-container border border-outline-variant rounded-lg px-3 py-2 text-body-sm text-on-surface" />
          </label>
          <label className="text-xs uppercase font-bold text-outline">
            To
            <input type="date" value={end} onChange={(e) => setEnd(e.target.value)} min="2026-01-01"
              className="mt-1 block bg-surface-container border border-outline-variant rounded-lg px-3 py-2 text-body-sm text-on-surface" />
          </label>
          </>}
          <button type="button" onClick={() => void run('sync')} disabled={!secret.trim() || !!busy || !orgId || !start || !end}
            className="flex items-center justify-center gap-2 bg-primary text-on-primary px-6 py-2 rounded-lg font-label-md text-label-md hover:opacity-90 disabled:opacity-50">
            <span className="material-symbols-outlined text-[18px]">sync</span>
            {busy === 'sync' ? 'Syncing…' : kind === 'compliance' ? 'Sync groups and activity' : 'Sync usage and cost'}
          </button>
        </div>
      </section>

      {result && r && (
        <section className={`glass-card rounded-xl p-6 space-y-4 border ${failed ? 'border-rose-800/40' : 'border-emerald-700/40'}`}>
          <div className="flex flex-wrap items-center gap-3">
            <span className={`material-symbols-outlined ${failed ? 'text-rose-400' : 'text-emerald-400'}`}>{failed ? 'error' : 'check_circle'}</span>
            <h3 className="font-headline-sm text-headline-sm text-on-surface">
              {result.action === 'probe' ? 'Connection test' : 'Sync'}: {failed ? 'failed' : result.action === 'probe' ? 'done' : r.status}
            </h3>
            {r.family && <span className="text-xs font-bold px-2 py-0.5 rounded bg-primary/15 text-primary">{FAMILY_LABELS[r.family] ?? r.family}</span>}
            {r.organization?.name && <span className="text-body-sm text-on-surface-variant">{r.organization.name}</span>}
            {r.fingerprint && <span className="text-xs font-mono text-outline">{r.fingerprint}</span>}
          </div>
          {r.error && <p className="text-body-sm text-rose-300">{r.error}</p>}
          {r.detail && <p className="text-xs text-on-surface-variant">Anthropic said: {r.detail}</p>}

          {r.capabilities && (
            <table className="w-full text-body-sm">
              <thead className="text-xs uppercase text-outline">
                <tr><th className="text-left py-2">Data</th><th className="text-left">Status</th><th className="text-left">Detail</th></tr>
              </thead>
              <tbody>
                {r.capabilities.map((c) => (
                  <tr key={c.adapter} className="border-t border-outline-variant/30">
                    <td className="py-2 text-on-surface">{ADAPTER_LABELS[c.adapter] ?? c.adapter}</td>
                    <td className={`font-bold ${STATUS_LABELS[c.status]?.tone ?? ''}`}>{STATUS_LABELS[c.status]?.text ?? c.status}</td>
                    <td className="text-xs text-on-surface-variant">{c.note ?? (c.http_status ? `HTTP ${c.http_status}` : '')}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          )}

          {result.action === 'sync' && !failed && (
            <>
              <div className="grid grid-cols-2 md:grid-cols-4 gap-3">
                {r.family === 'claude_compliance' ? <>
                  <Stat label="Activity window" value={r.activity_window ? `${fmtTime(r.activity_window.since)} → ${fmtTime(r.activity_window.until)}` : 'Not read'} />
                  <Stat label="Groups" value={r.rows?.groups ?? 0} />
                  <Stat label="Group members" value={r.rows?.group_members ?? 0} />
                  <Stat label="Activity records read" value={r.rows?.activities ?? 0} />
                </> : <>
                <Stat label="Period" value={`${r.window_start} → ${r.window_end}`} />
                <Stat label="Usage rows" value={r.rows?.usage ?? 0} />
                <Stat label="Cost rows" value={r.rows?.costs ?? 0} />
                </>}
                {r.rows?.attribution ? <Stat label="Attribution rows" value={r.rows.attribution} /> : null}
                {r.rows?.activity ? <Stat label="Activity rows" value={r.rows.activity} /> : null}
                {r.rows?.summaries ? <Stat label="Seat summary days" value={r.rows.summaries} /> : null}
                {r.family !== 'claude_compliance' && <Stat label="Complete through" value={fmtTime(r.complete_through ?? null)} />}
                {SUMMARY_KEYS.filter((k) => typeof summary[k] === 'number' && summary[k] !== 0).map((k) => (
                  <Stat key={k} label={k.replace(/_/g, ' ')} value={summary[k] as number} />
                ))}
              </div>
              {r.status === 'unchanged' && (
                <p className="text-body-sm text-on-surface-variant">Anthropic returned exactly the same data as the last sync, so nothing changed.</p>
              )}
              <RunTable runs={r.runs ?? []} />
              {(r.checks ?? []).length > 0 && (
                <table className="w-full text-body-sm">
                  <thead className="text-xs uppercase text-outline">
                    <tr><th className="text-left py-2">Reconciliation</th><th className="text-left">Window</th><th className="text-left">Result</th></tr>
                  </thead>
                  <tbody>
                    {(r.checks ?? []).map((c) => (
                      <tr key={`${c.check}-${c.window_start}`} className="border-t border-outline-variant/30">
                        <td className="py-2 text-on-surface">{CHECK_LABELS[c.check] ?? c.check}</td>
                        <td className="text-xs text-on-surface-variant">{c.window_start} → {c.window_end}</td>
                        <td className={`font-bold ${CHECK_STATUS[c.status]?.tone ?? ''}`}>
                          {CHECK_STATUS[c.status]?.text ?? c.status}
                          {c.mismatch_count ? ` (${c.mismatch_count})` : ''}
                          {c.note ? <span className="block text-xs font-normal text-on-surface-variant">{c.note}</span> : null}
                        </td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              )}
              {(r.warnings ?? []).length > 0 && (
                <ul className="space-y-1 text-body-sm text-amber-300">
                  {(r.warnings ?? []).map((w, i) => <li key={i}>{w}</li>)}
                </ul>
              )}
            </>
          )}
        </section>
      )}

      <div className="grid grid-cols-1 lg:grid-cols-2 gap-6">
        <section className="glass-card rounded-xl p-6 space-y-3">
          <h3 className="font-headline-sm text-headline-sm text-on-surface">Connections</h3>
          {connectors.length === 0 ? (
            <p className="text-body-sm text-on-surface-variant">No Anthropic organization connected yet.</p>
          ) : (
            <ul className="space-y-2">
              {connectors.map((c) => (
                <li key={c.id} className="border-t border-outline-variant/30 pt-2 text-body-sm">
                  <div className="flex justify-between gap-2">
                    <span className="text-on-surface font-bold">{c.name}</span>
                    <span className={`font-bold ${STATUS_LABELS[c.status]?.tone ?? ''}`}>{STATUS_LABELS[c.status]?.text ?? c.status}</span>
                  </div>
                  <div className="text-xs text-on-surface-variant">
                    {FAMILY_LABELS[c.family] ?? c.family} · <span className="font-mono">{c.key_fingerprint}</span>
                  </div>
                  <div className="text-xs text-on-surface-variant">
                    Last sync {fmtTime(c.last_sync_at)} · complete through {fmtTime(c.complete_through)}
                  </div>
                </li>
              ))}
            </ul>
          )}
        </section>

        <section className="glass-card rounded-xl p-6 space-y-3">
          <h3 className="font-headline-sm text-headline-sm text-on-surface">Recent sync runs</h3>
          {runs.length === 0 ? (
            <p className="text-body-sm text-on-surface-variant">No syncs yet.</p>
          ) : (
            <table className="w-full text-body-sm">
              <thead className="text-xs uppercase text-outline">
                <tr><th className="text-left py-2">Data</th><th className="text-left">Window</th><th className="text-right">Rows</th><th className="text-right">Status</th></tr>
              </thead>
              <tbody>
                {runs.map((s) => (
                  <tr key={s.id} className="border-t border-outline-variant/30">
                    <td className="py-2 text-on-surface">{ADAPTER_LABELS[s.adapter] ?? s.adapter}</td>
                    <td className="text-xs text-on-surface-variant">{s.window_start} → {s.window_end}</td>
                    <td className="text-right text-on-surface">{s.rows_read}</td>
                    <td className={`text-right font-bold ${s.status === 'ok' ? 'text-emerald-400' : STATUS_LABELS[s.status]?.tone ?? ''}`}>
                      {s.status === 'ok' ? 'OK' : STATUS_LABELS[s.status]?.text ?? s.status}
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          )}
        </section>
      </div>
    </div>
  );
};

const Stat: React.FC<{ label: string; value: React.ReactNode }> = ({ label, value }) => (
  <div className="bg-surface-container rounded-lg p-3 border border-outline-variant">
    <div className="text-[11px] uppercase font-bold text-outline">{label}</div>
    <div className="text-body-md font-bold text-on-surface break-words">{value}</div>
  </div>
);

const RunTable: React.FC<{ runs: AdapterRun[] }> = ({ runs }) =>
  runs.length === 0 ? null : (
    <table className="w-full text-body-sm">
      <thead className="text-xs uppercase text-outline">
        <tr><th className="text-left py-2">Data</th><th className="text-left">Window</th><th className="text-right">Pages</th><th className="text-right">Rows</th><th className="text-right">Status</th></tr>
      </thead>
      <tbody>
        {runs.map((x, i) => (
          <tr key={i} className="border-t border-outline-variant/30">
            <td className="py-2 text-on-surface">{ADAPTER_LABELS[x.adapter] ?? x.adapter}</td>
            <td className="text-xs text-on-surface-variant">{x.window_start} → {x.window_end}</td>
            <td className="text-right">{x.pages}</td>
            <td className="text-right">{x.rows_read}</td>
            <td className={`text-right font-bold ${x.status === 'ok' ? 'text-emerald-400' : 'text-rose-400'}`} title={x.error?.message}>
              {x.status === 'ok' ? 'OK' : `Failed${x.error ? ` (${x.error.kind})` : ''}`}
            </td>
          </tr>
        ))}
      </tbody>
    </table>
  );
