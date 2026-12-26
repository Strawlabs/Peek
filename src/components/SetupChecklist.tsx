import React from 'react';
import { ArrowRight, Check } from 'lucide-react';
import type { SetupStep } from '../lib/useSetupProgress';
import { btn } from './ui/styles';

// Guides a workspace from empty to its first verified period:
// usage → invoices → verify, with seats optional. "card" on the Overview, "bar" on the data pages.

export const SetupChecklist: React.FC<{
  steps: SetupStep[];
  next: SetupStep | null;
  doneCount: number;
  setScreen: (screen: string) => void;
  currentScreen?: string;
  variant?: 'card' | 'bar';
}> = ({ steps, next, doneCount, setScreen, currentScreen, variant = 'bar' }) => {
  if (!next) return null;
  const nextIsHere = next.screen === currentScreen;

  if (variant === 'card') {
    return (
      <section aria-labelledby="setup-heading" className="rounded-xl border border-outline-variant bg-surface-container p-5">
        <div className="flex flex-col gap-1 sm:flex-row sm:items-baseline sm:justify-between">
          <h2 id="setup-heading" className="text-headline-sm font-semibold text-on-surface">Set up spend verification</h2>
          <span className="num text-label-md text-on-surface-variant">{doneCount} of {steps.filter((s) => !s.optional).length} done</span>
        </div>
        <p className="text-body-sm text-on-surface-variant">Three steps to your first month checked against invoices. Add seats if you pay for subscriptions.</p>
        <ol className="mt-4 grid grid-cols-1 gap-2 sm:grid-cols-2 lg:grid-cols-4">
          {steps.map((s, i) => {
            const isNext = s === next;
            return (
              <li key={s.id}>
                <button
                  onClick={() => setScreen(s.screen)}
                  aria-current={isNext ? 'step' : undefined}
                  className={`flex h-full w-full items-start gap-3 rounded-lg border p-3 text-left transition-colors ${isNext ? 'border-primary bg-primary/8' : 'border-outline-variant hover:bg-surface-container-high'}`}
                >
                  <StepDot index={i} done={s.done} active={isNext} />
                  <span className="min-w-0">
                    <span className={`block text-label-md font-medium ${s.done ? 'text-on-surface-variant' : 'text-on-surface'}`}>{s.label}{s.optional && ' (optional)'}</span>
                    <span className="block text-body-sm text-on-surface-variant">{s.done ? 'Done' : s.hint}</span>
                  </span>
                </button>
              </li>
            );
          })}
        </ol>
        <div className="mt-4 flex justify-end">
          <button onClick={() => setScreen(next.screen)} className={btn.primary}>
            {next.label} <ArrowRight aria-hidden className="size-4" />
          </button>
        </div>
      </section>
    );
  }

  return (
    <nav aria-label="Setup progress" className="flex flex-col gap-3 rounded-xl border border-outline-variant bg-surface-container px-4 py-3 md:flex-row md:items-center md:justify-between">
      <ol className="flex flex-wrap items-center gap-x-1 gap-y-2">
        {steps.map((s, i) => (
          <li key={s.id} className="flex items-center gap-1">
            {i > 0 && <span aria-hidden className={`mx-1 h-px w-5 ${steps[i - 1].done ? 'bg-positive' : 'bg-outline-variant'}`} />}
            <span aria-current={s === next ? 'step' : undefined} className="flex items-center gap-2">
              <StepDot index={i} done={s.done} active={s === next} small />
              <span className={`text-label-md ${s === next ? 'font-medium text-on-surface' : 'text-on-surface-variant'}`}>{s.label}{s.optional && ' (optional)'}</span>
              <span className="sr-only">{s.done ? '(done)' : s === next ? '(next)' : ''}</span>
            </span>
          </li>
        ))}
      </ol>
      {!nextIsHere && (
        <button onClick={() => setScreen(next.screen)} className={`${btn.primary} h-8 shrink-0`}>
          Next: {next.label.toLowerCase()} <ArrowRight aria-hidden className="size-4" />
        </button>
      )}
    </nav>
  );
};

const StepDot: React.FC<{ index: number; done: boolean; active: boolean; small?: boolean }> = ({ index, done, active, small }) => (
  <span className={`num grid shrink-0 place-items-center rounded-full font-semibold ${small ? 'size-5 text-[11px]' : 'size-6 text-label-sm'} ${
    done ? 'bg-positive-soft text-positive' : active ? 'bg-primary text-on-primary' : 'bg-surface-container-high text-on-surface-variant'}`}>
    {done ? <Check aria-hidden className={small ? 'size-3' : 'size-3.5'} strokeWidth={2.5} /> : index + 1}
  </span>
);
