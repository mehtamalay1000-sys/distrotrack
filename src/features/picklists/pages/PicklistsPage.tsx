import { useState } from 'react';
import { useNavigate } from 'react-router-dom';
import { useQuery, useMutation, useQueryClient } from '@tanstack/react-query';
import { toast } from 'sonner';
import { ClipboardList, Search, FileUp, Eye, Trash2, CheckCircle2, AlertCircle, RotateCcw, DollarSign } from 'lucide-react';
import { PageHeader, Button, Input, Modal, StatusBadge, EmptyState, LoadingState, ErrorState, Select } from '@/shared/ui';
import { getPicklists, getPicklistDeletePreview, deletePicklistSessionAdmin, getPicklistResetPreview, resetRoutePaymentsAdmin, resetEntireRouteAdmin, updatePicklistStatus, assignPicklistWorker } from '../services/picklistService';
import { getWorkers } from '@/features/workers/services/workerService';
import { formatCurrency, formatDate } from '@/shared/utils/format';
import { QK } from '@/lib/queryKeys';
import type { Picklist } from '@/lib/database.types';

export function PicklistsPage() {
  const navigate = useNavigate();
  const qc = useQueryClient();
  const [search, setSearch] = useState('');
  const [statusFilter, setStatusFilter] = useState('all');
  const [deletingPicklist, setDeletingPicklist] = useState<Picklist | null>(null);
  const [deleteReason, setDeleteReason] = useState('');
  const [deleteConfirmText, setDeleteConfirmText] = useState('');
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

  const { data: deletePreview, isLoading: previewLoading } = useQuery({
    queryKey: ['picklist-delete-preview', deletingPicklist?.id],
    queryFn: () => (deletingPicklist ? getPicklistDeletePreview(deletingPicklist.id) : null),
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
    mutationFn: ({ id, reason }: { id: string; reason: string }) => deletePicklistSessionAdmin(id, reason),
    onSuccess: (res) => {
      qc.invalidateQueries({ queryKey: QK.picklists });
      qc.invalidateQueries({ queryKey: QK.deliveries });
      qc.invalidateQueries({ queryKey: QK.payments });
      qc.invalidateQueries({ queryKey: QK.routes });
      qc.invalidateQueries({ queryKey: QK.parties });
      qc.invalidateQueries({ queryKey: QK.dashboardStats });
      qc.invalidateQueries({ queryKey: QK.workerTodayRouteAny });
      qc.invalidateQueries({ queryKey: QK.workerHistoryAny });
      qc.invalidateQueries({ queryKey: QK.masterOperations });
      qc.invalidateQueries({ queryKey: QK.masterAllWorkers });
      toast.success(res.message || 'Picklist session deleted cleanly');
      setDeletingPicklist(null);
      setDeleteReason('');
      setDeleteConfirmText('');
    },
    onError: (e: Error) => toast.error(e.message),
  });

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
                    onClick={() => { setDeletingPicklist(pl); setDeleteReason(''); setDeleteConfirmText(''); }}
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
                        onClick={() => {
                          setDeletingPicklist(pl);
                          setDeleteReason('');
                          setDeleteConfirmText('');
                        }}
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

      {/* Delete Picklist Session Confirmation Modal */}
      <Modal
        open={!!deletingPicklist}
        onClose={() => {
          setDeletingPicklist(null);
          setDeleteReason('');
          setDeleteConfirmText('');
        }}
        title="Delete Picklist Session — Unused Import Removal"
        footer={
          <>
            <Button
              variant="secondary"
              onClick={() => {
                setDeletingPicklist(null);
                setDeleteReason('');
                setDeleteConfirmText('');
              }}
            >
              Cancel
            </Button>
            <Button
              variant="danger"
              loading={deleteMut.isPending}
              disabled={
                deleteConfirmText.trim().toUpperCase() !== 'DELETE SESSION' ||
                deleteReason.trim().length < 3 ||
                deleteMut.isPending ||
                Boolean(deletePreview && !deletePreview.can_delete)
              }
              onClick={() => {
                if (deletingPicklist && deleteReason.trim().length >= 3 && deleteConfirmText.trim().toUpperCase() === 'DELETE SESSION') {
                  deleteMut.mutate({ id: deletingPicklist.id, reason: deleteReason.trim() });
                }
              }}
            >
              Delete Picklist Session
            </Button>
          </>
        }
      >
        {deletingPicklist && (
          <div className="space-y-4 text-xs">
            <div className="p-3.5 rounded-xl bg-danger-50 dark:bg-danger-950/40 border border-danger-200 dark:border-danger-800 flex items-start gap-2.5">
              <AlertCircle className="h-5 w-5 text-danger-600 shrink-0 mt-0.5" />
              <div className="space-y-1">
                <div className="font-bold text-sm text-danger-900 dark:text-danger-200">
                  Delete Picklist Session #{deletingPicklist.picklist_number}?
                </div>
                <p className="text-danger-800 dark:text-danger-300">
                  Removes only imported records belonging exclusively to this picklist session so the SAP PDFs can be cleanly re-imported.
                </p>
                <p className="font-semibold text-emerald-700 dark:text-emerald-400">
                  ✓ Preserves Master Route, Assigned Worker, Party Masters, Product Master, unrelated balances, and other picklist sessions.
                </p>
              </div>
            </div>

            {deletePreview?.block_reason && (
              <div className="p-3 rounded-xl bg-amber-50 dark:bg-amber-950/40 border border-amber-200 dark:border-amber-800 text-amber-800 dark:text-amber-300 flex items-start gap-2">
                <AlertCircle className="h-4 w-4 shrink-0 mt-0.5" />
                <span>{deletePreview.block_reason}</span>
              </div>
            )}

            <div className="border border-surface-200 dark:border-surface-700 rounded-xl overflow-hidden bg-surface-50 dark:bg-surface-900/50">
              <div className="px-3 py-2 bg-surface-100 dark:bg-surface-800/80 border-b border-surface-200 dark:border-surface-700 font-bold text-surface-800 dark:text-surface-200">
                Session Records To Be Removed:
              </div>
              {previewLoading ? (
                <div className="py-4 text-center text-surface-500">Checking session eligibility...</div>
              ) : (
                <div className="grid grid-cols-2 gap-x-4 gap-y-1.5 p-3 text-[11px]">
                  <div className="flex justify-between border-b border-surface-100 dark:border-surface-800 pb-1">
                    <span className="text-surface-600 dark:text-surface-400">Picklist:</span>
                    <span className="font-bold">1 ({deletePreview?.picklist_number || deletingPicklist.picklist_number})</span>
                  </div>
                  <div className="flex justify-between border-b border-surface-100 dark:border-surface-800 pb-1">
                    <span className="text-surface-600 dark:text-surface-400">Invoices / Items:</span>
                    <span className="font-bold">{deletePreview?.invoices ?? 0} / {deletePreview?.invoice_items ?? 0}</span>
                  </div>
                  <div className="flex justify-between border-b border-surface-100 dark:border-surface-800 pb-1">
                    <span className="text-surface-600 dark:text-surface-400">Deliveries / Items:</span>
                    <span className="font-bold">{deletePreview?.deliveries ?? 0} / {deletePreview?.delivery_items ?? 0}</span>
                  </div>
                  <div className="flex justify-between border-b border-surface-100 dark:border-surface-800 pb-1">
                    <span className="text-surface-600 dark:text-surface-400">Load / Picklist Lines:</span>
                    <span className="font-bold">{deletePreview?.load_items ?? 0} / {deletePreview?.picklist_items ?? 0}</span>
                  </div>
                  <div className="flex justify-between border-b border-surface-100 dark:border-surface-800 pb-1">
                    <span className="text-surface-600 dark:text-surface-400">Payments / Ledger:</span>
                    <span className="font-bold">{deletePreview?.payments ?? 0} / {deletePreview?.financial_records ?? 0}</span>
                  </div>
                  <div className="flex justify-between border-b border-surface-100 dark:border-surface-800 pb-1">
                    <span className="text-surface-600 dark:text-surface-400">Expenses / Movements:</span>
                    <span className="font-bold">{deletePreview?.expenses ?? 0} / {deletePreview?.inventory_movements ?? 0}</span>
                  </div>
                </div>
              )}
            </div>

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
              <div className="space-y-1">
                <label className="block font-semibold text-surface-800 dark:text-surface-200">
                  Type <span className="font-mono font-bold text-danger-600 dark:text-danger-400 select-all">DELETE SESSION</span> to confirm:
                </label>
                <Input
                  value={deleteConfirmText}
                  onChange={(e) => setDeleteConfirmText(e.target.value)}
                  placeholder="DELETE SESSION"
                />
              </div>
            </div>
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
