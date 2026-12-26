import type { LucideIcon } from 'lucide-react';
import {
  LayoutDashboard, Rocket, FileCheck2, Gauge, Upload, Plug, Link2, ChartColumn, Coins, PiggyBank, FileText,
  ShieldCheck, Scale, FileBarChart2, Boxes, Puzzle, SquareTerminal, Users, Building2, Settings,
} from 'lucide-react';
import { canAdminister, type MemberRole } from './security';

// One navigation model for the sidebar and the command palette, so both apply
// the same role guards. Screen ids are the ones App.tsx routes on.

export interface NavItem { id: string; name: string; icon: LucideIcon; keywords?: string }
export interface NavGroup { id: string; label: string | null; items: NavItem[]; collapsible?: boolean }

export function getNavGroups(userRole: string, memberRole: MemberRole | null | undefined): NavGroup[] {
  const isViewer = userRole === 'Viewer';
  // Uploads and provider connections are owner/admin only; spend verification is for every member.
  const dataAdmin = canAdminister(memberRole);

  const groups: NavGroup[] = [
    {
      id: 'home', label: null, items: [
        { id: 'overview', name: 'Overview', icon: LayoutDashboard, keywords: 'executive home dashboard' },
        { id: 'onboarding', name: 'Get started', icon: Rocket, keywords: 'onboarding setup checklist connect first steps' },
      ],
    },
    // Customer-facing names: the screen ids keep their original 'pilot-*' names.
    ...(dataAdmin ? [{
      id: 'data', label: 'Data sources', items: [
        { id: 'pilot-import', name: 'Upload files', icon: Upload, keywords: 'import upload invoices seats csv xlsx exports pilot' },
        { id: 'anthropic-connect', name: 'Anthropic', icon: Plug, keywords: 'connect claude console enterprise api key sync usage' },
        { id: 'bindings', name: 'Key ownership', icon: Link2, keywords: 'bindings bind keys workspaces applications owners attribution attest' },
        { id: 'reconciliation', name: 'Invoices and contract', icon: Scale, keywords: 'reconcile reconciliation invoice adjustments credits tax variance contract order form seats discount commitment' },
      ],
    }] : []),
    {
      id: 'verify', label: 'Verify', items: [
        { id: 'spend-view', name: 'Spend overview', icon: Gauge, keywords: 'provisional estimated early spend month to date seats price variance' },
        { id: 'pilot-report', name: 'Spend verification', icon: FileCheck2, keywords: 'reconciliation invoices report roi cost per outcome pilot' },
        { id: 'finops-report', name: 'AI FinOps report', icon: FileBarChart2, keywords: 'finops report coverage explained spend trends run rate model mix next steps' },
      ],
    },
    {
      id: 'analyze', label: 'Analyze', items: [
        { id: 'spend', name: 'Spend analytics', icon: ChartColumn, keywords: 'ai spend cost' },
        { id: 'tba', name: 'Token benefit', icon: Coins, keywords: 'token benefit analysis roi' },
        { id: 'intelligence', name: 'Savings', icon: PiggyBank, keywords: 'savings optimization recommendations batch caching cheaper model unowned intelligence' },
        { id: 'reports', name: 'Reports', icon: FileText, keywords: 'reports center export email' },
      ],
    },
    {
      id: 'govern', label: 'Govern', items: [
        { id: 'governance', name: 'Governance', icon: ShieldCheck, keywords: 'policies audit budgets' },
        { id: 'models', name: 'Connected models', icon: Boxes, keywords: 'inventory providers' },
        ...(isViewer ? [] : [{ id: 'integrations', name: 'Integrations', icon: Puzzle, keywords: 'slack keys virtual' }]),
      ],
    },
    {
      id: 'admin', label: 'Admin', collapsible: true, items: [
        { id: 'sandbox', name: 'Proxy playground', icon: SquareTerminal, keywords: 'simulation gateway test' },
        ...(isViewer ? [] : [
          { id: 'users', name: 'Users & roles', icon: Users, keywords: 'permissions invite' },
          { id: 'orgs', name: 'Organizations', icon: Building2, keywords: 'tenants' },
        ]),
        { id: 'settings', name: 'Settings', icon: Settings, keywords: 'organization account' },
      ],
    },
  ];
  return groups.filter((g) => g.items.length > 0);
}

export function findNavItem(groups: NavGroup[], id: string): { group: NavGroup; item: NavItem } | null {
  for (const group of groups) {
    const item = group.items.find((i) => i.id === id);
    if (item) return { group, item };
  }
  return null;
}
