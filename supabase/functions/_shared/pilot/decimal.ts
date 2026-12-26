// Exact decimal handling for money read from files. Amounts stay strings
// (canonical form `-?\d+(\.\d+)?`) and are only added as scaled BigInts, so no
// value ever passes through a binary float.

const CANONICAL = /^-?\d+(\.\d+)?$/;
const GROUPED = /^\d{1,3}(,\d{3})+(\.\d+)?$/;
const SCIENTIFIC = /^(-?)(\d+)(?:\.(\d+))?[eE]([-+]?\d+)$/;

function stripZeros(sign: string, int: string, frac: string): string {
  const i = int.replace(/^0+(?=\d)/, '') || '0';
  const value = frac ? `${i}.${frac}` : i;
  return /^0(\.0+)?$/.test(value) ? value : sign + value;
}

/**
 * Parses an amount as written in a CSV or spreadsheet cell.
 * Accepts `1234.5`, `-12`, `+3`, `$1,234.56`, `(12.00)` (negative), `1.5E-3`.
 * Returns the canonical string, or null when the text is not a number.
 */
export function parseDecimal(raw: string): string | null {
  let s = raw.trim().replace(/[\s ]/g, '');
  if (!s) return null;
  let negative = false;
  if (/^\(.*\)$/.test(s)) {
    negative = true;
    s = s.slice(1, -1);
  }
  if (s.startsWith('-')) {
    negative = !negative;
    s = s.slice(1);
  } else if (s.startsWith('+')) {
    s = s.slice(1);
  }
  s = s.replace(/^[$€£]|^(USD|EUR|GBP)/i, '');
  if (s.startsWith('-')) {
    negative = !negative;
    s = s.slice(1);
  }
  if (GROUPED.test(s)) s = s.replace(/,/g, '');

  const sci = SCIENTIFIC.exec(s);
  if (sci) {
    const [, , int, frac = '', expText] = sci;
    const exp = Number(expText);
    if (!Number.isSafeInteger(exp) || Math.abs(exp) > 40) return null;
    let digits = int + frac;
    let point = int.length + exp;
    if (point <= 0) {
      digits = '0'.repeat(1 - point) + digits;
      point = 1;
    } else if (point > digits.length) {
      digits = digits + '0'.repeat(point - digits.length);
    }
    s = digits.slice(0, point) + (point < digits.length ? '.' + digits.slice(point) : '');
  }
  if (!/^\d+(\.\d+)?$/.test(s)) return null;
  const [int, frac = ''] = s.split('.');
  return stripZeros(negative ? '-' : '', int, frac);
}

function scaleOf(d: string): number {
  const dot = d.indexOf('.');
  return dot === -1 ? 0 : d.length - dot - 1;
}

function toScaled(d: string, scale: number): bigint {
  if (!CANONICAL.test(d)) throw new Error(`not a canonical decimal: ${d}`);
  const negative = d.startsWith('-');
  const [int, frac = ''] = (negative ? d.slice(1) : d).split('.');
  const v = BigInt(int + frac.padEnd(scale, '0'));
  return negative ? -v : v;
}

function fromScaled(v: bigint, scale: number): string {
  const negative = v < 0n;
  const digits = (negative ? -v : v).toString().padStart(scale + 1, '0');
  const int = scale ? digits.slice(0, -scale) : digits;
  const frac = scale ? digits.slice(-scale) : '';
  return stripZeros(negative ? '-' : '', int, frac);
}

/** Exact sum of canonical decimals; the result keeps the largest input scale. */
export function sumDecimals(values: readonly string[]): string {
  const scale = values.reduce((m, v) => Math.max(m, scaleOf(v)), 0);
  return fromScaled(values.reduce((acc, v) => acc + toScaled(v, scale), 0n), scale);
}

export function compareDecimals(a: string, b: string): -1 | 0 | 1 {
  const scale = Math.max(scaleOf(a), scaleOf(b));
  const x = toScaled(a, scale);
  const y = toScaled(b, scale);
  return x === y ? 0 : x < y ? -1 : 1;
}

export function isZeroOrNegative(d: string): boolean {
  return compareDecimals(d, '0') <= 0;
}
