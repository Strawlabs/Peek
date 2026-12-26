import { useState, useEffect, useMemo, useCallback } from 'react';
import { Moon, Sun, LogOut, RefreshCw, CloudOff } from 'lucide-react';
import { StateProvider } from './context/StateContext';
import { Header } from './components/Header';
import { Sidebar } from './components/Sidebar';
import { OverviewScreen } from './components/OverviewScreen';
import { SpendAnalyticsScreen } from './components/SpendAnalyticsScreen';
import { GovernanceCenterScreen } from './components/GovernanceCenterScreen';
import { SavingsScreen } from './components/SavingsScreen';
import { UsersScreen } from './components/UsersScreen';
import { ReportsScreen } from './components/ReportsScreen';
import { GatewayKeysScreen } from './components/GatewayKeysScreen';
import { OrganizationManagementScreen } from './components/OrganizationManagementScreen';
import { LoginScreen } from './components/LoginScreen';
import { PilotImportScreen } from './components/PilotImportScreen';
import { BindingsScreen } from './components/BindingsScreen';
import { ReconciliationScreen } from './components/ReconciliationScreen';
import { FinopsReportScreen } from './components/FinopsReportScreen';
import { AnthropicConnectScreen } from './components/AnthropicConnectScreen';
import { PilotReportScreen } from './components/PilotReportScreen';
import { SpendViewScreen } from './components/SpendViewScreen';
import { OnboardingScreen } from './components/OnboardingScreen';
import { LoadingRows } from './components/ui';
import { useSetupProgress } from './lib/useSetupProgress';
import { landingScreen } from './lib/onboarding';
import { canAdminister } from './lib/security';
import { CommandPalette, type PaletteAction } from './components/CommandPalette';
import { getNavGroups } from './lib/navigation';
import { GATEWAY_SCREENS, GATEWAY_SCREENS_ENABLED } from './lib/features';
import { useTheme } from './lib/theme';

import { useAppState } from './context/StateContext';
import { openingHash, supabase } from './lib/supabase';
import { snapshotIdFromSearch } from './lib/finopsReport';
import { SetPasswordDialog } from './components/SetPasswordDialog';
import { authErrorText, emailLinkFromHash, passwordReason, type PasswordReason } from './lib/signIn';

// An email link works once, so it is read once per page load.
let openingLink = emailLinkFromHash(openingHash);

function AppShell() {
  const { loading, error, authSession, currentUserRole, currentMemberRole, currentOrganization, signOut } = useAppState();
  const orgId = currentOrganization.id;
  // The screen, per signed-in user and org. On the first load of an org (or a
  // new sign-in) it is chosen from the workspace's state: no usage yet opens
  // onboarding. After that only the user changes it. Until the choice is made
  // the main area waits, so a new workspace never flashes the Overview first.
  // ?report=<id> (an emailed or copied link to a saved FinOps report) comes
  // first, once: it has to survive signing in and the wait for the choice.
  const navKey = `${authSession?.id ?? ''}:${orgId}`;
  const [nav, setNav] = useState<{ key: string; screen: string } | null>(null);
  const [reportLinked, setReportLinked] = useState(() => snapshotIdFromSearch(window.location.search) !== null);
  const setup = useSetupProgress(authSession ? orgId : '');
  const usageLoaded = setup.steps.find((s) => s.id === 'usage')?.done ?? false;
  if (authSession && orgId && !setup.loading && nav?.key !== navKey) {
    setNav({ key: navKey, screen: landingScreen(usageLoaded, reportLinked) });
    setReportLinked(false);
  }
  const landing = !!authSession && !!orgId && nav?.key !== navKey;
  const currentScreen = nav && !landing ? nav.screen : reportLinked ? 'finops-report' : 'overview';
  const setScreen = useCallback((screen: string) => setNav({ key: navKey, screen }), [navKey]);
  const [paletteOpen, setPaletteOpen] = useState(false);
  const [mobileNavOpen, setMobileNavOpen] = useState(false);
  const [askPassword, setAskPassword] = useState<PasswordReason | null>(null);
  const [linkNotice, setLinkNotice] = useState<string | null>(null);
  const { theme, toggle: toggleTheme } = useTheme();
  const navGroups = useMemo(() => getNavGroups(currentUserRole, currentMemberRole), [currentUserRole, currentMemberRole]);
  const paletteActions = useMemo<PaletteAction[]>(() => [
    { id: 'theme', name: theme === 'dark' ? 'Switch to light theme' : 'Switch to dark theme', icon: theme === 'dark' ? Sun : Moon, keywords: 'theme dark light appearance', run: toggleTheme },
    { id: 'signout', name: 'Sign out', icon: LogOut, keywords: 'logout', run: () => { void signOut(); } },
  ], [theme, toggleTheme, signOut]);

  // Leaving the report drops ?report= from the address (the report screen keeps it in step while open).
  useEffect(() => {
    if (currentScreen === 'finops-report') return;
    const url = new URL(window.location.href);
    if (!url.searchParams.has('report')) return;
    url.searchParams.delete('report');
    window.history.replaceState(window.history.state, '', url.pathname + url.search + url.hash);
  }, [currentScreen]);

  // Each screen starts at the top.
  useEffect(() => {
    document.getElementById('main')?.scrollTo({ top: 0 });
  }, [currentScreen]);

  // ⌘K / Ctrl+K opens the command palette.
  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === 'k') {
        e.preventDefault();
        setPaletteOpen((o) => !o);
      }
    };
    window.addEventListener('keydown', onKey);
    return () => window.removeEventListener('keydown', onKey);
  }, []);

  // Links from emails: an invitation, a password reset or a new account's confirmation.
  useEffect(() => {
    const link = openingLink;
    if (!link) return;
    openingLink = null;
    void (async () => {
      let code = link.kind === 'error' ? link.code : null;
      if (link.kind === 'verify') {
        const { error } = await supabase.auth.verifyOtp({ token_hash: link.tokenHash, type: link.type });
        if (error) code = error.code ?? 'otp_expired';
      } else if (link.kind === 'signed-in') {
        await supabase.auth.getSession(); // the client reads the session from the address first
      }
      window.history.replaceState(null, '', window.location.pathname + window.location.search);
      if (code) setLinkNotice(authErrorText({ code }));
      else if (link.kind !== 'error') setAskPassword(passwordReason(link.type));
    })();
  }, []);

  if (loading) {
    return (
      <div className="min-h-screen bg-background flex flex-col items-center justify-center gap-4">
        <div role="status" aria-label="Loading" className="w-8 h-8 border-2 border-primary border-t-transparent rounded-full animate-spin" />
        <p className="text-body-md text-on-surface-variant">Loading your workspace…</p>
      </div>
    );
  }

  if (error) {
    return (
      <div className="min-h-screen bg-background flex flex-col items-center justify-center gap-6 p-8">
        <CloudOff aria-hidden className="size-10 text-negative" strokeWidth={1.5} />
        <div className="text-center max-w-md">
          <h1 className="font-headline-lg text-headline-lg text-on-surface mb-2">Unable to Connect to Supabase</h1>
          <p className="text-body-md text-on-surface-variant mb-4">The application could not reach its data backend. Verify your environment variables and Supabase project status.</p>
          <code className="block bg-surface-container border border-outline-variant rounded-lg px-4 py-3 text-xs text-negative font-mono text-left break-all mb-6">
            {error}
          </code>
          <button
            onClick={() => window.location.reload()}
            className="flex items-center gap-2 mx-auto bg-primary text-on-primary h-9 px-4 rounded-lg text-label-md font-medium hover:bg-primary/90 transition-colors"
          >
            <RefreshCw aria-hidden className="size-4" />
            Retry Connection
          </button>
        </div>
      </div>
    );
  }

  const renderScreen = () => {
    if (!GATEWAY_SCREENS_ENABLED && GATEWAY_SCREENS.includes(currentScreen)) return <OverviewScreen setScreen={setScreen} />;
    // Role-based Route Protection
    if (currentUserRole === 'Viewer' && (currentScreen === 'integrations' || currentScreen === 'users' || currentScreen === 'orgs')) {
      return <OverviewScreen setScreen={setScreen} />;
    }
    if ((currentScreen === 'pilot-import' || currentScreen === 'anthropic-connect' || currentScreen === 'bindings' || currentScreen === 'reconciliation') && !canAdminister(currentMemberRole)) {
      return <OverviewScreen setScreen={setScreen} />;
    }

    if (landing) return <LoadingRows rows={4} label="Loading your workspace" />;

    switch (currentScreen) {
      case 'onboarding': return <OnboardingScreen setScreen={setScreen} />;
      case 'overview': return <OverviewScreen setScreen={setScreen} />;
      case 'spend': return <SpendAnalyticsScreen />;
      case 'governance': return <GovernanceCenterScreen />;
      case 'intelligence': return <SavingsScreen setScreen={setScreen} />;
      case 'reports': return <ReportsScreen setScreen={setScreen} />;
      case 'pilot-import': return <PilotImportScreen setScreen={setScreen} />;
      case 'anthropic-connect': return <AnthropicConnectScreen setScreen={setScreen} />;
      case 'bindings': return <BindingsScreen />;
      case 'reconciliation': return <ReconciliationScreen setScreen={setScreen} />;
      case 'pilot-report': return <PilotReportScreen setScreen={setScreen} />;
      case 'finops-report': return <FinopsReportScreen setScreen={setScreen} />;
      case 'spend-view': return <SpendViewScreen setScreen={setScreen} />;
      case 'integrations': return <GatewayKeysScreen />;
      case 'users': return <UsersScreen />;
      case 'orgs': return <OrganizationManagementScreen />;
      default: return <OverviewScreen setScreen={setScreen} />;
    }
  };

  if (!authSession) {
    return (
      <LoginScreen key={linkNotice ?? ''} notice={linkNotice} onWeakPassword={() => setAskPassword('weak')} />
    );
  }

  return (
    <div className="flex flex-col h-screen overflow-hidden bg-background">
      <Header
        onMenuToggle={() => setMobileNavOpen((o) => !o)}
        onOpenPalette={() => setPaletteOpen(true)}
        theme={theme}
        onToggleTheme={toggleTheme}
      />

      <Sidebar
        currentScreen={currentScreen}
        setScreen={setScreen}
        mobileOpen={mobileNavOpen}
        setMobileOpen={setMobileNavOpen}
      />

      {/* Main content — shifts right of sidebar only on lg+; scrolls independently */}
      <main id="main" className="lg:ml-60 pt-14 flex-1 overflow-y-auto">
        <div className="px-4 py-6 md:px-8 md:py-8 max-w-[1280px] mx-auto pb-16">
          {renderScreen()}
        </div>
      </main>

      <CommandPalette
        open={paletteOpen}
        onClose={() => setPaletteOpen(false)}
        groups={navGroups}
        setScreen={setScreen}
        actions={paletteActions}
      />

      {askPassword && <SetPasswordDialog reason={askPassword} onDone={() => setAskPassword(null)} />}
    </div>
  );
}

function App() {
  return (
    <StateProvider>
      <AppShell />
    </StateProvider>
  );
}

export default App;
