// Shared class strings for the refreshed screens (spec: docs/design/ui-refresh.md).

const base = 'inline-flex items-center justify-center gap-2 rounded-lg text-label-md font-medium transition-colors disabled:opacity-50 disabled:cursor-not-allowed whitespace-nowrap';

export const btn = {
  primary: `${base} h-9 px-4 bg-primary text-on-primary hover:bg-primary/90`,
  secondary: `${base} h-9 px-4 bg-surface-container border border-outline-variant text-on-surface hover:bg-surface-container-high`,
  ghost: `${base} h-9 px-3 text-on-surface-variant hover:bg-surface-container-high hover:text-on-surface`,
  icon: `${base} h-9 w-9 text-on-surface-variant hover:bg-surface-container-high hover:text-on-surface`,
};

export const input =
  'w-full h-9 rounded-lg bg-surface-container border border-outline-variant px-3 text-body-sm text-on-surface placeholder:text-outline ' +
  'focus:outline-none focus-visible:outline-none focus:border-primary focus:ring-2 focus:ring-primary/25 disabled:opacity-60';

export const fieldLabel = 'block text-label-sm font-medium text-on-surface-variant mb-1.5';

export const table = {
  root: 'w-full text-body-sm',
  head: 'text-label-sm font-medium text-outline',
  th: 'py-2 font-medium',
  row: 'border-t border-outline-variant',
  td: 'py-2.5',
};
