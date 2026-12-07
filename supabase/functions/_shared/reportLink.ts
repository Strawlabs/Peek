// W4.5: email a link to a saved FinOps report snapshot. The email carries no
// figures, only the organization, the period and a link; opening the link
// needs sign-in as a member, so a forwarded email shows nothing.
//
// The provider is not chosen yet. Resend is used when RESEND_API_KEY and
// REPORT_EMAIL_FROM are set; otherwise every delivery is recorded as not sent,
// with the reason, and the app shows the link to copy.

export interface ShareResult {
  org_name: string;
  snapshot_id: string;
  period_start: string;
  period_end: string;
  deliveries: { id: string; email: string }[];
}

export interface LinkEmail {
  to: string;
  subject: string;
  text: string;
  html: string;
}

export type SendFn = (email: LinkEmail) => Promise<{ ok: true; ref: string | null } | { ok: false; reason: string }>;
export type MarkFn = (deliveryId: string, status: 'sent' | 'not_sent', reason: string | null, ref: string | null) => Promise<void>;

export const NO_PROVIDER = 'no email provider configured';
export const NO_APP_URL = 'app URL not configured';

const escapeHtml = (s: string) => s.replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' })[c]!);

const MONTHS = ['January', 'February', 'March', 'April', 'May', 'June', 'July', 'August', 'September', 'October', 'November', 'December'];

/** "November 2026" for a whole calendar month, else "2026-11-03 to 2026-11-20". */
export function periodText(from: string, to: string): string {
  const [fy, fm, fd] = from.split('-').map(Number);
  const [ty, tm, td] = to.split('-').map(Number);
  const lastDay = new Date(Date.UTC(ty, tm, 0)).getUTCDate();
  if (fd === 1 && td === lastDay) {
    if (fy === ty && fm === tm) return `${MONTHS[fm - 1]} ${fy}`;
    return `${MONTHS[fm - 1]} ${fy} to ${MONTHS[tm - 1]} ${ty}`;
  }
  return `${from} to ${to}`;
}

/** The app link. Only an https URL (or http on localhost) from the server's own setting is used, never one from the request. */
export function reportUrl(appUrl: string, snapshotId: string): string | null {
  let base: URL;
  try {
    base = new URL(appUrl);
  } catch {
    return null;
  }
  const local = ['localhost', '127.0.0.1'].includes(base.hostname);
  if (base.protocol !== 'https:' && !(local && base.protocol === 'http:')) return null;
  if (!/^[0-9a-f-]{36}$/i.test(snapshotId)) return null;
  const url = new URL(base.origin + base.pathname.replace(/\/+$/, '') + '/');
  url.searchParams.set('report', snapshotId);
  return url.toString();
}

export function buildLinkEmail(share: ShareResult, to: string, link: string): LinkEmail {
  const period = periodText(share.period_start, share.period_end);
  const subject = `AI FinOps report for ${period}: ${share.org_name}`;
  const text = [
    `A saved AI FinOps report for ${share.org_name} (${period}) has been shared with you in Peek.`,
    '',
    `Open it: ${link}`,
    '',
    'You will need to sign in as a member of the organization. The figures are not in this email.',
  ].join('\n');
  const html = `<!DOCTYPE html><html lang="en"><body style="font-family:-apple-system,Segoe UI,Helvetica,Arial,sans-serif;color:#111;line-height:1.5">
<p>A saved AI FinOps report for <strong>${escapeHtml(share.org_name)}</strong> (${escapeHtml(period)}) has been shared with you in Peek.</p>
<p><a href="${escapeHtml(link)}">Open the report</a></p>
<p style="color:#555;font-size:13px">You will need to sign in as a member of the organization. The figures are not in this email.</p>
</body></html>`;
  return { to, subject, text, html };
}

/** Send one email per delivery and record each outcome. Returns the outcomes in delivery order. */
export async function deliverLinks(
  share: ShareResult,
  deps: { appUrl: string | undefined; send: SendFn | null; mark: MarkFn },
): Promise<{ id: string; email: string; status: 'sent' | 'not_sent'; reason: string | null }[]> {
  const link = deps.appUrl ? reportUrl(deps.appUrl, share.snapshot_id) : null;
  const out = [];
  for (const d of share.deliveries) {
    let status: 'sent' | 'not_sent';
    let reason: string | null = null;
    let ref: string | null = null;
    if (!link) {
      status = 'not_sent';
      reason = NO_APP_URL;
    } else if (!deps.send) {
      status = 'not_sent';
      reason = NO_PROVIDER;
    } else {
      const r = await deps.send(buildLinkEmail(share, d.email, link));
      if (r.ok) {
        status = 'sent';
        ref = r.ref;
      } else {
        status = 'not_sent';
        reason = r.reason;
      }
    }
    await deps.mark(d.id, status, reason, ref);
    out.push({ id: d.id, email: d.email, status, reason });
  }
  return out;
}

/** Resend over fetch. The response body is not echoed back: only the status and the message id. */
export function resendSender(apiKey: string, from: string, fetchFn: typeof fetch = fetch): SendFn {
  return async (email) => {
    try {
      const res = await fetchFn('https://api.resend.com/emails', {
        method: 'POST',
        headers: { Authorization: `Bearer ${apiKey}`, 'Content-Type': 'application/json' },
        body: JSON.stringify({ from, to: [email.to], subject: email.subject, text: email.text, html: email.html }),
      });
      if (!res.ok) return { ok: false, reason: `email provider returned ${res.status}` };
      const body = (await res.json().catch(() => ({}))) as { id?: unknown };
      return { ok: true, ref: typeof body.id === 'string' ? body.id : null };
    } catch {
      return { ok: false, reason: 'email provider unreachable' };
    }
  };
}
