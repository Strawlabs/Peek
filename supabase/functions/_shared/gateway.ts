/**
 * Forwarding rules for the OpenAI-compatible proxy (v1-chat-completions).
 *
 * The proxy only ever returns what the provider returned. When it can't
 * forward a request, or can't price it, it says so: it never makes up an
 * answer, a token count or a cost, because those would be read as real spend.
 */
import { redactSecrets } from './redact.ts';

export interface Rate {
  input: number; output: number;
  /** Prompt tokens the provider served from its cache. */
  cachedInput: number;
  /** Above this many prompt tokens, the whole request costs more. */
  long?: { above: number; input: number; output: number; cachedInput: number };
}

/**
 * USD per million tokens, OpenAI's standard tier, checked 2026-12-26:
 *   https://developers.openai.com/api/docs/pricing
 *   https://developers.openai.com/api/docs/deprecations
 * A model that is not listed is refused, not guessed. gpt-4o and gpt-4o-mini
 * shut down on 2027-01-14, and OpenAI names gpt-6-luna as the replacement for
 * both: remove them then. gpt-3.5-turbo and o1-preview are already gone.
 */
export const OPENAI_RATES: Record<string, Rate> = {
  'gpt-6-luna': { input: 0.1, cachedInput: 0.01, output: 0.5, long: { above: 272_000, input: 0.2, cachedInput: 0.02, output: 0.75 } },
  'gpt-4o': { input: 2.5, cachedInput: 1.25, output: 10.0 },
  'gpt-4o-mini': { input: 0.15, cachedInput: 0.075, output: 0.6 },
};

export interface ChatRequest { model: string; messages: { role: string; content: unknown }[]; [k: string]: unknown }

export interface GatewayError { ok: false; status: number; type: string; message: string }
export type Parsed = { ok: true; body: ChatRequest; rate: Rate } | GatewayError;
export type Forwarded =
  | { ok: true; data: Record<string, unknown>; usage: { tokensIn: number; tokensOut: number; cost: number } | null }
  | GatewayError;

const fail = (status: number, type: string, message: string): GatewayError => ({ ok: false, status, type, message });

export function parseChatRequest(raw: unknown): Parsed {
  const invalid = (m: string) => fail(400, 'invalid_request_error', m);
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) return invalid('The request body must be a JSON object.');
  const body = raw as Record<string, unknown>;
  if (typeof body.model !== 'string' || !body.model) return invalid('model is required.');
  if (!Array.isArray(body.messages) || body.messages.length === 0
    || body.messages.some(m => !m || typeof m !== 'object')) {
    return invalid('messages must be a non-empty array.');
  }
  if (body.stream) return invalid('Streaming is not supported by the Peek gateway yet. Send the request without stream.');
  const rate = Object.hasOwn(OPENAI_RATES, body.model) ? OPENAI_RATES[body.model] : undefined;
  if (!rate) return invalid('This model is not available through the Peek gateway.');
  return { ok: true, body: body as ChatRequest, rate };
}

export function promptTextOf(body: ChatRequest): string {
  return body.messages.map(m => (typeof m.content === 'string' ? m.content : JSON.stringify(m.content ?? ''))).join('\n');
}

/** tokensIn includes the cached tokens, as in the provider's prompt_tokens. */
export function costOf(tokensIn: number, tokensOut: number, rate: Rate, cachedIn = 0): number {
  const r = rate.long && tokensIn > rate.long.above ? rate.long : rate;
  const cached = Math.min(cachedIn, tokensIn);
  return Number((((tokensIn - cached) * r.input + cached * r.cachedInput + tokensOut * r.output) / 1_000_000).toFixed(6));
}

const isCount = (n: unknown): n is number => typeof n === 'number' && Number.isInteger(n) && n >= 0;

export async function forwardChat(
  req: { body: ChatRequest; rate: Rate },
  apiKey: string | undefined,
  fetchImpl: typeof fetch = fetch,
  timeoutMs = 120_000,
): Promise<Forwarded> {
  if (!apiKey) return fail(503, 'peek_gateway_not_configured', 'The Peek gateway has no provider connected, so the request was not sent.');

  let res: Response;
  let data: unknown;
  try {
    res = await fetchImpl('https://api.openai.com/v1/chat/completions', {
      method: 'POST',
      headers: { Authorization: `Bearer ${apiKey}`, 'Content-Type': 'application/json' },
      body: JSON.stringify(req.body),
      signal: AbortSignal.timeout(timeoutMs),
    });
    data = await res.json();
  } catch (err) {
    return (err as Error)?.name === 'TimeoutError'
      ? fail(504, 'peek_upstream_error', 'The provider did not answer in time.')
      : fail(502, 'peek_upstream_error', 'The provider could not be reached or sent an unreadable answer.');
  }

  if (!res.ok) {
    // A 401/403 here is about Peek's provider key, not the caller's Peek key.
    if (res.status === 401 || res.status === 403) {
      return fail(502, 'peek_upstream_error', 'The provider refused the gateway\'s credentials.');
    }
    const message = (data as { error?: { message?: unknown } } | null)?.error?.message;
    return fail(res.status, 'peek_upstream_error', typeof message === 'string' ? redactSecrets(message) : 'The provider returned an error.');
  }
  if (!data || typeof data !== 'object') return fail(502, 'peek_upstream_error', 'The provider sent an unreadable answer.');

  const u = (data as { usage?: { prompt_tokens?: unknown; completion_tokens?: unknown; prompt_tokens_details?: { cached_tokens?: unknown } | null } }).usage;
  const cached = u?.prompt_tokens_details?.cached_tokens;
  const usage = u && isCount(u.prompt_tokens) && isCount(u.completion_tokens)
    ? { tokensIn: u.prompt_tokens, tokensOut: u.completion_tokens, cost: costOf(u.prompt_tokens, u.completion_tokens, req.rate, isCount(cached) ? cached : 0) }
    : null;
  return { ok: true, data: data as Record<string, unknown>, usage };
}
