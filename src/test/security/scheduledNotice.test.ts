// @vitest-environment node
// W5.5: the Reports screen email is links only, to members, from fixed text.
import { describe, expect, it } from 'vitest';
import { appHome, planNotice, REPORT_TITLES } from '../../../supabase/functions/_shared/scheduledNotice';

const candidates = [
  { user_id: 'u1', email: 'Pat@Acme.test', role: 'owner' },
  { user_id: 'u2', email: 'sam@acme.test', role: 'member' },
];
const base = { candidates, to: 'sam@acme.test', reportId: 'spend', orgName: 'Acme', appUrl: 'https://app.peek.test/' };

describe('planNotice', () => {
  it('builds a link-only email to a member', () => {
    const p = planNotice(base);
    expect(p.ok).toBe(true);
    if (!p.ok) return;
    expect(p.recipient.user_id).toBe('u2');
    expect(p.email.to).toBe('sam@acme.test');
    expect(p.email.subject).toBe('Detailed Spend Report is ready in Peek: Acme');
    expect(p.email.text).toContain('https://app.peek.test/');
    expect(p.email.text).toContain('The figures are not in this email.');
    expect(p.email.text + p.email.html).not.toMatch(/\$\s?\d/);
  });
  it('matches the recipient without regard to case or spaces', () => {
    const p = planNotice({ ...base, to: '  PAT@acme.TEST ' });
    expect(p.ok && p.recipient.user_id).toBe('u1');
  });
  it('refuses a recipient outside the organization', () => {
    expect(planNotice({ ...base, to: 'attacker@evil.test' })).toEqual({ ok: false, status: 422, error: 'The recipient must be a member of this organization' });
  });
  it('refuses a report id that is not one of the fixed reports', () => {
    expect(planNotice({ ...base, reportId: '<script>' })).toMatchObject({ ok: false, status: 400 });
    expect(planNotice({ ...base, reportId: 'forecast' })).toMatchObject({ ok: false, status: 400 });
    expect(Object.keys(REPORT_TITLES)).toEqual(['exec', 'spend', 'gov']);
  });
  it('refuses without a safe app URL', () => {
    expect(planNotice({ ...base, appUrl: undefined })).toMatchObject({ ok: false, status: 503 });
    expect(planNotice({ ...base, appUrl: 'http://app.peek.test' })).toMatchObject({ ok: false, status: 503 });
    expect(planNotice({ ...base, appUrl: 'javascript:alert(1)' })).toMatchObject({ ok: false, status: 503 });
  });
  it('escapes the organization name and keeps it out of headers on one line', () => {
    const p = planNotice({ ...base, orgName: 'Acme <img src=x onerror=alert(1)>\r\nBcc: x@evil.test' });
    expect(p.ok).toBe(true);
    if (!p.ok) return;
    expect(p.email.html).not.toContain('<img');
    expect(p.email.html).toContain('&lt;img');
    expect(p.email.subject).not.toMatch(/[\r\n]/);
  });
});

describe('appHome', () => {
  it('keeps https and local http, and drops query and fragment', () => {
    expect(appHome('https://app.peek.test/sub/?x=1#y')).toBe('https://app.peek.test/sub/');
    expect(appHome('http://localhost:5173')).toBe('http://localhost:5173/');
    expect(appHome('ftp://app.peek.test')).toBeNull();
    expect(appHome('not a url')).toBeNull();
  });
});
