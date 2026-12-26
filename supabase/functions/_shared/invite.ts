// Rules that keep an invitation from handing access to the wrong person.
//
// Anyone can sign up with an address they don't own. Until that address is
// confirmed, the account proves nothing: it must not be given a membership as
// if it were the invited person, and the password its creator chose must not
// survive the real person accepting the invitation.

export interface AuthUserLike { email?: string | null; email_confirmed_at?: string | null }

/** True only when this account has confirmed the invited address. */
export const ownsAddress = (user: AuthUserLike | null | undefined, email: string): boolean =>
  !!user?.email_confirmed_at && user.email?.toLowerCase() === email.trim().toLowerCase();

/** A password nobody knows. It passes any character rule Supabase can be set to. */
export function unusablePassword(): string {
  const bytes = crypto.getRandomValues(new Uint8Array(24));
  return `Aa1!${Array.from(bytes, (b) => b.toString(16).padStart(2, '0')).join('')}`;
}
