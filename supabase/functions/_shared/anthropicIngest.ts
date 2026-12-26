// Shared ingestion logic for the Anthropic Usage & Cost Admin API.
// Used by both connect-anthropic (initial sync on connect) and
// ingest-anthropic-usage (on-demand "Sync Now" resync).

const ANTHROPIC_VERSION = '2023-06-01';
const MAX_DAY_BUCKETS_PER_REQUEST = 31; // Anthropic's documented 1d-granularity limit

// Known public Claude pricing ($/1M tokens) used only for the cost-unit sanity check —
// not authoritative billing, just enough to catch a cents/dollars parsing mistake.
const KNOWN_RATES_PER_MILLION: Record<string, number> = {
  'claude-opus-5': 15,
  'claude-sonnet-5': 3,
  'claude-haiku-4-5-20251001': 0.8,
  'claude-3-5-sonnet': 3,
  'claude-3-haiku': 0.25,
};

interface UsageReportRow {
  starting_at: string;
  ending_at: string;
  model?: string;
  api_key_id?: string | null;
  workspace_id?: string | null;
  service_tier?: string;
  context_window?: string;
  uncached_input_tokens?: number;
  cached_input_tokens?: number;
  cache_creation_input_tokens?: number;
  output_tokens?: number;
}

interface CostReportRow {
  starting_at: string;
  ending_at: string;
  workspace_id?: string | null;
  description?: string;
  amount?: string;
  currency?: string;
}

function isoDate(d: Date): string {
  return d.toISOString();
}

function bucketId(orgId: string, provider: string, bucketStart: string, bucketWidth: string, model: string, apiKeyId: string, workspaceId: string, serviceTier: string): string {
  return ['usage', orgId, provider, bucketStart, bucketWidth, model, apiKeyId, workspaceId, serviceTier].join('|');
}

function costId(orgId: string, provider: string, bucketStart: string, workspaceId: string, description: string): string {
  return ['cost', orgId, provider, bucketStart, workspaceId, description].join('|');
}

async function fetchAllPages<T>(baseUrl: string, adminKey: string, extraParams: Record<string, string> = {}): Promise<T[]> {
  const results: T[] = [];
  let page: string | undefined;

  for (let guard = 0; guard < 50; guard++) {
    const url = new URL(baseUrl);
    for (const [k, v] of Object.entries(extraParams)) url.searchParams.set(k, v);
    if (page) url.searchParams.set('page', page);

    const res = await fetch(url.toString(), {
      headers: { 'x-api-key': adminKey, 'anthropic-version': ANTHROPIC_VERSION },
    });
    const data = await res.json();

    if (!res.ok) {
      throw new Error(data?.error?.message || `Anthropic API error (${res.status}) calling ${baseUrl}`);
    }

    if (Array.isArray(data.data)) results.push(...data.data);
    if (!data.has_more) break;
    page = data.next_page;
    if (!page) break;
  }

  return results;
}

export interface IngestResult {
  usageBucketsIngested: number;
  costBucketsIngested: number;
  windowsWalked: number;
  costUnitWarning: string | null;
  rangeStart: string;
  rangeEnd: string;
}

export async function runAnthropicIngestion(
  supabaseAdmin: any,
  orgId: string,
  adminKey: string,
  sinceDays: number
): Promise<IngestResult> {
  const now = new Date();
  const rangeStart = new Date(now.getTime() - sinceDays * 24 * 60 * 60 * 1000);

  let usageBucketsIngested = 0;
  let costBucketsIngested = 0;
  let windowsWalked = 0;
  let costUnitWarning: string | null = null;

  // Walk the range in <= 31-day windows (Anthropic's 1d-bucket-width limit).
  let windowStart = new Date(rangeStart);
  while (windowStart < now) {
    const windowEnd = new Date(Math.min(windowStart.getTime() + MAX_DAY_BUCKETS_PER_REQUEST * 24 * 60 * 60 * 1000, now.getTime()));
    windowsWalked++;

    const usageRows = await fetchAllPages<UsageReportRow>(
      'https://api.anthropic.com/v1/organizations/usage_report/messages',
      adminKey,
      { starting_at: isoDate(windowStart), ending_at: isoDate(windowEnd), bucket_width: '1d' }
    );

    const usageUpserts = usageRows.map((r) => {
      const model = r.model || '';
      const apiKeyId = r.api_key_id || '';
      const workspaceId = r.workspace_id || '';
      const serviceTier = r.service_tier || '';
      return {
        id: bucketId(orgId, 'anthropic', r.starting_at, '1d', model, apiKeyId, workspaceId, serviceTier),
        org_id: orgId,
        provider: 'anthropic',
        bucket_start: r.starting_at,
        bucket_end: r.ending_at,
        bucket_width: '1d',
        model: r.model || null,
        api_key_id: r.api_key_id || null,
        workspace_id: r.workspace_id || null,
        service_tier: r.service_tier || null,
        context_window: r.context_window || null,
        uncached_input_tokens: r.uncached_input_tokens || 0,
        cached_input_tokens: r.cached_input_tokens || 0,
        cache_creation_tokens: r.cache_creation_input_tokens || 0,
        output_tokens: r.output_tokens || 0,
      };
    });

    if (usageUpserts.length > 0) {
      const { error } = await supabaseAdmin.from('usage_buckets').upsert(usageUpserts, { onConflict: 'id' });
      if (error) throw new Error(`Failed to upsert usage_buckets: ${error.message}`);
      usageBucketsIngested += usageUpserts.length;
    }

    const costRows = await fetchAllPages<CostReportRow>(
      'https://api.anthropic.com/v1/organizations/cost_report',
      adminKey,
      { starting_at: isoDate(windowStart), ending_at: isoDate(windowEnd), 'group_by[]': 'workspace_id' }
    );

    const costUpserts = costRows.map((r) => {
      const raw = r.amount || '0';
      // Anthropic's docs are inconsistent across sibling APIs about whether amounts are
      // whole-dollar decimal strings or cents. Parse as-is, then sanity-check below.
      const parsed = parseFloat(raw);
      return {
        id: costId(orgId, 'anthropic', r.starting_at, r.workspace_id || '', r.description || ''),
        org_id: orgId,
        provider: 'anthropic',
        bucket_start: r.starting_at,
        bucket_end: r.ending_at,
        workspace_id: r.workspace_id || null,
        description: r.description || null,
        cost_usd: isNaN(parsed) ? 0 : parsed,
        raw_value: raw,
      };
    });

    if (costUpserts.length > 0) {
      const { error } = await supabaseAdmin.from('cost_buckets').upsert(costUpserts, { onConflict: 'id' });
      if (error) throw new Error(`Failed to upsert cost_buckets: ${error.message}`);
      costBucketsIngested += costUpserts.length;
    }

    // Cost-unit sanity check: compare implied $/M-tokens against known Claude pricing for
    // any model we recognize. A ~100x mismatch means we likely parsed cents as dollars (or vice versa).
    for (const u of usageUpserts) {
      if (!u.model || !KNOWN_RATES_PER_MILLION[u.model]) continue;
      const totalTokens = u.uncached_input_tokens + u.cached_input_tokens + u.output_tokens;
      if (totalTokens === 0) continue;
      const matchingCost = costUpserts.find((c) => c.bucket_start === u.bucket_start && (c.workspace_id || '') === (u.workspace_id || ''));
      if (!matchingCost || matchingCost.cost_usd === 0) continue;
      const impliedRatePerMillion = (matchingCost.cost_usd / totalTokens) * 1_000_000;
      const knownRate = KNOWN_RATES_PER_MILLION[u.model];
      const ratio = impliedRatePerMillion / knownRate;
      if (ratio > 50 || ratio < 0.02) {
        costUnitWarning = `Possible unit mismatch: implied $${impliedRatePerMillion.toFixed(2)}/M tokens for ${u.model} vs known ~$${knownRate}/M — check whether cost_report amounts are cents, not dollars.`;
      }
    }

    windowStart = windowEnd;
  }

  return {
    usageBucketsIngested,
    costBucketsIngested,
    windowsWalked,
    costUnitWarning,
    rangeStart: isoDate(rangeStart),
    rangeEnd: isoDate(now),
  };
}

export async function validateAnthropicAdminKey(adminKey: string): Promise<{ ok: boolean; error?: string }> {
  const yesterday = new Date(Date.now() - 24 * 60 * 60 * 1000);
  const today = new Date();
  const url = new URL('https://api.anthropic.com/v1/organizations/usage_report/messages');
  url.searchParams.set('starting_at', isoDate(yesterday));
  url.searchParams.set('ending_at', isoDate(today));
  url.searchParams.set('bucket_width', '1d');

  const res = await fetch(url.toString(), {
    headers: { 'x-api-key': adminKey, 'anthropic-version': ANTHROPIC_VERSION },
  });

  if (res.ok) return { ok: true };

  const data = await res.json().catch(() => ({}));
  return { ok: false, error: data?.error?.message || `Anthropic rejected the key (HTTP ${res.status}).` };
}
