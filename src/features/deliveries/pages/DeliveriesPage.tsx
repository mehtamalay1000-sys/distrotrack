import { useState } from 'react';
import { useNavigate } from 'react-router-dom';
import { useQuery, useMutation, useQueryClient } from '@tanstack/react-query';
import { toast } from 'sonner';
import { Search, CheckCircle2, Truck, DollarSign, Trash2, Clock, RotateCcw, AlertCircle } from 'lucide-react';
import { PageHeader, Button, Input, Modal, Select, StatusBadge, EmptyState, LoadingState, ErrorState } from '@/shared/ui';
import { getDeliveries, updateDeliveryStatus, assignDeliveryWorker, deleteDelivery, getDeliveryResetPreview, resetPartyDeliveryAdmin } from '../services/deliveryService';
import { markDeliveryCredit } from '@/features/payments/services/paymentService';
import { getWorkers } from '@/features/workers/services/workerService';
import { formatCurrency, formatDate } from '@/shared/utils/format';
import { QK } from '@/lib/queryKeys';
import type { Delivery } from '@/lib/database.types';
import { AdminCompleteDeliveryModal } from '../components/AdminCompleteDeliveryModal';

export function DeliveriesPage() {
  const navigate = useNavigate();
  const qc = useQueryClient();
  const [search, setSearch] = useState('');
  const [statusFilter, setStatusFilter] = useState<string>('all');
  const [completingDelivery, setCompletingDelivery] = useState<Delivery | null>(null);
  const [resettingDelivery, setResettingDelivery] = useState<Delivery | null>(null);
  const [resetReason, setResetReason] = useState('');

  const { data: deliveries = [], isLoading, error } = useQuery({ queryKey: QK.deliveries, queryFn: getDeliveries });
  const { data: workers = [] } = useQuery({ queryKey: QK.workers, queryFn: getWorkers });

  const { data: resetPreview, isLoading: resetPreviewLoading } = useQuery({
    queryKey: ['delivery-reset-preview', resettingDelivery?.id],
    queryFn: () => (resettingDelivery ? getDeliveryResetPreview(resettingDelivery.id) : null),
    enabled: !!resettingDelivery,
  });

  const resetMut = useMutation({
    mutationFn: ({ id, reason }: { id: string; reason: string }) => resetPartyDeliveryAdmin(id, reason),
    onSuccess: (res: any) => {
      invalidateDeliveryRelated();
      qc.invalidateQueries({ queryKey: ['worker-payments'] });
      qc.invalidateQueries({ queryKey: ['worker-route-deliveries'] });
      toast.success(res?.message || 'Party delivery reset to pending.');
      setResettingDelivery(null);
      setResetReason('');
    },
    onError: (e: Error) => toast.error(e.message),
  });

  const invalidateDeliveryRelated = () => {
    qc.invalidateQueries({ queryKey: QK.deliveries });
    qc.invalidateQueries({ queryKey: QK.payments });
    qc.invalidateQueries({ queryKey: QK.parties });
    qc.invalidateQueries({ queryKey: QK.routes });
    qc.invalidateQueries({ queryKey: QK.picklists });
    qc.invalidateQueries({ queryKey: QK.routeProfitability });
    qc.invalidateQueries({ queryKey: QK.dashboardStats });
    qc.invalidateQueries({ queryKey: QK.workerTodayRouteAny });
    qc.invalidateQueries({ queryKey: QK.workerHistoryAny });
    qc.invalidateQueries({ queryKey: QK.masterOperations });
    qc.invalidateQueries({ queryKey: QK.masterAllWorkers });
  };

  const statusMut = useMutation({
    mutationFn: ({ id, status }: { id: string; status: Delivery['status'] }) => updateDeliveryStatus(id, status),
    onSuccess: () => {
      invalidateDeliveryRelated();
      toast.success('Delivery status updated');
    },
    onError: (e: Error) => toast.error(e.message),
  });

  const workerMut = useMutation({
    mutationFn: ({ id, workerId }: { id: string; workerId: string | null }) => assignDeliveryWorker(id, workerId),
    onSuccess: () => {
      invalidateDeliveryRelated();
      toast.success('Worker assigned');
    },
    onError: (e: Error) => toast.error(e.message),
  });

  const deleteMut = useMutation({
    mutationFn: (id: string) => deleteDelivery(id),
    onSuccess: () => {
      invalidateDeliveryRelated();
      toast.success('Delivery removed from route');
    },
    onError: (e: Error) => toast.error(e.message),
  });

  const creditMut = useMutation({
    mutationFn: (d: Delivery) => markDeliveryCredit(d.id, 'Marked as Credit/Udhari from Admin Deliveries'),
    onSuccess: () => {
      invalidateDeliveryRelated();
      toast.success('Remaining balance marked as Credit / Udhari');
    },
    onError: (e: Error) => toast.error(e.message),
  });

  const filtered = deliveries.filter((d) => {
    const matchesSearch =
      (d.party?.name ?? '').toLowerCase().includes(search.toLowerCase()) ||
      (d.invoice?.invoice_number ?? '').toLowerCase().includes(search.toLowerCase());
    const matchesStatus = statusFilter === 'all' || d.status === statusFilter;
    return matchesSearch && matchesStatus;
  });

  if (isLoading) return <LoadingState />;
  if (error) return <ErrorState message={(error as Error).message} />;

  return (
    <div>
      <PageHeader
        title="Deliveries"
        description="Track daily delivery workload generated from imported SAP picklists"
      />

      {/* Filters */}
      <div className="flex flex-col sm:flex-row gap-3 mb-4">
        <div className="relative w-full sm:max-w-xs flex-1">
          <Search className="absolute left-3 top-1/2 -translate-y-1/2 h-4 w-4 text-surface-400" />
          <input
            type="text"
            placeholder="Search party or invoice #…"
            value={search}
            onChange={(e) => setSearch(e.target.value)}
            className="w-full h-9 pl-9 pr-3 text-sm border border-surface-300 dark:border-surface-600 rounded-lg bg-white dark:bg-surface-800 text-surface-900 dark:text-surface-100 placeholder:text-surface-400 focus:outline-none focus:ring-2 focus:ring-primary-500/40 focus:ring-offset-1 dark:focus:ring-offset-surface-900"
          />
        </div>
        <div className="w-full sm:w-48">
          <Select
            value={statusFilter}
            onChange={(e) => setStatusFilter(e.target.value)}
            options={[
              { value: 'all', label: 'All Statuses' },
              { value: 'pending', label: 'Pending' },
              { value: 'out_for_delivery', label: 'Out for Delivery' },
              { value: 'delivered', label: 'Delivered' },
              { value: 'partial', label: 'Partial Delivery' },
              { value: 'failed', label: 'Failed' },
            ]}
          />
        </div>
      </div>

      {filtered.length === 0 ? (
        <EmptyState
          icon={<Truck className="h-10 w-10" />}
          title="No deliveries found"
          description={search ? 'Try adjusting your filters' : 'Import an SAP Picklist to populate delivery tasks'}
        />
      ) : (
        <>
          {/* Mobile Cards */}
          <div className="md:hidden space-y-3">
            {filtered.map((d) => {
              const activePayments = (d.payments || []).filter(
                (p) =>
                  !['reversed', 'bounced', 'cancelled', 'rejected'].includes(p.status) &&
                  p.verification_status !== 'rejected' &&
                  p.payment_mode !== 'credit'
              );
              const realizedPaid = activePayments
                .filter(
                  (p) =>
                    (p.payment_mode === 'cash' && ['collected', 'cleared'].includes(p.status)) ||
                    (p.payment_mode === 'cheque' && p.status === 'cleared') ||
                    (p.payment_mode === 'upi' && p.verification_status === 'verified' && ['collected', 'cleared'].includes(p.status))
                )
                .reduce((acc, p) => acc + Number(p.amount || 0), 0);
              const pendingVerificationPaid = activePayments
                .filter(
                  (p) =>
                    (p.payment_mode === 'upi' && p.verification_status === 'pending_verification') ||
                    (p.payment_mode === 'cheque' && p.status === 'pending')
                )
                .reduce((acc, p) => acc + Number(p.amount || 0), 0);
              const totalCovered = realizedPaid + pendingVerificationPaid;

              const isDelivered = d.status === 'delivered' || d.status === 'partial';
              const delAmount = isDelivered
                ? Number(d.delivered_amount ?? d.total_amount ?? d.invoice?.net_amount ?? 0)
                : Number(d.total_amount ?? d.invoice?.net_amount ?? 0);
              const remainingBalance = Math.max(0, delAmount - totalCovered);
              const isPaid = isDelivered && realizedPaid >= delAmount && delAmount > 0;
              const firstRealPay = activePayments[0];
              const effectiveMode =
                (d.is_explicit_credit || d.payment_mode === 'credit') && remainingBalance > 0.01
                  ? 'credit'
                  : firstRealPay?.payment_mode || (isPaid ? 'cash' : d.payment_mode) || null;
              const chequeNo = firstRealPay?.cheque_number || null;
              const upiRef = firstRealPay?.reference_number || null;
              const canComplete = d.status === 'pending' || d.status === 'out_for_delivery';

              return (
                <div key={d.id} className="bg-white dark:bg-surface-800 border border-surface-200 dark:border-surface-700 rounded-xl p-3.5 space-y-2.5 shadow-2xs">
                  <div className="flex items-start justify-between gap-2">
                    <div className="min-w-0 flex-1">
                      <div className="font-semibold text-sm text-surface-900 dark:text-surface-100 break-words">
                        {d.party ? d.party.name : 'Unknown Party'}
                      </div>
                      <div className="flex items-center gap-2 flex-wrap text-[11px] text-surface-500 mt-0.5">
                        {d.party?.code && <span className="font-mono">{d.party.code}</span>}
                        <span className="font-mono font-semibold text-surface-700 dark:text-surface-300">
                          {d.invoice?.invoice_number || d.picklist?.picklist_number || `INV-${d.id.slice(0, 8).toUpperCase()}`}
                        </span>
                        <span>• {formatDate(d.delivery_date || d.created_at)}</span>
                      </div>
                    </div>
                    <div className="text-right flex-shrink-0">
                      <div className="text-base font-bold text-surface-900 dark:text-surface-100 tabular-nums">{formatCurrency(delAmount)}</div>
                      <div className="mt-0.5"><StatusBadge status={d.status} /></div>
                    </div>
                  </div>

                  <div className="flex items-center gap-1.5 flex-wrap">
                    {effectiveMode === 'cash' ? (
                      <span className="text-[11px] font-semibold px-2 py-0.5 rounded bg-emerald-100 dark:bg-emerald-950/60 text-emerald-700 dark:text-emerald-300">Cash</span>
                    ) : effectiveMode === 'upi' ? (
                      <span className="text-[11px] font-semibold px-2 py-0.5 rounded bg-indigo-100 dark:bg-indigo-950/60 text-indigo-700 dark:text-indigo-300">UPI {upiRef ? `(${upiRef.slice(0, 10)})` : ''}</span>
                    ) : effectiveMode === 'cheque' ? (
                      <span className="text-[11px] font-semibold px-2 py-0.5 rounded bg-blue-100 dark:bg-blue-950/60 text-blue-700 dark:text-blue-300">Cheque {chequeNo ? `#${chequeNo}` : ''}</span>
                    ) : effectiveMode === 'credit' ? (
                      <span className="text-[11px] font-semibold px-2 py-0.5 rounded bg-amber-100 dark:bg-amber-950/60 text-amber-700 dark:text-amber-300">Credit / Udhari</span>
                    ) : effectiveMode === 'split' ? (
                      <span className="text-[11px] font-semibold px-2 py-0.5 rounded bg-purple-100 dark:bg-purple-950/60 text-purple-700 dark:text-purple-300">Split</span>
                    ) : (
                      <span className="text-[11px] text-surface-400">Mode: Pending</span>
                    )}
                    {isPaid && (
                      <span className="text-[10px] bg-emerald-50 dark:bg-emerald-950/40 text-emerald-700 dark:text-emerald-400 font-semibold px-1.5 py-0.5 rounded">
                        Paid ({formatCurrency(realizedPaid)})
                      </span>
                    )}
                    {pendingVerificationPaid > 0 && (
                      <span className="text-[10px] bg-amber-50 dark:bg-amber-950/40 text-amber-700 dark:text-amber-300 font-semibold px-1.5 py-0.5 rounded">
                        Pending Settlement ({formatCurrency(pendingVerificationPaid)})
                      </span>
                    )}
                    {isDelivered && remainingBalance > 0 && !isPaid && (
                      <span className="text-[10px] bg-surface-100 dark:bg-surface-700 text-surface-600 dark:text-surface-300 font-medium px-1.5 py-0.5 rounded">
                        Unpaid: {formatCurrency(remainingBalance)}
                      </span>
                    )}
                  </div>

                  <div>
                    <label className="block text-[10px] font-semibold uppercase tracking-wider text-surface-400 mb-1">Assigned Worker</label>
                    <select
                      value={d.worker_id || ''}
                      disabled={!canComplete}
                      onChange={(e) => workerMut.mutate({ id: d.id, workerId: e.target.value || null })}
                      className="w-full h-9 text-xs border border-surface-200 dark:border-surface-600 rounded-lg px-2.5 bg-surface-50 dark:bg-surface-700 text-surface-800 dark:text-surface-200 focus:outline-none focus:ring-1 focus:ring-primary-500 cursor-pointer disabled:opacity-60"
                    >
                      <option value="">Unassigned</option>
                      {workers.filter(w => w.status === 'active').map(w => (
                        <option key={w.id} value={w.id}>{w.name}</option>
                      ))}
                    </select>
                  </div>

                  <div className="flex flex-wrap items-center gap-1.5 pt-2 border-t border-surface-100 dark:border-surface-700">
                    {d.status === 'pending' && (
                      <Button size="sm" variant="outline" icon={<Truck className="h-3.5 w-3.5" />} onClick={() => statusMut.mutate({ id: d.id, status: 'out_for_delivery' })}>
                        Dispatch
                      </Button>
                    )}
                    {canComplete && (
                      <Button size="sm" variant="primary" icon={<CheckCircle2 className="h-3.5 w-3.5" />} onClick={() => setCompletingDelivery(d)}>
                        Complete Delivery
                      </Button>
                    )}
                    {isDelivered && remainingBalance > 0 && !d.is_explicit_credit && (
                      <Button size="sm" variant="outline" icon={<Clock className="h-3.5 w-3.5 text-amber-600" />} loading={creditMut.isPending} onClick={() => creditMut.mutate(d)}>
                        Mark Credit
                      </Button>
                    )}
                    {isDelivered && (
                      <Button size="sm" variant="secondary" icon={<DollarSign className="h-3.5 w-3.5 text-emerald-600" />} onClick={() => navigate(`/admin/payments?delivery_id=${d.id}&party_id=${d.party_id}&amount=${remainingBalance > 0 ? remainingBalance : delAmount}`)}>
                        {remainingBalance > 0 ? 'Collect Payment' : 'Payments'}
                      </Button>
                    )}
                    {!canComplete && (
                      <Button size="sm" variant="outline" icon={<RotateCcw className="h-3.5 w-3.5 text-rose-600" />} onClick={() => { setResetReason(''); setResettingDelivery(d); }}>
                        Reset Delivery
                      </Button>
                    )}
                    {canComplete && (
                      <Button size="sm" variant="danger" icon={<Trash2 className="h-3.5 w-3.5" />} onClick={() => { if (window.confirm('Remove this pending delivery from route?')) deleteMut.mutate(d.id); }}>
                        Remove
                      </Button>
                    )}
                  </div>
                </div>
              );
            })}
          </div>

          {/* Desktop / Tablet Table */}
          <div className="hidden md:block bg-white dark:bg-surface-800 border border-surface-200 dark:border-surface-700 rounded-xl overflow-x-auto">
            <table className="dt-table">
            <thead>
              <tr>
                <th>Customer / Party</th>
                <th>Invoice / Picklist Ref</th>
                <th>Assigned Worker</th>
                <th>Delivery Date</th>
                <th>Bill Amount</th>
                <th>Payment Mode</th>
                <th>Status</th>
                <th className="text-right">Actions</th>
              </tr>
            </thead>
            <tbody>
              {filtered.map((d) => {
                const activePayments = (d.payments || []).filter(
                  (p) =>
                    !['reversed', 'bounced', 'cancelled', 'rejected'].includes(p.status) &&
                    p.verification_status !== 'rejected' &&
                    p.payment_mode !== 'credit'
                );
                const realizedPaid = activePayments
                  .filter(
                    (p) =>
                      (p.payment_mode === 'cash' && ['collected', 'cleared'].includes(p.status)) ||
                      (p.payment_mode === 'cheque' && p.status === 'cleared') ||
                      (p.payment_mode === 'upi' && p.verification_status === 'verified' && ['collected', 'cleared'].includes(p.status))
                  )
                  .reduce((acc, p) => acc + Number(p.amount || 0), 0);
                const pendingVerificationPaid = activePayments
                  .filter(
                    (p) =>
                      (p.payment_mode === 'upi' && p.verification_status === 'pending_verification') ||
                      (p.payment_mode === 'cheque' && p.status === 'pending')
                  )
                  .reduce((acc, p) => acc + Number(p.amount || 0), 0);
                const totalCovered = realizedPaid + pendingVerificationPaid;

                const isDelivered = d.status === 'delivered' || d.status === 'partial';
                const delAmount = isDelivered
                  ? Number(d.delivered_amount ?? d.total_amount ?? d.invoice?.net_amount ?? 0)
                  : Number(d.total_amount ?? d.invoice?.net_amount ?? 0);
                const remainingBalance = Math.max(0, delAmount - totalCovered);
                const isPaid = isDelivered && realizedPaid >= delAmount && delAmount > 0;
                const firstRealPay = activePayments[0];
                const effectiveMode =
                  (d.is_explicit_credit || d.payment_mode === 'credit') && remainingBalance > 0.01
                    ? 'credit'
                    : firstRealPay?.payment_mode || (isPaid ? 'cash' : d.payment_mode) || null;
                const chequeNo = firstRealPay?.cheque_number || null;
                const upiRef = firstRealPay?.reference_number || null;
                const canComplete = d.status === 'pending' || d.status === 'out_for_delivery';

                return (
                  <tr key={d.id}>
                    <td>
                      <div className="font-medium text-surface-900 dark:text-surface-100">{d.party ? d.party.name : 'Unknown Party'}</div>
                      <div className="font-mono text-xs text-surface-400">{d.party?.code}</div>
                    </td>
                    <td>
                      {d.invoice?.invoice_number ? (
                        <span className="font-mono text-xs font-bold text-surface-900 dark:text-surface-100">{d.invoice.invoice_number}</span>
                      ) : d.picklist?.picklist_number ? (
                        <span className="font-mono text-xs text-blue-600 dark:text-blue-400 font-semibold">{d.picklist.picklist_number}</span>
                      ) : (
                        <span className="font-mono text-xs text-surface-500">INV-{d.id.slice(0, 8).toUpperCase()}</span>
                      )}
                    </td>
                    <td>
                      <select
                        value={d.worker_id || ''}
                        disabled={!canComplete}
                        onChange={(e) => workerMut.mutate({ id: d.id, workerId: e.target.value || null })}
                        className="text-xs border border-surface-200 dark:border-surface-600 rounded px-2 py-1 bg-surface-50 dark:bg-surface-700 text-surface-800 dark:text-surface-200 focus:outline-none focus:ring-1 focus:ring-primary-500 cursor-pointer disabled:opacity-60"
                      >
                        <option value="">Unassigned</option>
                        {workers.filter(w => w.status === 'active').map(w => (
                          <option key={w.id} value={w.id}>{w.name}</option>
                        ))}
                      </select>
                    </td>
                    <td className="text-xs text-surface-600 dark:text-surface-400">{formatDate(d.delivery_date || d.created_at)}</td>
                    <td className="font-semibold text-surface-900 dark:text-surface-100">{formatCurrency(delAmount)}</td>
                    <td>
                      {effectiveMode === 'cash' ? (
                        <span className="text-xs font-semibold px-2 py-0.5 rounded bg-emerald-100 dark:bg-emerald-950/60 text-emerald-700 dark:text-emerald-300">
                          Cash
                        </span>
                      ) : effectiveMode === 'upi' ? (
                        <span className="text-xs font-semibold px-2 py-0.5 rounded bg-indigo-100 dark:bg-indigo-950/60 text-indigo-700 dark:text-indigo-300">
                          UPI {upiRef ? `(${upiRef.slice(0, 10)})` : ''}
                        </span>
                      ) : effectiveMode === 'cheque' ? (
                        <span className="text-xs font-semibold px-2 py-0.5 rounded bg-blue-100 dark:bg-blue-950/60 text-blue-700 dark:text-blue-300">
                          Cheque {chequeNo ? `#${chequeNo}` : ''}
                        </span>
                      ) : effectiveMode === 'credit' ? (
                        <span className="text-xs font-semibold px-2 py-0.5 rounded bg-amber-100 dark:bg-amber-950/60 text-amber-700 dark:text-amber-300">
                          Credit / Udhari
                        </span>
                      ) : effectiveMode === 'split' ? (
                        <span className="text-xs font-semibold px-2 py-0.5 rounded bg-purple-100 dark:bg-purple-950/60 text-purple-700 dark:text-purple-300">
                          Split
                        </span>
                      ) : (
                        <span className="text-xs text-surface-400">Pending</span>
                      )}
                    </td>
                    <td>
                      <div className="flex flex-col gap-1">
                        <StatusBadge status={d.status} />
                        {isPaid && (
                          <span className="text-[10px] bg-emerald-50 dark:bg-emerald-950/40 text-emerald-700 dark:text-emerald-400 font-semibold px-1.5 py-0.5 rounded w-fit">
                            Paid ({formatCurrency(realizedPaid)})
                          </span>
                        )}
                        {pendingVerificationPaid > 0 && (
                          <span className="text-[10px] bg-amber-50 dark:bg-amber-950/40 text-amber-700 dark:text-amber-300 font-semibold px-1.5 py-0.5 rounded w-fit">
                            Pending Settlement ({formatCurrency(pendingVerificationPaid)})
                          </span>
                        )}
                        {isDelivered && remainingBalance > 0 && !isPaid && (
                          <span className="text-[10px] bg-surface-100 dark:bg-surface-700 text-surface-600 dark:text-surface-300 font-medium px-1.5 py-0.5 rounded w-fit">
                            Unpaid: {formatCurrency(remainingBalance)}
                          </span>
                        )}
                      </div>
                    </td>
                    <td className="text-right">
                      <div className="flex items-center justify-end gap-1 flex-wrap">
                        {d.status === 'pending' && (
                          <Button
                            size="sm"
                            variant="outline"
                            icon={<Truck className="h-3.5 w-3.5" />}
                            onClick={() => statusMut.mutate({ id: d.id, status: 'out_for_delivery' })}
                          >
                            Dispatch
                          </Button>
                        )}
                        {canComplete && (
                          <Button
                            size="sm"
                            variant="primary"
                            icon={<CheckCircle2 className="h-3.5 w-3.5" />}
                            onClick={() => setCompletingDelivery(d)}
                          >
                            Complete Delivery
                          </Button>
                        )}
                        {isDelivered && remainingBalance > 0 && !d.is_explicit_credit && (
                          <Button
                            size="sm"
                            variant="outline"
                            icon={<Clock className="h-3.5 w-3.5 text-amber-600" />}
                            loading={creditMut.isPending}
                            onClick={() => creditMut.mutate(d)}
                          >
                            Mark Credit
                          </Button>
                        )}
                        {isDelivered && (
                          <Button
                            size="sm"
                            variant="secondary"
                            icon={<DollarSign className="h-3.5 w-3.5 text-emerald-600" />}
                            onClick={() =>
                              navigate(`/admin/payments?delivery_id=${d.id}&party_id=${d.party_id}&amount=${remainingBalance > 0 ? remainingBalance : delAmount}`)
                            }
                          >
                            {remainingBalance > 0 ? 'Collect Payment' : 'Payments'}
                          </Button>
                        )}
                        {!canComplete && (
                          <Button
                            size="sm"
                            variant="outline"
                            icon={<RotateCcw className="h-3.5 w-3.5 text-rose-600" />}
                            onClick={() => {
                              setResetReason('');
                              setResettingDelivery(d);
                            }}
                          >
                            Reset Delivery
                          </Button>
                        )}
                        {canComplete && (
                          <button
                            onClick={() => {
                              if (window.confirm('Remove this pending delivery from route?')) deleteMut.mutate(d.id);
                            }}
                            className="p-1 rounded text-surface-400 hover:text-red-500 hover:bg-surface-100 dark:hover:bg-surface-700 transition-colors ml-1"
                            title="Remove Pending Delivery"
                          >
                            <Trash2 className="h-4 w-4" />
                          </button>
                        )}
                      </div>
                    </td>
                  </tr>
                );
              })}
            </tbody>
          </table>
        </div>
        </>
      )}

      {completingDelivery && (
        <AdminCompleteDeliveryModal
          delivery={completingDelivery}
          onClose={() => setCompletingDelivery(null)}
        />
      )}

      {/* Reset Party Delivery Modal */}
      <Modal
        open={!!resettingDelivery}
        onClose={() => {
          setResettingDelivery(null);
          setResetReason('');
        }}
        title="Reset Party Delivery"
        footer={
          <>
            <Button
              variant="secondary"
              onClick={() => {
                setResettingDelivery(null);
                setResetReason('');
              }}
            >
              Cancel
            </Button>
            <Button
              variant="danger"
              loading={resetMut.isPending}
              disabled={
                resetPreviewLoading ||
                !resetPreview?.can_reset ||
                resetReason.trim().length < 3
              }
              onClick={() =>
                resettingDelivery &&
                resetMut.mutate({ id: resettingDelivery.id, reason: resetReason.trim() })
              }
            >
              Confirm Reset Delivery
            </Button>
          </>
        }
      >
        {resettingDelivery && (
          <div className="space-y-3 text-xs">
            <div className="p-3 rounded-lg bg-surface-50 dark:bg-surface-900 border border-surface-200 dark:border-surface-700 space-y-1">
              <div className="font-bold text-surface-900 dark:text-white">
                {resetPreview?.party_name || resettingDelivery.party?.name}
              </div>
              <div className="text-surface-500 font-mono">
                Invoice: {resetPreview?.invoice_number || resettingDelivery.invoice?.invoice_number || '—'} • Picklist: {resetPreview?.picklist_number || '—'}
              </div>
            </div>

            {resetPreviewLoading ? (
              <p className="text-surface-500">Loading affected records...</p>
            ) : (
              <>
                {!resetPreview?.can_reset && resetPreview?.block_reason && (
                  <div className="p-3 rounded-lg bg-danger-50 dark:bg-danger-950/30 border border-danger-200 dark:border-danger-800 text-danger-700 dark:text-danger-300 flex items-start gap-2 font-medium">
                    <AlertCircle className="h-4 w-4 shrink-0 mt-0.5" />
                    <span>{resetPreview.block_reason}</span>
                  </div>
                )}
                <div className="grid grid-cols-2 gap-2 text-[11px] bg-surface-50 dark:bg-surface-900 p-2.5 rounded-lg border border-surface-200 dark:border-surface-700">
                  <div>Payments to reverse: <strong>{resetPreview?.active_payments_count ?? 0}</strong> ({formatCurrency(resetPreview?.active_payments_amount ?? 0)})</div>
                  <div>Stock movements: <strong>{resetPreview?.inventory_movements_count ?? 0}</strong></div>
                  <div>Sale ledger offset: <strong>{formatCurrency(resetPreview?.sale_ledger_amount ?? 0)}</strong></div>
                  <div>SAP Invoice: <strong>Preserved</strong></div>
                </div>
              </>
            )}

            <div className="space-y-1">
              <label className="block font-semibold text-surface-800 dark:text-surface-200">
                Correction reason <span className="text-danger-600">*</span>
              </label>
              <Input
                value={resetReason}
                onChange={(e) => setResetReason(e.target.value)}
                placeholder="e.g. Wrong quantities or payment recorded for this party"
              />
            </div>
          </div>
        )}
      </Modal>
    </div>
  );
}
