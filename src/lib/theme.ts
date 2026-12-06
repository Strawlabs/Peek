import { useCallback, useState } from 'react';

// Light/dark theme. index.html applies the saved or system theme before first
// paint; this hook reads it back and persists the user's choice.

export type Theme = 'light' | 'dark';
const KEY = 'peek-theme';

const current = (): Theme =>
  document.documentElement.dataset.theme === 'light' ? 'light' : 'dark';

export function useTheme() {
  const [theme, setThemeState] = useState<Theme>(current);
  const setTheme = useCallback((next: Theme) => {
    document.documentElement.dataset.theme = next;
    try { localStorage.setItem(KEY, next); } catch { /* private mode: keep for this page only */ }
    setThemeState(next);
  }, []);
  const toggle = useCallback(() => setTheme(current() === 'light' ? 'dark' : 'light'), [setTheme]);
  return { theme, setTheme, toggle };
}
