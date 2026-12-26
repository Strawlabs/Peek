import { describe, expect, it } from 'vitest';
import { gatewayBaseUrl, gatewaySnippet, KEY_PLACEHOLDER, SNIPPET_LANGS, SNIPPET_MODEL } from '../lib/gatewaySnippets';
import { OPENAI_RATES } from '../../supabase/functions/_shared/gateway';

const URL_ = 'https://proj.supabase.co';

describe('gateway key snippets', () => {
  it('uses a model the gateway accepts', () => {
    expect(Object.keys(OPENAI_RATES)).toContain(SNIPPET_MODEL);
  });

  it('points at the Supabase project', () => {
    expect(gatewayBaseUrl(`${URL_}/`)).toBe(`${URL_}/functions/v1/v1-chat-completions`);
    for (const { id } of SNIPPET_LANGS) expect(gatewaySnippet(id, URL_)).toContain(gatewayBaseUrl(URL_));
  });

  it('holds a placeholder key, and nothing the gateway ignores or refuses', () => {
    for (const { id } of SNIPPET_LANGS) {
      const s = gatewaySnippet(id, URL_);
      expect(s).toContain(KEY_PLACEHOLDER);
      expect(s).not.toMatch(/pk_live_|X-Peek-Team|stream|@/);
    }
  });
});
