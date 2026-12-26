// Code samples for calling the Peek gateway (v1-chat-completions) with a
// virtual key. They only use what the gateway supports: the team comes from the
// key itself, X-Peek-Workflow and X-Peek-Customer are optional labels, and
// streaming is refused. The model must be one the gateway can price
// (OPENAI_RATES in supabase/functions/_shared/gateway.ts; a test checks this).

export const SNIPPET_MODEL = 'gpt-6-luna';
export const KEY_PLACEHOLDER = 'YOUR_PEEK_KEY';

export type SnippetLang = 'python' | 'node' | 'curl';
export const SNIPPET_LANGS: { id: SnippetLang; label: string }[] = [
  { id: 'python', label: 'Python' },
  { id: 'node', label: 'Node.js' },
  { id: 'curl', label: 'cURL' },
];

/** The gateway's address: on the Supabase project, not on the app's own site. */
export const gatewayBaseUrl = (supabaseUrl: string): string =>
  `${supabaseUrl.replace(/\/+$/, '')}/functions/v1/v1-chat-completions`;

export function gatewaySnippet(lang: SnippetLang, supabaseUrl: string, key: string = KEY_PLACEHOLDER): string {
  const base = gatewayBaseUrl(supabaseUrl);
  if (lang === 'python') {
    return `from openai import OpenAI

client = OpenAI(
    base_url="${base}",
    api_key="${key}",
)

response = client.chat.completions.create(
    model="${SNIPPET_MODEL}",
    messages=[{"role": "user", "content": "Hello"}],
    extra_headers={
        "X-Peek-Workflow": "support-triage",  # optional label
        "X-Peek-Customer": "customer-123",    # optional label
    },
)

print(response.choices[0].message.content)`;
  }
  if (lang === 'node') {
    return `import OpenAI from 'openai';

const client = new OpenAI({
  baseURL: '${base}',
  apiKey: '${key}',
  defaultHeaders: {
    'X-Peek-Workflow': 'support-triage', // optional label
    'X-Peek-Customer': 'customer-123', // optional label
  },
});

const response = await client.chat.completions.create({
  model: '${SNIPPET_MODEL}',
  messages: [{ role: 'user', content: 'Hello' }],
});

console.log(response.choices[0].message.content);`;
  }
  return `curl -X POST "${base}/chat/completions" \\
  -H "Authorization: Bearer ${key}" \\
  -H "Content-Type: application/json" \\
  -H "X-Peek-Workflow: support-triage" \\
  -H "X-Peek-Customer: customer-123" \\
  -d '{"model": "${SNIPPET_MODEL}", "messages": [{"role": "user", "content": "Hello"}]}'`;
}
