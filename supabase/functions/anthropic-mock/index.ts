// Local stand-in for Anthropic's reporting endpoints, for demos and tests.
// It answers only when PEEK_ANTHROPIC_MOCK=1, so a deployed copy is inert.
// Point anthropic-sync at it with ANTHROPIC_API_BASE (see docs/demo/local-demo.md).

import { handleMockRequest } from '../_shared/anthropic/mock.ts';

declare const Deno: {
  serve: (handler: (req: Request) => Promise<Response>) => void;
  env: { get: (key: string) => string | undefined };
};

Deno.serve(async (req: Request) => {
  if (Deno.env.get('PEEK_ANTHROPIC_MOCK') !== '1') {
    return new Response(JSON.stringify({ error: 'Not found' }), { status: 404, headers: { 'Content-Type': 'application/json' } });
  }
  if (req.method !== 'GET') {
    return new Response(JSON.stringify({ error: 'Method not allowed' }), { status: 405, headers: { 'Content-Type': 'application/json' } });
  }
  const headers: Record<string, string> = {};
  req.headers.forEach((v, k) => { headers[k.toLowerCase()] = v; });
  const res = handleMockRequest(req.url, headers);
  return new Response(JSON.stringify(res.body), { status: res.status, headers: { 'Content-Type': 'application/json', ...(res.headers ?? {}) } });
});
