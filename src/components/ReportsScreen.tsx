import React, { useState } from 'react';
import { ArrowRight, Download, FileText, Mail, Printer } from 'lucide-react';
import { MAX_REQUESTS_LOADED, useAppState } from '../context/StateContext';
import { supabase } from '../lib/supabase';
import { canAdminister } from '../lib/security';
import { coverage, GATEWAY_REPORTS, reportCsv, reportHtml, type GatewayReportId } from '../lib/gatewayReports';
import { EmptyState, InlineAlert, PageHeader, Panel, type Tone } from './ui';
import { btn, fieldLabel, input } from './ui/styles';

// Reports on gateway traffic. They are made in the browser, on demand, from the
// requests, budgets and policies already loaded. There is no scheduled
// delivery: nothing on the server would run it.
export const ReportsScreen: React.FC<{ setScreen: (screen: string) => void }> = ({ setScreen }) => {
  const { requests, budgets, policies, currentOrganization, currentMemberRole } = useAppState();
  const data = { requests, budgets, policies, truncated: requests.length >= MAX_REQUESTS_LOADED };
  const hasData = requests.length > 0 || policies.length > 0 || Object.keys(budgets).length > 0;
  const [message, setMessage] = useState<{ tone: Tone; text: string } | null>(null);

  const download = (id: GatewayReportId) => {
    setMessage(null);
    const url = URL.createObjectURL(new Blob([reportCsv(id, data)], { type: 'text/csv;charset=utf-8;' }));
    const link = document.createElement('a');
    link.href = url;
    link.download = `peek_${id}_report_${new Date().toISOString().slice(0, 10)}.csv`;
    link.click();
    setTimeout(() => URL.revokeObjectURL(url), 1000);
  };

  const print = (id: GatewayReportId) => {
    const w = window.open('', '_blank');
    if (!w) {
      setMessage({ tone: 'warning', text: 'Your browser blocked the report window. Allow pop-ups for Peek, then try again.' });
      return;
    }
    setMessage(null);
    w.document.write(reportHtml(id, data, currentOrganization.name));
    w.document.close();
  };

  return (
    <div className="space-y-6">
      <PageHeader eyebrow="Analyze" title="Gateway reports"
        description="Reports on requests sent through the Peek gateway. For your whole AI spend, use the AI FinOps report."
        actions={<button onClick={() => setScreen('finops-report')} className={btn.secondary}>Open the AI FinOps report <ArrowRight aria-hidden className="size-4" /></button>} />

      {message && <InlineAlert tone={message.tone}>{message.text}</InlineAlert>}

      {!hasData ? (
        <Panel>
          <EmptyState icon={FileText} title="Nothing to report yet">
            These reports fill in once requests go through the Peek gateway.
          </EmptyState>
        </Panel>
      ) : (
        <>
          <p className="text-body-sm text-on-surface-variant">{coverage(data)}</p>
          <div className="grid grid-cols-1 gap-4 lg:grid-cols-3">
            {GATEWAY_REPORTS.map((r) => (
              <Panel key={r.id} title={r.title} description={r.desc}>
                <div className="flex flex-wrap gap-2">
                  <button onClick={() => print(r.id)} className={btn.secondary} aria-label={`Print or save as PDF: ${r.title}`}><Printer aria-hidden className="size-4" /> Print or PDF</button>
                  <button onClick={() => download(r.id)} className={btn.secondary} aria-label={`Download CSV: ${r.title}`}><Download aria-hidden className="size-4" /> CSV</button>
                </div>
              </Panel>
            ))}
          </div>
          {canAdminister(currentMemberRole) && <EmailLink key={currentOrganization.id} orgId={currentOrganization.id} />}
        </>
      )}
    </div>
  );
};

/** Emails a member a link to Peek (send-report-email). The email holds no figures. */
const EmailLink: React.FC<{ orgId: string }> = ({ orgId }) => {
  const [reportId, setReportId] = useState<GatewayReportId>('exec');
  const [to, setTo] = useState('');
  const [sending, setSending] = useState(false);
  const [result, setResult] = useState<{ tone: Tone; text: string } | null>(null);

  const send = async (e: React.FormEvent) => {
    e.preventDefault();
    setSending(true);
    setResult(null);
    const { data, error } = await supabase.functions.invoke('send-report-email', { body: { org_id: orgId, report_id: reportId, to } });
    let reason: string | null = null;
    if (error) {
      reason = 'The email was not sent.';
      try {
        const b = (await (error as { context?: Response }).context?.json()) as { error?: string; reason?: string } | undefined;
        reason = b?.error ?? b?.reason ?? reason;
      } catch { /* keep the default */ }
    } else if (!(data as { sent?: boolean } | null)?.sent) {
      reason = 'The email was not sent.';
    }
    setSending(false);
    setResult(reason ? { tone: 'negative', text: `Not sent: ${reason}` } : { tone: 'positive', text: `Email sent to ${to}.` });
  };

  return (
    <Panel title="Email a link" description="Tells a member of this organization that a report is ready, with a link to Peek. The email holds no figures.">
      <form onSubmit={(e) => void send(e)} className="flex flex-wrap items-end gap-3">
        <div className="w-full sm:w-64">
          <label htmlFor="report-email-id" className={fieldLabel}>Report</label>
          <select id="report-email-id" value={reportId} onChange={(e) => setReportId(e.target.value as GatewayReportId)} className={input}>
            {GATEWAY_REPORTS.map((r) => <option key={r.id} value={r.id}>{r.title}</option>)}
          </select>
        </div>
        <div className="w-full sm:w-64">
          <label htmlFor="report-email-to" className={fieldLabel}>Member's email</label>
          <input id="report-email-to" type="email" required value={to} onChange={(e) => setTo(e.target.value)} className={input} />
        </div>
        <button type="submit" disabled={sending} className={btn.primary}><Mail aria-hidden className="size-4" /> {sending ? 'Sending…' : 'Send'}</button>
      </form>
      {result && <InlineAlert tone={result.tone} className="mt-3">{result.text}</InlineAlert>}
    </Panel>
  );
};
