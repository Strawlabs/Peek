import { describe, expect, it } from 'vitest';
import {
  canAdminister,
  escapeHtml,
  isMemberRole,
  memberRoleToUiRole,
  pickCurrentOrg,
  stripSecrets,
} from '../lib/security';

describe('memberRoleToUiRole', () => {
  it('maps membership roles to UI labels', () => {
    expect(memberRoleToUiRole('owner')).toBe('Super Admin');
    expect(memberRoleToUiRole('admin')).toBe('Super Admin');
    expect(memberRoleToUiRole('analyst')).toBe('Governance Manager');
    expect(memberRoleToUiRole('viewer')).toBe('Viewer');
  });

  it('never defaults to Super Admin when the role is missing', () => {
    expect(memberRoleToUiRole(undefined)).toBe('Viewer');
    expect(memberRoleToUiRole(null)).toBe('Viewer');
  });
});

describe('isMemberRole / canAdminister', () => {
  it('accepts only known roles', () => {
    expect(isMemberRole('owner')).toBe(true);
    expect(isMemberRole('Super Admin')).toBe(false);
    expect(isMemberRole(undefined)).toBe(false);
  });

  it('lets only owners and admins administer', () => {
    expect(canAdminister('owner')).toBe(true);
    expect(canAdminister('admin')).toBe(true);
    expect(canAdminister('analyst')).toBe(false);
    expect(canAdminister('viewer')).toBe(false);
    expect(canAdminister(undefined)).toBe(false);
  });
});

describe('pickCurrentOrg', () => {
  it('keeps the remembered org only if the user is a member', () => {
    expect(pickCurrentOrg(['org-a', 'org-b'], 'org-b')).toBe('org-b');
    expect(pickCurrentOrg(['org-a'], 'org-default')).toBe('org-a');
    expect(pickCurrentOrg(['org-a'], null)).toBe('org-a');
  });

  it('returns null when the user has no memberships', () => {
    expect(pickCurrentOrg([], 'org-default')).toBeNull();
  });
});

describe('stripSecrets', () => {
  it('removes credential-like fields and keeps the rest', () => {
    const cleaned = stripSecrets({
      apiKey: 'dd-123',
      apiToken: 'jira-123',
      password: 'pw',
      routingKey: 'rk',
      webhookUrl: 'https://hooks.slack.com/services/x',
      site: 'datadoghq.com',
      email: 'ops@example.com',
      targetChannel: '#alerts',
    });
    expect(cleaned).toEqual({ site: 'datadoghq.com', email: 'ops@example.com', targetChannel: '#alerts' });
  });
});

describe('escapeHtml', () => {
  it('escapes markup so report HTML cannot inject script', () => {
    expect(escapeHtml('<img src=x onerror="alert(1)">')).toBe('&lt;img src=x onerror=&quot;alert(1)&quot;&gt;');
    expect(escapeHtml("a & b's")).toBe('a &amp; b&#39;s');
  });

  it('renders null and undefined as empty text', () => {
    expect(escapeHtml(null)).toBe('');
    expect(escapeHtml(undefined)).toBe('');
  });
});
