/* eslint-disable react-refresh/only-export-components */
import React, { createContext, useContext, useState, useEffect, useCallback } from 'react';
import type { User as SupabaseAuthUser } from '@supabase/supabase-js';
import { supabase } from '../lib/supabase';
import { isMemberRole, memberRoleToUiRole, pickCurrentOrg } from '../lib/security';
import type { MemberRole } from '../lib/security';

// ─── Types ────────────────────────────────────────────────────────────────────

export interface VirtualKey {
  id: string;
  org_id: string;
  team: string;
  name: string;
  key_prefix: string;
  key_hash: string;
  active: boolean;
  created_at?: string;
}

export interface TelemetryRequest {
  id: string;
  provider: string;
  model: string;
  tokens_in: number;
  tokens_out: number;
  cost: number;
  latency: number;
  timestamp: number;
  team: string;
  project: string;
  department: string;
  workflow: string;
  customer: string;
  prompt: string | null;
  response: string | null;
  status: string;
  activity_type?: string;
  tool?: string;
  source?: 'proxy' | 'copilot_api' | 'cursor_logs' | 'provider_dashboard' | 'csv_import';
  user_id?: string;
  project_id?: string;
  actual_cost?: number;
  metadata?: Record<string, unknown>;
}

export interface Policy {
  id: string;
  name: string;
  description: string;
  type: string;
  active: boolean;
  action: 'block' | 'flag';
}

export interface Budget {
  limit: number;
  spent: number;
}

export interface Organization {
  id: string;
  name: string;
  created_at?: string;
}

export interface User {
  id: string;
  org_id?: string;
  name: string;
  email: string;
  role: string;
  status: 'Active' | 'Pending';
}

// Telemetry and virtual keys are no longer cached in localStorage: the cache
// mixed tenants on a shared browser and kept key material client-side (S1).
// The rest belonged to simulated features that were removed.
const LEGACY_LOCAL_KEYS = [
  'peek_telemetry_requests', 'peek_virtual_api_keys', 'peek_organizations',
  'peek_notification_channels', 'peek_enterprise_integrations', 'peek_report_schedules',
  'peek_necessity_assessments', 'peek_org_prefs',
];
const clearLegacyLocalState = () => {
  try {
    LEGACY_LOCAL_KEYS.forEach(k => localStorage.removeItem(k));
  } catch {
    // storage unavailable (private mode); nothing to clear
  }
};

// ─── Context type ─────────────────────────────────────────────────────────────

interface StateContextType {
  organizations: Organization[];
  currentOrganization: Organization;
  switchOrganization: (orgId: string) => void;
  createOrganization: (name: string) => Promise<void>;
  sendPasswordResetEmail: (email: string) => Promise<{ success: boolean; error?: string }>;
  requests: TelemetryRequest[];
  policies: Policy[];
  budgets: Record<string, Budget>;
  users: User[];
  loading: boolean;
  error: string | null;
  currentUserRole: 'Super Admin' | 'Governance Manager' | 'Viewer';
  currentMemberRole: MemberRole | null;
  apiKeys: VirtualKey[];
  generateVirtualKey: (team: string, name: string) => Promise<{ success: boolean; rawKey?: string; error?: string }>;
  revokeVirtualKey: (id: string) => Promise<void>;
  updateBudgetLimit: (team: string, limit: number) => Promise<void>;
  togglePolicy: (id: string) => Promise<void>;
  addPolicy: (name: string, description: string, type: string, action: 'block' | 'flag') => Promise<void>;
  refreshUsers: () => Promise<void>;
  deleteUser: (id: string) => Promise<{ success: boolean; error?: string }>;
  updateUserRole: (id: string, role: string) => Promise<void>;
  activateUser: (id: string) => Promise<void>;
  authSession: SupabaseAuthUser | null;
  signOut: () => Promise<void>;
  updatePassword: (password: string) => Promise<{ success: boolean; error: string | null }>;
}

/** The newest gateway requests kept in the browser. Older ones stay in the database. */
export const MAX_REQUESTS_LOADED = 1000;

const StateContext = createContext<StateContextType | undefined>(undefined);

const NO_ORGANIZATION: Organization = { id: '', name: 'No organization' };

// ─── Provider ─────────────────────────────────────────────────────────────────

export const StateProvider: React.FC<{ children: React.ReactNode }> = ({ children }) => {
  // Organizations and roles come only from org_members (S1). localStorage just
  // remembers which org was last selected, and only if the user belongs to it.
  const [authSession, setAuthSession] = useState<SupabaseAuthUser | null>(null);
  const [organizations, setOrganizations] = useState<Organization[]>([]);
  const [memberRoles, setMemberRoles] = useState<Record<string, MemberRole>>({});
  const [currentOrgId, setCurrentOrgId] = useState<string>('');

  const currentOrganization = organizations.find(o => o.id === currentOrgId) || organizations[0] || NO_ORGANIZATION;
  const currentMemberRole: MemberRole | null = memberRoles[currentOrgId] ?? null;
  const isCurrentOrgMember = currentMemberRole !== null;

  const rememberOrg = (orgId: string) => {
    setCurrentOrgId(orgId);
    try {
      localStorage.setItem('peek_current_org_id', orgId);
    } catch {
      // ignore storage failures
    }
  };

  const loadMemberships = useCallback(async (authUser: SupabaseAuthUser, preferOrgId?: string) => {
    const query = () => supabase
      .from('org_members')
      .select('org_id, role, organizations ( id, name, created_at )')
      .eq('user_id', authUser.id);

    // Activates any pending invited profile rows for this user.
    const { error: claimErr } = await supabase.rpc('claim_my_profile');
    if (claimErr) console.warn('[Peek] claim_my_profile failed:', claimErr.message);

    let { data, error: memberErr } = await query();

    // First sign-in with no membership: create a personal workspace owned by this user.
    if (!memberErr && (data?.length ?? 0) === 0) {
      const display = (authUser.user_metadata?.name as string | undefined)?.trim() || authUser.email?.split('@')[0] || 'My';
      const { error: createErr } = await supabase.rpc('create_organization', { p_name: `${display}'s workspace` });
      if (createErr) {
        console.warn('[Peek] create_organization failed:', createErr.message);
      } else {
        ({ data, error: memberErr } = await query());
      }
    }

    if (memberErr) {
      console.warn('[Peek] Failed to load memberships:', memberErr.message);
      return;
    }

    const rows = (data ?? []) as Array<{ org_id: string; role: string; organizations: unknown }>;
    const orgs: Organization[] = rows.map(r => {
      const raw = Array.isArray(r.organizations) ? r.organizations[0] : r.organizations;
      const org = (raw ?? {}) as { name?: string; created_at?: string };
      return {
        id: r.org_id,
        name: org.name ?? r.org_id,
        created_at: org.created_at,
      };
    });
    const roles: Record<string, MemberRole> = {};
    rows.forEach(r => { if (isMemberRole(r.role)) roles[r.org_id] = r.role; });

    setOrganizations(orgs);
    setMemberRoles(roles);

    let remembered: string | null = preferOrgId ?? null;
    if (!remembered) {
      try {
        remembered = localStorage.getItem('peek_current_org_id');
      } catch {
        remembered = null;
      }
    }
    const next = pickCurrentOrg(orgs.map(o => o.id), remembered);
    if (next) rememberOrg(next);
  }, []);

  const switchOrganization = (orgId: string) => {
    if (memberRoles[orgId]) rememberOrg(orgId);
  };

  const createOrganization = async (name: string) => {
    const { data: newOrgId, error: createErr } = await supabase.rpc('create_organization', { p_name: name });
    if (createErr || typeof newOrgId !== 'string') {
      throw new Error(createErr?.message ?? 'The organization was not created.');
    }
    if (authSession) await loadMemberships(authSession, newOrgId);
  };

  const [requests, setRequests] = useState<TelemetryRequest[]>([]);
  const [policies, setPolicies] = useState<Policy[]>([]);
  const [budgets, setBudgets] = useState<Record<string, Budget>>({});
  const [users, setUsers] = useState<User[]>([]);
  const [apiKeys, setApiKeys] = useState<VirtualKey[]>([]);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);

  // ─── 1. Initial load from Supabase (no demo seeding: empty tables stay empty) ─

  useEffect(() => {
    const loadState = async () => {
      if (!isCurrentOrgMember) {
        // Not signed in, or no membership in this org yet: show nothing rather
        // than another tenant's data or seeded fallbacks.
        setRequests([]); setPolicies([]); setBudgets({});
        setUsers([]); setApiKeys([]);
        setLoading(false);
        return;
      }
      try {
        setLoading(true);
        setError(null);

        const [
          { data: rData,   error: rErr   },
          { data: polData, error: polErr },
          { data: bData,   error: bErr   },
          { data: uData,   error: uErr   },
          { data: kData,   error: kErr   }
        ] = await Promise.all([
          supabase.from('requests').select('*').eq('org_id', currentOrgId)
            .order('timestamp', { ascending: false }).limit(MAX_REQUESTS_LOADED),
          supabase.from('policies').select('*'),
          supabase.from('budgets').select('*'),
          supabase.from('users').select('*'),
          supabase.from('api_keys').select('*')
        ]);

        if (polErr) console.warn('policies fetch warning:', polErr.message);
        if (bErr) console.warn('budgets fetch warning:', bErr.message);
        if (rErr) console.warn('requests fetch warning:', rErr.message);
        if (uErr) console.warn('users fetch warning:', uErr.message);
        if (kErr) console.warn('api_keys fetch warning:', kErr.message);

        // Helper to filter rows for current organization
        const forCurrentOrg = <T extends Record<string, unknown>>(rows: T[] | null): T[] => {
          if (!rows) return [];
          return rows.filter(row => row.org_id === currentOrgId);
        };

        const livePolicies: Policy[] = forCurrentOrg(polData) as Policy[];
        setPolicies(livePolicies);

        const liveBudgets: Record<string, Budget> = {};
        forCurrentOrg(bData).forEach((b: Record<string, unknown>) => {
          liveBudgets[b.team as string] = { limit: Number(b.limit_amount), spent: Number(b.spent) };
        });
        setBudgets(liveBudgets);

        setUsers(forCurrentOrg(uData) as User[]);

        // ── Load & Merge Virtual API Keys from Supabase + LocalStorage ────
        const dbKeys: VirtualKey[] = forCurrentOrg(kData) as VirtualKey[];
        const sortedKeys = [...dbKeys].sort(
          (a, b) => new Date(b.created_at ?? 0).getTime() - new Date(a.created_at ?? 0).getTime()
        );
        setApiKeys(sortedKeys);

        const liveRequests = (forCurrentOrg(rData) as TelemetryRequest[]).sort((a, b) => a.timestamp - b.timestamp);
        setRequests(liveRequests);

      } catch (err) {
        const msg = err instanceof Error ? err.message : 'Unknown database error';
        console.error('[Peek] Fatal load error:', msg);
        setError(msg);
      } finally {
        setLoading(false);
      }
    };

    loadState();
  }, [currentOrgId, currentMemberRole, isCurrentOrgMember]);

  // ─── 2. Realtime subscriptions for ALL tables ───────────────────────────────

  useEffect(() => {
    // Requests — INSERT only (they're append-only)
    const requestsCh = supabase
      .channel('rt-requests')
      .on('postgres_changes', { event: 'INSERT', schema: 'public', table: 'requests' }, (payload) => {
        const r = payload.new as TelemetryRequest;
        setRequests(prev => prev.some(x => x.id === r.id) ? prev : [...prev, r]);
      })
      .subscribe();

    // Budgets — UPDATE
    const budgetsCh = supabase
      .channel('rt-budgets')
      .on('postgres_changes', { event: 'UPDATE', schema: 'public', table: 'budgets' }, (payload) => {
        const b = payload.new as { team: string; limit_amount: number; spent: number };
        setBudgets(prev => ({ ...prev, [b.team]: { limit: Number(b.limit_amount), spent: Number(b.spent) } }));
      })
      .subscribe();

    // Policies — INSERT + UPDATE
    const policiesCh = supabase
      .channel('rt-policies')
      .on('postgres_changes', { event: '*', schema: 'public', table: 'policies' }, (payload) => {
        if (payload.eventType === 'INSERT') {
          const p = payload.new as Policy;
          setPolicies(prev => prev.some(x => x.id === p.id) ? prev : [...prev, p]);
        } else if (payload.eventType === 'UPDATE') {
          const p = payload.new as Policy;
          setPolicies(prev => prev.map(x => x.id === p.id ? p : x));
        } else if (payload.eventType === 'DELETE') {
          const p = payload.old as Policy;
          setPolicies(prev => prev.filter(x => x.id !== p.id));
        }
      })
      .subscribe();

    // Users — full CRUD
    const usersCh = supabase
      .channel('rt-users')
      .on('postgres_changes', { event: '*', schema: 'public', table: 'users' }, (payload) => {
        if (payload.eventType === 'INSERT') {
          const u = payload.new as User;
          setUsers(prev => prev.some(x => x.id === u.id) ? prev : [...prev, u]);
        } else if (payload.eventType === 'UPDATE') {
          const u = payload.new as User;
          setUsers(prev => prev.map(x => x.id === u.id ? u : x));
        } else if (payload.eventType === 'DELETE') {
          const u = payload.old as User;
          setUsers(prev => prev.filter(x => x.id !== u.id));
        }
      })
      .subscribe();

    // ApiKeys — full CRUD
    const keysCh = supabase
      .channel('rt-api-keys')
      .on('postgres_changes', { event: '*', schema: 'public', table: 'api_keys' }, (payload) => {
        if (payload.eventType === 'INSERT') {
          const k = payload.new as VirtualKey;
          setApiKeys(prev => prev.some(x => x.id === k.id) ? prev : [k, ...prev]);
        } else if (payload.eventType === 'UPDATE') {
          const k = payload.new as VirtualKey;
          setApiKeys(prev => prev.map(x => x.id === k.id ? k : x));
        } else if (payload.eventType === 'DELETE') {
          const k = payload.old as VirtualKey;
          setApiKeys(prev => prev.filter(x => x.id !== k.id));
        }
      })
      .subscribe();

    return () => {
      supabase.removeChannel(requestsCh);
      supabase.removeChannel(budgetsCh);
      supabase.removeChannel(policiesCh);
      supabase.removeChannel(usersCh);
      supabase.removeChannel(keysCh);
    };
  }, []);

  // ─── Auth State Listener ───────────────────────────────────────────────────
  useEffect(() => {
    // 1. Get initial session
    clearLegacyLocalState();

    const applySession = (user: SupabaseAuthUser | null) => {
      setAuthSession(user);
      if (user) {
        loadMemberships(user);
      } else {
        setOrganizations([]);
        setMemberRoles({});
        setCurrentOrgId('');
      }
    };

    supabase.auth.getSession().then(({ data: { session } }) => applySession(session?.user ?? null));

    // 2. Listen for auth changes
    const { data: { subscription } } = supabase.auth.onAuthStateChange((event, session) => {
      // Token refreshes don't change membership; avoid reloading on every refresh.
      if (event === 'TOKEN_REFRESHED') return;
      applySession(session?.user ?? null);
    });

    return () => {
      subscription.unsubscribe();
    };
  }, [loadMemberships]);

  // Role comes only from org_members. Logged out or unknown means least privilege.
  const currentUserRole = memberRoleToUiRole(authSession ? currentMemberRole : null);

  const signOut = async () => {
    await supabase.auth.signOut();
    setAuthSession(null);
  };

  const updatePassword = async (password: string) => {
    const { error } = await supabase.auth.updateUser({ password });
    if (error) {
      console.error('[Peek] Failed to update password:', error.message);
      return { success: false, error: error.message };
    }
    return { success: true, error: null };
  };

  // ─── CRUD Operations (optimistic + Supabase write + rollback on error) ──────

  const updateBudgetLimit = async (team: string, limit: number) => {
    const prev = budgets[team];
    setBudgets(b => ({ ...b, [team]: { ...b[team], limit } }));
    const { error } = await supabase.from('budgets').update({ limit_amount: limit }).eq('org_id', currentOrgId).eq('team', team);
    if (error) {
      console.error('updateBudgetLimit failed:', error.message);
      setBudgets(b => ({ ...b, [team]: prev })); // rollback
    }
  };

  const togglePolicy = async (id: string) => {
    const policy = policies.find(p => p.id === id);
    if (!policy) return;
    const nextActive = !policy.active;
    setPolicies(prev => prev.map(p => p.id === id ? { ...p, active: nextActive } : p));
    const { error } = await supabase.from('policies').update({ active: nextActive }).eq('org_id', currentOrgId).eq('id', id);
    if (error) {
      console.error('togglePolicy failed:', error.message);
      setPolicies(prev => prev.map(p => p.id === id ? { ...p, active: policy.active } : p)); // rollback
    }
  };

  const addPolicy = async (name: string, description: string, type: string, action: 'block' | 'flag') => {
    const newPolicy: Policy = {
      id: 'pol-' + Math.random().toString(36).substring(2, 7),
      name, description, type, active: true, action
    };
    setPolicies(prev => [...prev, newPolicy]);
    const { error } = await supabase.from('policies').insert({ ...newPolicy, org_id: currentOrgId });
    if (error) {
      console.error('addPolicy failed:', error.message);
      setPolicies(prev => prev.filter(p => p.id !== newPolicy.id)); // rollback
    }
  };

  const deleteUser = async (id: string) => {
    const prev = users;
    setUsers(prev => prev.filter(u => u.id !== id));
    const { error } = await supabase.from('users').delete().eq('org_id', currentOrgId).eq('id', id);
    if (error) {
      console.error('deleteUser failed:', error.message);
      setUsers(prev); // rollback
      return { success: false, error: error.message };
    }
    return { success: true };
  };

  const updateUserRole = async (id: string, role: string) => {
    const prev = users.find(u => u.id === id);
    setUsers(prev => prev.map(u => u.id === id ? { ...u, role } : u));
    const { error } = await supabase.from('users').update({ role }).eq('org_id', currentOrgId).eq('id', id);
    if (error) {
      console.error('updateUserRole failed:', error.message);
      if (prev) setUsers(us => us.map(u => u.id === id ? prev : u));
    }
  };

  const activateUser = async (id: string) => {
    const prev = users.find(u => u.id === id);
    setUsers(prev => prev.map(u => u.id === id ? { ...u, status: 'Active' as const } : u));
    const { error } = await supabase.from('users').update({ status: 'Active' }).eq('org_id', currentOrgId).eq('id', id);
    if (error) {
      console.error('activateUser failed:', error.message);
      if (prev) setUsers(us => us.map(u => u.id === id ? prev : u));
    }
  };

  // ─── Virtual API Keys Operations ──────────────────────────────────────────

  const generateVirtualKey = async (team: string, name: string) => {
    // Keys are generated and hashed in the database; the raw key is returned
    // once here and is never stored by Peek or the browser.
    const { data, error: rpcErr } = await supabase.rpc('create_virtual_key', {
      p_org_id: currentOrgId,
      p_team: team,
      p_name: name,
    });
    if (rpcErr || !data) {
      console.error('generateVirtualKey failed:', rpcErr?.message);
      return { success: false, error: rpcErr?.message || 'Could not create key' };
    }
    const created = data as { id: string; key: string; key_prefix: string; team: string; name: string; created_at: string };
    const newKey: VirtualKey = {
      id: created.id,
      org_id: currentOrgId,
      team: created.team,
      name: created.name,
      key_prefix: created.key_prefix,
      key_hash: '',
      active: true,
      created_at: created.created_at,
    };
    setApiKeys(prev => [newKey, ...prev]);
    return { success: true, rawKey: created.key };
  };

  const revokeVirtualKey = async (id: string) => {
    const prev = apiKeys;
    setApiKeys(prevKeys => prevKeys.map(k => k.id === id ? { ...k, active: false } : k));
    const { error } = await supabase.from('api_keys').update({ active: false }).eq('org_id', currentOrgId).eq('id', id);
    if (error) {
      console.error('revokeVirtualKey failed:', error.message);
      setApiKeys(prev);
    }
  };

  const refreshUsers = async () => {
    if (!isCurrentOrgMember) return;
    const { data, error: usersErr } = await supabase.from('users').select('*').eq('org_id', currentOrgId);
    if (usersErr) {
      console.warn('refreshUsers failed:', usersErr.message);
      return;
    }
    setUsers((data ?? []) as User[]);
  };

  const sendPasswordResetEmail = async (email: string): Promise<{ success: boolean; error?: string }> => {
    const { error } = await supabase.auth.resetPasswordForEmail(email, {
      redirectTo: window.location.origin + '/'
    });
    if (error) {
      return { success: false, error: error.message };
    }
    return { success: true };
  };

  return (
    <StateContext.Provider value={{
      organizations, currentOrganization, switchOrganization, createOrganization,
      sendPasswordResetEmail,
      requests, policies, budgets, users, apiKeys, loading, error, currentUserRole, currentMemberRole,
      updateBudgetLimit, togglePolicy, addPolicy,
      refreshUsers, deleteUser, updateUserRole, activateUser,
      generateVirtualKey, revokeVirtualKey,
      authSession, signOut, updatePassword
    }}>
      {children}
    </StateContext.Provider>
  );
};

export const useAppState = () => {
  const context = useContext(StateContext);
  if (!context) throw new Error('useAppState must be used within a StateProvider');
  return context;
};
