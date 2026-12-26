import { useEffect, useState } from 'react';
import { supabase } from './supabase';

// Setup progress for a workspace, derived from what is already loaded: the same
// raw_manifest and report_snapshot rows the upload and verification pages read.

export interface SetupStep {
  id: 'invoices' | 'seats' | 'usage' | 'verify';
  label: string;
  hint: string;
  screen: string;
  done: boolean;
  optional?: boolean;
}

const USAGE_KINDS = ['claude_team_spend_csv', 'chatgpt_workspace_users_csv', 'anthropic_analytics_api'];

export interface InvoicePeriod { start: string; end: string }

export function useSetupProgress(orgId: string, refreshKey: unknown = 0) {
  const [state, setState] = useState<{ orgId: string; kinds: Set<string>; verified: boolean; invoicePeriod: InvoicePeriod | null } | null>(null);

  useEffect(() => {
    let live = true;
    if (orgId) {
      void Promise.all([
        supabase.from('raw_manifest').select('source_kind, period_start, period_end, received_at')
          .eq('org_id', orgId).eq('status', 'loaded').order('received_at', { ascending: false }).limit(200),
        supabase.from('report_snapshot').select('id').eq('org_id', orgId).eq('kind', 'pilot').limit(1),
      ]).then(([m, r]) => {
        if (!live) return;
        const rows = (m.data ?? []) as { source_kind: string; period_start: string | null; period_end: string | null }[];
        const inv = rows.find((x) => x.source_kind === 'generic_invoice_csv' && x.period_start && x.period_end);
        setState({
          orgId,
          kinds: new Set(rows.map((x) => x.source_kind)),
          verified: (r.data ?? []).length > 0,
          invoicePeriod: inv ? { start: inv.period_start!, end: inv.period_end! } : null,
        });
      });
    }
    return () => { live = false; };
  }, [orgId, refreshKey]);

  const current = state && state.orgId === orgId ? state : null;
  const steps: SetupStep[] = [
    // Day one first: usage gives an early (provisional) view; the invoice then
    // replaces it and is the authority for money. Seats matter only to customers
    // who pay for subscriptions, so they never block the next step.
    { id: 'usage', label: 'Add usage', hint: 'Sync Anthropic for provisional spend from day one', screen: 'anthropic-connect', done: USAGE_KINDS.some((k) => current?.kinds.has(k)) },
    { id: 'invoices', label: 'Upload invoices', hint: 'Replaces the early figures; the authority for money', screen: 'pilot-import', done: !!current?.kinds.has('generic_invoice_csv') },
    { id: 'seats', label: 'Add subscription seats', hint: 'Only if you pay per seat: splits the fee by team and person', screen: 'pilot-import', done: !!current?.kinds.has('seat_inventory_csv'), optional: true },
    { id: 'verify', label: 'Verify spend', hint: 'Reconcile, attribute and measure cost per outcome', screen: 'pilot-report', done: !!current?.verified },
  ];
  return {
    loading: !current,
    steps,
    next: steps.find((s) => !s.done && !s.optional) ?? null,
    doneCount: steps.filter((s) => s.done && !s.optional).length,
    invoicePeriod: current?.invoicePeriod ?? null,
  };
}
