// The bindings screen (Phase 1 W4.2): which keys and workspaces to suggest,
// and the banners and reminders above them. Pure, so it is unit-tested; the
// database stays the authority (binding_attest refuses what is not allowed).

export type SubjectType = 'principal' | 'scope';
export type TargetType = 'application' | 'person';
export type BindingState = 'proposed' | 'active' | 'suspect' | 'expired' | 'revoked';

export interface LiveBinding {
  id: string; target_type: string; target_id: string; mode: 'exclusive' | 'shared'; state: BindingState;
  valid_from: string; valid_to: string | null;
}
export interface KeySuggestion {
  principal_id: string; external_id: string; name: string | null; partial_key_hint: string | null;
  provider_status: 'active' | 'inactive' | 'archived' | 'expired' | null; expires_at: string | null; listed: boolean | null;
  scope_id: string | null; last_seen: string | null; cost_90d: number | string; bindings: LiveBinding[];
  /** Live exclusive workspace bindings whose confirmed list includes this key. */
  covered_by?: Array<LiveBinding & { scope_id: string }>;
}
export interface WorkspaceSuggestion {
  scope_id: string; external_id: string; name: string | null; archived_at: string | null;
  last_seen: string | null; cost_90d: number | string; bindings: LiveBinding[];
}
export interface BindingRow {
  id: string; subject_type: string; subject_id: string; target_type: string; target_id: string;
  mode: 'exclusive' | 'shared'; state: BindingState; valid_days: string;
  attested_on: string | null; suspect_since: string | null; suspect_reason: string | null; ended_reason: string | null;
}
export interface ConflictRow { binding_id: string; check: 'chain_conflict' | 'uncovered_principal' | 'specific_override'; day: string; detail: Record<string, unknown> }

/** Reminders start this many days before a binding ends or a bound key expires. */
export const REMIND_DAYS = 14;
const DAY_MS = 86_400_000;
const dayDiff = (from: string, to: string) => Math.round((Date.parse(`${to.slice(0, 10)}T00:00:00Z`) - Date.parse(`${from}T00:00:00Z`)) / DAY_MS);

/** Postgres daterange text "[2026-12-01,2027-05-30)" → first day and first day no longer applying (null: open). */
export function parseRange(r: string): { from: string; to: string | null } {
  const m = /^[[(]([^,]*),([^)\]]*)[)\]]$/.exec(r.trim());
  if (!m) throw new Error(`Unreadable range ${r}`);
  const from = m[1].replace(/"/g, '');
  const to = m[2].replace(/"/g, '');
  return { from, to: to === '' || to === 'infinity' ? null : to };
}

/** The last day a binding applies (inclusive), for display. */
export const lastDay = (to: string | null) => (to ? new Date(Date.parse(`${to}T00:00:00Z`) - DAY_MS).toISOString().slice(0, 10) : null);

export const CHECK_TEXT: Record<ConflictRow['check'], string> = {
  chain_conflict: 'Two exclusive bindings on the same key or workspace point to different owners',
  uncovered_principal: 'A key not on the confirmed list was used in this workspace',
  specific_override: 'A more specific binding points to a different owner',
};

export type SuggestionState = 'bound' | 'covered' | 'suspect' | 'suggested' | 'idle';
/**
 * How a key or workspace shows in the list:
 *   suspect    a live binding on it is suspect
 *   bound      a live binding on it exists
 *   covered    a key with no binding of its own, on the confirmed list of a live workspace binding
 *   suggested  no live binding, and spend in the last 90 days or an active key listed by Anthropic
 *   idle       nothing to do (no spend, archived or expired at the provider)
 */
export function suggestionState(s: {
  bindings: LiveBinding[]; covered_by?: LiveBinding[]; cost_90d: number | string; provider_status?: string | null; archived_at?: string | null;
}): SuggestionState {
  const covering = s.covered_by ?? [];
  if (s.bindings.some((b) => b.state === 'suspect') || (s.bindings.length === 0 && covering.some((b) => b.state === 'suspect'))) return 'suspect';
  if (s.bindings.length > 0) return 'bound';
  if (covering.length > 0) return 'covered';
  if (Number(s.cost_90d) > 0) return 'suggested';
  if (s.archived_at) return 'idle';
  if (s.provider_status === 'active') return 'suggested';
  return 'idle';
}

export interface Reminder { kind: 'binding_ending' | 'key_expiring' | 'key_unusable'; bindingId: string | null; principalId: string | null; days: number | null; text: string }

/**
 * Reminders, soonest first:
 *   binding_ending  a live exclusive binding ends within 14 days (exclusive ones must end)
 *   key_expiring    a bound or covered key's provider expiry is within 14 days
 *   key_unusable    a bound or covered key is expired, archived or inactive at Anthropic
 * `label` names a subject or target for the text.
 */
export function reminders(bindings: BindingRow[], keys: KeySuggestion[], today: string,
  label: (type: string, id: string) => string): Reminder[] {
  const out: Reminder[] = [];
  for (const b of bindings) {
    if (b.state !== 'active' && b.state !== 'suspect') continue;
    const { to } = parseRange(b.valid_days);
    if (!to || to <= today) continue;
    const days = dayDiff(today, to);
    if (days <= REMIND_DAYS) {
      out.push({
        kind: 'binding_ending', bindingId: b.id, principalId: b.subject_type === 'principal' ? b.subject_id : null, days,
        text: `${label(b.subject_type, b.subject_id)} → ${label(b.target_type, b.target_id)} ends ${days <= 1 ? 'after today' : `in ${days} days`} (last day ${lastDay(to)}). Attest again to keep attributing.`,
      });
    }
  }
  for (const k of keys) {
    const covered = k.bindings.length === 0 && (k.covered_by ?? []).length > 0;
    if (k.bindings.length === 0 && !covered) continue;
    const name = label('principal', k.principal_id);
    // A replacement key in a workspace is not on the confirmed list: the workspace binding needs attesting again.
    const next = covered ? 'Add its replacement to the workspace binding (attest it again), or the workspace stops attributing once the new key is used.'
      : 'Its replacement needs its own binding.';
    if (k.provider_status && k.provider_status !== 'active') {
      out.push({ kind: 'key_unusable', bindingId: null, principalId: k.principal_id, days: null,
        text: `${name} is ${k.provider_status} at Anthropic. Its binding stays for past spend; end it once no more cost is expected.` });
      continue;
    }
    if (k.expires_at) {
      const days = dayDiff(today, k.expires_at);
      if (days <= REMIND_DAYS) {
        out.push({ kind: 'key_expiring', bindingId: null, principalId: k.principal_id, days,
          text: days < 0 ? `${name} expired at Anthropic on ${k.expires_at.slice(0, 10)}.`
            : `${name} expires at Anthropic ${days === 0 ? 'today' : `in ${days} day${days === 1 ? '' : 's'}`}. ${next}` });
      }
    }
  }
  return out.sort((a, b) => (a.days ?? -1) - (b.days ?? -1));
}

export interface SuspectNotice { binding: BindingRow; since: string; reasons: string[]; conflictDays: number }

/** Suspect bindings with what made them suspect, newest conflicts first. */
export function suspectNotices(bindings: BindingRow[], conflicts: ConflictRow[]): SuspectNotice[] {
  return bindings
    .filter((b) => b.state === 'suspect' && b.suspect_since)
    .map((b) => {
      const mine = conflicts.filter((c) => c.binding_id === b.id);
      const checks = [...new Set(mine.map((c) => c.check))];
      return {
        binding: b, since: b.suspect_since!, conflictDays: new Set(mine.map((c) => c.day)).size,
        reasons: checks.length ? checks.map((c) => CHECK_TEXT[c]) : [CHECK_TEXT[b.suspect_reason as ConflictRow['check']] ?? b.suspect_reason ?? 'Marked suspect by the nightly checks'],
      };
    })
    .sort((a, b) => b.since.localeCompare(a.since));
}

/** Default dates for a new binding: today until the org maximum (valid_to is the first day it no longer applies). */
export function defaultRange(today: string, maxDays: number): { from: string; to: string } {
  return { from: today, to: new Date(Date.parse(`${today}T00:00:00Z`) + maxDays * DAY_MS).toISOString().slice(0, 10) };
}
