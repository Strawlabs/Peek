// Health of Peek itself, for an external uptime monitor.
//
// GET with "Authorization: Bearer <PEEK_HEALTH_TOKEN>"
//   200 healthy, 503 the scheduler, worker or database stopped.
//   ?level=attention also gives 503 when a customer's data needs a person.
// Counts only; docs/runbooks/monitoring.md says what to do about each check.

// @ts-ignore Deno resolves URL imports
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2';
import { healthReply, type Health } from '../_shared/opsHealth.ts';

declare const Deno: {
  serve: (handler: (req: Request) => Promise<Response>) => void;
  env: { get: (key: string) => string | undefined };
};

Deno.serve(async (req: Request) => {
  const { status, body } = await healthReply(
    { method: req.method, url: req.url, authorization: req.headers.get('Authorization') },
    Deno.env.get('PEEK_HEALTH_TOKEN')?.trim(),
    async () => {
      const db = createClient(Deno.env.get('SUPABASE_URL') ?? '', Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') ?? '', {
        auth: { autoRefreshToken: false, persistSession: false },
      });
      const { data, error } = await db.rpc('ops_health').abortSignal(AbortSignal.timeout(8000));
      if (error) {
        console.error('[ops-health] check failed:', error.code ?? 'unknown');
        throw new Error('check failed');
      }
      return data as Health;
    },
  );
  return new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' } });
});
