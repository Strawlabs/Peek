// @vitest-environment node
import { readFileSync } from 'node:fs';
import { describe, expect, it } from 'vitest';
import { GATEWAY_SCREENS } from '../lib/features';
import { findNavItem, getNavGroups } from '../lib/navigation';

const app = readFileSync('src/App.tsx', 'utf8');

describe('navigation', () => {
  it('has a screen for every menu item', () => {
    const ids = getNavGroups('Super Admin', 'owner', true).flatMap((g) => g.items.map((i) => i.id));
    expect(ids.length).toBeGreaterThan(10);
    for (const id of ids) expect(app).toContain(`case '${id}':`);
  });

  it('does not offer the simulated screens that were removed', () => {
    const groups = getNavGroups('Super Admin', 'owner');
    for (const id of ['sandbox', 'models', 'tba', 'settings']) expect(findNavItem(groups, id)).toBeNull();
  });

  it('hides the gateway screens for launch, and brings them back with the switch', () => {
    for (const id of GATEWAY_SCREENS) {
      expect(findNavItem(getNavGroups('Super Admin', 'owner'), id)).toBeNull();
      expect(findNavItem(getNavGroups('Super Admin', 'owner', true), id)).not.toBeNull();
    }
    expect(getNavGroups('Super Admin', 'owner').some((g) => g.id === 'govern')).toBe(false);
    expect(findNavItem(getNavGroups('Super Admin', 'owner'), 'intelligence')).not.toBeNull();
  });

  it('gives a viewer no admin group and no gateway keys', () => {
    const groups = getNavGroups('Viewer', 'viewer', true);
    expect(groups.some((g) => g.id === 'admin' || g.id === 'data')).toBe(false);
    expect(findNavItem(groups, 'integrations')).toBeNull();
  });
});
