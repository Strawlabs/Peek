// @vitest-environment node
// W5.5: the shared redactor and the repository secret scan.
import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { describe, expect, it } from 'vitest';
import { findKeys, KEY_PATTERNS, redactSecrets } from '../../../supabase/functions/_shared/redact';
import { checkedBaseUrl, redact } from '../../../supabase/functions/_shared/anthropic/client';
import { scrub } from '../../../services/ingestion-worker/src/worker';

// Built at runtime so this file never holds a key-shaped literal.
const r = (n: number, c = 'A') => c.repeat(n);
const PEM_LABEL = ['PRIVATE', 'KEY'].join(' ');
const FAKE = {
  anthropic: `sk-ant-admin01-${r(40)}`,
  anthropicApi: `sk-ant-api03-${r(30, 'b')}_${r(10, 'C')}`,
  openai: `sk-proj-${r(40, 'x')}`,
  openaiAdmin: `sk-admin-${r(30, 'y')}`,
  cursor: `crsr_${r(40, 'z')}`,
  peek: `pk_live_${r(48, 'f')}`,
  resend: `re_${r(8, 'Q')}_${r(24, 'w')}`,
  supabase: `sb_secret_${r(30, 'k')}`,
  aws: `AKIA${r(16, 'Z')}`,
  github: `ghp_${r(36, 'g')}`,
  google: `AIza${r(35, 'h')}`,
  pem: `-----BEGIN ${PEM_LABEL}-----\n${r(64, 'M')}\n-----END ${PEM_LABEL}-----`,
  jwt: `eyJ${r(20, 'a')}.eyJ${r(30, 'b')}.${r(43, 'c')}`,
};

describe('redactSecrets', () => {
  it.each(Object.entries(FAKE))('masks a %s credential', (_name, secret) => {
    const out = redactSecrets(`failed with ${secret} at step 2`);
    expect(out).not.toContain(secret);
    expect(out).toMatch(/redacted/);
    expect(out.startsWith('failed with ')).toBe(true);
    expect(out.endsWith(' at step 2')).toBe(true);
  });

  it('masks bearer tokens, api-key headers and password fields', () => {
    expect(redactSecrets('Authorization: Bearer abc.def-ghi')).toBe('Authorization: Bearer [redacted]');
    expect(redactSecrets('authorization=tok123')).toBe('authorization=[redacted]');
    expect(redactSecrets('curl -H "Bearer tok123"')).toBe('curl -H "Bearer [redacted]"');
    expect(redactSecrets('{"x-api-key":"k-123","n":1}')).toBe('{"x-api-key":"[redacted]","n":1}');
    expect(redactSecrets('url?apikey=abc&x=1')).toBe('url?apikey=[redacted]&x=1');
    expect(redactSecrets('password=hunter2 user=pat')).toBe('password=[redacted] user=pat');
  });

  it('masks keys inside a JSON log line and leaves it parseable', () => {
    const line = JSON.stringify({ severity: 'ERROR', message: `Anthropic said: invalid ${FAKE.anthropic}`, org: 'org_a' });
    const out = redactSecrets(line);
    expect(out).not.toContain(FAKE.anthropic);
    expect(JSON.parse(out)).toMatchObject({ severity: 'ERROR', org: 'org_a' });
  });

  it('is idempotent', () => {
    const once = redactSecrets(Object.values(FAKE).join(' '));
    expect(redactSecrets(once)).toBe(once);
  });

  it('leaves ordinary text, ids and hashes alone', () => {
    const benign = [
      'connector 3f2b8c1e-0000-4000-8000-000000000001 synced 42 rows',
      `sha256 ${'ab'.repeat(32)}`,
      'model claude-test-model, workspace wrkspc_W, apikey_K1',
      'see https://example.test/docs?page=2',
    ];
    for (const t of benign) expect(redactSecrets(t)).toBe(t);
  });

  it('masks even a displayed fingerprint prefix in logs (safe side)', () => {
    expect(redactSecrets('fingerprint sk-ant-admin01-…e8e8')).toBe('fingerprint sk-ant-[redacted]…e8e8');
  });

  it('is what the Anthropic client and the worker use', () => {
    const t = `x ${FAKE.anthropic} Bearer ${FAKE.jwt} ${FAKE.openai}`;
    expect(redact(t)).toBe(redactSecrets(t));
    expect(scrub(t)).toBe(redactSecrets(t));
  });
});

describe('findKeys', () => {
  it('finds every real-key shape and names it', () => {
    const names = [...new Set(findKeys(Object.values(FAKE).join('\n')).map((f) => f.name))].sort();
    expect(names).toEqual(KEY_PATTERNS.map((p) => p.name).sort());
  });
  it('does not flag short fixtures or masked fingerprints', () => {
    expect(findKeys("const k = 'sk-ant-admin01-test'; fp = 'sk-ant-admin01-…e8e8'; 'sk-proj-short'")).toEqual([]);
  });
});

describe('repository secret scan', () => {
  it('no tracked file holds a real-key shape', () => {
    const files = execFileSync('git', ['ls-files', '-z'], { encoding: 'utf8', maxBuffer: 64 * 1024 * 1024 })
      .split('\0').filter((f) => f && !/\.(png|jpe?g|gif|webp|ico|pdf|woff2?|ttf|lock)$|package-lock\.json$|deno\.lock$/.test(f));
    expect(files.length).toBeGreaterThan(100);
    const hits: string[] = [];
    for (const f of files) {
      let text: string;
      try {
        text = readFileSync(f, 'utf8');
      } catch {
        continue; // listed but deleted in the working tree
      }
      for (const k of findKeys(text)) {
        hits.push(`${f}:${text.slice(0, k.index).split('\n').length} ${k.name}`);
      }
    }
    expect(hits).toEqual([]);
  });
});

describe('Anthropic API base URL', () => {
  it('only sends the key over https, or http to a local development host', () => {
    expect(checkedBaseUrl('https://api.anthropic.com/')).toBe('https://api.anthropic.com');
    expect(checkedBaseUrl('http://kong:8000/functions/v1/anthropic-mock')).toBe('http://kong:8000/functions/v1/anthropic-mock');
    expect(checkedBaseUrl('http://127.0.0.1:54321/functions/v1/anthropic-mock')).toBe('http://127.0.0.1:54321/functions/v1/anthropic-mock');
    expect(() => checkedBaseUrl('http://api.anthropic.com')).toThrow(/https/);
    expect(() => checkedBaseUrl('http://10.0.0.5:8080')).toThrow(/https/);
    expect(() => checkedBaseUrl('ftp://api.anthropic.com')).toThrow(/https/);
    expect(() => checkedBaseUrl('https://user:pw@api.anthropic.com')).toThrow(/plain/);
    expect(() => checkedBaseUrl('not a url')).toThrow(/not a URL/);
  });
});
