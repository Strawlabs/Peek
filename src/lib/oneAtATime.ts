let last: Promise<unknown> = Promise.resolve();

/**
 * Runs `work` after any earlier call has finished, across this browser's tabs
 * where it supports locks. One sign-in raises several auth events at once, and
 * each would otherwise create the new account's first workspace.
 */
export function oneAtATime<T>(name: string, work: () => Promise<T>): Promise<T> {
  if (typeof navigator !== 'undefined' && navigator.locks) return navigator.locks.request(name, work) as Promise<T>;
  const run = last.then(work, work);
  last = run.catch(() => undefined);
  return run;
}
