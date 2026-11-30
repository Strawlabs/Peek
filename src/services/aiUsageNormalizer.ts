import { PROVIDER_PRICING, type TelemetryRequest } from '../context/StateContext';
import type { RawUsagePayload } from './aiProviderConnectors';

export class AIUsageNormalizer {
  /**
   * Normalizes any raw AI usage payload into a standardized TelemetryRequest object.
   */
  static normalize(payload: RawUsagePayload): TelemetryRequest {
    const provider = (payload.provider || 'openai').toLowerCase();
    const model = payload.model || 'gpt-4o';
    const tokensIn = payload.tokens_in || 0;
    const tokensOut = payload.tokens_out || 0;

    // Calculate cost if not provided explicitly
    let calculatedCost = payload.cost ?? 0;
    if (calculatedCost <= 0) {
      const pricing = PROVIDER_PRICING[provider]?.[model] || { input: 1.00, output: 3.00 };
      calculatedCost = parseFloat((((tokensIn * pricing.input) + (tokensOut * pricing.output)) / 1_000_000).toFixed(6));
      if (provider !== 'local' && calculatedCost < 0.002) {
        calculatedCost = 0.0025;
      }
    }

    const team = payload.team || 'Engineering';
    const project = payload.project || 'Project Phoenix';
    const department = team === 'Engineering' || team === 'Research' || team === 'Product Design' ? 'R&D' : (team === 'Marketing' ? 'GTM' : 'Operations');

    return {
      id: 'req-' + Math.random().toString(36).substring(2, 11),
      provider,
      model,
      tokens_in: tokensIn,
      tokens_out: tokensOut,
      cost: calculatedCost,
      latency: payload.latency ?? 0.4,
      timestamp: payload.timestamp ?? Date.now(),
      team,
      project,
      department,
      workflow: payload.workflow || 'AI Dev Task',
      customer: payload.developer || 'aswini m (ammu2406sm@gmail.com)',
      prompt: payload.prompt_text || 'Usage event ingested via Peek AI Intelligence Layer',
      response: `Ingested usage telemetry from source: ${payload.source || 'proxy'} via ${payload.tool || 'Peek Gateway'}.`,
      status: payload.status || 'Optimal',
      tool: payload.tool || (payload.source === 'copilot_api' ? 'GitHub Copilot' : payload.source === 'cursor_logs' ? 'Cursor IDE' : 'Peek Gateway'),
      source: payload.source || 'proxy',
      actual_cost: calculatedCost,
      metadata: payload.metadata || {}
    };
  }

  /**
   * Batch normalizes multiple raw usage payloads.
   */
  static normalizeBatch(payloads: RawUsagePayload[]): TelemetryRequest[] {
    return payloads.map((p) => this.normalize(p));
  }

  // File imports moved server-side: see supabase/functions/_shared/pilot (S3).
}
