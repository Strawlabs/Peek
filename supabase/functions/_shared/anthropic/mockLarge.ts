// "Meridian": a larger synthetic organization for the Anthropic mock, chosen by
// a key with the -xl switch. 120 people, 11 API keys, one managed agent and
// usage from 2026-09-01 on. Everything is invented and deterministic: the same
// day always gives the same figures.
//
// Token counts are made up. List cost is those tokens at Anthropic's published
// prices (https://platform.claude.com/docs/en/about-claude/pricing, read
// 2026-12-26); the amount charged is 10% lower, as if negotiated.
//
// Patterns planted so there is something to find (src/test/anthropic/mockLarge.test.ts):
//   ticket-triage     short requests on an expensive model
//   contract-review   long prompts, never cached
//   research-sandbox  spend jumps 25x on 17-19 November
//   marketing-copy    starts on 10 November
//   old-prototype     a forgotten key in the default workspace
//   about one person in ten holds an Enterprise seat and never uses it

import type { Atom } from './mock.ts';

export const LARGE_START = '2026-09-01';
const DISCOUNT = 0.9;

/** Input, output, cache read, 5-minute and 1-hour cache write: USD per million tokens. */
const PRICES: Record<string, [number, number, number, number, number]> = {
  'claude-opus-5-6': [4, 20, 0.2, 5, 8],
  'claude-opus-5-5': [4, 20, 0.2, 5, 8],
  'claude-sonnet-5-6': [2, 10, 0.1, 2.5, 4],
  'claude-sonnet-5': [2, 10, 0.2, 2.5, 4],
  'claude-sonnet-4-6': [3, 15, 0.3, 3.75, 6],
  'claude-haiku-5-5': [0.1, 0.5, 0.01, 0.125, 0.2],
  'claude-haiku-4-5-20251001': [1, 5, 0.1, 1.25, 2],
};

/** A repeatable number in [0, 1) for a label. */
function rnd(label: string): number {
  let h = 2166136261;
  for (let i = 0; i < label.length; i++) h = Math.imul(h ^ label.charCodeAt(i), 16777619);
  h = Math.imul(h ^ (h >>> 15), 2246822507);
  h = Math.imul(h ^ (h >>> 13), 3266489909);
  return ((h ^ (h >>> 16)) >>> 0) / 4294967296;
}
const vary = (label: string, spread: number) => 1 - spread + 2 * spread * rnd(label);

// ---------------------------------------------------------------------------
// People
// ---------------------------------------------------------------------------
export interface LargePerson { id: string; name: string; email: string; team: string; cost_centre: string }

const FIRST = ['Asha', 'Ben', 'Chloe', 'Dev', 'Elena', 'Farid', 'Grace', 'Hugo', 'Ines', 'Jonas', 'Kavya', 'Liam',
  'Mei', 'Nadia', 'Omar', 'Priya', 'Quinn', 'Rosa', 'Sam', 'Tara', 'Uma', 'Victor', 'Wen', 'Zoe'];
const LAST = ['Adler', 'Brook', 'Castell', 'Dorn', 'Ekholm'];
const TEAMS: Array<[string, string, number]> = [
  ['Engineering', 'CC-100', 45], ['Data', 'CC-200', 15], ['Support', 'CC-300', 20], ['Sales', 'CC-400', 18],
  ['Marketing', 'CC-500', 10], ['Finance', 'CC-600', 6], ['Legal', 'CC-700', 6],
];
export const LARGE_PEOPLE: LargePerson[] = TEAMS.flatMap(([team, cc, n]) => Array.from({ length: n }, () => ({ team, cc })))
  .map(({ team, cc }, i) => {
    const first = FIRST[i % FIRST.length];
    const last = LAST[Math.floor(i / FIRST.length)];
    return { id: `user_01MERIDIAN${String(i + 1).padStart(3, '0')}`, name: `${first} ${last}`,
      email: `${first}.${last}@meridian.test`.toLowerCase(), team, cost_centre: cc };
  });
/** Signed in to Claude Code with a Console account, so billed through the API. */
const CONSOLE_DEVELOPERS = LARGE_PEOPLE.filter((p) => p.team === 'Engineering').slice(0, 24);
/** Seat holders who never use it. */
export const LARGE_IDLE = LARGE_PEOPLE.filter((p) => p.team !== 'Engineering' && rnd(`idle|${p.id}`) < 0.16);
/** Heavy users who go past their seat's allowance onto usage credits. */
const ON_CREDITS = new Set(LARGE_PEOPLE.filter((p) => p.team === 'Data').slice(0, 4).map((p) => p.id));

export const LARGE_MEMBERS = LARGE_PEOPLE.map((p, i) => ({
  type: 'user', id: p.id, email: p.email, name: p.name, role: i === 0 ? 'owner' : 'user', added_at: '2026-08-20T09:00:00Z',
}));

// ---------------------------------------------------------------------------
// Console: workspaces, keys and their workloads
// ---------------------------------------------------------------------------
const ws = (id: string, name: string, color: string) =>
  ({ type: 'workspace', id: `wrkspc_01${id}`, name, created_at: '2026-08-20T00:00:00Z', archived_at: null as string | null, display_color: color });
export const LARGE_WORKSPACES = [
  ws('MDEFAULT', 'Default', '#999999'), ws('MSUPPORT', 'Support', '#6C5BB9'), ws('MLEGAL', 'Legal', '#3A7D5C'),
  ws('MENG', 'Engineering', '#2F6FB0'), ws('MDATA', 'Data', '#B0752F'), ws('MMARKETING', 'Marketing', '#B02F6F'),
  ws('MCODE', 'Claude Code', '#555555'),
];

interface Workload {
  key: string; workspace: string; model: string; perDay: number;
  /** Tokens for one request: uncached input, output, cache read, 5-minute cache write. */
  tokens: [number, number, number, number];
  batch?: boolean; searches?: number; from?: string; weekend?: number;
}
export const LARGE_WORKLOADS: Workload[] = [
  { key: 'support-agent', workspace: 'MSUPPORT', model: 'claude-sonnet-5-6', perDay: 9_000, tokens: [900, 450, 7_000, 300], weekend: 0.6 },
  { key: 'ticket-triage', workspace: 'MSUPPORT', model: 'claude-opus-5-6', perDay: 14_000, tokens: [1_200, 120, 0, 0], weekend: 0.6 },
  { key: 'contract-review', workspace: 'MLEGAL', model: 'claude-opus-5-6', perDay: 400, tokens: [38_000, 1_800, 0, 0], weekend: 0.05 },
  { key: 'code-review-bot', workspace: 'MENG', model: 'claude-opus-5-6', perDay: 1_500, tokens: [3_000, 2_200, 60_000, 4_000], weekend: 0.15 },
  { key: 'search-rerank', workspace: 'MENG', model: 'claude-haiku-5-5', perDay: 60_000, tokens: [1_500, 20, 0, 0], weekend: 0.8 },
  { key: 'nightly-summaries', workspace: 'MDATA', model: 'claude-sonnet-5-6', perDay: 20_000, tokens: [2_500, 300, 0, 0], batch: true, weekend: 1 },
  { key: 'catalog-tagging', workspace: 'MDATA', model: 'claude-haiku-4-5-20251001', perDay: 30_000, tokens: [600, 60, 0, 0], weekend: 1 },
  { key: 'fraud-notes', workspace: 'MDATA', model: 'claude-sonnet-4-6', perDay: 2_500, tokens: [2_200, 600, 0, 0], weekend: 0.7 },
  { key: 'research-sandbox', workspace: 'MDATA', model: 'claude-opus-5-5', perDay: 200, tokens: [5_000, 3_000, 0, 0], weekend: 0.1 },
  { key: 'marketing-copy', workspace: 'MMARKETING', model: 'claude-sonnet-5-6', perDay: 800, tokens: [1_500, 1_200, 0, 0], searches: 0.1, from: '2026-11-10', weekend: 0.1 },
  { key: 'old-prototype', workspace: 'MDEFAULT', model: 'claude-sonnet-5', perDay: 300, tokens: [2_000, 500, 0, 0], weekend: 1 },
];
const keyId = (name: string) => `apikey_01M${name.replace(/-/g, '').toUpperCase()}`;

export const largeApiKeys = () => LARGE_WORKLOADS.map((w) => ({
  type: 'api_key', id: keyId(w.key), name: w.key, partial_key_hint: null, status: 'active',
  created_at: `${w.from ?? '2026-08-20'}T00:00:00Z`, created_by: { id: LARGE_PEOPLE[0].id, type: 'user' }, expires_at: null as string | null,
  scope: { type: 'workspace', workspace_id: `wrkspc_01${w.workspace}` },
}));

// ---------------------------------------------------------------------------
// Usage
// ---------------------------------------------------------------------------
/** Rounded as the API reports it: cents with six decimals. */
const cents = (usd: number) => Math.round(usd * 1e8) / 1e6;
const monthsIn = (day: string) => (Date.parse(day) - Date.parse(LARGE_START)) / 86_400_000 / 30;
/** 8% more every 30 days. */
const growth = (day: string) => 1.08 ** monthsIn(day);
const isWeekend = (day: string) => [0, 6].includes(new Date(`${day}T00:00:00Z`).getUTCDay());

interface AtomInput {
  day: string; actor: Record<string, unknown>; model: string; product: string; workspace: string | null; key: string | null;
  requests: number; tokens: [number, number, number, number, number]; batch?: boolean; searches?: number; sessionHours?: number; free?: boolean;
}
function atom(a: AtomInput): Atom {
  const [uncached, output, cacheRead, cache5m, cache1h] = a.tokens.map((t) => Math.round(t * a.requests));
  const p = PRICES[a.model];
  const usd = (uncached * p[0] + output * p[1] + cacheRead * p[2] + cache5m * p[3] + cache1h * p[4]) / 1e6 * (a.batch ? 0.5 : 1);
  const cost = (listUsd: number): [number, number] => (a.free ? [0, 0] : [cents(listUsd * DISCOUNT), cents(listUsd)]);
  const webSearch = Math.round((a.searches ?? 0) * a.requests);
  return {
    day: a.day, actor: a.actor, model: a.model, product: a.product, workspace_id: a.workspace, api_key_id: a.key,
    service_tier: a.batch ? 'batch' : 'standard', uncached, output, cacheRead, cache5m, cache1h, webSearch, requests: a.requests,
    costs: { tokens: cost(usd), ...(webSearch ? { web_search: cost(webSearch * 0.01) } : {}), ...(a.sessionHours ? { session_usage: cost(a.sessionHours * 0.08) } : {}) },
  };
}
const person = (p: LargePerson) => ({ type: 'user_actor', user_id: p.id, email_address: p.email, name: p.name, deleted: false });

function consoleDay(day: string): Atom[] {
  const out: Atom[] = [];
  for (const w of LARGE_WORKLOADS) {
    if (w.from && day < w.from) continue;
    const spike = w.key === 'research-sandbox' && day >= '2026-11-17' && day <= '2026-11-19' ? 25 : 1;
    const requests = Math.round(w.perDay * growth(day) * (isWeekend(day) ? w.weekend ?? 1 : 1) * vary(`${w.key}|${day}`, 0.15) * spike);
    if (!requests) continue;
    out.push(atom({ day, actor: { type: 'api_actor', api_key_id: keyId(w.key) }, model: w.model, product: w.batch ? 'message_batches_api' : 'messages_api',
      workspace: `wrkspc_01${w.workspace}`, key: keyId(w.key), requests, tokens: [...w.tokens, 0], batch: w.batch, searches: w.searches }));
  }
  // An operations agent on Claude Managed Agents: a service account, no API key.
  const sessions = Math.round(120 * growth(day) * vary(`ops|${day}`, 0.2));
  out.push(atom({ day, actor: { type: 'service_account_actor', service_account_id: 'svac_01MOPSAGENT', name: 'ops-agent' }, model: 'claude-opus-5-6',
    product: 'managed_agents_api', workspace: 'wrkspc_01MENG', key: null, requests: sessions * 6, tokens: [2_000, 500, 20_000, 1_000, 0], sessionHours: sessions / 2 }));
  for (const p of CONSOLE_DEVELOPERS) {
    const seed = `code|${p.id}|${day}`;
    if (rnd(seed) > (isWeekend(day) ? 0.08 : 0.8)) continue;
    out.push(atom({ day, actor: person(p), model: rnd(`m|${p.id}`) < 0.6 ? 'claude-opus-5-6' : 'claude-sonnet-5-6', product: 'claude_code',
      workspace: 'wrkspc_01MCODE', key: null, requests: Math.round(150 * vary(`h|${p.id}`, 0.7) * vary(`v|${seed}`, 0.4) * growth(day)),
      tokens: [1_500, 700, 60_000, 0, 2_000] }));
  }
  return out;
}

function enterpriseDay(day: string): Atom[] {
  const out: Atom[] = [];
  const idle = new Set(LARGE_IDLE.map((p) => p.id));
  const developers = new Set(CONSOLE_DEVELOPERS.map((p) => p.id));
  for (const p of LARGE_PEOPLE) {
    if (idle.has(p.id)) continue;
    const habit = 0.25 + 0.65 * rnd(`habit|${p.id}`);
    const use = (product: string, share: number, model: string, perDay: number, tokens: AtomInput['tokens']) => {
      const seed = `${product}|${p.id}|${day}`;
      if (rnd(seed) > habit * share * (isWeekend(day) ? 0.12 : 1)) return;
      const requests = Math.max(1, Math.round(perDay * vary(`n|${seed}`, 0.6) * growth(day)));
      // Seat-covered usage reports zero cost; usage credits report a cost.
      out.push(atom({ day, actor: person(p), model, product, workspace: null, key: null, requests, tokens, free: !(ON_CREDITS.has(p.id) && product === 'cowork') }));
    };
    use('chat', 1, 'claude-sonnet-5-6', 18, [1_800, 600, 4_000, 0, 0]);
    if (p.team !== 'Engineering') use('cowork', p.team === 'Data' ? 0.9 : 0.35, 'claude-opus-5-6', 40, [2_500, 900, 25_000, 1_500, 0]);
    if (p.team === 'Finance' || p.team === 'Sales') use('office_agent', 0.5, 'claude-sonnet-5-6', 12, [3_000, 500, 6_000, 0, 0]);
    if (p.team === 'Engineering' && !developers.has(p.id)) use('claude_code', 0.9, 'claude-opus-5-6', 120, [1_500, 700, 60_000, 0, 2_000]);
  }
  return out;
}

export function largeAtomsForDay(family: 'console' | 'enterprise', day: string): Atom[] {
  if (day < LARGE_START) return [];
  return family === 'console' ? consoleDay(day) : enterpriseDay(day);
}

/** List User Activity for one day: one row per person, all products together. */
export function largeActivity(day: string): unknown[] {
  const byUser = new Map<string, Atom[]>();
  for (const a of largeAtomsForDay('enterprise', day)) {
    const id = String(a.actor.user_id);
    byUser.set(id, [...(byUser.get(id) ?? []), a]);
  }
  return [...byUser.values()].map((atoms) => {
    const n = (product: string) => atoms.filter((a) => a.product === product).reduce((t, a) => t + a.requests, 0);
    const code = n('claude_code');
    return {
      user: { type: 'user', id: atoms[0].actor.user_id, email_address: atoms[0].actor.email_address },
      chat_metrics: { message_count: n('chat'), distinct_conversation_count: Math.ceil(n('chat') / 6) },
      cowork_metrics: { message_count: n('cowork'), distinct_session_count: Math.ceil(n('cowork') / 15) },
      claude_code_metrics: {
        core_metrics: { commit_count: Math.round(code / 40), pull_request_count: Math.round(code / 100), distinct_session_count: Math.ceil(code / 50),
          lines_of_code: { added_count: code * 4, removed_count: code } },
        tool_actions: { edit_tool: { accepted_count: Math.round(code / 5), rejected_count: Math.round(code / 40) } },
      },
      web_search_count: 0,
    };
  });
}

/** People with any Enterprise usage in the `days` days up to and including `day`. */
export function largeActiveUsers(day: string, days: number): number {
  const ids = new Set<unknown>();
  for (let i = 0; i < days; i++) {
    const d = new Date(Date.parse(`${day}T00:00:00Z`) - i * 86_400_000).toISOString().slice(0, 10);
    for (const a of largeAtomsForDay('enterprise', d)) ids.add(a.actor.user_id);
  }
  return ids.size;
}

/** What a month of this organization costs, in USD: the figures its invoices carry. */
export function largeMonthCost(family: 'console' | 'enterprise', month: string): { amount: number; list: number } {
  let amount = 0; let list = 0;
  for (let t = Date.parse(`${month}-01T00:00:00Z`); new Date(t).toISOString().startsWith(month); t += 86_400_000) {
    for (const a of largeAtomsForDay(family, new Date(t).toISOString().slice(0, 10))) {
      for (const [c, l] of Object.values(a.costs)) { amount += c; list += l; }
    }
  }
  return { amount: Math.round(amount) / 100, list: Math.round(list) / 100 };
}
