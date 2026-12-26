// @vitest-environment node
import { describe, expect, it, vi } from 'vitest';
import { healthReply, type Health } from '../../supabase/functions/_shared/opsHealth';

const token = 'x'.repeat(40);
const req = (over: Partial<{ method: string; url: string; authorization: string | null }> = {}) =>
  ({ method: 'GET', url: 'http://h/ops-health', authorization: `Bearer ${token}`, ...over });
const reads = (status: string) => async () => ({ status, checked_at: 't', checks: {} }) as Health;

describe('healthReply', () => {
  it('answers 200 when healthy and 503 when down', async () => {
    expect((await healthReply(req(), token, reads('ok'))).status).toBe(200);
    expect((await healthReply(req(), token, reads('down'))).status).toBe(503);
  });
  it('pages for attention only when asked to', async () => {
    expect((await healthReply(req(), token, reads('attention'))).status).toBe(200);
    expect((await healthReply(req({ url: 'http://h/ops-health?level=attention' }), token, reads('attention'))).status).toBe(503);
  });
  it('refuses a missing or wrong token without touching the database', async () => {
    const read = vi.fn(reads('ok'));
    for (const authorization of [null, '', 'Bearer ', 'Bearer wrong', `Bearer ${token}x`]) {
      expect((await healthReply(req({ authorization }), token, read)).status).toBe(401);
    }
    expect(read).not.toHaveBeenCalled();
  });
  it('never looks healthy when it cannot check', async () => {
    expect((await healthReply(req(), undefined, reads('ok'))).status).toBe(503);
    expect((await healthReply(req({ authorization: 'Bearer short' }), 'short', reads('ok'))).status).toBe(503);
    expect((await healthReply(req(), token, async () => { throw new Error('secret detail'); })).body).toEqual({ status: 'down', error: 'The database did not answer' });
    expect((await healthReply(req(), token, async () => null as unknown as Health)).status).toBe(503);
  });
  it('only reads', async () => {
    expect((await healthReply(req({ method: 'POST' }), token, reads('ok'))).status).toBe(405);
  });
});
