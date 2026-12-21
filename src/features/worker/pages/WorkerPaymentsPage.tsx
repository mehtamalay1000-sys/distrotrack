import { useState } from 'react';
import { useAuth } from '@/app/AuthProvider';
import { useQuery, useMutation, useQueryClient } from '@tanstack/react-query';
import { QK } from '@/lib/queryKeys';
import { toast } from 'sonner';
import {
  Plus, CreditCard, DollarSign, Search, Filter, CheckCircle2,
  Clock, ArrowUpRight, ArrowDownRight, Loader2, X, Wifi, Check, Bell,
  Pencil, RotateCcw,
} from 'lucide-react';
import { getWorkerPayments, createPayment, workerUndoPayment, workerEditPayment } from '@/features/payments/services/paymentService';
import { addNotification } from '@/features/notifications/services/notificationService';
import { getParties } from '@/features/parties/services/partyService';
import { getRoutes } from '@/features/routes/services/routeService';
import { formatCurrency, formatDate } from '@/shared/utils/format';
import { UPIQRPayment } from '@/shared/ui/UPIQRPayment';
import type { Payment, PaymentMode } from '@/lib/database.types';

export function WorkerPaymentsPage() {
  const { profile } = useAuth();
  const qc = useQueryClient();
  const workerId = profile?.worker_id || profile?.id || '';
  const workerName = profile?.full_name || '';

  const [search, setSearch] = useState('');
  const [selectedRouteId, setSelectedRouteId] = useState<string>('all');
  const [statusTab, setStatusTab] = useState<'all' | 'paid' | 'pending' | 'remaining'>('all');
  const [modalOpen, setModalOpen] = useState(false);
  const [showUpiQR, setShowUpiQR] = useState(false);
  const [upiPartyName, setUpiPartyName] = useState('');
  const [formError, setFormError] = useState('');
  const [editingPayment, setEditingPayment] = useState<Payment | null>(null);
  const [undoingPayment, setUndoingPayment] = useState<Payment | null>(null);
  const [undoReason, setUndoReason] = useState('');

  const [form, setForm] = useState({
    party_id: '',
    delivery_id: '',
    amount: 0,
    payment_mode: 'cash' as PaymentMode,
    reference_number: '',
    cheque_number: '',
    cheque_date: '',
    cheque_bank: '',
    notes: '',
  });

  // Fetch only this worker's payments — auto-refresh every 30 seconds
  const { data: payments = [], isLoading, error, isFetching } = useQuery({
    queryKey: ['worker-payments', workerId, workerName],
    queryFn: () => getWorkerPayments(workerId, workerName),
    // Only fetch after profile is fully resolved; workerId derived from profile.id
    enabled: !!workerId && !!profile,
    refetchInterval: 30_000,          // auto-refresh every 30s
    refetchIntervalInBackground: false, // pause when tab is hidden
    staleTime: 20_000,
  });

  const { data: allRoutes = [] } = useQuery({ queryKey: ['routes'], queryFn: getRoutes });
  const { data: parties = [] } = useQuery({ queryKey: ['parties'], queryFn: getParties });

  // Filter routes to only those assigned to this worker or present in their payments
  const myRoutes = allRoutes.filter((r) => {
    if (r.assigned_worker_id === workerId) return true;
    return payments.some((p) => getPaymentRouteId(p) === r.id);
  });

  function invalidatePaymentQueries() {
    qc.invalidateQueries({ queryKey: ['worker-payments'] });
    qc.invalidateQueries({ queryKey: ['worker-performance-metrics'] });
    qc.invalidateQueries({ queryKey: ['worker-route-deliveries'] });
    qc.invalidateQueries({ queryKey: QK.workerTodayRouteAny });
    qc.invalidateQueries({ queryKey: QK.payments });
    qc.invalidateQueries({ queryKey: QK.deliveries });
    qc.invalidateQueries({ queryKey: QK.parties });
    qc.invalidateQueries({ queryKey: QK.routes });
    qc.invalidateQueries({ queryKey: QK.picklists });
    qc.invalidateQueries({ queryKey: ['route-profitability'] });
    qc.invalidateQueries({ queryKey: QK.pendingCollections });
    qc.invalidateQueries({ queryKey: QK.dashboardStats });
    qc.invalidateQueries({ queryKey: QK.masterKpisAny });
    qc.invalidateQueries({ queryKey: QK.masterOperations });
  }

  const createMut = useMutation({
    mutationFn: async (data: typeof form) => {
      if (editingPayment) {
        return await workerEditPayment({
          paymentId: editingPayment.id,
          amount: data.amount,
          payment_mode: data.payment_mode as 'cash' | 'cheque' | 'upi',
          reference_number: data.reference_number,
          cheque_number: data.cheque_number,
          cheque_date: data.cheque_date,
          cheque_bank: data.cheque_bank,
          notes: data.notes,
          reason: 'Worker corrected payment details',
        });
      }
      const selectedParty = parties.find((p) => p.id === data.party_id);
      return await createPayment({
        ...data,
        route_id: selectedParty?.route_id || undefined,
        collection_scope: data.delivery_id ? undefined : 'prior_outstanding',
        reference_number: data.payment_mode === 'upi' ? data.reference_number.trim() : undefined,
        cheque_number: data.payment_mode === 'cheque' ? data.cheque_number.trim() : undefined,
        notes: data.notes.trim() || undefined,
        worker_id: workerId,
      });
    },
    onSuccess: (_, vars) => {
      invalidatePaymentQueries();
      toast.success(
        editingPayment
          ? 'Payment updated and balances reconciled'
          : vars.payment_mode === 'upi'
          ? 'Online/UPI payment recorded (Pending Admin Verification)'
          : 'Payment collection recorded'
      );
      closeModal();
    },
    onError: (e: Error) => {
      setFormError(e.message);
      toast.error(e.message);
    },
  });

  const undoMut = useMutation({
    mutationFn: (args: { paymentId: string; reason: string }) =>
      workerUndoPayment(args.paymentId, args.reason),
    onSuccess: () => {
      invalidatePaymentQueries();
      toast.success('Payment undone and outstanding balance restored');
      setUndoingPayment(null);
      setUndoReason('');
    },
    onError: (e: Error) => {
      toast.error(e.message);
    },
  });

  function openCreate() {
    setEditingPayment(null);
    setFormError('');
    setForm({
      party_id: '',
      delivery_id: '',
      amount: 0,
      payment_mode: 'cash',
      reference_number: '',
      cheque_number: '',
      cheque_date: '',
      cheque_bank: '',
      notes: '',
    });
    setModalOpen(true);
  }

  function openEdit(p: Payment) {
    setEditingPayment(p);
    setFormError('');
    setForm({
      party_id: p.party_id,
      delivery_id: p.delivery_id || '',
      amount: Number(p.amount || 0),
      payment_mode: (p.payment_mode === 'cheque' || p.payment_mode === 'upi' ? p.payment_mode : 'cash') as PaymentMode,
      reference_number: p.reference_number || '',
      cheque_number: p.cheque_number || '',
      cheque_date: p.cheque_date || '',
      cheque_bank: p.cheque_bank || '',
      notes: p.notes || '',
    });
    setModalOpen(true);
  }

  function closeModal() {
    setEditingPayment(null);
    setFormError('');
    setModalOpen(false);
  }

  function handleSubmit(e: React.FormEvent) {
    e.preventDefault();
    setFormError('');
    if (!form.party_id) {
      const msg = 'Please select a customer / party';
      setFormError(msg);
      toast.error(msg);
      return;
    }
    if (!form.amount || form.amount <= 0) {
      const msg = 'Please enter a valid amount';
      setFormError(msg);
      toast.error(msg);
      return;
    }
    if (form.payment_mode === 'upi' && !form.reference_number.trim()) {
      const msg = 'UPI Reference / UTR number is required for online/UPI payment.';
      setFormError(msg);
      toast.error(msg);
      return;
    }
    if (form.payment_mode === 'cheque' && !form.cheque_number.trim()) {
      const msg = 'Cheque number is required for cheque payment.';
      setFormError(msg);
      toast.error(msg);
      return;
    }
    createMut.mutate(form);
  }

  function handleUpiConfirm(refNumber: string) {
    setForm((prev) => ({
      ...prev,
      reference_number: refNumber.trim(),
    }));
    setFormError('');
    setShowUpiQR(false);
    setModalOpen(true);
  }

  function getPaymentRouteId(p: Payment): string | null {
    const dPicklist = (p.delivery as any)?.picklist;
    if (dPicklist?.route_id) return dPicklist.route_id;
    if (dPicklist?.route?.id) return dPicklist.route.id;
    const pParty = p.party as any;
    if (pParty?.route_id) return pParty.route_id;
    if (pParty?.route?.id) return pParty.route.id;
    return null;
  }

  // 1. Route Filter
  const routeFiltered = payments.filter((p) => {
    if (selectedRouteId === 'all') return true;
    const rId = getPaymentRouteId(p);
    return rId === selectedRouteId;
  });

  function isCashPendingApproval(p: Payment): boolean {
    return (
      p.payment_mode === 'cash' &&
      !['reversed', 'bounced', 'cancelled', 'rejected'].includes(p.status) &&
      (p.status === 'pending' || p.verification_status === 'pending_verification')
    );
  }

  function isUpiPendingVerif(p: Payment): boolean {
    return (
      p.payment_mode === 'upi' &&
      !['reversed', 'bounced', 'cancelled', 'rejected'].includes(p.status) &&
      (p.status === 'pending' || p.verification_status === 'pending_verification')
    );
  }

  function isChequePendingClearance(p: Payment): boolean {
    return p.payment_mode === 'cheque' && p.status === 'pending';
  }

  function isPendingSettlement(p: Payment): boolean {
    return isCashPendingApproval(p) || isUpiPendingVerif(p) || isChequePendingClearance(p);
  }

  function isRealizedPayment(p: Payment): boolean {
    if (p.payment_mode === 'cash') {
      return (
        (p.status === 'collected' || p.status === 'cleared') &&
        p.verification_status !== 'pending_verification' &&
        p.verification_status !== 'rejected'
      );
    }
    if (p.payment_mode === 'cheque') return p.status === 'cleared';
    if (p.payment_mode === 'upi') {
      return (
        (p.status === 'collected' || p.status === 'cleared') &&
        p.verification_status !== 'pending_verification' &&
        p.verification_status !== 'rejected'
      );
    }
    return false;
  }

  // 2. Metrics for Worker's Selected Route
  const totalPaid = routeFiltered
    .filter((p) => isRealizedPayment(p))
    .reduce((acc, p) => acc + Number(p.amount || 0), 0);

  const totalRemaining = routeFiltered
    .filter((p) => p.payment_mode === 'credit' || p.is_pending_credit)
    .reduce((acc, p) => acc + Number(p.amount || 0), 0);

  const totalCash = routeFiltered
    .filter((p) => p.payment_mode === 'cash' && isRealizedPayment(p))
    .reduce((acc, p) => acc + Number(p.amount || 0), 0);

  const totalChequeUpi = routeFiltered
    .filter((p) => (p.payment_mode === 'cheque' || p.payment_mode === 'upi') && isRealizedPayment(p))
    .reduce((acc, p) => acc + Number(p.amount || 0), 0);

  const pendingCashApprovalAmt = routeFiltered
    .filter((p) => isCashPendingApproval(p))
    .reduce((acc, p) => acc + Number(p.amount || 0), 0);

  const pendingUpiAmt = routeFiltered
    .filter((p) => isUpiPendingVerif(p))
    .reduce((acc, p) => acc + Number(p.amount || 0), 0);

  const pendingChequeAmt = routeFiltered
    .filter((p) => isChequePendingClearance(p))
    .reduce((acc, p) => acc + Number(p.amount || 0), 0);

  const totalPendingSettlement = pendingCashApprovalAmt + pendingUpiAmt + pendingChequeAmt;
  const realizedCount = routeFiltered.filter((p) => isRealizedPayment(p)).length;
  const pendingCount = routeFiltered.filter((p) => isPendingSettlement(p)).length;
  const creditCount = routeFiltered.filter((p) => p.payment_mode === 'credit' || p.is_pending_credit).length;

  // 3. Tab & Search Filter
  const finalFiltered = routeFiltered.filter((p) => {
    if (statusTab === 'paid' && !isRealizedPayment(p)) return false;
    if (statusTab === 'pending' && !isPendingSettlement(p)) return false;
    if (statusTab === 'remaining' && p.payment_mode !== 'credit' && !p.is_pending_credit) return false;

    const matchesSearch =
      (p.party?.name ?? '').toLowerCase().includes(search.toLowerCase()) ||
      (p.reference_number ?? '').toLowerCase().includes(search.toLowerCase()) ||
      (p.cheque_number ?? '').toLowerCase().includes(search.toLowerCase()) ||
      (p.party?.code ?? '').toLowerCase().includes(search.toLowerCase());

    return matchesSearch;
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
      <div className="p-4 text-center text-red-500 font-semibold">
        Error loading payments: {(error as Error).message}
      </div>
    );
  }

  return (
    <div className="p-4 space-y-4 max-w-lg mx-auto pb-24">
      {/* Header */}
      <div className="flex items-center justify-between pt-2">
        <div>
          <h1 className="text-lg font-bold text-surface-900 dark:text-white">Route Payments</h1>
          <div className="flex items-center gap-2 mt-0.5">
            <p className="text-xs text-surface-500 dark:text-surface-400">
              Your collections, paid & remaining balances
            </p>
            {isFetching ? (
              <span className="flex items-center gap-1 text-[10px] text-blue-500 font-semibold">
                <span className="h-1.5 w-1.5 rounded-full bg-blue-500 animate-ping" />
                Syncing
              </span>
            ) : (
              <span className="flex items-center gap-1 text-[10px] text-emerald-500 font-semibold">
                <span className="h-1.5 w-1.5 rounded-full bg-emerald-500" />
                Live
              </span>
            )}
          </div>
        </div>
        <button
          onClick={openCreate}
          className="inline-flex items-center gap-1.5 px-3.5 py-2 rounded-xl bg-blue-600 hover:bg-blue-700 text-white text-xs font-bold shadow-xs transition-all cursor-pointer"
        >
          <Plus className="h-4 w-4" /> Collect
        </button>
      </div>

      {/* ── Route Filter ──────────────────────────────────────────────── */}
      <div className="bg-white dark:bg-surface-800 border border-surface-200 dark:border-surface-700 rounded-2xl p-3.5 shadow-xs flex items-center justify-between gap-3">
        <div className="flex items-center gap-2 min-w-0">
          <div className="h-8 w-8 rounded-xl bg-blue-50 dark:bg-blue-950/50 text-blue-600 dark:text-blue-400 flex items-center justify-center border border-blue-100 dark:border-blue-800/40 flex-shrink-0">
            <Filter className="h-4 w-4" />
          </div>
          <span className="text-xs font-bold text-surface-700 dark:text-surface-300 truncate">
            My Routes
          </span>
        </div>

        <select
          value={selectedRouteId}
          onChange={(e) => setSelectedRouteId(e.target.value)}
          className="h-9 px-3 text-xs border border-surface-300 dark:border-surface-600 rounded-xl bg-surface-50 dark:bg-surface-900 text-surface-900 dark:text-surface-100 font-bold focus:outline-none focus:ring-2 focus:ring-blue-500/30 max-w-[170px]"
        >
          <option value="all">📍 All My Routes ({payments.length})</option>
          {myRoutes.map((r) => {
            const count = payments.filter((p) => getPaymentRouteId(p) === r.id).length;
            return (
              <option key={r.id} value={r.id}>
                {r.name} ({count})
              </option>
            );
          })}
        </select>
      </div>

      {/* ── Summary Stats Grid ────────────────────────────────────────── */}
      <div className="grid grid-cols-2 gap-3">
        {/* Paid Payment */}
        <div className="bg-gradient-to-br from-emerald-500 to-teal-600 text-white rounded-2xl p-4 shadow-md space-y-2">
          <div className="flex items-center justify-between">
            <span className="text-[10px] font-bold uppercase tracking-wider text-emerald-100">
              Paid (Collected)
            </span>
            <CheckCircle2 className="h-4 w-4 text-emerald-200" />
          </div>
          <div className="text-xl font-black tracking-tight">{formatCurrency(totalPaid)}</div>
          <div className="text-[10px] text-emerald-100 font-medium flex items-center gap-1">
            <ArrowUpRight className="h-3 w-3" />
            Cash, Cheque & UPI
          </div>
        </div>

        {/* Remaining Payment */}
        <div className="bg-gradient-to-br from-amber-500 to-orange-600 text-white rounded-2xl p-4 shadow-md space-y-2">
          <div className="flex items-center justify-between">
            <span className="text-[10px] font-bold uppercase tracking-wider text-amber-100">
              Remaining (Credit)
            </span>
            <Clock className="h-4 w-4 text-amber-200" />
          </div>
          <div className="text-xl font-black tracking-tight">{formatCurrency(totalRemaining)}</div>
          <div className="text-[10px] text-amber-100 font-medium flex items-center gap-1">
            <ArrowDownRight className="h-3 w-3" />
            Pending Udhar
          </div>
        </div>
      </div>

      {/* Cash & Cheque Breakdown */}
      <div className="grid grid-cols-2 gap-3 text-xs">
        <div className="bg-white dark:bg-surface-800 border border-surface-200 dark:border-surface-700 rounded-xl p-3 flex items-center justify-between">
          <span className="text-surface-500 dark:text-surface-400 font-medium">Cash Collected</span>
          <span className="font-extrabold text-emerald-600 dark:text-emerald-400">{formatCurrency(totalCash)}</span>
        </div>
        <div className="bg-white dark:bg-surface-800 border border-surface-200 dark:border-surface-700 rounded-xl p-3 flex items-center justify-between">
          <span className="text-surface-500 dark:text-surface-400 font-medium">Realized Chq / UPI</span>
          <span className="font-extrabold text-blue-600 dark:text-blue-400">{formatCurrency(totalChequeUpi)}</span>
        </div>
      </div>

      {/* Pending Approval / Settlement Breakdown */}
      {totalPendingSettlement > 0 && (
        <div className="bg-indigo-50/80 dark:bg-indigo-950/30 border border-indigo-200 dark:border-indigo-800/50 rounded-xl p-3 text-xs space-y-1">
          <div className="flex items-center justify-between">
            <span className="font-bold text-indigo-800 dark:text-indigo-300">Pending Approval / Settlement</span>
            <span className="font-extrabold text-indigo-700 dark:text-indigo-300">{formatCurrency(totalPendingSettlement)}</span>
          </div>
          <div className="text-[11px] text-indigo-700/90 dark:text-indigo-400 flex flex-wrap gap-x-3 gap-y-0.5">
            {pendingCashApprovalAmt > 0 && <span>Cash Approval: {formatCurrency(pendingCashApprovalAmt)}</span>}
            {pendingUpiAmt > 0 && <span>Pending UPI: {formatCurrency(pendingUpiAmt)}</span>}
            {pendingChequeAmt > 0 && <span>Pending Chq: {formatCurrency(pendingChequeAmt)}</span>}
          </div>
        </div>
      )}

      {/* ── Status Tabs & Search ──────────────────────────────────────── */}
      <div className="space-y-2">
        <div className="flex items-center gap-1 bg-surface-200/70 dark:bg-surface-800 p-1 rounded-xl border border-surface-300/60 dark:border-surface-700 text-xs font-bold">
          <button
            onClick={() => setStatusTab('all')}
            className={`flex-1 py-1.5 rounded-lg transition-all cursor-pointer text-center ${
              statusTab === 'all'
                ? 'bg-white dark:bg-surface-700 text-surface-900 dark:text-white shadow-xs'
                : 'text-surface-500 dark:text-surface-400'
            }`}
          >
            All ({routeFiltered.length})
          </button>
          <button
            onClick={() => setStatusTab('paid')}
            className={`flex-1 py-1.5 rounded-lg transition-all cursor-pointer text-center ${
              statusTab === 'paid'
                ? 'bg-emerald-600 text-white shadow-xs'
                : 'text-surface-500 dark:text-surface-400'
            }`}
          >
            Paid ({realizedCount})
          </button>
          <button
            onClick={() => setStatusTab('pending')}
            className={`flex-1 py-1.5 rounded-lg transition-all cursor-pointer text-center ${
              statusTab === 'pending'
                ? 'bg-indigo-600 text-white shadow-xs'
                : 'text-surface-500 dark:text-surface-400'
            }`}
          >
            Pending ({pendingCount})
          </button>
          <button
            onClick={() => setStatusTab('remaining')}
            className={`flex-1 py-1.5 rounded-lg transition-all cursor-pointer text-center ${
              statusTab === 'remaining'
                ? 'bg-amber-600 text-white shadow-xs'
                : 'text-surface-500 dark:text-surface-400'
            }`}
          >
            Credit ({creditCount})
          </button>
        </div>

        {/* Search */}
        <div className="relative">
          <Search className="absolute left-3 top-1/2 -translate-y-1/2 h-3.5 w-3.5 text-surface-400" />
          <input
            type="text"
            placeholder="Search party or cheque #…"
            value={search}
            onChange={(e) => setSearch(e.target.value)}
            className="w-full h-9 pl-8 pr-3 text-xs border border-surface-300 dark:border-surface-600 rounded-xl bg-white dark:bg-surface-800 text-surface-900 dark:text-surface-100 placeholder:text-surface-400 focus:outline-none focus:ring-2 focus:ring-blue-500/30"
          />
        </div>
      </div>

      {/* ── Payments List ─────────────────────────────────────────────── */}
      {finalFiltered.length === 0 ? (
        <div className="bg-white dark:bg-surface-800 border border-surface-200 dark:border-surface-700 rounded-2xl p-8 text-center shadow-xs">
          <div className="h-10 w-10 rounded-xl bg-surface-100 dark:bg-surface-700 flex items-center justify-center mx-auto mb-2">
            <CreditCard className="h-5 w-5 text-surface-400" />
          </div>
          <h3 className="text-xs font-bold text-surface-900 dark:text-white">No payments recorded</h3>
          <p className="text-[11px] text-surface-500 dark:text-surface-400 mt-0.5">
            {search ? 'No payments match your search query.' : 'Record payment collections from your route drops.'}
          </p>
        </div>
      ) : (
        <div className="space-y-2">
          {finalFiltered.map((p) => {
            const isPaid = isRealizedPayment(p);
            const isCashPending = isCashPendingApproval(p);
            const isUpiPending = isUpiPendingVerif(p);
            const isCreditRow = p.payment_mode === 'credit' || p.is_pending_credit;
            const statusText = isCreditRow
              ? 'Credit / Udhar'
              : isCashPending
              ? 'Awaiting Admin Approval'
              : isUpiPending
              ? 'Pending Verification'
              : p.payment_mode === 'upi' && p.verification_status === 'verified'
              ? 'UPI Verified'
              : p.status === 'rejected' || p.verification_status === 'rejected'
              ? `${p.payment_mode.toUpperCase()} Rejected`
              : p.payment_mode === 'cheque' && p.status === 'pending'
              ? 'Pending Cheque'
              : `${p.payment_mode} (${p.status})`;
            const routeName =
              (p.delivery?.picklist?.route as any)?.name ||
              p.party?.route?.name ||
              'Assigned Route';
            const picklistStatus = p.picklist?.status || (p.delivery as any)?.picklist?.status;
            const picklistRecon = p.picklist?.financial_reconciliation_status || (p.delivery as any)?.picklist?.financial_reconciliation_status;
            const isRouteClosed =
              picklistStatus === 'completed' ||
              picklistStatus === 'pending_reconciliation' ||
              picklistRecon === 'reconciled' ||
              picklistRecon === 'closed';
            const isSettledProtection =
              (p.payment_mode === 'cash' && p.verification_status === 'verified') ||
              (p.payment_mode === 'upi' && p.verification_status === 'verified') ||
              (p.payment_mode === 'cheque' && p.status === 'cleared');
            const isInactive = ['reversed', 'cancelled', 'rejected', 'bounced'].includes(p.status);
            const isAdminOffice = p.recorded_by_role && ['owner', 'admin', 'master'].includes(p.recorded_by_role);
            const canWorkerModify = !isCreditRow && !isInactive && !isSettledProtection && !isRouteClosed && !isAdminOffice;

            return (
              <div
                key={p.id}
                className="bg-white dark:bg-surface-800 border border-surface-200 dark:border-surface-700 rounded-2xl p-3.5 flex items-center justify-between shadow-xs"
              >
                <div className="flex items-center gap-3 min-w-0">
                  <div
                    className={`h-9 w-9 rounded-xl flex items-center justify-center font-bold text-xs flex-shrink-0 ${
                      isPaid
                        ? 'bg-emerald-50 dark:bg-emerald-950/50 text-emerald-600 border border-emerald-100 dark:border-emerald-800/40'
                        : 'bg-amber-50 dark:bg-amber-950/50 text-amber-600 border border-amber-100 dark:border-amber-800/40'
                    }`}
                  >
                    {p.payment_mode === 'cash' ? (
                      <DollarSign className="h-4 w-4" />
                    ) : p.payment_mode === 'cheque' ? (
                      <CreditCard className="h-4 w-4" />
                    ) : (
                      <Clock className="h-4 w-4" />
                    )}
                  </div>
                  <div className="min-w-0">
                    <div className="text-xs font-bold text-surface-900 dark:text-white truncate">
                      {p.party ? p.party.name : 'Customer'}
                    </div>
                    <div className="text-[10px] text-surface-500 dark:text-surface-400 flex items-center gap-1.5 mt-0.5">
                      <span>{formatDate(p.payment_date)}</span>
                      <span>•</span>
                      <span className="truncate">{routeName}</span>
                    </div>
                  </div>
                </div>

                <div className="text-right flex-shrink-0 ml-2 flex flex-col items-end gap-1">
                  <div>
                    <div
                      className={`text-xs font-black ${
                        isPaid ? 'text-emerald-600 dark:text-emerald-400' : 'text-amber-600 dark:text-amber-400'
                      }`}
                    >
                      {formatCurrency(p.amount)}
                    </div>
                    <div className="text-[9px] font-bold text-surface-400 uppercase">
                      {statusText}
                    </div>
                  </div>
                  {isCreditRow && (
                    <div className="flex items-center gap-1">
                      <button
                        onClick={() => {
                          try {
                            addNotification({
                              recipient_role: 'admin',
                              title: 'Payment Reminder from Salesman',
                              message: `${profile?.full_name || 'Salesman'} sent a reminder: Pending credit payment of ${formatCurrency(p.amount)} for ${p.party?.name || 'Customer'} (Invoice: ${p.invoice?.invoice_number || (p as any).invoice_number || 'N/A'}). Ready for admin verification/completion.`,
                              type: 'payment',
                              link: '/admin/payments',
                            });
                            toast.success(`Admin notified for ${p.party?.name || 'Customer'}!`);
                          } catch {
                            toast.error('Failed to notify admin');
                          }
                        }}
                        className="p-1 rounded-lg border border-surface-200 dark:border-surface-700 bg-surface-50 dark:bg-surface-800 text-surface-600 dark:text-surface-300 hover:text-blue-600 hover:border-blue-400 transition-colors cursor-pointer"
                        title="Inform Admin about this credit payment"
                      >
                        <Bell className="h-3 w-3" />
                      </button>
                      <button
                        onClick={() => {
                          setFormError('');
                          setForm({
                            party_id: p.party_id,
                            delivery_id: p.delivery_id || '',
                            amount: p.amount,
                            payment_mode: 'cash',
                            reference_number: '',
                            cheque_number: '',
                            cheque_date: '',
                            cheque_bank: '',
                            notes: `Credit collected by worker for ${p.party?.name || 'Customer'}`,
                          });
                          setModalOpen(true);
                        }}
                        className="px-2 py-1 rounded-lg bg-emerald-600 hover:bg-emerald-700 active:bg-emerald-800 text-white text-[10px] font-bold flex items-center gap-1 cursor-pointer shadow-xs transition-colors"
                        title="Collect and record payment"
                      >
                        <Check className="h-3 w-3" /> Collect
                      </button>
                    </div>
                  )}
                  {canWorkerModify && (
                    <div className="flex items-center gap-1 mt-0.5">
                      <button
                        onClick={() => openEdit(p)}
                        className="px-2 py-0.5 rounded-lg border border-blue-200 dark:border-blue-800 bg-blue-50 dark:bg-blue-950/40 text-blue-700 dark:text-blue-300 text-[10px] font-bold flex items-center gap-1 cursor-pointer hover:bg-blue-100"
                        title="Edit amount or payment mode"
                      >
                        <Pencil className="h-2.5 w-2.5" /> Edit
                      </button>
                      <button
                        onClick={() => {
                          setUndoReason('');
                          setUndoingPayment(p);
                        }}
                        className="px-2 py-0.5 rounded-lg border border-rose-200 dark:border-rose-800 bg-rose-50 dark:bg-rose-950/40 text-rose-700 dark:text-rose-300 text-[10px] font-bold flex items-center gap-1 cursor-pointer hover:bg-rose-100"
                        title="Undo this payment (use for wrong-party entry too)"
                      >
                        <RotateCcw className="h-2.5 w-2.5" /> Undo
                      </button>
                    </div>
                  )}
                </div>
              </div>
            );
          })}
        </div>
      )}

      {/* ── Record Payment Modal ──────────────────────────────────────── */}
      {modalOpen && (
        <div className="fixed inset-0 z-50 bg-black/60 backdrop-blur-sm flex items-end sm:items-center justify-center p-0 sm:p-4">
          <div className="bg-white dark:bg-surface-800 border border-surface-200 dark:border-surface-700 rounded-t-3xl sm:rounded-2xl max-w-md w-full max-h-[85vh] flex flex-col shadow-2xl overflow-hidden">
            <div className="p-4 border-b border-surface-200 dark:border-surface-700 flex items-center justify-between bg-surface-50 dark:bg-surface-900/50 flex-shrink-0">
              <div className="flex items-center gap-2">
                <div className="h-8 w-8 rounded-lg bg-blue-600 text-white flex items-center justify-center">
                  <CreditCard className="h-4 w-4" />
                </div>
                <div>
                  <h3 className="text-sm font-bold text-surface-900 dark:text-white">
                    {editingPayment ? 'Edit Payment' : 'Record Payment'}
                  </h3>
                  <p className="text-xs text-surface-500 dark:text-surface-400">
                    {editingPayment
                      ? 'Correct amount or payment mode. For wrong party, use Undo instead.'
                      : 'Record cash, cheque, or online/UPI from party'}
                  </p>
                </div>
              </div>
              <button
                onClick={closeModal}
                className="p-1 rounded-lg text-surface-400 hover:bg-surface-200 dark:hover:bg-surface-700 cursor-pointer"
              >
                <X className="h-5 w-5" />
              </button>
            </div>

            <form onSubmit={handleSubmit} className="p-4 overflow-y-auto space-y-3">
              <div className="space-y-1">
                <label className="text-xs font-bold text-surface-700 dark:text-surface-300">Customer / Party *</label>
                <select
                  value={form.party_id}
                  onChange={(e) => setForm({ ...form, party_id: e.target.value })}
                  disabled={!!editingPayment}
                  required
                  className="w-full h-10 px-3 text-xs border border-surface-300 dark:border-surface-600 rounded-xl bg-white dark:bg-surface-900 text-surface-900 dark:text-surface-100 font-semibold disabled:opacity-60"
                >
                  <option value="">Select customer</option>
                  {parties.map((p) => (
                    <option key={p.id} value={p.id}>
                      {p.name} ({p.code})
                    </option>
                  ))}
                </select>
              </div>

              <div className="space-y-1">
                <label className="text-xs font-bold text-surface-700 dark:text-surface-300">Payment Mode</label>
                <select
                  value={form.payment_mode}
                  onChange={(e) => {
                    setFormError('');
                    setForm({ ...form, payment_mode: e.target.value as PaymentMode });
                  }}
                  className="w-full h-10 px-3 text-xs border border-surface-300 dark:border-surface-600 rounded-xl bg-white dark:bg-surface-900 text-surface-900 dark:text-surface-100 font-semibold"
                >
                  <option value="cash">💵 Cash Collection</option>
                  <option value="cheque">🧾 Cheque Collection</option>
                  <option value="upi">📲 Online / UPI (Manual UTR / QR)</option>
                </select>
                {form.payment_mode === 'upi' && (
                  <div className="space-y-2 bg-orange-50 dark:bg-orange-950/30 border border-orange-200 dark:border-orange-800/40 rounded-xl p-3 mt-1">
                    <div className="space-y-1">
                      <label className="text-[11px] font-bold text-orange-800 dark:text-orange-300 block">
                        UPI Reference / UTR Number *
                      </label>
                      <input
                        type="text"
                        value={form.reference_number}
                        onChange={(e) => {
                          setFormError('');
                          setForm({ ...form, reference_number: e.target.value });
                        }}
                        placeholder="e.g. 423512345678"
                        required
                        className="w-full h-9 px-3 text-xs font-mono border border-orange-300 dark:border-orange-700 rounded-lg bg-white dark:bg-surface-800 text-surface-900 dark:text-white"
                      />
                    </div>
                    <div className="flex items-center justify-between gap-2">
                      <p className="text-[10px] text-orange-700 dark:text-orange-300 font-medium">
                        Stays Pending Verification until Admin confirms.
                      </p>
                      <button
                        type="button"
                        onClick={() => {
                          const selectedParty = parties.find((p) => p.id === form.party_id);
                          setUpiPartyName(selectedParty?.name || '');
                          setModalOpen(false);
                          setShowUpiQR(true);
                        }}
                        className="shrink-0 px-2.5 py-1 rounded-lg bg-orange-600 hover:bg-orange-700 text-white text-[11px] font-bold flex items-center gap-1 cursor-pointer"
                      >
                        <Wifi className="h-3 w-3" /> Show QR
                      </button>
                    </div>
                  </div>
                )}
              </div>

              <div className="space-y-1">
                <label className="text-xs font-bold text-surface-700 dark:text-surface-300">Amount (₹) *</label>
                <input
                  type="number"
                  step="0.01"
                  min="1"
                  value={form.amount || ''}
                  onChange={(e) => setForm({ ...form, amount: parseFloat(e.target.value) || 0 })}
                  placeholder="e.g. 5000"
                  required
                  className="w-full h-10 px-3 text-xs font-bold border border-surface-300 dark:border-surface-600 rounded-xl bg-white dark:bg-surface-900 text-surface-900 dark:text-surface-100"
                />
              </div>

              {form.payment_mode === 'cheque' && (
                <div className="space-y-2 bg-surface-50 dark:bg-surface-900/60 p-3 rounded-xl border border-surface-200 dark:border-surface-700">
                  <div className="space-y-1">
                    <label className="text-[11px] font-bold text-surface-700 dark:text-surface-300">Cheque Number *</label>
                    <input
                      value={form.cheque_number}
                      onChange={(e) => setForm({ ...form, cheque_number: e.target.value })}
                      required
                      className="w-full h-9 px-3 text-xs border border-surface-300 dark:border-surface-600 rounded-lg bg-white dark:bg-surface-800 text-surface-900 dark:text-surface-100"
                    />
                  </div>
                  <div className="space-y-1">
                    <label className="text-[11px] font-bold text-surface-700 dark:text-surface-300">Bank Name</label>
                    <input
                      value={form.cheque_bank}
                      onChange={(e) => setForm({ ...form, cheque_bank: e.target.value })}
                      placeholder="e.g. SBI / HDFC"
                      className="w-full h-9 px-3 text-xs border border-surface-300 dark:border-surface-600 rounded-lg bg-white dark:bg-surface-800 text-surface-900 dark:text-surface-100"
                    />
                  </div>
                </div>
              )}

              <div className="space-y-1">
                <label className="text-xs font-bold text-surface-700 dark:text-surface-300">Notes / Remarks</label>
                <input
                  value={form.notes}
                  onChange={(e) => setForm({ ...form, notes: e.target.value })}
                  placeholder="Optional remarks"
                  className="w-full h-10 px-3 text-xs border border-surface-300 dark:border-surface-600 rounded-xl bg-white dark:bg-surface-900 text-surface-900 dark:text-surface-100"
                />
              </div>

              {formError && (
                <div className="p-2.5 rounded-xl bg-rose-50 dark:bg-rose-950/30 border border-rose-200 dark:border-rose-800 text-xs font-semibold text-rose-700 dark:text-rose-300">
                  {formError}
                </div>
              )}

              <div className="flex gap-2 pt-2">
                <button
                  type="button"
                  onClick={closeModal}
                  className="flex-1 py-2.5 rounded-xl border border-surface-300 dark:border-surface-600 text-xs font-bold text-surface-700 dark:text-surface-300 cursor-pointer"
                >
                  Cancel
                </button>
                <button
                  type="submit"
                  disabled={createMut.isPending}
                  className="flex-1 py-2.5 rounded-xl bg-blue-600 hover:bg-blue-700 disabled:opacity-60 text-white text-xs font-bold shadow-xs transition-all cursor-pointer flex items-center justify-center gap-1.5"
                >
                  {createMut.isPending && <Loader2 className="h-3.5 w-3.5 animate-spin" />}
                  {editingPayment ? 'Save Changes' : 'Save Payment'}
                </button>
              </div>
            </form>
          </div>
        </div>
      )}

      {/* ── Undo Payment Confirmation Modal ───────────────────────────── */}
      {undoingPayment && (
        <div className="fixed inset-0 z-50 bg-black/60 backdrop-blur-sm flex items-end sm:items-center justify-center p-0 sm:p-4">
          <div className="bg-white dark:bg-surface-800 border border-surface-200 dark:border-surface-700 rounded-t-3xl sm:rounded-2xl max-w-sm w-full shadow-2xl overflow-hidden p-4 space-y-3">
            <div className="flex items-center justify-between">
              <div className="flex items-center gap-2 text-rose-600 dark:text-rose-400">
                <RotateCcw className="h-4 w-4" />
                <h3 className="text-sm font-bold">Undo Payment?</h3>
              </div>
              <button
                onClick={() => setUndoingPayment(null)}
                className="p-1 rounded-lg text-surface-400 hover:bg-surface-100 dark:hover:bg-surface-700 cursor-pointer"
              >
                <X className="h-4 w-4" />
              </button>
            </div>
            <p className="text-xs text-surface-600 dark:text-surface-300">
              Undo <strong>{formatCurrency(undoingPayment.amount)}</strong> ({undoingPayment.payment_mode.toUpperCase()}) for{' '}
              <strong>{undoingPayment.party?.name || 'Customer'}</strong>? The party&apos;s unpaid balance will be restored so you can collect from the correct party if needed.
            </p>
            <div className="space-y-1">
              <label className="text-[11px] font-bold text-surface-700 dark:text-surface-300">Reason (optional)</label>
              <input
                type="text"
                value={undoReason}
                onChange={(e) => setUndoReason(e.target.value)}
                placeholder="e.g. Recorded against wrong party / wrong amount"
                className="w-full h-9 px-3 text-xs border border-surface-300 dark:border-surface-600 rounded-xl bg-white dark:bg-surface-900 text-surface-900 dark:text-surface-100"
              />
            </div>
            <div className="flex gap-2 pt-1">
              <button
                type="button"
                onClick={() => setUndoingPayment(null)}
                className="flex-1 py-2 rounded-xl border border-surface-300 dark:border-surface-600 text-xs font-bold text-surface-700 dark:text-surface-300 cursor-pointer"
              >
                Cancel
              </button>
              <button
                type="button"
                disabled={undoMut.isPending}
                onClick={() =>
                  undoMut.mutate({
                    paymentId: undoingPayment.id,
                    reason: undoReason.trim() || 'Worker undo payment',
                  })
                }
                className="flex-1 py-2 rounded-xl bg-rose-600 hover:bg-rose-700 disabled:opacity-60 text-white text-xs font-bold flex items-center justify-center gap-1.5 cursor-pointer"
              >
                {undoMut.isPending && <Loader2 className="h-3.5 w-3.5 animate-spin" />}
                Confirm Undo
              </button>
            </div>
          </div>
        </div>
      )}

      {/* ── UPI QR Overlay ────────────────────────────────────────────── */}
      {showUpiQR && (
        <UPIQRPayment
          amount={form.amount}
          partyName={upiPartyName}
          initialRefNumber={form.reference_number}
          onClose={() => {
            setShowUpiQR(false);
            setModalOpen(true);
          }}
          onMarkDone={handleUpiConfirm}
        />
      )}
    </div>
  );
}
