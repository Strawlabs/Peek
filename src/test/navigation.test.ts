// @vitest-environment node
import { readFileSync } from 'node:fs';
import { describe, expect, it } from 'vitest';
import { findNavItem, getNavGroups } from '../lib/navigation';

const app = readFileSync('src/App.tsx', 'utf8');

describe('navigation', () => {
  it('has a screen for every menu item', () => {
    const ids = getNavGroups('Super Admin', 'owner').flatMap((g) => g.items.map((i) => i.id));
    expect(ids.length).toBeGreaterThan(10);
    for (const id of ids) expect(app).toContain(`case '${id}':`);
  });

  it('does not offer the simulated screens that were removed', () => {
    const groups = getNavGroups('Super Admin', 'owner');
    for (const id of ['sandbox', 'models', 'tba', 'settings']) expect(findNavItem(groups, id)).toBeNull();
  });

  it('gives a viewer no admin group and no gateway keys', () => {
    const groups = getNavGroups('Viewer', 'viewer');
    expect(groups.some((g) => g.id === 'admin' || g.id === 'data')).toBe(false);
    expect(findNavItem(groups, 'integrations')).toBeNull();
  });
});
