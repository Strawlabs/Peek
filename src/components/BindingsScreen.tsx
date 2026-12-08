import React, { useEffect, useMemo, useState } from 'react';
import { AppWindow, BellRing, KeyRound, Link2, Plus, ShieldAlert, Unlink } from 'lucide-react';
import { useAppState } from '../context/StateContext';
import { supabase } from '../lib/supabase';
import { formatDate, formatMoney } from '../lib/format';
import { EmptyState, InlineAlert, PageHeader, Panel, StatusBadge, type Tone } from './ui';
import { btn, fieldLabel, input, table } from './ui/styles';
import {
  defaultRange, lastDay, parseRange, reminders, suggestionState, suspectNotices,
  type BindingRow, type ConflictRow, type KeySuggestion, type SubjectType, type SuggestionState, type TargetType, type WorkspaceSuggestion,
} from '../lib/bindings';

// Key ownership (Phase 1 W4.2): say which application or person an API key or
// a workspace belongs to, so its cost is attributed directly. Peek suggests
// keys and workspaces from usage and from Anthropic's own key and workspace
// lists (Admin API, Claude Console). Owners and admins attest; the database
// enforces every rule (binding_attest), this page only explains them.
// Spec: docs/architecture/bindings.md.

interface Application { id: string; name: string; description: string | null; archived_at: string | null }
interface Person { id: string; display_name: string | null; email: string }
interface Candidate { principal_id: string; external_subject: string; last_seen: string | null; cost_90d: number | string; name: string | null; partial_key_hint: string | null; provider_status: string | null }
interface Subject { type: SubjectType; id: string; label: string }

const STATE_BADGE: Record<SuggestionState, { text: string; tone: Tone }> = {
  suggested: { text: 'Suggested', tone: 'accent' },
  bound: { text: 'Bound', tone: 'positive' },
  covered: { text: 'Covered by workspace', tone: 'positive' },
  suspect: { text: 'Suspect', tone: 'negative' },
  idle: { text: 'No recent spend', tone: 'neutral' },
};
const PROVIDER_BADGE: Record<string, { text: string; tone: Tone }> = {
  active: { text: 'Active', tone: 'positive' }, inactive: { text: 'Inactive', tone: 'warning' },
  archived: { text: 'Archived', tone: 'neutral' }, expired: { text: 'Expired', tone: 'negative' },
};
const todayUtc = () => new Date().toISOString().slice(0, 10);
const errText = (m: string) => (m ? m[0].toUpperCase() + m.slice(1) : m);

// A binding change queues a re-allocation of the days it touches
// (migration 20270116000000); reports pick it up when it finishes.
const REALLOCATING = 'Peek re-allocates the affected days in the background; reports update within a few minutes.';

export const BindingsScreen: React.FC = () => {
  const { currentOrganization } = useAppState();
  const orgId = currentOrganization.id;
  const [version, setVersion] = useState(0);
  const [loading, setLoading] = useState(true);
  const [keys, setKeys] = useState<KeySuggestion[]>([]);
  const [workspaces, setWorkspaces] = useState<WorkspaceSuggestion[]>([]);
  const [apps, setApps] = useState<Application[]>([]);
  const [people, setPeople] = useState<Person[]>([]);
  const [bindings, setBindings] = useState<BindingRow[]>([]);
  const [conflicts, setConflicts] = useState<ConflictRow[]>([]);
  const [maxDays, setMaxDays] = useState(180);
  const [loadError, setLoadError] = useState<string | null>(null);
  const [subject, setSubject] = useState<Subject | null>(null);
  const [message, setMessage] = useState<{ text: string; tone: Tone } | null>(null);

  useEffect(() => {
    let live = true;
    if (!orgId) return;
    void Promise.all([
      supabase.rpc('binding_suggestions', { p_org_id: orgId }),
      supabase.from('application').select('id, name, description, archived_at').eq('org_id', orgId).order('name'),
      supabase.from('person_directory').select('id, display_name, email').eq('org_id', orgId).order('email'),
      supabase.from('principal_binding')
        .select('id, subject_type, subject_id, target_type, target_id, mode, state, valid_days, attested_on, suspect_since, suspect_reason, ended_reason')
        .eq('org_id', orgId).order('created_at', { ascending: false }).limit(500),
      supabase.from('binding_conflict').select('binding_id, check, day, detail').eq('org_id', orgId)
        .gte('day', new Date(Date.now() - 45 * 86_400_000).toISOString().slice(0, 10)).limit(2000),
      supabase.from('organizations').select('binding_max_days').eq('id', orgId).single(),
    ]).then(([s, a, p, b, c, o]) => {
      if (!live) return;
      setLoading(false);
      const err = s.error ?? a.error ?? p.error ?? b.error ?? c.error;
      setLoadError(err ? errText(err.message) : null);
      const sug = (s.data ?? { keys: [], workspaces: [] }) as { keys: KeySuggestion[]; workspaces: WorkspaceSuggestion[] };
      setKeys(sug.keys); setWorkspaces(sug.workspaces);
      setApps((a.data ?? []) as Application[]);
      setPeople((p.data ?? []) as Person[]);
      setBindings((b.data ?? []) as BindingRow[]);
      setConflicts((c.data ?? []) as ConflictRow[]);
      if (o.data?.binding_max_days) setMaxDays(o.data.binding_max_days as number);
    });
    return () => { live = false; };
  }, [orgId, version]);

  const reload = () => setVersion((v) => v + 1);

  // Names for keys, workspaces, applications and people.
  const label = useMemo(() => {
    const k = new Map(keys.map((x) => [x.principal_id, x.name ? `${x.name} (${x.external_id})` : x.external_id]));
    const w = new Map(workspaces.map((x) => [x.scope_id, x.name ? `${x.name} workspace` : `Workspace ${x.external_id}`]));
    const ap = new Map(apps.map((x) => [x.id, x.name]));
    const pe = new Map(people.map((x) => [x.id, x.display_name || x.email]));
    return (type: string, id: string) =>
      (type === 'principal' ? k.get(id) : type === 'scope' ? w.get(id) : type === 'application' ? ap.get(id) : type === 'person' ? pe.get(id) : null)
      ?? `${type} ${id.slice(0, 8)}`;
  }, [keys, workspaces, apps, people]);

  const today = todayUtc();
  const notices = suspectNotices(bindings, conflicts);
  const reminderList = reminders(bindings, keys, today, label);
  const scopeName = (id: string | null) => (id ? workspaces.find((w) => w.scope_id === id)?.name ?? workspaces.find((w) => w.scope_id === id)?.external_id ?? '—' : 'Organization');

  const endBinding = async (b: BindingRow, end: string | null, reason: string) => {
    const { error } = await supabase.rpc('binding_revoke', { p_org_id: orgId, p_binding_id: b.id, p_reason: reason, p_end: end });
    setMessage(error ? { text: errText(error.message), tone: 'negative' } : { text: `${end ? `Ended from ${formatDate(end)}. Earlier days keep their attribution.` : 'Revoked: it no longer applies to any day.'} ${REALLOCATING}`, tone: 'positive' });
    reload();
  };

  return (
    <div className="space-y-6">
      <PageHeader eyebrow="Data sources" title="Key ownership"
        description="Say which application or person each API key or workspace belongs to. Cost on a bound key is attributed directly; anything unbound stays Unattributed. Peek never guesses." />

      {loadError && <InlineAlert tone="negative" title="Could not load bindings">{loadError}</InlineAlert>}
      {message && <InlineAlert tone={message.tone}>{message.text}</InlineAlert>}

      {notices.length > 0 && (
        <InlineAlert tone="negative" title={`${notices.length} binding${notices.length === 1 ? ' is' : 's are'} suspect and stopped attributing`}>
          <ul className="mt-1 space-y-2">
            {notices.map((n) => (
              <li key={n.binding.id} className="flex flex-wrap items-center gap-2">
                <span className="min-w-0 flex-1">
                  <strong className="font-medium">{label(n.binding.subject_type, n.binding.subject_id)} → {label(n.binding.target_type, n.binding.target_id)}</strong>
                  {` since ${formatDate(n.since)}: ${n.reasons.join('; ')}.`}
                  {n.conflictDays > 0 && ` Seen on ${n.conflictDays} day${n.conflictDays === 1 ? '' : 's'}.`}
                </span>
                <button type="button" className={`${btn.ghost} h-7 px-2 text-label-sm`}
                  onClick={() => void endBinding(n.binding, n.since > parseRange(n.binding.valid_days).from ? n.since : null, 'Suspect: ended from the first conflicting day')}>
                  End it
                </button>
                <button type="button" className={`${btn.ghost} h-7 px-2 text-label-sm`}
                  onClick={() => setSubject({ type: n.binding.subject_type as SubjectType, id: n.binding.subject_id, label: label(n.binding.subject_type, n.binding.subject_id) })}>
                  Bind again
                </button>
              </li>
            ))}
          </ul>
          <p className="mt-2 text-label-sm">A suspect binding is never made active again: end it (days before it became suspect keep their attribution), then attest a new one with the conflict resolved.</p>
        </InlineAlert>
      )}

      {reminderList.length > 0 && (
        <InlineAlert tone="warning" title="Reminders">
          <ul className="mt-1 space-y-1">
            {reminderList.map((r, i) => <li key={i} className="flex items-start gap-2"><BellRing aria-hidden className="mt-0.5 size-3.5 shrink-0" />{r.text}</li>)}
          </ul>
        </InlineAlert>
      )}

      {subject && (
        <BindForm key={`${subject.type}:${subject.id}`} orgId={orgId} subject={subject} apps={apps.filter((a) => !a.archived_at)} people={people}
          today={today} maxDays={maxDays} onCancel={() => setSubject(null)}
          onDone={(text) => { setSubject(null); setMessage({ text: `${text} ${REALLOCATING}`, tone: 'positive' }); reload(); }}
          onAppCreated={reload} />
      )}

      <Panel title="API keys" description="From usage and from Anthropic's key list (Claude Console). Spend is reported cost over the last 90 days.">
        {loading ? <p className="text-body-sm text-on-surface-variant">Loading…</p> : keys.length === 0 ? (
          <EmptyState compact icon={KeyRound} title="No keys yet">Sync Anthropic first. Keys appear once they have usage, or once a Console admin key lists them.</EmptyState>
        ) : (
          <div className="-mx-5 overflow-x-auto px-5">
            <table className={`${table.root} min-w-[52rem]`}>
              <thead className={table.head}>
                <tr>
                  <th className={`${table.th} text-left`}>Key</th><th className={`${table.th} text-left`}>Workspace</th>
                  <th className={`${table.th} text-right`}>Spend, 90 days</th><th className={`${table.th} text-right`}>Last seen</th>
                  <th className={`${table.th} text-left pl-4`}>At Anthropic</th><th className={`${table.th} text-left`}>Belongs to</th>
                  <th className={`${table.th} text-right`} />
                </tr>
              </thead>
              <tbody>
                {keys.map((k) => {
                  const st = STATE_BADGE[suggestionState(k)];
                  const pv = k.provider_status ? PROVIDER_BADGE[k.provider_status] : null;
                  return (
                    <tr key={k.principal_id} className={table.row}>
                      <td className={table.td}>
                        <span className="block font-medium text-on-surface">{k.name ?? k.external_id}</span>
                        <span className="block font-mono text-label-sm text-on-surface-variant">{k.name ? k.external_id : ''}{k.partial_key_hint ? ` · ${k.partial_key_hint}` : ''}</span>
                      </td>
                      <td className={`${table.td} text-on-surface-variant`}>{scopeName(k.scope_id)}</td>
                      <td className={`${table.td} num text-right`}>{formatMoney(k.cost_90d, 'USD', 2)}</td>
                      <td className={`${table.td} num text-right text-on-surface-variant`}>{formatDate(k.last_seen)}</td>
                      <td className={`${table.td} pl-4`}>
                        {pv ? <StatusBadge tone={pv.tone}>{pv.text}</StatusBadge> : <span className="text-label-sm text-on-surface-variant">Not listed</span>}
                        {k.expires_at && <span className="block text-label-sm text-on-surface-variant">expires {formatDate(k.expires_at)}</span>}
                      </td>
                      <td className={table.td}><Owners bindings={k.bindings.length ? k.bindings : k.covered_by ?? []} label={label} /><StatusBadge tone={st.tone}>{st.text}</StatusBadge></td>
                      <td className={`${table.td} text-right`}>
                        <button type="button" className={`${btn.ghost} h-7 px-2 text-label-sm`}
                          onClick={() => setSubject({ type: 'principal', id: k.principal_id, label: label('principal', k.principal_id) })}>
                          <Link2 aria-hidden className="size-3.5" /> Bind
                        </button>
                      </td>
                    </tr>
                  );
                })}
              </tbody>
            </table>
          </div>
        )}
      </Panel>

      <Panel title="Workspaces" description="Binding a workspace exclusively covers only the keys you confirm; a key used there that you did not confirm stops the binding attributing until you attest again.">
        {loading ? <p className="text-body-sm text-on-surface-variant">Loading…</p> : workspaces.length === 0 ? (
          <EmptyState compact icon={AppWindow} title="No workspaces yet" />
        ) : (
          <div className="-mx-5 overflow-x-auto px-5">
            <table className={`${table.root} min-w-[40rem]`}>
              <thead className={table.head}>
                <tr>
                  <th className={`${table.th} text-left`}>Workspace</th><th className={`${table.th} text-right`}>Spend, 90 days</th>
                  <th className={`${table.th} text-right`}>Last seen</th><th className={`${table.th} text-left pl-4`}>Belongs to</th><th className={`${table.th} text-right`} />
                </tr>
              </thead>
              <tbody>
                {workspaces.map((w) => {
                  const st = STATE_BADGE[suggestionState(w)];
                  return (
                    <tr key={w.scope_id} className={table.row}>
                      <td className={table.td}>
                        <span className="block font-medium text-on-surface">{w.name ?? w.external_id}</span>
                        <span className="block font-mono text-label-sm text-on-surface-variant">{w.name ? w.external_id : ''}{w.archived_at ? ` · archived ${formatDate(w.archived_at)}` : ''}</span>
                      </td>
                      <td className={`${table.td} num text-right`}>{formatMoney(w.cost_90d, 'USD', 2)}</td>
                      <td className={`${table.td} num text-right text-on-surface-variant`}>{formatDate(w.last_seen)}</td>
                      <td className={`${table.td} pl-4`}><Owners bindings={w.bindings} label={label} /><StatusBadge tone={st.tone}>{st.text}</StatusBadge></td>
                      <td className={`${table.td} text-right`}>
                        <button type="button" className={`${btn.ghost} h-7 px-2 text-label-sm`}
                          onClick={() => setSubject({ type: 'scope', id: w.scope_id, label: label('scope', w.scope_id) })}>
                          <Link2 aria-hidden className="size-3.5" /> Bind
                        </button>
                      </td>
                    </tr>
                  );
                })}
              </tbody>
            </table>
          </div>
        )}
      </Panel>

      <div className="grid grid-cols-1 gap-4 lg:grid-cols-5">
        <Panel className="lg:col-span-3" title="Bindings" description="Live and recent attestations. End one to stop it from a day on; revoke one that was wrong for every day.">
          <BindingList bindings={bindings} label={label} today={today} onEnd={endBinding} />
        </Panel>
        <Panel className="lg:col-span-2" title="Applications">
          <ApplicationList orgId={orgId} apps={apps} onChange={(text, tone) => { setMessage({ text, tone }); reload(); }} />
        </Panel>
      </div>
    </div>
  );
};

const Owners: React.FC<{ bindings: KeySuggestion['bindings']; label: (t: string, id: string) => string }> = ({ bindings, label }) =>
  bindings.length === 0 ? null : (
    <span className="mb-1 block text-body-sm text-on-surface">
      {bindings.map((b) => `${label(b.target_type, b.target_id)}${b.mode === 'shared' ? ' (shared)' : ''}`).join(', ')}
    </span>
  );

// ---------------------------------------------------------------------------
// Attest a binding
// ---------------------------------------------------------------------------
const BindForm: React.FC<{
  orgId: string; subject: Subject; apps: Application[]; people: Person[]; today: string; maxDays: number;
  onCancel: () => void; onDone: (text: string) => void; onAppCreated: () => void;
}> = ({ orgId, subject, apps, people, today, maxDays, onCancel, onDone, onAppCreated }) => {
  const range = defaultRange(today, maxDays);
  const [targetType, setTargetType] = useState<TargetType>('application');
  const [targetId, setTargetId] = useState('');
  const [mode, setMode] = useState<'exclusive' | 'shared'>('exclusive');
  const [from, setFrom] = useState(range.from);
  // The form asks for the last day; the database takes the first day it no longer applies.
  const [until, setUntil] = useState(lastDay(range.to)!);
  const [note, setNote] = useState('');
  const [newApp, setNewApp] = useState('');
  const [cands, setCands] = useState<{ principals: Candidate[]; list_token: string } | null>(null);
  const [covered, setCovered] = useState<Set<string>>(new Set());
  const [confirmed, setConfirmed] = useState(false);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [candTick, setCandTick] = useState(0);
  const needsCoverage = subject.type === 'scope' && mode === 'exclusive';

  useEffect(() => {
    let live = true;
    if (!needsCoverage) return;
    void supabase.rpc('binding_coverage_candidates', { p_org_id: orgId, p_scope_id: subject.id }).then(({ data, error: e }) => {
      if (!live) return;
      if (e) { setError(errText(e.message)); return; }
      const c = data as { principals: Candidate[]; list_token: string };
      setCands(c);
      setCovered(new Set());
      setConfirmed(false);
    });
    return () => { live = false; };
  }, [needsCoverage, orgId, subject.id, candTick]);

  const targetName = targetType === 'application' ? apps.find((a) => a.id === targetId)?.name : people.find((p) => p.id === targetId)?.display_name ?? people.find((p) => p.id === targetId)?.email;
  const toExclusive = new Date(Date.parse(`${until}T00:00:00Z`) + 86_400_000).toISOString().slice(0, 10);
  const ready = !!targetId && !!from && !!until && until >= from && (!needsCoverage || (cands !== null && confirmed));

  const createApp = async () => {
    if (!newApp.trim()) return;
    const { data, error: e } = await supabase.rpc('application_create', { p_org_id: orgId, p_name: newApp.trim(), p_description: null });
    if (e) { setError(errText(e.message)); return; }
    setNewApp('');
    setTargetType('application');
    setTargetId(data as string);
    onAppCreated();
  };

  const attest = async () => {
    setBusy(true);
    setError(null);
    const { error: e } = await supabase.rpc('binding_attest', {
      p_org_id: orgId, p_subject_type: subject.type, p_subject_id: subject.id, p_target_type: targetType, p_target_id: targetId,
      p_mode: mode, p_valid_from: from, p_valid_to: toExclusive,
      p_coverage: needsCoverage ? [...covered] : null, p_list_token: needsCoverage ? cands?.list_token ?? null : null,
      p_evidence: note.trim() ? { note: note.trim() } : {},
    });
    setBusy(false);
    if (e) {
      // 40001: a key was used in the workspace since the list was shown. Show the new list.
      if (e.code === '40001') setCandTick((n) => n + 1);
      setError(errText(e.message));
      return;
    }
    onDone(`${subject.label} now belongs to ${targetName ?? 'the chosen owner'} from ${formatDate(from)} to ${formatDate(until)}.`);
  };

  return (
    <Panel title={`Bind ${subject.label}`} description="Your attestation is recorded with your name and the date; it is audited."
      actions={<button type="button" className={btn.ghost} onClick={onCancel}>Cancel</button>}>
      <div className="space-y-4">
        <div className="grid grid-cols-1 gap-3 md:grid-cols-3">
          <label>
            <span className={fieldLabel}>Belongs to</span>
            <select className={input} value={targetType} onChange={(e) => { setTargetType(e.target.value as TargetType); setTargetId(''); }}>
              <option value="application">An application</option>
              <option value="person">A person</option>
            </select>
          </label>
          <label className="md:col-span-2">
            <span className={fieldLabel}>{targetType === 'application' ? 'Application' : 'Person'}</span>
            <select className={input} value={targetId} onChange={(e) => setTargetId(e.target.value)}>
              <option value="">Choose…</option>
              {targetType === 'application'
                ? apps.map((a) => <option key={a.id} value={a.id}>{a.name}</option>)
                : people.map((p) => <option key={p.id} value={p.id}>{p.display_name ? `${p.display_name} (${p.email})` : p.email}</option>)}
            </select>
          </label>
        </div>
        {targetType === 'application' && (
          <div className="flex flex-wrap items-end gap-2">
            <label className="min-w-56 flex-1">
              <span className={fieldLabel}>Or add an application</span>
              <input className={input} value={newApp} onChange={(e) => setNewApp(e.target.value)} placeholder="e.g. Support assistant" maxLength={120} />
            </label>
            <button type="button" className={btn.secondary} disabled={!newApp.trim()} onClick={() => void createApp()}><Plus aria-hidden className="size-4" /> Add</button>
          </div>
        )}
        <div className="grid grid-cols-1 gap-3 md:grid-cols-3">
          <label>
            <span className={fieldLabel}>Mode</span>
            <select className={input} value={mode} onChange={(e) => setMode(e.target.value as 'exclusive' | 'shared')}>
              <option value="exclusive">Exclusive: all its cost belongs here</option>
              <option value="shared">Shared: one of several owners</option>
            </select>
          </label>
          <label>
            <span className={fieldLabel}>From</span>
            <input type="date" className={input} value={from} onChange={(e) => setFrom(e.target.value)} />
          </label>
          <label>
            <span className={fieldLabel}>Until (last day)</span>
            <input type="date" className={input} value={until} min={from} onChange={(e) => setUntil(e.target.value)} />
          </label>
        </div>
        <p className="text-label-sm text-on-surface-variant">
          {mode === 'exclusive'
            ? `An exclusive binding must end: at most ${maxDays} days from today, and it can start at most a few weeks back (your organization's limits).`
            : 'A shared binding gives no direct attribution on its own: allocation splits by usage weight, or leaves the cost Unattributed.'}
        </p>

        {needsCoverage && (
          <div className="space-y-2 rounded-lg border border-outline-variant p-3">
            <p className="text-body-sm font-medium text-on-surface">Which keys does this cover?</p>
            <p className="text-label-sm text-on-surface-variant">Keys used in this workspace (and any under it), plus active keys Anthropic lists there. Tick each one that belongs to {targetName ?? 'the owner'}. A key you leave out, or a new key used later, makes the binding stop attributing until you attest again.</p>
            {!cands ? <p className="text-label-sm text-on-surface-variant">Loading keys…</p> : cands.principals.length === 0 ? (
              <p className="text-body-sm text-on-surface-variant">No keys seen or listed in this workspace yet. You can still confirm an empty list.</p>
            ) : (
              <ul className="divide-y divide-outline-variant">
                {cands.principals.map((c) => (
                  <li key={c.principal_id}>
                    <label className="flex items-center gap-3 py-2 text-body-sm">
                      <input type="checkbox" checked={covered.has(c.principal_id)} onChange={(e) => {
                        const s = new Set(covered); if (e.target.checked) s.add(c.principal_id); else s.delete(c.principal_id);
                        setCovered(s); setConfirmed(false);
                      }} />
                      <span className="min-w-0 flex-1">
                        <span className="block text-on-surface">{c.name ?? c.external_subject}</span>
                        <span className="block font-mono text-label-sm text-on-surface-variant">{c.external_subject}{c.partial_key_hint ? ` · ${c.partial_key_hint}` : ''}</span>
                      </span>
                      <span className="text-label-sm text-on-surface-variant">{c.last_seen ? `last seen ${formatDate(c.last_seen)}` : 'not used yet'}</span>
                      <span className="num w-24 text-right">{formatMoney(c.cost_90d, 'USD', 2)}</span>
                    </label>
                  </li>
                ))}
              </ul>
            )}
            {cands && (
              <label className="flex items-start gap-2 pt-1 text-body-sm text-on-surface">
                <input type="checkbox" className="mt-1" checked={confirmed} onChange={(e) => setConfirmed(e.target.checked)} />
                <span>I confirm {covered.size === 0 ? 'no keys' : `these ${covered.size} key${covered.size === 1 ? '' : 's'}`} in {subject.label} belong to {targetName ?? 'the chosen owner'} for these dates.</span>
              </label>
            )}
          </div>
        )}

        <label className="block">
          <span className={fieldLabel}>Note (optional)</span>
          <input className={input} value={note} onChange={(e) => setNote(e.target.value)} placeholder="e.g. Confirmed with the platform team lead" maxLength={500} />
        </label>
        {error && <InlineAlert tone="negative">{error}</InlineAlert>}
        <div className="flex justify-end">
          <button type="button" className={btn.primary} disabled={!ready || busy} onClick={() => void attest()}>
            <Link2 aria-hidden className="size-4" /> {busy ? 'Attesting…' : 'Attest binding'}
          </button>
        </div>
      </div>
    </Panel>
  );
};

// ---------------------------------------------------------------------------
// Bindings and applications
// ---------------------------------------------------------------------------
const BINDING_STATE: Record<string, { text: string; tone: Tone }> = {
  active: { text: 'Active', tone: 'positive' }, suspect: { text: 'Suspect', tone: 'negative' },
  expired: { text: 'Ended', tone: 'neutral' }, revoked: { text: 'Revoked', tone: 'neutral' }, proposed: { text: 'Proposed', tone: 'accent' },
};

const BindingList: React.FC<{
  bindings: BindingRow[]; label: (t: string, id: string) => string; today: string;
  onEnd: (b: BindingRow, end: string | null, reason: string) => Promise<void>;
}> = ({ bindings, label, today, onEnd }) => {
  const [editing, setEditing] = useState<{ id: string; how: 'end' | 'revoke'; end: string; reason: string } | null>(null);
  if (bindings.length === 0) return <EmptyState compact icon={Link2} title="No bindings yet">Bind a key or a workspace above.</EmptyState>;
  return (
    <ul className="divide-y divide-outline-variant">
      {bindings.slice(0, 50).map((b) => {
        const r = parseRange(b.valid_days);
        const ended = r.to !== null && r.to <= today;
        const st = ended && b.state === 'active' ? { text: 'Ended', tone: 'neutral' as Tone } : BINDING_STATE[b.state];
        const canChange = (b.state === 'active' || b.state === 'suspect') && !ended;
        const e = editing?.id === b.id ? editing : null;
        return (
          <li key={b.id} className="space-y-2 py-2.5 text-body-sm first:pt-0 last:pb-0">
            <div className="flex flex-wrap items-center gap-2">
              <span className="min-w-0 flex-1 text-on-surface">
                {label(b.subject_type, b.subject_id)} → <strong className="font-medium">{label(b.target_type, b.target_id)}</strong>
                <span className="block text-label-sm text-on-surface-variant">
                  {b.mode === 'exclusive' ? 'Exclusive' : 'Shared'} · {formatDate(r.from)} to {r.to ? formatDate(lastDay(r.to)) : 'open'}
                  {b.ended_reason ? ` · ${b.ended_reason}` : ''}
                </span>
              </span>
              <StatusBadge tone={st.tone}>{st.text}</StatusBadge>
              {canChange && !e && (
                <span className="flex gap-1">
                  <button type="button" className={`${btn.ghost} h-7 px-2 text-label-sm`}
                    onClick={() => setEditing({ id: b.id, how: 'end', end: today > r.from ? today : '', reason: '' })}>End</button>
                  <button type="button" className={`${btn.ghost} h-7 px-2 text-label-sm`}
                    onClick={() => setEditing({ id: b.id, how: 'revoke', end: '', reason: '' })}><Unlink aria-hidden className="size-3.5" /> Revoke</button>
                </span>
              )}
            </div>
            {e && (
              <form className="flex flex-wrap items-end gap-2 rounded-lg bg-surface-container-high/50 p-2"
                onSubmit={(ev) => { ev.preventDefault(); void onEnd(b, e.how === 'end' ? e.end : null, e.reason).then(() => setEditing(null)); }}>
                {e.how === 'end' && (
                  <label>
                    <span className={fieldLabel}>No longer applies from</span>
                    <input type="date" className={`${input} w-40`} value={e.end} min={r.from} onChange={(x) => setEditing({ ...e, end: x.target.value })} />
                  </label>
                )}
                <label className="min-w-48 flex-1">
                  <span className={fieldLabel}>Reason</span>
                  <input className={input} value={e.reason} onChange={(x) => setEditing({ ...e, reason: x.target.value })}
                    placeholder={e.how === 'end' ? 'e.g. Key moved to another team' : 'e.g. Bound to the wrong application'} />
                </label>
                <button type="submit" className={btn.secondary} disabled={!e.reason.trim() || (e.how === 'end' && !e.end)}>
                  {e.how === 'end' ? 'End binding' : 'Revoke for every day'}
                </button>
                <button type="button" className={btn.ghost} onClick={() => setEditing(null)}>Cancel</button>
              </form>
            )}
          </li>
        );
      })}
    </ul>
  );
};

const ApplicationList: React.FC<{ orgId: string; apps: Application[]; onChange: (text: string, tone: Tone) => void }> = ({ orgId, apps, onChange }) => {
  const [name, setName] = useState('');
  const add = async () => {
    const { error } = await supabase.rpc('application_create', { p_org_id: orgId, p_name: name.trim(), p_description: null });
    if (!error) setName('');
    onChange(error ? errText(error.message) : `Added ${name.trim()}.`, error ? 'negative' : 'positive');
  };
  const archive = async (a: Application) => {
    const { error } = await supabase.rpc('application_archive', { p_org_id: orgId, p_application_id: a.id });
    onChange(error ? errText(error.message) : `Archived ${a.name}: no new bindings; existing ones run their course.`, error ? 'negative' : 'positive');
  };
  return (
    <div className="space-y-3">
      <form className="flex gap-2" onSubmit={(e) => { e.preventDefault(); if (name.trim()) void add(); }}>
        <input className={input} value={name} onChange={(e) => setName(e.target.value)} placeholder="New application" maxLength={120} aria-label="New application name" />
        <button type="submit" className={btn.secondary} disabled={!name.trim()}><Plus aria-hidden className="size-4" /> Add</button>
      </form>
      {apps.length === 0 ? <EmptyState compact icon={ShieldAlert} title="No applications yet" /> : (
        <ul className="divide-y divide-outline-variant">
          {apps.map((a) => (
            <li key={a.id} className="flex items-center gap-2 py-2 text-body-sm">
              <span className={`min-w-0 flex-1 ${a.archived_at ? 'text-on-surface-variant' : 'text-on-surface'}`}>{a.name}</span>
              {a.archived_at ? <StatusBadge tone="neutral">Archived</StatusBadge> : (
                <button type="button" className={`${btn.ghost} h-7 px-2 text-label-sm`} onClick={() => void archive(a)}>Archive</button>
              )}
            </li>
          ))}
        </ul>
      )}
    </div>
  );
};
