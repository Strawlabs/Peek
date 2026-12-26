// @ts-ignore
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2';

declare const Deno: {
  serve: (handler: (req: Request) => Promise<Response>) => void;
  env: { get: (key: string) => string | undefined };
};

// claude-sonnet-5 pricing, $/1M tokens
const ASK_PEEK_RATES = { input: 3.00, output: 15.00 };

const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};

interface AskPeekRequest {
  question: string;
  history: { sender: 'ai' | 'user'; text: string }[];
  context: {
    totalCost: number;
    totalRequests: number;
    flaggedCount: number;
    piiCount: number;
    policyViolationCount: number;
    activePolicies: { name: string; type: string; action: string }[];
    activeRecommendations: { title: string; suggestion: string; savings: number; confidence: number }[];
    budgets: { team: string; limit: number; spent: number }[];
    topSpendByTeam: { team: string; cost: number }[];
  };
}

const SYSTEM_PROMPT = `You are "Ask Peek", the enterprise analyst copilot embedded in Peek — an AI Gateway & Governance platform that gives companies spend visibility, policy enforcement, and cost optimization across their LLM usage (OpenAI, Anthropic, Gemini, Azure, Bedrock, local).

You are given a JSON snapshot of the organization's live telemetry, active governance policies, and cost-saving recommendations. Answer the user's question using ONLY that data — do not invent numbers. If the data doesn't cover something, say so plainly.

Keep answers concise (a few sentences or a short list), use **markdown bold** for key numbers, and speak like a sharp financial/governance analyst, not a generic chatbot. When relevant, point the user to the right screen (Governance Center, Intelligence Center, Spend Analytics, Proxy Playground).`;

Deno.serve(async (req: Request) => {
  if (req.method === 'OPTIONS') {
    return new Response('ok', { headers: corsHeaders });
  }

  try {
    const anthropicKey = Deno.env.get('ANTHROPIC_API_KEY');
    if (!anthropicKey) {
      return new Response(
        JSON.stringify({ error: 'ANTHROPIC_API_KEY secret is not configured in Supabase Edge Function secrets.' }),
        { status: 500, headers: { ...corsHeaders, 'Content-Type': 'application/json' } }
      );
    }

    const { question, history, context } = (await req.json()) as AskPeekRequest;

    if (!question || !context) {
      return new Response(
        JSON.stringify({ error: 'question and context are required' }),
        { status: 400, headers: { ...corsHeaders, 'Content-Type': 'application/json' } }
      );
    }

    const conversationMessages = (history || [])
      .slice(-8)
      .map((m) => ({ role: m.sender === 'user' ? 'user' : 'assistant', content: m.text }));

    const userMessage = `Live organization data snapshot:\n${JSON.stringify(context, null, 2)}\n\nQuestion: ${question}`;

    const upstreamRes = await fetch('https://api.anthropic.com/v1/messages', {
      method: 'POST',
      headers: {
        'x-api-key': anthropicKey,
        'anthropic-version': '2023-06-01',
        'Content-Type': 'application/json',
      },
      body: JSON.stringify({
        model: 'claude-sonnet-5',
        max_tokens: 600,
        system: SYSTEM_PROMPT,
        messages: [...conversationMessages, { role: 'user', content: userMessage }],
      }),
    });

    const upstreamData = (await upstreamRes.json()) as any;

    if (!upstreamRes.ok) {
      return new Response(
        JSON.stringify({ error: upstreamData.error?.message || 'Anthropic API error' }),
        { status: upstreamRes.status, headers: { ...corsHeaders, 'Content-Type': 'application/json' } }
      );
    }

    const textBlock = (upstreamData.content || []).find((b: any) => b.type === 'text');
    const answer = textBlock?.text || 'No response generated.';
    const inputTokens = upstreamData.usage?.input_tokens || 0;
    const outputTokens = upstreamData.usage?.output_tokens || 0;
    const cost = parseFloat((((inputTokens * ASK_PEEK_RATES.input) + (outputTokens * ASK_PEEK_RATES.output)) / 1_000_000).toFixed(6));

    // Log this copilot call as its own telemetry row so its real Claude usage/cost is visible in Spend Analytics
    try {
      const supabaseAdmin = createClient(
        Deno.env.get('SUPABASE_URL') ?? '',
        Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') ?? '',
        { auth: { autoRefreshToken: false, persistSession: false } }
      );
      await supabaseAdmin.from('requests').insert({
        id: 'req-askpeek-' + Math.random().toString(36).substring(2, 11),
        org_id: 'org-default',
        provider: 'anthropic',
        model: 'claude-sonnet-5',
        tokens_in: inputTokens,
        tokens_out: outputTokens,
        cost,
        latency: 0,
        timestamp: Date.now(),
        team: 'Internal',
        project: 'Project-Peek-Copilot',
        department: 'Operations',
        workflow: 'Ask Peek Copilot',
        customer: 'None',
        prompt: question,
        response: answer,
        status: 'Optimal',
      });
    } catch (logErr) {
      console.warn('[ask-peek] Failed to log telemetry row:', logErr);
    }

    return new Response(
      JSON.stringify({
        answer,
        usage: { inputTokens, outputTokens, cost },
      }),
      { status: 200, headers: { ...corsHeaders, 'Content-Type': 'application/json' } }
    );
  } catch (err) {
    const msg = err instanceof Error ? err.message : 'Unknown error';
    console.error('[ask-peek] Unexpected error:', msg);
    return new Response(
      JSON.stringify({ error: 'Internal server error', details: msg }),
      { status: 500, headers: { ...corsHeaders, 'Content-Type': 'application/json' } }
    );
  }
});
