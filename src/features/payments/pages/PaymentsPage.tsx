import { useState, useEffect } from 'react';
import { useSearchParams } from 'react-router-dom';
import { useQuery, useMutation, useQueryClient } from '@tanstack/react-query';
import { toast } from 'sonner';
import * as XLSX from 'xlsx';
import {
  Plus, CreditCard, DollarSign, Search, Filter,
  CheckCircle2, Clock, MapPin, ArrowUpRight, ArrowDownRight, Wifi,
  Eye, RotateCcw, Check, X, ShieldAlert, AlertCircle, Trash2, Download,
} from 'lucide-react';
import { PageHeader, Button, Input, Select, Modal, EmptyState, LoadingState, ErrorState, StatusBadge } from '@/shared/ui';
import { UPIQRPayment } from '@/shared/ui/UPIQRPayment';
import {
  getPayments,
  createPayment,
  reversePayment,
  deletePayment,
  updateChequeStatus,
  verifyUpiPayment,
  rejectUpiPayment,
  approveWorkerPayment,
  approveWorkerPaymentsBulk,
  rejectWorkerPayment,
  markDeliveryCredit,
} from '../services/paymentService';
import { getParties } from '@/features/parties/services/partyService';
import { getWorkers } from '@/features/workers/services/workerService';
import { getRoutes } from '@/features/routes/services/routeService';
import { useAuth } from '@/app/AuthProvider';
import { formatCurrency, formatDate } from '@/shared/utils/format';
import { QK } from '@/lib/queryKeys';
import type { Payment, PaymentMode } from '@/lib/database.types';

export function PaymentsPage() {
  const [searchParams] = useSearchParams();
  const qc = useQueryClient();
  const [search, setSearch] = useState('');
  const [selectedRouteId, setSelectedRouteId] = useState<string>('all');
  const [selectedWorkerId, setSelectedWorkerId] = useState<string>('all');
  const [filterStartDate, setFilterStartDate] = useState('');
  const [filterEndDate, setFilterEndDate] = useState('');
  const [statusTab, setStatusTab] = useState<'all' | 'pending_cash' | 'upi' | 'cheques' | 'paid' | 'remaining'>('all');
  const [pendingReviewFilter, setPendingReviewFilter] = useState<'all' | 'pending_cash' | 'pending_upi'>('all');
  const [upiStatusFilter, setUpiStatusFilter] = useState<'pending_verification' | 'verified' | 'rejected' | 'all'>('pending_verification');
  const [chequeStatusFilter, setChequeStatusFilter] = useState<'pending' | 'cleared' | 'bounced' | 'historical_cancelled' | 'all'>('pending');
  const [chequeStartDate, setChequeStartDate] = useState('');
  const [chequeEndDate, setChequeEndDate] = useState('');
  const [chequeActionTarget, setChequeActionTarget] = useState<{ payment: Payment; status: 'cleared' | 'bounced' } | null>(null);
  const [chequeActionReason, setChequeActionReason] = useState('');
  const [modalOpen, setModalOpen] = useState(false);
  const [submitIdempotencyKey, setSubmitIdempotencyKey] = useState<string>(() =>
    typeof crypto !== 'undefined' && crypto.randomUUID ? crypto.randomUUID() : `pmt-${Date.now()}-${Math.random().toString(36).slice(2)}`
  );
  const [showUpiQR, setShowUpiQR] = useState(false);
  const [upiPartyName, setUpiPartyName] = useState('');
  const [formError, setFormError] = useState('');

  // Auth & role check for privileged actions
  const { role, isMaster } = useAuth();
  const canDelete = role === 'owner' || role === 'master' || isMaster;

  // Payment inspection, reversal, rejection & deletion states
  const [viewingPayment, setViewingPayment] = useState<Payment | null>(null);
  const [reversingPayment, setReversingPayment] = useState<Payment | null>(null);
  const [reversalReason, setReversalReason] = useState('');
  const [rejectingUpi, setRejectingUpi] = useState<Payment | null>(null);
  const [upiRejectReason, setUpiRejectReason] = useState('');
  const [deletingPayment, setDeletingPayment] = useState<Payment | null>(null);
  const [deleteReason, setDeleteReason] = useState('');
  const [hideReversed, setHideReversed] = useState(false);

  const prePartyId = searchParams.get('party_id') || '';
  const preDeliveryId = searchParams.get('delivery_id') || '';
  const preAmount = parseFloat(searchParams.get('amount') || '0') || 0;

  const [form, setForm] = useState({
    party_id: prePartyId,
    delivery_id: preDeliveryId,
    amount: preAmount,
    payment_mode: 'cash' as PaymentMode,
    reference_number: '',
    cheque_number: '',
    cheque_date: '',
    cheque_bank: '',
    notes: '',
    worker_id: '',
  });

  const { data: payments = [], isLoading, error } = useQuery({ queryKey: ['payments'], queryFn: getPayments });
  const { data: routes = [] } = useQuery({ queryKey: ['routes'], queryFn: getRoutes });
  const { data: parties = [] } = useQuery({ queryKey: ['parties'], queryFn: getParties });
  const { data: workers = [] } = useQuery({ queryKey: ['workers'], queryFn: getWorkers });

  useEffect(() => {
    const tabParam = searchParams.get('tab');
    const upiParam = searchParams.get('upi_status');
    const chqParam = searchParams.get('cheque_status');
    if (tabParam === 'pending_cash' || tabParam === 'upi' || tabParam === 'cheques' || tabParam === 'paid' || tabParam === 'remaining' || tabParam === 'all') {
      setStatusTab(tabParam);
      setPendingReviewFilter('all');
    }
    if (upiParam === 'pending_verification' || upiParam === 'verified' || upiParam === 'rejected' || upiParam === 'all') {
      setUpiStatusFilter(upiParam);
    }
    if (chqParam === 'pending' || chqParam === 'cleared' || chqParam === 'bounced' || chqParam === 'historical_cancelled' || chqParam === 'all') {
      setChequeStatusFilter(chqParam);
    }
  }, [searchParams]);

  useEffect(() => {
    if (prePartyId || preDeliveryId) {
      setForm((prev) => ({
        ...prev,
        party_id: prePartyId,
        delivery_id: preDeliveryId,
        amount: preAmount,
      }));
      setModalOpen(true);
    }
  }, [prePartyId, preDeliveryId, preAmount]);

  function invalidateAllFinancialQueries() {
    qc.invalidateQueries({ queryKey: QK.payments });
    qc.invalidateQueries({ queryKey: QK.parties });
    qc.invalidateQueries({ queryKey: QK.deliveries });
    qc.invalidateQueries({ queryKey: QK.picklists });
    qc.invalidateQueries({ queryKey: QK.routes });
    qc.invalidateQueries({ queryKey: QK.pendingCollections });
    qc.invalidateQueries({ queryKey: QK.dashboardStats });
    qc.invalidateQueries({ queryKey: QK.masterOperations });
    qc.invalidateQueries({ queryKey: QK.masterKpisAny });
    qc.invalidateQueries({ queryKey: QK.masterExceptionsAny });
    qc.invalidateQueries({ queryKey: ['route-profitability'] });
    qc.invalidateQueries({ queryKey: ['worker-payments'] });
    qc.invalidateQueries({ queryKey: ['worker-performance-metrics'] });
    qc.invalidateQueries({ queryKey: QK.workerTodayRouteAny });
    qc.invalidateQueries({ queryKey: ['worker-route-deliveries'] });
  }

  const createMut = useMutation({
    mutationFn: createPayment,
    onSuccess: (_, vars) => {
      invalidateAllFinancialQueries();
      toast.success(
        vars.payment_mode === 'upi'
          ? 'Online/UPI payment recorded (Pending Verification)'
          : vars.payment_mode === 'cheque'
          ? 'Cheque recorded (Pending clearance)'
          : 'Payment recorded'
      );
      closeModal();
    },
    onError: (e: Error) => {
      setFormError(e.message);
      toast.error(e.message);
    },
  });

  const markCreditMut = useMutation({
    mutationFn: (args: { deliveryId: string; reason?: string }) =>
      markDeliveryCredit(args.deliveryId, args.reason),
    onSuccess: () => {
      invalidateAllFinancialQueries();
      toast.success('Remaining unpaid balance marked as explicit Credit/Udhari.');
    },
    onError: (e: Error) => toast.error(e.message),
  });

  const verifyUpiMut = useMutation({
    mutationFn: (paymentId: string) => verifyUpiPayment(paymentId, 'Verified by Admin'),
    onSuccess: () => {
      invalidateAllFinancialQueries();
      toast.success('UPI payment verified and posted to party ledger.');
    },
    onError: (e: Error) => toast.error(e.message),
  });

  const approveCashMut = useMutation({
    mutationFn: (paymentId: string) => approveWorkerPayment(paymentId, 'Approved by Admin'),
    onSuccess: () => {
      invalidateAllFinancialQueries();
      toast.success('Worker cash payment approved and posted to party ledger.');
    },
    onError: (e: Error) => toast.error(e.message),
  });

  const bulkApproveCashMut = useMutation({
    mutationFn: (paymentIds: string[]) => approveWorkerPaymentsBulk(paymentIds, 'Bulk approved by Admin'),
    onSuccess: (res) => {
      invalidateAllFinancialQueries();
      toast.success(`Approved ${res?.approved_count || 0} pending worker cash payment(s).`);
    },
    onError: (e: Error) => toast.error(e.message),
  });

  const rejectUpiMut = useMutation({
    mutationFn: (args: { paymentId: string; reason: string; mode?: string }) =>
      args.mode === 'cash'
        ? rejectWorkerPayment(args.paymentId, args.reason)
        : rejectUpiPayment(args.paymentId, args.reason),
    onSuccess: () => {
      invalidateAllFinancialQueries();
      toast.success('Payment rejected and invoice balance released.');
      setRejectingUpi(null);
      setUpiRejectReason('');
    },
    onError: (e: Error) => toast.error(e.message),
  });

  const reverseMut = useMutation({
    mutationFn: (args: { paymentId: string; reason: string }) =>
      reversePayment(args.paymentId, args.reason),
    onSuccess: () => {
      invalidateAllFinancialQueries();
      toast.success('Payment reversed with audit ledger entry; invoice reopened.');
      setReversingPayment(null);
      setReversalReason('');
    },
    onError: (e: Error) => toast.error(e.message),
  });

  const deleteMut = useMutation({
    mutationFn: (args: { paymentId: string; reason: string; confirmed: boolean }) =>
      deletePayment(args.paymentId, args.reason, args.confirmed),
    onSuccess: () => {
      invalidateAllFinancialQueries();
      toast.success('Erroneous payment deleted and affected balances reconciled.');
      setDeletingPayment(null);
      setDeleteReason('');
    },
    onError: (e: Error) => toast.error(e.message),
  });

  const chequeStatusMut = useMutation({
    mutationFn: (args: { paymentId: string; status: 'cleared' | 'bounced'; notes?: string }) =>
      updateChequeStatus(args.paymentId, args.status, args.notes),
    onSuccess: (_, variables) => {
      invalidateAllFinancialQueries();
      toast.success(`Cheque marked as ${variables.status.toUpperCase()}`);
      setChequeActionTarget(null);
      setChequeActionReason('');
    },
    onError: (e: Error) => toast.error(e.message),
  });

  function openCreate() {
    setFormError('');
    setSubmitIdempotencyKey(
      typeof crypto !== 'undefined' && crypto.randomUUID ? crypto.randomUUID() : `pmt-${Date.now()}-${Math.random().toString(36).slice(2)}`
    );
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
      worker_id: '',
    });
    setModalOpen(true);
  }

  function closeModal() {
    setFormError('');
    setSubmitIdempotencyKey(
      typeof crypto !== 'undefined' && crypto.randomUUID ? crypto.randomUUID() : `pmt-${Date.now()}-${Math.random().toString(36).slice(2)}`
    );
    setModalOpen(false);
  }

  function handleSubmit(e: React.FormEvent) {
    e.preventDefault();
    setFormError('');
    if (!form.party_id) {
      const msg = 'Please select a party';
      setFormError(msg);
      toast.error(msg);
      return;
    }
    if (!form.amount || form.amount <= 0) {
      const msg = 'Please enter a valid positive amount';
      setFormError(msg);
      toast.error(msg);
      return;
    }
    if (form.payment_mode === 'upi' && !form.reference_number.trim()) {
      const msg = 'UPI Reference / UTR number is required for online/UPI payments.';
      setFormError(msg);
      toast.error(msg);
      return;
    }
    if (form.payment_mode === 'cheque' && !form.cheque_number.trim()) {
      const msg = 'Cheque number is required for cheque payments.';
      setFormError(msg);
      toast.error(msg);
      return;
    }
    createMut.mutate({
      ...form,
      reference_number: form.payment_mode === 'upi' ? form.reference_number.trim() : undefined,
      cheque_number: form.payment_mode === 'cheque' ? form.cheque_number.trim() : undefined,
      notes: form.notes.trim() || undefined,
      idempotency_key: submitIdempotencyKey,
    });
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

  // ── Helper: Get route ID of a payment ─────────────────────────────────
  function getPaymentRouteId(p: Payment): string | null {
    if (p.route_id) return p.route_id;
    if (p.route?.id) return p.route.id;
    const dPicklist = (p.delivery as any)?.picklist;
    if (dPicklist?.route_id) return dPicklist.route_id;
    if (dPicklist?.route?.id) return dPicklist.route.id;
    return null;
  }


  // ── 1. Route, Worker & Date Range Filter ──────────────────────────────
  const routeFiltered = payments.filter((p) => {
    if (selectedRouteId !== 'all') {
      const rId = getPaymentRouteId(p);
      if (rId !== selectedRouteId) return false;
    }
    if (selectedWorkerId !== 'all') {
      const wId = p.received_by_worker_id || p.worker_id || p.worker?.id || '';
      if (wId !== selectedWorkerId) return false;
    }
    const effDate = (p.payment_date || p.cheque_date || p.created_at || '').slice(0, 10);
    if (filterStartDate && effDate && effDate < filterStartDate) return false;
    if (filterEndDate && effDate && effDate > filterEndDate) return false;
    return true;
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

  // ── 2. Calculate Paid vs Pending vs Remaining for the selected route ────
  const totalPaid = routeFiltered
    .filter((p) => isRealizedPayment(p))
    .reduce((acc, p) => acc + Number(p.amount || 0), 0);

  const totalRemaining = routeFiltered
    .filter((p) => p.payment_mode === 'credit' || p.is_pending_credit)
    .reduce((acc, p) => acc + Number(p.amount || 0), 0);

  const totalCash = routeFiltered
    .filter((p) => p.payment_mode === 'cash' && isRealizedPayment(p))
    .reduce((acc, p) => acc + Number(p.amount || 0), 0);

  const totalChequeCleared = routeFiltered
    .filter((p) => p.payment_mode === 'cheque' && p.status === 'cleared')
    .reduce((acc, p) => acc + Number(p.amount || 0), 0);

  const totalChequePending = routeFiltered
    .filter((p) => p.payment_mode === 'cheque' && p.status === 'pending')
    .reduce((acc, p) => acc + Number(p.amount || 0), 0);

  const totalUpiBankVerified = routeFiltered
    .filter(
      (p) =>
        p.payment_mode === 'upi' &&
        (p.status === 'collected' || p.status === 'cleared') &&
        p.verification_status === 'verified'
    )
    .reduce((acc, p) => acc + Number(p.amount || 0), 0);

  const totalUpiHistorical = routeFiltered
    .filter(
      (p) =>
        p.payment_mode === 'upi' &&
        (p.status === 'collected' || p.status === 'cleared') &&
        (!p.verification_status || p.verification_status === 'not_required')
    )
    .reduce((acc, p) => acc + Number(p.amount || 0), 0);

  const totalUpiVerified = totalUpiBankVerified + totalUpiHistorical;

  const totalUpiPending = routeFiltered
    .filter((p) => isUpiPendingVerif(p))
    .reduce((acc, p) => acc + Number(p.amount || 0), 0);

  const pendingUpiCount = routeFiltered.filter((p) => isUpiPendingVerif(p)).length;
  const pendingCashList = routeFiltered.filter((p) => isCashPendingApproval(p));
  const pendingCashCount = pendingCashList.length;
  const pendingCashTotal = pendingCashList.reduce((acc, p) => acc + Number(p.amount || 0), 0);
  const upiPaymentsList = routeFiltered.filter((p) => p.payment_mode === 'upi');
  const upiPendingList = upiPaymentsList.filter((p) => isUpiPendingVerif(p));
  const upiVerifiedList = upiPaymentsList.filter(
    (p) => !['reversed', 'bounced', 'cancelled', 'rejected'].includes(p.status) && !isUpiPendingVerif(p) && p.verification_status !== 'rejected'
  );
  const upiRejectedList = upiPaymentsList.filter((p) => p.status === 'rejected' || p.verification_status === 'rejected');

  // Cheque Management metrics (across selected route + optional date range)
  const routeCheques = routeFiltered.filter((p) => p.payment_mode === 'cheque');
  const dateFilteredCheques = routeCheques.filter((p) => {
    const effDate = (p.cheque_date || p.payment_date || '').slice(0, 10);
    if (chequeStartDate && effDate && effDate < chequeStartDate) return false;
    if (chequeEndDate && effDate && effDate > chequeEndDate) return false;
    return true;
  });
  const pendingChequesList = dateFilteredCheques.filter((p) => p.status === 'pending');
  const clearedChequesList = dateFilteredCheques.filter((p) => p.status === 'cleared');
  const bouncedChequesList = dateFilteredCheques.filter((p) => p.status === 'bounced');
  const pendingChequesTotal = pendingChequesList.reduce((acc, p) => acc + Number(p.amount || 0), 0);
  const clearedChequesTotal = clearedChequesList.reduce((acc, p) => acc + Number(p.amount || 0), 0);
  const bouncedChequesTotal = bouncedChequesList.reduce((acc, p) => acc + Number(p.amount || 0), 0);

  // ── 3. Apply Tab & Search Filters for Table ──────────────────────────
  const finalFiltered = routeFiltered
    .filter((p) => {
      if (statusTab === 'cheques') {
        if (p.payment_mode !== 'cheque') return false;
        if (chequeStatusFilter === 'pending' && p.status !== 'pending') return false;
        if (chequeStatusFilter === 'cleared' && p.status !== 'cleared') return false;
        if (chequeStatusFilter === 'bounced' && p.status !== 'bounced') return false;
        if (
          chequeStatusFilter === 'historical_cancelled' &&
          !['reversed', 'cancelled', 'rejected'].includes(p.status)
        ) {
          return false;
        }
        const effDate = (p.cheque_date || p.payment_date || '').slice(0, 10);
        if (chequeStartDate && effDate && effDate < chequeStartDate) return false;
        if (chequeEndDate && effDate && effDate > chequeEndDate) return false;
      } else if (statusTab === 'pending_cash') {
        if (!isCashPendingApproval(p)) return false;
      } else if (statusTab === 'upi') {
        if (p.payment_mode !== 'upi') return false;
        if (upiStatusFilter === 'pending_verification' && !isUpiPendingVerif(p)) return false;
        if (upiStatusFilter === 'verified' && (['reversed', 'bounced', 'cancelled', 'rejected'].includes(p.status) || isUpiPendingVerif(p) || p.verification_status === 'rejected')) return false;
        if (upiStatusFilter === 'rejected' && p.status !== 'rejected' && p.verification_status !== 'rejected') return false;
      } else {
        if (hideReversed && (p.status === 'reversed' || p.status === 'rejected' || p.status === 'cancelled')) return false;
        if (statusTab === 'paid' && !isRealizedPayment(p)) return false;
        if (statusTab === 'remaining' && p.payment_mode !== 'credit' && !p.is_pending_credit) return false;
        if (statusTab === 'all') {
          if (pendingReviewFilter === 'pending_cash' && !isCashPendingApproval(p)) return false;
          if (pendingReviewFilter === 'pending_upi' && !isUpiPendingVerif(p)) return false;
        }
      }

      const pt = p.party || parties.find((x) => x.id === p.party_id || x.code === p.party_id);
      const q = search.toLowerCase();
      const matchesSearch =
        !q ||
        (pt?.name ?? '').toLowerCase().includes(q) ||
        (p.reference_number ?? '').toLowerCase().includes(q) ||
        (p.cheque_number ?? '').toLowerCase().includes(q) ||
        (p.cheque_bank ?? '').toLowerCase().includes(q) ||
        ((p as any).invoice_number ?? '').toLowerCase().includes(q) ||
        (p.invoice?.invoice_number ?? '').toLowerCase().includes(q) ||
        (pt?.code ?? '').toLowerCase().includes(q);

      return matchesSearch;
    })
    .sort((a, b) => {
      if (statusTab === 'cheques' && chequeStatusFilter === 'pending') {
        const da = (a.cheque_date || a.payment_date || a.created_at || '').slice(0, 10);
        const db = (b.cheque_date || b.payment_date || b.created_at || '').slice(0, 10);
        if (da !== db) return da.localeCompare(db);
        return (a.created_at || '').localeCompare(b.created_at || '');
      }
      return 0;
    });

  const selectedRouteName =
    selectedRouteId === 'all'
      ? 'All Routes'
      : routes.find((r) => r.id === selectedRouteId)?.name || 'Selected Route';

  const filteredTotalAmount = finalFiltered.reduce((acc, p) => acc + Number(p.amount || 0), 0);

  function handleExportPaymentsExcel() {
    const rows = finalFiltered.map((p) => {
      const pt = p.party || parties.find((x) => x.id === p.party_id || x.code === p.party_id);
      const rt = p.route || routes.find((x) => x.id === getPaymentRouteId(p));
      const wk = p.worker || workers.find((x) => x.id === (p.received_by_worker_id || p.worker_id));
      return {
        Date: (p.payment_date || p.created_at || '').slice(0, 10),
        Party: pt?.name || 'Unknown',
        'Party Code': pt?.code || '',
        'Invoice #': (p as any).invoice_number || p.invoice?.invoice_number || '',
        Route: rt?.name || '',
        Worker: wk?.name || '',
        Mode: p.payment_mode,
        Amount: Number(p.amount || 0),
        Status: p.status,
        Verification: p.verification_status || '',
        Scope: (p as any).collection_scope || '',
        'UTR / Ref #': p.reference_number || '',
        'Cheque #': p.cheque_number || '',
        'Cheque Bank': p.cheque_bank || '',
        Notes: p.notes || '',
      };
    });
    const wb = XLSX.utils.book_new();
    XLSX.utils.book_append_sheet(wb, XLSX.utils.json_to_sheet(rows), 'Payments');
    XLSX.writeFile(wb, `DistroTrack_Payments_${statusTab}_${new Date().toISOString().slice(0, 10)}.xlsx`);
  }

  if (isLoading) return <LoadingState />;
  if (error) return <ErrorState message={(error as Error).message} />;

  return (
    <div className="space-y-6">
      <PageHeader
        title="Collections & Payments"
        description="Record Cash, Cheque, UPI, and Credit/Udhari payments per delivery route"
        actions={<Button icon={<Plus className="h-4 w-4" />} onClick={openCreate}>Record Payment</Button>}
      />

      {/* ── ROUTE FILTER BAR & CONTROLS ─────────────────────────────────── */}
      <div className="bg-white dark:bg-surface-800 border border-surface-200 dark:border-surface-700 rounded-2xl p-4 shadow-xs space-y-3">
        <div className="flex flex-col sm:flex-row items-start sm:items-center justify-between gap-3">
          <div className="flex items-center gap-2">
            <div className="h-8 w-8 rounded-xl bg-blue-50 dark:bg-blue-950/50 text-blue-600 dark:text-blue-400 flex items-center justify-center border border-blue-100 dark:border-blue-800/40">
              <Filter className="h-4 w-4" />
            </div>
            <div>
              <h2 className="text-xs font-bold uppercase tracking-wider text-surface-500 dark:text-surface-400">
                Filter Payments by Route
              </h2>
              <p className="text-sm font-extrabold text-surface-900 dark:text-white">
                {selectedRouteName}
              </p>
            </div>
          </div>

          {/* Route Dropdown */}
          <div className="w-full sm:w-64">
            <select
              value={selectedRouteId}
              onChange={(e) => setSelectedRouteId(e.target.value)}
              className="w-full h-10 px-3.5 text-sm border border-surface-300 dark:border-surface-600 rounded-xl bg-surface-50 dark:bg-surface-900 text-surface-900 dark:text-surface-100 font-semibold focus:outline-none focus:ring-2 focus:ring-blue-500/30"
            >
              <option value="all">📍 All Routes ({payments.length} payments)</option>
              {routes.map((r) => {
                const count = payments.filter((p) => getPaymentRouteId(p) === r.id).length;
                return (
                  <option key={r.id} value={r.id}>
                    {r.name} ({count} payments)
                  </option>
                );
              })}
            </select>
          </div>
        </div>
      </div>

      {/* ── PAID vs REMAINING SUMMARY CARDS ────────────────────────────── */}
      <div className="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-4 gap-4">
        {/* Paid Payment (Collected) */}
        <div className="bg-gradient-to-br from-emerald-50 to-teal-50 dark:from-emerald-950/30 dark:to-teal-950/30 border border-emerald-200/80 dark:border-emerald-800/50 rounded-2xl p-4.5 shadow-xs">
          <div className="flex items-center justify-between mb-2">
            <span className="text-xs font-bold text-emerald-800 dark:text-emerald-300 uppercase tracking-wider">
              Paid Payment (Collected)
            </span>
            <div className="h-8 w-8 rounded-xl bg-emerald-500 text-white flex items-center justify-center shadow-xs">
              <CheckCircle2 className="h-4.5 w-4.5" />
            </div>
          </div>
          <div className="text-2xl font-black text-emerald-700 dark:text-emerald-300 tracking-tight">
            {formatCurrency(totalPaid)}
          </div>
          <div className="text-[11px] text-emerald-600 dark:text-emerald-400 mt-1 font-medium flex items-center gap-1">
            <ArrowUpRight className="h-3.5 w-3.5" />
            Cash, Cheque & UPI collections
          </div>
        </div>

        {/* Remaining Payment (Credit / Pending) */}
        <div className="bg-gradient-to-br from-amber-50 to-orange-50 dark:from-amber-950/30 dark:to-orange-950/30 border border-amber-200/80 dark:border-amber-800/50 rounded-2xl p-4.5 shadow-xs">
          <div className="flex items-center justify-between mb-2">
            <span className="text-xs font-bold text-amber-800 dark:text-amber-300 uppercase tracking-wider">
              Remaining Payment (Credit)
            </span>
            <div className="h-8 w-8 rounded-xl bg-amber-500 text-white flex items-center justify-center shadow-xs">
              <Clock className="h-4.5 w-4.5" />
            </div>
          </div>
          <div className="text-2xl font-black text-amber-700 dark:text-amber-300 tracking-tight">
            {formatCurrency(totalRemaining)}
          </div>
          <div className="text-[11px] text-amber-600 dark:text-amber-400 mt-1 font-medium flex items-center gap-1">
            <ArrowDownRight className="h-3.5 w-3.5" />
            Pending / Udhar to collect
          </div>
        </div>

        {/* Cash Collected */}
        <div className="bg-white dark:bg-surface-800 border border-surface-200 dark:border-surface-700 rounded-2xl p-4 shadow-xs">
          <div className="flex items-center justify-between mb-2">
            <span className="text-xs font-semibold text-surface-500 dark:text-surface-400 uppercase">
              Cash Collected
            </span>
            <div className="h-7 w-7 rounded-lg bg-emerald-100 dark:bg-emerald-950/50 text-emerald-600 dark:text-emerald-400 flex items-center justify-center">
              <DollarSign className="h-4 w-4" />
            </div>
          </div>
          <div className="text-xl font-extrabold text-surface-900 dark:text-white">
            {formatCurrency(totalCash)}
          </div>
          <div className="text-[10px] text-surface-400 mt-0.5">Physical currency</div>
        </div>

        {/* Cheques & UPI */}
        <div className="bg-white dark:bg-surface-800 border border-surface-200 dark:border-surface-700 rounded-2xl p-4 shadow-xs">
          <div className="flex items-center justify-between mb-2">
            <span className="text-xs font-semibold text-surface-500 dark:text-surface-400 uppercase">
              Cleared Bank &amp; Pending Review
            </span>
            <div className="h-7 w-7 rounded-lg bg-blue-100 dark:bg-blue-950/50 text-blue-600 dark:text-blue-400 flex items-center justify-center">
              <CreditCard className="h-4 w-4" />
            </div>
          </div>
          <div className="text-xl font-extrabold text-surface-900 dark:text-white">
            {formatCurrency(totalChequeCleared + totalUpiVerified)}
          </div>
          <div className="text-[10px] text-surface-400 mt-0.5 space-y-0.5">
            <div>
              Cleared Cheque: {formatCurrency(totalChequeCleared)} • Bank-Verified UPI: {formatCurrency(totalUpiBankVerified)}
              {totalUpiHistorical > 0 && ` • Historical UPI (Unverified): ${formatCurrency(totalUpiHistorical)}`}
            </div>
            {(totalUpiPending > 0 || totalChequePending > 0) && (
              <div className="text-amber-600 dark:text-amber-400 font-semibold">
                Pending UPI Verif: {formatCurrency(totalUpiPending)} • Pending Chq: {formatCurrency(totalChequePending)}
              </div>
            )}
          </div>
        </div>
      </div>

      {/* ── TABS & SEARCH BAR ───────────────────────────────────────────── */}
      <div className="flex flex-col sm:flex-row items-stretch sm:items-center justify-between gap-3">
        {/* Payment Status Tabs */}
        <div className="inline-flex flex-wrap p-1 rounded-xl bg-surface-200/70 dark:bg-surface-800 border border-surface-300/60 dark:border-surface-700 text-xs font-bold gap-0.5">
          <button
            onClick={() => {
              setStatusTab('all');
              setPendingReviewFilter('all');
            }}
            className={`px-3.5 py-2 rounded-lg transition-all cursor-pointer ${
              statusTab === 'all' && pendingReviewFilter === 'all'
                ? 'bg-white dark:bg-surface-700 text-surface-900 dark:text-white shadow-xs'
                : 'text-surface-600 dark:text-surface-400 hover:text-surface-900'
            }`}
          >
            All Payments ({routeFiltered.length})
          </button>
          <button
            onClick={() => {
              setStatusTab('pending_cash');
              setPendingReviewFilter('all');
            }}
            className={`px-3.5 py-2 rounded-lg transition-all cursor-pointer ${
              statusTab === 'pending_cash'
                ? 'bg-indigo-600 text-white shadow-xs'
                : 'text-surface-600 dark:text-surface-400 hover:text-indigo-600'
            }`}
          >
            Pending Cash ({pendingCashCount})
          </button>
          <button
            onClick={() => {
              setStatusTab('upi');
              setPendingReviewFilter('all');
            }}
            className={`px-3.5 py-2 rounded-lg transition-all cursor-pointer ${
              statusTab === 'upi'
                ? 'bg-cyan-600 text-white shadow-xs'
                : 'text-surface-600 dark:text-surface-400 hover:text-cyan-600'
            }`}
          >
            UPI ({upiPendingList.length > 0 ? `${upiPendingList.length} pending` : upiPaymentsList.length})
          </button>
          <button
            onClick={() => {
              setStatusTab('cheques');
              setChequeStatusFilter('pending');
              setPendingReviewFilter('all');
            }}
            className={`px-3.5 py-2 rounded-lg transition-all cursor-pointer ${
              statusTab === 'cheques'
                ? 'bg-purple-600 text-white shadow-xs'
                : 'text-surface-600 dark:text-surface-400 hover:text-purple-600'
            }`}
          >
            Cheque ({pendingChequesList.length > 0 ? `${pendingChequesList.length} pending` : routeCheques.length})
          </button>
          <button
            onClick={() => {
              setStatusTab('paid');
              setPendingReviewFilter('all');
            }}
            className={`px-3.5 py-2 rounded-lg transition-all cursor-pointer ${
              statusTab === 'paid'
                ? 'bg-emerald-600 text-white shadow-xs'
                : 'text-surface-600 dark:text-surface-400 hover:text-emerald-600'
            }`}
          >
            Realized ({routeFiltered.filter((p) => isRealizedPayment(p)).length})
          </button>
          <button
            onClick={() => {
              setStatusTab('remaining');
              setPendingReviewFilter('all');
            }}
            className={`px-3.5 py-2 rounded-lg transition-all cursor-pointer ${
              statusTab === 'remaining'
                ? 'bg-amber-600 text-white shadow-xs'
                : 'text-surface-600 dark:text-surface-400 hover:text-amber-600'
            }`}
          >
            Unpaid / Credit ({routeFiltered.filter((p) => p.payment_mode === 'credit' || p.is_pending_credit).length})
          </button>
        </div>

        {/* Filters & Search */}
        <div className="flex flex-wrap items-center gap-2 sm:gap-3 w-full lg:w-auto">
          {pendingCashCount > 0 && statusTab !== 'cheques' && (
            <Button
              size="sm"
              variant="secondary"
              icon={<Check className="h-3.5 w-3.5 text-emerald-600" />}
              loading={bulkApproveCashMut.isPending}
              onClick={() => {
                const ids = routeFiltered.filter((p) => isCashPendingApproval(p)).map((p) => p.id);
                if (ids.length > 0) bulkApproveCashMut.mutate(ids);
              }}
            >
              Approve Pending Cash ({pendingCashCount})
            </Button>
          )}
          {payments.some((p) => p.status === 'reversed') && (
            <label className="flex items-center gap-1.5 text-xs text-surface-600 dark:text-surface-400 cursor-pointer select-none">
              <input
                type="checkbox"
                checked={hideReversed}
                onChange={(e) => setHideReversed(e.target.checked)}
                className="rounded border-surface-300 text-blue-600 focus:ring-blue-500"
              />
              <span>Hide Reversed</span>
            </label>
          )}

          {/* Search */}
          <div className="relative w-full sm:max-w-xs">
            <Search className="absolute left-3 top-1/2 -translate-y-1/2 h-4 w-4 text-surface-400" />
            <input
              type="text"
              placeholder="Search party, UTR, cheque #…"
              value={search}
              onChange={(e) => setSearch(e.target.value)}
              className="w-full h-10 pl-9 pr-3 text-sm border border-surface-300 dark:border-surface-600 rounded-xl bg-white dark:bg-surface-800 text-surface-900 dark:text-surface-100 placeholder:text-surface-400 focus:outline-none focus:ring-2 focus:ring-blue-500/30"
            />
          </div>
          <Button size="sm" variant="outline" icon={<Download className="h-3.5 w-3.5" />} onClick={handleExportPaymentsExcel}>
            Export Excel
          </Button>
        </div>
      </div>

      {/* ── COMMON WORKER, DATE RANGE & FILTERED TOTAL BAR ──────────────── */}
      <div className="bg-white dark:bg-surface-800 border border-surface-200 dark:border-surface-700 rounded-xl p-3 flex flex-col md:flex-row md:items-center justify-between gap-2.5 text-xs">
        <div className="flex flex-wrap items-center gap-2">
          <select
            value={selectedWorkerId}
            onChange={(e) => setSelectedWorkerId(e.target.value)}
            className="h-8 px-2.5 rounded-lg border border-surface-300 dark:border-surface-600 bg-surface-50 dark:bg-surface-900 text-surface-800 dark:text-surface-100 font-semibold"
          >
            <option value="all">All Workers</option>
            {workers.map((w) => (
              <option key={w.id} value={w.id}>{w.name}</option>
            ))}
          </select>
          <input
            type="date"
            value={filterStartDate}
            onChange={(e) => setFilterStartDate(e.target.value)}
            className="h-8 px-2 rounded-lg border border-surface-300 dark:border-surface-600 bg-surface-50 dark:bg-surface-900 text-surface-800 dark:text-surface-100"
          />
          <span className="text-surface-400 font-bold">to</span>
          <input
            type="date"
            value={filterEndDate}
            onChange={(e) => setFilterEndDate(e.target.value)}
            className="h-8 px-2 rounded-lg border border-surface-300 dark:border-surface-600 bg-surface-50 dark:bg-surface-900 text-surface-800 dark:text-surface-100"
          />
          {(selectedWorkerId !== 'all' || filterStartDate || filterEndDate) && (
            <button
              type="button"
              onClick={() => { setSelectedWorkerId('all'); setFilterStartDate(''); setFilterEndDate(''); }}
              className="text-blue-600 dark:text-blue-400 font-semibold hover:underline cursor-pointer"
            >
              Reset Filters
            </button>
          )}
        </div>
        <div className="font-bold text-surface-700 dark:text-surface-200 tabular-nums">
          Filtered: {finalFiltered.length} transaction(s) • Total {formatCurrency(filteredTotalAmount)}
        </div>
      </div>

      {/* ── PENDING CASH TAB SUMMARY ─────────────────────────────────────── */}
      {statusTab === 'pending_cash' && (
        <div className="bg-indigo-50/80 dark:bg-indigo-950/20 border border-indigo-200 dark:border-indigo-800/50 rounded-2xl p-4 flex flex-col sm:flex-row sm:items-center justify-between gap-3">
          <div>
            <div className="text-xs font-bold uppercase tracking-wider text-indigo-800 dark:text-indigo-300">
              Pending Cash Review ({pendingCashCount} transactions • {formatCurrency(pendingCashTotal)})
            </div>
            <p className="text-[11px] text-indigo-700/90 dark:text-indigo-300/80 mt-0.5">
              Includes historical pre-069 and prior individual worker cash collections awaiting Admin approval. Normal route cash collections after Migration 074 settle directly as Collected.
            </p>
          </div>
          {pendingCashCount > 0 && (
            <Button
              size="sm"
              variant="secondary"
              icon={<Check className="h-3.5 w-3.5 text-emerald-600" />}
              loading={bulkApproveCashMut.isPending}
              onClick={() => bulkApproveCashMut.mutate(pendingCashList.map((p) => p.id))}
            >
              Approve All ({pendingCashCount})
            </Button>
          )}
        </div>
      )}

      {/* ── UPI TAB SUB-FILTERS ──────────────────────────────────────────── */}
      {statusTab === 'upi' && (
        <div className="grid grid-cols-2 sm:grid-cols-4 gap-3">
          {(
            [
              { key: 'pending_verification', label: 'Pending Verification', list: upiPendingList, cls: 'amber' },
              { key: 'verified', label: 'Verified UPI', list: upiVerifiedList, cls: 'emerald' },
              { key: 'rejected', label: 'Rejected UPI', list: upiRejectedList, cls: 'rose' },
              { key: 'all', label: 'All UPI', list: upiPaymentsList, cls: 'cyan' },
            ] as const
          ).map((item) => {
            const sum = item.list.reduce((s, x) => s + Number(x.amount || 0), 0);
            const active = upiStatusFilter === item.key;
            return (
              <button
                key={item.key}
                type="button"
                onClick={() => setUpiStatusFilter(item.key)}
                className={`text-left rounded-2xl p-3 border transition-all cursor-pointer ${
                  active
                    ? 'bg-cyan-50 dark:bg-cyan-950/30 border-cyan-500 ring-2 ring-cyan-400/30'
                    : 'bg-white dark:bg-surface-800 border-surface-200 dark:border-surface-700 hover:border-cyan-300'
                }`}
              >
                <div className="flex items-center justify-between text-[11px] font-bold uppercase text-surface-600 dark:text-surface-300">
                  <span>{item.label}</span>
                  <span className="px-1.5 py-0.5 rounded-full bg-surface-100 dark:bg-surface-700">{item.list.length}</span>
                </div>
                <div className="text-lg font-black text-surface-900 dark:text-white mt-1 tabular-nums">{formatCurrency(sum)}</div>
              </button>
            );
          })}
        </div>
      )}

      {/* ── PENDING CASH & UPI REVIEW ALERTS (preserved access) ──────── */}
      {(pendingCashCount > 0 || pendingUpiCount > 0) && statusTab !== 'cheques' && (
        <div className="bg-amber-50/80 dark:bg-amber-950/20 border border-amber-200 dark:border-amber-800/50 rounded-xl px-4 py-2.5 flex flex-wrap items-center justify-between gap-2 text-xs">
          <div className="flex items-center gap-2 text-amber-800 dark:text-amber-300 font-semibold">
            <AlertCircle className="h-4 w-4 flex-shrink-0" />
            <span>Pending Admin Review:</span>
          </div>
          <div className="flex flex-wrap items-center gap-2">
            {pendingCashCount > 0 && (
              <button
                type="button"
                onClick={() => {
                  setStatusTab('all');
                  setPendingReviewFilter(pendingReviewFilter === 'pending_cash' ? 'all' : 'pending_cash');
                }}
                className={`px-2.5 py-1 rounded-lg font-bold transition-colors cursor-pointer ${
                  statusTab === 'all' && pendingReviewFilter === 'pending_cash'
                    ? 'bg-indigo-600 text-white'
                    : 'bg-indigo-100 dark:bg-indigo-950 text-indigo-800 dark:text-indigo-300 hover:bg-indigo-200'
                }`}
              >
                Pending Cash ({pendingCashCount})
              </button>
            )}
            {pendingUpiCount > 0 && (
              <button
                type="button"
                onClick={() => {
                  setStatusTab('all');
                  setPendingReviewFilter(pendingReviewFilter === 'pending_upi' ? 'all' : 'pending_upi');
                }}
                className={`px-2.5 py-1 rounded-lg font-bold transition-colors cursor-pointer ${
                  statusTab === 'all' && pendingReviewFilter === 'pending_upi'
                    ? 'bg-orange-600 text-white'
                    : 'bg-orange-100 dark:bg-orange-950 text-orange-800 dark:text-orange-300 hover:bg-orange-200'
                }`}
              >
                Pending UPI ({pendingUpiCount})
              </button>
            )}
            {pendingReviewFilter !== 'all' && (
              <button
                type="button"
                onClick={() => setPendingReviewFilter('all')}
                className="px-2 py-1 rounded-lg text-surface-600 dark:text-surface-300 hover:underline cursor-pointer"
              >
                Clear filter
              </button>
            )}
          </div>
        </div>
      )}

      {/* ── CHEQUE MANAGEMENT SUMMARY CARDS & FILTERS ────────────────── */}
      {statusTab === 'cheques' && (
        <div className="space-y-3">
          <div className="grid grid-cols-1 sm:grid-cols-3 gap-3">
            <button
              type="button"
              onClick={() => setChequeStatusFilter('pending')}
              className={`text-left rounded-2xl p-3.5 border transition-all cursor-pointer ${
                chequeStatusFilter === 'pending'
                  ? 'bg-amber-50 dark:bg-amber-950/30 border-amber-400 dark:border-amber-700 ring-2 ring-amber-400/30'
                  : 'bg-white dark:bg-surface-800 border-surface-200 dark:border-surface-700 hover:border-amber-300'
              }`}
            >
              <div className="flex items-center justify-between">
                <span className="text-[11px] font-bold uppercase tracking-wider text-amber-700 dark:text-amber-300">
                  Pending Cheques
                </span>
                <span className="text-xs font-extrabold px-2 py-0.5 rounded-full bg-amber-100 dark:bg-amber-900/50 text-amber-800 dark:text-amber-300">
                  {pendingChequesList.length}
                </span>
              </div>
              <div className="text-xl font-black text-amber-700 dark:text-amber-300 mt-1 tabular-nums">
                {formatCurrency(pendingChequesTotal)}
              </div>
              <div className="text-[10px] text-amber-600/80 dark:text-amber-400/80 mt-0.5">
                Sorted oldest first • Awaiting clearance
              </div>
            </button>

            <button
              type="button"
              onClick={() => setChequeStatusFilter('cleared')}
              className={`text-left rounded-2xl p-3.5 border transition-all cursor-pointer ${
                chequeStatusFilter === 'cleared'
                  ? 'bg-emerald-50 dark:bg-emerald-950/30 border-emerald-400 dark:border-emerald-700 ring-2 ring-emerald-400/30'
                  : 'bg-white dark:bg-surface-800 border-surface-200 dark:border-surface-700 hover:border-emerald-300'
              }`}
            >
              <div className="flex items-center justify-between">
                <span className="text-[11px] font-bold uppercase tracking-wider text-emerald-700 dark:text-emerald-300">
                  Cleared Cheques
                </span>
                <span className="text-xs font-extrabold px-2 py-0.5 rounded-full bg-emerald-100 dark:bg-emerald-900/50 text-emerald-800 dark:text-emerald-300">
                  {clearedChequesList.length}
                </span>
              </div>
              <div className="text-xl font-black text-emerald-700 dark:text-emerald-300 mt-1 tabular-nums">
                {formatCurrency(clearedChequesTotal)}
              </div>
              <div className="text-[10px] text-emerald-600/80 dark:text-emerald-400/80 mt-0.5">
                Realized bank settlements
              </div>
            </button>

            <button
              type="button"
              onClick={() => setChequeStatusFilter('bounced')}
              className={`text-left rounded-2xl p-3.5 border transition-all cursor-pointer ${
                chequeStatusFilter === 'bounced'
                  ? 'bg-rose-50 dark:bg-rose-950/30 border-rose-400 dark:border-rose-700 ring-2 ring-rose-400/30'
                  : 'bg-white dark:bg-surface-800 border-surface-200 dark:border-surface-700 hover:border-rose-300'
              }`}
            >
              <div className="flex items-center justify-between">
                <span className="text-[11px] font-bold uppercase tracking-wider text-rose-700 dark:text-rose-300">
                  Bounced Cheques
                </span>
                <span className="text-xs font-extrabold px-2 py-0.5 rounded-full bg-rose-100 dark:bg-rose-900/50 text-rose-800 dark:text-rose-300">
                  {bouncedChequesList.length}
                </span>
              </div>
              <div className="text-xl font-black text-rose-700 dark:text-rose-300 mt-1 tabular-nums">
                {formatCurrency(bouncedChequesTotal)}
              </div>
              <div className="text-[10px] text-rose-600/80 dark:text-rose-400/80 mt-0.5">
                Dishonoured / balance restored
              </div>
            </button>
          </div>

          {/* Cheque Status & Date Range Filters */}
          <div className="bg-white dark:bg-surface-800 border border-surface-200 dark:border-surface-700 rounded-xl p-3 flex flex-col md:flex-row md:items-center justify-between gap-2.5 text-xs">
            <div className="flex flex-wrap items-center gap-1.5">
              {(
                [
                  { id: 'pending', label: 'Pending' },
                  { id: 'cleared', label: 'Cleared' },
                  { id: 'bounced', label: 'Bounced' },
                  { id: 'historical_cancelled', label: 'Cancelled / Reversed' },
                  { id: 'all', label: 'All Cheques' },
                ] as const
              ).map((opt) => (
                <button
                  key={opt.id}
                  type="button"
                  onClick={() => setChequeStatusFilter(opt.id)}
                  className={`px-2.5 py-1.5 rounded-lg font-bold transition-colors cursor-pointer ${
                    chequeStatusFilter === opt.id
                      ? 'bg-purple-600 text-white'
                      : 'bg-surface-100 dark:bg-surface-700 text-surface-600 dark:text-surface-300 hover:bg-surface-200'
                  }`}
                >
                  {opt.label}
                </button>
              ))}
            </div>

            <div className="grid grid-cols-2 sm:flex items-center gap-2">
              <div className="flex items-center gap-1.5">
                <span className="text-surface-500 font-medium">From</span>
                <input
                  type="date"
                  value={chequeStartDate}
                  onChange={(e) => setChequeStartDate(e.target.value)}
                  className="w-full sm:w-auto h-8 px-2 rounded-lg border border-surface-300 dark:border-surface-600 bg-surface-50 dark:bg-surface-900 text-surface-900 dark:text-white"
                />
              </div>
              <div className="flex items-center gap-1.5">
                <span className="text-surface-500 font-medium">To</span>
                <input
                  type="date"
                  value={chequeEndDate}
                  onChange={(e) => setChequeEndDate(e.target.value)}
                  className="w-full sm:w-auto h-8 px-2 rounded-lg border border-surface-300 dark:border-surface-600 bg-surface-50 dark:bg-surface-900 text-surface-900 dark:text-white"
                />
              </div>
              {(chequeStartDate || chequeEndDate) && (
                <button
                  type="button"
                  onClick={() => {
                    setChequeStartDate('');
                    setChequeEndDate('');
                  }}
                  className="col-span-2 sm:col-span-1 text-primary-600 dark:text-primary-400 font-semibold hover:underline cursor-pointer"
                >
                  Clear dates
                </button>
              )}
            </div>
          </div>
        </div>
      )}

      {/* ── PAYMENTS TABLE ──────────────────────────────────────────────── */}
      {finalFiltered.length === 0 ? (
        <EmptyState
          icon={<CreditCard className="h-10 w-10 text-surface-400" />}
          title="No payments found"
          description={
            search || selectedRouteId !== 'all' || statusTab !== 'all'
              ? 'Try adjusting your filters or search terms'
              : 'Record cash, cheque, or credit collections from delivery routes'
          }
          action={!search ? <Button size="sm" onClick={openCreate}>Record Payment</Button> : undefined}
        />
      ) : (
        <>
          {/* Mobile Cards */}
          <div className="md:hidden space-y-3">
            {finalFiltered.map((p) => {
              const isPaid = isRealizedPayment(p);
              const party = p.party || parties.find((x) => x.id === p.party_id || x.code === p.party_id);
              const directRoute = p.route || (p.route_id ? routes.find((r) => r.id === p.route_id) : null);
              const deliveryRoute = (p.delivery as any)?.picklist?.route || (p.delivery?.picklist?.route_id ? routes.find((r) => r.id === p.delivery?.picklist?.route_id) : null);
              const matchedRoute = directRoute || deliveryRoute;
              const routeName = matchedRoute?.name || '—';

              const isReversed = p.status === 'reversed' || p.status === 'cancelled' || p.status === 'rejected';
              const isChequePending = p.payment_mode === 'cheque' && p.status === 'pending';
              const isCashPending = isCashPendingApproval(p);
              const isUpiPending = isUpiPendingVerif(p);
              const isGenuineSettled = isPaid || p.status === 'bounced' || p.status === 'reversed';

              const statusLabel = p.is_pending_credit
                ? (p.delivery?.is_explicit_credit ? 'Explicit Credit' : 'Unpaid Balance')
                : isCashPending
                ? 'Pending Approval'
                : isUpiPending
                ? 'Pending Verification'
                : p.payment_mode === 'upi' && p.verification_status === 'verified'
                ? 'Verified Online'
                : p.status === 'rejected' || p.verification_status === 'rejected'
                ? 'Rejected'
                : isChequePending
                ? 'Pending Cheque'
                : p.status;

              return (
                <div
                  key={p.id}
                  className={`bg-white dark:bg-surface-800 border border-surface-200 dark:border-surface-700 rounded-2xl p-3.5 space-y-2.5 shadow-2xs ${
                    isReversed ? 'opacity-65 bg-surface-50/60 dark:bg-surface-900/30' : ''
                  }`}
                >
                  <div className="flex items-start justify-between gap-2">
                    <div className="min-w-0 flex-1">
                      <div className={`font-bold text-sm break-words ${isReversed ? 'line-through text-surface-500' : 'text-surface-900 dark:text-surface-100'}`}>
                        {party ? party.name : 'Unknown Customer'}
                      </div>
                      <div className="flex items-center gap-2 flex-wrap text-[11px] text-surface-500 mt-0.5">
                        {party?.code && <span className="font-mono">{party.code}</span>}
                        <span>• {formatDate(p.payment_date)}</span>
                      </div>
                    </div>
                    <div className="text-right flex-shrink-0">
                      <div
                        className={`font-black text-base tabular-nums ${
                          isReversed
                            ? 'line-through text-surface-400'
                            : isPaid
                            ? 'text-emerald-600 dark:text-emerald-400'
                            : 'text-amber-600 dark:text-amber-400'
                        }`}
                      >
                        {formatCurrency(p.amount)}
                      </div>
                      <div className="text-[9px] font-bold text-surface-400 uppercase">
                        {isReversed ? statusLabel : isPaid ? 'Settled' : isUpiPending ? 'Pending Verif' : isChequePending ? 'Pending Cheque' : 'Receivable'}
                      </div>
                    </div>
                  </div>

                  <div className="flex flex-wrap items-center gap-1.5">
                    <StatusBadge status={p.payment_mode} />
                    <span
                      className={`text-[10px] font-bold px-2 py-0.5 rounded-full uppercase ${
                        isPaid
                          ? 'bg-emerald-100 text-emerald-800 dark:bg-emerald-950 dark:text-emerald-300'
                          : isUpiPending || isChequePending || p.status === 'pending'
                          ? 'bg-amber-100 text-amber-800 dark:bg-amber-950 dark:text-amber-300'
                          : p.status === 'bounced' || p.status === 'rejected'
                          ? 'bg-rose-100 text-rose-800 dark:bg-rose-950 dark:text-rose-300'
                          : 'bg-surface-200 text-surface-700 dark:bg-surface-700 dark:text-surface-300'
                      }`}
                    >
                      {statusLabel}
                    </span>
                    <span className="inline-flex items-center gap-1 text-[11px] font-medium px-2 py-0.5 rounded-lg bg-surface-100 dark:bg-surface-700 text-surface-700 dark:text-surface-300">
                      <MapPin className="h-3 w-3 text-surface-400" />
                      {routeName}
                    </span>
                    {p.worker && (
                      <span className="text-[11px] text-surface-500">• {p.worker.name}</span>
                    )}
                  </div>

                  {(p.payment_mode === 'upi' || p.payment_mode === 'cheque' || p.notes || p.invoice?.invoice_number || (p as any).invoice_number) && (
                    <div className="text-xs text-surface-600 dark:text-surface-400 break-words space-y-0.5">
                      {p.payment_mode === 'upi' && (
                        <div className="font-mono font-medium text-blue-600 dark:text-blue-400">
                          {p.reference_number ? `UPI Ref: ${p.reference_number}` : p.notes}
                        </div>
                      )}
                      {p.payment_mode === 'cheque' && (
                        <div className="font-semibold text-purple-600 dark:text-purple-400">
                          #{p.cheque_number || '—'} • {p.cheque_bank || 'Bank'} • {formatDate(p.cheque_date || p.payment_date)}
                        </div>
                      )}
                      {(p.invoice?.invoice_number || (p as any).invoice_number) && (
                        <div className="font-mono text-[11px] text-surface-500">
                          Invoice: {p.invoice?.invoice_number || (p as any).invoice_number}
                        </div>
                      )}
                      {p.payment_mode !== 'upi' && p.payment_mode !== 'cheque' && p.notes && (
                        <div>{p.notes}</div>
                      )}
                    </div>
                  )}

                  <div className="flex flex-wrap items-center gap-1.5 pt-2 border-t border-surface-100 dark:border-surface-700">
                    {(p.payment_mode === 'credit' || p.is_pending_credit) && p.status === 'pending' && (
                      <>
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
                              notes: `Credit collected for ${p.party?.name || 'Customer'}`,
                              worker_id: p.worker_id || '',
                            });
                            setModalOpen(true);
                          }}
                          className="px-2.5 py-1.5 rounded-lg bg-emerald-600 hover:bg-emerald-700 text-white text-xs font-bold flex items-center gap-1 cursor-pointer"
                        >
                          <Check className="h-3.5 w-3.5" /> Collect
                        </button>
                        {p.delivery_id && !p.delivery?.is_explicit_credit && (
                          <button
                            onClick={() =>
                              markCreditMut.mutate({
                                deliveryId: p.delivery_id!,
                                reason: 'Marked explicit Credit/Udhari from Admin Payments',
                              })
                            }
                            disabled={markCreditMut.isPending}
                            className="px-2.5 py-1.5 rounded-lg border border-amber-300 dark:border-amber-700 bg-amber-50 text-amber-800 dark:bg-amber-950/40 dark:text-amber-300 text-xs font-bold cursor-pointer"
                          >
                            Mark Credit
                          </button>
                        )}
                      </>
                    )}

                    <button
                      onClick={() => setViewingPayment(p)}
                      className="px-2.5 py-1.5 rounded-lg bg-surface-100 dark:bg-surface-700 text-surface-700 dark:text-surface-200 text-xs font-medium flex items-center gap-1 cursor-pointer"
                    >
                      <Eye className="h-3.5 w-3.5" /> Details
                    </button>

                    {isCashPending && (
                      <>
                        <button
                          onClick={() => approveCashMut.mutate(p.id)}
                          disabled={approveCashMut.isPending}
                          className="px-2.5 py-1.5 rounded-lg bg-emerald-100 text-emerald-800 dark:bg-emerald-950 dark:text-emerald-300 text-xs font-bold flex items-center gap-1 cursor-pointer"
                        >
                          <Check className="h-3.5 w-3.5" /> Approve
                        </button>
                        <button
                          onClick={() => { setRejectingUpi(p); setUpiRejectReason(''); }}
                          disabled={rejectUpiMut.isPending}
                          className="px-2.5 py-1.5 rounded-lg bg-rose-100 text-rose-800 dark:bg-rose-950 dark:text-rose-300 text-xs font-bold flex items-center gap-1 cursor-pointer"
                        >
                          <X className="h-3.5 w-3.5" /> Reject
                        </button>
                      </>
                    )}

                    {isUpiPending && (
                      <>
                        <button
                          onClick={() => verifyUpiMut.mutate(p.id)}
                          disabled={verifyUpiMut.isPending}
                          className="px-2.5 py-1.5 rounded-lg bg-emerald-100 text-emerald-800 dark:bg-emerald-950 dark:text-emerald-300 text-xs font-bold flex items-center gap-1 cursor-pointer"
                        >
                          <Check className="h-3.5 w-3.5" /> Verify
                        </button>
                        <button
                          onClick={() => { setRejectingUpi(p); setUpiRejectReason(''); }}
                          disabled={rejectUpiMut.isPending}
                          className="px-2.5 py-1.5 rounded-lg bg-rose-100 text-rose-800 dark:bg-rose-950 dark:text-rose-300 text-xs font-bold flex items-center gap-1 cursor-pointer"
                        >
                          <X className="h-3.5 w-3.5" /> Reject
                        </button>
                      </>
                    )}

                    {isChequePending && (
                      <>
                        <button
                          onClick={() => {
                            setChequeActionReason('');
                            setChequeActionTarget({ payment: p, status: 'cleared' });
                          }}
                          disabled={chequeStatusMut.isPending}
                          className="px-2.5 py-1.5 rounded-lg bg-emerald-100 text-emerald-800 dark:bg-emerald-950 dark:text-emerald-300 text-xs font-bold flex items-center gap-1 cursor-pointer"
                        >
                          <Check className="h-3.5 w-3.5" /> Clear
                        </button>
                        <button
                          onClick={() => {
                            setChequeActionReason('');
                            setChequeActionTarget({ payment: p, status: 'bounced' });
                          }}
                          disabled={chequeStatusMut.isPending}
                          className="px-2.5 py-1.5 rounded-lg bg-rose-100 text-rose-800 dark:bg-rose-950 dark:text-rose-300 text-xs font-bold flex items-center gap-1 cursor-pointer"
                        >
                          <X className="h-3.5 w-3.5" /> Bounce
                        </button>
                      </>
                    )}

                    {!p.is_pending_credit && isPaid && !isReversed && (
                      <button
                        onClick={() => { setReversingPayment(p); setReversalReason(''); }}
                        className="px-2.5 py-1.5 rounded-lg bg-amber-50 dark:bg-amber-950/40 text-amber-700 dark:text-amber-300 text-xs font-medium flex items-center gap-1 cursor-pointer"
                      >
                        <RotateCcw className="h-3.5 w-3.5" /> Reverse
                      </button>
                    )}

                    {canDelete && !p.is_pending_credit && !isGenuineSettled && (
                      <button
                        onClick={() => { setDeletingPayment(p); setDeleteReason(''); }}
                        className="px-2.5 py-1.5 rounded-lg bg-rose-50 dark:bg-rose-950/40 text-rose-600 dark:text-rose-400 text-xs font-medium flex items-center gap-1 cursor-pointer"
                      >
                        <Trash2 className="h-3.5 w-3.5" /> Delete
                      </button>
                    )}
                  </div>
                </div>
              );
            })}
          </div>

          {/* Desktop / Tablet Table */}
          <div className="hidden md:block bg-white dark:bg-surface-800 border border-surface-200 dark:border-surface-700 rounded-2xl overflow-x-auto shadow-xs">
            <table className="dt-table">
            <thead>
              <tr>
                <th>Date</th>
                <th>Party / Customer</th>
                <th>Route</th>
                <th>Mode</th>
                <th>Status</th>
                <th>Details / Instrument</th>
                <th>Worker</th>
                <th>Amount</th>
                <th className="text-right">Actions</th>
              </tr>
            </thead>
            <tbody>
              {finalFiltered.map((p) => {
                const isPaid = isRealizedPayment(p);
                const party = p.party || parties.find((x) => x.id === p.party_id || x.code === p.party_id);
                const directRoute = p.route || (p.route_id ? routes.find((r) => r.id === p.route_id) : null);
                const deliveryRoute = (p.delivery as any)?.picklist?.route || (p.delivery?.picklist?.route_id ? routes.find((r) => r.id === p.delivery?.picklist?.route_id) : null);
                const matchedRoute = directRoute || deliveryRoute;
                const routeName = matchedRoute?.name || '—';

                const isReversed = p.status === 'reversed' || p.status === 'cancelled' || p.status === 'rejected';
                const isChequePending = p.payment_mode === 'cheque' && p.status === 'pending';
                const isCashPending = isCashPendingApproval(p);
                const isUpiPending = isUpiPendingVerif(p);
                const isGenuineSettled = isPaid || p.status === 'bounced' || p.status === 'reversed';

                const statusLabel = p.is_pending_credit
                  ? (p.delivery?.is_explicit_credit ? 'Explicit Credit' : 'Unpaid Balance')
                  : isCashPending
                  ? 'Pending Approval'
                  : isUpiPending
                  ? 'Pending Verification'
                  : p.payment_mode === 'upi' && p.verification_status === 'verified'
                  ? 'Verified Online'
                  : p.status === 'rejected' || p.verification_status === 'rejected'
                  ? 'Rejected'
                  : isChequePending
                  ? 'Pending Cheque'
                  : p.status;

                return (
                  <tr key={p.id} className={isReversed ? 'opacity-60 bg-surface-50/60 dark:bg-surface-900/30' : ''}>
                    <td className="text-xs text-surface-600 dark:text-surface-400 font-medium">
                      {formatDate(p.payment_date)}
                    </td>
                    <td>
                      <div className={`font-bold ${isReversed ? 'line-through text-surface-500' : 'text-surface-900 dark:text-surface-100'}`}>
                        {party ? party.name : 'Unknown Customer'}
                      </div>
                      <div className="font-mono text-[11px] text-surface-400">{party?.code}</div>
                    </td>
                    <td>
                      <span className="inline-flex items-center gap-1 text-xs font-semibold px-2.5 py-0.5 rounded-lg bg-surface-100 dark:bg-surface-700 text-surface-700 dark:text-surface-300 border border-surface-200 dark:border-surface-600">
                        <MapPin className="h-3 w-3 text-surface-400" />
                        {routeName}
                      </span>
                    </td>
                    <td>
                      <StatusBadge status={p.payment_mode} />
                    </td>
                    <td>
                      <span
                        className={`text-[10px] font-bold px-2 py-0.5 rounded-full uppercase ${
                          isPaid
                            ? 'bg-emerald-100 text-emerald-800 dark:bg-emerald-950 dark:text-emerald-300'
                            : isUpiPending || isChequePending || p.status === 'pending'
                            ? 'bg-amber-100 text-amber-800 dark:bg-amber-950 dark:text-amber-300'
                            : p.status === 'bounced' || p.status === 'rejected'
                            ? 'bg-rose-100 text-rose-800 dark:bg-rose-950 dark:text-rose-300'
                            : 'bg-surface-200 text-surface-700 dark:bg-surface-700 dark:text-surface-300'
                        }`}
                      >
                        {statusLabel}
                      </span>
                    </td>
                    <td className="text-xs text-surface-600 dark:text-surface-400">
                      {p.payment_mode === 'upi' && (
                        <div className="font-mono font-medium text-blue-600 dark:text-blue-400">
                          {p.reference_number ? `UPI Ref: ${p.reference_number}` : p.notes || '—'}
                        </div>
                      )}
                      {p.payment_mode === 'cheque' && (
                        <div className="font-semibold text-purple-600 dark:text-purple-400">
                          #{p.cheque_number || '—'} ({p.cheque_bank || 'Bank'}) • {formatDate(p.cheque_date || p.payment_date)}
                        </div>
                      )}
                      {p.payment_mode !== 'upi' && p.payment_mode !== 'cheque' && (
                        <div>{p.notes || '—'}</div>
                      )}
                      {(p.invoice?.invoice_number || (p as any).invoice_number) && (
                        <div className="font-mono text-[10px] text-surface-400 mt-0.5">
                          Inv: {p.invoice?.invoice_number || (p as any).invoice_number}
                        </div>
                      )}
                    </td>
                    <td className="text-xs text-surface-600 dark:text-surface-400 font-medium">
                      {p.worker ? p.worker.name : '—'}
                    </td>
                    <td>
                      <div
                        className={`font-black text-sm ${
                          isReversed
                            ? 'line-through text-surface-400'
                            : isPaid
                            ? 'text-emerald-600 dark:text-emerald-400'
                            : 'text-amber-600 dark:text-amber-400'
                        }`}
                      >
                        {formatCurrency(p.amount)}
                      </div>
                      <div className="text-[9px] font-bold text-surface-400 uppercase">
                        {isReversed ? statusLabel : isPaid ? 'Settled' : isUpiPending ? 'Pending Verif' : isChequePending ? 'Pending Cheque' : 'Receivable'}
                      </div>
                    </td>
                    <td className="text-right">
                      <div className="flex items-center justify-end gap-1.5">
                        {/* Pending Credit Collection + Mark Credit Actions */}
                        {(p.payment_mode === 'credit' || p.is_pending_credit) && p.status === 'pending' && (
                          <>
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
                                  notes: `Credit collected for ${p.party?.name || 'Customer'}`,
                                  worker_id: p.worker_id || '',
                                });
                                setModalOpen(true);
                              }}
                              className="px-2.5 py-1 rounded-lg bg-emerald-600 hover:bg-emerald-700 active:bg-emerald-800 text-white text-[11px] font-bold flex items-center gap-1 cursor-pointer shadow-xs transition-colors"
                              title="Collect Payment"
                            >
                              <Check className="h-3.5 w-3.5" /> Collect
                            </button>
                            {p.delivery_id && !p.delivery?.is_explicit_credit && (
                              <button
                                onClick={() =>
                                  markCreditMut.mutate({
                                    deliveryId: p.delivery_id!,
                                    reason: 'Marked explicit Credit/Udhari from Admin Payments',
                                  })
                                }
                                disabled={markCreditMut.isPending}
                                className="px-2 py-1 rounded-lg border border-amber-300 dark:border-amber-700 bg-amber-50 hover:bg-amber-100 text-amber-800 dark:bg-amber-950/40 dark:text-amber-300 text-[10px] font-bold cursor-pointer"
                                title="Mark remaining balance as explicit Credit/Udhari"
                              >
                                Mark Credit
                              </button>
                            )}
                          </>
                        )}

                        {/* View Payment Details */}
                        <button
                          onClick={() => setViewingPayment(p)}
                          className="p-1.5 rounded-lg hover:bg-surface-100 dark:hover:bg-surface-700 text-surface-500 hover:text-surface-900 transition-colors cursor-pointer"
                          title="View Payment Details"
                        >
                          <Eye className="h-4 w-4" />
                        </button>

                        {/* Worker Cash Approval Lifecycle */}
                        {isCashPending && (
                          <>
                            <button
                              onClick={() => approveCashMut.mutate(p.id)}
                              disabled={approveCashMut.isPending}
                              className="px-2 py-1 rounded bg-emerald-100 hover:bg-emerald-200 text-emerald-800 dark:bg-emerald-950 dark:hover:bg-emerald-900 dark:text-emerald-300 text-[10px] font-bold flex items-center gap-1 cursor-pointer"
                              title="Approve Worker Cash Collection"
                            >
                              <Check className="h-3 w-3" /> Approve
                            </button>
                            <button
                              onClick={() => {
                                setRejectingUpi(p);
                                setUpiRejectReason('');
                              }}
                              disabled={rejectUpiMut.isPending}
                              className="px-2 py-1 rounded bg-rose-100 hover:bg-rose-200 text-rose-800 dark:bg-rose-950 dark:hover:bg-rose-900 dark:text-rose-300 text-[10px] font-bold flex items-center gap-1 cursor-pointer"
                              title="Reject Worker Cash Payment"
                            >
                              <X className="h-3 w-3" /> Reject
                            </button>
                          </>
                        )}

                        {/* Online / UPI Verification Lifecycle */}
                        {isUpiPending && (
                          <>
                            <button
                              onClick={() => verifyUpiMut.mutate(p.id)}
                              disabled={verifyUpiMut.isPending}
                              className="px-2 py-1 rounded bg-emerald-100 hover:bg-emerald-200 text-emerald-800 dark:bg-emerald-950 dark:hover:bg-emerald-900 dark:text-emerald-300 text-[10px] font-bold flex items-center gap-1 cursor-pointer"
                              title="Verify Online/UPI Settlement"
                            >
                              <Check className="h-3 w-3" /> Verify
                            </button>
                            <button
                              onClick={() => {
                                setRejectingUpi(p);
                                setUpiRejectReason('');
                              }}
                              disabled={rejectUpiMut.isPending}
                              className="px-2 py-1 rounded bg-rose-100 hover:bg-rose-200 text-rose-800 dark:bg-rose-950 dark:hover:bg-rose-900 dark:text-rose-300 text-[10px] font-bold flex items-center gap-1 cursor-pointer"
                              title="Reject Online/UPI Payment"
                            >
                              <X className="h-3 w-3" /> Reject
                            </button>
                          </>
                        )}

                        {/* Cheque Lifecycle: Clear or Bounce */}
                        {isChequePending && (
                          <>
                            <button
                              onClick={() => {
                                setChequeActionReason('');
                                setChequeActionTarget({ payment: p, status: 'cleared' });
                              }}
                              disabled={chequeStatusMut.isPending}
                              className="px-2 py-1 rounded bg-emerald-100 hover:bg-emerald-200 text-emerald-800 dark:bg-emerald-950 dark:hover:bg-emerald-900 dark:text-emerald-300 text-[10px] font-bold flex items-center gap-1 cursor-pointer"
                              title="Mark Cheque Cleared"
                            >
                              <Check className="h-3 w-3" /> Clear
                            </button>
                            <button
                              onClick={() => {
                                setChequeActionReason('');
                                setChequeActionTarget({ payment: p, status: 'bounced' });
                              }}
                              disabled={chequeStatusMut.isPending}
                              className="px-2 py-1 rounded bg-rose-100 hover:bg-rose-200 text-rose-800 dark:bg-rose-950 dark:hover:bg-rose-900 dark:text-rose-300 text-[10px] font-bold flex items-center gap-1 cursor-pointer"
                              title="Mark Cheque Bounced"
                            >
                              <X className="h-3 w-3" /> Bounce
                            </button>
                          </>
                        )}

                        {/* Reverse Action (Genuine Settled Financial Transactions) */}
                        {!p.is_pending_credit && isPaid && !isReversed && (
                          <button
                            onClick={() => {
                              setReversingPayment(p);
                              setReversalReason('');
                            }}
                            className="p-1.5 rounded-lg hover:bg-amber-50 dark:hover:bg-amber-950/40 text-surface-400 hover:text-amber-600 transition-colors cursor-pointer"
                            title="Reverse Payment (Audited Ledger Reversal)"
                          >
                            <RotateCcw className="h-4 w-4" />
                          </button>
                        )}

                        {/* Admin Controlled Delete (Eligible Unsettled/Erroneous Records Only) */}
                        {canDelete && !p.is_pending_credit && !isGenuineSettled && (
                          <button
                            onClick={() => {
                              setDeletingPayment(p);
                              setDeleteReason('');
                            }}
                            className="p-1.5 rounded-lg hover:bg-rose-50 dark:hover:bg-rose-950/40 text-surface-400 hover:text-rose-600 transition-colors cursor-pointer"
                            title="Delete Unsettled / Erroneous Record (Admin Only)"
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

      {/* ── RECORD PAYMENT MODAL ────────────────────────────────────────── */}
      <Modal
        open={modalOpen}
        onClose={closeModal}
        title={form.delivery_id ? "Collect Pending Credit Payment" : "Record Payment Collection"}
        footer={
          <>
            <Button variant="secondary" onClick={closeModal}>Cancel</Button>
            <Button
              loading={createMut.isPending}
              onClick={() => (document.getElementById('pay-form') as HTMLFormElement)?.requestSubmit()}
            >
              Record Payment
            </Button>
          </>
        }
      >
        <form id="pay-form" onSubmit={handleSubmit} className="space-y-3">
          {form.delivery_id && (
            <div className="flex items-center gap-2 bg-amber-50 dark:bg-amber-950/30 border border-amber-200 dark:border-amber-800/40 rounded-xl px-3 py-2.5">
              <Clock className="h-4 w-4 text-amber-600 dark:text-amber-400 flex-shrink-0" />
              <p className="text-xs text-amber-800 dark:text-amber-300 font-medium">
                Recording this collection will mark the credit payment as collected, reduce pending credit receivables, and update the party ledger.
              </p>
            </div>
          )}
          <Select
            label="Party / Customer"
            value={form.party_id}
            onChange={(e) => setForm({ ...form, party_id: e.target.value })}
            placeholder="Select customer"
            options={parties.map((p) => ({ value: p.id, label: `${p.name} (${p.code})` }))}
            required
          />
          <Select
            label="Payment Mode"
            value={form.payment_mode}
            onChange={(e) => {
              setFormError('');
              setForm({ ...form, payment_mode: e.target.value as PaymentMode });
            }}
            options={[
              { value: 'cash', label: '💵 Cash Collection' },
              { value: 'cheque', label: '🧾 Cheque Collection' },
              { value: 'upi', label: '📲 Online / UPI (Manual UTR / QR)' },
            ]}
          />
          {form.payment_mode === 'upi' && (
            <div className="space-y-2 bg-orange-50 dark:bg-orange-950/30 border border-orange-200 dark:border-orange-800/40 rounded-xl p-3">
              <Input
                label="UPI Reference / UTR Number *"
                value={form.reference_number}
                onChange={(e) => {
                  setFormError('');
                  setForm({ ...form, reference_number: e.target.value });
                }}
                placeholder="Enter UTR / transaction reference (e.g. 423512345678)"
                required
              />
              <div className="flex items-center justify-between gap-2">
                <p className="text-[11px] text-orange-700 dark:text-orange-300 font-medium">
                  Enters <strong>Pending Verification</strong> until Admin verifies bank settlement.
                </p>
                <button
                  type="button"
                  onClick={() => {
                    const selectedParty = parties.find((p) => p.id === form.party_id);
                    setUpiPartyName(selectedParty?.name || '');
                    setModalOpen(false);
                    setShowUpiQR(true);
                  }}
                  className="shrink-0 px-2.5 py-1.5 rounded-lg bg-orange-600 hover:bg-orange-700 text-white text-[11px] font-bold flex items-center gap-1 cursor-pointer"
                >
                  <Wifi className="h-3 w-3" /> Show QR
                </button>
              </div>
            </div>
          )}
          {formError && (
            <div className="p-2.5 rounded-xl bg-rose-50 dark:bg-rose-950/30 border border-rose-200 dark:border-rose-800 text-xs font-semibold text-rose-700 dark:text-rose-300">
              {formError}
            </div>
          )}
          <Input
            label="Amount Collected (₹)"
            type="number"
            step="0.01"
            value={form.amount}
            onChange={(e) => setForm({ ...form, amount: parseFloat(e.target.value) || 0 })}
            required
          />

          {form.payment_mode === 'cheque' && (
            <div className="space-y-3 bg-surface-50 dark:bg-surface-700/50 p-3 rounded-xl border border-surface-200 dark:border-surface-600">
              <Input
                label="Cheque Number"
                value={form.cheque_number}
                onChange={(e) => setForm({ ...form, cheque_number: e.target.value })}
                required
              />
              <Input
                label="Cheque Date"
                type="date"
                value={form.cheque_date}
                onChange={(e) => setForm({ ...form, cheque_date: e.target.value })}
              />
              <Input
                label="Bank Name"
                value={form.cheque_bank}
                onChange={(e) => setForm({ ...form, cheque_bank: e.target.value })}
                placeholder="e.g. HDFC Bank"
              />
            </div>
          )}

          <Select
            label="Worker (Who collected)"
            value={form.worker_id}
            onChange={(e) => setForm({ ...form, worker_id: e.target.value })}
            placeholder="Select worker (optional)"
            options={workers.map((w) => ({ value: w.id, label: w.name }))}
          />

          <Input
            label="Notes / Remarks"
            value={form.notes}
            onChange={(e) => setForm({ ...form, notes: e.target.value })}
            placeholder="Optional remarks"
          />
        </form>
      </Modal>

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

      {/* ── VIEW PAYMENT DETAILS MODAL ────────────────────────────────────── */}
      <Modal
        open={!!viewingPayment}
        onClose={() => setViewingPayment(null)}
        title="Payment Audit Details"
        footer={<Button variant="secondary" onClick={() => setViewingPayment(null)}>Close</Button>}
      >
        {viewingPayment && (
          <div className="space-y-3 text-xs">
            <div className="p-3 rounded-xl bg-surface-50 dark:bg-surface-900 border border-surface-200 dark:border-surface-700 grid grid-cols-2 gap-2">
              <div>
                <span className="text-[10px] uppercase text-surface-400 font-semibold block">Party</span>
                <span className="font-bold text-sm text-surface-900 dark:text-white">
                  {viewingPayment.party?.name || parties.find((p) => p.id === viewingPayment.party_id)?.name || 'Unknown'}
                </span>
              </div>
              <div>
                <span className="text-[10px] uppercase text-surface-400 font-semibold block">Amount</span>
                <span className="font-black text-sm text-emerald-600 dark:text-emerald-400">
                  {formatCurrency(viewingPayment.amount)}
                </span>
              </div>
              <div>
                <span className="text-[10px] uppercase text-surface-400 font-semibold block">Mode</span>
                <span className="font-semibold uppercase text-surface-800 dark:text-surface-200">{viewingPayment.payment_mode}</span>
              </div>
              <div>
                <span className="text-[10px] uppercase text-surface-400 font-semibold block">Status</span>
                <span className="font-semibold uppercase text-surface-800 dark:text-surface-200">{viewingPayment.status}</span>
              </div>
              <div>
                <span className="text-[10px] uppercase text-surface-400 font-semibold block">Payment Date</span>
                <span>{formatDate(viewingPayment.payment_date)}</span>
              </div>
              <div>
                <span className="text-[10px] uppercase text-surface-400 font-semibold block">Recorded At</span>
                <span>{formatDate(viewingPayment.created_at)}</span>
              </div>
            </div>

            {viewingPayment.payment_mode === 'upi' && (
              <div className="p-3 rounded-xl bg-blue-50/60 dark:bg-blue-950/30 border border-blue-200 dark:border-blue-900/50">
                <span className="text-[10px] uppercase text-blue-600 font-bold block">UPI Transaction Reference</span>
                <span className="font-mono text-sm font-bold text-blue-900 dark:text-blue-200">
                  {viewingPayment.reference_number || 'No reference recorded'}
                </span>
              </div>
            )}

            {viewingPayment.payment_mode === 'cheque' && (
              <div className="p-3 rounded-xl bg-purple-50/60 dark:bg-purple-950/30 border border-purple-200 dark:border-purple-900/50 space-y-1">
                <span className="text-[10px] uppercase text-purple-600 font-bold block">Cheque Instrument Details</span>
                <div className="grid grid-cols-2 gap-2">
                  <div>Number: <span className="font-mono font-bold">#{viewingPayment.cheque_number || '—'}</span></div>
                  <div>Bank: <span className="font-bold">{viewingPayment.cheque_bank || '—'}</span></div>
                  <div>Cheque Date: <span className="font-medium">{viewingPayment.cheque_date ? formatDate(viewingPayment.cheque_date) : '—'}</span></div>
                  <div>Instrument Status: <span className="font-bold uppercase">{viewingPayment.status}</span></div>
                </div>
              </div>
            )}

            {viewingPayment.status === 'reversed' && (
              <div className="p-3 rounded-xl bg-rose-50 dark:bg-rose-950/40 border border-rose-200 dark:border-rose-900 space-y-1">
                <div className="flex items-center gap-1.5 text-rose-800 dark:text-rose-300 font-bold">
                  <ShieldAlert className="h-4 w-4 text-rose-600" />
                  <span>Payment Reversed / Voided</span>
                </div>
                <div className="text-[11px] text-rose-700 dark:text-rose-300">
                  <div>Reason: <span className="font-semibold">{viewingPayment.reversal_reason || 'Not specified'}</span></div>
                  {viewingPayment.reversed_at && <div>Reversed At: {formatDate(viewingPayment.reversed_at)}</div>}
                  {viewingPayment.reversed_by && <div>Reversed By: {viewingPayment.reversed_by}</div>}
                </div>
              </div>
            )}

            <div className="text-[10px] text-surface-400 space-y-0.5 pt-1">
              <div>Payment ID: <span className="font-mono">{viewingPayment.id}</span></div>
              {viewingPayment.delivery_id && <div>Delivery ID: <span className="font-mono">{viewingPayment.delivery_id}</span></div>}
              {viewingPayment.invoice_id && <div>Invoice ID: <span className="font-mono">{viewingPayment.invoice_id}</span></div>}
              {viewingPayment.picklist_id && <div>Picklist ID: <span className="font-mono">{viewingPayment.picklist_id}</span></div>}
            </div>
          </div>
        )}
      </Modal>

      {/* ── REVERSE PAYMENT CONFIRMATION MODAL ────────────────────────────── */}
      <Modal
        open={!!reversingPayment}
        onClose={() => setReversingPayment(null)}
        title="Reverse Payment Transaction"
        footer={
          <>
            <Button variant="secondary" onClick={() => setReversingPayment(null)}>Cancel</Button>
            <Button
              variant="danger"
              loading={reverseMut.isPending}
              onClick={() => {
                if (!reversalReason.trim()) {
                  toast.error('Please provide a mandatory reason for reversing this payment');
                  return;
                }
                if (reversingPayment) {
                  reverseMut.mutate({ paymentId: reversingPayment.id, reason: reversalReason.trim() });
                }
              }}
            >
              Confirm Reversal
            </Button>
          </>
        }
      >
        {reversingPayment && (
          <div className="space-y-3 text-xs">
            <div className="p-3 rounded-xl bg-amber-50 dark:bg-amber-950/40 border border-amber-300 dark:border-amber-800 flex items-start gap-2">
              <AlertCircle className="h-5 w-5 text-amber-600 shrink-0 mt-0.5" />
              <div className="text-amber-800 dark:text-amber-300 space-y-1">
                <div className="font-bold">Append-Only Financial Reversal</div>
                <div>
                  This action does NOT delete the payment. It will mark the original transaction as reversed
                  and create an authorized double-entry reversal in the financial ledger, restoring customer receivable.
                </div>
              </div>
            </div>

            <div className="p-3 rounded-xl bg-surface-50 dark:bg-surface-900 border border-surface-200 dark:border-surface-700 grid grid-cols-2 gap-2">
              <div>
                <span className="text-[10px] text-surface-400 uppercase font-semibold">Customer</span>
                <div className="font-bold text-surface-900 dark:text-white">
                  {reversingPayment.party?.name || parties.find((p) => p.id === reversingPayment.party_id)?.name}
                </div>
              </div>
              <div>
                <span className="text-[10px] text-surface-400 uppercase font-semibold">Reversal Amount</span>
                <div className="font-black text-rose-600 dark:text-rose-400">
                  {formatCurrency(reversingPayment.amount)}
                </div>
              </div>
              <div>
                <span className="text-[10px] text-surface-400 uppercase font-semibold">Payment Mode</span>
                <div className="font-semibold uppercase">{reversingPayment.payment_mode}</div>
              </div>
              <div>
                <span className="text-[10px] text-surface-400 uppercase font-semibold">Original Date</span>
                <div>{formatDate(reversingPayment.payment_date)}</div>
              </div>
            </div>

            <div className="space-y-1">
              <label className="block text-xs font-bold text-surface-700 dark:text-surface-300">
                Mandatory Reversal Reason *
              </label>
              <textarea
                rows={3}
                placeholder="e.g. Cheque dishonored, wrong party selected, cash handover dispute..."
                value={reversalReason}
                onChange={(e) => setReversalReason(e.target.value)}
                className="w-full p-2.5 text-xs rounded-xl border border-surface-300 dark:border-surface-600 bg-white dark:bg-surface-800 text-surface-900 dark:text-white outline-none focus:ring-2 focus:ring-rose-500/30"
              />
            </div>
          </div>
        )}
      </Modal>

      {/* ── REJECT UPI PAYMENT MODAL ────────────────────────────────────── */}
      <Modal
        open={!!rejectingUpi}
        onClose={() => setRejectingUpi(null)}
        title="Reject Pending Online / UPI Payment"
        footer={
          <>
            <Button variant="secondary" onClick={() => setRejectingUpi(null)}>Cancel</Button>
            <Button
              variant="danger"
              loading={rejectUpiMut.isPending}
              onClick={() => {
                if (!upiRejectReason.trim()) {
                  toast.error('Please provide a mandatory reason for rejecting this UPI payment');
                  return;
                }
                if (rejectingUpi) {
                  rejectUpiMut.mutate({
                    paymentId: rejectingUpi.id,
                    reason: upiRejectReason.trim(),
                    mode: rejectingUpi.payment_mode,
                  });
                }
              }}
            >
              Confirm Rejection
            </Button>
          </>
        }
      >
        {rejectingUpi && (
          <div className="space-y-3 text-xs">
            <div className="p-3 rounded-xl bg-rose-50 dark:bg-rose-950/40 border border-rose-200 dark:border-rose-800 space-y-1">
              <div className="font-bold text-rose-800 dark:text-rose-300">
                UTR Not Received / Failed Verification
              </div>
              <p className="text-rose-700 dark:text-rose-300">
                Rejecting UPI {formatCurrency(rejectingUpi.amount)} (Ref: {rejectingUpi.reference_number || 'N/A'}) frees the linked invoice balance so payment can be collected cleanly.
              </p>
            </div>
            <div className="space-y-1">
              <label className="block text-xs font-bold text-surface-700 dark:text-surface-300">
                Mandatory Rejection Reason *
              </label>
              <input
                type="text"
                value={upiRejectReason}
                onChange={(e) => setUpiRejectReason(e.target.value)}
                placeholder="e.g. UTR not found in bank statement, customer transaction failed..."
                className="w-full p-2.5 text-xs rounded-xl border border-surface-300 dark:border-surface-600 bg-white dark:bg-surface-800 text-surface-900 dark:text-white outline-none focus:ring-2 focus:ring-rose-500/30"
              />
            </div>
          </div>
        )}
      </Modal>

      {/* ── DELETE PAYMENT CONFIRMATION MODAL ────────────────────────────── */}
      <Modal
        open={!!deletingPayment}
        onClose={() => setDeletingPayment(null)}
        title="Delete Payment Record"
        footer={
          <>
            <Button variant="secondary" onClick={() => setDeletingPayment(null)}>Cancel</Button>
            <Button
              variant="danger"
              loading={deleteMut.isPending}
              onClick={() => {
                if (!deleteReason.trim()) {
                  toast.error('Please provide a mandatory reason for deleting this payment');
                  return;
                }
                if (deletingPayment) {
                  deleteMut.mutate({
                    paymentId: deletingPayment.id,
                    reason: deleteReason.trim(),
                    confirmed: true,
                  });
                }
              }}
            >
              Confirm Delete
            </Button>
          </>
        }
      >
        {deletingPayment && (
          <div className="space-y-3 text-xs">
            <div className="p-3 rounded-xl bg-rose-50 dark:bg-rose-950/40 border border-rose-300 dark:border-rose-800 flex items-start gap-2">
              <AlertCircle className="h-5 w-5 text-rose-600 shrink-0 mt-0.5" />
              <div className="text-rose-800 dark:text-rose-300 space-y-1">
                <div className="font-bold">Controlled Deletion (Test / Erroneous Records Only)</div>
                <div>
                  Removes unsettled or erroneous test entries on open routes and reconciles affected
                  balances and totals. Genuine settled transactions (collected cash, cleared cheques,
                  verified UPI, or closed routes) must use Audited Reversal instead.
                </div>
              </div>
            </div>

            <div className="p-3 rounded-xl bg-surface-50 dark:bg-surface-900 border border-surface-200 dark:border-surface-700 grid grid-cols-2 gap-2">
              <div>
                <span className="text-[10px] text-surface-400 uppercase font-semibold">Customer</span>
                <div className="font-bold text-surface-900 dark:text-white">
                  {deletingPayment.party?.name || parties.find((p) => p.id === deletingPayment.party_id)?.name}
                </div>
              </div>
              <div>
                <span className="text-[10px] text-surface-400 uppercase font-semibold">Payment Amount</span>
                <div className="font-black text-rose-600 dark:text-rose-400">
                  {formatCurrency(deletingPayment.amount)}
                </div>
              </div>
              <div>
                <span className="text-[10px] text-surface-400 uppercase font-semibold">Payment Mode</span>
                <div className="font-semibold uppercase">{deletingPayment.payment_mode}</div>
              </div>
              <div>
                <span className="text-[10px] text-surface-400 uppercase font-semibold">Payment Status</span>
                <div className="font-semibold uppercase">{deletingPayment.status}</div>
              </div>
            </div>

            <div className="space-y-1">
              <label className="block text-xs font-bold text-surface-700 dark:text-surface-300">
                Mandatory Reason for Deletion *
              </label>
              <input
                type="text"
                placeholder="e.g. Test payment, clerk error, duplicate entry..."
                value={deleteReason}
                onChange={(e) => setDeleteReason(e.target.value)}
                className="w-full p-2.5 text-xs rounded-xl border border-surface-300 dark:border-surface-600 bg-white dark:bg-surface-800 text-surface-900 dark:text-white outline-none focus:ring-2 focus:ring-rose-500/30"
              />
            </div>
          </div>
        )}
      </Modal>

      {/* ── CHEQUE CLEAR / BOUNCE CONFIRMATION MODAL ─────────────────── */}
      <Modal
        open={!!chequeActionTarget}
        onClose={() => {
          if (!chequeStatusMut.isPending) {
            setChequeActionTarget(null);
            setChequeActionReason('');
          }
        }}
        title={
          chequeActionTarget?.status === 'cleared'
            ? 'Confirm Cheque Clearance'
            : 'Confirm Cheque Bounce'
        }
        footer={
          <>
            <Button
              variant="secondary"
              disabled={chequeStatusMut.isPending}
              onClick={() => {
                setChequeActionTarget(null);
                setChequeActionReason('');
              }}
            >
              Cancel
            </Button>
            <Button
              variant={chequeActionTarget?.status === 'cleared' ? 'primary' : 'danger'}
              loading={chequeStatusMut.isPending}
              onClick={() => {
                if (!chequeActionTarget) return;
                if (chequeActionTarget.status === 'bounced' && !chequeActionReason.trim()) {
                  toast.error('Please enter a reason for cheque bounce.');
                  return;
                }
                chequeStatusMut.mutate({
                  paymentId: chequeActionTarget.payment.id,
                  status: chequeActionTarget.status,
                  notes: chequeActionReason.trim() || undefined,
                });
              }}
            >
              {chequeActionTarget?.status === 'cleared' ? 'Confirm Cleared' : 'Confirm Bounced'}
            </Button>
          </>
        }
      >
        {chequeActionTarget && (
          <div className="space-y-3 text-xs">
            <div className="p-3 rounded-xl bg-surface-50 dark:bg-surface-900 border border-surface-200 dark:border-surface-700 grid grid-cols-2 gap-2">
              <div>
                <span className="text-[10px] text-surface-400 uppercase font-semibold">Party</span>
                <div className="font-bold text-surface-900 dark:text-white">
                  {chequeActionTarget.payment.party?.name ||
                    parties.find((p) => p.id === chequeActionTarget.payment.party_id)?.name ||
                    'Customer'}
                </div>
              </div>
              <div>
                <span className="text-[10px] text-surface-400 uppercase font-semibold">Amount</span>
                <div className="font-black text-surface-900 dark:text-white">
                  {formatCurrency(chequeActionTarget.payment.amount)}
                </div>
              </div>
              <div>
                <span className="text-[10px] text-surface-400 uppercase font-semibold">Cheque # &amp; Bank</span>
                <div className="font-semibold text-purple-600 dark:text-purple-400">
                  #{chequeActionTarget.payment.cheque_number || '—'} ({chequeActionTarget.payment.cheque_bank || 'Bank'})
                </div>
              </div>
              <div>
                <span className="text-[10px] text-surface-400 uppercase font-semibold">Cheque Date / Invoice</span>
                <div className="font-medium text-surface-700 dark:text-surface-300">
                  {formatDate(chequeActionTarget.payment.cheque_date || chequeActionTarget.payment.payment_date)}
                  {(chequeActionTarget.payment.invoice?.invoice_number || (chequeActionTarget.payment as any).invoice_number) &&
                    ` • ${chequeActionTarget.payment.invoice?.invoice_number || (chequeActionTarget.payment as any).invoice_number}`}
                </div>
              </div>
            </div>

            <div className="space-y-1">
              <label className="block text-xs font-bold text-surface-700 dark:text-surface-300">
                {chequeActionTarget.status === 'bounced'
                  ? 'Bounce Reason *'
                  : 'Clearance Note (Optional)'}
              </label>
              <input
                type="text"
                placeholder={
                  chequeActionTarget.status === 'bounced'
                    ? 'e.g. Insufficient funds, signature mismatch...'
                    : 'e.g. Credited in HDFC statement'
                }
                value={chequeActionReason}
                onChange={(e) => setChequeActionReason(e.target.value)}
                className="w-full p-2.5 text-xs rounded-xl border border-surface-300 dark:border-surface-600 bg-white dark:bg-surface-800 text-surface-900 dark:text-white outline-none focus:ring-2 focus:ring-purple-500/30"
              />
            </div>
          </div>
        )}
      </Modal>
    </div>
  );
}
