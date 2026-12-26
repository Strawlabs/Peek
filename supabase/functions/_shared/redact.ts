// W5.5: one list of secret shapes, used by
//   * redactSecrets: every log line and stored error message from the edge
//     functions and the ingestion worker;
//   * the repository secret scan (src/test/secretScan.test.ts), which fails CI
//     if a tracked file holds something shaped like a real key.
//
// KEY_PATTERNS are the shapes of real credentials, strict enough that a masked
// fingerprint (sk-ant-admin01-…e8e8) or a short test fixture does not match.
// redactSecrets also masks bearer tokens, api-key headers, JWTs and private key
// blocks, which are too generic to scan source for.

export interface KeyPattern { name: string; re: RegExp; mask: string }

export const KEY_PATTERNS: KeyPattern[] = [
  { name: 'anthropic', re: /sk-ant-(?:api|admin|oat)[0-9]{2}-[A-Za-z0-9_-]{20,}/g, mask: 'sk-ant-[redacted]' },
  { name: 'openai', re: /sk-(?:proj|admin|svcacct|None)-[A-Za-z0-9_-]{20,}/g, mask: 'sk-[redacted]' },
  { name: 'cursor', re: /crsr_[A-Za-z0-9]{32,}/g, mask: 'crsr_[redacted]' },
  { name: 'peek_virtual_key', re: /pk_live_[0-9a-f]{48}/g, mask: 'pk_live_[redacted]' },
  { name: 'resend', re: /re_[A-Za-z0-9]{8}_[A-Za-z0-9]{20,}/g, mask: 're_[redacted]' },
  { name: 'supabase_secret', re: /sb_secret_[A-Za-z0-9_-]{20,}/g, mask: 'sb_secret_[redacted]' },
  { name: 'aws_access_key', re: /\b(?:AKIA|ASIA)[0-9A-Z]{16}\b/g, mask: '[redacted-aws-key]' },
  { name: 'github_token', re: /\bgh[pousr]_[A-Za-z0-9]{36,}\b/g, mask: 'gh_[redacted]' },
  { name: 'google_api_key', re: /\bAIza[0-9A-Za-z_-]{35}\b/g, mask: '[redacted-google-key]' },
  { name: 'private_key', re: /-----BEGIN (?:[A-Z]+ )?PRIVATE KEY-----[\s\S]*?-----END (?:[A-Z]+ )?PRIVATE KEY-----/g, mask: '[redacted-private-key]' },
];

const GENERIC: Array<[RegExp, string]> = [
  // Any Anthropic- or OpenAI-style key, even short or truncated ones, in logs.
  [/sk-ant-[A-Za-z0-9_.-]+/g, 'sk-ant-[redacted]'],
  [/sk-[A-Za-z0-9_-]{16,}/g, 'sk-[redacted]'],
  [/Bearer\s+[^\s"',]+/gi, 'Bearer [redacted]'],
  [/((?:x-api-key|api[_-]?key|apikey|authorization|password|secret)["']?\s*[:=]\s*["']?)(?!Bearer\s|\[redacted)[^\s"',}&]+/gi, '$1[redacted]'],
  [/\beyJ[A-Za-z0-9_-]{8,}\.eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}/g, '[redacted-jwt]'],
];

/** Masks anything shaped like a credential. Idempotent. */
export function redactSecrets(text: string): string {
  let out = text;
  for (const p of KEY_PATTERNS) out = out.replace(p.re, p.mask);
  for (const [re, mask] of GENERIC) out = out.replace(re, mask);
  return out;
}

/** Every match of a real-key shape in a text, for the repository scan. */
export function findKeys(text: string): Array<{ name: string; index: number }> {
  const found: Array<{ name: string; index: number }> = [];
  for (const p of KEY_PATTERNS) {
    for (const m of text.matchAll(p.re)) found.push({ name: p.name, index: m.index ?? 0 });
  }
  return found;
}
