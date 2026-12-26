import { describe, expect, it, vi } from 'vitest';
import { OPENAI_RATES, costOf, forwardChat, parseChatRequest, type Parsed } from '../../../supabase/functions/_shared/gateway';

const body = { model: 'gpt-4o-mini', messages: [{ role: 'user', content: 'hi' }] };
const parsed = () => parseChatRequest(body) as Extract<Parsed, { ok: true }>;
const answer = (data: unknown, status = 200) =>
  vi.fn(async () => new Response(JSON.stringify(data), { status })) as unknown as typeof fetch;

describe('parseChatRequest', () => {
  it.each([
    ['no body', null], ['no model', { messages: body.messages }], ['no messages', { model: 'gpt-4o' }],
    ['empty messages', { ...body, messages: [] }], ['null message', { ...body, messages: [null] }],
    ['streaming', { ...body, stream: true }], ['unpriced model', { ...body, model: 'claude-3-opus' }],
    ['object key as model', { ...body, model: 'constructor' }],
  ])('refuses %s', (_n, raw) => expect(parseChatRequest(raw)).toMatchObject({ ok: false, status: 400 }));
});

describe('forwardChat', () => {
  it('never answers when no provider key is set', async () => {
    const f = answer({});
    expect(await forwardChat(parsed(), undefined, f)).toMatchObject({ ok: false, status: 503 });
    expect(f).not.toHaveBeenCalled();
  });

  it('returns the provider answer untouched, with its metered usage', async () => {
    const data = { id: 'x', choices: [{ message: { tool_calls: [{ id: 't' }] } }], usage: { prompt_tokens: 1000, completion_tokens: 0 } };
    expect(await forwardChat(parsed(), 'k', answer(data))).toEqual({ ok: true, data, usage: { tokensIn: 1000, tokensOut: 0, cost: 0.00015 } });
  });

  it('does not invent usage', async () => {
    expect(await forwardChat(parsed(), 'k', answer({ id: 'x' }))).toMatchObject({ ok: true, usage: null });
  });

  it('passes provider errors on as errors', async () => {
    expect(await forwardChat(parsed(), 'k', answer({ error: { message: 'slow down' } }, 429)))
      .toMatchObject({ ok: false, status: 429, message: 'slow down' });
  });

  it("does not blame the caller's key, or leak ours, when ours is refused", async () => {
    const r = await forwardChat(parsed(), 'k', answer({ error: { message: 'Incorrect key: secret-ish' } }, 401));
    expect(r).toMatchObject({ ok: false, status: 502 });
    expect(JSON.stringify(r)).not.toContain('secret-ish');
  });

  it('reports network failures and timeouts', async () => {
    const boom = (e: Error) => vi.fn(async () => { throw e; }) as unknown as typeof fetch;
    expect(await forwardChat(parsed(), 'k', boom(new TypeError('x')))).toMatchObject({ ok: false, status: 502 });
    expect(await forwardChat(parsed(), 'k', boom(new DOMException('x', 'TimeoutError')))).toMatchObject({ ok: false, status: 504 });
  });

  it('has no minimum charge', () => expect(costOf(1, 1, { input: 0.15, cachedInput: 0.075, output: 0.6 })).toBe(0.000001));

  it('prices each listed model at its published rate', () => {
    const cost = (m: string, i: number, o: number, c?: number) => costOf(i, o, OPENAI_RATES[m], c);
    expect(cost('gpt-4o', 1_000_000, 1_000_000)).toBe(12.5);
    expect(cost('gpt-4o-mini', 1_000_000, 1_000_000)).toBe(0.75);
    expect(cost('gpt-6-luna', 200_000, 100_000)).toBe(0.07);
    // Above 272,000 prompt tokens the whole request costs more.
    expect(cost('gpt-6-luna', 272_000, 0)).toBe(0.0272);
    expect(cost('gpt-6-luna', 272_001, 100_000)).toBe(0.1294);
  });

  it('prices cached prompt tokens at the cached rate', async () => {
    const data = { id: 'x', usage: { prompt_tokens: 1000, completion_tokens: 0, prompt_tokens_details: { cached_tokens: 800 } } };
    expect(await forwardChat(parsed(), 'k', answer(data))).toMatchObject({ usage: { tokensIn: 1000, cost: 0.00009 } });
  });

  it('refuses models OpenAI has shut down', () => {
    for (const model of ['gpt-3.5-turbo', 'o1-preview']) expect(parseChatRequest({ ...body, model })).toMatchObject({ ok: false, status: 400 });
  });
});
