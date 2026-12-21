import { useState } from 'react';
import { useNavigate } from 'react-router-dom';
import { useQuery, useMutation, useQueryClient } from '@tanstack/react-query';
import { toast } from 'sonner';
import { ClipboardList, Search, FileUp, Eye, Trash2, CheckCircle2, AlertCircle, RotateCcw, DollarSign } from 'lucide-react';
import { PageHeader, Button, Input, Modal, StatusBadge, EmptyState, LoadingState, ErrorState, Select } from '@/shared/ui';
import { getPicklists, getSafePicklistDeletePreview, safeDeleteOrResetPicklist, getPicklistResetPreview, resetRoutePaymentsAdmin, resetEntireRouteAdmin, updatePicklistStatus, assignPicklistWorker } from '../services/picklistService';
import { useAuth } from '@/app/AuthProvider';
import { getWorkers } from '@/features/workers/services/workerService';
import { formatCurrency, formatDate } from '@/shared/utils/format';
import { QK } from '@/lib/queryKeys';
import type { Picklist } from '@/lib/database.types';

export function PicklistsPage() {
  const navigate = useNavigate();
  const qc = useQueryClient();
  const { issueSafeDeleteReauthToken } = useAuth();
  const [search, setSearch] = useState('');
  const [statusFilter, setStatusFilter] = useState('all');
  const [deletingPicklist, setDeletingPicklist] = useState<Picklist | null>(null);
  const [deleteReason, setDeleteReason] = useState('');
  const [deleteConfirmNumber, setDeleteConfirmNumber] = useState('');
  const [deletePin, setDeletePin] = useState('');
  const [deleteAckChecked, setDeleteAckChecked] = useState(false);
  const [deleteIdemKey, setDeleteIdemKey] = useState('');
  const [deleteError, setDeleteError] = useState<string | null>(null);
  const [verifyingPin, setVerifyingPin] = useState(false);
  const [resettingSession, setResettingSession] = useState<{
    picklist: Picklist;
    mode: 'payments_only' | 'entire_route';
  } | null>(null);
  const [resetReason, setResetReason] = useState('');

  const { data: picklists = [], isLoading, error } = useQuery({
    queryKey: ['picklists'],
    queryFn: getPicklists,
  });

  const { data: workers = [] } = useQuery({ queryKey: ['workers'], queryFn: getWorkers });

  const { data: deletePreview, isLoading: previewLoading, error: previewError } = useQuery({
    queryKey: ['safe-picklist-delete-preview', deletingPicklist?.id],
    queryFn: () => (deletingPicklist ? getSafePicklistDeletePreview(deletingPicklist.id) : null),
    enabled: !!deletingPicklist,
  });

  const { data: resetPreview, isLoading: resetPreviewLoading } = useQuery({
    queryKey: ['picklist-reset-preview', resettingSession?.picklist.id, resettingSession?.mode],
    queryFn: () =>
      resettingSession
        ? getPicklistResetPreview(resettingSession.picklist.id, resettingSession.mode)
        : null,
    enabled: !!resettingSession,
  });

  const resetMut = useMutation({
    mutationFn: ({ id, mode, reason }: { id: string; mode: 'payments_only' | 'entire_route'; reason: string }) =>
      mode === 'payments_only' ? resetRoutePaymentsAdmin(id, reason) : resetEntireRouteAdmin(id, reason),
    onSuccess: (res) => {
      qc.invalidateQueries({ queryKey: QK.picklists });
      qc.invalidateQueries({ queryKey: QK.deliveries });
      qc.invalidateQueries({ queryKey: QK.payments });
      qc.invalidateQueries({ queryKey: QK.routes });
      qc.invalidateQueries({ queryKey: QK.parties });
      qc.invalidateQueries({ queryKey: QK.routeProfitability });
      qc.invalidateQueries({ queryKey: QK.dashboardStats });
      qc.invalidateQueries({ queryKey: QK.workerTodayRouteAny });
      qc.invalidateQueries({ queryKey: ['worker-route-deliveries'] });
      qc.invalidateQueries({ queryKey: ['worker-payments'] });
      qc.invalidateQueries({ queryKey: QK.workerHistoryAny });
      qc.invalidateQueries({ queryKey: QK.masterOperations });
      qc.invalidateQueries({ queryKey: QK.masterAllWorkers });
      toast.success(res?.message || 'Route reset completed');
      setResettingSession(null);
      setResetReason('');
    },
    onError: (e: Error) => toast.error(e.message),
  });

  const deleteMut = useMutation({
    mutationFn: async ({ id, confirmNumber, reason, pin, idemKey }: {
      id: string;
      confirmNumber: string;
      reason: string;
      pin: string;
      idemKey: string;
    }) => {
      setDeleteError(null);
      setVerifyingPin(true);
      let reauthToken = '';
      try {
        const authCheck = await issueSafeDeleteReauthToken(id, pin);
        if (!authCheck.token) {
          throw new Error(authCheck.error || 'Admin/Master PIN verification failed.');
        }
        reauthToken = authCheck.token;
      } finally {
        setVerifyingPin(false);
      }
      return safeDeleteOrResetPicklist({
        picklistId: id,
        confirmPicklistNumber: confirmNumber,
        reason,
        reauthToken,
        idempotencyKey: idemKey,
        expectedMode: deletePreview?.mode === 'simple_delete' || deletePreview?.mode === 'reset_and_remove'
          ? deletePreview.mode
          : undefined,
        expectedActivePaymentsAmount: deletePreview?.active_payments_amount,
      });
    },
    onSuccess: (res) => {
      qc.invalidateQueries({ queryKey: QK.picklists });
      qc.invalidateQueries({ queryKey: QK.deliveries });
      qc.invalidateQueries({ queryKey: QK.payments });
      qc.invalidateQueries({ queryKey: QK.routes });
      qc.invalidateQueries({ queryKey: QK.parties });
      qc.invalidateQueries({ queryKey: QK.routeProfitability });
      qc.invalidateQueries({ queryKey: QK.dashboardStats });
      qc.invalidateQueries({ queryKey: QK.workerTodayRouteAny });
      qc.invalidateQueries({ queryKey: ['worker-route-deliveries'] });
      qc.invalidateQueries({ queryKey: ['worker-payments'] });
      qc.invalidateQueries({ queryKey: QK.workerHistoryAny });
      qc.invalidateQueries({ queryKey: QK.masterOperations });
      qc.invalidateQueries({ queryKey: QK.masterAllWorkers });
      toast.success(res.message || 'Picklist session removed cleanly');
      setDeletingPicklist(null);
      setDeleteReason('');
      setDeleteConfirmNumber('');
      setDeletePin('');
      setDeleteAckChecked(false);
      setDeleteError(null);
    },
    onError: (e: Error) => {
      setDeleteError(e.message);
      toast.error(e.message);
    },
  });

  function openSafeDeleteModal(pl: Picklist) {
    setDeletingPicklist(pl);
    setDeleteReason('');
    setDeleteConfirmNumber('');
    setDeletePin('');
    setDeleteAckChecked(false);
    setDeleteError(null);
    setDeleteIdemKey(`safe-del-${pl.id}-${Date.now()}`);
  }

  const statusMut = useMutation({
    mutationFn: ({ id, status }: { id: string; status: Picklist['status'] }) => updatePicklistStatus(id, status),
    onSuccess: () => {
      qc.invalidateQueries({ queryKey: ['picklists'] });
      qc.invalidateQueries({ queryKey: ['dashboard-stats'] });
      toast.success('Status updated');
    },
    onError: (e: Error) => toast.error(e.message),
  });

  const assignMut = useMutation({
    mutationFn: ({ id, workerId }: { id: string; workerId: string | null }) => assignPicklistWorker(id, workerId),
    onSuccess: () => {
      qc.invalidateQueries({ queryKey: ['picklists'] });
      qc.invalidateQueries({ queryKey: ['deliveries'] });
      qc.invalidateQueries({ queryKey: ['worker-today-route'] });
      toast.success('Worker assigned to picklist');
    },
    onError: (e: Error) => toast.error(e.message),
  });

  const filtered = picklists.filter((pl) => {
    const matchSearch = pl.picklist_number.toLowerCase().includes(search.toLowerCase()) ||
      (pl.route?.name ?? '').toLowerCase().includes(search.toLowerCase()) ||
      (pl.worker?.name ?? '').toLowerCase().includes(search.toLowerCase());
    const matchStatus = statusFilter === 'all' || pl.status === statusFilter;
    return matchSearch && matchStatus;
  });

  if (isLoading) return <LoadingState />;
  if (error) return <ErrorState message={(error as Error).message} />;


  return (
    <div>
      <PageHeader
        title="Picklists"
        description="View and manage SAP picklists, assigned workload, and items"
        actions={
          <Button icon={<FileUp className="h-4 w-4" />} onClick={() => navigate('/admin/import')}>
            Import SAP Picklist
          </Button>
        }
      />

      <div className="flex flex-col sm:flex-row gap-3 mb-4">
        <div className="relative w-full sm:max-w-xs flex-1">
          <Search className="absolute left-3 top-1/2 -translate-y-1/2 h-4 w-4 text-surface-400" />
          <input
            type="text"
            placeholder="Search picklist # or route…"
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
              { value: 'draft', label: 'Draft' },
              { value: 'confirmed', label: 'Confirmed' },
              { value: 'in_progress', label: 'In Progress' },
              { value: 'completed', label: 'Completed' },
            ]}
          />
        </div>
      </div>

      {filtered.length === 0 ? (
        <EmptyState
          icon={<ClipboardList className="h-10 w-10" />}
          title="No picklists found"
          description={search ? 'Try a different search term' : 'Import an SAP Picklist PDF to generate structured picklist records'}
          action={!search ? <Button size="sm" onClick={() => navigate('/admin/import')}>Import SAP PDF</Button> : undefined}
        />
      ) : (
        <>
          {/* Mobile Cards */}
          <div className="md:hidden space-y-3">
            {filtered.map((pl) => (
              <div key={pl.id} className="bg-white dark:bg-surface-800 border border-surface-200 dark:border-surface-700 rounded-xl p-3.5 space-y-2.5 shadow-2xs">
                <div className="flex items-start justify-between gap-2">
                  <div className="min-w-0">
                    <div className="flex items-center gap-2 flex-wrap">
                      <span className="font-mono text-xs bg-surface-100 dark:bg-surface-700 text-surface-900 dark:text-surface-100 px-2 py-0.5 rounded font-bold">
                        {pl.picklist_number}
                      </span>
                      <StatusBadge status={pl.status} />
                    </div>
                    <div className="text-xs font-medium text-surface-700 dark:text-surface-300 mt-1">
                      {pl.route ? `${pl.route.name} (${pl.route.code})` : 'No route'} • {formatDate(pl.date)}
                    </div>
                  </div>
                  <div className="text-right flex-shrink-0">
                    <div className="text-sm font-bold text-primary-700 dark:text-primary-400 tabular-nums">{formatCurrency(pl.total_amount)}</div>
                    <div className="text-[10px] text-surface-500">{pl.total_items} SKUs</div>
                  </div>
                </div>

                <div>
                  <label className="block text-[10px] font-semibold uppercase tracking-wider text-surface-400 mb-1">Assigned Worker</label>
                  <select
                    value={pl.worker_id || ''}
                    onChange={(e) => assignMut.mutate({ id: pl.id, workerId: e.target.value || null })}
                    className="w-full h-9 text-xs bg-surface-50 dark:bg-surface-700 border border-surface-200 dark:border-surface-600 text-surface-900 dark:text-surface-100 rounded-lg px-2.5 outline-none font-medium cursor-pointer"
                  >
                    <option value="">-- Unassigned --</option>
                    {workers.map((w) => (
                      <option key={w.id} value={w.id}>{w.name}</option>
                    ))}
                  </select>
                </div>

                <div className="flex flex-wrap items-center gap-1.5 pt-2 border-t border-surface-100 dark:border-surface-700">
                  <Button size="sm" variant="outline" icon={<Eye className="h-3.5 w-3.5" />} onClick={() => navigate(`/admin/picklists/${pl.id}`)}>
                    Details
                  </Button>
                  {pl.status !== 'completed' && (
                    <Button size="sm" variant="secondary" icon={<CheckCircle2 className="h-3.5 w-3.5 text-emerald-600" />} onClick={() => statusMut.mutate({ id: pl.id, status: 'completed' })}>
                      Complete
                    </Button>
                  )}
                  <Button
                    size="sm"
                    variant="outline"
                    icon={<DollarSign className="h-3.5 w-3.5 text-amber-600" />}
                    onClick={() => { setResetReason(''); setResettingSession({ picklist: pl, mode: 'payments_only' }); }}
                  >
                    Reset Pay
                  </Button>
                  <Button
                    size="sm"
                    variant="outline"
                    icon={<RotateCcw className="h-3.5 w-3.5 text-rose-600" />}
                    onClick={() => { setResetReason(''); setResettingSession({ picklist: pl, mode: 'entire_route' }); }}
                  >
                    Reset Route
                  </Button>
                  <Button
                    size="sm"
                    variant="danger"
                    icon={<Trash2 className="h-3.5 w-3.5" />}
                    onClick={() => openSafeDeleteModal(pl)}
                  >
                    Delete
                  </Button>
                </div>
              </div>
            ))}
          </div>

          {/* Desktop / Tablet Table */}
          <div className="hidden md:block bg-white dark:bg-surface-800 border border-surface-200 dark:border-surface-700 rounded-xl overflow-x-auto">
            <table className="dt-table">
            <thead>
              <tr>
                <th>Picklist #</th>
                <th>Date</th>
                <th>Route</th>
                <th>Assigned Worker</th>
                <th>Items Count</th>
                <th>Total Value</th>
                <th>Status</th>
                <th className="w-24" />
              </tr>
            </thead>
            <tbody>
              {filtered.map((pl) => (
                <tr key={pl.id}>
                  <td>
                    <span className="font-mono text-xs bg-surface-100 dark:bg-surface-700 text-surface-900 dark:text-surface-100 px-2 py-0.5 rounded font-bold">
                      {pl.picklist_number}
                    </span>
                  </td>
                  <td className="text-xs text-surface-600 dark:text-surface-400">{formatDate(pl.date)}</td>
                  <td>
                    {pl.route ? (
                      <span className="text-xs font-medium text-surface-700 dark:text-surface-300">{pl.route.name} ({pl.route.code})</span>
                    ) : (
                      <span className="text-xs text-surface-400">—</span>
                    )}
                  </td>
                  <td>
                    <select
                      value={pl.worker_id || ''}
                      onChange={(e) => assignMut.mutate({ id: pl.id, workerId: e.target.value || null })}
                      className="text-xs bg-surface-50 dark:bg-surface-700 border border-surface-200 dark:border-surface-600 text-surface-900 dark:text-surface-100 rounded px-2 py-1 outline-none font-medium cursor-pointer"
                    >
                      <option value="">-- Unassigned --</option>
                      {workers.map((w) => (
                        <option key={w.id} value={w.id}>{w.name}</option>
                      ))}
                    </select>
                  </td>
                  <td className="text-xs font-medium text-surface-800 dark:text-surface-200">{pl.total_items} SKUs</td>
                  <td className="font-semibold text-primary-700 dark:text-primary-400">{formatCurrency(pl.total_amount)}</td>
                  <td><StatusBadge status={pl.status} /></td>
                  <td>
                    <div className="flex items-center gap-1">
                      <button
                        onClick={() => navigate(`/admin/picklists/${pl.id}`)}
                        className="p-1 rounded hover:bg-surface-100 dark:hover:bg-surface-700 text-surface-500 dark:text-surface-400 hover:text-surface-800 dark:hover:text-surface-100"
                        title="View Details"
                      >
                        <Eye className="h-4 w-4" />
                      </button>
                      {pl.status !== 'completed' && (
                        <button
                          onClick={() => statusMut.mutate({ id: pl.id, status: 'completed' })}
                          className="p-1 rounded hover:bg-emerald-50 dark:hover:bg-emerald-950/40 text-surface-400 hover:text-emerald-600 dark:hover:text-emerald-400"
                          title="Mark Complete"
                        >
                          <CheckCircle2 className="h-4 w-4" />
                        </button>
                      )}
                      <button
                        onClick={() => {
                          setResetReason('');
                          setResettingSession({ picklist: pl, mode: 'payments_only' });
                        }}
                        className="p-1 rounded hover:bg-amber-50 dark:hover:bg-amber-950/40 text-surface-400 hover:text-amber-600 dark:hover:text-amber-400"
                        title="Reset Route Payments Only"
                      >
                        <DollarSign className="h-4 w-4" />
                      </button>
                      <button
                        onClick={() => {
                          setResetReason('');
                          setResettingSession({ picklist: pl, mode: 'entire_route' });
                        }}
                        className="p-1 rounded hover:bg-rose-50 dark:hover:bg-rose-950/40 text-surface-400 hover:text-rose-600 dark:hover:text-rose-400"
                        title="Reset Entire Route (Reopen Session)"
                      >
                        <RotateCcw className="h-4 w-4" />
                      </button>
                      <button
                        onClick={() => openSafeDeleteModal(pl)}
                        className="p-1 rounded hover:bg-danger-50 dark:hover:bg-danger-950/40 text-surface-400 hover:text-danger-600 dark:hover:text-danger-500"
                        title="Delete Picklist Session"
                      >
                        <Trash2 className="h-4 w-4" />
                      </button>
                    </div>
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
        </>
      )}

      {/* Smart Safe Picklist Delete / Reset & Remove Modal */}
      <Modal
        open={!!deletingPicklist}
        onClose={() => {
          if (deleteMut.isPending || verifyingPin) return;
          setDeletingPicklist(null);
          setDeleteReason('');
          setDeleteConfirmNumber('');
          setDeletePin('');
          setDeleteAckChecked(false);
          setDeleteError(null);
        }}
        title={
          deletePreview?.mode === 'reset_and_remove'
            ? `Reset & Remove Picklist #${deletingPicklist?.picklist_number ?? ''}`
            : `Safe Delete Picklist #${deletingPicklist?.picklist_number ?? ''}`
        }
        footer={
          <>
            <Button
              variant="secondary"
              disabled={deleteMut.isPending || verifyingPin}
              onClick={() => {
                setDeletingPicklist(null);
                setDeleteReason('');
                setDeleteConfirmNumber('');
                setDeletePin('');
                setDeleteAckChecked(false);
                setDeleteError(null);
              }}
            >
              Cancel
            </Button>
            <Button
              variant="danger"
              loading={deleteMut.isPending || verifyingPin}
              disabled={
                previewLoading ||
                !deletePreview?.can_proceed ||
                !deleteAckChecked ||
                deleteReason.trim().length < 3 ||
                deleteConfirmNumber.trim() !== (deletingPicklist?.picklist_number ?? '') ||
                deletePin.trim().length < 4 ||
                deleteMut.isPending ||
                verifyingPin
              }
              onClick={() => {
                if (!deletingPicklist) return;
                deleteMut.mutate({
                  id: deletingPicklist.id,
                  confirmNumber: deleteConfirmNumber.trim(),
                  reason: deleteReason.trim(),
                  pin: deletePin.trim(),
                  idemKey: deleteIdemKey,
                });
              }}
            >
              {deletePreview?.mode === 'reset_and_remove'
                ? 'Confirm Reset & Remove'
                : 'Confirm Simple Delete'}
            </Button>
          </>
        }
      >
        {deletingPicklist && (
          <div className="space-y-3.5 text-xs">
            {/* Header Summary */}
            <div className="p-3 rounded-xl bg-surface-50 dark:bg-surface-900/50 border border-surface-200 dark:border-surface-700 space-y-1.5">
              <div className="flex items-center justify-between flex-wrap gap-2">
                <span className="font-bold text-sm text-surface-900 dark:text-white">
                  #{deletePreview?.picklist_number || deletingPicklist.picklist_number}
                </span>
                {deletePreview && (
                  <span
                    className={`px-2 py-0.5 rounded text-[10px] font-bold uppercase ${
                      deletePreview.mode === 'simple_delete'
                        ? 'bg-emerald-100 text-emerald-800'
                        : deletePreview.mode === 'reset_and_remove'
                          ? 'bg-amber-100 text-amber-800'
                          : 'bg-danger-100 text-danger-800'
                    }`}
                  >
                    {deletePreview.mode === 'simple_delete'
                      ? 'Simple Delete'
                      : deletePreview.mode === 'reset_and_remove'
                        ? 'Reset & Remove'
                        : 'Blocked'}
                  </span>
                )}
              </div>
              <div className="grid grid-cols-2 gap-x-3 gap-y-1 text-[11px] text-surface-600 dark:text-surface-400">
                <div>Route: <span className="font-semibold text-surface-900 dark:text-surface-100">{deletePreview?.route_name || deletingPicklist.route?.name || '—'}</span></div>
                <div>Worker: <span className="font-semibold text-surface-900 dark:text-surface-100">{deletePreview?.worker_name || deletingPicklist.worker?.name || '—'}</span></div>
                <div>Date: <span className="font-semibold text-surface-900 dark:text-surface-100">{formatDate(deletePreview?.date || deletingPicklist.date)}</span></div>
                <div>Total Billing: <span className="font-semibold text-surface-900 dark:text-surface-100">{formatCurrency(deletePreview?.total_amount ?? deletingPicklist.total_amount ?? 0)}</span></div>
              </div>
            </div>

            {previewError && (
              <div className="p-3 rounded-xl bg-danger-50 border border-danger-200 text-danger-800">
                {(previewError as Error).message}
              </div>
            )}

            {deletePreview?.block_reason && (
              <div className="p-3 rounded-xl bg-danger-50 dark:bg-danger-950/40 border border-danger-200 dark:border-danger-800 text-danger-800 dark:text-danger-300 flex items-start gap-2">
                <AlertCircle className="h-4 w-4 shrink-0 mt-0.5" />
                <span>{deletePreview.block_reason}</span>
              </div>
            )}

            {deleteError && (
              <div className="p-3 rounded-xl bg-danger-50 border border-danger-200 text-danger-800 flex items-start gap-2">
                <AlertCircle className="h-4 w-4 shrink-0 mt-0.5" />
                <span>{deleteError}</span>
              </div>
            )}

            {previewLoading ? (
              <div className="py-4 text-center text-surface-500">Analyzing picklist dependencies and financial safety...</div>
            ) : deletePreview ? (
              <div className="border border-surface-200 dark:border-surface-700 rounded-xl overflow-hidden bg-surface-50 dark:bg-surface-900/50">
                <div className="px-3 py-2 bg-surface-100 dark:bg-surface-800/80 border-b border-surface-200 dark:border-surface-700 font-bold text-surface-800 dark:text-surface-200">
                  Impact Preview
                </div>
                <div className="grid grid-cols-1 sm:grid-cols-2 gap-x-4 gap-y-1.5 p-3 text-[11px]">
                  <div className="flex justify-between border-b border-surface-100 dark:border-surface-800 pb-1">
                    <span className="text-surface-600 dark:text-surface-400">Deliveries / Invoices:</span>
                    <span className="font-bold">{deletePreview.deliveries_count} / {deletePreview.invoices_count}</span>
                  </div>
                  <div className="flex justify-between border-b border-surface-100 dark:border-surface-800 pb-1">
                    <span className="text-surface-600 dark:text-surface-400">Affected Parties:</span>
                    <span className="font-bold">{deletePreview.affected_parties_count}</span>
                  </div>
                  <div className="flex justify-between border-b border-surface-100 dark:border-surface-800 pb-1">
                    <span className="text-surface-600 dark:text-surface-400">Cash Payments:</span>
                    <span className="font-bold">{deletePreview.payment_breakdown.cash.count} ({formatCurrency(deletePreview.payment_breakdown.cash.amount)})</span>
                  </div>
                  <div className="flex justify-between border-b border-surface-100 dark:border-surface-800 pb-1">
                    <span className="text-surface-600 dark:text-surface-400">UPI / Cheque:</span>
                    <span className="font-bold">
                      {deletePreview.payment_breakdown.upi.count} ({formatCurrency(deletePreview.payment_breakdown.upi.amount)}) / {deletePreview.payment_breakdown.cheque.count} ({formatCurrency(deletePreview.payment_breakdown.cheque.amount)})
                    </span>
                  </div>
                  <div className="flex justify-between border-b border-surface-100 dark:border-surface-800 pb-1">
                    <span className="text-surface-600 dark:text-surface-400">Outstanding Impact:</span>
                    <span className="font-bold">{formatCurrency(deletePreview.outstanding_balance_impact)}</span>
                  </div>
                  <div className="flex justify-between border-b border-surface-100 dark:border-surface-800 pb-1">
                    <span className="text-surface-600 dark:text-surface-400">Stock Movements / Expenses:</span>
                    <span className="font-bold">{deletePreview.inventory_movements_count} removed / {deletePreview.expenses_count} preserved</span>
                  </div>
                </div>
              </div>
            ) : null}

            {deletePreview?.can_proceed && (
              <div className="space-y-2.5 pt-1">
                <div className="space-y-1">
                  <label className="block font-semibold text-surface-800 dark:text-surface-200">
                    Correction / deletion reason <span className="text-danger-600">*</span>
                  </label>
                  <Input
                    value={deleteReason}
                    onChange={(e) => setDeleteReason(e.target.value)}
                    placeholder="e.g. Incorrectly imported picklist — re-importing corrected SAP PDFs"
                  />
                </div>
                <div className="grid grid-cols-1 sm:grid-cols-2 gap-2.5">
                  <div className="space-y-1">
                    <label className="block font-semibold text-surface-800 dark:text-surface-200">
                      Type <span className="font-mono font-bold text-danger-600 select-all">{deletingPicklist.picklist_number}</span> to confirm:
                    </label>
                    <Input
                      value={deleteConfirmNumber}
                      onChange={(e) => setDeleteConfirmNumber(e.target.value)}
                      placeholder={deletingPicklist.picklist_number}
                    />
                  </div>
                  <div className="space-y-1">
                    <label className="block font-semibold text-surface-800 dark:text-surface-200">
                      Admin / Master PIN <span className="text-danger-600">*</span>
                    </label>
                    <Input
                      type="password"
                      inputMode="numeric"
                      autoComplete="current-password"
                      value={deletePin}
                      onChange={(e) => setDeletePin(e.target.value)}
                      placeholder="Enter your PIN"
                    />
                  </div>
                </div>
                <label className="flex items-start gap-2 cursor-pointer select-none pt-1">
                  <input
                    type="checkbox"
                    checked={deleteAckChecked}
                    onChange={(e) => setDeleteAckChecked(e.target.checked)}
                    className="mt-0.5 rounded border-surface-300 text-danger-600 focus:ring-danger-500"
                  />
                  <span className="text-[11px] text-surface-700 dark:text-surface-300">
                    I confirm this session should be removed/archived, eligible payments &amp; ledger entries reversed, and original SAP numbers freed for re-import.
                  </span>
                </label>
              </div>
            )}
          </div>
        )}
      </Modal>

      {/* Reset Route Payments / Entire Route Modal */}
      <Modal
        open={!!resettingSession}
        onClose={() => {
          setResettingSession(null);
          setResetReason('');
        }}
        title={
          resettingSession?.mode === 'payments_only'
            ? 'Reset Route Payments Only'
            : 'Reset Entire Route Session'
        }
        footer={
          <>
            <Button
              variant="secondary"
              onClick={() => {
                setResettingSession(null);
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
                resettingSession &&
                resetMut.mutate({
                  id: resettingSession.picklist.id,
                  mode: resettingSession.mode,
                  reason: resetReason.trim(),
                })
              }
            >
              {resettingSession?.mode === 'payments_only'
                ? 'Confirm Reset Payments'
                : 'Confirm Reset Entire Route'}
            </Button>
          </>
        }
      >
        {resettingSession && (
          <div className="space-y-3 text-xs">
            <div className="p-3 rounded-lg bg-surface-50 dark:bg-surface-900 border border-surface-200 dark:border-surface-700 space-y-1">
              <div className="font-bold text-surface-900 dark:text-white">
                Picklist #{resettingSession.picklist.picklist_number}
                {resetPreview?.route_name ? ` — ${resetPreview.route_name}` : ''}
              </div>
              <div className="text-surface-500">
                {resettingSession.mode === 'payments_only'
                  ? 'Reverses eligible payments and restores unpaid balances while preserving delivery completion and inventory.'
                  : 'Reverses payments, sale debits, and session inventory movements, restoring all deliveries to pending while preserving the imported SAP picklist, invoices, and worker.'}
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
                  <div>Deliveries: <strong>{resetPreview?.deliveries_count ?? 0}</strong> ({resetPreview?.completed_deliveries_count ?? 0} done)</div>
                  <div>Active payments: <strong>{resetPreview?.active_payments_count ?? 0}</strong> ({formatCurrency(resetPreview?.active_payments_amount ?? 0)})</div>
                  <div>Credit deliveries: <strong>{resetPreview?.credit_deliveries_count ?? 0}</strong></div>
                  <div>Inventory movements: <strong>{resetPreview?.inventory_movements_count ?? 0}</strong></div>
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
                placeholder="e.g. Reopening route to correct delivery/payment entries"
              />
            </div>
          </div>
        )}
      </Modal>
    </div>
  );
}
