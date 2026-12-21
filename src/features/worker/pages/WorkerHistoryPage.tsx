import { useState } from 'react';
import { useAuth } from '@/app/AuthProvider';
import { useQuery } from '@tanstack/react-query';
import { CheckCircle2, Clock, Loader2, ChevronDown, ChevronUp, MapPin, AlertCircle } from 'lucide-react';
import { supabase, isMockMode } from '@/lib/supabase';
import { formatCurrency } from '@/shared/utils/format';
import { QK } from '@/lib/queryKeys';
import { getWorkerRouteHistory, type WorkerRouteHistoryItem } from '../services/workerRouteService';
import type { Delivery } from '@/lib/database.types';

async function getPicklistDeliveries(picklistId: string): Promise<Delivery[]> {
  if (isMockMode()) return [];
  const { data, error } = await supabase
    .from('deliveries')
    .select('*, party:parties(*), payments(*)')
    .eq('picklist_id', picklistId)
    .order('sequence_order', { ascending: true });
  if (error) throw new Error(error.message);
  return (data || []) as Delivery[];
}

export function WorkerHistoryPage() {
  const { profile } = useAuth();
  const workerId = profile?.worker_id || profile?.id || '';
  const [expanded, setExpanded] = useState<string | null>(null);

  const { data: routes = [], isLoading, error } = useQuery({
    queryKey: QK.workerHistoryRpc(workerId),
    queryFn: () => getWorkerRouteHistory(workerId, 50),
    enabled: !!workerId,
  });

  const { data: expandedDeliveries = [], isLoading: expLoading } = useQuery({
    queryKey: ['worker-history-deliveries', expanded],
    queryFn: () => getPicklistDeliveries(expanded!),
    enabled: !!expanded,
  });

  if (isLoading) {
    return (
      <div className="flex items-center justify-center h-64">
        <Loader2 className="h-6 w-6 animate-spin text-blue-500" />
      </div>
    );
  }

  if (error) {
    return (
      <div className="p-4 max-w-lg mx-auto">
        <div className="p-3 rounded-xl bg-danger-50 dark:bg-danger-950/40 border border-danger-200 dark:border-danger-800 text-xs text-danger-700 dark:text-danger-300 flex items-center gap-2">
          <AlertCircle className="h-4 w-4 shrink-0" />
          <span>{(error as Error).message}</span>
        </div>
      </div>
    );
  }

  return (
    <div className="p-4 space-y-4 max-w-lg mx-auto">
      <h1 className="text-lg font-bold text-surface-900 dark:text-white">Route History</h1>

      {routes.length === 0 ? (
        <div className="text-center py-12">
          <Clock className="h-10 w-10 text-surface-300 dark:text-surface-600 mx-auto mb-3" />
          <p className="text-sm text-surface-500 dark:text-surface-400">No route history yet.</p>
        </div>
      ) : (
        <div className="space-y-3">
          {routes.map((r: WorkerRouteHistoryItem) => {
            const isOpen = expanded === r.picklist_id;

            const duration =
              r.started_at && r.completed_at
                ? (() => {
                    const diff = Math.max(0, new Date(r.completed_at).getTime() - new Date(r.started_at).getTime());
                    const h = Math.floor(diff / 3600000);
                    const m = Math.floor((diff % 3600000) / 60000);
                    return h > 0 ? `${h}h ${m}m` : `${m}m`;
                  })()
                : '--';

            return (
              <div key={r.picklist_id} className="bg-white dark:bg-surface-800 border border-surface-200 dark:border-surface-700 rounded-xl overflow-hidden shadow-xs">
                <button
                  onClick={() => setExpanded(isOpen ? null : r.picklist_id)}
                  className="w-full p-3.5 flex items-center gap-3 text-left hover:bg-surface-50/60 dark:hover:bg-surface-700/50 transition-colors cursor-pointer"
                >
                  <div className="h-8 w-8 rounded-lg bg-emerald-100 dark:bg-emerald-900/30 flex items-center justify-center flex-shrink-0">
                    <CheckCircle2 className="h-4 w-4 text-emerald-600 dark:text-emerald-400" />
                  </div>
                  <div className="flex-1 min-w-0">
                    <div className="flex items-center gap-1.5">
                      <span className="text-sm font-bold text-surface-900 dark:text-white truncate">
                        {r.route_name || r.picklist_number}
                      </span>
                      <span className="text-[9px] font-semibold uppercase px-1.5 py-0.5 rounded bg-surface-100 dark:bg-surface-700 text-surface-600 dark:text-surface-300">
                        {r.status}
                      </span>
                    </div>
                    <div className="text-[10px] text-surface-500 dark:text-surface-400 flex items-center gap-2 mt-0.5 flex-wrap">
                      <span>{new Date(r.completed_at || r.date).toLocaleDateString('en-IN', { day: 'numeric', month: 'short', year: 'numeric' })}</span>
                      <span>•</span>
                      <span>{r.completed_parties}/{r.total_parties} parties</span>
                      <span>•</span>
                      <span>{duration}</span>
                    </div>
                  </div>
                  <div className="text-right flex-shrink-0 mr-1">
                    <div className="text-xs font-black text-surface-900 dark:text-white">{formatCurrency(r.sales)}</div>
                    <div className="text-[10px] text-emerald-600 dark:text-emerald-400 font-semibold">
                      Cash: {formatCurrency(r.cash_collected)}
                    </div>
                  </div>
                  {isOpen ? <ChevronUp className="h-4 w-4 text-surface-400" /> : <ChevronDown className="h-4 w-4 text-surface-400" />}
                </button>

                {isOpen && (
                  <div className="border-t border-surface-200 dark:border-surface-700">
                    {/* Separated authoritative summary grid */}
                    <div className="grid grid-cols-3 border-b border-surface-100 dark:border-surface-700 bg-surface-50/50 dark:bg-surface-900/30 text-center">
                      <div className="p-2">
                        <div className="text-xs font-bold text-surface-900 dark:text-white">{formatCurrency(r.planned_invoice_value)}</div>
                        <div className="text-[9px] font-bold text-surface-400 uppercase tracking-wider">Planned</div>
                      </div>
                      <div className="p-2 border-x border-surface-100 dark:border-surface-700">
                        <div className="text-xs font-bold text-primary-600 dark:text-primary-400">{formatCurrency(r.sales)}</div>
                        <div className="text-[9px] font-bold text-surface-400 uppercase tracking-wider">Delivered Sales</div>
                      </div>
                      <div className="p-2">
                        <div className="text-xs font-bold text-emerald-600 dark:text-emerald-400">{formatCurrency(r.cash_collected)}</div>
                        <div className="text-[9px] font-bold text-surface-400 uppercase tracking-wider">Cash Collected</div>
                      </div>
                    </div>

                    <div className="grid grid-cols-3 border-b border-surface-100 dark:border-surface-700 bg-surface-50/30 dark:bg-surface-900/20 text-center">
                      <div className="p-2">
                        <div className="text-xs font-bold text-indigo-600 dark:text-indigo-400">
                          {formatCurrency(r.verified_online_payments)}
                        </div>
                        <div className="text-[9px] font-bold text-surface-400 uppercase tracking-wider">
                          UPI Verified {r.upi_pending_verification > 0 ? `(+${formatCurrency(r.upi_pending_verification)} pend)` : ''}
                        </div>
                      </div>
                      <div className="p-2 border-x border-surface-100 dark:border-surface-700">
                        <div className="text-xs font-bold text-blue-600 dark:text-blue-400">
                          {formatCurrency(r.cheque_cleared)}
                        </div>
                        <div className="text-[9px] font-bold text-surface-400 uppercase tracking-wider">
                          Chq Cleared {r.cheque_pending > 0 ? `(+${formatCurrency(r.cheque_pending)} recd)` : ''}
                        </div>
                      </div>
                      <div className="p-2">
                        <div className="text-xs font-bold text-amber-600 dark:text-amber-400">{formatCurrency(r.explicit_credit)}</div>
                        <div className="text-[9px] font-bold text-surface-400 uppercase tracking-wider">Explicit Credit</div>
                      </div>
                    </div>

                    <div className="grid grid-cols-4 border-b border-surface-100 dark:border-surface-700 bg-white dark:bg-surface-800/50 text-center text-[10px]">
                      <div className="p-2">
                        <div className="font-bold text-surface-700 dark:text-surface-200">{formatCurrency(r.unclassified_pending_payments)}</div>
                        <div className="text-[8px] uppercase text-surface-400">Unpaid Uncl.</div>
                      </div>
                      <div className="p-2 border-l border-surface-100 dark:border-surface-700">
                        <div className="font-bold text-teal-600 dark:text-teal-400">{formatCurrency(r.prior_outstanding_recoveries)}</div>
                        <div className="text-[8px] uppercase text-surface-400">Prior Recov.</div>
                      </div>
                      <div className="p-2 border-l border-surface-100 dark:border-surface-700">
                        <div className="font-bold text-rose-600 dark:text-rose-400">{formatCurrency(r.approved_expenses)}</div>
                        <div className="text-[8px] uppercase text-surface-400">Expenses</div>
                      </div>
                      <div className="p-2 border-l border-surface-100 dark:border-surface-700">
                        <div className="font-bold text-surface-900 dark:text-white">
                          {r.actual_cash_returned != null ? formatCurrency(r.actual_cash_returned) : 'Not Declared'}
                        </div>
                        <div className="text-[8px] uppercase text-surface-400">Handover</div>
                      </div>
                    </div>

                    {/* Per-party breakdown */}
                    <div className="divide-y divide-surface-100 dark:divide-surface-700 max-h-72 overflow-y-auto">
                      {expLoading ? (
                        <div className="p-3 text-center text-xs text-surface-400">Loading deliveries...</div>
                      ) : expandedDeliveries.length === 0 ? (
                        <div className="p-3 text-center text-xs text-surface-400">No party delivery details found.</div>
                      ) : (
                        expandedDeliveries.map((d) => {
                          const isCredit = d.is_explicit_credit || d.payment_mode === 'credit';
                          const activePay = (d.payments || []).filter(
                            (p) =>
                              !['reversed', 'bounced', 'cancelled', 'rejected'].includes(p.status) &&
                              p.verification_status !== 'rejected' &&
                              p.payment_mode !== 'credit'
                          );
                          const paidAmt = activePay.reduce((s, p) => s + Number(p.amount || 0), 0);
                          const delAmt = Number(d.delivered_amount ?? d.total_amount ?? 0);

                          return (
                            <div key={d.id} className="px-3.5 py-2.5 flex items-center gap-2 text-xs">
                              <MapPin className="h-3 w-3 text-surface-400 flex-shrink-0" />
                              <div className="flex-1 min-w-0">
                                <div className="text-surface-800 dark:text-surface-200 font-medium truncate">
                                  {d.party?.name || 'Customer'}
                                </div>
                                <div className="text-[10px] text-surface-400">
                                  Bill: {formatCurrency(delAmt)} • Paid: {formatCurrency(paidAmt)}
                                </div>
                              </div>
                              <span className={`font-bold ${d.status === 'delivered' ? 'text-emerald-600 dark:text-emerald-400' : d.status === 'partial' ? 'text-amber-600 dark:text-amber-400' : 'text-surface-400'}`}>
                                {d.status === 'delivered' ? '✓' : d.status === 'partial' ? '◐' : '–'}
                              </span>
                              <span className={`font-bold text-right tabular-nums w-24 ${isCredit ? 'text-amber-600 dark:text-amber-400' : 'text-surface-900 dark:text-white'}`}>
                                {isCredit ? formatCurrency(Math.max(0, delAmt - paidAmt)) : formatCurrency(paidAmt)}
                              </span>
                              {d.payment_mode && (
                                <span className={`text-[9px] font-bold uppercase px-1.5 py-0.5 rounded ${
                                  isCredit
                                    ? 'bg-amber-50 text-amber-700 dark:bg-amber-950/40 dark:text-amber-300'
                                    : d.payment_mode === 'cash'
                                    ? 'bg-emerald-50 text-emerald-700 dark:bg-emerald-950/40 dark:text-emerald-300'
                                    : 'bg-blue-50 text-blue-700 dark:bg-blue-950/40 dark:text-blue-300'
                                }`}>
                                  {d.payment_mode}
                                </span>
                              )}
                            </div>
                          );
                        })
                      )}
                    </div>
                  </div>
                )}
              </div>
            );
          })}
        </div>
      )}
    </div>
  );
}
