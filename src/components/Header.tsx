import React, { useEffect, useRef, useState } from 'react';
import { Bell, Bot, LogOut, Menu, Moon, Search, Settings, Sun, X, BellOff } from 'lucide-react';
import { useAppState } from '../context/StateContext';
import type { Theme } from '../lib/theme';
import { btn } from './ui/styles';

interface HeaderProps {
  setScreen: (screen: string) => void;
  toggleCopilotDrawer: () => void;
  onMenuToggle: () => void;
  onOpenPalette: () => void;
  theme: Theme;
  onToggleTheme: () => void;
}

const isMac = typeof navigator !== 'undefined' && /Mac|iPhone|iPad/.test(navigator.platform);

export const Header: React.FC<HeaderProps> = ({
  setScreen,
  toggleCopilotDrawer,
  onMenuToggle,
  onOpenPalette,
  theme,
  onToggleTheme,
}) => {
  const { authSession, signOut, notifications, currentUserRole } = useAppState();
  const [showDropdown, setShowDropdown] = useState(false);
  const [showNotifications, setShowNotifications] = useState(false);
  const [readCount, setReadCount] = useState(0);
  const menusRef = useRef<HTMLDivElement>(null);

  const unreadCount = Math.max(0, notifications.length - readCount);
  const initials = (authSession?.email ?? '?').slice(0, 2).toUpperCase();

  // Close menus on outside click or Escape.
  useEffect(() => {
    if (!showDropdown && !showNotifications) return;
    const close = (e: Event) => {
      if (e instanceof KeyboardEvent ? e.key === 'Escape' : !menusRef.current?.contains(e.target as Node)) {
        setShowDropdown(false);
        setShowNotifications(false);
      }
    };
    document.addEventListener('mousedown', close);
    document.addEventListener('keydown', close);
    return () => {
      document.removeEventListener('mousedown', close);
      document.removeEventListener('keydown', close);
    };
  }, [showDropdown, showNotifications]);

  const openNotifications = () => {
    setShowNotifications(prev => {
      if (!prev) {
        // Mark all current notifications as read when opening
        setReadCount(notifications.length);
      }
      return !prev;
    });
    setShowDropdown(false);
  };

  return (
    <header className="fixed top-0 right-0 left-0 lg:left-60 z-50 flex h-14 items-center justify-between gap-3 border-b border-outline-variant bg-background/85 px-4 backdrop-blur-md md:px-6">
      <div className="flex min-w-0 flex-1 items-center gap-2">
        <button onClick={onMenuToggle} className={`${btn.icon} lg:hidden`} aria-label="Open navigation">
          <Menu aria-hidden className="size-5" />
        </button>

        <button
          onClick={onOpenPalette}
          className="hidden h-9 w-full max-w-sm items-center gap-2 rounded-lg border border-outline-variant bg-surface-container px-3 text-body-sm text-outline transition-colors hover:border-outline hover:text-on-surface-variant sm:flex"
          aria-label="Search or jump to (command palette)"
        >
          <Search aria-hidden className="size-4" />
          <span className="flex-1 text-left">Search or jump to…</span>
          <kbd className="rounded border border-outline-variant px-1.5 text-label-sm">{isMac ? '⌘K' : 'Ctrl K'}</kbd>
        </button>
        <button onClick={onOpenPalette} className={`${btn.icon} sm:hidden`} aria-label="Search or jump to">
          <Search aria-hidden className="size-5" />
        </button>
      </div>

      <div ref={menusRef} className="flex shrink-0 items-center gap-1">
        <button onClick={toggleCopilotDrawer} className={`${btn.secondary} mr-1 h-8 px-2.5 sm:px-3`} aria-label="Ask Peek">
          <Bot aria-hidden className="size-4 text-primary" />
          <span className="hidden sm:inline">Ask Peek</span>
        </button>

        <button onClick={onToggleTheme} className={btn.icon} aria-label={theme === 'dark' ? 'Switch to light theme' : 'Switch to dark theme'} title="Toggle theme">
          {theme === 'dark' ? <Sun aria-hidden className="size-[18px]" /> : <Moon aria-hidden className="size-[18px]" />}
        </button>

        <div className="relative">
          <button onClick={openNotifications} className={`${btn.icon} relative`} aria-label={`Notifications${unreadCount ? `, ${unreadCount} unread` : ''}`} aria-expanded={showNotifications}>
            <Bell aria-hidden className="size-[18px]" />
            {unreadCount > 0 && (
              <span className="absolute top-1 right-1 grid h-4 min-w-4 place-items-center rounded-full bg-negative px-1 text-[10px] font-semibold text-background">
                {unreadCount > 9 ? '9+' : unreadCount}
              </span>
            )}
          </button>

          {showNotifications && (
            <div className="absolute right-0 mt-2 max-h-96 w-80 overflow-y-auto rounded-xl bg-surface-container-lowest shadow-[var(--shadow-overlay)] z-50">
              <div className="sticky top-0 flex items-center justify-between border-b border-outline-variant bg-surface-container-lowest px-4 py-3">
                <h3 className="text-label-md font-semibold text-on-surface">Notifications</h3>
                <div className="flex items-center gap-2">
                  <span className="text-label-sm text-on-surface-variant">{notifications.length} total</span>
                  <button onClick={(e) => { e.stopPropagation(); setShowNotifications(false); }} className="rounded p-0.5 text-on-surface-variant hover:bg-surface-container-high" aria-label="Close notifications">
                    <X aria-hidden className="size-4" />
                  </button>
                </div>
              </div>
              <div className="space-y-0.5 p-2">
                {notifications.length === 0 ? (
                  <div className="flex flex-col items-center px-4 py-6 text-center text-body-sm text-on-surface-variant">
                    <BellOff aria-hidden className="mb-2 size-6 opacity-60" />
                    <p>You're all caught up.</p>
                  </div>
                ) : (
                  [...notifications].sort((a, b) => b.timestamp - a.timestamp).map((n, i) => (
                    <div key={i} className="rounded-lg p-3 transition-colors hover:bg-surface-container-high">
                      <div className="mb-1 flex items-start justify-between">
                        <h4 className="line-clamp-1 text-label-md font-medium text-on-surface">{n.title}</h4>
                        <span className="num ml-2 whitespace-nowrap text-label-sm text-on-surface-variant">
                          {new Date(n.timestamp).toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' })}
                        </span>
                      </div>
                      <p className="line-clamp-2 text-label-sm text-on-surface-variant">{n.body}</p>
                    </div>
                  ))
                )}
              </div>
            </div>
          )}
        </div>

        {/* User menu */}
        <div className="relative ml-1">
          <button
            onClick={() => {
              setShowDropdown(!showDropdown);
              setShowNotifications(false);
            }}
            className="grid size-8 place-items-center rounded-full bg-primary/15 text-label-sm font-semibold text-primary hover:bg-primary/25"
            aria-label="Account menu"
            aria-expanded={showDropdown}
          >
            {initials}
          </button>

          {showDropdown && (
            <div className="absolute right-0 mt-2 w-60 space-y-0.5 rounded-xl bg-surface-container-lowest p-1.5 shadow-[var(--shadow-overlay)] z-50">
              {authSession ? (
                <>
                  <div className="border-b border-outline-variant px-3 py-2 mb-1">
                    <div className="break-all text-label-md font-medium text-on-surface">{authSession.email}</div>
                    <div className="text-label-sm text-on-surface-variant">{currentUserRole}</div>
                  </div>
                  <button
                    onClick={() => {
                      setShowDropdown(false);
                      setScreen('settings');
                    }}
                    className="flex w-full items-center gap-2 rounded-md px-3 py-2 text-left text-label-md text-on-surface hover:bg-surface-container-high"
                  >
                    <Settings aria-hidden className="size-4 text-outline" />
                    Account settings
                  </button>
                  <button
                    onClick={async () => {
                      setShowDropdown(false);
                      await signOut();
                    }}
                    className="flex w-full items-center gap-2 rounded-md px-3 py-2 text-left text-label-md text-negative hover:bg-negative-soft"
                  >
                    <LogOut aria-hidden className="size-4" />
                    Sign out
                  </button>
                </>
              ) : (
                <div className="px-3 py-2 text-label-md text-on-surface-variant">Viewing in Admin mode.</div>
              )}
            </div>
          )}
        </div>
      </div>
    </header>
  );
};
