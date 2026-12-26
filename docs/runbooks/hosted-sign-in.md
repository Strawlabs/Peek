# Runbook: sign-in settings on the hosted project

`supabase/config.toml` sets sign-in for local development only. Supabase's GitHub integration applies `[auth]` settings to a production branch **only when a `[remotes.*]` entry names that project's ID**, and this repo has none ([Supabase docs](https://supabase.com/docs/guides/deployment/branching/github-integration)). So merging does not tighten the hosted project: someone with access has to set these by hand, or we add a `[remotes.*]` entry once we have seen what the project uses today.

## Do first: email
Supabase's built-in email sends only to members of the Supabase team, with a low hourly limit. **Set up an email provider (custom SMTP) before turning on email confirmation**, or new customers cannot sign up, reset a password or accept an invitation.

## Settings
| Setting | Value | Why |
|---|---|---|
| Allow new users to sign up | Off | Pilot decision, 26 December 2026: invited people only |
| Email provider | On | Turning it off stops everyone signing in |
| Confirm email | On | Without it, anyone can take an address they don't own and receive its invitations |
| Confirm phone | On, with phone sign-up off | While it is off, email sign-up reveals which addresses have an account |
| Minimum password length | 12 | Must equal `MIN_PASSWORD_LENGTH` in `src/lib/signIn.ts` |
| Secure password change | On | A session older than 24 hours needs a fresh sign-in or reset link |
| Leaked password protection | On (Pro plan) | Refuses passwords found in known breaches |
| Minimum time between emails | 60 seconds | Stops someone flooding an inbox |
| Anonymous sign-in, manual linking | Off | Not used |
| Site URL | The app's address | Emails link here |
| Redirect URLs | Only the app's address | No `localhost`, no wildcards |

Also set the `SITE_URL` secret for the edge functions to the app's address. Invitations fall back to `http://localhost:5173` without it.

## Before turning on confirmation
Accounts created while confirmation was off are already marked confirmed, whether or not the person owns the address. List them, and have the owner of each organization check its members.

People with shorter passwords can still sign in; Peek then asks them to choose a stronger one.

## Adding people
- **A new customer's first person:** in the Supabase dashboard, Authentication → Users → Invite user. They set a password from the email, get their own workspace and are its owner. Only Supabase team members can do this.
- **Everyone else in that company:** the owner invites them in Peek, under Users & Permissions.
- **An expired invitation:** they choose "Forgot password?" on the sign-in page to get a fresh link.

## Check afterwards
1. Signing up through the API is refused, and the sign-in page offers no sign-up.
2. Invite someone: the link opens Peek and asks for a password.
3. Reset a password: other devices are signed out.
4. Open an old link: Peek says it has expired.

## Not decided
- Two-step verification.
- Signing people out after a set time (needs the Pro plan).
