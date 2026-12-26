// Sign-in rules and messages. The server enforces the rules
// (supabase/config.toml locally, the project's Auth settings when hosted);
// these copies only let the form explain them first.

/** Keep equal to minimum_password_length in supabase/config.toml (a test checks this). */
export const MIN_PASSWORD_LENGTH = 12;
/** bcrypt ignores everything after 72 bytes, so Supabase refuses longer ones. */
const MAX_PASSWORD_BYTES = 72;

export function passwordProblem(password: string, email = ''): string | null {
  if (password.length < MIN_PASSWORD_LENGTH) return `Use at least ${MIN_PASSWORD_LENGTH} characters. A few unrelated words work well.`;
  if (new TextEncoder().encode(password).length > MAX_PASSWORD_BYTES) return 'Use a shorter password (72 characters at most).';
  if (new Set(password).size < 5) return 'Use more than a few different characters.';
  if (email && password.toLowerCase().includes(email.toLowerCase())) return "Don't use your email address in the password.";
  return null;
}

/** Plain words for the auth errors people can act on. Never says whether an account exists. */
export function authErrorText(error: { code?: string; message?: string; status?: number }): string {
  switch (error.code) {
    case 'invalid_credentials': return 'That email and password do not match.';
    case 'email_not_confirmed': return 'Confirm your email address first: "Forgot password?" sends you a link that does it.';
    case 'weak_password': return `Choose a stronger password, with at least ${MIN_PASSWORD_LENGTH} characters.`;
    case 'same_password': return 'Choose a password that is different from your current one.';
    case 'reauthentication_needed': return 'You signed in more than a day ago. Use "Forgot password?" to get a new link.';
    case 'otp_expired': return 'This link has expired or was already used. Ask for a new one.';
    case 'signup_disabled': return 'New accounts are by invitation only.';
    case 'over_request_rate_limit':
    case 'over_email_send_rate_limit': return 'Too many attempts. Wait a minute, then try again.';
  }
  return error.status === 429 ? 'Too many attempts. Wait a minute, then try again.' : 'Something went wrong. Please try again.';
}

export type LinkType = 'invite' | 'recovery' | 'signup' | 'email';
export type EmailLink =
  | { kind: 'signed-in'; type: LinkType }                  // Supabase already verified it; the client reads the session
  | { kind: 'verify'; type: LinkType; tokenHash: string }  // this app has to verify the token
  | { kind: 'error'; code: string };

const LINK_TYPES: readonly string[] = ['invite', 'recovery', 'signup', 'email'];

/** What an email link's address hash asks for, or null when it isn't one of ours. */
export function emailLinkFromHash(hash: string): EmailLink | null {
  const p = new URLSearchParams(hash.replace(/^#/, ''));
  if (p.has('error') || p.has('error_code')) return { kind: 'error', code: p.get('error_code') ?? 'otp_expired' };
  const type = p.get('type') ?? '';
  const tokenHash = p.get('token_hash');
  if (!LINK_TYPES.includes(type)) return tokenHash ? { kind: 'error', code: 'otp_expired' } : null;
  if (tokenHash) return { kind: 'verify', type: type as LinkType, tokenHash };
  return p.has('access_token') ? { kind: 'signed-in', type: type as LinkType } : null;
}

export type PasswordReason = 'invite' | 'recovery' | 'weak';
/** Invited people have no password yet, and a reset link is for choosing a new one. */
export const passwordReason = (type: LinkType): PasswordReason | null =>
  type === 'invite' || type === 'recovery' ? type : null;
