import React, { useEffect, useMemo, useRef, useState } from 'react';
import type { LucideIcon } from 'lucide-react';
import { CornerDownLeft, Search } from 'lucide-react';
import type { NavGroup } from '../lib/navigation';

// ⌘K / Ctrl+K command palette: jump to any screen the user's role can see, or run
// a shell action. Keyboard: type to filter, ↑/↓ to move, Enter to run, Esc to close.

export interface PaletteAction { id: string; name: string; icon: LucideIcon; keywords?: string; run: () => void }

interface Entry { key: string; section: string; name: string; icon: LucideIcon; haystack: string; run: () => void }

export const CommandPalette: React.FC<{
  open: boolean;
  onClose: () => void;
  groups: NavGroup[];
  setScreen: (id: string) => void;
  actions: PaletteAction[];
}> = ({ open, onClose, groups, setScreen, actions }) => {
  const [query, setQuery] = useState('');
  const [active, setActive] = useState(0);
  const inputRef = useRef<HTMLInputElement>(null);
  const restoreRef = useRef<HTMLElement | null>(null);

  const entries = useMemo<Entry[]>(() => [
    ...groups.flatMap((g) => g.items.map((i) => ({
      key: `nav:${i.id}`, section: 'Go to', name: i.name, icon: i.icon,
      haystack: `${i.name} ${g.label ?? ''} ${i.keywords ?? ''}`.toLowerCase(),
      run: () => setScreen(i.id),
    }))),
    ...actions.map((a) => ({
      key: `act:${a.id}`, section: 'Actions', name: a.name, icon: a.icon,
      haystack: `${a.name} ${a.keywords ?? ''}`.toLowerCase(), run: a.run,
    })),
  ], [groups, actions, setScreen]);

  const results = useMemo(() => {
    const terms = query.toLowerCase().split(/\s+/).filter(Boolean);
    return terms.length ? entries.filter((e) => terms.every((t) => e.haystack.includes(t))) : entries;
  }, [entries, query]);

  useEffect(() => {
    if (!open) return;
    restoreRef.current = document.activeElement as HTMLElement | null;
    inputRef.current?.focus();
    return () => restoreRef.current?.focus?.();
  }, [open]);

  if (!open) return null;

  const close = () => { setQuery(''); setActive(0); onClose(); };
  const runAt = (i: number) => {
    const e = results[i];
    if (!e) return;
    close();
    e.run();
  };

  const onKeyDown = (e: React.KeyboardEvent) => {
    if (e.key === 'Escape') { e.preventDefault(); close(); }
    else if (e.key === 'ArrowDown') { e.preventDefault(); setActive((a) => Math.min(a + 1, results.length - 1)); }
    else if (e.key === 'ArrowUp') { e.preventDefault(); setActive((a) => Math.max(a - 1, 0)); }
    else if (e.key === 'Enter') { e.preventDefault(); runAt(active); }
    else if (e.key === 'Tab') { e.preventDefault(); } // keep focus in the dialog
  };

  let lastSection = '';
  return (
    <div className="fixed inset-0 z-[90] flex items-start justify-center bg-black/40 px-4 pt-[12vh]" onMouseDown={close}>
      <div
        role="dialog" aria-modal="true" aria-label="Command palette"
        onMouseDown={(e) => e.stopPropagation()} onKeyDown={onKeyDown}
        className="w-full max-w-lg overflow-hidden rounded-xl bg-surface-container-lowest shadow-[var(--shadow-overlay)]"
      >
        <div className="flex items-center gap-3 border-b border-outline-variant px-4">
          <Search aria-hidden className="size-4 text-outline" />
          <input
            ref={inputRef}
            value={query}
            onChange={(e) => { setQuery(e.target.value); setActive(0); }}
            placeholder="Search pages and actions…"
            role="combobox" aria-expanded="true" aria-controls="palette-list"
            aria-activedescendant={results[active] ? `palette-${results[active].key}` : undefined}
            className="h-12 w-full bg-transparent text-body-md text-on-surface placeholder:text-outline focus:outline-none focus-visible:outline-none"
          />
          <kbd className="rounded border border-outline-variant px-1.5 text-label-sm text-outline">Esc</kbd>
        </div>
        <ul id="palette-list" role="listbox" aria-label="Results" className="custom-scrollbar max-h-[50vh] overflow-y-auto p-2">
          {results.length === 0 && <li className="px-3 py-6 text-center text-body-sm text-on-surface-variant">No matches for “{query}”.</li>}
          {results.map((e, i) => {
            const header = e.section !== lastSection ? e.section : null;
            lastSection = e.section;
            const Icon = e.icon;
            return (
              <React.Fragment key={e.key}>
                {header && <li role="presentation" className="px-3 pb-1 pt-2 text-label-sm font-medium text-outline">{header}</li>}
                <li
                  id={`palette-${e.key}`} role="option" aria-selected={i === active}
                  onMouseMove={() => setActive(i)} onClick={() => runAt(i)}
                  className={`flex h-9 cursor-pointer items-center gap-3 rounded-md px-3 text-body-sm ${i === active ? 'bg-surface-container-high text-on-surface' : 'text-on-surface-variant'}`}
                >
                  <Icon aria-hidden className="size-4 shrink-0" strokeWidth={1.75} />
                  <span className="flex-1 truncate">{e.name}</span>
                  {i === active && <CornerDownLeft aria-hidden className="size-3.5 text-outline" />}
                </li>
              </React.Fragment>
            );
          })}
        </ul>
      </div>
    </div>
  );
};
