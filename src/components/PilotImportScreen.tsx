import React, { useEffect, useState } from 'react';
import { useAppState } from '../context/StateContext';
import { supabase } from '../lib/supabase';

// S3 pilot: upload provider files through the pilot-import edge function.
// Owners and admins only (the function and RLS enforce this too).

const SOURCES = [
  { kind: 'generic_invoice_csv', label: 'Invoices', hint: 'Load first: the invoice is the authority for money.' },
  { kind: 'seat_inventory_csv', label: 'Seat inventory', hint: 'People, teams and who holds which seat (CSV or XLSX).' },
  { kind: 'claude_team_spend_csv', label: 'Claude Team spend', hint: 'Settings > Analytics > Export spend report.' },
  { kind: 'chatgpt_workspace_users_csv', label: 'ChatGPT workspace users', hint: 'Admin console > Usage > Export, daily cadence.' },
] as const;

interface Issue { row?: number; column?: string; message: string }
interface ImportResult {
  status?: string;
  error?: string;
  file_name?: string;
  schema_version?: string;
  row_count?: number;
  errors?: Issue[];
  warnings?: Issue[];
  [key: string]: unknown;
}
interface ManifestRow {
  id: string;
  file_name: string;
  source_kind: string;
  schema_version: string;
  status: string;
  row_count: number | null;
  errors: Issue[];
  received_at: string;
}
interface UnmatchedRow { identity_id: string; vendor: string; external_subject: string; consumption_rows: number }

async function fetchLists(orgId: string) {
  const [m, u] = await Promise.all([
    supabase.from('raw_manifest')
      .select('id, file_name, source_kind, schema_version, status, row_count, errors, received_at')
      .eq('org_id', orgId).order('received_at', { ascending: false }).limit(20),
    supabase.from('unmatched_identity')
      .select('identity_id, vendor, external_subject, consumption_rows')
      .eq('org_id', orgId).order('vendor').order('external_subject'),
  ]);
  return { manifests: (m.data ?? []) as ManifestRow[], unmatched: (u.data ?? []) as UnmatchedRow[] };
}

const SUMMARY_KEYS = ['invoices', 'charges', 'seats', 'consumption_rows', 'consumption_unchanged', 'consumption_revised', 'new_unmatched_identities'];

export const PilotImportScreen: React.FC = () => {
  const { currentOrganization } = useAppState();
  const orgId = currentOrganization.id;
  const [kind, setKind] = useState<string>(SOURCES[0].kind);
  const [file, setFile] = useState<File | null>(null);
  const [busy, setBusy] = useState(false);
  const [result, setResult] = useState<ImportResult | null>(null);
  const [manifests, setManifests] = useState<ManifestRow[]>([]);
  const [unmatched, setUnmatched] = useState<UnmatchedRow[]>([]);

  const [version, setVersion] = useState(0);
  const refresh = () => setVersion((v) => v + 1);

  useEffect(() => {
    let live = true;
    if (orgId) {
      void fetchLists(orgId).then(({ manifests: m, unmatched: u }) => {
        if (!live) return;
        setManifests(m);
        setUnmatched(u);
      });
    }
    return () => { live = false; };
  }, [orgId, version]);

  const upload = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!file) return;
    setBusy(true);
    setResult(null);
    const body = new FormData();
    body.append('org_id', orgId);
    body.append('kind', kind);
    body.append('file', file);
    const { data, error } = await supabase.functions.invoke('pilot-import', { body });
    let res: ImportResult = (data ?? {}) as ImportResult;
    if (error) {
      // Non-2xx responses still carry a JSON body with the reason.
      const ctx = (error as { context?: Response }).context;
      try {
        res = ctx ? ((await ctx.json()) as ImportResult) : { error: error.message };
      } catch {
        res = { error: error.message };
      }
    }
    setResult(res);
    setBusy(false);
    refresh();
  };

  const rowsWithErrors = new Set((result?.errors ?? []).filter((i) => i.row).map((i) => i.row)).size;
  const duplicate = result?.status === 'duplicate';
  const accepted = result?.status === 'loaded' || duplicate;

  return (
    <div className="space-y-6">
      <header className="mb-8">
        <nav className="flex items-center gap-2 text-body-sm text-on-surface-variant mb-2">
          <span>Pilot</span>
          <span className="material-symbols-outlined text-[14px]">chevron_right</span>
          <span className="text-primary font-bold">Import Files</span>
        </nav>
        <h2 className="font-headline-lg text-headline-lg text-on-surface">Pilot Import</h2>
        <p className="font-body-md text-body-md text-on-surface-variant mt-1">
          Upload invoices first, then the seat inventory, then provider usage exports. Every file is checked against a versioned schema and kept as evidence.
        </p>
      </header>

      <form onSubmit={upload} className="glass-card rounded-xl p-6 space-y-4">
        <div className="grid grid-cols-1 md:grid-cols-4 gap-3">
          {SOURCES.map((s, i) => (
            <button
              type="button"
              key={s.kind}
              onClick={() => setKind(s.kind)}
              className={`text-left p-4 rounded-lg border transition-all ${kind === s.kind
                ? 'border-primary bg-primary/10 text-on-surface'
                : 'border-outline-variant bg-surface-container text-on-surface-variant hover:bg-surface-variant'}`}
            >
              <div className="font-label-md text-label-md font-bold">{i + 1}. {s.label}</div>
              <div className="text-xs mt-1 opacity-80">{s.hint}</div>
            </button>
          ))}
        </div>
        <div className="flex flex-col md:flex-row gap-3 md:items-center">
          <input
            type="file"
            accept=".csv,.xlsx,text/csv,application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
            onChange={(e) => setFile(e.target.files?.[0] ?? null)}
            className="flex-1 bg-surface-container border border-outline-variant rounded-lg px-3 py-2 text-body-sm text-on-surface"
          />
          <button
            type="submit"
            disabled={!file || busy || !orgId}
            className="flex items-center justify-center gap-2 bg-primary text-on-primary px-6 py-2 rounded-lg font-label-md text-label-md hover:opacity-90 disabled:opacity-50 transition-all"
          >
            <span className="material-symbols-outlined text-[18px]">upload_file</span>
            {busy ? 'Uploading…' : 'Upload and validate'}
          </button>
        </div>
      </form>

      {result && (
        <section className={`glass-card rounded-xl p-6 space-y-4 border ${accepted ? 'border-emerald-700/40' : 'border-rose-800/40'}`}>
          <div className="flex flex-wrap items-center gap-3">
            <span className={`material-symbols-outlined ${accepted ? 'text-emerald-400' : 'text-rose-400'}`}>
              {accepted ? 'check_circle' : 'error'}
            </span>
            <h3 className="font-headline-sm text-headline-sm text-on-surface">
              {result.file_name ?? 'Upload'}: {result.status ?? 'failed'}
            </h3>
            {result.schema_version && <span className="text-xs font-mono text-outline">{result.schema_version}</span>}
          </div>
          {result.error && <p className="text-body-sm text-rose-300">{result.error}</p>}
          {duplicate && (
            <p className="text-body-sm text-on-surface-variant">
              This exact file was loaded before, so nothing was added. Changed data needs a new export.
            </p>
          )}
          <div className="grid grid-cols-2 md:grid-cols-4 gap-3">
            <Stat label="Rows read" value={result.row_count ?? '—'} />
            {duplicate
              ? <Stat label="Rows loaded" value="0 (already loaded)" />
              : <Stat label="Rows accepted" value={accepted ? result.row_count ?? 0 : 0} />}
            <Stat label="Rows with errors" value={rowsWithErrors} />
            {SUMMARY_KEYS.filter((k) => typeof result[k] === 'number' && result[k] !== 0).map((k) => (
              <Stat key={k} label={k.replace(/_/g, ' ')} value={result[k] as number} />
            ))}
          </div>
          <IssueList title="Errors" issues={result.errors ?? []} tone="text-rose-300" />
          <IssueList title="Warnings" issues={result.warnings ?? []} tone="text-amber-300" />
        </section>
      )}

      <div className="grid grid-cols-1 lg:grid-cols-2 gap-6">
        <section className="glass-card rounded-xl p-6 space-y-3">
          <h3 className="font-headline-sm text-headline-sm text-on-surface">Loaded files</h3>
          {manifests.length === 0 ? (
            <p className="text-body-sm text-on-surface-variant">No files yet.</p>
          ) : (
            <table className="w-full text-body-sm">
              <thead className="text-xs uppercase text-outline">
                <tr><th className="text-left py-2">File</th><th className="text-left">Schema</th><th className="text-right">Rows</th><th className="text-right">Status</th></tr>
              </thead>
              <tbody>
                {manifests.map((m) => (
                  <tr key={m.id} className="border-t border-outline-variant/30">
                    <td className="py-2 text-on-surface truncate max-w-[200px]">{m.file_name}</td>
                    <td className="font-mono text-xs text-on-surface-variant">{m.schema_version}</td>
                    <td className="text-right text-on-surface">{m.row_count ?? '—'}</td>
                    <td className={`text-right font-bold ${m.status === 'loaded' ? 'text-emerald-400' : 'text-rose-400'}`}>
                      {m.status}{m.errors?.length ? ` (${m.errors.length})` : ''}
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          )}
        </section>

        <section className="glass-card rounded-xl p-6 space-y-3">
          <h3 className="font-headline-sm text-headline-sm text-on-surface">Unmatched identities</h3>
          <p className="text-body-sm text-on-surface-variant">
            Users in provider exports that no person in the seat inventory matches by email. Their share of seat fees stays unassigned.
          </p>
          {unmatched.length === 0 ? (
            <p className="text-body-sm text-emerald-400">Every identity is matched.</p>
          ) : (
            <ul className="space-y-1">
              {unmatched.map((u) => (
                <li key={u.identity_id} className="flex justify-between text-body-sm border-t border-outline-variant/30 py-1.5">
                  <span className="text-on-surface font-mono">{u.external_subject}</span>
                  <span className="text-on-surface-variant">{u.vendor} · {u.consumption_rows} rows</span>
                </li>
              ))}
            </ul>
          )}
        </section>
      </div>
    </div>
  );
};

const Stat: React.FC<{ label: string; value: React.ReactNode }> = ({ label, value }) => (
  <div className="bg-surface-container rounded-lg p-3 border border-outline-variant">
    <div className="text-[11px] uppercase font-bold text-outline">{label}</div>
    <div className="text-headline-sm font-bold text-on-surface">{value}</div>
  </div>
);

const IssueList: React.FC<{ title: string; issues: Issue[]; tone: string }> = ({ title, issues, tone }) =>
  issues.length === 0 ? null : (
    <div>
      <div className="text-xs uppercase font-bold text-outline mb-1">{title}</div>
      <ul className={`space-y-1 text-body-sm ${tone}`}>
        {issues.map((i, n) => (
          <li key={n}>
            {i.row ? `Row ${i.row}` : ''}{i.column ? ` · ${i.column}` : ''}{i.row || i.column ? ': ' : ''}{i.message}
          </li>
        ))}
      </ul>
    </div>
  );
