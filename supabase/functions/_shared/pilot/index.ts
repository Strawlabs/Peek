// Entry point shared by the pilot-import edge function and the tests:
// bytes in, a validated batch for public.pilot_ingest out.

import { ADAPTERS, type AdapterOutput, type SourceKind } from './adapters.ts';
import { CsvError, parseCsv } from './csv.ts';
import { validateTable, type Issue } from './schema.ts';
import { readXlsx, XlsxError } from './xlsx.ts';

export * from './adapters.ts';
export { parseCsv } from './csv.ts';
export { parseDecimal, sumDecimals, compareDecimals } from './decimal.ts';
export { normalizeHeader, validateTable, schemaVersion } from './schema.ts';
export type { FileSchema, ColumnSpec, Issue } from './schema.ts';
export { readXlsx } from './xlsx.ts';

export const MAX_FILE_BYTES = 50 * 1024 * 1024;
export const MAX_ROWS = 250_000;

export interface Manifest {
  source_kind: SourceKind;
  schema_version: string;
  file_name: string;
  media_type: string;
  storage_path: string | null;
  sha256: string;
  byte_size: number;
  row_count: number;
  period_start: string | null;
  period_end: string | null;
}

export interface PilotBatch extends Omit<AdapterOutput, 'period_start' | 'period_end'> {
  manifest: Manifest;
}

export interface ParseInput {
  kind: SourceKind;
  fileName: string;
  bytes: Uint8Array;
  storagePath?: string | null;
  sheetName?: string;
}

export async function sha256Hex(bytes: Uint8Array): Promise<string> {
  const digest = await crypto.subtle.digest('SHA-256', bytes as BufferSource);
  return [...new Uint8Array(digest)].map((b) => b.toString(16).padStart(2, '0')).join('');
}

const isZip = (b: Uint8Array) => b.length > 4 && b[0] === 0x50 && b[1] === 0x4b && b[2] === 0x03 && b[3] === 0x04;

function decodeText(bytes: Uint8Array, warnings: Issue[]): string {
  try {
    return new TextDecoder('utf-8', { fatal: true }).decode(bytes);
  } catch {
    warnings.push({ message: 'file is not UTF-8; read it as Windows-1252' });
    return new TextDecoder('windows-1252').decode(bytes);
  }
}

/**
 * Parses and validates one uploaded file. Never throws for bad content: every
 * problem comes back in `errors`, and a batch with errors is stored as a
 * rejected manifest so the analyst can see why.
 */
export async function parseUpload(input: ParseInput): Promise<PilotBatch> {
  const adapter = ADAPTERS[input.kind];
  if (!adapter) throw new Error(`unknown file kind ${input.kind}`);
  const errors: Issue[] = [];
  const warnings: Issue[] = [];
  const xlsx = isZip(input.bytes);
  const manifest: Manifest = {
    source_kind: input.kind,
    schema_version: `${adapter.schema.id}.v${adapter.schema.version}`,
    file_name: input.fileName,
    media_type: xlsx ? 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet' : 'text/csv',
    storage_path: input.storagePath ?? null,
    sha256: await sha256Hex(input.bytes),
    byte_size: input.bytes.length,
    row_count: 0,
    period_start: null,
    period_end: null,
  };
  const rejected = (issue: Issue): PilotBatch => ({ manifest, errors: [...errors, issue], warnings });

  if (input.bytes.length > MAX_FILE_BYTES) return rejected({ message: `file is larger than ${MAX_FILE_BYTES} bytes` });

  let rows: string[][];
  let excelDates = false;
  let date1904 = false;
  try {
    if (xlsx) {
      const sheet = await readXlsx(input.bytes, input.sheetName);
      rows = sheet.rows;
      excelDates = true;
      date1904 = sheet.date1904;
      if (!input.sheetName) warnings.push({ message: `read sheet "${sheet.sheetName}"` });
    } else {
      rows = parseCsv(decodeText(input.bytes, warnings));
    }
  } catch (e) {
    if (e instanceof CsvError || e instanceof XlsxError) return rejected({ message: e.message });
    throw e;
  }
  if (rows.length > MAX_ROWS + 10) return rejected({ message: `file has more than ${MAX_ROWS} rows` });

  const table = validateTable(rows, adapter.schema, { excelDates, date1904 });
  manifest.row_count = table.records.length;
  errors.push(...table.errors);
  warnings.push(...table.warnings);
  if (table.records.length === 0 && errors.length === 0) errors.push({ message: 'file has a header but no data rows' });
  if (errors.length > 0) return { manifest, errors, warnings };

  const { period_start, period_end, ...out } = adapter.toBatch(table.records);
  manifest.period_start = period_start;
  manifest.period_end = period_end;
  return { ...out, manifest, errors: [...errors, ...out.errors], warnings: [...warnings, ...out.warnings] };
}
