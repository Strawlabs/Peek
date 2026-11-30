/* eslint-disable react-refresh/only-export-components */
import React, { createContext, useContext, useState, useEffect, useCallback } from 'react';
import type { User as SupabaseAuthUser } from '@supabase/supabase-js';
import { supabase } from '../lib/supabase';
import { generateDynamicRecommendations } from '../utils/aiRecommendationEngine';
import { canAdminister, isMemberRole, memberRoleToUiRole, pickCurrentOrg, stripSecrets } from '../lib/security';
import type { MemberRole } from '../lib/security';

// ─── Types ────────────────────────────────────────────────────────────────────

export interface VirtualKey {
  id: string;
  org_id: string;
  team: string;
  name: string;
  key_prefix: string;
  key_hash: string;
  active: boolean;
  created_at?: string;
}

export interface Provider {
  id: string;
  name: string;
  status: 'connected' | 'disconnected';
  apiKey: string;
  models: string[];
}

export interface TelemetryRequest {
  id: string;
  provider: string;
  model: string;
  tokens_in: number;
  tokens_out: number;
  cost: number;
  latency: number;
  timestamp: number;
  team: string;
  project: string;
  department: string;
  workflow: string;
  customer: string;
  prompt: string | null;
  response: string | null;
  status: string;
  activity_type?: string;
  tool?: string;
  source?: 'proxy' | 'copilot_api' | 'cursor_logs' | 'provider_dashboard' | 'csv_import';
  user_id?: string;
  project_id?: string;
  actual_cost?: number;
  metadata?: Record<string, unknown>;
}

export interface Policy {
  id: string;
  name: string;
  description: string;
  type: string;
  active: boolean;
  action: 'block' | 'flag';
}

export interface Budget {
  limit: number;
  spent: number;
}

export interface Recommendation {
  id: string;
  title: string;
  category: string;
  suggestion: string;
  savings: number;
  confidence: number;
  status: 'active' | 'applied' | 'dismissed';
  evidence: string;
}

export interface Outcome {
  id: string;
  workflow: string;
  department: string;
  metricName: string;
  volume: number;
  costPerOutcome: number;
  roiScore: 'High' | 'Medium' | 'Low';
  necessity: 'AI Essential' | 'AI Recommended' | 'Hybrid' | 'Rule-Based Preferred';
}

export interface Organization {
  id: string;
  name: string;
  logo?: string;
  subscriptionPlan: 'Starter' | 'Pro' | 'Enterprise';
  region?: string;
  created_at?: string;
}

export interface ConnectedModel {
  id: string;
  name: string;
  providerId: string;
  providerName: string;
  status: 'Active' | 'Beta' | 'Deprecated';
  capabilities: ('Vision' | 'Function Calling' | 'Code' | 'Embedding' | 'Audio' | 'Reasoning')[];
  contextWindow: string;
  maxOutputTokens: string;
  pricingPrompt: string;
  pricingCompletion: string;
  requestsCount?: number;
}

export interface User {
  id: string;
  org_id?: string;
  name: string;
  email: string;
  role: string;
  status: 'Active' | 'Pending';
}

export interface Notification {
  channel: 'slack' | 'teams' | 'system';
  type: 'pii' | 'budget' | 'policy' | 'test';
  title: string;
  body: string;
  destination: string;
  timestamp: number;
}

export interface ChannelConfig {
  id: 'slack' | 'teams';
  name: string;
  webhookUrl: string;
  targetChannel: string;
  connected: boolean;
}

export interface EnterpriseIntegration {
  id: 'datadog' | 'jira' | 'snowflake' | 'pagerduty';
  name: string;
  desc: string;
  icon: string;
  connected: boolean;
  config: Record<string, string>;
}


// ─── Pricing lookup (no mock data — used only for cost calculations) ──────────

export const PROVIDER_PRICING: Record<string, Record<string, { input: number; output: number }>> = {
  openai: {
    'gpt-4o': { input: 5.00, output: 15.00 },
    'gpt-4o-mini': { input: 0.15, output: 0.60 },
    'gpt-3.5-turbo': { input: 0.50, output: 1.50 },
    'o1-preview': { input: 15.00, output: 60.00 }
  },
  anthropic: {
    'claude-3-5-sonnet': { input: 3.00, output: 15.00 },
    'claude-3-haiku': { input: 0.25, output: 1.25 },
    'claude-3-opus': { input: 15.00, output: 75.00 }
  },
  gemini: {
    'gemini-1.5-flash': { input: 0.075, output: 0.30 },
    'gemini-1.5-pro': { input: 1.25, output: 5.00 }
  },
  'azure-openai': {
    'gpt-4-azure': { input: 10.00, output: 30.00 }
  },
  'aws-bedrock': {
    'claude-3-sonnet-bedrock': { input: 3.00, output: 15.00 }
  },
  local: {
    'llama-3-local': { input: 0.00, output: 0.00 },
    'mistral-nemo-local': { input: 0.00, output: 0.00 }
  }
};

// Telemetry and virtual keys are no longer cached in localStorage: the cache
// mixed tenants on a shared browser and kept key material client-side (S1).
const LEGACY_LOCAL_KEYS = ['peek_telemetry_requests', 'peek_virtual_api_keys', 'peek_organizations'];
const clearLegacyLocalState = () => {
  try {
    LEGACY_LOCAL_KEYS.forEach(k => localStorage.removeItem(k));
  } catch {
    // storage unavailable (private mode); nothing to clear
  }
};

// Cosmetic org settings that are not stored in the database yet.
type OrgPrefs = Pick<Organization, 'subscriptionPlan' | 'logo' | 'region'>;
const readOrgPrefs = (): Record<string, Partial<OrgPrefs>> => {
  try {
    return JSON.parse(localStorage.getItem('peek_org_prefs') || '{}');
  } catch {
    return {};
  }
};
const writeOrgPref = (orgId: string, prefs: Partial<OrgPrefs>) => {
  try {
    const all = readOrgPrefs();
    all[orgId] = { ...all[orgId], ...prefs };
    localStorage.setItem('peek_org_prefs', JSON.stringify(all));
  } catch {
    // ignore storage failures; prefs are cosmetic
  }
};

// Credentials are never written to browser storage (S1, finding F8).
const sanitizeChannels = (list: ChannelConfig[]): ChannelConfig[] =>
  list.map(c => ({ ...c, webhookUrl: '' }));
const sanitizeIntegrations = (list: EnterpriseIntegration[]): EnterpriseIntegration[] =>
  list.map(i => ({ ...i, config: stripSecrets(i.config) as Record<string, string> }));

// ─── Seed data — only used when tables are empty (runs once per fresh DB) ─────

const SEED_PROVIDERS: Provider[] = [
  { id: 'openai',      name: 'OpenAI',           status: 'connected',    apiKey: 'sk-proj-••••••••••••••••', models: ['gpt-4o', 'gpt-3.5-turbo'] },
  { id: 'anthropic',   name: 'Anthropic',         status: 'connected',    apiKey: 'sk-ant-••••••••••••••••',  models: ['claude-3-5-sonnet', 'claude-3-haiku'] },
  { id: 'gemini',      name: 'Gemini',            status: 'connected',    apiKey: 'AIzaSy••••••••••••••••',   models: ['gemini-1.5-flash', 'gemini-1.5-pro'] },
  { id: 'azure-openai',name: 'Azure OpenAI',      status: 'disconnected', apiKey: '',                         models: ['gpt-4-azure'] },
  { id: 'aws-bedrock', name: 'AWS Bedrock',       status: 'disconnected', apiKey: '',                         models: ['claude-3-sonnet-bedrock'] },
  { id: 'local',       name: 'Local Inference',   status: 'connected',    apiKey: 'local-key',                models: ['llama-3-local'] }
];

const SEED_POLICIES: Policy[] = [
  { id: 'pol-pii',      name: 'PII Protection (Anti-leakage)',  description: 'Scan prompt text for SSN, credit cards, or emails. Flag and mask or block.', type: 'data_leakage',      active: true,  action: 'block' },
  { id: 'pol-models',   name: 'Approved Model Guardrails',      description: 'Restrict production environments from using non-approved or premium cost models.', type: 'model_restriction', active: true,  action: 'flag'  },
  { id: 'pol-residency',name: 'Data Residency Standard',        description: 'Ensure customer data does not leave US region.', type: 'residency', active: false, action: 'flag'  }
];

const SEED_BUDGETS = [
  { team: 'Engineering',     limit_amount: 25000, spent: 0 },
  { team: 'Customer Success', limit_amount: 15000, spent: 0 },
  { team: 'Marketing',       limit_amount: 10000, spent: 0 },
  { team: 'Product Design',  limit_amount: 8000,  spent: 0 },
  { team: 'Research',        limit_amount: 5000,  spent: 0 }
];

const SEED_RECOMMENDATIONS: Recommendation[] = [
  { id: 'rec-001', title: 'Transition Support Chatbot to Gemini 1.5 Flash', category: 'cost', suggestion: 'The Support Chatbot workflow is currently running on Claude 3.5 Sonnet. Over 90% of requests are basic classification tasks. Transitioning to Gemini 1.5 Flash will reduce cost by ~85%.', savings: 4500, confidence: 92, status: 'active', evidence: '90% of requests have < 3 sentences and output simple classification tags.' },
  { id: 'rec-002', title: 'Configure rate-limiting on ContentGen-Agent keys', category: 'governance', suggestion: 'The Marketing ContentGen-Agent generated 42% cost growth this week due to an infinite-loop bug in review code.', savings: 1200, confidence: 98, status: 'active', evidence: 'Marketing team API key generated 150 requests/min between 2:00 AM and 4:00 AM on Sunday.' },
  { id: 'rec-003', title: 'Enable Local Llama-3 for draft reviews', category: 'optimization', suggestion: 'Engineering CI/CD review workflows are using GPT-4o for draft-stage reviews. Moving draft reviews to a local Llama-3 server is free.', savings: 1800, confidence: 88, status: 'active', evidence: 'Draft review tasks do not require premium model capabilities.' }
];

const SEED_OUTCOMES = [
  { id: 'w-cs',  workflow: 'Support Chatbot', department: 'Customer Success', metric_name: 'Zendesk Tickets Resolved',  volume: 15400, cost_per_outcome: 0.42, roi_score: 'High',   necessity: 'AI Essential'           },
  { id: 'w-eng', workflow: 'CI/CD Review',    department: 'Engineering',      metric_name: 'PRs Reviewed',              volume: 8500,  cost_per_outcome: 0.15, roi_score: 'Medium', necessity: 'AI Recommended'         },
  { id: 'w-mkt', workflow: 'Campaign Gen',    department: 'Marketing',        metric_name: 'Campaign Drafts Generated', volume: 1200,  cost_per_outcome: 0.35, roi_score: 'Low',    necessity: 'Rule-Based Preferred'   },
  { id: 'w-res', workflow: 'Paper Analysis',  department: 'Research',         metric_name: 'Papers Processed',          volume: 450,   cost_per_outcome: 0.00, roi_score: 'High',   necessity: 'Hybrid'                 }
];

const SEED_USERS: User[] = [
  { id: 'u1', name: 'Sarah Jenkins', email: 'sarah.jenkins@peek.ai', role: 'Super Admin',        status: 'Active' },
  { id: 'u2', name: 'James Carter',  email: 'j.carter@peek.ai',      role: 'Governance Manager', status: 'Active' },
  { id: 'u3', name: 'Elena Rostova', email: 'e.rostova@peek.ai',     role: 'Viewer',             status: 'Active' }
];

// ─── Telemetry seeder — generates demo requests using providers from DB ───────

function generateSeedRequests(dbProviders: Provider[], orgId: string = 'org-default'): { requests: TelemetryRequest[]; budgetSpend: Record<string, number> } {
  const days = 30;
  const teams = ['Engineering', 'Customer Success', 'Marketing', 'Product Design', 'Research'];
  const departments: Record<string, string> = {
    'Engineering': 'R&D', 'Customer Success': 'Operations',
    'Marketing': 'GTM', 'Product Design': 'R&D', 'Research': 'R&D'
  };
  const workflows: Record<string, string[]> = {
    'Engineering': ['CI/CD Review', 'Code Autocomplete', 'Doc Synthesis'],
    'Customer Success': ['Email Triage', 'Support Chatbot', 'FAQ Search'],
    'Marketing': ['Campaign Gen', 'Copywriting Drafts', 'SEO Tagging'],
    'Product Design': ['UI Layout Copy', 'Design Reviews'],
    'Research': ['Paper Analysis', 'Literature Review']
  };
  const customers = ['Alphabet Corp', 'Stripe Inc', 'Vercel Group', 'None'];
  const connectedProviders = dbProviders.filter(p => p.status === 'connected');
  if (connectedProviders.length === 0) return { requests: [], budgetSpend: {} };

  const newRequests: TelemetryRequest[] = [];
  const budgetSpend: Record<string, number> = {};
  const now = Date.now();
  const msPerDay = 24 * 60 * 60 * 1000;
  const totalRequests = days * 30;

  for (let i = 0; i < totalRequests; i++) {
    const timestamp = now - Math.random() * days * msPerDay;
    const team = teams[Math.floor(Math.random() * teams.length)];
    const department = departments[team];
    const workflow = workflows[team][Math.floor(Math.random() * workflows[team].length)];
    const prov = connectedProviders[Math.floor(Math.random() * connectedProviders.length)];
    const model = prov.models[Math.floor(Math.random() * prov.models.length)];
    const tokensIn = Math.floor(Math.random() * 5000) + 100;
    const tokensOut = Math.floor(Math.random() * 2000) + 50;
    const rates = PROVIDER_PRICING[prov.id]?.[model] || { input: 0, output: 0 };
    const cost = parseFloat((((tokensIn * rates.input) + (tokensOut * rates.output)) / 1_000_000).toFixed(6));
    let baseLatency = 0.5;
    if (model.includes('flash') || model.includes('haiku') || model.includes('3.5-turbo') || model.includes('local')) baseLatency = 0.15;
    else if (model.includes('pro') || model.includes('gpt-4o') || model.includes('sonnet')) baseLatency = 1.6;
    const latency = parseFloat((baseLatency + Math.random() * 1.2).toFixed(2));
    let status = 'Optimal';
    const violatesPII = Math.random() < 0.02;
    const violatesModel = model === 'gpt-4o' && team === 'Marketing' && Math.random() < 0.05;
    if (violatesPII) status = 'PII Leak Flagged';
    else if (violatesModel) status = 'Policy Flagged';
    else if (cost > 0.05) status = 'High Cost';
    const prompt = violatesPII
      ? `Retrieve user email user_id_33@gmail.com and process credit card 4111-2222-3333-4444...`
      : `Process workflow tasks for ${workflow}`;
    newRequests.push({
      id: 'req-' + Math.random().toString(36).substring(2, 11),
      org_id: orgId,
      provider: prov.id, model, tokens_in: tokensIn, tokens_out: tokensOut,
      cost, latency, timestamp, team,
      project: 'Project-' + ['Phoenix', 'Sentinel', 'Keystone', 'Nebula'][Math.floor(Math.random() * 4)],
      department, workflow, customer: customers[Math.floor(Math.random() * customers.length)],
      prompt, response: `Simulated response from ${model}. Processed ${tokensIn + tokensOut} tokens in ${latency}s.`, status
    } as TelemetryRequest);
    budgetSpend[team] = (budgetSpend[team] || 0) + cost;
  }
  newRequests.sort((a, b) => a.timestamp - b.timestamp);
  return { requests: newRequests, budgetSpend };
}

// ─── Helper: map provider row from DB ────────────────────────────────────────

function mapProvider(p: Record<string, unknown>): Provider {
  return {
    id: p.id as string,
    name: p.name as string,
    status: (p.status as string) as 'connected' | 'disconnected',
    apiKey: (p.api_key as string) || '',
    models: (p.models as string[]) || []
  };
}

function mapOutcome(o: Record<string, unknown>): Outcome {
  return {
    id: o.id as string,
    workflow: o.workflow as string,
    department: o.department as string,
    metricName: o.metric_name as string,
    volume: o.volume as number,
    costPerOutcome: Number(o.cost_per_outcome),
    roiScore: o.roi_score as 'High' | 'Medium' | 'Low',
    necessity: o.necessity as Outcome['necessity']
  };
}

// ─── Context type ─────────────────────────────────────────────────────────────

interface StateContextType {
  organizations: Organization[];
  currentOrganization: Organization;
  switchOrganization: (orgId: string) => void;
  createOrganization: (name: string, plan: 'Starter' | 'Pro' | 'Enterprise', logo?: string) => Promise<void>;
  updateOrganization: (id: string, updates: Partial<Organization>) => Promise<void>;
  connectedModels: ConnectedModel[];
  connectProviderWithCredentials: (providerId: string, apiKey: string, endpoint?: string, region?: string) => Promise<{ success: boolean; models: string[]; error?: string }>;
  sendPasswordResetEmail: (email: string) => Promise<{ success: boolean; error?: string }>;
  providers: Provider[];
  requests: TelemetryRequest[];
  setRequests: React.Dispatch<React.SetStateAction<TelemetryRequest[]>>;
  policies: Policy[];
  budgets: Record<string, Budget>;
  recommendations: Recommendation[];
  outcomes: Outcome[];
  users: User[];
  notifications: Notification[];
  channels: ChannelConfig[];
  enterpriseIntegrations: EnterpriseIntegration[];
  loading: boolean;
  error: string | null;
  currentUserRole: 'Super Admin' | 'Governance Manager' | 'Viewer';
  currentMemberRole: MemberRole | null;
  apiKeys: VirtualKey[];
  generateVirtualKey: (team: string, name: string) => Promise<{ success: boolean; rawKey?: string; error?: string }>;
  revokeVirtualKey: (id: string) => Promise<void>;
  updateBudgetLimit: (team: string, limit: number) => Promise<void>;
  togglePolicy: (id: string) => Promise<void>;
  addPolicy: (name: string, description: string, type: string, action: 'block' | 'flag') => Promise<void>;
  applyRecommendation: (id: string) => Promise<void>;
  dismissRecommendation: (id: string) => Promise<void>;
  toggleProvider: (id: string, apiKey?: string) => Promise<void>;
  inviteUser: (name: string, email: string, role: string) => Promise<void>;
  refreshUsers: () => Promise<void>;
  deleteUser: (id: string) => Promise<{ success: boolean; error?: string }>;
  updateUserRole: (id: string, role: string) => Promise<void>;
  activateUser: (id: string) => Promise<void>;
  sendTestNotification: (channelId: 'slack' | 'teams', channelName: string, destination: string) => Promise<void>;
  updateChannelConfig: (id: 'slack' | 'teams', webhookUrl: string, targetChannel: string, connected: boolean) => void;
  updateEnterpriseIntegration: (id: 'datadog' | 'jira' | 'snowflake' | 'pagerduty', connected: boolean, config: Record<string, string>) => void;
  routeGatewayRequest: (
    prompt: string, provider: string, model: string,
    team: string, environment: string, workflow: string, customer: string
  ) => Promise<{ success: boolean; trace: string[]; cost: number; tokens: number; latency: number }>;
  runRecommendationScan: () => void;
  resetSystemState: () => Promise<void>;
  authSession: SupabaseAuthUser | null;
  signOut: () => Promise<void>;
  updatePassword: (password: string) => Promise<{ success: boolean; error: string | null }>;
}

const StateContext = createContext<StateContextType | undefined>(undefined);

const NO_ORGANIZATION: Organization = { id: '', name: 'No organization', subscriptionPlan: 'Starter' };

export const DISCOVERABLE_MODELS: Record<string, ConnectedModel[]> = {
  openai: [
    { id: 'gpt-4o', name: 'GPT-4o (Omni)', providerId: 'openai', providerName: 'OpenAI', status: 'Active', capabilities: ['Vision', 'Function Calling', 'Code', 'Audio'], contextWindow: '128,000 tokens', maxOutputTokens: '4,096 tokens', pricingPrompt: '$5.00 / 1M tokens', pricingCompletion: '$15.00 / 1M tokens' },
    { id: 'gpt-4o-mini', name: 'GPT-4o Mini', providerId: 'openai', providerName: 'OpenAI', status: 'Active', capabilities: ['Vision', 'Function Calling', 'Code'], contextWindow: '128,000 tokens', maxOutputTokens: '16,384 tokens', pricingPrompt: '$0.15 / 1M tokens', pricingCompletion: '$0.60 / 1M tokens' },
    { id: 'gpt-3.5-turbo', name: 'GPT-3.5 Turbo', providerId: 'openai', providerName: 'OpenAI', status: 'Active', capabilities: ['Function Calling', 'Code'], contextWindow: '16,385 tokens', maxOutputTokens: '4,096 tokens', pricingPrompt: '$0.50 / 1M tokens', pricingCompletion: '$1.50 / 1M tokens' },
    { id: 'o1-preview', name: 'o1-preview (Reasoning)', providerId: 'openai', providerName: 'OpenAI', status: 'Beta', capabilities: ['Reasoning', 'Code'], contextWindow: '128,000 tokens', maxOutputTokens: '32,768 tokens', pricingPrompt: '$15.00 / 1M tokens', pricingCompletion: '$60.00 / 1M tokens' },
  ],
  anthropic: [
    { id: 'claude-3-5-sonnet', name: 'Claude 3.5 Sonnet', providerId: 'anthropic', providerName: 'Anthropic', status: 'Active', capabilities: ['Vision', 'Function Calling', 'Code'], contextWindow: '200,000 tokens', maxOutputTokens: '8,192 tokens', pricingPrompt: '$3.00 / 1M tokens', pricingCompletion: '$15.00 / 1M tokens' },
    { id: 'claude-3-haiku', name: 'Claude 3 Haiku', providerId: 'anthropic', providerName: 'Anthropic', status: 'Active', capabilities: ['Vision', 'Code'], contextWindow: '200,000 tokens', maxOutputTokens: '4,096 tokens', pricingPrompt: '$0.25 / 1M tokens', pricingCompletion: '$1.25 / 1M tokens' },
    { id: 'claude-3-opus', name: 'Claude 3 Opus', providerId: 'anthropic', providerName: 'Anthropic', status: 'Active', capabilities: ['Vision', 'Function Calling', 'Code'], contextWindow: '200,000 tokens', maxOutputTokens: '4,096 tokens', pricingPrompt: '$15.00 / 1M tokens', pricingCompletion: '$75.00 / 1M tokens' },
  ],
  gemini: [
    { id: 'gemini-1.5-flash', name: 'Gemini 1.5 Flash', providerId: 'gemini', providerName: 'Google Gemini', status: 'Active', capabilities: ['Vision', 'Audio', 'Function Calling', 'Code'], contextWindow: '1,000,000 tokens', maxOutputTokens: '8,192 tokens', pricingPrompt: '$0.075 / 1M tokens', pricingCompletion: '$0.30 / 1M tokens' },
    { id: 'gemini-1.5-pro', name: 'Gemini 1.5 Pro', providerId: 'gemini', providerName: 'Google Gemini', status: 'Active', capabilities: ['Vision', 'Audio', 'Function Calling', 'Code', 'Reasoning'], contextWindow: '2,000,000 tokens', maxOutputTokens: '8,192 tokens', pricingPrompt: '$1.25 / 1M tokens', pricingCompletion: '$5.00 / 1M tokens' },
  ],
  'azure-openai': [
    { id: 'gpt-4-azure', name: 'GPT-4 Azure Enterprise', providerId: 'azure-openai', providerName: 'Azure OpenAI', status: 'Active', capabilities: ['Function Calling', 'Code'], contextWindow: '128,000 tokens', maxOutputTokens: '4,096 tokens', pricingPrompt: '$10.00 / 1M tokens', pricingCompletion: '$30.00 / 1M tokens' },
  ],
  'aws-bedrock': [
    { id: 'claude-3-sonnet-bedrock', name: 'Claude 3 Sonnet (Bedrock)', providerId: 'aws-bedrock', providerName: 'AWS Bedrock', status: 'Active', capabilities: ['Vision', 'Function Calling'], contextWindow: '200,000 tokens', maxOutputTokens: '4,096 tokens', pricingPrompt: '$3.00 / 1M tokens', pricingCompletion: '$15.00 / 1M tokens' },
  ],
  local: [
    { id: 'llama-3-local', name: 'Llama 3 70B (Ollama / Local)', providerId: 'local', providerName: 'Local Inference Engine', status: 'Active', capabilities: ['Code', 'Function Calling'], contextWindow: '32,768 tokens', maxOutputTokens: '4,096 tokens', pricingPrompt: '$0.00 / Local', pricingCompletion: '$0.00 / Local' },
    { id: 'mistral-nemo-local', name: 'Mistral NeMo 12B (Local)', providerId: 'local', providerName: 'Local Inference Engine', status: 'Active', capabilities: ['Code'], contextWindow: '128,000 tokens', maxOutputTokens: '4,096 tokens', pricingPrompt: '$0.00 / Local', pricingCompletion: '$0.00 / Local' },
  ]
};

// ─── Provider ─────────────────────────────────────────────────────────────────

export const StateProvider: React.FC<{ children: React.ReactNode }> = ({ children }) => {
  // Organizations and roles come only from org_members (S1). localStorage just
  // remembers which org was last selected, and only if the user belongs to it.
  const [authSession, setAuthSession] = useState<SupabaseAuthUser | null>(null);
  const [organizations, setOrganizations] = useState<Organization[]>([]);
  const [memberRoles, setMemberRoles] = useState<Record<string, MemberRole>>({});
  const [currentOrgId, setCurrentOrgId] = useState<string>('');

  const currentOrganization = organizations.find(o => o.id === currentOrgId) || organizations[0] || NO_ORGANIZATION;
  const currentMemberRole: MemberRole | null = memberRoles[currentOrgId] ?? null;
  const isCurrentOrgMember = currentMemberRole !== null;

  const rememberOrg = (orgId: string) => {
    setCurrentOrgId(orgId);
    try {
      localStorage.setItem('peek_current_org_id', orgId);
    } catch {
      // ignore storage failures
    }
  };

  const loadMemberships = useCallback(async (authUser: SupabaseAuthUser, preferOrgId?: string) => {
    const query = () => supabase
      .from('org_members')
      .select('org_id, role, organizations ( id, name, created_at )')
      .eq('user_id', authUser.id);

    // Activates any pending invited profile rows for this user.
    const { error: claimErr } = await supabase.rpc('claim_my_profile');
    if (claimErr) console.warn('[Peek] claim_my_profile failed:', claimErr.message);

    let { data, error: memberErr } = await query();

    // First sign-in with no membership: create a personal workspace owned by this user.
    if (!memberErr && (data?.length ?? 0) === 0) {
      const display = (authUser.user_metadata?.name as string | undefined)?.trim() || authUser.email?.split('@')[0] || 'My';
      const { error: createErr } = await supabase.rpc('create_organization', { p_name: `${display}'s workspace` });
      if (createErr) {
        console.warn('[Peek] create_organization failed:', createErr.message);
      } else {
        ({ data, error: memberErr } = await query());
      }
    }

    if (memberErr) {
      console.warn('[Peek] Failed to load memberships:', memberErr.message);
      return;
    }

    const prefs = readOrgPrefs();
    const rows = (data ?? []) as Array<{ org_id: string; role: string; organizations: unknown }>;
    const orgs: Organization[] = rows.map(r => {
      const raw = Array.isArray(r.organizations) ? r.organizations[0] : r.organizations;
      const org = (raw ?? {}) as { name?: string; created_at?: string };
      return {
        id: r.org_id,
        name: org.name ?? r.org_id,
        created_at: org.created_at,
        subscriptionPlan: prefs[r.org_id]?.subscriptionPlan ?? 'Starter',
        logo: prefs[r.org_id]?.logo,
        region: prefs[r.org_id]?.region,
      };
    });
    const roles: Record<string, MemberRole> = {};
    rows.forEach(r => { if (isMemberRole(r.role)) roles[r.org_id] = r.role; });

    setOrganizations(orgs);
    setMemberRoles(roles);

    let remembered: string | null = preferOrgId ?? null;
    if (!remembered) {
      try {
        remembered = localStorage.getItem('peek_current_org_id');
      } catch {
        remembered = null;
      }
    }
    const next = pickCurrentOrg(orgs.map(o => o.id), remembered);
    if (next) rememberOrg(next);
  }, []);

  const switchOrganization = (orgId: string) => {
    if (memberRoles[orgId]) rememberOrg(orgId);
  };

  const createOrganization = async (name: string, subscriptionPlan: 'Starter' | 'Pro' | 'Enterprise', logo?: string) => {
    const { data: newOrgId, error: createErr } = await supabase.rpc('create_organization', { p_name: name });
    if (createErr || typeof newOrgId !== 'string') {
      console.error('createOrganization failed:', createErr?.message);
      return;
    }
    writeOrgPref(newOrgId, { subscriptionPlan, logo: logo || undefined, region: 'US-East (Virginia)' });
    if (authSession) await loadMemberships(authSession, newOrgId);
  };

  const updateOrganization = async (id: string, updates: Partial<Organization>) => {
    const { name, subscriptionPlan, logo, region } = updates;
    setOrganizations(prev => prev.map(o => o.id === id ? { ...o, ...updates } : o));
    writeOrgPref(id, { subscriptionPlan, logo, region });
    if (name !== undefined) {
      const { error: updErr } = await supabase.from('organizations').update({ name }).eq('org_id', currentOrgId).eq('id', id);
      if (updErr) console.error('updateOrganization failed:', updErr.message);
    }
  };

  const [providers, setProviders] = useState<Provider[]>([]);
  const [requests, setRequests] = useState<TelemetryRequest[]>([]);
  const [policies, setPolicies] = useState<Policy[]>([]);
  const [budgets, setBudgets] = useState<Record<string, Budget>>({});
  const [recommendations, setRecommendations] = useState<Recommendation[]>([]);
  const [outcomes, setOutcomes] = useState<Outcome[]>([]);
  const [users, setUsers] = useState<User[]>([]);
  const [apiKeys, setApiKeys] = useState<VirtualKey[]>([]);
  const [notifications, setNotifications] = useState<Notification[]>([]);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);

  const [channels, setChannels] = useState<ChannelConfig[]>(() => {
    if (typeof window !== 'undefined') {
      const saved = localStorage.getItem('peek_notification_channels');
      if (saved) {
        try {
          return sanitizeChannels(JSON.parse(saved));
        } catch (e) {
          console.error('Failed to parse channels from localStorage', e);
        }
      }
    }
    return [
      {
        id: 'slack',
        name: 'Slack Alerts',
        webhookUrl: '',
        targetChannel: '#governance-alerts',
        connected: false,
      },
      {
        id: 'teams',
        name: 'Microsoft Teams',
        webhookUrl: '',
        targetChannel: 'AI Governance',
        connected: false,
      },
    ];
  });

  const updateChannelConfig = (id: 'slack' | 'teams', webhookUrl: string, targetChannel: string, connected: boolean) => {
    setChannels(prev => {
      const updated = prev.map(c => c.id === id ? { ...c, webhookUrl, targetChannel, connected } : c);
      localStorage.setItem('peek_notification_channels', JSON.stringify(sanitizeChannels(updated)));
      return updated;
    });
  };

  const [enterpriseIntegrations, setEnterpriseIntegrations] = useState<EnterpriseIntegration[]>(() => {
    if (typeof window !== 'undefined') {
      const saved = localStorage.getItem('peek_enterprise_integrations');
      if (saved) {
        try {
          return sanitizeIntegrations(JSON.parse(saved));
        } catch (e) {
          console.error('Failed to parse enterprise integrations', e);
        }
      }
    }
    return [
      { id: 'datadog', name: 'Datadog', desc: 'Export telemetry metrics to Datadog dashboards.', icon: 'monitoring', connected: false, config: { apiKey: '', site: 'datadoghq.com' } },
      { id: 'jira', name: 'Jira', desc: 'Auto-create tickets for policy violations and cost anomalies.', icon: 'bug_report', connected: false, config: { siteUrl: '', email: '', apiToken: '' } },
      { id: 'snowflake', name: 'Snowflake', desc: 'Sync AI spend data to your data warehouse.', icon: 'cloud', connected: false, config: { account: '', username: '', password: '' } },
      { id: 'pagerduty', name: 'PagerDuty', desc: 'Escalate critical governance incidents to on-call teams.', icon: 'notification_important', connected: false, config: { routingKey: '' } },
    ];
  });

  const updateEnterpriseIntegration = (id: 'datadog' | 'jira' | 'snowflake' | 'pagerduty', connected: boolean, config: Record<string, string>) => {
    setEnterpriseIntegrations(prev => {
      const updated = prev.map(item => item.id === id ? { ...item, connected, config } : item);
      localStorage.setItem('peek_enterprise_integrations', JSON.stringify(sanitizeIntegrations(updated)));
      return updated;
    });
  };

  // ─── Helper: push a simulated notification ────────────────────────────────
  const pushNotification = (n: Omit<Notification, 'timestamp'>) => {
    setNotifications(prev => [...prev, { ...n, timestamp: Date.now() }]);
  };

  const dispatchNotification = (
    type: 'pii' | 'budget' | 'policy',
    title: string,
    body: string,
    defaultSlackChannel: string,
    defaultTeamsChannel: string
  ) => {
    const slackChan = channels.find(c => c.id === 'slack');
    if (slackChan?.connected) {
      pushNotification({
        channel: 'slack',
        type,
        title,
        body,
        destination: slackChan.targetChannel || defaultSlackChannel,
      });
    }

    const teamsChan = channels.find(c => c.id === 'teams');
    if (teamsChan?.connected) {
      pushNotification({
        channel: 'teams',
        type,
        title,
        body,
        destination: teamsChan.targetChannel || defaultTeamsChannel,
      });
    }

    if (!slackChan?.connected && !teamsChan?.connected) {
      pushNotification({
        channel: 'system',
        type,
        title: `[System] ${title}`,
        body: `${body} (No external notification channels connected)`,
        destination: 'System Log',
      });
    }
  };

  // ─── 1. Initial load from Supabase + seed empty tables ─────────────────────

  useEffect(() => {
    const loadState = async () => {
      if (!isCurrentOrgMember) {
        // Not signed in, or no membership in this org yet: show nothing rather
        // than another tenant's data or seeded fallbacks.
        setProviders([]); setRequests([]); setPolicies([]); setBudgets({});
        setRecommendations([]); setOutcomes([]); setUsers([]); setApiKeys([]);
        setLoading(false);
        return;
      }
      try {
        setLoading(true);
        setError(null);

        const [
          { data: pData,   error: pErr   },
          { data: rData,   error: rErr   },
          { data: polData, error: polErr },
          { data: bData,   error: bErr   },
          { data: recData, error: recErr },
          { data: oData,   error: oErr   },
          { data: uData,   error: uErr   },
          { data: kData,   error: kErr   }
        ] = await Promise.all([
          supabase.from('providers').select('*'),
          supabase.from('requests').select('*').order('timestamp', { ascending: true }),
          supabase.from('policies').select('*'),
          supabase.from('budgets').select('*'),
          supabase.from('recommendations').select('*'),
          supabase.from('outcomes').select('*'),
          supabase.from('users').select('*'),
          supabase.from('api_keys').select('*')
        ]);

        if (pErr) console.warn('providers fetch warning:', pErr.message);
        if (polErr) console.warn('policies fetch warning:', polErr.message);
        if (bErr) console.warn('budgets fetch warning:', bErr.message);
        if (rErr) console.warn('requests fetch warning:', rErr.message);
        if (recErr) console.warn('recommendations fetch warning:', recErr.message);
        if (oErr) console.warn('outcomes fetch warning:', oErr.message);
        if (uErr) console.warn('users fetch warning:', uErr.message);
        if (kErr) console.warn('api_keys fetch warning:', kErr.message);

        // Helper to filter rows for current organization
        const forCurrentOrg = <T extends Record<string, unknown>>(rows: T[] | null): T[] => {
          if (!rows) return [];
          return rows.filter(row => row.org_id === currentOrgId);
        };

        // ── Seed providers if empty ──────────────────────────────────────────
        const canSeed = canAdminister(currentMemberRole);
        let liveProviders: Provider[] = forCurrentOrg(pData).map(p => mapProvider(p as Record<string, unknown>));
        if (liveProviders.length === 0 && canSeed) {
          const { data: seeded, error: seedPErr } = await supabase
            .from('providers')
            .insert(SEED_PROVIDERS.map(p => ({ id: p.id, org_id: currentOrgId, name: p.name, status: p.status, api_key: null, models: p.models })))
            .select();
          if (seedPErr) console.warn('Provider seed error:', seedPErr.message);
          liveProviders = (seeded || SEED_PROVIDERS).map(p => mapProvider(p as Record<string, unknown>));
        }
        setProviders(liveProviders);

        // ── Seed policies if empty ───────────────────────────────────────────
        let livePolicies: Policy[] = forCurrentOrg(polData) as Policy[];
        if (livePolicies.length === 0 && canSeed) {
          const { data: seededPol, error: seedPolErr } = await supabase
            .from('policies').insert(SEED_POLICIES.map(p => ({ ...p, org_id: currentOrgId }))).select();
          if (seedPolErr) console.warn('Policy seed error:', seedPolErr.message);
          livePolicies = (seededPol || SEED_POLICIES) as Policy[];
        }
        setPolicies(livePolicies);

        // ── Seed budgets if empty ────────────────────────────────────────────
        let liveBudgets: Record<string, Budget> = {};
        let budgetRows = forCurrentOrg(bData);
        if (budgetRows.length === 0 && canSeed) {
          const { data: seededB, error: seedBErr } = await supabase
            .from('budgets').insert(SEED_BUDGETS.map(b => ({ ...b, org_id: currentOrgId }))).select();
          if (seedBErr) console.warn('Budget seed error:', seedBErr.message);
          budgetRows = seededB || SEED_BUDGETS;
        }
        budgetRows.forEach((b: Record<string, unknown>) => {
          liveBudgets[b.team as string] = { limit: Number(b.limit_amount), spent: Number(b.spent) };
        });
        setBudgets(liveBudgets);

        // ── Seed recommendations if empty ────────────────────────────────────
        let liveRecs: Recommendation[] = forCurrentOrg(recData) as Recommendation[];
        if (liveRecs.length === 0 && canSeed) {
          const { data: seededRec, error: seedRecErr } = await supabase
            .from('recommendations').insert(SEED_RECOMMENDATIONS.map(r => ({ ...r, org_id: currentOrgId }))).select();
          if (seedRecErr) console.warn('Recommendations seed error:', seedRecErr.message);
          liveRecs = (seededRec || SEED_RECOMMENDATIONS) as Recommendation[];
        }

        // ── Seed outcomes if empty ───────────────────────────────────────────
        let liveOutcomes: Outcome[] = forCurrentOrg(oData).map(o => mapOutcome(o as Record<string, unknown>));
        if (liveOutcomes.length === 0 && canSeed) {
          const { data: seededO, error: seedOErr } = await supabase
            .from('outcomes').insert(SEED_OUTCOMES.map(o => ({ ...o, org_id: currentOrgId }))).select();
          if (seedOErr) console.warn('Outcomes seed error:', seedOErr.message);
          liveOutcomes = (seededO || SEED_OUTCOMES).map(o => mapOutcome(o as Record<string, unknown>));
        }
        setOutcomes(liveOutcomes);

        // ── Seed users if empty ──────────────────────────────────────────────
        let liveUsers: User[] = forCurrentOrg(uData) as User[];
        if (liveUsers.length === 0 && canSeed) {
          const { data: seededU, error: seedUErr } = await supabase
            .from('users').insert(SEED_USERS.map(u => ({ ...u, org_id: currentOrgId }))).select();
          if (seedUErr) console.warn('Users seed error:', seedUErr.message);
          liveUsers = (seededU || SEED_USERS) as User[];
        }
        setUsers(liveUsers);

        // ── Load & Merge Virtual API Keys from Supabase + LocalStorage ────
        const dbKeys: VirtualKey[] = forCurrentOrg(kData) as VirtualKey[];
        const sortedKeys = [...dbKeys].sort(
          (a, b) => new Date(b.created_at ?? 0).getTime() - new Date(a.created_at ?? 0).getTime()
        );
        setApiKeys(sortedKeys);

        // ── Load & Merge telemetry requests from Supabase + LocalStorage ─────
        const dbReqs: TelemetryRequest[] = forCurrentOrg(rData) as TelemetryRequest[];
        let liveRequests = [...dbReqs].sort((a, b) => a.timestamp - b.timestamp);

        if (liveRequests.length === 0 && canSeed && liveProviders.some(p => p.status === 'connected')) {
          console.log('[Peek] Seeding historical telemetry requests into Supabase & LocalStorage...');
          const { requests: seedReqs, budgetSpend } = generateSeedRequests(liveProviders, currentOrgId);
          const batchSize = 300;
          for (let i = 0; i < seedReqs.length; i += batchSize) {
            const { error: insErr } = await supabase.from('requests').insert(seedReqs.slice(i, i + batchSize));
            if (insErr) console.warn('Request batch seed error:', insErr.message);
          }
          // Update budget spend totals
          for (const team in budgetSpend) {
            const newSpent = (liveBudgets[team]?.spent || 0) + budgetSpend[team];
            await supabase.from('budgets').update({ spent: newSpent }).eq('org_id', currentOrgId).eq('team', team);
            liveBudgets = { ...liveBudgets, [team]: { ...liveBudgets[team], spent: newSpent } };
          }
          setBudgets({ ...liveBudgets });
          liveRequests = seedReqs;
        }

        setRequests(liveRequests);

        // ── Dynamically generate AI recommendations based on live telemetry ──
        const dynamicRecs = generateDynamicRecommendations(
          liveRequests,
          livePolicies,
          liveBudgets,
          liveProviders,
          liveRecs
        );
        setRecommendations(dynamicRecs);

      } catch (err) {
        const msg = err instanceof Error ? err.message : 'Unknown database error';
        console.error('[Peek] Fatal load error:', msg);
        setError(msg);
      } finally {
        setLoading(false);
      }
    };

    loadState();
  }, [currentOrgId, currentMemberRole, isCurrentOrgMember]);

  // ─── 2. Realtime subscriptions for ALL tables ───────────────────────────────

  useEffect(() => {
    // Requests — INSERT only (they're append-only)
    const requestsCh = supabase
      .channel('rt-requests')
      .on('postgres_changes', { event: 'INSERT', schema: 'public', table: 'requests' }, (payload) => {
        const r = payload.new as TelemetryRequest;
        setRequests(prev => prev.some(x => x.id === r.id) ? prev : [...prev, r]);
      })
      .subscribe();

    // Budgets — UPDATE
    const budgetsCh = supabase
      .channel('rt-budgets')
      .on('postgres_changes', { event: 'UPDATE', schema: 'public', table: 'budgets' }, (payload) => {
        const b = payload.new as { team: string; limit_amount: number; spent: number };
        setBudgets(prev => ({ ...prev, [b.team]: { limit: Number(b.limit_amount), spent: Number(b.spent) } }));
      })
      .subscribe();

    // Policies — INSERT + UPDATE
    const policiesCh = supabase
      .channel('rt-policies')
      .on('postgres_changes', { event: '*', schema: 'public', table: 'policies' }, (payload) => {
        if (payload.eventType === 'INSERT') {
          const p = payload.new as Policy;
          setPolicies(prev => prev.some(x => x.id === p.id) ? prev : [...prev, p]);
        } else if (payload.eventType === 'UPDATE') {
          const p = payload.new as Policy;
          setPolicies(prev => prev.map(x => x.id === p.id ? p : x));
        } else if (payload.eventType === 'DELETE') {
          const p = payload.old as Policy;
          setPolicies(prev => prev.filter(x => x.id !== p.id));
        }
      })
      .subscribe();

    // Providers — UPDATE
    const providersCh = supabase
      .channel('rt-providers')
      .on('postgres_changes', { event: 'UPDATE', schema: 'public', table: 'providers' }, (payload) => {
        const p = mapProvider(payload.new as Record<string, unknown>);
        setProviders(prev => prev.map(x => x.id === p.id ? p : x));
      })
      .subscribe();

    // Recommendations — UPDATE
    const recsCh = supabase
      .channel('rt-recommendations')
      .on('postgres_changes', { event: '*', schema: 'public', table: 'recommendations' }, (payload) => {
        if (payload.eventType === 'UPDATE') {
          const r = payload.new as Recommendation;
          setRecommendations(prev => prev.map(x => x.id === r.id ? r : x));
        } else if (payload.eventType === 'INSERT') {
          const r = payload.new as Recommendation;
          setRecommendations(prev => prev.some(x => x.id === r.id) ? prev : [...prev, r]);
        }
      })
      .subscribe();

    // Users — full CRUD
    const usersCh = supabase
      .channel('rt-users')
      .on('postgres_changes', { event: '*', schema: 'public', table: 'users' }, (payload) => {
        if (payload.eventType === 'INSERT') {
          const u = payload.new as User;
          setUsers(prev => prev.some(x => x.id === u.id) ? prev : [...prev, u]);
        } else if (payload.eventType === 'UPDATE') {
          const u = payload.new as User;
          setUsers(prev => prev.map(x => x.id === u.id ? u : x));
        } else if (payload.eventType === 'DELETE') {
          const u = payload.old as User;
          setUsers(prev => prev.filter(x => x.id !== u.id));
        }
      })
      .subscribe();

    // ApiKeys — full CRUD
    const keysCh = supabase
      .channel('rt-api-keys')
      .on('postgres_changes', { event: '*', schema: 'public', table: 'api_keys' }, (payload) => {
        if (payload.eventType === 'INSERT') {
          const k = payload.new as VirtualKey;
          setApiKeys(prev => prev.some(x => x.id === k.id) ? prev : [k, ...prev]);
        } else if (payload.eventType === 'UPDATE') {
          const k = payload.new as VirtualKey;
          setApiKeys(prev => prev.map(x => x.id === k.id ? k : x));
        } else if (payload.eventType === 'DELETE') {
          const k = payload.old as VirtualKey;
          setApiKeys(prev => prev.filter(x => x.id !== k.id));
        }
      })
      .subscribe();

    // Outcomes — UPDATE
    const outcomesCh = supabase
      .channel('rt-outcomes')
      .on('postgres_changes', { event: 'UPDATE', schema: 'public', table: 'outcomes' }, (payload) => {
        setOutcomes(prev => prev.map(x => x.id === (payload.new as Record<string, unknown>).id
          ? mapOutcome(payload.new as Record<string, unknown>) : x));
      })
      .subscribe();

    return () => {
      supabase.removeChannel(requestsCh);
      supabase.removeChannel(budgetsCh);
      supabase.removeChannel(policiesCh);
      supabase.removeChannel(providersCh);
      supabase.removeChannel(recsCh);
      supabase.removeChannel(usersCh);
      supabase.removeChannel(keysCh);
      supabase.removeChannel(outcomesCh);
    };
  }, []);

  // ─── Auth State Listener ───────────────────────────────────────────────────
  useEffect(() => {
    // 1. Get initial session
    clearLegacyLocalState();

    const applySession = (user: SupabaseAuthUser | null) => {
      setAuthSession(user);
      if (user) {
        loadMemberships(user);
      } else {
        setOrganizations([]);
        setMemberRoles({});
        setCurrentOrgId('');
      }
    };

    supabase.auth.getSession().then(({ data: { session } }) => applySession(session?.user ?? null));

    // 2. Listen for auth changes
    const { data: { subscription } } = supabase.auth.onAuthStateChange((event, session) => {
      // Token refreshes don't change membership; avoid reloading on every refresh.
      if (event === 'TOKEN_REFRESHED') return;
      applySession(session?.user ?? null);
    });

    return () => {
      subscription.unsubscribe();
    };
  }, [loadMemberships]);

  // Role comes only from org_members. Logged out or unknown means least privilege.
  const currentUserRole = memberRoleToUiRole(authSession ? currentMemberRole : null);

  const signOut = async () => {
    await supabase.auth.signOut();
    setAuthSession(null);
  };

  const updatePassword = async (password: string) => {
    const { error } = await supabase.auth.updateUser({ password });
    if (error) {
      console.error('[Peek] Failed to update password:', error.message);
      return { success: false, error: error.message };
    }
    return { success: true, error: null };
  };

  // ─── CRUD Operations (optimistic + Supabase write + rollback on error) ──────

  const updateBudgetLimit = async (team: string, limit: number) => {
    const prev = budgets[team];
    setBudgets(b => ({ ...b, [team]: { ...b[team], limit } }));
    const { error } = await supabase.from('budgets').update({ limit_amount: limit }).eq('org_id', currentOrgId).eq('team', team);
    if (error) {
      console.error('updateBudgetLimit failed:', error.message);
      setBudgets(b => ({ ...b, [team]: prev })); // rollback
    }
  };

  const togglePolicy = async (id: string) => {
    const policy = policies.find(p => p.id === id);
    if (!policy) return;
    const nextActive = !policy.active;
    setPolicies(prev => prev.map(p => p.id === id ? { ...p, active: nextActive } : p));
    const { error } = await supabase.from('policies').update({ active: nextActive }).eq('org_id', currentOrgId).eq('id', id);
    if (error) {
      console.error('togglePolicy failed:', error.message);
      setPolicies(prev => prev.map(p => p.id === id ? { ...p, active: policy.active } : p)); // rollback
    }
  };

  const addPolicy = async (name: string, description: string, type: string, action: 'block' | 'flag') => {
    const newPolicy: Policy = {
      id: 'pol-' + Math.random().toString(36).substring(2, 7),
      name, description, type, active: true, action
    };
    setPolicies(prev => [...prev, newPolicy]);
    const { error } = await supabase.from('policies').insert({ ...newPolicy, org_id: currentOrgId });
    if (error) {
      console.error('addPolicy failed:', error.message);
      setPolicies(prev => prev.filter(p => p.id !== newPolicy.id)); // rollback
    }
  };

  const applyRecommendation = async (id: string) => {
    const prev = recommendations.find(r => r.id === id);
    setRecommendations(prev => prev.map(r => r.id === id ? { ...r, status: 'applied' as const } : r));
    const { error } = await supabase.from('recommendations').update({ status: 'applied' }).eq('org_id', currentOrgId).eq('id', id);
    if (error) {
      console.error('applyRecommendation failed:', error.message);
      if (prev) setRecommendations(recs => recs.map(r => r.id === id ? prev : r));
    }
  };

  const dismissRecommendation = async (id: string) => {
    const prev = recommendations.find(r => r.id === id);
    setRecommendations(recs => recs.map(r => r.id === id ? { ...r, status: 'dismissed' as const } : r));
    const { error } = await supabase.from('recommendations').update({ status: 'dismissed' }).eq('org_id', currentOrgId).eq('id', id);
    if (error) {
      console.error('dismissRecommendation failed:', error.message);
      if (prev) setRecommendations(recs => recs.map(r => r.id === id ? prev : r));
    }
  };

  const toggleProvider = async (id: string, apiKey?: string) => {
    const prevProviders = providers;
    let nextStatus: 'connected' | 'disconnected' = 'connected';
    let nextApiKey = '';
    const updated = providers.map(p => {
      if (p.id !== id) return p;
      nextStatus = p.status === 'connected' ? 'disconnected' : 'connected';
      nextApiKey = '';
      void apiKey; // provider keys are not stored until the encrypted credential store (S6/S7)
      return { ...p, status: nextStatus, apiKey: nextApiKey };
    });
    setProviders(updated);
    const { error } = await supabase.from('providers').update({ status: nextStatus, api_key: null }).eq('org_id', currentOrgId).eq('id', id);
    if (error) {
      console.error('toggleProvider failed:', error.message);
      setProviders(prevProviders); // rollback
    }
  };

  const inviteUser = async (name: string, email: string, role: string) => {
    const newUser: User = {
      id: 'u-' + Math.random().toString(36).substring(2, 7),
      org_id: currentOrgId,
      name, email, role, status: 'Pending'
    };
    setUsers(prev => [...prev, newUser]);
    const { error } = await supabase.from('users').insert({ ...newUser, org_id: currentOrgId });
    if (error) {
      console.error('inviteUser failed:', error.message);
      setUsers(prev => prev.filter(u => u.id !== newUser.id)); // rollback
    }
  };

  const deleteUser = async (id: string) => {
    const prev = users;
    setUsers(prev => prev.filter(u => u.id !== id));
    const { error } = await supabase.from('users').delete().eq('org_id', currentOrgId).eq('id', id);
    if (error) {
      console.error('deleteUser failed:', error.message);
      setUsers(prev); // rollback
      return { success: false, error: error.message };
    }
    return { success: true };
  };

  const updateUserRole = async (id: string, role: string) => {
    const prev = users.find(u => u.id === id);
    setUsers(prev => prev.map(u => u.id === id ? { ...u, role } : u));
    const { error } = await supabase.from('users').update({ role }).eq('org_id', currentOrgId).eq('id', id);
    if (error) {
      console.error('updateUserRole failed:', error.message);
      if (prev) setUsers(us => us.map(u => u.id === id ? prev : u));
    }
  };

  const activateUser = async (id: string) => {
    const prev = users.find(u => u.id === id);
    setUsers(prev => prev.map(u => u.id === id ? { ...u, status: 'Active' as const } : u));
    const { error } = await supabase.from('users').update({ status: 'Active' }).eq('org_id', currentOrgId).eq('id', id);
    if (error) {
      console.error('activateUser failed:', error.message);
      if (prev) setUsers(us => us.map(u => u.id === id ? prev : u));
    }
  };

  // ─── Virtual API Keys Operations ──────────────────────────────────────────

  const generateVirtualKey = async (team: string, name: string) => {
    // Keys are generated and hashed in the database; the raw key is returned
    // once here and is never stored by Peek or the browser.
    const { data, error: rpcErr } = await supabase.rpc('create_virtual_key', {
      p_org_id: currentOrgId,
      p_team: team,
      p_name: name,
    });
    if (rpcErr || !data) {
      console.error('generateVirtualKey failed:', rpcErr?.message);
      return { success: false, error: rpcErr?.message || 'Could not create key' };
    }
    const created = data as { id: string; key: string; key_prefix: string; team: string; name: string; created_at: string };
    const newKey: VirtualKey = {
      id: created.id,
      org_id: currentOrgId,
      team: created.team,
      name: created.name,
      key_prefix: created.key_prefix,
      key_hash: '',
      active: true,
      created_at: created.created_at,
    };
    setApiKeys(prev => [newKey, ...prev]);
    return { success: true, rawKey: created.key };
  };

  const revokeVirtualKey = async (id: string) => {
    const prev = apiKeys;
    setApiKeys(prevKeys => prevKeys.map(k => k.id === id ? { ...k, active: false } : k));
    const { error } = await supabase.from('api_keys').update({ active: false }).eq('org_id', currentOrgId).eq('id', id);
    if (error) {
      console.error('revokeVirtualKey failed:', error.message);
      setApiKeys(prev);
    }
  };

  const refreshUsers = async () => {
    if (!isCurrentOrgMember) return;
    const { data, error: usersErr } = await supabase.from('users').select('*').eq('org_id', currentOrgId);
    if (usersErr) {
      console.warn('refreshUsers failed:', usersErr.message);
      return;
    }
    setUsers((data ?? []) as User[]);
  };

  // ─── Notification channel actions ─────────────────────────────────────────

  const sendTestNotification = async (
    channelId: 'slack' | 'teams',
    channelName: string,
    destination: string
  ) => {
    pushNotification({
      channel: channelId,
      type: 'test',
      title: `Test Alert from Peek`,
      body: `This is a simulated test notification from the Peek AI Governance Platform. Your ${channelName} integration is working correctly.`,
      destination,
    });
  };

  // ─── Gateway simulation — logs every routed request to Supabase ─────────────

  const routeGatewayRequest = async (
    prompt: string, provider: string, model: string,
    team: string, environment: string, workflow: string, customer: string
  ) => {
    const trace: string[] = [];
    trace.push(`[SYSTEM] Intercepted raw HTTP request routed to /v1/chat/completions`);
    trace.push(`[GATEWAY] Extracting metadata headers: Team=${team}, Env=${environment}, Workflow=${workflow}`);

    let status = 'Optimal';
    let blockRequest = false;
    const piiPolicy = policies.find(p => p.id === 'pol-pii');

    if (piiPolicy?.active) {
      trace.push(`[POLICY] Running '${piiPolicy.name}' scan on prompt contents...`);
      const hasEmail = /\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b/.test(prompt);
      const hasCard = /\b(?:\d[ -]*?){13,16}\b/.test(prompt);
      const hasSSN = /\b\d{3}-\d{2}-\d{4}\b/.test(prompt);
      if (hasEmail || hasCard || hasSSN) {
        const piiKind = hasEmail ? 'Email address' : hasCard ? 'Credit card number' : 'SSN';
        trace.push(`[WARNING] PII detected: ${piiKind}`);
        if (piiPolicy.action === 'block') {
          blockRequest = true; status = 'PII Leak Blocked';
          trace.push(`[BLOCK] Gateway terminating connection immediately.`);
          // Fire alert notification
          dispatchNotification(
            'pii',
            `🔴 PII Leak Blocked — ${team}`,
            `${piiKind} detected in a ${workflow} request from ${team}. Gateway blocked the request. Workflow: ${workflow}.`,
            '#governance-alerts',
            'AI Governance'
          );
        } else {
          status = 'PII Leak Flagged';
          trace.push(`[FLAG] Audit log updated.`);
          dispatchNotification(
            'pii',
            `⚠️ PII Flagged — ${team}`,
            `${piiKind} detected in a ${workflow} request from ${team} and flagged for review.`,
            '#governance-alerts',
            'AI Governance'
          );
        }
      } else { trace.push(`[POLICY] PII scan passed.`); }
    }

    const modelPolicy = policies.find(p => p.id === 'pol-models');
    if (!blockRequest && modelPolicy?.active) {
      trace.push(`[POLICY] Running '${modelPolicy.name}' constraints...`);
      if (model === 'gpt-4o' && team === 'Marketing') {
        trace.push(`[WARNING] Model restriction violated: Marketing → gpt-4o not permitted.`);
        if (modelPolicy.action === 'block') {
          blockRequest = true; status = 'Policy Blocked';
          trace.push(`[BLOCK] Connection rejected.`);
          dispatchNotification(
            'policy',
            `🚫 Policy Blocked — Model Restriction`,
            `Marketing team attempted to use gpt-4o which is not permitted under Approved Model Guardrails. Request blocked.`,
            '#governance-alerts',
            'AI Governance'
          );
        } else {
          status = 'Policy Flagged';
          trace.push(`[FLAG] Violation flagged.`);
          dispatchNotification(
            'policy',
            `⚠️ Policy Violation Flagged`,
            `Marketing team used gpt-4o in violation of model restriction policy. Flagged for audit.`,
            '#governance-alerts',
            'AI Governance'
          );
        }
      } else { trace.push(`[POLICY] Model constraint checks passed.`); }
    }

    const pricing = PROVIDER_PRICING[provider]?.[model] || { input: 1.00, output: 3.00 };
    const tokensIn = Math.floor(prompt.length / 4) + 12;
    const tokensOut = blockRequest ? 0 : Math.floor(Math.random() * 400) + 100;
    
    // Compute exact token-based cost
    let calculatedCost = blockRequest ? 0 : parseFloat((((tokensIn * pricing.input) + (tokensOut * pricing.output)) / 1_000_000).toFixed(6));
    
    // For non-local models, enforce minimum task execution baseline cost ($0.0025) so AI spend updates noticeably
    if (!blockRequest && provider !== 'local' && calculatedCost < 0.002) {
      calculatedCost = 0.0025;
    }
    let baseLatency = 0.4;
    if (model.includes('flash') || model.includes('haiku') || model.includes('local')) baseLatency = 0.15;
    else if (model.includes('pro') || model.includes('gpt-4o') || model.includes('sonnet')) baseLatency = 1.2;
    const finalLatency = blockRequest ? 0.02 : parseFloat((baseLatency + Math.random() * 0.4).toFixed(2));

    if (!blockRequest) {
      const teamBudget = budgets[team];
      if (teamBudget && (teamBudget.spent + calculatedCost) > teamBudget.limit) {
        trace.push(`[WARNING] Budget limit exceeded for ${team}: $${(teamBudget.spent + calculatedCost).toFixed(2)} / $${teamBudget.limit}`);
        dispatchNotification(
          'budget',
          `💸 Budget Exceeded — ${team}`,
          `${team} has exceeded their AI spend limit. Used: $${(teamBudget.spent + calculatedCost).toFixed(2)} of $${teamBudget.limit.toFixed(2)} allocated budget.`,
          '#budget-warnings',
          'Budget Alerts'
        );
      }
      trace.push(`[ATTRIBUTION] input_tokens=${tokensIn}, output_tokens=${tokensOut}`);
      trace.push(`[PROXY] Contacting ${provider}/${model}...`);
      trace.push(`[PROXY] Response received in ${finalLatency}s. Cost: $${calculatedCost.toFixed(5)}`);
      trace.push(`[TELEMETRY] Logging outcome to Peek data lake.`);
    }

    const activityType = prompt.includes('refactor') ? 'REFACTORING'
      : prompt.includes('test') ? 'TEST_GENERATION'
      : prompt.includes('debug') || prompt.includes('fix') ? 'DEBUGGING'
      : prompt.includes('explain') ? 'CODE_EXPLANATION'
      : prompt.includes('review') ? 'CODE_REVIEW'
      : prompt.includes('doc') || prompt.includes('readme') ? 'DOCUMENTATION'
      : prompt.includes('write') || prompt.includes('create') || prompt.includes('build') ? 'CODE_GENERATION'
      : 'UNKNOWN';

    const newRequest: TelemetryRequest = {
      id: 'req-' + Math.random().toString(36).substring(2, 11),
      provider, model, tokens_in: tokensIn, tokens_out: tokensOut,
      cost: calculatedCost, latency: finalLatency, timestamp: Date.now(),
      team, project: 'Project-' + ['Phoenix', 'Sentinel', 'Keystone', 'Nebula'][Math.floor(Math.random() * 4)],
      department: team === 'Engineering' || team === 'Research' || team === 'Product Design' ? 'R&D' : (team === 'Marketing' ? 'GTM' : 'Operations'),
      workflow, customer, prompt,
      response: blockRequest
        ? `ERROR 403: Request blocked by Peek Gateway.`
        : `Gateway routing response from ${provider}/${model}. Output tokens: ${tokensOut}.`,
      status,
      activity_type: activityType,
      tool: workflow.includes('Cursor') ? 'Cursor IDE' : workflow.includes('Python') ? 'Python SDK' : workflow.includes('Node') ? 'Node.js SDK' : 'Peek Gateway',
      source: 'proxy',
      actual_cost: calculatedCost
    };

    // Optimistic update — keep in local state AND local storage so it NEVER disappears
    setRequests(prev => {
      const updated = [...prev, newRequest];
      setRecommendations(prevRecs => generateDynamicRecommendations(updated, policies, budgets, providers, prevRecs));
      return updated;
    });

    // Write to Supabase (best-effort — don't rollback on failure so UI stays consistent)
    const { error: reqErr } = await supabase.from('requests').insert({ ...newRequest, org_id: currentOrgId, prompt: null, response: null });
    if (reqErr) {
      console.warn('[Peek] Request insert to Supabase failed (kept in local state):', reqErr.message);
    }

    if (!blockRequest && budgets[team]) {
      const nextSpent = budgets[team].spent + calculatedCost;
      setBudgets(prev => ({ ...prev, [team]: { ...prev[team], spent: nextSpent } }));
      const { error: budErr } = await supabase.from('budgets').update({ spent: nextSpent }).eq('team', team);
      if (budErr) console.error('routeGatewayRequest budget update failed:', budErr.message);
    }

    return { success: !blockRequest, trace, cost: calculatedCost, tokens: tokensIn + tokensOut, latency: finalLatency };
  };

  // ─── Reset — wipe requests, re-seed from scratch ────────────────────────────

  const resetSystemState = async () => {
    try {
      setLoading(true);
      // Delete all requests
      await supabase.from('requests').delete().eq('org_id', currentOrgId);
      // Reset budget spend
      for (const team in budgets) {
        await supabase.from('budgets').update({ spent: 0 }).eq('org_id', currentOrgId).eq('team', team);
      }
      // Reset recommendations to active
      await supabase.from('recommendations').update({ status: 'active' }).eq('org_id', currentOrgId);
      // Re-seed telemetry from live providers
      const { requests: seedReqs, budgetSpend } = generateSeedRequests(providers, currentOrgId);
      const batchSize = 300;
      for (let i = 0; i < seedReqs.length; i += batchSize) {
        await supabase.from('requests').insert(seedReqs.slice(i, i + batchSize));
      }
      const freshBudgets = { ...budgets };
      for (const team in budgetSpend) {
        await supabase.from('budgets').update({ spent: budgetSpend[team] }).eq('org_id', currentOrgId).eq('team', team);
        if (freshBudgets[team]) freshBudgets[team] = { ...freshBudgets[team], spent: budgetSpend[team] };
      }
      setRequests(seedReqs);
      const freshRecs = generateDynamicRecommendations(seedReqs, policies, freshBudgets, providers, []);
      setRecommendations(freshRecs);
    } catch (err) {
      console.error('resetSystemState error:', err);
    } finally {
      setLoading(false);
    }
  };

  // ─── Provider Connection & Model Discovery ─────────────────────────────────

  const connectProviderWithCredentials = async (
    providerId: string,
    apiKey: string,
    _endpoint?: string,
    _region?: string
  ): Promise<{ success: boolean; models: string[]; error?: string }> => {
    try {
      void _endpoint;
      void _region;
      const discovered = DISCOVERABLE_MODELS[providerId] || [
        { id: `${providerId}-custom-model`, name: `${providerId} Default Model`, providerId, providerName: providerId, status: 'Active', capabilities: ['Code'], contextWindow: '128,000 tokens', maxOutputTokens: '4,096 tokens', pricingPrompt: '$1.00 / 1M', pricingCompletion: '$3.00 / 1M' }
      ];
      const modelIds = discovered.map(m => m.id);

      // Masked form is kept in memory for this session only; the key itself is
      // never stored (encrypted credential store arrives in S6/S7).
      const maskedKey = apiKey.length > 8
        ? `${apiKey.slice(0, 7)}••••••••••••${apiKey.slice(-4)}`
        : '••••••••••••';

      const existingProv = providers.find(p => p.id === providerId);
      const provName = existingProv?.name || (providerId.charAt(0).toUpperCase() + providerId.slice(1));

      const updatedProv: Provider = {
        id: providerId,
        name: provName,
        status: 'connected',
        apiKey: maskedKey,
        models: modelIds
      };

      setProviders(prev => {
        const idx = prev.findIndex(p => p.id === providerId);
        if (idx >= 0) {
          const copy = [...prev];
          copy[idx] = updatedProv;
          return copy;
        }
        return [...prev, updatedProv];
      });

      await supabase.from('providers').upsert({
        id: providerId,
        name: provName,
        status: 'connected',
        api_key: null, // not stored until the encrypted credential store (S6/S7)
        models: modelIds,
        org_id: currentOrgId
      }, { onConflict: 'org_id,id' });

      return { success: true, models: modelIds };
    } catch (err: unknown) {
      return { success: false, models: [], error: err instanceof Error ? err.message : 'Failed to connect provider' };
    }
  };

  const sendPasswordResetEmail = async (email: string): Promise<{ success: boolean; error?: string }> => {
    const { error } = await supabase.auth.resetPasswordForEmail(email, {
      redirectTo: window.location.origin + '/'
    });
    if (error) {
      return { success: false, error: error.message };
    }
    return { success: true };
  };

  // Compute connected models inventory across all connected providers
  const connectedModels: ConnectedModel[] = providers
    .filter(p => p.status === 'connected')
    .flatMap(p => {
      const known = DISCOVERABLE_MODELS[p.id] || [];
      return known.map(m => {
        const reqCount = requests.filter(r => r.provider === p.id && r.model === m.id).length;
        return { ...m, requestsCount: reqCount };
      });
    });

  const runRecommendationScan = () => {
    setRecommendations(prev => generateDynamicRecommendations(requests, policies, budgets, providers, prev));
  };

  return (
    <StateContext.Provider value={{
      organizations, currentOrganization, switchOrganization, createOrganization, updateOrganization,
      connectedModels, connectProviderWithCredentials, sendPasswordResetEmail,
      providers, requests, setRequests, policies, budgets, recommendations, outcomes, users, notifications, apiKeys,
      channels, enterpriseIntegrations, loading, error, currentUserRole, currentMemberRole,
      updateBudgetLimit, togglePolicy, addPolicy,
      applyRecommendation, dismissRecommendation, toggleProvider,
      inviteUser, refreshUsers, deleteUser, updateUserRole, activateUser,
      generateVirtualKey, revokeVirtualKey,
      sendTestNotification, updateChannelConfig, updateEnterpriseIntegration,
      routeGatewayRequest, runRecommendationScan, resetSystemState,
      authSession, signOut, updatePassword
    }}>
      {children}
    </StateContext.Provider>
  );
};

export const useAppState = () => {
  const context = useContext(StateContext);
  if (!context) throw new Error('useAppState must be used within a StateProvider');
  return context;
};
