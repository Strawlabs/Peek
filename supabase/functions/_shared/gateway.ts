/**
 * Forwarding rules for the OpenAI-compatible proxy (v1-chat-completions).
 *
 * The proxy only ever returns what the provider returned. When it can't
 * forward a request, or can't price it, it says so: it never makes up an
 * answer, a token count or a cost, because those would be read as real spend.
 */
import { redactSecrets } from './redact.ts';

export interface Rate { input: number; output: number }

/** USD per million tokens. A model that is not listed is refused, not guessed. */
export const OPENAI_RATES: Record<string, Rate> = {
  'gpt-4o': { input: 5.0, output: 15.0 },
  'gpt-4o-mini': { input: 0.15, output: 0.6 },
  'gpt-3.5-turbo': { input: 0.5, output: 1.5 },
  'o1-preview': { input: 15.0, output: 60.0 },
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

export function costOf(tokensIn: number, tokensOut: number, rate: Rate): number {
  return Number(((tokensIn * rate.input + tokensOut * rate.output) / 1_000_000).toFixed(6));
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

  const u = (data as { usage?: { prompt_tokens?: unknown; completion_tokens?: unknown } }).usage;
  const usage = u && isCount(u.prompt_tokens) && isCount(u.completion_tokens)
    ? { tokensIn: u.prompt_tokens, tokensOut: u.completion_tokens, cost: costOf(u.prompt_tokens, u.completion_tokens, req.rate) }
    : null;
  return { ok: true, data: data as Record<string, unknown>, usage };
}
