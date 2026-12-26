import { useState, useEffect, useMemo, useCallback } from 'react';
import { Bot, Moon, Sun, LogOut, RefreshCw, CloudOff } from 'lucide-react';
import type { EmailOtpType } from '@supabase/supabase-js';
import { StateProvider } from './context/StateContext';
import { Header } from './components/Header';
import { Sidebar } from './components/Sidebar';
import { AskPeekDrawer } from './components/AskPeekDrawer';
import { OverviewScreen } from './components/OverviewScreen';
import { SpendAnalyticsScreen } from './components/SpendAnalyticsScreen';
import { GovernanceCenterScreen } from './components/GovernanceCenterScreen';
import { SavingsScreen } from './components/SavingsScreen';
import { TokenBenefitScreen } from './components/TokenBenefitScreen';
import { ProxyPlaygroundScreen } from './components/ProxyPlaygroundScreen';
import { UsersScreen } from './components/UsersScreen';
import { SettingsScreen } from './components/SettingsScreen';
import { ReportsScreen } from './components/ReportsScreen';
import { IntegrationsScreen } from './components/IntegrationsScreen';
import { ConnectedModelsInventoryScreen } from './components/ConnectedModelsInventoryScreen';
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
import { useTheme } from './lib/theme';

import { useAppState } from './context/StateContext';
import { supabase } from './lib/supabase';
import { snapshotIdFromSearch } from './lib/finopsReport';

function SetPasswordModal({ onClose }: { onClose: () => void }) {
  const { updatePassword, authSession } = useAppState();
  const [password, setPassword] = useState('');
  const [confirmPassword, setConfirmPassword] = useState('');
  const [submitting, setSubmitting] = useState(false);
  const [toast, setToast] = useState<{ message: string; success: boolean } | null>(null);

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    if (password.length < 6) {
      setToast({ message: 'Password must be at least 6 characters long.', success: false });
      return;
    }
    if (password !== confirmPassword) {
      setToast({ message: 'Passwords do not match.', success: false });
      return;
    }

    setSubmitting(true);
    setToast(null);

    const res = await updatePassword(password);
    setSubmitting(false);

    if (res.error) {
      setToast({ message: `❌ ${res.error}`, success: false });
    } else {
      setToast({ message: '🎉 Password set successfully! You are now fully activated.', success: true });
      setTimeout(() => {
        onClose();
      }, 2000);
    }
  };

  return (
    <div className="fixed inset-0 z-[100] flex items-center justify-center bg-background/80 backdrop-blur-md p-4">
      <form onSubmit={handleSubmit} className="glass-card rounded-2xl p-8 max-w-md w-full space-y-5 border border-primary/20 shadow-2xl relative">
        <div className="text-center space-y-2">
          <span className="material-symbols-outlined text-[48px] text-primary">lock_reset</span>
          <h3 className="font-headline-md text-headline-md text-on-surface">Set Your Password</h3>
          <p className="text-body-sm text-on-surface-variant">
            You successfully accepted the invitation for <strong>{authSession?.email}</strong>. Please set a secure password to finalize your account setup.
          </p>
        </div>

        {toast && (
          <div className={`p-3 rounded-lg text-xs font-medium ${toast.success ? 'bg-emerald-950/80 border border-emerald-700/50 text-emerald-300' : 'bg-rose-950/80 border border-rose-700/50 text-rose-300'
            }`}>
            {toast.message}
          </div>
        )}

        <div className="space-y-3">
          <div>
            <label className="block text-xs font-bold text-on-surface-variant uppercase mb-1">New Password</label>
            <input
              type="password"
              value={password}
              onChange={(e) => setPassword(e.target.value)}
              placeholder="Min 6 characters"
              required
              disabled={submitting}
              className="w-full bg-surface-container border border-outline-variant rounded-lg px-3 py-2 text-body-sm text-on-surface focus:outline-none focus:border-primary"
            />
          </div>
          <div>
            <label className="block text-xs font-bold text-on-surface-variant uppercase mb-1">Confirm Password</label>
            <input
              type="password"
              value={confirmPassword}
              onChange={(e) => setConfirmPassword(e.target.value)}
              placeholder="Repeat password"
              required
              disabled={submitting}
              className="w-full bg-surface-container border border-outline-variant rounded-lg px-3 py-2 text-body-sm text-on-surface focus:outline-none focus:border-primary"
            />
          </div>
        </div>

        <button
          type="submit"
          disabled={submitting}
          className="w-full py-3 bg-primary text-on-primary font-bold rounded-lg hover:opacity-90 disabled:opacity-50 transition-all text-sm flex items-center justify-center gap-2"
        >
          {submitting ? (
            <>
              <span className="w-4 h-4 border-2 border-on-primary border-t-transparent rounded-full animate-spin" />
              Saving…
            </>
          ) : (
            'Finalize Account'
          )}
        </button>
      </form>
    </div>
  );
}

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
  const [copilotOpen, setCopilotOpen] = useState(false);
  const [paletteOpen, setPaletteOpen] = useState(false);
  const [mobileNavOpen, setMobileNavOpen] = useState(false);
  const [showSetPassword, setShowSetPassword] = useState(false);
  const { theme, toggle: toggleTheme } = useTheme();
  const navGroups = useMemo(() => getNavGroups(currentUserRole, currentMemberRole), [currentUserRole, currentMemberRole]);
  const paletteActions = useMemo<PaletteAction[]>(() => [
    { id: 'ask', name: 'Ask Peek', icon: Bot, keywords: 'copilot chat assistant', run: () => setCopilotOpen(true) },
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

  // Detect invite redirect or direct token hash login on load
  useEffect(() => {
    const handleHashAuth = async () => {
      const hash = window.location.hash;
      if (!hash) return;

      const isStandardRedirect = hash.includes('type=invite') || hash.includes('type=recovery');
      const hasTokenHash = hash.includes('token_hash=');

      if (hasTokenHash) {
        // Parse token_hash and type from hash params (e.g. #token_hash=xxx&type=invite)
        const rawHash = hash.substring(1); // strip the leading '#'
        const params = new URLSearchParams(rawHash);
        const tokenHash = params.get('token_hash');
        const type = params.get('type') || 'invite';

        if (tokenHash) {
          console.log(`[Peek] Verifying direct login token...`);
          const { error } = await supabase.auth.verifyOtp({
            token_hash: tokenHash,
            type: type as EmailOtpType,
          });

          if (error) {
            console.error('[Peek] Direct verification failed:', error.message);
            alert(`Direct login link failed: ${error.message}`);
          } else {
            console.log('[Peek] Direct verification succeeded! Logging user in.');
            setShowSetPassword(true);
          }
        }
        // Clean URL hash
        window.history.replaceState(null, '', window.location.pathname + window.location.search);
      } else if (isStandardRedirect) {
        setShowSetPassword(true);
        // Clean URL hash so refreshing doesn't keep triggering modal
        window.history.replaceState(null, '', window.location.pathname + window.location.search);
      }
    };

    handleHashAuth();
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
      case 'models': return <ConnectedModelsInventoryScreen />;
      case 'tba': return <TokenBenefitScreen />;
      case 'reports': return <ReportsScreen />;
      case 'pilot-import': return <PilotImportScreen setScreen={setScreen} />;
      case 'anthropic-connect': return <AnthropicConnectScreen setScreen={setScreen} />;
      case 'bindings': return <BindingsScreen />;
      case 'reconciliation': return <ReconciliationScreen setScreen={setScreen} />;
      case 'pilot-report': return <PilotReportScreen setScreen={setScreen} />;
      case 'finops-report': return <FinopsReportScreen setScreen={setScreen} />;
      case 'spend-view': return <SpendViewScreen setScreen={setScreen} />;
      case 'integrations': return <IntegrationsScreen />;
      case 'sandbox': return <ProxyPlaygroundScreen />;
      case 'users': return <UsersScreen />;
      case 'orgs': return <OrganizationManagementScreen />;
      case 'settings': return <SettingsScreen />;
      default: return <OverviewScreen setScreen={setScreen} />;
    }
  };

  if (!authSession) {
    return (
      <>
        <LoginScreen />
        {showSetPassword && (
          <SetPasswordModal onClose={() => setShowSetPassword(false)} />
        )}
      </>
    );
  }

  return (
    <div className="flex flex-col h-screen overflow-hidden bg-background">
      <Header
        setScreen={setScreen}
        toggleCopilotDrawer={() => setCopilotOpen((o) => !o)}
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
        {/* Copilot drawer shifts content on large screens; on small it overlays */}
        <div
          className={`transition-all duration-300 ${copilotOpen ? 'lg:mr-[500px]' : ''}`}
        >
          <div className="px-4 py-6 md:px-8 md:py-8 max-w-[1280px] mx-auto pb-16">
            {renderScreen()}
          </div>
        </div>
      </main>

      <CommandPalette
        open={paletteOpen}
        onClose={() => setPaletteOpen(false)}
        groups={navGroups}
        setScreen={setScreen}
        actions={paletteActions}
      />

      {/* Copilot drawer */}
      <AskPeekDrawer isOpen={copilotOpen} onClose={() => setCopilotOpen(false)} />

      {/* Set Password Modal */}
      {showSetPassword && (
        <SetPasswordModal onClose={() => setShowSetPassword(false)} />
      )}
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
