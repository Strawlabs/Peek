import React, { useState } from 'react';
import { useAppState } from '../context/StateContext';

function labelForEntity(
  dimension: 'api_key_id' | 'workspace_id',
  value: string,
  entityMappings: ReturnType<typeof useAppState>['entityMappings']
): string {
  const mapping = entityMappings.find((m) => m.dimension === dimension && m.dimension_value === value);
  if (mapping?.mapped_user_email) return mapping.mapped_user_email;
  if (mapping?.mapped_team) return mapping.mapped_team;
  return value;
}

function AnthropicUsageView() {
  const { providerConnections, usageBuckets, costBuckets, entityMappings } = useAppState();
  const connection = providerConnections.find((c) => c.provider === 'anthropic' && c.key_type === 'admin');

  if (!connection || connection.status !== 'connected') {
    return (
      <div className="glass-card rounded-xl p-10 text-center space-y-3">
        <span className="material-symbols-outlined text-[40px] text-outline">link_off</span>
        <h3 className="font-headline-sm text-headline-sm text-on-surface">No Claude account connected</h3>
        <p className="text-body-sm text-on-surface-variant max-w-md mx-auto">
          Connect an Anthropic Admin API key in <strong>Integrations → LLM Providers</strong> to pull real usage and cost data here.
        </p>
      </div>
    );
  }

  const totalCost = costBuckets.reduce((sum, c) => sum + c.cost_usd, 0);
  const totalTokens = usageBuckets.reduce((sum, u) => sum + u.uncached_input_tokens + u.cached_input_tokens + u.cache_creation_tokens + u.output_tokens, 0);

  if (usageBuckets.length === 0 && costBuckets.length === 0) {
    return (
      <div className="glass-card rounded-xl p-10 text-center space-y-3">
        <span className="material-symbols-outlined text-[40px] text-primary">hourglass_empty</span>
        <h3 className="font-headline-sm text-headline-sm text-on-surface">Connected — nothing synced yet</h3>
        <p className="text-body-sm text-on-surface-variant max-w-md mx-auto">
          Click "Sync Now" on the Integrations page to pull your organization's real Anthropic usage history.
        </p>
      </div>
    );
  }

  // Token usage by model — exact counts, no dollar estimation (cost_report doesn't group by model).
  const tokensByModel = usageBuckets.reduce((acc, u) => {
    const key = u.model || 'unknown';
    acc[key] = (acc[key] || 0) + u.uncached_input_tokens + u.cached_input_tokens + u.cache_creation_tokens + u.output_tokens;
    return acc;
  }, {} as Record<string, number>);
  const sortedModels = Object.entries(tokensByModel).sort((a, b) => b[1] - a[1]);
  const maxModelTokens = Math.max(...sortedModels.map(([, v]) => v), 1);

  // Cost by workspace (exact — cost_report's only grouping dimension besides description).
  const costByWorkspace = costBuckets.reduce((acc, c) => {
    const key = c.workspace_id || 'default';
    acc[key] = (acc[key] || 0) + c.cost_usd;
    return acc;
  }, {} as Record<string, number>);
  const sortedWorkspaces = Object.entries(costByWorkspace).sort((a, b) => b[1] - a[1]);
  const maxWorkspaceCost = Math.max(...sortedWorkspaces.map(([, v]) => v), 0.01);

  // Token usage by API key — this is the closest thing to "per user" without a real
  // per-user dimension from Anthropic; resolved through entity_mappings when set.
  const tokensByApiKey = usageBuckets.reduce((acc, u) => {
    const key = u.api_key_id || 'Workbench / unattributed';
    const tokens = u.uncached_input_tokens + u.cached_input_tokens + u.cache_creation_tokens + u.output_tokens;
    acc[key] = (acc[key] || 0) + tokens;
    return acc;
  }, {} as Record<string, number>);
  const sortedApiKeys = Object.entries(tokensByApiKey).sort((a, b) => b[1] - a[1]);
  const maxApiKeyTokens = Math.max(...sortedApiKeys.map(([, v]) => v), 1);

  // Daily token trend, last 15 days.
  const last15Days = Array.from({ length: 15 }, (_, i) => {
    const d = new Date();
    d.setDate(d.getDate() - (14 - i));
    return d.toDateString();
  });
  const dailyTokens = last15Days.map((dayStr) =>
    usageBuckets
      .filter((u) => new Date(u.bucket_start).toDateString() === dayStr)
      .reduce((sum, u) => sum + u.uncached_input_tokens + u.cached_input_tokens + u.cache_creation_tokens + u.output_tokens, 0)
  );
  const maxDailyTokens = Math.max(...dailyTokens, 1);

  return (
    <div className="space-y-6">
      <div className="grid grid-cols-1 md:grid-cols-2 gap-6">
        <div className="glass-card rounded-xl p-6">
          <p className="text-label-sm text-on-surface-variant uppercase mb-1">Total Cost (synced window)</p>
          <p className="text-headline-lg font-bold text-primary">${totalCost.toLocaleString(undefined, { minimumFractionDigits: 2, maximumFractionDigits: 2 })}</p>
          <p className="text-label-sm text-on-surface-variant mt-1">from real Anthropic Cost API data</p>
        </div>
        <div className="glass-card rounded-xl p-6">
          <p className="text-label-sm text-on-surface-variant uppercase mb-1">Total Tokens (synced window)</p>
          <p className="text-headline-lg font-bold text-on-surface">{totalTokens.toLocaleString()}</p>
          <p className="text-label-sm text-on-surface-variant mt-1">from real Anthropic Usage API data</p>
        </div>
      </div>

      <div className="glass-card rounded-xl p-6 space-y-4">
        <h3 className="font-headline-sm text-headline-sm text-on-surface">Daily Token Usage</h3>
        <div className="h-48 flex items-end gap-2 px-2 border-b border-outline-variant">
          {dailyTokens.map((tokens, idx) => {
            const pct = (tokens / maxDailyTokens) * 90;
            return (
              <div key={idx} style={{ height: `${Math.max(pct, 3)}%` }} className="flex-1 bg-primary/20 rounded-t border-t border-primary/40 hover:bg-primary/40 group relative cursor-pointer transition-all">
                <div className="hidden group-hover:block absolute -top-8 left-1/2 -translate-x-1/2 bg-surface-container border border-outline px-2 py-1 rounded text-label-sm whitespace-nowrap z-10 shadow-lg">
                  {tokens.toLocaleString()} tok
                </div>
              </div>
            );
          })}
        </div>
      </div>

      <div className="grid grid-cols-1 md:grid-cols-2 gap-6">
        <div className="glass-card rounded-xl p-6">
          <h3 className="font-headline-sm text-headline-sm text-on-surface mb-4">Token Usage by Model</h3>
          <div className="space-y-3">
            {sortedModels.map(([model, tokens]) => (
              <div key={model}>
                <div className="flex justify-between text-body-sm mb-1">
                  <span className="text-on-surface font-mono text-xs">{model}</span>
                  <span className="text-on-surface-variant font-mono">{tokens.toLocaleString()}</span>
                </div>
                <div className="h-2 bg-surface-variant rounded-full overflow-hidden">
                  <div style={{ width: `${Math.max((tokens / maxModelTokens) * 100, 2)}%` }} className="h-full rounded-full bg-primary" />
                </div>
              </div>
            ))}
          </div>
        </div>

        <div className="glass-card rounded-xl p-6">
          <h3 className="font-headline-sm text-headline-sm text-on-surface mb-4">Cost by Workspace</h3>
          <div className="space-y-3">
            {sortedWorkspaces.map(([workspaceId, cost]) => (
              <div key={workspaceId}>
                <div className="flex justify-between text-body-sm mb-1">
                  <span className="text-on-surface font-mono text-xs truncate max-w-[160px]">
                    {workspaceId === 'default' ? 'Default workspace' : labelForEntity('workspace_id', workspaceId, entityMappings)}
                  </span>
                  <span className="text-on-surface-variant font-mono">${cost.toFixed(4)}</span>
                </div>
                <div className="h-2 bg-surface-variant rounded-full overflow-hidden">
                  <div style={{ width: `${Math.max((cost / maxWorkspaceCost) * 100, 2)}%` }} className="h-full rounded-full bg-tertiary" />
                </div>
              </div>
            ))}
          </div>
        </div>
      </div>

      <div className="glass-card rounded-xl p-6">
        <div className="flex items-center justify-between mb-4">
          <h3 className="font-headline-sm text-headline-sm text-on-surface">Token Usage by User / API Key</h3>
          <span className="text-label-sm text-on-surface-variant">Map keys to people in Integrations</span>
        </div>
        <div className="space-y-3">
          {sortedApiKeys.map(([apiKeyId, tokens]) => (
            <div key={apiKeyId}>
              <div className="flex justify-between text-body-sm mb-1">
                <span className="text-on-surface font-mono text-xs truncate max-w-[240px]">
                  {apiKeyId === 'Workbench / unattributed' ? apiKeyId : labelForEntity('api_key_id', apiKeyId, entityMappings)}
                </span>
                <span className="text-on-surface-variant font-mono">{tokens.toLocaleString()} tok</span>
              </div>
              <div className="h-2 bg-surface-variant rounded-full overflow-hidden">
                <div style={{ width: `${Math.max((tokens / maxApiKeyTokens) * 100, 2)}%` }} className="h-full rounded-full bg-primary" />
              </div>
            </div>
          ))}
        </div>
      </div>
    </div>
  );
}

export const SpendAnalyticsScreen: React.FC = () => {
  const { requests, budgets, currentUserRole } = useAppState();
  const [dataSource, setDataSource] = useState<'gateway' | 'anthropic'>('gateway');
  const [selectedProvider, setSelectedProvider] = useState('All');
  const [selectedTeam, setSelectedTeam] = useState('All');
  const [currentPage, setCurrentPage] = useState(1);
  const [expandedTeam, setExpandedTeam] = useState<string | null>(null);
  const itemsPerPage = 6;

  // Filter requests
  const filteredRequests = requests.filter((r) => {
    const matchProvider = selectedProvider === 'All' || r.provider.toLowerCase() === selectedProvider.toLowerCase();
    const matchTeam = selectedTeam === 'All' || r.team.toLowerCase() === selectedTeam.toLowerCase();
    return matchProvider && matchTeam;
  });

  const totalCost = filteredRequests.reduce((sum, r) => sum + r.cost, 0);

  // Group by provider for donut chart
  const providerTotals = filteredRequests.reduce((acc, r) => {
    acc[r.provider] = (acc[r.provider] || 0) + r.cost;
    return acc;
  }, {} as Record<string, number>);

  // Group by team
  const teamTotals = filteredRequests.reduce((acc, r) => {
    acc[r.team] = (acc[r.team] || 0) + r.cost;
    return acc;
  }, {} as Record<string, number>);

  // Group by user within each team (for admin drill-down)
  const teamUserTotals = filteredRequests.reduce((acc, r) => {
    const user = r.user_email || 'unknown';
    if (!acc[r.team]) acc[r.team] = {};
    acc[r.team][user] = (acc[r.team][user] || 0) + r.cost;
    return acc;
  }, {} as Record<string, Record<string, number>>);

  // Group by model
  const modelTotals = filteredRequests.reduce((acc, r) => {
    const key = r.model;
    acc[key] = (acc[key] || 0) + r.cost;
    return acc;
  }, {} as Record<string, number>);
  const modelProviders = filteredRequests.reduce((acc, r) => {
    acc[r.model] = r.provider;
    return acc;
  }, {} as Record<string, string>);
  const sortedModels = Object.entries(modelTotals).sort((a, b) => b[1] - a[1]);
  const maxModelCost = Math.max(...sortedModels.map(([, v]) => v), 1);

  // Group by month (last 6 calendar months)
  const last6Months = Array.from({ length: 6 }, (_, i) => {
    const d = new Date();
    d.setDate(1);
    d.setMonth(d.getMonth() - (5 - i));
    return { year: d.getFullYear(), month: d.getMonth(), label: d.toLocaleDateString(undefined, { month: 'short', year: '2-digit' }) };
  });
  const monthlyCosts = last6Months.map(({ year, month }) =>
    filteredRequests
      .filter((r) => { const d = new Date(r.timestamp); return d.getFullYear() === year && d.getMonth() === month; })
      .reduce((sum, r) => sum + r.cost, 0)
  );
  const maxMonthlyCost = Math.max(...monthlyCosts, 5);

  // Daily spend trend calculation (last 15 days)
  const last15Days = Array.from({ length: 15 }, (_, i) => {
    const d = new Date();
    d.setDate(d.getDate() - (14 - i));
    return d.toDateString();
  });

  const dailyCosts = last15Days.map((dayStr) => {
    const dayRequests = filteredRequests.filter((r) => new Date(r.timestamp).toDateString() === dayStr);
    return dayRequests.reduce((sum, r) => sum + r.cost, 0);
  });

  const maxDailyCost = Math.max(...dailyCosts, 5);

  // Pagination
  const totalPages = Math.ceil(filteredRequests.length / itemsPerPage);
  const paginatedRequests = [...filteredRequests]
    .sort((a, b) => b.timestamp - a.timestamp)
    .slice((currentPage - 1) * itemsPerPage, currentPage * itemsPerPage);

  const clearFilters = () => {
    setSelectedProvider('All');
    setSelectedTeam('All');
    setCurrentPage(1);
  };

  return (
    <div className="space-y-6">
      <header className="mb-8 flex flex-col md:flex-row justify-between items-start md:items-end gap-4">
        <div>
          <nav className="flex items-center gap-2 text-body-sm text-on-surface-variant mb-2">
            <span>Finance</span>
            <span className="material-symbols-outlined text-[14px]">chevron_right</span>
            <span className="text-primary font-bold">Spend Analytics</span>
          </nav>
          <h2 className="font-headline-lg text-headline-lg text-on-surface">AI Spend Analytics</h2>
          <p className="font-body-md text-body-md text-on-surface-variant mt-1">
            Real-time expenditure tracking across LLM providers and enterprise workflows.
          </p>
        </div>
        <div className="flex gap-4">
          <button className="flex items-center gap-2 border border-outline-variant px-4 py-2 rounded-lg font-label-md text-label-md text-on-surface hover:bg-surface-variant transition-all">
            <span className="material-symbols-outlined text-[18px]">download</span> Export CSV
          </button>
          <button className="flex items-center gap-2 bg-primary text-on-primary px-4 py-2 rounded-lg font-label-md text-label-md hover:opacity-90 transition-all">
            <span className="material-symbols-outlined text-[18px]">calendar_today</span> Last 30 Days
          </button>
        </div>
      </header>

      {/* Data source tabs */}
      <div className="flex gap-1 bg-surface-container rounded-xl p-1 w-fit">
        <button
          onClick={() => setDataSource('gateway')}
          className={`flex items-center gap-2 px-4 py-2 rounded-lg text-xs font-bold transition-all ${
            dataSource === 'gateway' ? 'bg-primary text-on-primary shadow' : 'text-on-surface-variant hover:text-on-surface'
          }`}
        >
          <span className="material-symbols-outlined text-[16px]">terminal</span>
          Gateway Requests
        </button>
        <button
          onClick={() => setDataSource('anthropic')}
          className={`flex items-center gap-2 px-4 py-2 rounded-lg text-xs font-bold transition-all ${
            dataSource === 'anthropic' ? 'bg-primary text-on-primary shadow' : 'text-on-surface-variant hover:text-on-surface'
          }`}
        >
          <span className="material-symbols-outlined text-[16px]">link</span>
          Anthropic Usage (Connected Account)
        </button>
      </div>

      {dataSource === 'anthropic' ? (
        <AnthropicUsageView />
      ) : (
      <>
      {/* Filters Bar */}
      <section className="glass-card rounded-xl p-4 flex flex-wrap gap-4 items-center">
        <div className="flex items-center gap-2 bg-surface-container px-3 py-2 rounded-lg border border-outline-variant">
          <span className="material-symbols-outlined text-[18px] text-primary">filter_list</span>
          <span className="font-label-md text-label-md text-on-surface-variant">Filters:</span>
        </div>
        <select
          value={selectedProvider}
          onChange={(e) => { setSelectedProvider(e.target.value); setCurrentPage(1); }}
          className="bg-surface-container-low border border-outline-variant rounded-lg px-3 py-1.5 text-body-sm text-on-surface focus:ring-1 focus:ring-primary min-w-[140px] focus:outline-none"
        >
          <option value="All">Provider: All</option>
          <option value="openai">OpenAI</option>
          <option value="anthropic">Anthropic</option>
          <option value="gemini">Gemini</option>
          <option value="local">Local Inference</option>
        </select>
        <select
          value={selectedTeam}
          onChange={(e) => { setSelectedTeam(e.target.value); setCurrentPage(1); }}
          className="bg-surface-container-low border border-outline-variant rounded-lg px-3 py-1.5 text-body-sm text-on-surface focus:ring-1 focus:ring-primary min-w-[140px] focus:outline-none"
        >
          <option value="All">Team: All</option>
          <option value="Engineering">Engineering</option>
          <option value="Customer Success">Customer Success</option>
          <option value="Marketing">Marketing</option>
          <option value="Product Design">Product Design</option>
          <option value="Research">Research</option>
        </select>
        {(selectedProvider !== 'All' || selectedTeam !== 'All') && (
          <div className="ml-auto flex items-center gap-2">
            <button onClick={clearFilters} className="text-primary font-label-md text-label-md hover:underline">
              Clear All Filters
            </button>
          </div>
        )}
      </section>

      {/* Bento Grid Visualizations */}
      <section className="grid grid-cols-12 gap-6">
        {/* Main Spend Trend Chart */}
        <div className="col-span-12 lg:col-span-8 glass-card rounded-xl p-6 intelligence-glow space-y-4">
          <div className="flex justify-between items-start">
            <div>
              <h3 className="font-headline-sm text-headline-sm text-on-surface">Spend Trend</h3>
              <p className="font-body-sm text-body-sm text-on-surface-variant">Daily token costs over the last 15 days</p>
            </div>
            <div className="text-right">
              <span className="font-display-lg text-[32px] text-primary font-bold">
                ${totalCost.toLocaleString(undefined, { minimumFractionDigits: 2, maximumFractionDigits: 2 })}
              </span>
              <div className="flex items-center justify-end text-emerald-400 text-body-sm">
                <span className="material-symbols-outlined text-[16px]">trending_up</span>
                <span>Active Telemetry Monitoring</span>
              </div>
            </div>
          </div>

          <div className="h-64 flex items-end gap-2 px-2 border-b border-outline-variant">
            {dailyCosts.map((cost, idx) => {
              const pct = (cost / maxDailyCost) * 90; // cap at 90%
              return (
                <div
                  key={idx}
                  style={{ height: `${Math.max(pct, 5)}%` }}
                  className="flex-1 bg-primary/20 rounded-t border-t border-primary/40 transition-all hover:bg-primary/40 group relative cursor-pointer"
                >
                  <div className="hidden group-hover:block absolute -top-10 left-1/2 -translate-x-1/2 bg-surface-container border border-outline px-2 py-1 rounded text-label-sm whitespace-nowrap z-10 shadow-lg">
                    ${cost.toFixed(2)}
                  </div>
                </div>
              );
            })}
          </div>
          <div className="flex justify-between text-[10px] text-outline font-bold">
            <span>{new Date(last15Days[0]).toLocaleDateString(undefined, { month: 'short', day: 'numeric' })}</span>
            <span>{new Date(last15Days[7]).toLocaleDateString(undefined, { month: 'short', day: 'numeric' })}</span>
            <span>Today</span>
          </div>
        </div>

        {/* Provider Breakdown Donut */}
        <div className="col-span-12 md:col-span-6 lg:col-span-4 glass-card rounded-xl p-6 flex flex-col justify-between">
          <h3 className="font-headline-sm text-headline-sm text-on-surface">Provider Breakdown</h3>
          
          <div className="flex items-center justify-center relative py-4 my-auto">
            <svg className="w-40 h-40 -rotate-90">
              <circle className="text-surface-container-highest" cx="80" cy="80" fill="transparent" r="64" stroke="currentColor" strokeWidth="16"></circle>
              {/* OpenAI circle segment */}
              <circle className="text-primary" cx="80" cy="80" fill="transparent" r="64" stroke="currentColor" 
                strokeDasharray={`${2 * Math.PI * 64}`} 
                strokeDashoffset={`${2 * Math.PI * 64 * (1 - (providerTotals['openai'] || 0) / (totalCost || 1))}`} 
                strokeWidth="16"
              ></circle>
            </svg>
            <div className="absolute inset-0 flex flex-col items-center justify-center">
              <span className="font-label-sm text-on-surface-variant uppercase">Filtered Total</span>
              <span className="font-headline-md text-on-surface font-bold">${totalCost.toLocaleString(undefined, { maximumFractionDigits: 0 })}</span>
            </div>
          </div>

          <div className="space-y-2 mt-4">
            {Object.keys(providerTotals).map((p, i) => (
              <div key={p} className="flex justify-between items-center">
                <div className="flex items-center gap-2">
                  <div className={`w-3 h-3 rounded-full ${i === 0 ? 'bg-primary' : i === 1 ? 'bg-tertiary' : 'bg-surface-variant'}`}></div>
                  <span className="text-body-sm text-on-surface capitalize">{p}</span>
                </div>
                <span className="font-label-md text-on-surface font-mono">${providerTotals[p].toFixed(2)}</span>
              </div>
            ))}
          </div>
        </div>

        {/* Spend by Model */}
        <div className="col-span-12 md:col-span-6 lg:col-span-6 glass-card rounded-xl p-6">
          <div className="flex items-center gap-2 mb-6">
            <span className="material-symbols-outlined text-primary text-[20px]">deployed_code</span>
            <h3 className="font-headline-sm text-headline-sm text-on-surface">Spend by Model</h3>
          </div>
          {sortedModels.length === 0 ? (
            <p className="text-body-sm text-on-surface-variant">No requests match the current filters.</p>
          ) : (
            <div className="space-y-4">
              {sortedModels.map(([model, cost]) => {
                const pct = (cost / maxModelCost) * 100;
                const share = totalCost > 0 ? (cost / totalCost) * 100 : 0;
                return (
                  <div key={model}>
                    <div className="flex justify-between text-body-sm mb-1.5">
                      <span className="text-on-surface font-mono text-xs">
                        {model} <span className="text-outline">({modelProviders[model]})</span>
                      </span>
                      <span className="text-on-surface-variant font-mono">
                        ${cost.toFixed(2)} ({share.toFixed(1)}%)
                      </span>
                    </div>
                    <div className="h-2 bg-surface-variant rounded-full overflow-hidden">
                      <div style={{ width: `${Math.max(pct, 2)}%` }} className="h-full rounded-full bg-primary" />
                    </div>
                  </div>
                );
              })}
            </div>
          )}
        </div>

        {/* Monthly Spend Trend */}
        <div className="col-span-12 md:col-span-6 lg:col-span-6 glass-card rounded-xl p-6 space-y-4">
          <div>
            <h3 className="font-headline-sm text-headline-sm text-on-surface">Monthly Spend Trend</h3>
            <p className="font-body-sm text-body-sm text-on-surface-variant">Total cost per calendar month (last 6 months)</p>
          </div>
          <div className="h-48 flex items-end gap-3 px-2 border-b border-outline-variant">
            {monthlyCosts.map((cost, idx) => {
              const pct = (cost / maxMonthlyCost) * 90;
              return (
                <div
                  key={idx}
                  style={{ height: `${Math.max(pct, 4)}%` }}
                  className="flex-1 bg-tertiary/20 rounded-t border-t border-tertiary/40 transition-all hover:bg-tertiary/40 group relative cursor-pointer"
                >
                  <div className="hidden group-hover:block absolute -top-10 left-1/2 -translate-x-1/2 bg-surface-container border border-outline px-2 py-1 rounded text-label-sm whitespace-nowrap z-10 shadow-lg">
                    ${cost.toFixed(2)}
                  </div>
                </div>
              );
            })}
          </div>
          <div className="flex justify-between text-[10px] text-outline font-bold px-2">
            {last6Months.map((m) => (
              <span key={m.label} className="flex-1 text-center">{m.label}</span>
            ))}
          </div>
        </div>

        {/* Team Attribution */}
        <div className="col-span-12 md:col-span-6 lg:col-span-6 glass-card rounded-xl p-6">
          <div className="flex items-center justify-between mb-6">
            <h3 className="font-headline-sm text-headline-sm text-on-surface">Team Attribution</h3>
            {currentUserRole !== 'Viewer' && (
              <span className="text-label-sm text-on-surface-variant">Click a team for per-user costs</span>
            )}
          </div>
          <div className="space-y-4">
            {Object.keys(budgets).map((team) => {
              const spent = teamTotals[team] || 0;
              const limit = budgets[team].limit;
              const pct = (spent / limit) * 100;
              const canDrill = currentUserRole !== 'Viewer';
              const isExpanded = expandedTeam === team;
              const userRows = Object.entries(teamUserTotals[team] || {}).sort((a, b) => b[1] - a[1]);
              return (
                <div key={team}>
                  <div
                    onClick={() => canDrill && setExpandedTeam(isExpanded ? null : team)}
                    className={canDrill ? 'cursor-pointer' : undefined}
                  >
                    <div className="flex justify-between text-body-sm mb-1.5">
                      <span className="text-on-surface flex items-center gap-1">
                        {canDrill && (
                          <span className="material-symbols-outlined text-[16px] text-on-surface-variant">
                            {isExpanded ? 'expand_more' : 'chevron_right'}
                          </span>
                        )}
                        {team}
                      </span>
                      <span className="text-on-surface-variant font-mono">${spent.toFixed(2)} / ${limit.toLocaleString()} ({pct.toFixed(1)}%)</span>
                    </div>
                    <div className="h-2 bg-surface-variant rounded-full overflow-hidden">
                      <div
                        style={{ width: `${Math.min(pct, 100)}%` }}
                        className={`h-full rounded-full ${pct > 90 ? 'bg-rose-500 animate-pulse' : 'bg-primary'}`}
                      ></div>
                    </div>
                  </div>

                  {canDrill && isExpanded && (
                    <div className="mt-3 ml-5 pl-3 border-l border-outline-variant space-y-2">
                      {userRows.length === 0 ? (
                        <p className="text-label-sm text-on-surface-variant">No attributed requests for this team.</p>
                      ) : (
                        userRows.map(([email, cost]) => {
                          const userPct = spent > 0 ? (cost / spent) * 100 : 0;
                          return (
                            <div key={email}>
                              <div className="flex justify-between text-label-sm mb-1">
                                <span className="text-on-surface-variant font-mono text-xs truncate max-w-[60%]">{email}</span>
                                <span className="text-on-surface font-mono text-xs">${cost.toFixed(4)} ({userPct.toFixed(1)}%)</span>
                              </div>
                              <div className="h-1.5 bg-surface-variant rounded-full overflow-hidden">
                                <div style={{ width: `${Math.max(userPct, 2)}%` }} className="h-full rounded-full bg-tertiary" />
                              </div>
                            </div>
                          );
                        })
                      )}
                    </div>
                  )}
                </div>
              );
            })}
          </div>
        </div>

        {/* Forecasting Info */}
        <div className="col-span-12 md:col-span-6 lg:col-span-6 glass-card rounded-xl p-6 flex flex-col justify-between bg-gradient-to-br from-surface-container to-surface-container-low border-primary/20">
          <div className="flex items-center gap-2 mb-4">
            <span className="material-symbols-outlined text-primary" style={{ fontVariationSettings: "'FILL' 1" }}>analytics</span>
            <h3 className="font-headline-sm text-headline-sm text-on-surface">Cost Forecasting</h3>
          </div>
          <div className="space-y-4">
            <div className="p-4 rounded-lg bg-surface-container-high border border-outline-variant">
              <p className="text-label-sm text-on-surface-variant uppercase tracking-wider mb-1">Projected End of Month</p>
              <div className="flex items-baseline gap-2">
                <span className="text-headline-md font-bold text-on-surface">${(totalCost * 1.2).toLocaleString(undefined, { minimumFractionDigits: 2, maximumFractionDigits: 2 })}</span>
                <span className="text-emerald-400 text-label-sm">Budget within margins</span>
              </div>
            </div>
            <div className="grid grid-cols-2 gap-3">
              <div className="p-3 rounded-lg bg-surface-container-high/50">
                <p className="text-label-sm text-on-surface-variant mb-1">Next 7 Days Projected</p>
                <span className="text-body-lg font-medium text-on-surface">${(totalCost * 0.25).toLocaleString(undefined, { minimumFractionDigits: 2, maximumFractionDigits: 2 })}</span>
              </div>
              <div className="p-3 rounded-lg bg-surface-container-high/50">
                <p className="text-label-sm text-on-surface-variant mb-1">Efficiency Score</p>
                <span className="text-body-lg font-medium text-primary">96 / 100</span>
              </div>
            </div>
          </div>
        </div>
      </section>

      {/* Requests Summary Table */}
      <section className="glass-card rounded-xl overflow-hidden mt-6">
        <div className="px-6 py-4 border-b border-outline-variant flex justify-between items-center bg-surface-container">
          <h3 className="font-headline-sm text-headline-sm text-on-surface">AI Requests Telemetry Logs</h3>
          <span className="px-2 py-0.5 bg-primary-container text-on-primary-container text-xs rounded-full font-mono">
            {filteredRequests.length} Packets Found
          </span>
        </div>
        <div className="overflow-x-auto">
          <table className="w-full text-left border-collapse">
            <thead className="bg-surface-container-low text-on-surface-variant font-label-md text-label-md">
              <tr>
                <th className="px-6 py-4 font-medium border-b border-outline-variant">Timestamp</th>
                <th className="px-6 py-4 font-medium border-b border-outline-variant">Team</th>
                <th className="px-6 py-4 font-medium border-b border-outline-variant">Workflow</th>
                <th className="px-6 py-4 font-medium border-b border-outline-variant">Provider</th>
                <th className="px-6 py-4 font-medium border-b border-outline-variant text-right">Tokens</th>
                <th className="px-6 py-4 font-medium border-b border-outline-variant text-right">Cost</th>
                <th className="px-6 py-4 font-medium border-b border-outline-variant">Status</th>
              </tr>
            </thead>
            <tbody className="text-body-sm text-on-surface divide-y divide-outline-variant/30">
              {paginatedRequests.map((r) => {
                const dateStr = new Date(r.timestamp).toLocaleString();
                return (
                  <tr key={r.id} className="hover:bg-surface-variant/20 transition-all">
                    <td className="px-6 py-4 font-mono text-xs">{dateStr}</td>
                    <td className="px-6 py-4">{r.team}</td>
                    <td className="px-6 py-4">{r.workflow}</td>
                    <td className="px-6 py-4">
                      <span className="flex items-center gap-2 font-mono text-xs">
                        <span className="material-symbols-outlined text-[16px] text-primary">deployed_code</span>
                        {r.provider} ({r.model})
                      </span>
                    </td>
                    <td className="px-6 py-4 text-right font-mono">{(r.tokens_in + r.tokens_out).toLocaleString()}</td>
                    <td className="px-6 py-4 text-right font-mono font-bold text-primary">${r.cost.toFixed(4)}</td>
                    <td className="px-6 py-4">
                      <span className={`px-2 py-1 rounded-full text-[10px] uppercase font-bold ${
                        r.status.includes('Leak') || r.status.includes('Blocked')
                          ? 'bg-rose-950 text-rose-300'
                          : r.status.includes('Flagged')
                          ? 'bg-amber-950 text-amber-300'
                          : 'bg-emerald-950/40 text-emerald-400'
                      }`}>
                        {r.status}
                      </span>
                    </td>
                  </tr>
                );
              })}
            </tbody>
          </table>
        </div>

        {/* Pagination Footer */}
        <div className="px-6 py-3 border-t border-outline-variant flex justify-between items-center text-body-sm text-on-surface-variant bg-surface-container-low">
          <span>Showing Page {currentPage} of {totalPages || 1}</span>
          <div className="flex gap-4">
            <button
              onClick={() => setCurrentPage((c) => Math.max(c - 1, 1))}
              disabled={currentPage === 1}
              className="hover:text-primary transition-all disabled:opacity-50 font-bold"
            >
              Previous
            </button>
            <button
              onClick={() => setCurrentPage((c) => Math.min(c + 1, totalPages))}
              disabled={currentPage === totalPages || totalPages === 0}
              className="hover:text-primary transition-all disabled:opacity-50 font-bold"
            >
              Next
            </button>
          </div>
        </div>
      </section>
      </>
      )}
    </div>
  );
};
