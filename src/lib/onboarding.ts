// Onboarding: where a workspace lands, and the guided steps it shows. The
// steps are the setup checklist's (useSetupProgress), so the onboarding page
// and the checklist on other screens can never disagree; this adds what the
// page needs on top: time estimates, outcomes, and the live state of
// the first history load. Pure, so it is unit-tested.
import type { SetupStep } from './useSetupProgress';
import { historyProgress, type HistoryProgress, type IngestTaskRow, type PausedReason, type ScheduledConnector } from './ingestSchedule';

/**
 * The first screen after sign-in. A workspace with no usage loaded yet opens
 * on onboarding (a guided start for owners and admins, a short "waiting"
 * page for everyone else); otherwise the Overview. A link to a saved report
 * opens that report whatever the state.
 */
export function landingScreen(usageLoaded: boolean, reportLinked = false): 'onboarding' | 'overview' | 'finops-report' {
  if (reportLinked) return 'finops-report';
  return usageLoaded ? 'overview' : 'onboarding';
}

export type UsageState =
  | { kind: 'todo' }
  | { kind: 'loading'; progress: HistoryProgress }
  | { kind: 'attention'; reason: PausedReason }
  | { kind: 'done'; progress: HistoryProgress | null };

/** History progress over every connector with a stored key, summed per window. */
export function totalHistory(tasks: IngestTaskRow[], connectorIds: string[]): HistoryProgress | null {
  let sum: HistoryProgress | null = null;
  for (const id of connectorIds) {
    const p = historyProgress(tasks, id);
    if (!p) continue;
    sum = sum
      ? { done: sum.done + p.done, failed: sum.failed + p.failed, open: sum.open + p.open, waiting: sum.waiting + p.waiting, total: sum.total + p.total }
      : p;
  }
  return sum;
}

/**
 * The state of the first step (usage). A connector whose key was rejected or
 * has expired needs attention before anything else; history still loading
 * shows its progress; loaded usage (from a connection or a file) is done.
 */
export function usageState(usageLoaded: boolean, connectors: ScheduledConnector[], tasks: IngestTaskRow[]): UsageState {
  const stored = connectors.filter((c) => c.credential_status === 'stored');
  const blocked = stored.find((c) => c.schedule_state === 'paused'
    && (c.schedule_paused_reason === 'key_rejected' || c.schedule_paused_reason === 'key_expired'));
  if (blocked) return { kind: 'attention', reason: blocked.schedule_paused_reason! };
  const progress = totalHistory(tasks, stored.map((c) => c.id));
  if (progress && progress.open > 0) return { kind: 'loading', progress };
  if (usageLoaded) return { kind: 'done', progress };
  return { kind: 'todo' };
}

export interface OnboardingStep extends SetupStep {
  /** Hands-on time, shown next to the step. */
  effort: string;
  /** What the step gives you, in one line. */
  outcome: string;
}

// Effort and outcome per checklist step. The connect estimate is the plan's
// (~10 min); the history load itself runs in the background.
const DETAIL: Record<SetupStep['id'], { effort: string; outcome: string }> = {
  usage:    { effort: 'About 10 minutes', outcome: 'Provisional spend from day one, and up to 12 months of history loaded in the background.' },
  seats:    { effort: 'About 5 minutes',  outcome: 'Estimated seat cost by team before the first invoice arrives.' },
  invoices: { effort: 'Monthly',          outcome: 'Billed spend: the invoice replaces the early figures and is the authority for money.' },
  verify:   { effort: 'A few minutes',    outcome: 'A month reconciled to the invoice, attributed to teams, with a report to share.' },
};

export function onboardingSteps(steps: SetupStep[]): OnboardingStep[] {
  return steps.map((s) => ({ ...s, ...DETAIL[s.id] }));
}
