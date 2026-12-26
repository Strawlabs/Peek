import React, { useState, useRef, useEffect } from 'react';
import { useAppState } from '../context/StateContext';
import { supabase } from '../lib/supabase';

interface Message {
  sender: 'ai' | 'user';
  text: string;
  timestamp: Date;
}

interface AskPeekDrawerProps {
  isOpen: boolean;
  onClose: () => void;
}

export const AskPeekDrawer: React.FC<AskPeekDrawerProps> = ({ isOpen, onClose }) => {
  const { requests, recommendations, policies, budgets } = useAppState();
  const [messages, setMessages] = useState<Message[]>([
    {
      sender: 'ai',
      text: 'Welcome to **Peek AI Copilot**. I can help you analyze your organization\'s AI spend, check governance risks, explore budget compliance, and get custom recommendations.',
      timestamp: new Date(),
    },
  ]);
  const [inputValue, setInputValue] = useState('');
  const [isThinking, setIsThinking] = useState(false);
  const chatEndRef = useRef<HTMLDivElement>(null);

  useEffect(() => {
    if (chatEndRef.current) {
      chatEndRef.current.scrollIntoView({ behavior: 'smooth' });
    }
  }, [messages, isOpen]);

  const buildContext = () => {
    const totalCost = requests.reduce((sum, r) => sum + r.cost, 0);
    const flaggedCount = requests.filter(r => r.status.includes('Flagged')).length;
    const piiCount = requests.filter(r => r.status.includes('PII')).length;
    const policyViolationCount = requests.filter(r => r.status === 'Policy Flagged' || r.status === 'Policy Blocked').length;

    const costByTeam: Record<string, number> = {};
    for (const r of requests) costByTeam[r.team] = (costByTeam[r.team] || 0) + r.cost;
    const topSpendByTeam = Object.entries(costByTeam)
      .map(([team, cost]) => ({ team, cost: parseFloat(cost.toFixed(2)) }))
      .sort((a, b) => b.cost - a.cost)
      .slice(0, 5);

    return {
      totalCost: parseFloat(totalCost.toFixed(2)),
      totalRequests: requests.length,
      flaggedCount,
      piiCount,
      policyViolationCount,
      activePolicies: policies.filter(p => p.active).map(p => ({ name: p.name, type: p.type, action: p.action })),
      activeRecommendations: recommendations
        .filter(r => r.status === 'active')
        .map(r => ({ title: r.title, suggestion: r.suggestion, savings: r.savings, confidence: r.confidence })),
      budgets: Object.entries(budgets).map(([team, b]) => ({ team, limit: b.limit, spent: parseFloat(b.spent.toFixed(2)) })),
      topSpendByTeam,
    };
  };

  const handleSend = async (text: string) => {
    if (!text.trim() || isThinking) return;

    const userMsg: Message = {
      sender: 'user',
      text,
      timestamp: new Date(),
    };

    const history = messages;
    setMessages((prev) => [...prev, userMsg]);
    setInputValue('');
    setIsThinking(true);

    try {
      const { data, error } = await supabase.functions.invoke('ask-peek', {
        body: {
          question: text,
          history: history.map(m => ({ sender: m.sender, text: m.text })),
          context: buildContext(),
        },
      });

      if (error || data?.error) {
        throw new Error(data?.error || error?.message || 'Ask Peek is unavailable right now.');
      }

      setMessages((prev) => [
        ...prev,
        { sender: 'ai', text: data.answer as string, timestamp: new Date() },
      ]);
    } catch (err) {
      const message = err instanceof Error ? err.message : 'Unknown error';
      setMessages((prev) => [
        ...prev,
        {
          sender: 'ai',
          text: `⚠️ I couldn't reach the Claude-powered analyst backend (${message}). Make sure the \`ask-peek\` edge function is deployed with an \`ANTHROPIC_API_KEY\` secret.`,
          timestamp: new Date(),
        },
      ]);
    } finally {
      setIsThinking(false);
    }
  };

  return (
    <div
      className={`fixed right-0 top-16 bottom-0 w-full max-w-[500px] bg-surface-container-lowest border-l border-outline-variant z-50 flex flex-col transition-transform duration-300 transform ${
        isOpen ? 'translate-x-0' : 'translate-x-full'
      }`}
    >
      {/* Header */}
      <div className="p-stack-lg border-b border-outline-variant flex items-center justify-between bg-surface-container-lowest/80 backdrop-blur-md">
        <div className="flex items-center gap-stack-md">
          <div className="w-10 h-10 rounded-full bg-primary-container flex items-center justify-center animate-pulse">
            <span className="material-symbols-outlined text-on-primary-container text-[24px]">smart_toy</span>
          </div>
          <div>
            <h3 className="font-headline-sm text-headline-sm text-on-surface">Ask Peek</h3>
            <div className="flex items-center gap-unit">
              <div className="w-1.5 h-1.5 rounded-full bg-green-500"></div>
              <span className="font-label-sm text-label-sm text-on-surface-variant">Model: Claude 3.5 Sonnet (Enterprise Analyst)</span>
            </div>
          </div>
        </div>
        <div className="flex items-center gap-stack-sm">
          <button
            onClick={() =>
              setMessages([
                {
                  sender: 'ai',
                  text: 'Chat history cleared. How can I help you analyze your organization\'s AI telemetry today?',
                  timestamp: new Date(),
                },
              ])
            }
            className="p-2 hover:bg-surface-variant rounded-lg transition-colors text-on-surface-variant"
            title="Clear Chat"
          >
            <span className="material-symbols-outlined">delete</span>
          </button>
          <button
            onClick={onClose}
            className="p-2 hover:bg-surface-variant rounded-lg transition-colors text-on-surface-variant"
            title="Close"
          >
            <span className="material-symbols-outlined">close</span>
          </button>
        </div>
      </div>

      {/* Conversation Feed */}
      <div className="flex-1 overflow-y-auto p-stack-lg space-y-stack-lg custom-scrollbar">
        {messages.map((msg, index) => (
          <div
            key={index}
            className={`flex flex-col ${msg.sender === 'user' ? 'items-end' : 'items-start'}`}
          >
            <div className={`flex gap-stack-sm max-w-[85%] ${msg.sender === 'user' ? 'flex-row-reverse' : ''}`}>
              <div
                className={`flex-shrink-0 w-8 h-8 rounded-full flex items-center justify-center mt-1 ${
                  msg.sender === 'user' ? 'bg-secondary-container text-on-secondary-container' : 'bg-primary text-on-primary'
                }`}
              >
                <span className="material-symbols-outlined text-[18px]">
                  {msg.sender === 'user' ? 'person' : 'smart_toy'}
                </span>
              </div>
              <div className="space-y-stack-md w-full">
                <div
                  className={`p-stack-lg rounded-2xl ${
                    msg.sender === 'user'
                      ? 'bg-primary-container text-on-primary-container rounded-tr-none'
                      : 'bg-surface-container border border-outline-variant rounded-tl-none'
                  }`}
                >
                  <p className="font-body-md text-body-md leading-relaxed whitespace-pre-line text-on-surface">
                    {msg.text}
                  </p>
                  {msg.sender === 'ai' && index === 0 && (
                    <div className="mt-4 space-y-2">
                      <div className="text-xs text-outline font-bold">SUGGESTED QUESTIONS:</div>
                      <button
                        onClick={() => handleSend('why did AI spend increase last week?')}
                        className="block text-left text-xs text-primary hover:underline"
                      >
                        "@peek why did AI spend increase last week?"
                      </button>
                      <button
                        onClick={() => handleSend('show policy violations')}
                        className="block text-left text-xs text-primary hover:underline"
                      >
                        "@peek show policy violations"
                      </button>
                      <button
                        onClick={() => handleSend('where can we reduce AI costs?')}
                        className="block text-left text-xs text-primary hover:underline"
                      >
                        "@peek where can we reduce AI costs?"
                      </button>
                    </div>
                  )}
                </div>
              </div>
            </div>
          </div>
        ))}
        <div ref={chatEndRef} />
      </div>

      {/* Chat Input Area */}
      <div className="p-stack-lg bg-surface-container-lowest border-t border-outline-variant">
        <div className="relative flex items-center">
          <textarea
            value={inputValue}
            onChange={(e) => setInputValue(e.target.value)}
            onKeyDown={(e) => {
              if (e.key === 'Enter' && !e.shiftKey) {
                e.preventDefault();
                handleSend(inputValue);
              }
            }}
            className="w-full bg-surface-container-high border border-outline-variant rounded-xl pl-4 pr-12 py-3 text-body-md text-on-surface focus:ring-1 focus:ring-primary focus:border-primary focus:outline-none resize-none placeholder:text-outline"
            placeholder="Ask anything about your AI operations..."
            rows={2}
          />
          <button
            onClick={() => handleSend(inputValue)}
            className="absolute right-3 bottom-3 bg-primary text-on-primary p-2 rounded-lg hover:opacity-90 active:scale-95 transition-all"
          >
            <span className="material-symbols-outlined">send</span>
          </button>
        </div>
        <p className="text-center font-label-sm text-label-sm text-outline mt-stack-md">
          Peek AI can make mistakes. Verify critical governance actions.
        </p>
      </div>
    </div>
  );
};
