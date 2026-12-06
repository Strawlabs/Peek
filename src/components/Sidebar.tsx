import React, { useState } from 'react';
import { Check, ChevronDown, ChevronsUpDown, Eye } from 'lucide-react';
import { useAppState } from '../context/StateContext';
import { getNavGroups } from '../lib/navigation';

interface SidebarProps {
  currentScreen: string;
  setScreen: (screen: string) => void;
  mobileOpen: boolean;
  setMobileOpen: (open: boolean) => void;
}

const ROLE_LABEL: Record<string, string> = { 'Super Admin': 'Admin', 'Governance Manager': 'Governance', Viewer: 'Viewer' };

export const Sidebar: React.FC<SidebarProps> = ({ currentScreen, setScreen, mobileOpen, setMobileOpen }) => {
  const { currentUserRole, currentMemberRole, currentOrganization, organizations, switchOrganization } = useAppState();
  const [orgMenuOpen, setOrgMenuOpen] = useState(false);
  const groups = getNavGroups(currentUserRole, currentMemberRole);
  const [openGroups, setOpenGroups] = useState<Record<string, boolean>>({});

  const navigate = (id: string) => {
    setScreen(id);
    setMobileOpen(false);
  };

  // Arrow keys move between nav items; Tab still works as usual.
  const onKeyDown = (e: React.KeyboardEvent<HTMLElement>) => {
    if (e.key === 'Escape') { setMobileOpen(false); return; }
    if (e.key !== 'ArrowDown' && e.key !== 'ArrowUp') return;
    const items = Array.from(e.currentTarget.querySelectorAll<HTMLButtonElement>('button[data-nav-item]'));
    const i = items.indexOf(document.activeElement as HTMLButtonElement);
    if (i === -1) return;
    e.preventDefault();
    items[(i + (e.key === 'ArrowDown' ? 1 : -1) + items.length) % items.length]?.focus();
  };

  return (
    <>
      {mobileOpen && (
        <div className="fixed inset-0 z-30 bg-black/50 lg:hidden" onClick={() => setMobileOpen(false)} aria-hidden />
      )}

      <aside
        className={`fixed inset-y-0 left-0 z-40 flex w-60 flex-col border-r border-outline-variant bg-surface-container-low
          transition-transform duration-200 ${mobileOpen ? 'translate-x-0' : '-translate-x-full'} lg:translate-x-0`}
        aria-label="Sidebar"
      >
        <div className="flex h-14 shrink-0 items-center gap-2.5 px-4">
          <button onClick={() => navigate('overview')} className="flex items-center gap-2.5 rounded-md" aria-label="Peek home">
            <span className="grid size-7 place-items-center rounded-lg bg-primary text-on-primary">
              <Eye aria-hidden className="size-4" strokeWidth={2.25} />
            </span>
            <span className="text-[0.9375rem] font-semibold tracking-tight text-on-surface">Peek</span>
          </button>
        </div>

        <div className="relative mx-3 mb-2">
          <button
            onClick={() => setOrgMenuOpen((o) => !o)}
            aria-expanded={orgMenuOpen} aria-haspopup="listbox" aria-label={`Workspace: ${currentOrganization.name}. Switch workspace`}
            className="flex w-full items-center justify-between gap-2 rounded-lg border border-outline-variant bg-surface-container px-3 py-2 text-left hover:bg-surface-container-high"
          >
            <span className="min-w-0">
              <span className="block truncate text-label-md font-medium text-on-surface" title={currentOrganization.name}>{currentOrganization.name}</span>
              <span className="block text-label-sm text-on-surface-variant">{currentMemberRole ? `${currentMemberRole[0].toUpperCase()}${currentMemberRole.slice(1)}` : 'Member'} · {ROLE_LABEL[currentUserRole] ?? currentUserRole}</span>
            </span>
            <ChevronsUpDown aria-hidden className="size-4 shrink-0 text-outline" />
          </button>
          {orgMenuOpen && (
            <ul
              role="listbox" aria-label="Workspaces"
              onKeyDown={(e) => { if (e.key === 'Escape') setOrgMenuOpen(false); }}
              className="absolute inset-x-0 top-full z-50 mt-1 max-h-72 overflow-y-auto rounded-lg bg-surface-container-lowest p-1 shadow-[var(--shadow-overlay)]"
            >
              {organizations.map((o) => (
                <li key={o.id} role="option" aria-selected={o.id === currentOrganization.id}>
                  <button
                    onClick={() => { switchOrganization(o.id); setOrgMenuOpen(false); }}
                    className="flex w-full items-center justify-between gap-2 rounded-md px-2.5 py-2 text-left text-label-md text-on-surface hover:bg-surface-container-high"
                  >
                    <span className="truncate">{o.name}</span>
                    {o.id === currentOrganization.id && <Check aria-hidden className="size-4 shrink-0 text-primary" />}
                  </button>
                </li>
              ))}
            </ul>
          )}
        </div>

        <nav aria-label="Main" onKeyDown={onKeyDown} className="custom-scrollbar flex-1 min-h-0 overflow-y-auto px-3 pb-4">
          {groups.map((group) => {
            const containsCurrent = group.items.some((i) => i.id === currentScreen);
            const open = !group.collapsible || containsCurrent || !!openGroups[group.id];
            const headingId = `nav-group-${group.id}`;
            return (
              <div key={group.id} role="group" aria-labelledby={group.label ? headingId : undefined} className="mt-4 first:mt-1">
                {group.label && (group.collapsible ? (
                  <button
                    id={headingId}
                    onClick={() => setOpenGroups((s) => ({ ...s, [group.id]: !open }))}
                    aria-expanded={open}
                    className="mb-1 flex w-full items-center justify-between rounded-md px-2 py-1 text-label-sm font-medium text-outline hover:text-on-surface-variant"
                  >
                    {group.label}
                    <ChevronDown aria-hidden className={`size-3.5 transition-transform ${open ? '' : '-rotate-90'}`} />
                  </button>
                ) : (
                  <div id={headingId} className="mb-1 px-2 py-1 text-label-sm font-medium text-outline">{group.label}</div>
                ))}
                {open && (
                  <ul className="space-y-0.5">
                    {group.items.map((item) => {
                      const active = currentScreen === item.id;
                      const Icon = item.icon;
                      return (
                        <li key={item.id}>
                          <button
                            data-nav-item
                            onClick={() => navigate(item.id)}
                            aria-current={active ? 'page' : undefined}
                            className={`group flex h-8 w-full items-center gap-2.5 rounded-md px-2 text-left text-label-md transition-colors ${
                              active
                                ? 'bg-secondary-container font-medium text-on-secondary-container'
                                : 'text-on-surface-variant hover:bg-surface-container-high hover:text-on-surface'
                            }`}
                          >
                            <Icon aria-hidden strokeWidth={1.75} className={`size-4 shrink-0 ${active ? 'text-primary' : 'text-outline group-hover:text-on-surface-variant'}`} />
                            <span className="truncate">{item.name}</span>
                          </button>
                        </li>
                      );
                    })}
                  </ul>
                )}
              </div>
            );
          })}
        </nav>

        <div className="shrink-0 border-t border-outline-variant px-5 py-3">
          <div className="flex items-center gap-2 text-label-sm text-on-surface-variant">
            <span aria-hidden className="size-1.5 rounded-full bg-positive" />
            Data residency · US-East (Virginia)
          </div>
        </div>
      </aside>
    </>
  );
};
