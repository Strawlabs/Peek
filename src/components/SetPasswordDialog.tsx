import React, { useState } from 'react';
import { useAppState } from '../context/StateContext';
import { MIN_PASSWORD_LENGTH, passwordProblem, type PasswordReason } from '../lib/signIn';
import { InlineAlert } from './ui';
import { btn, fieldLabel, input } from './ui/styles';

const TEXT: Record<PasswordReason, { title: string; body: string }> = {
  invite: { title: 'Set your password', body: 'You accepted the invitation. Choose a password to sign in with from now on.' },
  recovery: { title: 'Choose a new password', body: 'This replaces your old password and signs you out on your other devices.' },
  weak: { title: 'Choose a stronger password', body: 'Your current password no longer meets the rules. The new one replaces it and signs you out on your other devices.' },
};

export const SetPasswordDialog: React.FC<{ reason: PasswordReason; onDone: () => void }> = ({ reason, onDone }) => {
  const { updatePassword, authSession } = useAppState();
  const [password, setPassword] = useState('');
  const [again, setAgain] = useState('');
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const submit = async (e: React.FormEvent) => {
    e.preventDefault();
    const problem = passwordProblem(password, authSession?.email) ?? (password === again ? null : 'The two passwords are different.');
    setError(problem);
    if (problem) return;
    setBusy(true);
    const res = await updatePassword(password);
    setBusy(false);
    if (res.error) setError(res.error);
    else onDone();
  };

  return (
    <div className="fixed inset-0 z-[100] flex items-center justify-center bg-background/90 p-4">
      <form onSubmit={(e) => void submit(e)} role="dialog" aria-modal="true" aria-labelledby="set-password-title"
        className="w-full max-w-md space-y-4 rounded-xl border border-outline-variant bg-surface-container p-6 shadow-[var(--shadow-overlay)]">
        <div>
          <h2 id="set-password-title" className="text-headline-md font-semibold text-on-surface">{TEXT[reason].title}</h2>
          <p className="mt-1 text-body-sm text-on-surface-variant">{TEXT[reason].body}</p>
          {authSession?.email && <p className="mt-1 break-all text-body-sm text-on-surface">{authSession.email}</p>}
        </div>
        {/* Lets password managers save the new password for the right account. */}
        <input type="email" autoComplete="username" value={authSession?.email ?? ''} readOnly hidden />
        {error && <InlineAlert tone="negative">{error}</InlineAlert>}
        <div>
          <label htmlFor="new-password" className={fieldLabel}>New password (at least {MIN_PASSWORD_LENGTH} characters)</label>
          <input id="new-password" type="password" autoComplete="new-password" required autoFocus value={password} onChange={(e) => setPassword(e.target.value)} className={input} />
        </div>
        <div>
          <label htmlFor="new-password-again" className={fieldLabel}>Type it again</label>
          <input id="new-password-again" type="password" autoComplete="new-password" required value={again} onChange={(e) => setAgain(e.target.value)} className={input} />
        </div>
        <button type="submit" disabled={busy} className={`${btn.primary} w-full`}>{busy ? 'Saving…' : 'Save password'}</button>
      </form>
    </div>
  );
};
