import React from 'react';
import { useAppState } from '../context/StateContext';
import { canAdminister } from '../lib/security';

interface SidebarProps {
  currentScreen: string;
  setScreen: (screen: string) => void;
  mobileOpen: boolean;
  setMobileOpen: (open: boolean) => void;
}

export const Sidebar: React.FC<SidebarProps> = ({ currentScreen, setScreen, mobileOpen, setMobileOpen }) => {
  const { currentUserRole, currentMemberRole, currentOrganization } = useAppState();

  const menuItems = [
    { id: 'overview', name: 'Executive Overview', icon: 'dashboard' },
    { id: 'spend', name: 'AI Spend Analytics', icon: 'payments' },
    { id: 'governance', name: 'Governance Center', icon: 'gavel' },
    { id: 'intelligence', name: 'Intelligence Center', icon: 'psychology' },
    { id: 'models', name: 'Connected Models', icon: 'inventory_2' },
    { id: 'tba', name: 'Token Benefit Analysis™', icon: 'generating_tokens' },
    { id: 'reports', name: 'Reports Center', icon: 'description' },
    { id: 'integrations', name: 'Integrations', icon: 'extension' },
  ].filter(item => {
    if (currentUserRole === 'Viewer' && item.id === 'integrations') return false;
    return true;
  });

  // S3 file-first pilot: uploads and provider connections are owner/admin only; the report is for every member.
  const adminOnlyPilot = new Set(['pilot-import', 'anthropic-connect']);
  const pilotItems = [
    { id: 'pilot-import', name: 'Pilot Import', icon: 'upload_file' },
    { id: 'anthropic-connect', name: 'Connect Anthropic', icon: 'hub' },
    { id: 'pilot-report', name: 'Pilot Report', icon: 'fact_check' },
  ].filter(item => !adminOnlyPilot.has(item.id) || canAdminister(currentMemberRole));

  const adminItems = [
    { id: 'sandbox', name: 'Proxy Playground', icon: 'terminal', highlight: true },
    { id: 'users', name: 'Users & Permissions', icon: 'group' },
    { id: 'orgs', name: 'Organizations', icon: 'domain' },
    { id: 'settings', name: 'Organization Settings', icon: 'settings' },
  ].filter(item => {
    if (currentUserRole === 'Viewer' && (item.id === 'users' || item.id === 'orgs')) return false;
    return true;
  });

  const navigate = (id: string) => {
    setScreen(id);
    setMobileOpen(false);
  };

  return (
    <>
      {/* Mobile backdrop */}
      {mobileOpen && (
        <div
          className="fixed inset-0 z-30 bg-black/60 lg:hidden"
          onClick={() => setMobileOpen(false)}
        />
      )}

      <aside
        className={`
          fixed left-0 top-0 h-full w-64 pt-16 pb-6 px-4 flex flex-col justify-between
          bg-surface-container-low border-r border-outline-variant z-40
          transition-transform duration-300
          ${mobileOpen ? 'translate-x-0' : '-translate-x-full'}
          lg:translate-x-0
        `}
      >
        <div className="flex flex-col gap-1 overflow-y-auto custom-scrollbar flex-1 min-h-0 pt-4">
          <div className="mb-4 px-2">
            <div className="flex items-center justify-between">
              <h2 className="font-headline-sm text-headline-sm font-black text-on-surface">Peek Enterprise</h2>
              <span className={`px-2 py-0.5 rounded text-[9px] uppercase font-extrabold border ${
                currentUserRole === 'Super Admin' 
                  ? 'bg-primary/20 text-primary border-primary/40'
                  : currentUserRole === 'Governance Manager'
                  ? 'bg-amber-950/50 text-amber-400 border-amber-800/40'
                  : 'bg-surface-container text-outline border-outline-variant'
              }`}>
                {currentUserRole}
              </span>
            </div>
            <p className="font-body-sm text-body-sm text-on-surface-variant opacity-80 truncate mt-0.5 flex items-center gap-1 font-mono">
              <span className="material-symbols-outlined text-[12px] text-primary">corporate_fare</span>
              <span>{currentOrganization.name}</span>
            </p>
          </div>

          {menuItems.map((item) => (
            <button
              key={item.id}
              onClick={() => navigate(item.id)}
              className={`flex items-center gap-3 px-3 py-2.5 rounded-lg cursor-pointer transition-all active:scale-95 duration-100 text-left w-full ${
                currentScreen === item.id
                  ? 'bg-secondary-container text-on-secondary-container font-bold'
                  : 'text-on-surface-variant hover:bg-surface-variant'
              }`}
            >
              <span className="material-symbols-outlined flex-shrink-0">{item.icon}</span>
              <span className="font-label-md text-label-md truncate">{item.name}</span>
            </button>
          ))}

          <div className="h-px bg-outline-variant/30 my-3 mx-2" />
          <span className="text-[10px] uppercase font-bold tracking-wider text-outline px-3 mb-1 block">Pilot</span>

          {pilotItems.map((item) => (
            <button
              key={item.id}
              onClick={() => navigate(item.id)}
              className={`flex items-center gap-3 px-3 py-2.5 rounded-lg cursor-pointer transition-all active:scale-95 duration-100 text-left w-full ${
                currentScreen === item.id
                  ? 'bg-secondary-container text-on-secondary-container font-bold'
                  : 'text-on-surface-variant hover:bg-surface-variant'
              }`}
            >
              <span className="material-symbols-outlined flex-shrink-0">{item.icon}</span>
              <span className="font-label-md text-label-md truncate">{item.name}</span>
            </button>
          ))}

          <div className="h-px bg-outline-variant/30 my-3 mx-2" />
          <span className="text-[10px] uppercase font-bold tracking-wider text-outline px-3 mb-1 block">Simulation & Admin</span>

          {adminItems.map((item) => (
            <button
              key={item.id}
              onClick={() => navigate(item.id)}
              className={`flex items-center gap-3 px-3 py-2.5 rounded-lg cursor-pointer transition-all active:scale-95 duration-100 text-left w-full ${
                currentScreen === item.id
                  ? 'bg-secondary-container text-on-secondary-container font-bold border border-primary/20'
                  : item.highlight
                  ? 'border border-dashed border-primary/20 bg-primary/5 hover:bg-primary/10 text-primary font-bold'
                  : 'text-on-surface-variant hover:bg-surface-variant'
              }`}
            >
              <span className={`material-symbols-outlined flex-shrink-0 ${item.highlight && currentScreen !== item.id ? 'text-primary' : ''}`}>
                {item.icon}
              </span>
              <span className={`font-label-md text-label-md truncate ${item.highlight && currentScreen !== item.id ? 'text-primary' : ''}`}>
                {item.name}
              </span>
            </button>
          ))}
        </div>

        <div className="px-2 pt-4 border-t border-outline-variant/20 flex-shrink-0">
          <div className="bg-surface-container p-3 rounded-lg flex items-center justify-between">
            <div>
              <div className="text-[11px] text-outline font-bold">DATA RESIDENCY</div>
              <div className="text-xs text-primary font-medium">US-East (Virginia)</div>
            </div>
            <div className="w-2.5 h-2.5 rounded-full bg-emerald-500 animate-pulse flex-shrink-0" />
          </div>
        </div>
      </aside>
    </>
  );
};
