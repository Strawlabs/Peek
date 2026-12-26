import React from 'react';
import { ArrowRight, Check, Clock, Hourglass, KeyRound, LoaderCircle, Plug, Upload } from 'lucide-react';
import { useAppState } from '../context/StateContext';
import { supabase } from '../lib/supabase';
import { canAdminister } from '../lib/security';
import { useSetupProgress } from '../lib/useSetupProgress';
import { PAUSED_REASON, historyLabel, type IngestTaskRow, type ScheduledConnector } from '../lib/ingestSchedule';
import { onboardingSteps, usageState, type OnboardingStep, type UsageState } from '../lib/onboarding';
import { InlineAlert, LoadingRows, PageHeader, StatusBadge } from './ui';
import { btn } from './ui/styles';

// The first screen of a workspace with no usage yet (App picks it; see
// landingScreen). Owners and admins get the guided start; other members see
// that an owner or admin has to connect a provider first.

export const OnboardingScreen: React.FC<{ setScreen: (screen: string) => void }> = ({ setScreen }) => {
  const { currentOrganization, currentMemberRole } = useAppState();
  const orgId = currentOrganization.id;
  const isAdmin = canAdminister(currentMemberRole);
  const [tick, setTick] = React.useState(0);
  const setup = useSetupProgress(orgId, tick);
  const [live, setLive] = React.useState<{ orgId: string; connectors: ScheduledConnector[]; tasks: IngestTaskRow[] } | null>(null);

  React.useEffect(() => {
    let on = true;
    if (orgId) {
      void Promise.all([
        supabase.from('connector').select('id, credential_status, schedule_state, schedule_paused_reason, next_run_at').eq('org_id', orgId),
        supabase.from('ingest_task')
          .select('id, connector_id, kind, status, window_start, window_end, attempts, max_attempts, run_after, finished_at, created_at, last_error')
          .eq('org_id', orgId).eq('kind', 'backfill').limit(1000),
      ]).then(([c, t]) => {
        if (on) setLive({ orgId, connectors: (c.data ?? []) as ScheduledConnector[], tasks: (t.data ?? []) as IngestTaskRow[] });
      });
    }
    return () => { on = false; };
  }, [orgId, tick]);

  const current = live?.orgId === orgId ? live : null;
  const usageLoaded = setup.steps.find((s) => s.id === 'usage')?.done ?? false;
  const usage: UsageState | null = current && !setup.loading ? usageState(usageLoaded, current.connectors, current.tasks) : null;

  // Keep the history progress live while it loads, as the Anthropic screen does.
  const loading = usage?.kind === 'loading';
  React.useEffect(() => {
    if (!loading) return;
    const h = setInterval(() => setTick((n) => n + 1), 15_000);
    return () => clearInterval(h);
  }, [loading]);

  if (!usage) return <LoadingRows rows={4} label="Loading setup" />;

  if (!isAdmin) {
    return (
      <div className="mx-auto max-w-2xl space-y-6">
        <PageHeader eyebrow="Get started" title={`Welcome to ${currentOrganization.name}`}
          description="Peek shows what AI costs this organization, where it goes, and how it reconciles to invoices." />
        <div className="rounded-xl border border-outline-variant bg-surface-container p-5">
          <div className="flex items-start gap-3">
            <Hourglass aria-hidden className="mt-0.5 size-5 shrink-0 text-on-surface-variant" />
            <div className="space-y-1.5">
              <h2 className="text-headline-sm font-semibold text-on-surface">
                {usage.kind === 'loading' ? 'Spend is loading' : 'Waiting for a provider to be connected'}
              </h2>
              <p className="text-body-sm text-on-surface-variant">
                {usage.kind === 'loading'
                  ? `${historyLabel(usage.progress)}. Figures appear on the Overview and in Spend overview as they arrive.`
                  : 'An owner or admin of this organization connects Anthropic or uploads a usage export. Spend appears here once it has loaded; there is nothing for you to set up.'}
              </p>
            </div>
          </div>
        </div>
        <div className="flex justify-end">
          <button type="button" className={btn.secondary} onClick={() => setScreen('spend-view')}>
            Open Spend overview <ArrowRight aria-hidden className="size-4" />
          </button>
        </div>
      </div>
    );
  }

  const steps = onboardingSteps(setup.steps);
  // Optional steps (seats) never come up as "next" and don't hold up completion.
  const next = steps.find((s) => s.id === setup.next?.id) ?? null;
  const allDone = !next;
  const required = steps.filter((s) => !s.optional).length;

  return (
    <div className="mx-auto max-w-3xl space-y-6">
      <PageHeader eyebrow="Get started" title={allDone ? 'Setup is complete' : `Set up ${currentOrganization.name}`}
        description={allDone
          ? 'Every required step is done. The Overview and Spend verification now show reconciled spend.'
          : 'Connect once and Peek keeps your AI spend current: provisional from day one, reconciled to the invoice each month.'}
        actions={<span className="num text-label-md text-on-surface-variant">{setup.doneCount} of {required} done</span>} />

      {usage.kind === 'attention' && (
        <InlineAlert tone="negative" title="A connection needs a new key">
          {PAUSED_REASON[usage.reason]}{' '}
          <button type="button" className="font-medium text-primary hover:underline" onClick={() => setScreen('anthropic-connect')}>Open Anthropic</button>
        </InlineAlert>
      )}

      <ol className="space-y-3">
        {steps.map((s, i) => (
          <StepCard key={s.id} step={s} index={i} isNext={s === next} usage={s.id === 'usage' ? usage : null} setScreen={setScreen} />
        ))}
      </ol>

      <div className="flex justify-end">
        <button type="button" className={allDone ? btn.primary : btn.ghost} onClick={() => setScreen('overview')}>
          {allDone ? 'Go to the Overview' : 'Skip to the Overview'} <ArrowRight aria-hidden className="size-4" />
        </button>
      </div>
    </div>
  );
};

const StepCard: React.FC<{
  step: OnboardingStep; index: number; isNext: boolean; usage: UsageState | null; setScreen: (s: string) => void;
}> = ({ step, index, isNext, usage, setScreen }) => {
  const loading = usage?.kind === 'loading';
  return (
    <li aria-current={isNext ? 'step' : undefined}
      className={`rounded-xl border p-5 ${isNext ? 'border-primary bg-primary/5' : 'border-outline-variant bg-surface-container'}`}>
      <div className="flex items-start gap-4">
        <span className={`num grid size-7 shrink-0 place-items-center rounded-full text-label-md font-semibold ${
          step.done ? 'bg-positive-soft text-positive' : isNext ? 'bg-primary text-on-primary' : 'bg-surface-container-high text-on-surface-variant'}`}>
          {step.done ? <Check aria-hidden className="size-4" strokeWidth={2.5} /> : index + 1}
        </span>
        <div className="min-w-0 flex-1 space-y-2">
          <div className="flex flex-wrap items-center gap-2">
            <h2 className="text-label-lg font-semibold text-on-surface">{step.label}</h2>
            {step.optional && <StatusBadge tone="neutral">Optional</StatusBadge>}
            {step.done && <StatusBadge tone="positive">Done</StatusBadge>}
            {loading && <StatusBadge tone="accent" icon={LoaderCircle}>Loading in the background</StatusBadge>}
            <span className="ml-auto flex items-center gap-1 text-label-sm text-on-surface-variant">
              <Clock aria-hidden className="size-3.5" /> {step.effort}
            </span>
          </div>
          <p className="text-body-sm text-on-surface-variant">{step.outcome}</p>

          {usage && (usage.kind === 'loading' || usage.kind === 'done') && usage.progress && (
            <HistoryBar done={usage.progress.done} total={usage.progress.total}
              label={`${historyLabel(usage.progress)}.${loading ? ' You can carry on meanwhile.' : ''}`} />
          )}

          <StepActions step={step} isNext={isNext} usage={usage} setScreen={setScreen} />
        </div>
      </div>
    </li>
  );
};

const HistoryBar: React.FC<{ done: number; total: number; label: string }> = ({ done, total, label }) => (
  <div className="space-y-1">
    <div className="h-1.5 overflow-hidden rounded-full bg-surface-container-high" role="progressbar"
      aria-valuemin={0} aria-valuemax={total} aria-valuenow={done} aria-label="History loaded">
      <div className="h-full rounded-full bg-primary transition-[width]" style={{ width: `${total ? Math.round((done / total) * 100) : 0}%` }} />
    </div>
    <p className="text-label-sm text-on-surface-variant">{label}</p>
  </div>
);

const StepActions: React.FC<{ step: OnboardingStep; isNext: boolean; usage: UsageState | null; setScreen: (s: string) => void }> = ({ step, isNext, usage, setScreen }) => {
  const primary = isNext ? btn.primary : btn.secondary;
  switch (step.id) {
    case 'usage':
      if (step.done && usage?.kind !== 'attention') {
        return <LinkButton onClick={() => setScreen('anthropic-connect')}>Manage connections</LinkButton>;
      }
      return (
        <div className="flex flex-wrap gap-2 pt-1">
          <button type="button" className={primary} onClick={() => setScreen('anthropic-connect')}>
            {usage?.kind === 'attention' ? <KeyRound aria-hidden className="size-4" /> : <Plug aria-hidden className="size-4" />}
            {usage?.kind === 'attention' ? 'Replace the key' : usage?.kind === 'loading' ? 'View progress' : 'Connect Anthropic'}
          </button>
          {usage?.kind === 'todo' && (
            <button type="button" className={btn.secondary} onClick={() => setScreen('pilot-import')}>
              <Upload aria-hidden className="size-4" /> Upload a Claude Team or ChatGPT export
            </button>
          )}
        </div>
      );
    case 'seats':
      return (
        <div className="flex flex-wrap gap-2 pt-1">
          {!step.done && <button type="button" className={primary} onClick={() => setScreen('pilot-import')}>Upload seat inventory</button>}
          <LinkButton onClick={() => setScreen('spend-view')}>Add a seat price</LinkButton>
        </div>
      );
    case 'invoices':
      return step.done
        ? <LinkButton onClick={() => setScreen('pilot-import')}>Upload another invoice</LinkButton>
        : <div className="pt-1"><button type="button" className={primary} onClick={() => setScreen('pilot-import')}>Upload an invoice</button></div>;
    case 'verify':
      return <div className="pt-1"><button type="button" className={step.done ? btn.secondary : primary} onClick={() => setScreen('pilot-report')}>
        {step.done ? 'Open Spend verification' : 'Verify spend'}
      </button></div>;
  }
};

const LinkButton: React.FC<{ onClick: () => void; children: React.ReactNode }> = ({ onClick, children }) => (
  <button type="button" onClick={onClick} className="inline-flex items-center gap-1 text-label-md font-medium text-primary hover:underline">
    {children} <ArrowRight aria-hidden className="size-3.5" />
  </button>
);
