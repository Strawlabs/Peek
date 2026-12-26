import React, { useState } from 'react';
import { Copy, KeyRound, Plus } from 'lucide-react';
import { useAppState } from '../context/StateContext';
import { formatDate } from '../lib/format';
import { gatewaySnippet, SNIPPET_LANGS, type SnippetLang } from '../lib/gatewaySnippets';
import { EmptyState, InlineAlert, PageHeader, Panel, StatusBadge } from './ui';
import { btn, fieldLabel, input, table } from './ui/styles';

const TEAMS = ['Engineering', 'Customer Success', 'Marketing', 'Product Design', 'Research'];

// Virtual keys for the Peek gateway. A key belongs to one team; the database
// makes it, returns it once and keeps only its hash.
export const GatewayKeysScreen: React.FC = () => {
  const { apiKeys, generateVirtualKey, revokeVirtualKey } = useAppState();
  const [formOpen, setFormOpen] = useState(false);
  const [team, setTeam] = useState(TEAMS[0]);
  const [name, setName] = useState('');
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [newKey, setNewKey] = useState<string | null>(null);
  const [copied, setCopied] = useState(false);
  const [lang, setLang] = useState<SnippetLang>('python');

  const create = async (e: React.FormEvent) => {
    e.preventDefault();
    setBusy(true);
    setError(null);
    const res = await generateVirtualKey(team, name.trim());
    setBusy(false);
    if (!res.success || !res.rawKey) {
      setError(res.error ?? 'The key was not created.');
      return;
    }
    setNewKey(res.rawKey);
    setCopied(false);
    setName('');
    setFormOpen(false);
  };

  const copy = async (text: string) => {
    try {
      await navigator.clipboard.writeText(text);
      setCopied(true);
    } catch {
      setError('Your browser did not allow copying. Select the key and copy it by hand.');
    }
  };

  return (
    <div className="space-y-6">
      <PageHeader eyebrow="Govern" title="Gateway keys"
        description="Keys for sending OpenAI requests through the Peek gateway, which records each request's cost for the key's team and applies your policies."
        actions={<button onClick={() => setFormOpen((o) => !o)} aria-expanded={formOpen} className={btn.primary}><Plus aria-hidden className="size-4" /> New key</button>} />

      {/* Supabase checks the login token before the function runs, and a Peek key is not one
          (no verify_jwt = false for v1-chat-completions in supabase/config.toml). */}
      <InlineAlert tone="warning" title="The gateway does not accept these keys yet">
        You can create and revoke keys, but requests that use them are refused, so no gateway usage is recorded.
      </InlineAlert>

      {error && <InlineAlert tone="negative">{error}</InlineAlert>}

      {formOpen && (
        <Panel title="New key">
          <form onSubmit={(e) => void create(e)} className="flex flex-wrap items-end gap-3">
            <div className="w-full sm:w-56">
              <label htmlFor="key-team" className={fieldLabel}>Team</label>
              <select id="key-team" value={team} onChange={(e) => setTeam(e.target.value)} className={input}>
                {TEAMS.map((t) => <option key={t}>{t}</option>)}
              </select>
            </div>
            <div className="w-full sm:w-72">
              <label htmlFor="key-name" className={fieldLabel}>What it is for</label>
              <input id="key-name" value={name} onChange={(e) => setName(e.target.value)} required placeholder="e.g. CI review pipeline" className={input} />
            </div>
            <button type="submit" disabled={busy || !name.trim()} className={btn.primary}>{busy ? 'Creating…' : 'Create key'}</button>
          </form>
        </Panel>
      )}

      {newKey && (
        <Panel title="Your new key" description="Copy it now. Peek keeps only a hash, so it can't be shown again."
          actions={<button onClick={() => setNewKey(null)} className={btn.ghost}>Done</button>}>
          <div className="flex flex-wrap items-center gap-3">
            <code className="min-w-0 flex-1 break-all rounded-lg bg-surface-container-low px-3 py-2 font-mono text-label-md text-on-surface">{newKey}</code>
            <button onClick={() => void copy(newKey)} className={btn.secondary}><Copy aria-hidden className="size-4" /> {copied ? 'Copied' : 'Copy'}</button>
          </div>
        </Panel>
      )}

      <Panel title="Keys">
        {apiKeys.length === 0 ? (
          <EmptyState compact icon={KeyRound} title="No keys yet">Create a key for each team that will call the gateway.</EmptyState>
        ) : (
          <div className="relative -mx-5 overflow-x-auto px-5">
            <table className={`${table.root} min-w-[36rem] text-left`}>
              <thead className={table.head}>
                <tr><th className={table.th}>Name</th><th className={table.th}>Team</th><th className={table.th}>Key</th><th className={table.th}>Created</th><th className={table.th}>Status</th><th className={table.th}><span className="sr-only">Actions</span></th></tr>
              </thead>
              <tbody className="text-on-surface-variant">
                {apiKeys.map((k) => (
                  <tr key={k.id} className={table.row}>
                    <td className={`${table.td} text-on-surface`}>{k.name}</td>
                    <td className={table.td}>{k.team}</td>
                    <td className={`${table.td} font-mono text-label-sm`}>{k.key_prefix}…</td>
                    <td className={table.td}>{formatDate(k.created_at)}</td>
                    <td className={table.td}><StatusBadge tone={k.active ? 'positive' : 'neutral'}>{k.active ? 'Active' : 'Revoked'}</StatusBadge></td>
                    <td className={`${table.td} text-right`}>
                      {k.active && <button onClick={() => void revokeVirtualKey(k.id)} aria-label={`Revoke ${k.name}`} className={`${btn.ghost} h-8 text-negative`}>Revoke</button>}
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
      </Panel>

      <Panel title="Use a key" description="Chat completions only, without streaming. The team comes from the key; the two X-Peek headers are optional labels."
        actions={
          <div role="radiogroup" aria-label="Language" className="inline-flex rounded-lg bg-surface-container-high p-0.5">
            {SNIPPET_LANGS.map((l) => (
              <button key={l.id} role="radio" aria-checked={lang === l.id} onClick={() => setLang(l.id)}
                className={`h-8 rounded-md px-3 text-label-md font-medium transition-colors ${lang === l.id ? 'bg-surface-container text-on-surface shadow-[var(--shadow-panel)]' : 'text-on-surface-variant hover:text-on-surface'}`}>
                {l.label}
              </button>
            ))}
          </div>
        }>
        <pre className="overflow-x-auto rounded-lg bg-surface-container-low p-4 font-mono text-label-sm leading-relaxed text-on-surface">{gatewaySnippet(lang, import.meta.env.NEXT_PUBLIC_SUPABASE_URL ?? '')}</pre>
      </Panel>
    </div>
  );
};
