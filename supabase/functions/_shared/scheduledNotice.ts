// W5.5: the scheduled-report email from the Reports screen, made safe.
//
// v3.1 §6.3: notification content is links only, with no figures or names.
// The email therefore carries the organization's name, a fixed report title
// and a link to the app; nothing the caller sends is put in it except the
// report id, which picks one of the fixed titles. The link comes from the
// server's PEEK_APP_URL, never the request. The recipient must be a member of
// the organization, and only an owner or admin may send.
import type { LinkEmail } from './reportLink.ts';

export const REPORT_TITLES: Record<string, string> = {
  exec: 'Executive Summary Report',
  spend: 'Detailed Spend Report',
  gov: 'Governance Compliance Report',
  forecast: 'Cost Forecast Report',
};

const escapeHtml = (s: string) => s.replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' })[c]!);
// Header injection: a name with a line break must not reach the subject.
const oneLine = (s: string) => s.replace(/[\r\n\t]+/g, ' ').trim();

/** The app's address from the server setting: https, or http on localhost. */
export function appHome(appUrl: string | undefined): string | null {
  if (!appUrl) return null;
  let base: URL;
  try {
    base = new URL(appUrl);
  } catch {
    return null;
  }
  const local = ['localhost', '127.0.0.1'].includes(base.hostname);
  if (base.protocol !== 'https:' && !(local && base.protocol === 'http:')) return null;
  return base.origin + base.pathname.replace(/\/+$/, '') + '/';
}

export interface Candidate { user_id: string; email: string; role: string }

export type NoticePlan =
  | { ok: true; recipient: Candidate; email: LinkEmail }
  | { ok: false; status: number; error: string };

export function planNotice(a: { candidates: Candidate[]; to: string; reportId: string; orgName: string; appUrl: string | undefined }): NoticePlan {
  const title = REPORT_TITLES[a.reportId];
  if (!title) return { ok: false, status: 400, error: 'Unknown report' };
  const to = a.to.trim().toLowerCase();
  const recipient = a.candidates.find((c) => c.email.toLowerCase() === to);
  if (!recipient) return { ok: false, status: 422, error: 'The recipient must be a member of this organization' };
  const link = appHome(a.appUrl);
  if (!link) return { ok: false, status: 503, error: 'The app URL is not configured on this server' };
  const org = oneLine(a.orgName);
  const subject = `${title} is ready in Peek: ${org}`;
  const text = [
    `The ${title} for ${org} is ready in Peek.`,
    '',
    `Open Peek: ${link}`,
    '',
    'You will need to sign in as a member of the organization. The figures are not in this email.',
  ].join('\n');
  const html = `<!DOCTYPE html><html lang="en"><body style="font-family:-apple-system,Segoe UI,Helvetica,Arial,sans-serif;color:#111;line-height:1.5">
<p>The ${escapeHtml(title)} for <strong>${escapeHtml(org)}</strong> is ready in Peek.</p>
<p><a href="${escapeHtml(link)}">Open Peek</a></p>
<p style="color:#555;font-size:13px">You will need to sign in as a member of the organization. The figures are not in this email.</p>
</body></html>`;
  return { ok: true, recipient, email: { to: recipient.email, subject, text, html } };
}
