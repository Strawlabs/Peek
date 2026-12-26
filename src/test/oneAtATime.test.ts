import { describe, expect, it } from 'vitest';
import { oneAtATime } from '../lib/oneAtATime';

describe('oneAtATime', () => {
  it('creates once when several events check and create together', async () => {
    let workspaces = 0;
    const ensure = () => oneAtATime('t', async () => {
      const seen = workspaces;
      await new Promise((r) => setTimeout(r, 2));
      if (seen === 0) workspaces += 1;
    });
    await Promise.all([ensure(), ensure(), ensure(), ensure()]);
    expect(workspaces).toBe(1);
  });
  it('carries on after a failure', async () => {
    const failed = oneAtATime('t', () => Promise.reject(new Error('x')));
    const next = oneAtATime('t', () => Promise.resolve('ok'));
    await expect(failed).rejects.toThrow('x');
    await expect(next).resolves.toBe('ok');
  });
});
