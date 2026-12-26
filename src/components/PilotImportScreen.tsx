import React, { useEffect, useState } from 'react';
import { useAppState } from '../context/StateContext';
import { supabase } from '../lib/supabase';
import { Check, CloudUpload, FileSpreadsheet, Inbox, RefreshCw, ShieldCheck, Upload, UserCheck, UserX } from 'lucide-react';
import { formatDate } from '../lib/format';
import { EmptyState, InlineAlert, PageHeader, Panel, StatusBadge } from './ui';
import { SetupChecklist } from './SetupChecklist';
import { useSetupProgress } from '../lib/useSetupProgress';
import { btn, table } from './ui/styles';

// Data sources: upload provider files through the pilot-import edge function.
// Owners and admins only (the function and RLS enforce this too).

const SOURCES = [
  { kind: 'generic_invoice_csv', label: 'Invoices', hint: 'The authority for money. Usage exports need it first; seat lists do not.', optional: false },
  { kind: 'seat_inventory_csv', label: 'Subscription seats', hint: 'Only if you pay per seat: people, teams and who holds which seat (CSV or XLSX). Splits the fee; can load before invoices.', optional: true },
  { kind: 'claude_team_spend_csv', label: 'Claude Team spend', hint: 'Settings > Analytics > Export spend report.', optional: true },
  { kind: 'chatgpt_workspace_users_csv', label: 'ChatGPT workspace users', hint: 'Admin console > Usage > Export, daily cadence.', optional: true },
] as const;

interface Issue { row?: number; column?: string; message: string }
interface ImportResult {
  status?: string;
  error?: string;
  file_name?: string;
  schema_version?: string;
  row_count?: number;
  /** For a duplicate: the source type the file was loaded as. */
  loaded_as?: string | null;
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

export const PilotImportScreen: React.FC<{ setScreen: (screen: string) => void }> = ({ setScreen }) => {
  const { currentOrganization } = useAppState();
  const orgId = currentOrganization.id;
  const [kind, setKind] = useState<string>(SOURCES[0].kind);
  const kindChosen = React.useRef(false);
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
        // Until the user picks a source, preselect the first required one not loaded yet
        // (usage exports are optional: Anthropic usage can be synced instead).
        if (!kindChosen.current) {
          const loaded = new Set(m.filter((x) => x.status === 'loaded').map((x) => x.source_kind));
          const first = SOURCES.find((x) => !x.optional && !loaded.has(x.kind));
          if (first) setKind(first.kind);
        }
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
    if (res.status === 'loaded' || res.status === 'duplicate') setFile(null);
    refresh();
  };

  const rowsWithErrors = new Set((result?.errors ?? []).filter((i) => i.row).map((i) => i.row)).size;
  const duplicate = result?.status === 'duplicate';
  const loadedAs = duplicate ? SOURCES.find((s) => s.kind === result?.loaded_as)?.label : undefined;
  const accepted = result?.status === 'loaded' || duplicate;
  const selected = SOURCES.find((s) => s.kind === kind) ?? SOURCES[0];
  const loadedKinds = new Set(manifests.filter((m) => m.status === 'loaded').map((m) => m.source_kind));
  const setup = useSetupProgress(orgId, version);

  return (
    <div className="space-y-6">
      <PageHeader
        eyebrow="Data sources"
        title="Upload files"
        description="Start with your AI invoices. Add seats if you pay for subscriptions, and usage exports if you have them. Every file is checked against a versioned schema and kept as evidence."
      />

      {!setup.loading && <SetupChecklist {...setup} setScreen={setScreen} currentScreen="pilot-import" />}

      <div className="grid grid-cols-1 gap-4 lg:grid-cols-5">
        <Panel className="lg:col-span-2" title="What to upload" description="In this order. Pick the file type you are uploading">
          <ol role="radiogroup" aria-label="File source" className="space-y-1.5">
            {SOURCES.map((s, i) => {
              const on = kind === s.kind;
              const done = loadedKinds.has(s.kind);
              return (
                <React.Fragment key={s.kind}>
                {s.optional && !SOURCES[i - 1]?.optional && (
                  <li className="px-3 pb-1 pt-3 text-label-sm text-on-surface-variant">
                    <span className="font-medium text-on-surface">Optional files.</span>{' '}
                    Connecting Anthropic syncs Claude usage without an export.
                  </li>
                )}
                <li>
                  <button
                    type="button" role="radio" aria-checked={on}
                    onClick={() => { kindChosen.current = true; setKind(s.kind); }}
                    className={`flex w-full items-start gap-3 rounded-lg border px-3 py-2.5 text-left transition-colors ${on
                      ? 'border-primary bg-primary/8'
                      : 'border-transparent hover:bg-surface-container-high'}`}
                  >
                    <span className={`num mt-0.5 grid size-6 shrink-0 place-items-center rounded-full text-label-sm font-semibold ${done
                      ? 'bg-positive-soft text-positive' : on ? 'bg-primary text-on-primary' : 'bg-surface-container-high text-on-surface-variant'}`}>
                      {done ? <Check aria-label="Loaded" className="size-3.5" strokeWidth={2.5} /> : i + 1}
                    </span>
                    <span className="min-w-0 flex-1">
                      <span className="flex items-center justify-between gap-2">
                        <span className="text-label-md font-medium text-on-surface">{s.label}</span>
                        {done && <span className="text-label-sm text-positive">Loaded</span>}
                      </span>
                      <span className="block text-body-sm text-on-surface-variant">{s.hint}</span>
                    </span>
                  </button>
                </li>
                </React.Fragment>
              );
            })}
          </ol>
        </Panel>

        <Panel className="lg:col-span-3" title={`Upload ${selected.label.toLowerCase()}`} description={selected.hint}>
          <form onSubmit={upload} className="space-y-4">
            <label className={`flex cursor-pointer flex-col items-center justify-center gap-2 rounded-xl border-2 border-dashed px-4 py-8 text-center transition-colors focus-within:border-primary ${file ? 'border-primary/60 bg-primary/5' : 'border-outline-variant hover:border-outline'}`}>
              {file ? <FileSpreadsheet aria-hidden className="size-7 text-primary" strokeWidth={1.5} /> : <CloudUpload aria-hidden className="size-7 text-outline" strokeWidth={1.5} />}
              <span className="text-body-md font-medium text-on-surface">{file ? file.name : 'Choose a CSV or XLSX file'}</span>
              <span className="text-body-sm text-on-surface-variant">{file ? `${(file.size / 1024).toFixed(1)} KB · click to choose another` : 'The file is validated before anything is loaded'}</span>
              <input
                type="file"
                accept=".csv,.xlsx,text/csv,application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
                onChange={(e) => setFile(e.target.files?.[0] ?? null)}
                onClick={(e) => { e.currentTarget.value = ''; }}
                className="sr-only"
              />
            </label>
            {file && <FilePreview key={`${file.name}-${file.size}-${file.lastModified}`} file={file} />}
            <div className="flex items-center justify-between gap-3">
              <p className="flex items-center gap-1.5 text-body-sm text-on-surface-variant">
                <ShieldCheck aria-hidden className="size-4 shrink-0 text-outline" />
                Loading the same file twice adds nothing.
              </p>
              <button type="submit" disabled={!file || busy || !orgId} className={btn.primary}>
                {busy ? <RefreshCw aria-hidden className="size-4 animate-spin" /> : <Upload aria-hidden className="size-4" />}
                {busy ? 'Uploading…' : 'Upload and validate'}
              </button>
            </div>
          </form>

          {result && (
            <div aria-live="polite" className="mt-5 space-y-4 border-t border-outline-variant pt-5">
              <div className="flex flex-wrap items-center gap-2">
                {accepted
                  ? <StatusBadge tone={duplicate ? 'neutral' : 'positive'}>{duplicate ? 'Already loaded' : 'Loaded'}</StatusBadge>
                  : <StatusBadge tone="negative">{result.status ?? 'Failed'}</StatusBadge>}
                <span className="text-body-md font-medium text-on-surface">{result.file_name ?? 'Upload'}</span>
                {result.schema_version && <span className="font-mono text-label-sm text-on-surface-variant">{result.schema_version}</span>}
              </div>
              {result.error && <InlineAlert tone="negative">{result.error}</InlineAlert>}
              {duplicate && (
                <p className="text-body-sm text-on-surface-variant">
                  This exact file was loaded before{loadedAs ? ` as ${loadedAs}` : ''}, so nothing was added. Changed data needs a new export.
                </p>
              )}
              <dl className="grid grid-cols-2 gap-x-6 gap-y-4 sm:grid-cols-4">
                <Stat label="Rows read" value={result.row_count ?? '—'} />
                {duplicate
                  ? <Stat label="Rows loaded" value="0" />
                  : <Stat label="Rows accepted" value={accepted ? result.row_count ?? 0 : 0} />}
                <Stat label="Rows with errors" value={rowsWithErrors} tone={rowsWithErrors ? 'text-negative' : undefined} />
                {SUMMARY_KEYS.filter((k) => typeof result[k] === 'number' && result[k] !== 0).map((k) => (
                  <Stat key={k} label={sentence(k)} value={result[k] as number} />
                ))}
              </dl>
              <IssueList title="Errors" issues={result.errors ?? []} tone="negative" />
              <IssueList title="Warnings" issues={result.warnings ?? []} tone="warning" />
              {accepted && typeof result.invoices === 'number' && result.invoices > 0 && (
                <div className="flex flex-wrap items-center gap-3 rounded-lg border border-outline-variant p-3">
                  <p className="min-w-0 flex-1 text-body-sm text-on-surface-variant">Next: classify the lines that are not usage (credits, tax, fees) and close the reconciliation.</p>
                  <button type="button" className={btn.secondary} onClick={() => setScreen('reconciliation')}>Review reconciliation</button>
                </div>
              )}
            </div>
          )}
        </Panel>
      </div>

      <div className="grid grid-cols-1 gap-4 lg:grid-cols-5">
        <Panel className="lg:col-span-3" title="Loaded files" description="The 20 most recent, newest first">
          {manifests.length === 0 ? (
            <EmptyState compact icon={Inbox} title="No files yet">Start with the invoices.</EmptyState>
          ) : (
            <div className="-mx-5 overflow-x-auto px-5">
              <table className={`${table.root} min-w-[30rem]`}>
                <thead className={table.head}>
                  <tr><th className={`${table.th} text-left`}>File</th><th className={`${table.th} text-left`}>Schema</th><th className={`${table.th} text-right`}>Rows</th><th className={`${table.th} text-right`}>Status</th></tr>
                </thead>
                <tbody>
                  {manifests.map((m) => (
                    <tr key={m.id} className={table.row}>
                      <td className={`${table.td} max-w-[16rem]`}>
                        <div className="truncate text-on-surface" title={m.file_name}>{m.file_name}</div>
                        <div className="text-label-sm text-on-surface-variant">{formatDate(m.received_at, true)}</div>
                      </td>
                      <td className={`${table.td} font-mono text-label-sm text-on-surface-variant`}>{m.schema_version}</td>
                      <td className={`${table.td} num text-right text-on-surface`}>{m.row_count ?? '—'}</td>
                      <td className={`${table.td} text-right`}>
                        {m.status === 'loaded'
                          ? <StatusBadge tone="positive">Loaded</StatusBadge>
                          : <StatusBadge tone="negative">{m.status}{m.errors?.length ? ` (${m.errors.length})` : ''}</StatusBadge>}
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          )}
        </Panel>

        <Panel className="lg:col-span-2" title="Unmatched identities"
          description="Users in provider exports that no person in the seat list matches by email. Their share of seat fees stays unattributed.">
          {unmatched.length === 0 ? (
            <EmptyState compact icon={UserCheck} title="Every identity is matched" />
          ) : (
            <ul className="divide-y divide-outline-variant">
              {unmatched.map((u) => (
                <li key={u.identity_id} className="flex items-center justify-between gap-3 py-2.5 text-body-sm">
                  <span className="flex min-w-0 items-center gap-2">
                    <UserX aria-hidden className="size-4 shrink-0 text-warning" />
                    <span className="text-on-surface [overflow-wrap:anywhere]">{u.external_subject}</span>
                  </span>
                  <span className="num shrink-0 text-on-surface-variant">{u.vendor} · {u.consumption_rows} rows</span>
                </li>
              ))}
            </ul>
          )}
        </Panel>
      </div>
    </div>
  );
};

const sentence = (k: string) => { const t = k.replace(/_/g, ' '); return t[0].toUpperCase() + t.slice(1); };

const Stat: React.FC<{ label: string; value: React.ReactNode; tone?: string }> = ({ label, value, tone }) => (
  <div className="min-w-0">
    <dt className="text-label-sm text-on-surface-variant">{label}</dt>
    <dd className={`num text-headline-md font-semibold ${tone ?? 'text-on-surface'}`}>{value}</dd>
  </div>
);

const IssueList: React.FC<{ title: string; issues: Issue[]; tone: 'negative' | 'warning' }> = ({ title, issues, tone }) =>
  issues.length === 0 ? null : (
    <InlineAlert tone={tone} title={`${title} (${issues.length})`}>
      <ul className="mt-1 space-y-0.5">
        {issues.map((i, n) => (
          <li key={n}>
            {i.row ? <span className="num font-medium">Row {i.row}</span> : ''}{i.column ? <span className="font-mono text-label-sm"> · {i.column}</span> : ''}{i.row || i.column ? ': ' : ''}{i.message}
          </li>
        ))}
      </ul>
    </InlineAlert>
  );

// A quick look at the file before it is uploaded: the first rows, empty columns hidden.
// Read in the browser only; nothing is sent until "Upload and validate".
const PREVIEW_ROWS = 5;

function parseCsv(text: string): string[][] {
  const rows: string[][] = [];
  let row: string[] = [], cell = '', quoted = false;
  for (let i = 0; i < text.length; i++) {
    const c = text[i];
    if (quoted) {
      if (c === '"' && text[i + 1] === '"') { cell += '"'; i++; }
      else if (c === '"') quoted = false;
      else cell += c;
    } else if (c === '"') quoted = true;
    else if (c === ',') { row.push(cell); cell = ''; }
    else if (c === '\n' || c === '\r') {
      if (c === '\r' && text[i + 1] === '\n') i++;
      row.push(cell); cell = '';
      if (row.some((v) => v.trim() !== '')) rows.push(row);
      row = [];
    } else cell += c;
  }
  row.push(cell);
  if (row.some((v) => v.trim() !== '')) rows.push(row);
  return rows;
}

const FilePreview: React.FC<{ file: File }> = ({ file }) => {
  const [rows, setRows] = useState<string[][] | null>(null);
  const isCsv = /\.csv$/i.test(file.name) || file.type === 'text/csv';

  useEffect(() => {
    let live = true;
    if (!isCsv) return;
    file.text().then((t) => { if (live) setRows(parseCsv(t.replace(/^\uFEFF/, ''))); }).catch(() => { if (live) setRows([]); });
    return () => { live = false; };
  }, [file, isCsv]);

  if (!isCsv) return <p className="text-body-sm text-on-surface-variant">Spreadsheet preview isn't available; Peek reads the first sheet when you upload.</p>;
  if (!rows || rows.length === 0) return null;

  const [header, ...body] = rows;
  const sample = body.slice(0, PREVIEW_ROWS);
  const cols = header.map((_, i) => i).filter((i) => sample.some((r) => (r[i] ?? '').trim() !== ''));

  return (
    <figure className="rounded-lg border border-outline-variant">
      <figcaption className="flex items-baseline justify-between gap-3 border-b border-outline-variant px-3 py-2">
        <span className="text-label-md font-medium text-on-surface">What's in this file</span>
        <span className="num text-label-sm text-on-surface-variant">
          First {sample.length} of {body.length.toLocaleString()} rows · {cols.length} of {header.length} columns shown
        </span>
      </figcaption>
      <div className="custom-scrollbar max-h-64 overflow-auto">
        <table className="w-full text-left text-label-sm">
          <thead className="sticky top-0 bg-surface-container-high">
            <tr>{cols.map((i) => <th key={i} scope="col" className="whitespace-nowrap px-3 py-1.5 font-medium text-on-surface-variant">{header[i]}</th>)}</tr>
          </thead>
          <tbody>
            {sample.map((r, ri) => (
              <tr key={ri} className="border-t border-outline-variant/60">
                {cols.map((i) => <td key={i} className="max-w-56 truncate whitespace-nowrap px-3 py-1.5 text-on-surface" title={r[i]}>{r[i]}</td>)}
              </tr>
            ))}
          </tbody>
        </table>
      </div>
    </figure>
  );
};
