import React, { useState } from 'react';
import { Eye } from 'lucide-react';
import { supabase } from '../lib/supabase';
import { authErrorText } from '../lib/signIn';
import { InlineAlert, type Tone } from './ui';
import { btn, fieldLabel, input } from './ui/styles';

type Mode = 'sign-in' | 'reset';
const TITLE: Record<Mode, string> = { 'sign-in': 'Sign in to Peek', reset: 'Reset your password' };
const SUBMIT: Record<Mode, [string, string]> = {
  'sign-in': ['Sign in', 'Signing in…'], reset: ['Send reset link', 'Sending…'],
};
const link = 'rounded text-label-md font-medium text-primary hover:underline';

export const LoginScreen: React.FC<{ notice?: string | null; onWeakPassword: () => void }> = ({ notice, onWeakPassword }) => {
  const [mode, setMode] = useState<Mode>('sign-in');
  const [email, setEmail] = useState('');
  const [password, setPassword] = useState('');
  const [busy, setBusy] = useState(false);
  const [message, setMessage] = useState<{ tone: Tone; text: string } | null>(notice ? { tone: 'warning', text: notice } : null);

  const change = (next: Mode) => { setMode(next); setMessage(null); setPassword(''); };
  const fail = (error: Parameters<typeof authErrorText>[0]) => setMessage({ tone: 'negative', text: authErrorText(error) });

  const signIn = async () => {
    const { data, error } = await supabase.auth.signInWithPassword({ email, password });
    if (error) fail(error);
    else if (data.weakPassword) onWeakPassword();
  };

  const reset = async () => {
    const { error } = await supabase.auth.resetPasswordForEmail(email, { redirectTo: `${window.location.origin}/` });
    if (error) { fail(error); return; }
    setMode('sign-in');
    setMessage({ tone: 'accent', text: `If ${email} has an account, a reset link is on its way.` });
  };

  const submit = async (e: React.FormEvent) => {
    e.preventDefault();
    setBusy(true);
    setMessage(null);
    await (mode === 'sign-in' ? signIn() : reset());
    setBusy(false);
  };

  return (
    <main className="flex min-h-screen items-center justify-center bg-background px-4 py-10">
      <div className="w-full max-w-sm">
        <div className="mb-6 flex items-center gap-2.5">
          <span className="grid size-8 place-items-center rounded-lg bg-primary text-on-primary"><Eye aria-hidden className="size-4" strokeWidth={2.25} /></span>
          <span className="text-body-lg font-semibold tracking-tight text-on-surface">Peek</span>
        </div>
        <form onSubmit={(e) => void submit(e)} className="space-y-4 rounded-xl border border-outline-variant bg-surface-container p-6 shadow-[var(--shadow-panel)]">
          <h1 className="text-headline-md font-semibold text-on-surface">{TITLE[mode]}</h1>
          {message && <InlineAlert tone={message.tone}>{message.text}</InlineAlert>}
          <div>
            <label htmlFor="email" className={fieldLabel}>Work email</label>
            <input id="email" type="email" autoComplete="username" required disabled={busy} value={email} onChange={(e) => setEmail(e.target.value.trim())} className={input} />
          </div>
          {mode !== 'reset' && (
            <div>
              <label htmlFor="password" className={fieldLabel}>Password</label>
              <input id="password" type="password" autoComplete="current-password" required disabled={busy} value={password} onChange={(e) => setPassword(e.target.value)} className={input} />
            </div>
          )}
          <button type="submit" disabled={busy} className={`${btn.primary} w-full`}>{SUBMIT[mode][busy ? 1 : 0]}</button>
          <div className="flex flex-wrap justify-between gap-2">
            {mode === 'sign-in' ? (
              <>
                <span className="text-label-md text-on-surface-variant">New to Peek? You need an invitation.</span>
                <button type="button" onClick={() => change('reset')} className={link}>Forgot password?</button>
              </>
            ) : <button type="button" onClick={() => change('sign-in')} className={link}>Back to sign in</button>}
          </div>
        </form>
      </div>
    </main>
  );
};
