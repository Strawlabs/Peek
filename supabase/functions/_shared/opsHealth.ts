// The health endpoint's answer, separate from Deno so it can be tested.

export type Health = { status: 'ok' | 'attention' | 'down'; checked_at: string; checks: Record<string, unknown> };
export interface HealthReply { status: number; body: Record<string, unknown> }

/** Compares digests, so timing says nothing about the token. */
async function sameSecret(a: string, b: string): Promise<boolean> {
  const digest = async (s: string) => new Uint8Array(await crypto.subtle.digest('SHA-256', new TextEncoder().encode(s)));
  const [x, y] = await Promise.all([digest(a), digest(b)]);
  return x.reduce((diff, v, i) => diff | (v ^ y[i]), 0) === 0;
}

/**
 * 200 while healthy and 503 otherwise, which is what uptime monitors act on.
 * ?level=attention also answers 503 when only a customer's data needs a person.
 */
export async function healthReply(
  req: { method: string; url: string; authorization: string | null },
  token: string | undefined,
  read: () => Promise<Health>,
): Promise<HealthReply> {
  if (req.method !== 'GET' && req.method !== 'HEAD') return { status: 405, body: { error: 'Method not allowed' } };
  // Never look healthy when it cannot check: that would silence the monitor.
  if (!token || token.length < 32) return { status: 503, body: { status: 'down', error: 'PEEK_HEALTH_TOKEN is not set (32 characters or more)' } };
  const given = (req.authorization ?? '').replace(/^Bearer\s+/i, '');
  if (!given || !(await sameSecret(given, token))) return { status: 401, body: { error: 'Authentication required' } };
  try {
    const health = await read();
    if (!['ok', 'attention', 'down'].includes(health?.status)) throw new Error('unexpected answer');
    const strict = new URL(req.url).searchParams.get('level') === 'attention';
    return { status: health.status === 'ok' || (health.status === 'attention' && !strict) ? 200 : 503, body: { ...health } };
  } catch {
    return { status: 503, body: { status: 'down', error: 'The database did not answer' } };
  }
}
