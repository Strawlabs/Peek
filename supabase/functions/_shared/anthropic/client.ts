// Minimal client for Anthropic's organization reporting APIs, written for the
// Usage and Cost Analytics API (beta) and the Claude Enterprise Analytics API.
// Docs checked 2026-12-06:
//   https://platform.claude.com/docs/en/manage-claude/usage-cost-analytics-api
//   https://platform.claude.com/docs/en/manage-claude/analytics-api
// and, for the directory and Compliance Activity Feed, 2026-12-07:
//   https://platform.claude.com/docs/en/manage-claude/user-management
//   https://platform.claude.com/docs/en/manage-claude/compliance-activity-feed
//
// Runs unchanged in Deno (edge functions) and Node (Vitest): it only uses fetch.
// The credential is held in memory for the life of the client and is never
// logged, returned or included in an error.
import { redactSecrets } from '../redact.ts';

export const ANTHROPIC_API_BASE = 'https://api.anthropic.com';
export const ANTHROPIC_VERSION = '2026-10-21';
export const ANALYTICS_USAGE_COST_BETA = 'analytics-usage-cost-2026-08-24';

export type Credential =
  | { type: 'api_key'; value: string } // Console Admin key, or Enterprise key with read:analytics
  | { type: 'oauth_token'; value: string }; // OAuth / WIF token with org:admin

export type QueryValue = string | number | boolean | null | undefined | readonly string[];
export type Query = Record<string, QueryValue>;

export type ErrorKind =
  | 'unauthorized' // 401: bad or expired credential
  | 'forbidden' // 403: credential lacks the scope or the org lacks the feature
  | 'not_found' // 404: endpoint not offered to this org type
  | 'hipaa_unsupported' // 400 from an analytics endpoint on a HIPAA-ready org
  | 'bad_request' // other 400s, e.g. a date before 2026-01-01
  | 'rate_limited' // 429 after retries
  | 'cursor_expired' // 410 after restarts
  | 'server_error' // 5xx / 529 after retries
  | 'network'; // fetch failed

export class AnthropicApiError extends Error {
  readonly status: number;
  readonly kind: ErrorKind;
  readonly apiType: string | null;
  readonly path: string;
  constructor(status: number, kind: ErrorKind, message: string, path: string, apiType: string | null = null) {
    super(message);
    this.name = 'AnthropicApiError';
    this.status = status;
    this.kind = kind;
    this.apiType = apiType;
    this.path = path;
  }
}

export interface ClientOptions {
  credential: Credential;
  baseUrl?: string;
  fetchImpl?: typeof fetch;
  sleep?: (ms: number) => Promise<void>;
  maxRetries?: number;
  maxPages?: number;
  /** Minimum gap between requests; the Enterprise Analytics API allows 60/min per org. */
  minIntervalMs?: number;
  now?: () => number;
}

/**
 * A list page. Analytics, groups and Compliance org data page with
 * `page` / `next_page`; Admin users and the Activity Feed page by ID with
 * `after_id` / `last_id` (+ `has_more`).
 */
export interface Page<T> {
  data: T[];
  has_more?: boolean;
  next_page?: string | null;
  first_id?: string | null;
  last_id?: string | null;
  data_refreshed_at?: string | null;
}

const RETRYABLE = new Set([429, 500, 502, 503, 504, 529]);

/** Builds `a=1&b[]=x&b[]=y`; array parameters use the documented `name[]` form. */
export function buildQuery(query: Query): string {
  const parts: string[] = [];
  for (const [key, value] of Object.entries(query)) {
    if (value === undefined || value === null || value === '') continue;
    if (Array.isArray(value)) {
      for (const item of value) parts.push(`${encodeURIComponent(key)}[]=${encodeURIComponent(item)}`);
    } else {
      parts.push(`${encodeURIComponent(key)}=${encodeURIComponent(String(value))}`);
    }
  }
  return parts.join('&');
}

/** Never let a key-shaped string reach an error message or log line. */
/** Masks credentials in error text (the shared W5.5 redactor). */
export function redact(text: string): string {
  return redactSecrets(text);
}

function classify(status: number, message: string, path: string): ErrorKind {
  if (status === 401) return 'unauthorized';
  if (status === 403) return 'forbidden';
  if (status === 404) return 'not_found';
  if (status === 410) return 'cursor_expired';
  if (status === 429) return 'rate_limited';
  if (status === 400) {
    return /hipaa/i.test(message) && path.includes('/analytics/') ? 'hipaa_unsupported' : 'bad_request';
  }
  return status >= 500 ? 'server_error' : 'bad_request';
}

// Hosts a local stack reaches over plain http (the Anthropic mock behind the
// Supabase gateway). Anywhere else the key only travels over https.
const LOCAL_HTTP_HOSTS = new Set(['localhost', '127.0.0.1', '[::1]', 'kong', 'host.docker.internal']);

/** The API base, refused unless https (or http to a local development host): the credential is sent to it. */
export function checkedBaseUrl(raw: string): string {
  let u: URL;
  try {
    u = new URL(raw);
  } catch {
    throw new Error('ANTHROPIC_API_BASE is not a URL');
  }
  const local = LOCAL_HTTP_HOSTS.has(u.hostname) || u.hostname.endsWith('.localhost');
  if (u.protocol !== 'https:' && !(u.protocol === 'http:' && local)) {
    throw new Error('ANTHROPIC_API_BASE must be https (http only for a local development host)');
  }
  if (u.username || u.password || u.search || u.hash) throw new Error('ANTHROPIC_API_BASE must be a plain base URL');
  return raw.replace(/\/+$/, '');
}

export class AnthropicAdminClient {
  private readonly credential: Credential;
  private readonly baseUrl: string;
  private readonly fetchImpl: typeof fetch;
  private readonly sleep: (ms: number) => Promise<void>;
  private readonly maxRetries: number;
  private readonly maxPages: number;
  private readonly minIntervalMs: number;
  private readonly now: () => number;
  private lastRequestAt = 0;
  requestCount = 0;

  constructor(opts: ClientOptions) {
    if (!opts.credential?.value || /\s/.test(opts.credential.value)) {
      throw new AnthropicApiError(401, 'unauthorized', 'A credential is required', '');
    }
    this.credential = opts.credential;
    this.baseUrl = checkedBaseUrl(opts.baseUrl ?? ANTHROPIC_API_BASE);
    this.fetchImpl = opts.fetchImpl ?? fetch;
    this.sleep = opts.sleep ?? ((ms) => new Promise((r) => setTimeout(r, ms)));
    this.maxRetries = opts.maxRetries ?? 4;
    this.maxPages = opts.maxPages ?? 500;
    this.minIntervalMs = opts.minIntervalMs ?? 0;
    this.now = opts.now ?? (() => Date.now());
  }

  private headers(beta?: string): Record<string, string> {
    const h: Record<string, string> = {
      'anthropic-version': ANTHROPIC_VERSION,
      accept: 'application/json',
    };
    if (beta) h['anthropic-beta'] = beta;
    if (this.credential.type === 'api_key') h['x-api-key'] = this.credential.value;
    else h['authorization'] = `Bearer ${this.credential.value}`;
    return h;
  }

  /** One GET with retries for 429/5xx. Throws AnthropicApiError on failure. */
  async get<T>(path: string, query: Query = {}, beta?: string): Promise<T> {
    const qs = buildQuery(query);
    const url = `${this.baseUrl}${path}${qs ? `?${qs}` : ''}`;
    for (let attempt = 0; ; attempt++) {
      const wait = this.lastRequestAt + this.minIntervalMs - this.now();
      if (wait > 0) await this.sleep(wait);
      this.lastRequestAt = this.now();
      this.requestCount++;

      let res: Response;
      try {
        res = await this.fetchImpl(url, { method: 'GET', headers: this.headers(beta) });
      } catch (e) {
        if (attempt < this.maxRetries) {
          await this.sleep(this.backoff(attempt));
          continue;
        }
        throw new AnthropicApiError(0, 'network', redact(`Could not reach ${path}: ${(e as Error).message}`), path);
      }

      if (res.ok) return (await res.json()) as T;

      let apiType: string | null = null;
      let message = `HTTP ${res.status}`;
      try {
        const body = (await res.json()) as { error?: { type?: string; message?: string } };
        apiType = body?.error?.type ?? null;
        if (body?.error?.message) message = body.error.message;
      } catch {
        // non-JSON error body
      }
      message = redact(message);

      if (RETRYABLE.has(res.status) && attempt < this.maxRetries) {
        const retryAfter = Number(res.headers.get('retry-after'));
        await this.sleep(Number.isFinite(retryAfter) && retryAfter > 0 ? Math.min(retryAfter, 60) * 1000 : this.backoff(attempt));
        continue;
      }
      throw new AnthropicApiError(res.status, classify(res.status, message, path), message, path, apiType);
    }
  }

  private backoff(attempt: number): number {
    const base = Math.min(500 * 2 ** attempt, 15_000);
    return base / 2 + Math.floor(Math.random() * (base / 2));
  }

  /**
   * Fetches every page. A cursor can expire when the data refreshes (HTTP 410):
   * then pagination restarts from page one and earlier pages are discarded, so
   * the result is always one consistent export.
   */
  async getAll<T>(path: string, query: Query, beta?: string, maxRestarts = 2): Promise<{ rows: T[]; pages: number; data_refreshed_at: string | null }> {
    for (let restart = 0; ; restart++) {
      const rows: T[] = [];
      let pages = 0;
      let refreshed: string | null = null;
      let cursor: Query | null = {};
      try {
        do {
          const page: Page<T> = await this.get<Page<T>>(path, { ...query, ...cursor }, beta);
          pages++;
          rows.push(...(page.data ?? []));
          if (pages === 1) refreshed = page.data_refreshed_at ?? null;
          // A next_page token wins; otherwise continue after the last ID while has_more.
          cursor = page.next_page && page.has_more !== false ? { page: page.next_page }
            : page.has_more && page.last_id ? { after_id: page.last_id } : null;
          if (page.has_more && !cursor) break;
          if (pages >= this.maxPages) {
            throw new AnthropicApiError(0, 'bad_request', `Stopped after ${pages} pages of ${path}; narrow the date range`, path);
          }
        } while (cursor);
        return { rows, pages, data_refreshed_at: refreshed };
      } catch (e) {
        if (e instanceof AnthropicApiError && e.kind === 'cursor_expired' && restart < maxRestarts) continue;
        throw e;
      }
    }
  }
}
