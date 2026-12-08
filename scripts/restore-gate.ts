// The restore gate (W5.3): replay the erasure ledger into a restored database
// before it serves traffic. See docs/runbooks/restore-drill.md.
//
//   RESTORE_SUPABASE_URL=<restored project> RESTORE_SERVICE_ROLE_KEY=<key> \
//   LEDGER_SUPABASE_URL=<project holding the ledger> LEDGER_SERVICE_ROLE_KEY=<key> \
//   PEEK_TOMB_KEY_LOCAL=<base64> PEEK_ALLOW_LOCAL_KEK=1 \
//   node scripts/restore-gate.ts [--report gate-report.json]
//
// Keys come from the environment only and are never printed. The ledger is
// read from the ledger project (in production: the write-once store outside
// the database backups, which is not built yet; locally the same project's
// erasure-ledger-dev bucket). Prints a summary, writes the JSON report.
//
// Exit codes: 0 gate passed, 1 gate failed (do not serve traffic), 2 usage or setup error.
import { writeFileSync } from 'node:fs';
import { createClient } from '@supabase/supabase-js';
import { localTombKey } from '../supabase/functions/_shared/erasure.ts';
import {
  storageLedger, storageLedgerIndex, storageTenantFiles, supabaseErasureDb, supabaseTenantDb,
} from '../supabase/functions/_shared/erasurePorts.ts';
import { runRestoreGate, type RestoredDb } from '../supabase/functions/_shared/restoreGate.ts';

const LEDGER_BUCKET = 'erasure-ledger-dev';

function need(name: string): string {
  const v = process.env[name];
  if (!v) {
    console.error(`missing ${name}`);
    process.exit(2);
  }
  return v;
}

async function main() {
  const reportPath = process.argv.includes('--report') ? process.argv[process.argv.indexOf('--report') + 1] : 'restore-gate-report.json';
  const restored = createClient(need('RESTORE_SUPABASE_URL'), need('RESTORE_SERVICE_ROLE_KEY'), { auth: { autoRefreshToken: false, persistSession: false } });
  const ledgerHost = createClient(need('LEDGER_SUPABASE_URL'), need('LEDGER_SERVICE_ROLE_KEY'), { auth: { autoRefreshToken: false, persistSession: false } });
  if (process.env.PEEK_ALLOW_LOCAL_KEK !== '1') {
    console.error('only the local tombstone key is implemented (production needs the KMS key); set PEEK_ALLOW_LOCAL_KEK=1 for local drills');
    process.exit(2);
  }
  const key = await localTombKey(need('PEEK_TOMB_KEY_LOCAL'));

  const rpc = async <T>(fn: string, args?: Record<string, unknown>): Promise<T> => {
    const { data, error } = await restored.rpc(fn, args);
    if (error) throw new Error(error.message || error.code || `${fn} failed`);
    return data as T;
  };
  // Through service-role RPCs: the organizations table has no grant for the
  // service role, so it is not read directly.
  const restoredDb: RestoredDb = {
    orgIds: async () => (await rpc<string[] | null>('restore_org_ids')) ?? [],
    orgExists: async (orgId) => (await restoredDb.orgIds()).includes(orgId),
    parity: (orgId) => rpc('restore_parity', { p_org_id: orgId }),
  };

  const report = await runRestoreGate({
    index: storageLedgerIndex(ledgerHost, LEDGER_BUCKET),
    restored: restoredDb,
    files: storageTenantFiles(restored, LEDGER_BUCKET),
    tenantDb: supabaseTenantDb(restored),
    accounts: { async delete(id) {
      const { error } = await restored.auth.admin.deleteUser(id);
      if (error) throw new Error(error.message || 'account deletion failed');
    } },
    personLedger: storageLedger(ledgerHost, LEDGER_BUCKET),
    erasureDb: supabaseErasureDb(restored),
    key,
  });
  writeFileSync(reportPath, JSON.stringify(report, null, 2));
  console.log(`restore gate ${report.passed ? 'PASSED' : 'FAILED'} at ${report.checked_at}`);
  for (const t of report.tenants) {
    console.log(`  tenant ${t.org_id}: ${t.present_after_restore ? (t.removed ? 'restored, deleted again' : 'restored, NOT deleted') : 'absent'}${t.error ? ` (${t.error})` : ''}`);
  }
  for (const p of report.persons) {
    console.log(`  org ${p.org_id}: ${p.tombstones} tombstone(s), ${p.re_erased} person(s) erased again, ${p.clean ? 'no match left' : 'MATCHES REMAIN'}${p.error ? ` (${p.error})` : ''}`);
  }
  for (const p of report.parity) {
    if (!p.ok) console.log(`  parity ${p.org_id}: FAILED ${p.error ?? p.failed_checks.map((c) => `${c.check} (${c.failures.length})`).join(', ')}`);
  }
  console.log(`  parity: ${report.parity.filter((p) => p.ok).length} of ${report.parity.length} organization(s) pass`);
  console.log(`report: ${reportPath}`);
  process.exit(report.passed ? 0 : 1);
}

main().catch((e) => {
  console.error(`restore gate error: ${(e as Error).message}`);
  process.exit(2);
});
