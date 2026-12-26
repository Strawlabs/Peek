// @vitest-environment node
import { readFileSync } from 'node:fs';
import { describe, expect, it } from 'vitest';
import { authErrorText, emailLinkFromHash, MIN_PASSWORD_LENGTH, passwordProblem, passwordReason } from '../lib/signIn';
import { ownsAddress, unusablePassword } from '../../supabase/functions/_shared/invite';

const config = readFileSync('supabase/config.toml', 'utf8');
const section = (name: string) => config.split(`\n[${name}]\n`)[1].split(/\n\[/)[0];

describe('server settings', () => {
  it('match the form and keep the protections on', () => {
    expect(section('auth')).toContain(`\nminimum_password_length = ${MIN_PASSWORD_LENGTH}\n`);
    expect(section('auth')).toContain('\nenable_signup = false\n');
    expect(section('auth.email')).toContain('\nenable_signup = true\n');
    expect(section('auth')).toContain('\nenable_anonymous_sign_ins = false\n');
    expect(section('auth.email')).toContain('\nenable_confirmations = true\n');
    expect(section('auth.sms')).toContain('\nenable_confirmations = true\n');
    expect(section('auth.email')).toContain('\nsecure_password_change = true\n');
  });
});

describe('passwordProblem', () => {
  it('accepts a long phrase, without demanding symbols', () => {
    expect(passwordProblem('copper lantern ferry')).toBeNull();
  });
  it('refuses short, repetitive, overlong and email-based passwords', () => {
    expect(passwordProblem('Ab1!Ab1!Ab1')).toMatch(/12 characters/);
    expect(passwordProblem('aaaaaaaaaaaaaaaa')).toMatch(/different characters/);
    expect(passwordProblem('é1x2y'.repeat(13))).toMatch(/shorter/);
    expect(passwordProblem('Sam@Acme.test-2026', 'sam@acme.test')).toMatch(/email/);
  });
});

describe('authErrorText', () => {
  it('never repeats the server message or reveals whether an account exists', () => {
    expect(authErrorText({ code: 'invalid_credentials', message: 'x' })).toBe('That email and password do not match.');
    expect(authErrorText({ code: 'user_already_exists', message: 'User already registered' })).toBe('Something went wrong. Please try again.');
    expect(authErrorText({ status: 429 })).toMatch(/Too many/);
  });
});

describe('emailLinkFromHash', () => {
  it('reads invitations, resets and confirmations', () => {
    expect(emailLinkFromHash('#access_token=a&type=invite')).toEqual({ kind: 'signed-in', type: 'invite' });
    expect(emailLinkFromHash('#token_hash=t&type=recovery')).toEqual({ kind: 'verify', type: 'recovery', tokenHash: 't' });
    expect(passwordReason('invite')).toBe('invite');
    expect(passwordReason('signup')).toBeNull();
  });
  it('reports a dead link, and refuses unknown types', () => {
    expect(emailLinkFromHash('#error=access_denied&error_code=otp_expired')).toEqual({ kind: 'error', code: 'otp_expired' });
    expect(emailLinkFromHash('#token_hash=t&type=email_change')).toEqual({ kind: 'error', code: 'otp_expired' });
    expect(emailLinkFromHash('#section')).toBeNull();
    expect(emailLinkFromHash('')).toBeNull();
  });
});

describe('invitations', () => {
  it('trusts an existing account only when it confirmed that address', () => {
    expect(ownsAddress({ email: 'Sam@acme.test', email_confirmed_at: '2026-01-01' }, ' sam@ACME.test ')).toBe(true);
    expect(ownsAddress({ email: 'sam@acme.test', email_confirmed_at: null }, 'sam@acme.test')).toBe(false);
    expect(ownsAddress({ email: 'eve@evil.test', email_confirmed_at: '2026-01-01' }, 'sam@acme.test')).toBe(false);
    expect(ownsAddress(null, 'sam@acme.test')).toBe(false);
  });
  it('makes a different unusable password each time, within the 72-byte limit', () => {
    expect(unusablePassword()).not.toBe(unusablePassword());
    expect(unusablePassword()).toMatch(/^Aa1![0-9a-f]{48}$/);
  });
});
