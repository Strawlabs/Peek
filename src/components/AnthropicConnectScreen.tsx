import React, { useEffect, useState } from 'react';
import { useAppState } from '../context/StateContext';
import { supabase } from '../lib/supabase';
import type { LucideIcon } from 'lucide-react';
import { Activity, BellRing, Check, ChevronRight, Eye, History, KeyRound, ListChecks, Lock, Pause, Play, Plug, Receipt, RefreshCw, ShieldCheck, Stethoscope, Unplug, X } from 'lucide-react';
import { formatDate, formatPeriod } from '../lib/format';
import { EmptyState, InlineAlert, PageHeader, Panel, StatusBadge, type Tone } from './ui';
import { btn, fieldLabel, input, table } from './ui/styles';
import { SetupChecklist } from './SetupChecklist';
import { useSetupProgress } from '../lib/useSetupProgress';
import {
  alertBadge, keyExpired, TASK_KIND, TASK_STATUS, hasOpenTasks, historyLabel, historyProgress, scheduleSummary, syncNowWindow,
  type IngestAlertRow, type IngestTaskRow, type PausedReason, type ScheduleState,
} from '../lib/ingestSchedule';
import {
  ADAPTER_STATE, EXPIRY_WARN_DAYS, adapterHealth, connectSteps, connectorHealth, daysUntil,
  type Capability, type ConnectStep, type HealthRun,
} from '../lib/connectorHealth';

// Connect a Claude Console or Claude Enterprise organization and sync its
// usage and cost through the anthropic-sync edge function. An Enterprise
// organization can add a second, Compliance key for groups and the Activity
// Feed (metadata only: never chats, files or transcripts). Owners and admins
// only (the function and RLS enforce this too).
//
// Test and sync keep the key in this page's memory only: it is sent over
// HTTPS for each action. "Keep connected" instead hands it once to the
// credential-intake function, which stores it encrypted (envelope encryption
// under a Cloud KMS key that only the ingestion worker can use) so Peek can
// refresh on a schedule. Storing needs a sign-in in the last 5 minutes.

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
  /** The connection a refused Claude Enterprise key most likely belongs to. */
  existing?: { id: string | null; name: string; fingerprint: string | null };
  [key: string]: unknown;
}
interface CheckResult {
  check: string; window_start: string; window_end: string; status: string; mismatch_count: number; note: string | null;
}
// A check result is not a capability: 'ok' means the figures reconcile.
const CHECK_STATUS: Record<string, { text: string; tone: Tone }> = {
  ok: { text: 'Reconciles', tone: 'positive' },
  mismatch: { text: 'Does not reconcile', tone: 'negative' },
  not_run: { text: 'Not run', tone: 'warning' },
};
const CHECK_LABELS: Record<string, string> = {
  cost_type_vs_combined: 'Cost components add up to the combined cost',
  actor_vs_primary: 'Actor attribution adds up to the primary pull',
};
interface ConnectorRow {
  id: string; name: string; family: string; key_fingerprint: string; status: string;
  last_probe_at: string | null; last_sync_at: string | null; complete_through: string | null; capabilities: Capability[];
  credential_status: 'none' | 'stored' | 'revoked'; credential_version: number | null;
  credential_stored_at: string | null; credential_expires_at: string | null;
  schedule_state: ScheduleState; schedule_paused_reason: PausedReason | null; next_run_at: string | null;
}
interface SyncRunRow {
  id: string; connector_id: string; adapter: string; window_start: string; window_end: string; status: string; rows_read: number; created_at: string;
}

const ADAPTER_LABELS: Record<string, string> = {
  admin_api_keys: 'API keys (names, expiry)',
  admin_workspaces: 'Workspaces (names)',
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
const FAMILY_LABELS: Record<string, string> = {
  anthropic_console: 'Claude Console (API)', claude_enterprise: 'Claude Enterprise', claude_compliance: 'Claude Enterprise Compliance',
};
const SUMMARY_KEYS = ['consumption_new', 'consumption_unchanged', 'consumption_revised', 'cost_new', 'cost_unchanged', 'cost_revised',
  'attribution_new', 'attribution_revised', 'no_longer_reported', 'older_mapping_superseded', 'export_rows_superseded', 'new_unmatched_identities', 'summary_days',
  'members_new', 'members_removed', 'groups_new', 'groups_removed', 'memberships_new', 'memberships_ended',
  'activities_new', 'activities_already_loaded'];

function previousMonth(): { start: string; end: string } {
  const now = new Date();
  const first = new Date(Date.UTC(now.getUTCFullYear(), now.getUTCMonth() - 1, 1));
  const last = new Date(Date.UTC(now.getUTCFullYear(), now.getUTCMonth(), 0));
  return { start: first.toISOString().slice(0, 10), end: last.toISOString().slice(0, 10) };
}
const fmtTime = (iso: string | null) => (iso ? new Date(iso).toLocaleString() : '—');

async function invoke(body: Record<string, unknown>, fn = 'anthropic-sync'): Promise<ActionResult> {
  const { data, error } = await supabase.functions.invoke(fn, { body });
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
  const [kind, setKind] = useState<'analytics' | 'compliance'>('analytics');
  const [credType, setCredType] = useState<'api_key' | 'oauth_token'>('api_key');
  const [secret, setSecret] = useState('');
  const [name, setName] = useState('');
  const [start, setStart] = useState(range.start);
  const [end, setEnd] = useState(range.end);
  const [busy, setBusy] = useState<'probe' | 'sync' | 'store' | null>(null);
  const [result, setResult] = useState<{ action: 'probe' | 'sync' | 'store'; data: ActionResult } | null>(null);
  const [expiresOn, setExpiresOn] = useState('');
  const [tomorrow] = useState(() => new Date(Date.now() + 86_400_000).toISOString().slice(0, 10));
  // Store the key for this existing connection (rotation) instead of a new one.
  const [replaceId, setReplaceId] = useState<string | null>(null);
  // Storing a key needs a recent sign-in: ask for the password, then retry.
  const [reauth, setReauth] = useState<{ password: string; error: string | null; busy: boolean } | null>(null);
  const [revoking, setRevoking] = useState<string | null>(null);
  const [confirmRevoke, setConfirmRevoke] = useState<string | null>(null);
  const [connectors, setConnectors] = useState<ConnectorRow[]>([]);
  const [runs, setRuns] = useState<SyncRunRow[]>([]);
  const [version, setVersion] = useState(0);
  const [tasks, setTasks] = useState<IngestTaskRow[]>([]);
  // History windows are read on their own: the latest tasks soon fill up with scheduled refreshes.
  const [history, setHistory] = useState<IngestTaskRow[]>([]);
  const [alerts, setAlerts] = useState<IngestAlertRow[]>([]);
  // Re-reads connectors, tasks and alerts only (not the setup checklist) while tasks are open.
  const [pollTick, setPollTick] = useState(0);
  const [scheduleBusy, setScheduleBusy] = useState<string | null>(null);
  const [scheduleMsg, setScheduleMsg] = useState<{ connectorId: string; text: string; tone: Tone } | null>(null);
  // The connection the health panel shows; after "Keep connected" it follows the stored one.
  const [selectedId, setSelectedId] = useState<string | null>(null);
  const [healthRuns, setHealthRuns] = useState<HealthRun[]>([]);
  // The connection stored by this page's connect flow, followed through history loading.
  const [flowId, setFlowId] = useState<string | null>(null);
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
          .select('id, name, family, key_fingerprint, status, last_probe_at, last_sync_at, complete_through, capabilities, credential_status, credential_version, credential_stored_at, credential_expires_at, schedule_state, schedule_paused_reason, next_run_at')
          .eq('org_id', orgId).eq('provider', 'anthropic').order('created_at'),
        supabase.from('sync_run')
          .select('id, connector_id, adapter, window_start, window_end, status, rows_read, created_at')
          .eq('org_id', orgId).order('created_at', { ascending: false }).limit(12),
        supabase.from('ingest_task')
          .select('id, connector_id, kind, status, window_start, window_end, attempts, max_attempts, run_after, finished_at, created_at, last_error')
          // Connector tasks only: org-level re-allocation tasks have no connector.
          .eq('org_id', orgId).neq('kind', 'allocate').order('created_at', { ascending: false }).limit(100),
        supabase.from('ingest_task')
          .select('id, connector_id, kind, status, window_start, window_end, attempts, max_attempts, run_after, finished_at, created_at, last_error')
          .eq('org_id', orgId).eq('kind', 'backfill').limit(1000),
        supabase.from('ingest_alert')
          .select('id, connector_id, kind, severity, message, created_at, resolved_at')
          // Open alerts first, then the most recent.
          .eq('org_id', orgId).order('resolved_at', { ascending: false, nullsFirst: true })
          .order('created_at', { ascending: false }).limit(8),
      ]).then(([c, r, t, h, a]) => {
        if (!live) return;
        setConnectors((c.data ?? []) as ConnectorRow[]);
        setRuns((r.data ?? []) as SyncRunRow[]);
        setTasks((t.data ?? []) as IngestTaskRow[]);
        setHistory((h.data ?? []) as IngestTaskRow[]);
        setAlerts((a.data ?? []) as IngestAlertRow[]);
      });
    }
    return () => { live = false; };
  }, [orgId, version, pollTick]);

  const selected = connectors.find((c) => c.id === selectedId) ?? connectors[0] ?? null;
  // Recent runs of every connection, so each one's verdict sees its own failures.
  useEffect(() => {
    let live = true;
    if (orgId) {
      void supabase.from('sync_run')
        .select('connector_id, adapter, status, window_start, window_end, rows_read, data_refreshed_at, created_at, error')
        .eq('org_id', orgId).order('created_at', { ascending: false }).limit(500)
        .then(({ data }) => { if (live) setHealthRuns((data ?? []) as HealthRun[]); });
    }
    return () => { live = false; };
  }, [orgId, version, pollTick]);

  // While history or a sync is queued or running, refresh the view every 15 s.
  const polling = hasOpenTasks(tasks);
  useEffect(() => {
    if (!polling) return;
    const h = setInterval(() => setPollTick((n) => n + 1), 15_000);
    return () => clearInterval(h);
  }, [polling]);

  const requestSync = async (c: ConnectorRow) => {
    const today = new Date().toISOString().slice(0, 10);
    const w = c.family === 'claude_compliance' ? null : syncNowWindow(start, end, today);
    if (c.family !== 'claude_compliance' && !w) {
      setScheduleMsg({ connectorId: c.id, text: 'Choose a sync window that starts on or before today.', tone: 'warning' });
      return;
    }
    setScheduleBusy(c.id);
    const { error } = await supabase.rpc('ingest_request_sync', {
      p_org_id: orgId, p_connector_id: c.id, p_start: w?.start ?? null, p_end: w?.end ?? null,
    });
    setScheduleBusy(null);
    setScheduleMsg(error
      ? { connectorId: c.id, text: sentenceCase(error.message), tone: 'negative' }
      : { connectorId: c.id, text: w ? `Queued: ${w.start} to ${w.end}. It runs ahead of the schedule.` : 'Queued. It runs ahead of the schedule.', tone: 'positive' });
    setPollTick((n) => n + 1);
  };

  const setSchedule = async (c: ConnectorRow, active: boolean) => {
    setScheduleBusy(c.id);
    const { error } = await supabase.rpc('ingest_set_schedule', { p_org_id: orgId, p_connector_id: c.id, p_active: active });
    setScheduleBusy(null);
    setScheduleMsg(error ? { connectorId: c.id, text: sentenceCase(error.message), tone: 'negative' } : null);
    setPollTick((n) => n + 1);
  };

  const run = async (action: 'probe' | 'sync') => {
    if (!secret.trim()) return;
    setBusy(action);
    setResult(null);
    const data = await invoke({
      action, org_id: orgId, credential: { type: kind === 'compliance' ? 'api_key' : credType, value: secret.trim() }, kind,
      ...(name.trim() ? { name: name.trim() } : {}),
      ...(action === 'probe' && replaceId ? { connector_id: replaceId } : {}),
      // The Activity Feed is read incrementally from the last stored record.
      ...(action === 'sync' && kind === 'analytics' ? { starting_date: start, ending_date: end } : {}),
    });
    setResult({ action, data });
    setBusy(null);
    setVersion((v) => v + 1);
  };

  const store = async () => {
    if (!secret.trim()) return;
    setBusy('store');
    setResult(null);
    const data = await invoke({
      action: 'store', org_id: orgId, kind,
      credential: { type: kind === 'compliance' ? 'api_key' : credType, value: secret.trim() },
      ...(name.trim() ? { name: name.trim() } : {}),
      // The end of the chosen day where the user is, so it shows as that date to them.
      ...(expiresOn ? { expires_at: new Date(`${expiresOn}T23:59:59`).toISOString() } : {}),
      ...(replaceId ? { connector_id: replaceId } : {}),
    }, 'credential-intake');
    setBusy(null);
    if (data.code === 'reauth_required') {
      setReauth({ password: '', error: null, busy: false });
      return;
    }
    setResult({ action: 'store', data });
    if (!data.error) {
      setSecret('');
      setReplaceId(null);
      if (typeof data.connector_id === 'string') { setSelectedId(data.connector_id); setFlowId(data.connector_id); }
    }
    setVersion((v) => v + 1);
  };

  const confirmPassword = async () => {
    if (!reauth?.password) return;
    setReauth({ ...reauth, busy: true, error: null });
    const { data: u } = await supabase.auth.getUser();
    const email = u.user?.email;
    const { error } = email
      ? await supabase.auth.signInWithPassword({ email, password: reauth.password })
      : { error: new Error('no email') };
    if (error) {
      setReauth({ password: '', busy: false, error: email ? 'That password is not right.' : 'Sign out and sign in again, then store the key.' });
      return;
    }
    setReauth(null);
    await store();
  };

  const revoke = async (connectorId: string) => {
    setRevoking(connectorId);
    setConfirmRevoke(null);
    const data = await invoke({ action: 'revoke', org_id: orgId, connector_id: connectorId }, 'credential-intake');
    setRevoking(null);
    setResult({ action: 'store', data: data.error ? data : { ...data, revoked: true } });
    setVersion((v) => v + 1);
  };

  const r = result?.data;
  const failed = !!r?.error;
  const existing = r?.code === 'enterprise_already_connected' ? r.existing : undefined;
  // An Enterprise sync also returns the members load; show its counts too.
  const summary: Record<string, unknown> = { ...(r ?? {}), ...((r?.directory as Record<string, unknown> | null) ?? {}) };
  const status = (s: string) => STATUS_LABELS[s] ?? { text: s, tone: 'neutral' as Tone };
  const label = (a: string) => ADAPTER_LABELS[a] ?? a;

  // The connect flow: shown while connecting (no connection yet, a key typed, or one just stored).
  const flowConnector = replaceId ? null : connectors.find((c) => c.id === flowId) ?? null;
  const probeState = result?.action === 'probe' ? (failed ? 'failed' : 'ok') : 'none';
  const steps = connectSteps({
    hasSecret: !!secret.trim(), probe: probeState, stored: flowConnector,
    history: flowConnector ? historyProgress(history, flowConnector.id) : null,
  });
  const showSteps = connectors.length === 0 || !!secret.trim() || !!flowConnector;
  // A tested key can be kept without typing it again.
  const canKeepTested = result?.action === 'probe' && !failed && !!secret.trim() && !replaceId;

  return (
    <div className="space-y-6">
      <PageHeader
        eyebrow="Data sources"
        title="Anthropic"
        description="Connect your Claude Console or Claude Enterprise organization to pull daily token usage and reported cost per key, workspace and person."
      />

      {!setup.loading && <SetupChecklist {...setup} setScreen={setScreen} currentScreen="anthropic-connect" />}

      {showSteps && <ConnectStepper steps={steps} />}

      <div className="grid grid-cols-1 gap-4 lg:grid-cols-5">
        <Panel className="lg:col-span-3" title="Credential"
          description={replaceId ? `Replacing the key of ${connectors.find((c) => c.id === replaceId)?.name ?? 'a connection'}` : 'Test or sync for this session, or keep connected'}>
          <div className="space-y-4">
            <div className="flex flex-wrap items-center gap-3">
              <div role="radiogroup" aria-label="Key type" className="inline-flex rounded-lg bg-surface-container-high p-0.5">
                {([['analytics', 'Usage and cost'], ['compliance', 'Compliance (metadata)']] as const).map(([v, label]) => (
                  <button key={v} type="button" role="radio" aria-checked={kind === v} onClick={() => { setKind(v); setResult(null); }}
                    className={`h-8 rounded-md px-3 text-label-md font-medium transition-colors ${kind === v ? 'bg-surface-container text-on-surface shadow-[var(--shadow-panel)]' : 'text-on-surface-variant hover:text-on-surface'}`}>
                    {label}
                  </button>
                ))}
              </div>
              {kind === 'analytics' && (
                <div role="radiogroup" aria-label="Credential type" className="inline-flex rounded-lg bg-surface-container-high p-0.5">
                  {([['api_key', 'API key'], ['oauth_token', 'OAuth token']] as const).map(([v, label]) => (
                    <button key={v} type="button" role="radio" aria-checked={credType === v} onClick={() => setCredType(v)}
                      className={`h-8 rounded-md px-3 text-label-md font-medium transition-colors ${credType === v ? 'bg-surface-container text-on-surface shadow-[var(--shadow-panel)]' : 'text-on-surface-variant hover:text-on-surface'}`}>
                      {label}
                    </button>
                  ))}
                </div>
              )}
            </div>

            <div className="grid grid-cols-1 gap-3 md:grid-cols-5">
              <label className="md:col-span-3">
                <span className={fieldLabel}>Key or token</span>
                <span className="relative block">
                  <KeyRound aria-hidden className="pointer-events-none absolute left-3 top-1/2 size-4 -translate-y-1/2 text-outline" />
                  <input type="password" value={secret} onChange={(e) => {
                      setSecret(e.target.value);
                      // A new key starts the flow again; a changed key invalidates its test.
                      if (e.target.value) setFlowId(null);
                      if (result?.action === 'probe') setResult(null);
                    }} autoComplete="off" spellCheck={false}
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
              <span><strong className="font-medium text-on-surface">Test</strong> and <strong className="font-medium text-on-surface">Sync</strong> keep the key in this page only; Peek saves a fingerprint (<code className="font-mono text-label-sm">sk-ant-admin01-…1234</code>) to recognise the connection. <strong className="font-medium text-on-surface">Keep connected</strong> stores it encrypted so Peek refreshes on a schedule; only Peek's ingestion service can decrypt it, and Disconnect destroys it.</span>
            </p>

            <div className="flex flex-wrap items-end gap-3 rounded-lg bg-surface-container-high/50 p-3">
              <label>
                <span className={fieldLabel}>Key expires on (optional)</span>
                <input type="date" value={expiresOn} onChange={(e) => setExpiresOn(e.target.value)} className={`${input} w-44`}
                  min={tomorrow} />
              </label>
              <button type="button" onClick={() => void store()} disabled={!secret.trim() || !!busy || !orgId} className={btn.secondary}>
                {busy === 'store' ? <RefreshCw aria-hidden className="size-4 animate-spin" /> : <ShieldCheck aria-hidden className="size-4" />}
                {busy === 'store' ? 'Storing…' : replaceId ? 'Replace key' : 'Keep connected'}
              </button>
              {replaceId && (
                <button type="button" onClick={() => setReplaceId(null)} className={btn.ghost}>Cancel replacing</button>
              )}
              <p className="w-full text-label-sm text-on-surface-variant">Set the same expiry as the key (90 days or less recommended); Peek reminds you before it ends.</p>
            </div>

            {reauth && (
              <form className="space-y-2 rounded-lg border border-outline-variant p-3" onSubmit={(e) => { e.preventDefault(); void confirmPassword(); }}>
                <p className="text-body-sm text-on-surface">Confirm your password to store a provider key.</p>
                <div className="flex flex-wrap items-end gap-3">
                  <label className="min-w-56 flex-1">
                    <span className={fieldLabel}>Your Peek password</span>
                    <input type="password" autoComplete="current-password" value={reauth.password}
                      onChange={(e) => setReauth({ ...reauth, password: e.target.value })} className={input} />
                  </label>
                  <button type="submit" disabled={!reauth.password || reauth.busy} className={btn.primary}>{reauth.busy ? 'Checking…' : 'Confirm and store'}</button>
                  <button type="button" onClick={() => setReauth(null)} className={btn.ghost}>Cancel</button>
                </div>
                {reauth.error && <p className="text-label-sm text-negative">{reauth.error}</p>}
              </form>
            )}

            <div className="flex flex-wrap items-end gap-3 border-t border-outline-variant pt-4">
              <button type="button" onClick={() => void run('probe')} disabled={!secret.trim() || !!busy || !orgId} className={btn.secondary}>
                {busy === 'probe' ? <RefreshCw aria-hidden className="size-4 animate-spin" /> : <Activity aria-hidden className="size-4" />}
                {busy === 'probe' ? 'Testing…' : 'Test connection'}
              </button>
              <div className="flex flex-1 flex-wrap items-end justify-end gap-3">
              {kind === 'analytics' && <>
              <label>
                <span className={fieldLabel}>From</span>
                <input type="date" value={start} onChange={(e) => { setDatesTouched(true); setStart(e.target.value); }} min="2026-01-01" className={`${input} w-40`} />
              </label>
              <label>
                <span className={fieldLabel}>To</span>
                <input type="date" value={end} onChange={(e) => { setDatesTouched(true); setEnd(e.target.value); }} min="2026-01-01" className={`${input} w-40`} />
              </label>
              </>}
              <button type="button" onClick={() => void run('sync')} disabled={!secret.trim() || !!busy || !orgId || !start || !end || !!replaceId}
                title={replaceId ? 'Replace the key first; Peek then syncs with it' : undefined} className={btn.primary}>
                <RefreshCw aria-hidden className={`size-4 ${busy === 'sync' ? 'animate-spin' : ''}`} />
                {busy === 'sync' ? 'Syncing…' : kind === 'compliance' ? 'Sync groups and activity' : 'Sync usage and cost'}
              </button>
              </div>
              {kind === 'analytics' && invoicePeriod && !datesTouched && (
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
              <dd className="text-on-surface-variant">The primary owner turns on the Analytics API in claude.ai and creates a key with only <code className="font-mono text-label-sm">read:analytics</code> (add <code className="font-mono text-label-sm">read:members</code> to attribute usage to people). Peek never needs a write scope.</dd>
            </div>
            <div>
              <dt className="font-medium text-on-surface">Claude Enterprise Compliance (optional, second key)</dt>
              <dd className="text-on-surface-variant">For teams and the Activity Feed, a key for <em>all organizations</em> with <code className="font-mono text-label-sm">read:compliance_activities</code>, <code className="font-mono text-label-sm">read:rbac_groups</code> and <code className="font-mono text-label-sm">read:compliance_org_data</code>. Do <strong>not</strong> add <code className="font-mono text-label-sm">read:compliance_user_data</code>: Peek reads metadata only (who did what, when, and IDs), never chats, files or transcripts.</dd>
            </div>
          </dl>
          <ul className="mt-4 space-y-2.5 border-t border-outline-variant pt-4 text-body-sm">
            <Assurance icon={Lock} text="Stored keys are encrypted with a Cloud KMS key that only Peek's ingestion service is permitted to use" />
            <Assurance icon={Eye} text="Read-only scopes; Peek changes nothing in Anthropic" />
            <Assurance icon={Receipt} text="Invoices stay the authority for money: reported cost is a measure, never added to spend" />
          </ul>
        </Panel>
      </div>

      {result && r && (
        <div aria-live="polite">
          <Panel
            title={result.action === 'probe' ? 'Connection test' : result.action === 'store' ? (r.revoked ? 'Disconnected' : 'Keep connected') : 'Sync'}
            description={[r.organization?.name, r.family ? FAMILY_LABELS[r.family] ?? r.family : null].filter(Boolean).join(' · ') || undefined}
            actions={failed
              ? <StatusBadge tone="negative">Failed</StatusBadge>
              : result.action !== 'sync' ? <StatusBadge tone="positive">Done</StatusBadge>
                : <StatusBadge tone={status(r.status ?? '').tone}>{status(r.status ?? '').text}</StatusBadge>}
          >
            <div className="space-y-4">
              {r.fingerprint && <p className="text-body-sm text-on-surface-variant">Key fingerprint <span className="font-mono text-on-surface">{r.fingerprint}</span></p>}
              {canKeepTested && (
                <div className="flex flex-wrap items-center gap-3 rounded-lg bg-surface-container-high/50 p-3">
                  <p className="min-w-56 flex-1 text-body-sm text-on-surface">Anthropic accepted the key. Keep it connected so Peek loads your history and refreshes on a schedule; you won't need to paste it again.</p>
                  <button type="button" onClick={() => void store()} disabled={!!busy || !orgId} className={btn.primary}>
                    {busy === 'store' ? <RefreshCw aria-hidden className="size-4 animate-spin" /> : <ShieldCheck aria-hidden className="size-4" />}
                    {busy === 'store' ? 'Storing…' : 'Keep connected'}
                  </button>
                </div>
              )}
              {r.error && (
                <InlineAlert tone="negative" title={r.error}>
                  {r.detail && <>Anthropic said: {r.detail}</>}
                </InlineAlert>
              )}
              {existing?.id && (
                <div className="flex flex-wrap items-center gap-3 rounded-lg bg-surface-container-high/50 p-3">
                  <p className="min-w-56 flex-1 text-body-sm text-on-surface">
                    Replacing keeps the history and stores the new key encrypted, for scheduled refresh. If the key is for a different organization, use another workspace.
                  </p>
                  <button type="button" className={btn.primary}
                    onClick={() => { setReplaceId(existing.id); setResult(null); window.scrollTo({ top: 0, behavior: 'smooth' }); }}>
                    <KeyRound aria-hidden className="size-4" /> Replace the key on {existing.name}
                  </button>
                </div>
              )}
              {result.action === 'store' && !failed && (r.revoked
                ? <p className="text-body-sm text-on-surface">The stored key was destroyed ({String(r.versions_shredded ?? 0)} version{r.versions_shredded === 1 ? '' : 's'}). Scheduled refresh has stopped; data already loaded stays. Revoke the key in Anthropic too.</p>
                : <p className="text-body-sm text-on-surface">
                    {(r.credential as { rotated?: boolean } | undefined)?.rotated
                      ? 'The new key is stored. The previous one is kept for 24 hours so a running sync can finish, then destroyed.'
                      : 'The key is stored encrypted. Peek will refresh this connection on a schedule.'}
                    {(r.credential as { expires_at?: string | null } | undefined)?.expires_at
                      ? ` It expires on ${formatDate((r.credential as { expires_at: string }).expires_at)}.` : ''}
                  </p>)}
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
                    {r.family === 'claude_compliance' ? <>
                      <Stat label="Activity window" value={r.activity_window ? `${fmtTime(r.activity_window.since)} → ${fmtTime(r.activity_window.until)}` : 'Not read'} small />
                      <Stat label="Groups" value={r.rows?.groups ?? 0} />
                      <Stat label="Group members" value={r.rows?.group_members ?? 0} />
                      <Stat label="Activity records read" value={r.rows?.activities ?? 0} />
                    </> : <>
                      <Stat label="Period" value={`${formatDate(r.window_start)} – ${formatDate(r.window_end)}`} small />
                      <Stat label="Usage rows" value={r.rows?.usage ?? 0} />
                      <Stat label="Cost rows" value={r.rows?.costs ?? 0} />
                    </>}
                    {r.rows?.attribution ? <Stat label="Attribution rows" value={r.rows.attribution} /> : null}
                    {r.rows?.activity ? <Stat label="Activity rows" value={r.rows.activity} /> : null}
                    {r.rows?.summaries ? <Stat label="Seat summary days" value={r.rows.summaries} /> : null}
                    {r.family !== 'claude_compliance' && <Stat label="Complete through" value={fmtTime(r.complete_through ?? null)} small />}
                    {SUMMARY_KEYS.filter((k) => typeof summary[k] === 'number' && summary[k] !== 0).map((k) => (
                      <Stat key={k} label={sentence(k)} value={summary[k] as number} />
                    ))}
                  </dl>
                  {r.status === 'unchanged' && (
                    <p className="text-body-sm text-on-surface-variant">Anthropic returned exactly the same data as the last sync, so nothing changed.</p>
                  )}
                  <RunTable runs={r.runs ?? []} />
                  {(r.checks ?? []).length > 0 && (
                    <div className="overflow-x-auto">
                      <table className={`${table.root} min-w-[30rem]`}>
                        <thead className={table.head}>
                          <tr><th className={`${table.th} text-left`}>Reconciliation</th><th className={`${table.th} text-left`}>Window</th><th className={`${table.th} text-right`}>Result</th></tr>
                        </thead>
                        <tbody>
                          {(r.checks ?? []).map((c) => (
                            <tr key={`${c.check}-${c.window_start}`} className={table.row}>
                              <td className={`${table.td} text-on-surface`}>
                                {CHECK_LABELS[c.check] ?? c.check}
                                {c.note ? <span className="block text-label-sm text-on-surface-variant">{c.note}</span> : null}
                              </td>
                              <td className={`${table.td} num text-label-sm text-on-surface-variant`}>{c.window_start} → {c.window_end}</td>
                              <td className={`${table.td} text-right`}>
                                <StatusBadge tone={(CHECK_STATUS[c.status] ?? status(c.status)).tone}>{`${(CHECK_STATUS[c.status] ?? status(c.status)).text}${c.mismatch_count ? ` (${c.mismatch_count})` : ''}`}</StatusBadge>
                              </td>
                            </tr>
                          ))}
                        </tbody>
                      </table>
                    </div>
                  )}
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

      {alerts.length > 0 && (
        <Panel title="Alerts" description="What Peek's background refresh needs you to know">
          <ul className="divide-y divide-outline-variant">
            {alerts.map((a) => (
              <li key={a.id} className="flex items-start gap-3 py-2.5 first:pt-0 last:pb-0 text-body-sm">
                <BellRing aria-hidden className="mt-0.5 size-4 shrink-0 text-on-surface-variant" />
                <span className={`min-w-0 flex-1 ${a.resolved_at ? 'text-on-surface-variant' : 'text-on-surface'}`}>{a.message}</span>
                <span className="shrink-0 text-label-sm text-on-surface-variant">{fmtTime(a.created_at)}</span>
                <StatusBadge tone={alertBadge(a).tone}>{alertBadge(a).label}</StatusBadge>
              </li>
            ))}
          </ul>
        </Panel>
      )}

      <div className="grid grid-cols-1 gap-4 lg:grid-cols-5">
        <Panel className="lg:col-span-2" title="Connections">
          {connectors.length === 0 ? (
            <EmptyState compact icon={Plug} title="No Anthropic organization connected yet">Test a key above to add one.</EmptyState>
          ) : (
            <ul className="-mx-2 space-y-1" aria-label="Connections">
              {connectors.map((c) => {
                const v = connectorHealth(c, history.concat(tasks), alerts, healthRuns, new Date(), label);
                const active = c.id === selected?.id;
                return (
                  <li key={c.id}>
                    <button type="button" onClick={() => setSelectedId(c.id)} aria-current={active ? 'true' : undefined}
                      className={`flex w-full items-center gap-3 rounded-lg px-2 py-2.5 text-left text-body-sm transition-colors ${active ? 'bg-surface-container-high' : 'hover:bg-surface-container-high/60'}`}>
                      <span className="min-w-0 flex-1">
                        <span className="block truncate font-medium text-on-surface">{c.name}</span>
                        <span className="block truncate text-label-sm text-on-surface-variant">
                          {FAMILY_LABELS[c.family] ?? c.family} · <span className="font-mono">{c.key_fingerprint}</span>
                        </span>
                      </span>
                      <StatusBadge tone={v.tone}>{v.label}</StatusBadge>
                      <ChevronRight aria-hidden className="size-4 shrink-0 text-outline" />
                    </button>
                  </li>
                );
              })}
            </ul>
          )}
        </Panel>

        <Panel className="lg:col-span-3" title="Connection health"
          description={selected ? `${selected.name} · ${FAMILY_LABELS[selected.family] ?? selected.family}` : undefined}>
          {!selected ? (
            <EmptyState compact icon={Stethoscope} title="Nothing to check yet">Each connection's access, freshness and key show here once connected.</EmptyState>
          ) : (() => {
            const c = selected;
            const v = connectorHealth(c, history.concat(tasks), alerts, healthRuns, new Date(), label);
            const adapters = adapterHealth(c, healthRuns);
            const left = c.credential_expires_at ? daysUntil(c.credential_expires_at) : null;
            return (
              <div className="space-y-4">
                <div className="flex flex-wrap items-center gap-2">
                  <StatusBadge tone={v.tone}>{v.label}</StatusBadge>
                  <span className="text-label-sm text-on-surface-variant">Last test {fmtTime(c.last_probe_at)} · last sync {fmtTime(c.last_sync_at)} · complete through {fmtTime(c.complete_through)}</span>
                </div>
                {v.reasons.length > 0 && (
                  <ul className="space-y-1 text-body-sm text-on-surface" aria-label="What needs attention">
                    {v.reasons.map((x, i) => <li key={i} className="flex items-start gap-2"><BellRing aria-hidden className="mt-0.5 size-3.5 shrink-0 text-on-surface-variant" />{x}</li>)}
                  </ul>
                )}

                <ScheduleBlock c={c} tasks={tasks} history={history} busy={scheduleBusy === c.id}
                  // "Queued" is only true until the work is done; errors stay until the next action.
                  msg={scheduleMsg?.connectorId === c.id && (scheduleMsg.tone !== 'positive' || polling) ? scheduleMsg : null}
                  onSync={() => void requestSync(c)} onPause={() => void setSchedule(c, false)} onResume={() => void setSchedule(c, true)} />

                <div className="flex flex-wrap items-center gap-2 rounded-lg border border-outline-variant px-3 py-2">
                  <KeyRound aria-hidden className="size-4 text-on-surface-variant" />
                  {c.credential_status === 'stored' ? (
                    <StatusBadge tone={keyExpired(c.credential_expires_at) ? 'negative' : left !== null && left < EXPIRY_WARN_DAYS ? 'warning' : 'positive'}
                      title={`Stored ${fmtTime(c.credential_stored_at)}`}>
                      {`Key stored · v${c.credential_version}${c.credential_expires_at
                        ? ` · ${keyExpired(c.credential_expires_at) ? 'expired' : 'expires'} ${formatDate(c.credential_expires_at)}` : ' · no expiry recorded'}`}
                    </StatusBadge>
                  ) : c.credential_status === 'revoked' ? (
                    <StatusBadge tone="neutral">Key destroyed</StatusBadge>
                  ) : (
                    <StatusBadge tone="neutral">Key used per session</StatusBadge>
                  )}
                  <span className="ml-auto flex gap-1">
                    <button type="button" className={`${btn.ghost} h-7 px-2 text-label-sm`}
                      onClick={() => { setReplaceId(c.id); setKind(c.family === 'claude_compliance' ? 'compliance' : 'analytics'); setResult(null); window.scrollTo({ top: 0, behavior: 'smooth' }); }}>
                      {c.credential_status === 'stored' ? 'Rotate key' : 'Keep connected'}
                    </button>
                    {c.credential_status === 'stored' && (confirmRevoke === c.id ? (
                      <>
                        <button type="button" className={`${btn.ghost} h-7 px-2 text-label-sm text-negative`} disabled={revoking === c.id}
                          onClick={() => void revoke(c.id)}>{revoking === c.id ? 'Disconnecting…' : 'Destroy key'}</button>
                        <button type="button" className={`${btn.ghost} h-7 px-2 text-label-sm`} onClick={() => setConfirmRevoke(null)}>Cancel</button>
                      </>
                    ) : (
                      <button type="button" className={`${btn.ghost} h-7 px-2 text-label-sm`} onClick={() => setConfirmRevoke(c.id)}>
                        <Unplug aria-hidden className="size-3.5" /> Disconnect
                      </button>
                    ))}
                  </span>
                  {confirmRevoke === c.id && (
                    <p className="w-full text-label-sm text-on-surface-variant">Destroying the key stops scheduled refresh at once. Data already loaded stays. Revoke the key in Anthropic too.</p>
                  )}
                </div>

                {adapters.length === 0 ? (
                  <p className="text-body-sm text-on-surface-variant">No test or sync recorded for this connection yet.</p>
                ) : (
                  <div className="-mx-5 overflow-x-auto px-5">
                    <table className={`${table.root} min-w-[34rem]`}>
                      <thead className={table.head}>
                        <tr>
                          <th className={`${table.th} text-left`}>Data</th><th className={`${table.th} text-left`}>Access</th>
                          <th className={`${table.th} text-right`}>Last sync</th><th className={`${table.th} text-right`} title="When Anthropic last refreshed this data">Anthropic data as of</th>
                          <th className={`${table.th} text-right`}>Status</th>
                        </tr>
                      </thead>
                      <tbody>
                        {adapters.map((a) => (
                          <tr key={a.adapter} className={table.row}>
                            <td className={`${table.td} text-on-surface`}>{label(a.adapter)}</td>
                            <td className={`${table.td}`} title={a.probeNote ?? undefined}>
                              {a.probe ? <StatusBadge tone={status(a.probe).tone}>{status(a.probe).text}</StatusBadge> : <span className="text-label-sm text-on-surface-variant">Not tested</span>}
                            </td>
                            <td className={`${table.td} num text-right text-label-sm text-on-surface-variant`}>{fmtTime(a.lastRun?.created_at ?? null)}</td>
                            <td className={`${table.td} num text-right text-label-sm text-on-surface-variant`}>{fmtTime(a.dataRefreshedAt)}</td>
                            <td className={`${table.td} text-right`} title={a.lastRun?.error?.message}>
                              <StatusBadge tone={ADAPTER_STATE[a.state].tone}>{ADAPTER_STATE[a.state].text}</StatusBadge>
                            </td>
                          </tr>
                        ))}
                      </tbody>
                    </table>
                  </div>
                )}
              </div>
            );
          })()}
        </Panel>
      </div>

      <Panel title="Recent sync runs">
        {runs.length === 0 ? (
          <EmptyState compact icon={History} title="No syncs yet" />
        ) : (
          <div className="-mx-5 overflow-x-auto px-5">
            <table className={`${table.root} min-w-[30rem]`}>
              <thead className={table.head}>
                <tr><th className={`${table.th} text-left`}>Connection</th><th className={`${table.th} text-left`}>Data</th><th className={`${table.th} text-left`}>Window</th><th className={`${table.th} text-right`}>Rows</th><th className={`${table.th} text-right`}>Status</th></tr>
              </thead>
              <tbody>
                {runs.map((s) => (
                  <tr key={s.id} className={table.row}>
                    <td className={`${table.td} text-on-surface`}>{connectors.find((c) => c.id === s.connector_id)?.name ?? '—'}</td>
                    <td className={`${table.td} text-on-surface`}>{label(s.adapter)}</td>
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

      {tasks.length > 0 && (
        <Panel title="Background refresh" description={polling ? 'Updating every 15 seconds while work is queued or running' : 'Latest tasks run by Peek\'s ingestion service'}>
          <div className="-mx-5 overflow-x-auto px-5">
            <table className={`${table.root} min-w-[36rem]`}>
              <thead className={table.head}>
                <tr>
                  <th className={`${table.th} text-left`}>Connection</th><th className={`${table.th} text-left`}>Task</th>
                  <th className={`${table.th} text-left`}>Window</th><th className={`${table.th} text-right`}>Attempts</th>
                  <th className={`${table.th} text-right`}>When</th><th className={`${table.th} text-right`}>Status</th>
                </tr>
              </thead>
              <tbody>
                {tasks.filter((t) => t.status !== 'cancelled').slice(0, 12).map((t) => (
                  <tr key={t.id} className={table.row}>
                    <td className={`${table.td} text-on-surface`}>{connectors.find((c) => c.id === t.connector_id)?.name ?? '—'}</td>
                    <td className={`${table.td} text-on-surface`}>{TASK_KIND[t.kind]}</td>
                    <td className={`${table.td} num text-label-sm text-on-surface-variant`}>{t.window_start ? `${t.window_start} → ${t.window_end}` : 'From the newest record'}</td>
                    <td className={`${table.td} num text-right`}>{t.attempts}/{t.max_attempts}</td>
                    <td className={`${table.td} num text-right text-label-sm text-on-surface-variant`}>{fmtTime(t.finished_at ?? t.run_after)}</td>
                    <td className={`${table.td} text-right`} title={t.last_error?.kind}>
                      <StatusBadge tone={TASK_STATUS[t.status].tone}>{TASK_STATUS[t.status].text}</StatusBadge>
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        </Panel>
      )}
    </div>
  );
};

const ScheduleBlock: React.FC<{
  c: ConnectorRow; tasks: IngestTaskRow[]; history: IngestTaskRow[]; busy: boolean; msg: { text: string; tone: Tone } | null;
  onSync: () => void; onPause: () => void; onResume: () => void;
}> = ({ c, tasks, history, busy, msg, onSync, onPause, onResume }) => {
  const s = scheduleSummary(c, fmtTime);
  if (!s) return null;
  const h = historyProgress(history, c.id);
  const running = tasks.some((t) => t.connector_id === c.id && t.status === 'leased');
  return (
    <div className="mt-1 space-y-1.5 rounded-lg bg-surface-container-high px-3 py-2">
      <div className="flex flex-wrap items-center gap-2">
        <StatusBadge tone={s.tone}>{s.label}</StatusBadge>
        {running && <StatusBadge tone="accent">Running now</StatusBadge>}
        <span className="ml-auto flex gap-1">
          <button type="button" className={`${btn.ghost} h-7 px-2 text-label-sm`} disabled={busy || (c.schedule_state === 'paused' && !s.canResume)} onClick={onSync}
            title={c.family === 'claude_compliance' ? 'Read new Activity Feed records now' : 'Sync the window chosen above now'}>
            <RefreshCw aria-hidden className="size-3.5" /> Sync now
          </button>
          {s.canPause && (
            <button type="button" className={`${btn.ghost} h-7 px-2 text-label-sm`} disabled={busy} onClick={onPause}>
              <Pause aria-hidden className="size-3.5" /> Pause
            </button>
          )}
          {s.canResume && (
            <button type="button" className={`${btn.ghost} h-7 px-2 text-label-sm`} disabled={busy} onClick={onResume}>
              <Play aria-hidden className="size-3.5" /> Resume
            </button>
          )}
        </span>
      </div>
      {s.detail && <p className="text-label-sm text-on-surface-variant">{s.detail}</p>}
      {h && (
        <div className="space-y-1">
          <div className="flex items-center gap-2 text-label-sm text-on-surface-variant">
            <ListChecks aria-hidden className="size-3.5" />
            <span>{historyLabel(h)}</span>
          </div>
          {h.done < h.total && (
            <div className="h-1.5 overflow-hidden rounded-full bg-surface-container" role="progressbar" aria-label="History loaded"
              aria-valuemin={0} aria-valuemax={h.total} aria-valuenow={h.done}>
              <div className="h-full rounded-full bg-primary transition-[width]" style={{ width: `${Math.round((h.done / h.total) * 100)}%` }} />
            </div>
          )}
        </div>
      )}
      {msg && <p className={`text-label-sm ${msg.tone === 'negative' ? 'text-negative' : msg.tone === 'warning' ? 'text-warning' : 'text-on-surface-variant'}`}>{msg.text}</p>}
    </div>
  );
};

const STEP_TONE: Record<ConnectStep['state'], string> = {
  done: 'bg-positive text-on-primary', current: 'bg-primary text-on-primary', todo: 'bg-surface-container-high text-on-surface-variant',
  failed: 'bg-negative text-on-primary',
};
const ConnectStepper: React.FC<{ steps: ConnectStep[] }> = ({ steps }) => (
  <nav aria-label="Connect steps" className="rounded-xl border border-outline-variant bg-surface-container px-4 py-3">
    <ol className="flex flex-wrap items-start gap-x-6 gap-y-3">
      {steps.map((st, i) => (
        <li key={st.key} className="flex min-w-0 items-start gap-2" aria-current={st.state === 'current' ? 'step' : undefined}>
          <span className={`mt-0.5 flex size-5 shrink-0 items-center justify-center rounded-full text-label-sm font-semibold ${STEP_TONE[st.state]}`}>
            {st.state === 'done' ? <Check aria-hidden className="size-3" /> : st.state === 'failed' ? <X aria-hidden className="size-3" /> : i + 1}
          </span>
          <span className="min-w-0">
            <span className={`block text-body-sm ${st.state === 'todo' ? 'text-on-surface-variant' : 'font-medium text-on-surface'}`}>
              {st.label}<span className="sr-only">{` (${st.state})`}</span>
            </span>
            {st.detail && <span className="block text-label-sm text-on-surface-variant">{st.detail}</span>}
          </span>
        </li>
      ))}
    </ol>
  </nav>
);

const sentenceCase = (t: string) => (t ? t[0].toUpperCase() + t.slice(1) : t);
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
