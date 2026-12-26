-- =========================================================================
-- Peek Enterprise AI Gateway - Supabase Database Schema & Multi-Tenant Setup
-- =========================================================================

-- 0. Organizations (Multi-Tenancy Root)
create table if not exists public.organizations (
  id text primary key,
  name text not null,
  created_at timestamp with time zone default timezone('utc'::text, now()) not null
);

-- 1. Create Core Tables with org_id for Multi-Tenancy
create table if not exists public.providers (
  id text primary key,
  org_id text not null default 'org-default',
  name text not null,
  status text not null check (status in ('connected', 'disconnected')),
  api_key text,
  models text[] not null default '{}'::text[]
);

create table if not exists public.api_keys (
  id text primary key,
  org_id text not null default 'org-default',
  team text not null,
  name text not null,
  key_prefix text not null,
  key_hash text not null,
  active boolean not null default true,
  created_at timestamp with time zone default timezone('utc'::text, now()) not null
);

create table if not exists public.requests (
  id text primary key,
  org_id text not null default 'org-default',
  provider text not null,
  model text not null,
  tokens_in integer not null,
  tokens_out integer not null,
  cost numeric(10, 6) not null,
  latency numeric(5, 2) not null,
  timestamp bigint not null,
  team text not null,
  project text not null,
  department text not null,
  workflow text not null,
  customer text not null,
  prompt text not null,
  response text not null,
  status text not null,
  user_email text
);

create table if not exists public.policies (
  id text primary key,
  org_id text not null default 'org-default',
  name text not null,
  description text not null,
  type text not null,
  active boolean not null default true,
  action text not null check (action in ('block', 'flag'))
);

create table if not exists public.budgets (
  team text primary key,
  org_id text not null default 'org-default',
  limit_amount numeric not null default 0,
  spent numeric not null default 0
);

create table if not exists public.recommendations (
  id text primary key,
  org_id text not null default 'org-default',
  title text not null,
  category text not null,
  suggestion text not null,
  savings numeric not null,
  confidence numeric not null,
  status text not null check (status in ('active', 'applied', 'dismissed')),
  evidence text not null
);

create table if not exists public.outcomes (
  id text primary key,
  org_id text not null default 'org-default',
  workflow text not null,
  department text not null,
  metric_name text not null,
  volume integer not null,
  cost_per_outcome numeric(10, 4) not null,
  roi_score text not null check (roi_score in ('High', 'Medium', 'Low')),
  necessity text not null check (necessity in ('AI Essential', 'AI Recommended', 'Hybrid', 'Rule-Based Preferred'))
);

create table if not exists public.users (
  id text primary key,
  org_id text not null default 'org-default',
  name text not null,
  email text not null,
  role text not null,
  status text not null check (status in ('Active', 'Pending'))
);

-- 2. Enable Row Level Security (RLS)
alter table public.organizations enable row level security;
alter table public.providers enable row level security;
alter table public.api_keys enable row level security;
alter table public.requests enable row level security;
alter table public.policies enable row level security;
alter table public.budgets enable row level security;
alter table public.recommendations enable row level security;
alter table public.outcomes enable row level security;
alter table public.users enable row level security;

-- 3. Create RLS Policies for Public/Anon Access (Read & Write)
create policy "Allow public read" on public.organizations for select using (true);
create policy "Allow public write" on public.organizations for all using (true) with check (true);

create policy "Allow public read" on public.providers for select using (true);
create policy "Allow public write" on public.providers for all using (true) with check (true);

create policy "Allow public read" on public.api_keys for select using (true);
create policy "Allow public write" on public.api_keys for all using (true) with check (true);

create policy "Allow public read" on public.requests for select using (true);
create policy "Allow public write" on public.requests for all using (true) with check (true);

create policy "Allow public read" on public.policies for select using (true);
create policy "Allow public write" on public.policies for all using (true) with check (true);

create policy "Allow public read" on public.budgets for select using (true);
create policy "Allow public write" on public.budgets for all using (true) with check (true);

create policy "Allow public read" on public.recommendations for select using (true);
create policy "Allow public write" on public.recommendations for all using (true) with check (true);

create policy "Allow public read" on public.outcomes for select using (true);
create policy "Allow public write" on public.outcomes for all using (true) with check (true);

create policy "Allow public read" on public.users for select using (true);
create policy "Allow public write" on public.users for all using (true) with check (true);

-- 4. Initial Seed Data
insert into public.organizations (id, name) values
('org-default', 'Acme Enterprise Corp')
on conflict (id) do nothing;

insert into public.api_keys (id, org_id, team, name, key_prefix, key_hash, active) values
('key-eng-1', 'org-default', 'Engineering', 'Engineering Prod Pipeline', 'pk_live_eng', 'hash_eng_prod_1', true),
('key-mkt-1', 'org-default', 'Marketing', 'Marketing Content Agent', 'pk_live_mkt', 'hash_mkt_agent_1', true)
on conflict (id) do nothing;

insert into public.providers (id, org_id, name, status, api_key, models) values
('openai', 'org-default', 'OpenAI', 'connected', 'sk-proj-••••••••••••••••', ARRAY['gpt-4o', 'gpt-3.5-turbo']),
('anthropic', 'org-default', 'Anthropic', 'connected', 'sk-ant-••••••••••••••••', ARRAY['claude-3-5-sonnet', 'claude-3-haiku']),
('gemini', 'org-default', 'Gemini', 'connected', 'AIzaSy••••••••••••••••', ARRAY['gemini-1.5-flash', 'gemini-1.5-pro']),
('azure-openai', 'org-default', 'Azure OpenAI', 'disconnected', '', ARRAY['gpt-4-azure']),
('aws-bedrock', 'org-default', 'AWS Bedrock', 'disconnected', '', ARRAY['claude-3-sonnet-bedrock']),
('local', 'org-default', 'Local Inference', 'connected', 'local-key', ARRAY['llama-3-local'])
on conflict (id) do nothing;

insert into public.policies (id, org_id, name, description, type, active, action) values
('pol-pii', 'org-default', 'PII Protection (Anti-leakage)', 'Scan prompt text for SSN, credit cards, or emails. Flag and mask or block.', 'data_leakage', true, 'block'),
('pol-models', 'org-default', 'Approved Model Guardrails', 'Restrict production environments from using non-approved or premium cost models.', 'model_restriction', true, 'flag'),
('pol-residency', 'org-default', 'Data Residency Standard', 'Ensure customer data does not leave US region.', 'residency', false, 'flag'),
('pol-injection', 'org-default', 'Prompt Injection / Jailbreak Detection', 'Detect attempts to override system instructions, bypass safety guardrails, or extract hidden prompts.', 'prompt_injection', true, 'flag'),
('pol-secrets', 'org-default', 'Secrets & Credential Leakage', 'Detect API keys, private keys, and access tokens pasted into prompts.', 'secrets_leakage', true, 'block')
on conflict (id) do nothing;

insert into public.budgets (team, org_id, limit_amount, spent) values
('Engineering', 'org-default', 25000, 0),
('Customer Success', 'org-default', 15000, 0),
('Marketing', 'org-default', 10000, 0),
('Product Design', 'org-default', 8000, 0),
('Research', 'org-default', 5000, 0)
on conflict (team) do nothing;

insert into public.recommendations (id, org_id, title, category, suggestion, savings, confidence, status, evidence) values
('rec-001', 'org-default', 'Transition Support Chatbot to Gemini 1.5 Flash', 'cost', 'The Support Chatbot workflow is currently running on Claude 3.5 Sonnet. Over 90% of requests are basic classification tasks. Transitioning to Gemini 1.5 Flash will reduce cost by ~85%.', 4500, 92, 'active', '90% of requests have < 3 sentences and output simple classification tags.'),
('rec-002', 'org-default', 'Configure rate-limiting on ContentGen-Agent keys', 'governance', 'The Marketing ContentGen-Agent generated 42% cost growth this week due to an infinite-loop bug in review code.', 1200, 98, 'active', 'Marketing team API key generated 150 requests/min between 2:00 AM and 4:00 AM on Sunday.'),
('rec-003', 'org-default', 'Enable Local Llama-3 for draft reviews', 'optimization', 'Engineering CI/CD review workflows are using GPT-4o for draft-stage reviews. Moving draft reviews to a local Llama-3 server is free.', 1800, 88, 'active', 'Draft review tasks do not require premium model capabilities.')
on conflict (id) do nothing;

insert into public.outcomes (id, org_id, workflow, department, metric_name, volume, cost_per_outcome, roi_score, necessity) values
('w-cs', 'org-default', 'Support Chatbot', 'Customer Success', 'Zendesk Tickets Resolved', 15400, 0.42, 'High', 'AI Essential'),
('w-eng', 'org-default', 'CI/CD Review', 'Engineering', 'PRs Reviewed', 8500, 0.15, 'Medium', 'AI Recommended'),
('w-mkt', 'org-default', 'Campaign Gen', 'Marketing', 'Campaign Drafts Generated', 1200, 0.35, 'Low', 'Rule-Based Preferred'),
('w-res', 'org-default', 'Paper Analysis', 'Research', 'Papers Processed', 450, 0.00, 'High', 'Hybrid')
on conflict (id) do nothing;

insert into public.users (id, org_id, name, email, role, status) values
('u1', 'org-default', 'Sarah Jenkins', 'sarah.jenkins@peek.ai', 'Super Admin', 'Active'),
('u2', 'org-default', 'James Carter', 'j.carter@peek.ai', 'Governance Manager', 'Active'),
('u3', 'org-default', 'Elena Rostova', 'e.rostova@peek.ai', 'Viewer', 'Active')
on conflict (id) do nothing;

-- =========================================================================
-- Connect-and-Pull Anthropic Usage Ingestion (added post-v1)
-- Customers paste a real Anthropic Admin API key; Peek pulls usage/cost
-- directly from Anthropic's Usage & Cost Admin API — no proxy required.
-- =========================================================================

create table if not exists public.provider_connections (
  id text primary key,
  org_id text not null default 'org-default',
  provider text not null check (provider in ('anthropic','openai','bedrock','grok')),
  key_type text not null default 'admin',
  vault_secret_id uuid,
  admin_key_last4 text,
  status text not null default 'pending' check (status in ('pending','connected','invalid','disconnected')),
  last_validated_at timestamptz,
  last_sync_at timestamptz,
  last_sync_status text,
  created_by text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (org_id, provider, key_type)
);
alter table public.provider_connections enable row level security;
-- Deliberately NO policy for anon/authenticated — this table holds a live
-- billing credential (via vault_secret_id). RLS enabled + zero policies means
-- deny-all for those roles; only service_role (edge functions) can touch it.
-- This is the one table in this schema that intentionally departs from the
-- "Allow public read/write" convention used everywhere else.

create table if not exists public.usage_buckets (
  id text primary key,
  org_id text not null default 'org-default',
  provider text not null default 'anthropic',
  bucket_start timestamptz not null,
  bucket_end timestamptz not null,
  bucket_width text not null,
  model text,
  api_key_id text,
  workspace_id text,
  service_tier text,
  context_window text,
  uncached_input_tokens bigint not null default 0,
  cached_input_tokens bigint not null default 0,
  cache_creation_tokens bigint not null default 0,
  output_tokens bigint not null default 0,
  request_count bigint,
  ingested_at timestamptz not null default now()
);
create unique index if not exists usage_buckets_dedup_idx on public.usage_buckets
  (org_id, provider, bucket_start, bucket_width, coalesce(model,''), coalesce(api_key_id,''), coalesce(workspace_id,''), coalesce(service_tier,''));
create index if not exists usage_buckets_org_time_idx on public.usage_buckets (org_id, bucket_start desc);
alter table public.usage_buckets enable row level security;
create policy "Allow public read" on public.usage_buckets for select using (true);

create table if not exists public.cost_buckets (
  id text primary key,
  org_id text not null default 'org-default',
  provider text not null default 'anthropic',
  bucket_start timestamptz not null,
  bucket_end timestamptz not null,
  workspace_id text,
  description text,
  cost_usd numeric(14, 6) not null,
  raw_value text not null,
  ingested_at timestamptz not null default now()
);
create unique index if not exists cost_buckets_dedup_idx on public.cost_buckets
  (org_id, provider, bucket_start, coalesce(workspace_id,''), coalesce(description,''));
create index if not exists cost_buckets_org_time_idx on public.cost_buckets (org_id, bucket_start desc);
alter table public.cost_buckets enable row level security;
create policy "Allow public read" on public.cost_buckets for select using (true);

create table if not exists public.entity_mappings (
  id text primary key,
  org_id text not null default 'org-default',
  provider text not null default 'anthropic',
  dimension text not null check (dimension in ('api_key_id','workspace_id')),
  dimension_value text not null,
  label text,
  mapped_user_email text,
  mapped_team text,
  created_at timestamptz not null default now(),
  unique (org_id, provider, dimension, dimension_value)
);
alter table public.entity_mappings enable row level security;
create policy "Allow public read" on public.entity_mappings for select using (true);
create policy "Allow public write" on public.entity_mappings for all using (true) with check (true);

create table if not exists public.compliance_connections (
  id text primary key,
  org_id text not null default 'org-default',
  provider text not null default 'anthropic',
  vault_secret_id uuid,
  compliance_key_last4 text,
  granted_scopes text[] not null default '{}'::text[],
  status text not null default 'disconnected' check (status in ('disconnected','connected','invalid')),
  last_validated_at timestamptz,
  created_by text,
  created_at timestamptz not null default now()
);
alter table public.compliance_connections enable row level security;
-- no anon/authenticated policy — service_role only

-- ── Vault-backed secret storage RPCs (service_role only) ─────────────────
-- These use Supabase Vault (pgsodium-backed) so a customer's Anthropic API
-- key is encrypted at rest and never readable via the anon/authenticated
-- PostgREST roles, only via these SECURITY DEFINER functions called from
-- edge functions using the service role client.

create or replace function public.peek_upsert_provider_connection(
  p_org_id text, p_provider text, p_key_type text, p_secret text, p_last4 text
) returns text
language plpgsql
security definer
set search_path = public, vault
as $$
declare
  v_id text := 'conn-' || p_provider || '-' || p_org_id;
  v_secret_id uuid;
begin
  select vault_secret_id into v_secret_id from public.provider_connections where id = v_id;

  if v_secret_id is not null then
    perform vault.update_secret(v_secret_id, p_secret);
  else
    v_secret_id := vault.create_secret(p_secret, v_id, 'Peek provider connection secret');
  end if;

  insert into public.provider_connections (id, org_id, provider, key_type, vault_secret_id, admin_key_last4, status, last_validated_at, updated_at)
  values (v_id, p_org_id, p_provider, p_key_type, v_secret_id, p_last4, 'connected', now(), now())
  on conflict (id) do update set
    vault_secret_id = excluded.vault_secret_id,
    admin_key_last4 = excluded.admin_key_last4,
    status = 'connected',
    last_validated_at = now(),
    updated_at = now();

  return v_id;
end;
$$;
revoke all on function public.peek_upsert_provider_connection(text,text,text,text,text) from public, anon, authenticated;
grant execute on function public.peek_upsert_provider_connection(text,text,text,text,text) to service_role;

create or replace function public.peek_get_provider_secret(p_org_id text, p_provider text, p_key_type text)
returns text
language sql
security definer
set search_path = public, vault
as $$
  select ds.decrypted_secret
  from public.provider_connections pc
  join vault.decrypted_secrets ds on ds.id = pc.vault_secret_id
  where pc.org_id = p_org_id and pc.provider = p_provider and pc.key_type = p_key_type and pc.status = 'connected';
$$;
revoke all on function public.peek_get_provider_secret(text,text,text) from public, anon, authenticated;
grant execute on function public.peek_get_provider_secret(text,text,text) to service_role;

create or replace function public.peek_upsert_compliance_connection(
  p_org_id text, p_provider text, p_secret text, p_last4 text, p_scopes text[]
) returns text
language plpgsql
security definer
set search_path = public, vault
as $$
declare
  v_id text := 'compliance-' || p_provider || '-' || p_org_id;
  v_secret_id uuid;
begin
  select vault_secret_id into v_secret_id from public.compliance_connections where id = v_id;

  if v_secret_id is not null then
    perform vault.update_secret(v_secret_id, p_secret);
  else
    v_secret_id := vault.create_secret(p_secret, v_id, 'Peek compliance connection secret');
  end if;

  insert into public.compliance_connections (id, org_id, provider, vault_secret_id, compliance_key_last4, granted_scopes, status, last_validated_at)
  values (v_id, p_org_id, p_provider, v_secret_id, p_last4, p_scopes, 'connected', now())
  on conflict (id) do update set
    vault_secret_id = excluded.vault_secret_id,
    compliance_key_last4 = excluded.compliance_key_last4,
    granted_scopes = excluded.granted_scopes,
    status = 'connected',
    last_validated_at = now();

  return v_id;
end;
$$;
revoke all on function public.peek_upsert_compliance_connection(text,text,text,text,text[]) from public, anon, authenticated;
grant execute on function public.peek_upsert_compliance_connection(text,text,text,text,text[]) to service_role;

create or replace function public.peek_get_compliance_secret(p_org_id text, p_provider text)
returns text
language sql
security definer
set search_path = public, vault
as $$
  select ds.decrypted_secret
  from public.compliance_connections cc
  join vault.decrypted_secrets ds on ds.id = cc.vault_secret_id
  where cc.org_id = p_org_id and cc.provider = p_provider and cc.status = 'connected';
$$;
revoke all on function public.peek_get_compliance_secret(text,text) from public, anon, authenticated;
grant execute on function public.peek_get_compliance_secret(text,text) to service_role;
