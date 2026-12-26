// Validates the normaliser v3 assumptions against a real Anthropic organization.
//
//   ANTHROPIC_ADMIN_KEY=<key> node scripts/validate-anthropic-org.ts --from 2026-11-01 --to 2026-11-30
//
// The key is read from the environment only, never from arguments, and is
// never printed. The key needs read:analytics (Claude Enterprise) or is a
// Console admin key. Requests are read-only GETs: a probe, then five analytics
// pulls per 31-day window. Writes a JSON report (aggregates and provider IDs,
// no email addresses) and prints a summary.
//
// Exit codes: 0 both validations pass, 1 a validation failed or did not run,
// 2 usage or API error.

import { writeFileSync } from 'node:fs';
import { AnthropicAdminClient, AnthropicApiError, redact, summarise, validateOrganization } from '../supabase/functions/_shared/anthropic/index.ts';


const DAY_MS = 86_400_000;
const isoDay = (d: Date) => d.toISOString().slice(0, 10);

function arg(name: string): string | undefined {
  const i = process.argv.indexOf(`--${name}`);
  return i > 0 ? process.argv[i + 1] : undefined;
}

async function main(): Promise<number> {
  const key = process.env.ANTHROPIC_ADMIN_KEY?.trim();
  if (!key) {
    console.error('Set ANTHROPIC_ADMIN_KEY in the environment (it is never read from arguments).');
    return 2;
  }
  const now = new Date();
  const today = isoDay(now);
  // Default: the 30 days that ended 3 days ago, so late cost revisions have mostly landed.
  const to = arg('to') ?? isoDay(new Date(now.getTime() - 3 * DAY_MS));
  const from = arg('from') ?? isoDay(new Date(Date.parse(`${to}T00:00:00Z`) - 29 * DAY_MS));
  const out = arg('out') ?? `anthropic-validation-${from}-to-${to}.json`;
  const client = new AnthropicAdminClient({
    credential: key.startsWith('sk-ant-') ? { type: 'api_key', value: key } : { type: 'oauth_token', value: key },
    baseUrl: arg('base-url'),
    minIntervalMs: 1100,
  });
  try {
    const report = await validateOrganization(client, from, to, today, now);
    writeFileSync(out, JSON.stringify(report, null, 2));
    console.log(summarise(report));
    console.log(`\nFull report: ${out}`);
    const ok = report.validation_1_cost_type_reconciles.verdict === 'pass' && report.validation_2_actor_reconciles.verdict === 'pass';
    return ok ? 0 : 1;
  } catch (e) {
    const msg = e instanceof AnthropicApiError ? `${e.kind} (${e.status}): ${e.message}` : e instanceof Error ? e.message : String(e);
    console.error(`Validation stopped: ${redact(msg)}`);
    return 2;
  }
}

process.exitCode = await main();
