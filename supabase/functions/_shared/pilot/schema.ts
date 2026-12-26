// Versioned file schemas: header matching (with aliases) and typed cell
// validation. An empty cell is always null, never zero.

import { parseDecimal } from './decimal.ts';

export type ColumnType = 'text' | 'email' | 'date' | 'decimal' | 'integer' | 'currency' | 'enum';

export interface ColumnSpec {
  key: string;
  type: ColumnType;
  required?: boolean;
  aliases?: readonly string[];
  values?: readonly string[];
}

export interface FileSchema {
  /** e.g. 'generic_invoice'; stored with the version on raw_manifest. */
  id: string;
  version: number;
  columns: readonly ColumnSpec[];
}

export interface Issue {
  row?: number;
  column?: string;
  message: string;
}

export type Cell = string | null;
export interface FileRecord {
  /** 1-based row number in the file, for error messages. */
  row: number;
  values: Record<string, Cell>;
}

export interface ValidatedTable {
  schemaVersion: string;
  headerRow: number;
  records: FileRecord[];
  errors: Issue[];
  warnings: Issue[];
}

export interface ValidateOptions {
  /** Cells come from a spreadsheet, so a bare number in a date column is an Excel serial date. */
  excelDates?: boolean;
  date1904?: boolean;
}

const MAX_ERRORS = 200;
const HEADER_SEARCH_ROWS = 10;

export const schemaVersion = (s: FileSchema) => `${s.id}.v${s.version}`;

export function normalizeHeader(h: string): string {
  return h
    .replace(/^﻿/, '')
    .trim()
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, '_')
    .replace(/^_+|_+$/g, '');
}

function isoDate(y: number, m: number, d: number): string | null {
  const dt = new Date(Date.UTC(y, m - 1, d));
  if (dt.getUTCFullYear() !== y || dt.getUTCMonth() !== m - 1 || dt.getUTCDate() !== d) return null;
  if (y < 2000 || y > 2100) return null;
  return dt.toISOString().slice(0, 10);
}

function excelSerialToIso(serial: number, date1904: boolean): string | null {
  if (!Number.isFinite(serial) || serial < 1) return null;
  // Excel's 1900 system counts a fictional 1900-02-29, hence the 1899-12-30 epoch.
  const epoch = date1904 ? Date.UTC(1904, 0, 1) : Date.UTC(1899, 11, 30);
  const dt = new Date(epoch + Math.floor(serial) * 86_400_000);
  return isoDate(dt.getUTCFullYear(), dt.getUTCMonth() + 1, dt.getUTCDate());
}

function parseDate(raw: string, opts: ValidateOptions): string | null {
  const iso = /^(\d{4})[-/](\d{1,2})[-/](\d{1,2})(?:[T\s].*)?$/.exec(raw);
  if (iso) return isoDate(Number(iso[1]), Number(iso[2]), Number(iso[3]));
  if (opts.excelDates && /^\d+(\.\d+)?$/.test(raw)) return excelSerialToIso(Number(raw), !!opts.date1904);
  return null;
}

function coerce(spec: ColumnSpec, raw: string, opts: ValidateOptions): { value: Cell; error?: string } {
  const text = raw.trim();
  if (text === '') return { value: null };
  if (text.startsWith('#ERROR:')) return { value: null, error: `spreadsheet error value ${text.slice(7)}` };
  switch (spec.type) {
    case 'text':
      return { value: text };
    case 'email': {
      const v = text.toLowerCase();
      return /^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(v) ? { value: v } : { value: null, error: `"${text}" is not an email address` };
    }
    case 'date': {
      const v = parseDate(text, opts);
      return v ? { value: v } : { value: null, error: `"${text}" is not a date (use YYYY-MM-DD)` };
    }
    case 'decimal': {
      const v = parseDecimal(text);
      return v !== null ? { value: v } : { value: null, error: `"${text}" is not a number` };
    }
    case 'integer': {
      const v = parseDecimal(text);
      if (v === null || !/^\d+(\.0+)?$/.test(v)) return { value: null, error: `"${text}" is not a whole number of 0 or more` };
      return { value: v.split('.')[0] };
    }
    case 'currency': {
      const v = text.toUpperCase();
      return /^[A-Z]{3}$/.test(v) ? { value: v } : { value: null, error: `"${text}" is not a 3-letter currency code` };
    }
    case 'enum': {
      const v = spec.values?.find((x) => x.toLowerCase() === text.toLowerCase());
      return v ? { value: v } : { value: null, error: `"${text}" must be one of ${spec.values?.join(', ')}` };
    }
  }
}

function resolveHeader(header: string[], schema: FileSchema) {
  const byName = new Map<string, ColumnSpec>();
  for (const c of schema.columns) {
    for (const n of [c.key, ...(c.aliases ?? [])]) byName.set(normalizeHeader(n), c);
  }
  const mapping: Array<ColumnSpec | undefined> = header.map((h) => byName.get(normalizeHeader(h)));
  const missing = schema.columns.filter((c) => c.required && !mapping.includes(c)).map((c) => c.key);
  return { mapping, missing };
}

export function validateTable(rows: string[][], schema: FileSchema, opts: ValidateOptions = {}): ValidatedTable {
  const version = schemaVersion(schema);
  const errors: Issue[] = [];
  const warnings: Issue[] = [];
  const blank = (r: string[]) => r.every((c) => c.trim() === '');

  // The header is the first of the opening rows that has every required column
  // (some exports put a title or date range above it).
  let headerIdx = -1;
  let resolved: ReturnType<typeof resolveHeader> | undefined;
  const firstNonBlank = rows.findIndex((r) => !blank(r));
  for (let i = 0; i < Math.min(rows.length, HEADER_SEARCH_ROWS); i++) {
    if (blank(rows[i])) continue;
    const r = resolveHeader(rows[i], schema);
    if (r.missing.length === 0) {
      headerIdx = i;
      resolved = r;
      break;
    }
  }
  if (!resolved) {
    const missing = firstNonBlank >= 0 ? resolveHeader(rows[firstNonBlank], schema).missing : schema.columns.filter((c) => c.required).map((c) => c.key);
    errors.push({ row: firstNonBlank + 1 || undefined, message: `header does not match ${version}: missing required column(s) ${missing.join(', ')}` });
    return { schemaVersion: version, headerRow: 0, records: [], errors, warnings };
  }
  const skipped = rows.slice(0, headerIdx).filter((r) => !blank(r)).length;
  if (skipped > 0) warnings.push({ message: `skipped ${skipped} row(s) above the header` });

  const header = rows[headerIdx];
  const seen = new Map<string, number>();
  resolved.mapping.forEach((spec, i) => {
    if (!spec) {
      if (header[i].trim() !== '') warnings.push({ column: header[i], message: `column "${header[i]}" is not in ${version} and was ignored` });
      return;
    }
    if (seen.has(spec.key)) errors.push({ column: header[i], message: `columns ${seen.get(spec.key)! + 1} and ${i + 1} both map to ${spec.key}` });
    else seen.set(spec.key, i);
  });

  const records: FileRecord[] = [];
  let suppressed = 0;
  const addError = (e: Issue) => {
    if (errors.length < MAX_ERRORS) errors.push(e);
    else suppressed++;
  };
  for (let r = headerIdx + 1; r < rows.length; r++) {
    const cells = rows[r];
    if (blank(cells)) continue;
    const rowNumber = r + 1;
    if (cells.length > header.length && cells.slice(header.length).some((c) => c.trim() !== '')) {
      addError({ row: rowNumber, message: `row has ${cells.length} cells but the header has ${header.length}` });
    }
    const values: Record<string, Cell> = {};
    for (const spec of schema.columns) values[spec.key] = null;
    resolved.mapping.forEach((spec, i) => {
      if (!spec) return;
      const { value, error } = coerce(spec, cells[i] ?? '', opts);
      if (error) addError({ row: rowNumber, column: spec.key, message: error });
      values[spec.key] = value;
    });
    for (const spec of schema.columns) {
      if (spec.required && values[spec.key] === null && !errors.some((e) => e.row === rowNumber && e.column === spec.key)) {
        addError({ row: rowNumber, column: spec.key, message: `${spec.key} is required` });
      }
    }
    records.push({ row: rowNumber, values });
  }
  if (suppressed > 0) errors.push({ message: `${suppressed} more error(s) not shown` });
  return { schemaVersion: version, headerRow: headerIdx + 1, records, errors, warnings };
}
