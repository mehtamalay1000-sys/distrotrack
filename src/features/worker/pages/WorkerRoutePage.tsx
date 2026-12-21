import { useAuth } from '@/app/AuthProvider';
import { useQuery, useMutation, useQueryClient } from '@tanstack/react-query';
import { QK } from '@/lib/queryKeys';
import { useNavigate } from 'react-router-dom';
import { toast } from 'sonner';
import {
  Play,
  Square,
  ChevronRight,
  CheckCircle2,
  Clock,
  AlertCircle,
  Loader2,
  Package,
  AlertTriangle,
  RotateCcw,
  Boxes,
  ArrowRight,
  IndianRupee,
  Receipt,
  Wallet,
  Pencil,
  ChevronDown,
  ChevronUp,
} from 'lucide-react';
import {
  getWorkerTodayRoute,
  getRouteDeliveries,
  startRoute,
  getRouteStockCheck,
  submitRouteCheckin,
  collectRemainingCash,
} from '../services/workerRouteService';
import { createPayment, workerEditPayment, workerUndoPayment } from '@/features/payments/services/paymentService';
import { getOfficialProductName } from '@/features/products/data/productMaster';
import { formatCurrency } from '@/shared/utils/format';
import { supabase } from '@/lib/supabase';
import type { Delivery, Payment, PaymentMode, RouteReturnItemInput } from '@/lib/database.types';
import { useState } from 'react';

interface RouteExpenseItem {
  id: string;
  category: string;
  amount: string;
  notes: string;
}

interface ItemReturnEntry {
  returned_qty: number;
  damaged_warehouse_qty: number;
}

export function WorkerRoutePage() {
  const { profile } = useAuth();
  const navigate = useNavigate();
  const qc = useQueryClient();
  const workerId = profile?.worker_id || profile?.id || '';
  const workerName = profile?.full_name || '';

  // Modals state
  const [showCheckIn, setShowCheckIn] = useState(false);
  const [checkInStep, setCheckInStep] = useState<'stock' | 'finance'>('stock');

  // Stock check-in state (NO PIN REQUIRED)
  const [returnEntries, setReturnEntries] = useState<Record<string, ItemReturnEntry>>({});
  const [adjustmentReason, setAdjustmentReason] = useState('');

  // Financial check-in state (NO PIN REQUIRED)
  const [actualCashHandedOver, setActualCashHandedOver] = useState<string>('');
  const [cashDiscrepancyReason, setCashDiscrepancyReason] = useState<string>('');

  // Bulk cash collection state
  const [showBulkCashModal, setShowBulkCashModal] = useState(false);
  const [selectedBulkIds, setSelectedBulkIds] = useState<string[]>([]);
  const [confirmCashReceived, setConfirmCashReceived] = useState(false);
  const [bulkIdempotencyKey, setBulkIdempotencyKey] = useState('');

  // Inline route payment correction state
  const [expandedDeliveryId, setExpandedDeliveryId] = useState<string | null>(null);
  const [undoTarget, setUndoTarget] = useState<{ payment: Payment; partyName: string } | null>(null);
  const [undoReason, setUndoReason] = useState('');
  const [payModal, setPayModal] = useState<{
    mode: 'edit' | 'collect';
    payment?: Payment;
    delivery: Delivery;
  } | null>(null);
  const [payForm, setPayForm] = useState({
    amount: 0,
    payment_mode: 'cash' as 'cash' | 'cheque' | 'upi',
    reference_number: '',
    cheque_number: '',
    cheque_bank: '',
    notes: '',
  });
  const [payFormError, setPayFormError] = useState('');

  // Expenses state
  const [expenseItems, setExpenseItems] = useState<RouteExpenseItem[]>([
    { id: '1', category: 'Tea & Refreshment', amount: '', notes: '' },
  ]);

  const addExpenseRow = () => {
    setExpenseItems((prev) => [
      ...prev,
      { id: Date.now().toString(), category: 'Fuel & Vehicle', amount: '', notes: '' },
    ]);
  };

  const removeExpenseRow = (id: string) => {
    if (expenseItems.length > 1) {
      setExpenseItems((prev) => prev.filter((i) => i.id !== id));
    } else {
      setExpenseItems([{ id: '1', category: 'Tea & Refreshment', amount: '', notes: '' }]);
    }
  };

  const updateExpenseRow = (id: string, field: keyof RouteExpenseItem, value: string) => {
    setExpenseItems((prev) =>
      prev.map((i) => (i.id === id ? { ...i, [field]: value } : i))
    );
  };

  const { data: picklist, isLoading: plLoading } = useQuery({
    queryKey: ['worker-today-route', workerId, workerName],
    queryFn: () => getWorkerTodayRoute(workerId, workerName),
    // Only fetch after profile is fully resolved; workerId derived from profile.id
    enabled: !!workerId && !!profile,
    refetchInterval: 30_000,
    // Do NOT set staleTime here — if staleTime > 0, invalidateQueries won't trigger
    // a real refetch after startRoute. We need the data to refresh immediately.
  });

  const { data: deliveries = [], isLoading: delLoading } = useQuery({
    queryKey: ['worker-route-deliveries', picklist?.id],
    queryFn: () => getRouteDeliveries(picklist!.id),
    enabled: !!picklist?.id,
  });

  // Query authoritative ledger stock for the picklist when closing route
  const {
    data: stockCheck,
    isLoading: stockLoading,
    isFetching: stockFetching,
    isError: stockError,
    refetch: refetchStock,
  } = useQuery({
    queryKey: ['route-stock-check', picklist?.id],
    queryFn: () => getRouteStockCheck(picklist!.id),
    enabled: !!picklist?.id && showCheckIn,
  });

  // Query authoritative route financial breakdown
  const {
    data: routeFinances,
    isLoading: financesLoading,
    isFetching: financesFetching,
    isError: financesError,
    refetch: refetchFinances,
  } = useQuery({
    queryKey: ['route-financial-breakdown', picklist?.id],
    queryFn: async () => {
      if (!picklist?.id) return { cash: 0, upi: 0, cheque: 0, credit: 0 };
      const { data: payments = [] } = await supabase
        .from('payments')
        .select('*')
        .or(`collected_picklist_id.eq.${picklist.id},and(collected_picklist_id.is.null,picklist_id.eq.${picklist.id})`)
        .not('status', 'in', '("reversed","bounced","cancelled","rejected")');

      const cash = (payments || [])
        .filter((p: any) =>
          p.payment_mode === 'cash' &&
          (p.status === 'collected' || p.status === 'cleared') &&
          (p.verification_status || 'not_required') !== 'rejected' &&
          (p.collection_scope || 'unspecified') !== 'prior_outstanding' &&
          (p.received_by_worker_id != null || (p.received_by_worker_id == null && p.recorded_by_user_id == null))
        )
        .reduce((sum: number, p: any) => sum + Number(p.amount || 0), 0);
      const upi = (payments || [])
        .filter((p: any) => p.payment_mode === 'upi' && (p.verification_status || 'not_required') !== 'rejected')
        .reduce((sum: number, p: any) => sum + Number(p.amount || 0), 0);
      const cheque = (payments || [])
        .filter((p: any) => p.payment_mode === 'cheque' && (p.status === 'pending' || p.status === 'cleared'))
        .reduce((sum: number, p: any) => sum + Number(p.amount || 0), 0);

      const { data: dels = [] } = await supabase
        .from('deliveries')
        .select('delivered_amount, collected_amount')
        .eq('picklist_id', picklist.id)
        .in('status', ['delivered', 'partial']);

      const credit = (dels || []).reduce(
        (sum: number, d: any) =>
          sum + Math.max(0, Number(d.delivered_amount || 0) - Number(d.collected_amount || 0)),
        0
      );

      return { cash, upi, cheque, credit };
    },
    enabled: !!picklist?.id && showCheckIn,
  });

  const startMut = useMutation({
    mutationFn: async () => {
      await startRoute(picklist!.id, workerId, workerName);
    },
    onSuccess: async () => {
      // Force immediate refetch — refetchType: 'all' bypasses staleTime checks
      await Promise.all([
        qc.invalidateQueries({ queryKey: ['worker-today-route'], refetchType: 'all' }),
        qc.invalidateQueries({ queryKey: ['worker-route-deliveries'], refetchType: 'all' }),
        qc.invalidateQueries({ queryKey: QK.masterOperations }),
        qc.invalidateQueries({ queryKey: QK.masterAllWorkers }),
        qc.invalidateQueries({ queryKey: QK.picklists }),
      ]);
      toast.success('Route started! Stock loaded onto vehicle.');
    },
    onError: (e: Error) => toast.error(e.message),
  });

  const closeRouteMut = useMutation({
    mutationFn: async () => {
      if (!picklist) throw new Error('Missing picklist data');
      if (!stockCheck) throw new Error('Missing stock check data');

      // 1. Build return items payload
      const returnPayload: RouteReturnItemInput[] = stockCheck.items.map((item) => {
        const entry = returnEntries[item.product_id] || {
          returned_qty: item.expected_vehicle_qty,
          damaged_warehouse_qty: 0,
        };

        const ret = entry.returned_qty;
        const dam = entry.damaged_warehouse_qty;
        const diff = item.expected_vehicle_qty - (ret + dam);

        return {
          product_id: item.product_id,
          sku: item.sku,
          returned_qty: ret,
          damaged_warehouse_qty: dam,
          reason: diff !== 0 ? adjustmentReason || 'Check-in discrepancy reported' : undefined,
        };
      });

      // 2. Format valid route expenses
      const validExpenses = expenseItems
        .filter((i) => parseFloat(i.amount) > 0)
        .map((i) => ({
          category: i.category,
          amount: parseFloat(i.amount),
          description: i.notes || `${i.category} for ${picklist?.route?.name || 'Route'}`,
        }));

      // 3. Calculate expected cash and net expected cash
      const expectedCashAmt = Number(routeFinances?.cash || 0);
      const totalExpensesAmt = validExpenses.reduce((s, i) => s + i.amount, 0);
      const netExpectedCash = Math.max(0, expectedCashAmt - totalExpensesAmt);
      const actualCashNum = actualCashHandedOver === '' ? netExpectedCash : parseFloat(actualCashHandedOver) || 0;

      // 4. Submit route check-in via server-authoritative RPC (NO ADMIN PIN REQUIRED)
      const res = await submitRouteCheckin({
        picklistId: picklist.id,
        workerId,
        returnItems: returnPayload,
        actualCash: actualCashNum,
        expenses: validExpenses,
        stockReason: adjustmentReason || undefined,
        cashReason: cashDiscrepancyReason || undefined,
      });

      return res;
    },
    onSuccess: (data) => {
      qc.invalidateQueries({ queryKey: ['worker-today-route'] });
      qc.invalidateQueries({ queryKey: ['worker-recent-routes'] });
      qc.invalidateQueries({ queryKey: ['worker-performance-metrics'] });
      qc.invalidateQueries({ queryKey: ['worker-expenses'] });
      qc.invalidateQueries({ queryKey: ['expenses'] });
      qc.invalidateQueries({ queryKey: ['picklists'] });
      qc.invalidateQueries({ queryKey: ['payments'] });
      qc.invalidateQueries({ queryKey: QK.masterOperations });
      qc.invalidateQueries({ queryKey: QK.masterAllWorkers });
      qc.invalidateQueries({ queryKey: QK.picklists });
      setShowCheckIn(false);

      if (data?.requires_admin_review || data?.status === 'pending_reconciliation') {
        toast.info('Route submitted for Admin/Master review. Field work completed.');
      } else {
        toast.success('Route closed: Physical stock & finances successfully reconciled!');
      }
      navigate('/w');
    },
    onError: (e: Error) => toast.error(e.message),
  });

  const bulkCashMut = useMutation({
    mutationFn: async () => {
      if (!picklist) throw new Error('Missing picklist');
      return await collectRemainingCash({
        picklistId: picklist.id,
        deliveryIds: selectedBulkIds,
        confirmCashReceived,
        idempotencyKey: bulkIdempotencyKey,
      });
    },
    onSuccess: async (res) => {
      setShowBulkCashModal(false);
      setConfirmCashReceived(false);
      setSelectedBulkIds([]);
      await Promise.all([
        qc.invalidateQueries({ queryKey: ['worker-today-route'], refetchType: 'all' }),
        qc.invalidateQueries({ queryKey: ['worker-route-deliveries'], refetchType: 'all' }),
        qc.invalidateQueries({ queryKey: ['worker-payments'] }),
        qc.invalidateQueries({ queryKey: ['worker-performance-metrics'] }),
        qc.invalidateQueries({ queryKey: ['route-financial-breakdown'] }),
        qc.invalidateQueries({ queryKey: QK.payments }),
        qc.invalidateQueries({ queryKey: QK.deliveries }),
        qc.invalidateQueries({ queryKey: QK.parties }),
        qc.invalidateQueries({ queryKey: QK.routes }),
        qc.invalidateQueries({ queryKey: QK.picklists }),
        qc.invalidateQueries({ queryKey: ['route-profitability'] }),
        qc.invalidateQueries({ queryKey: QK.pendingCollections }),
        qc.invalidateQueries({ queryKey: QK.dashboardStats }),
        qc.invalidateQueries({ queryKey: QK.masterOperations }),
        qc.invalidateQueries({ queryKey: QK.masterKpisAny }),
      ]);
      toast.success(
        `Collected ${formatCurrency(res.total_collected_amount)} across ${res.collected_count} party(ies).`
      );
    },
    onError: (e: Error) => toast.error(e.message),
  });

  const invalidateActiveRouteCaches = async () => {
    await Promise.all([
      qc.invalidateQueries({ queryKey: ['worker-today-route'], refetchType: 'all' }),
      qc.invalidateQueries({ queryKey: ['worker-route-deliveries'], refetchType: 'all' }),
      qc.invalidateQueries({ queryKey: ['worker-payments'] }),
      qc.invalidateQueries({ queryKey: ['worker-performance-metrics'] }),
      qc.invalidateQueries({ queryKey: ['route-financial-breakdown'] }),
      qc.invalidateQueries({ queryKey: QK.payments }),
      qc.invalidateQueries({ queryKey: QK.deliveries }),
      qc.invalidateQueries({ queryKey: QK.parties }),
      qc.invalidateQueries({ queryKey: QK.routes }),
      qc.invalidateQueries({ queryKey: QK.picklists }),
      qc.invalidateQueries({ queryKey: ['route-profitability'] }),
      qc.invalidateQueries({ queryKey: QK.pendingCollections }),
      qc.invalidateQueries({ queryKey: QK.dashboardStats }),
      qc.invalidateQueries({ queryKey: QK.masterOperations }),
      qc.invalidateQueries({ queryKey: QK.masterKpisAny }),
    ]);
  };

  const inlinePayMut = useMutation({
    mutationFn: async () => {
      if (!payModal) throw new Error('Missing payment context');
      if (!payForm.amount || payForm.amount <= 0) {
        throw new Error('Amount must be greater than zero');
      }
      if (payForm.payment_mode === 'upi' && !payForm.reference_number.trim()) {
        throw new Error('UPI Reference / UTR number is required');
      }
      if (payForm.payment_mode === 'cheque' && !payForm.cheque_number.trim()) {
        throw new Error('Cheque number is required');
      }
      if (payModal.mode === 'edit' && payModal.payment) {
        return await workerEditPayment({
          paymentId: payModal.payment.id,
          amount: payForm.amount,
          payment_mode: payForm.payment_mode,
          reference_number: payForm.reference_number,
          cheque_number: payForm.cheque_number,
          cheque_bank: payForm.cheque_bank,
          notes: payForm.notes,
          reason: 'Worker edited payment from active route',
        });
      }
      return await createPayment({
        party_id: payModal.delivery.party_id,
        delivery_id: payModal.delivery.id,
        invoice_id: payModal.delivery.invoice_id || undefined,
        picklist_id: picklist?.id,
        route_id: picklist?.route_id || undefined,
        worker_id: workerId,
        amount: payForm.amount,
        payment_mode: payForm.payment_mode as PaymentMode,
        reference_number: payForm.payment_mode === 'upi' ? payForm.reference_number.trim() : undefined,
        cheque_number: payForm.payment_mode === 'cheque' ? payForm.cheque_number.trim() : undefined,
        cheque_bank: payForm.payment_mode === 'cheque' ? payForm.cheque_bank.trim() || undefined : undefined,
        notes: payForm.notes.trim() || undefined,
      });
    },
    onSuccess: async () => {
      await invalidateActiveRouteCaches();
      toast.success(
        payModal?.mode === 'edit'
          ? 'Payment updated and route balances refreshed'
          : 'Payment recorded and route balances refreshed'
      );
      setPayModal(null);
      setPayFormError('');
    },
    onError: (e: Error) => {
      setPayFormError(e.message);
      toast.error(e.message);
    },
  });

  const inlineUndoMut = useMutation({
    mutationFn: async () => {
      if (!undoTarget) throw new Error('Missing payment');
      return await workerUndoPayment(
        undoTarget.payment.id,
        undoReason.trim() || 'Worker undo payment from active route'
      );
    },
    onSuccess: async () => {
      await invalidateActiveRouteCaches();
      toast.success('Payment undone and outstanding balance restored');
      setUndoTarget(null);
      setUndoReason('');
    },
    onError: (e: Error) => toast.error(e.message),
  });

  const handleOpenCheckIn = () => {
    // Check if any deliveries remain unresolved
    const unresolved = deliveries.filter(
      (d) => d.status === 'pending' || d.status === 'out_for_delivery'
    );
    if (unresolved.length > 0) {
      toast.error(
        `Cannot end route: ${unresolved.length} delivery(ies) are still unresolved. Mark them delivered or refused first.`
      );
      return;
    }

    setShowCheckIn(true);
    setCheckInStep('stock');
    refetchStock();
    refetchFinances();
  };

  // Helper for return item entry
  const getEntry = (productId: string, defaultExpected = 0): ItemReturnEntry => {
    return (
      returnEntries[productId] || {
        returned_qty: defaultExpected,
        damaged_warehouse_qty: 0,
      }
    );
  };

  const updateEntry = (productId: string, patch: Partial<ItemReturnEntry>) => {
    setReturnEntries((prev) => ({
      ...prev,
      [productId]: {
        ...getEntry(productId),
        ...patch,
      },
    }));
  };

  // Calculate total discrepancy across all items in stockCheck
  const computeDiscrepancy = () => {
    if (!stockCheck?.items) return { totalDiff: 0, hasDiscrepancy: false, discrepantCount: 0 };
    let totalDiff = 0;
    let discrepantCount = 0;
    for (const item of stockCheck.items) {
      const entry = getEntry(item.product_id, item.expected_vehicle_qty);
      const diff = item.expected_vehicle_qty - (entry.returned_qty + entry.damaged_warehouse_qty);
      if (diff !== 0) {
        totalDiff += diff;
        discrepantCount++;
      }
    }
    return { totalDiff, hasDiscrepancy: discrepantCount > 0, discrepantCount };
  };

  const { totalDiff, hasDiscrepancy, discrepantCount } = computeDiscrepancy();

  // Financial reconciliation calculations
  const isCheckInLoading = stockLoading || stockFetching || financesLoading || financesFetching;
  const hasCheckInDataError =
    stockError || financesError || (!isCheckInLoading && (!stockCheck || !routeFinances));
  const canSubmitCheckIn = !isCheckInLoading && !hasCheckInDataError && !!stockCheck && !!routeFinances;

  const expectedCashAmt = Number(routeFinances?.cash || 0);
  const expectedUpiAmt = Number(routeFinances?.upi || 0);
  const expectedChequeAmt = Number(routeFinances?.cheque || 0);
  const expectedCreditAmt = Number(routeFinances?.credit || 0);
  const totalRouteExpenses = expenseItems
    .filter((i) => parseFloat(i.amount) > 0)
    .reduce((s, i) => s + (parseFloat(i.amount) || 0), 0);
  const netExpectedCash = Math.max(0, expectedCashAmt - totalRouteExpenses);
  const enteredActualCash =
    actualCashHandedOver === '' ? netExpectedCash : parseFloat(actualCashHandedOver) || 0;
  const cashDiscrepancy = enteredActualCash - netExpectedCash;
  const hasCashDiscrepancy = Math.abs(cashDiscrepancy) > 0.01;


  if (plLoading || delLoading) {
    return (
      <div className="flex items-center justify-center h-64">
        <Loader2 className="h-6 w-6 animate-spin text-blue-500" />
      </div>
    );
  }

  if (!picklist) {
    return (
      <div className="p-4 flex flex-col items-center justify-center h-64 text-center">
        <Package className="h-10 w-10 text-surface-300 dark:text-surface-600 mb-3" />
        <h2 className="text-sm font-semibold text-surface-900 dark:text-white">No Active Route</h2>
        <p className="text-xs text-surface-500 dark:text-surface-400 mt-1">
          No route has been assigned to you yet.
        </p>
      </div>
    );
  }

  const completed = deliveries.filter(
    (d) => d.status === 'delivered' || d.status === 'partial' || d.status === 'refused'
  ).length;
  const total = deliveries.length;
  const isStarted = picklist.status === 'in_progress';
  const isRouteUnsubmitted =
    picklist.status !== 'completed' &&
    picklist.status !== 'pending_reconciliation' &&
    picklist.financial_reconciliation_status !== 'reconciled';
  const allDone = completed === total && total > 0;

  // Eligible pending/out_for_delivery deliveries for "Complete Remaining Deliveries — Cash"
  const eligibleBulkDeliveries = deliveries.filter((d) => {
    if (d.status !== 'pending' && d.status !== 'out_for_delivery') return false;
    const sapPayable = Number(d.invoice?.net_amount ?? d.total_amount ?? 0);
    if (sapPayable <= 0) return false;
    if (d.is_explicit_credit || d.payment_mode === 'credit') return false;
    if (Number(d.collected_amount || 0) > 0) return false;
    const activePays = (d.payments || []).filter(
      (p) =>
        !['reversed', 'cancelled', 'rejected', 'bounced'].includes(p.status) &&
        p.verification_status !== 'rejected'
    );
    return activePays.length === 0;
  });
  const eligibleBulkTotal = eligibleBulkDeliveries.reduce(
    (sum, d) => sum + Number(d.invoice?.net_amount ?? d.total_amount ?? 0),
    0
  );
  const selectedBulkDeliveries = eligibleBulkDeliveries.filter((d) =>
    selectedBulkIds.includes(d.id)
  );
  const selectedBulkTotal = selectedBulkDeliveries.reduce(
    (sum, d) => sum + Number(d.invoice?.net_amount ?? d.total_amount ?? 0),
    0
  );

  const openBulkCashModal = () => {
    setSelectedBulkIds(eligibleBulkDeliveries.map((d) => d.id));
    setConfirmCashReceived(false);
    setBulkIdempotencyKey(`bulk_${picklist.id}_${Date.now()}`);
    setShowBulkCashModal(true);
  };

  // Elapsed time
  let elapsed = '';
  if (picklist.started_at) {
    const diff = Date.now() - new Date(picklist.started_at).getTime();
    const hours = Math.floor(diff / 3600000);
    const mins = Math.floor((diff % 3600000) / 60000);
    elapsed = hours > 0 ? `${hours}h ${mins}m` : `${mins}m`;
  }

  const getStatusIcon = (d: Delivery) => {
    if (d.status === 'delivered') return <CheckCircle2 className="h-5 w-5 text-emerald-500" />;
    if (d.status === 'partial') return <AlertCircle className="h-5 w-5 text-amber-500" />;
    if (d.status === 'refused') return <RotateCcw className="h-5 w-5 text-rose-500" />;
    if (d.status === 'out_for_delivery') return <ChevronRight className="h-5 w-5 text-blue-500" />;
    return <Clock className="h-5 w-5 text-surface-400" />;
  };

  return (
    <div className="p-4 space-y-4 max-w-lg mx-auto pb-12">
      {/* Route header */}
      <div className="bg-white dark:bg-surface-800 border border-surface-200 dark:border-surface-700 rounded-xl p-4">
        <div className="flex items-center justify-between mb-3">
          <div>
            <span className="text-xs font-semibold uppercase tracking-wider text-surface-400">
              Assigned Route
            </span>
            <h1 className="text-base font-bold text-surface-900 dark:text-white">
              {picklist.route ? picklist.route.name : 'Daily Delivery Route'}
            </h1>
            <p className="text-xs text-surface-500 dark:text-surface-400">
              Picklist #{picklist.picklist_number}
            </p>
          </div>
          <span
            className={`text-xs px-2.5 py-1 rounded-full font-semibold ${
              isStarted
                ? 'bg-blue-100 text-blue-700 dark:bg-blue-950 dark:text-blue-300'
                : 'bg-surface-100 text-surface-600 dark:bg-surface-700 dark:text-surface-300'
            }`}
          >
            {isStarted ? 'In Progress' : 'Not Started'}
          </span>
        </div>

        {/* Progress bar */}
        <div className="space-y-1 mb-4">
          <div className="flex justify-between text-xs text-surface-500 dark:text-surface-400">
            <span>Progress ({completed}/{total} deliveries)</span>
            <span>{total > 0 ? Math.round((completed / total) * 100) : 0}%</span>
          </div>
          <div className="w-full bg-surface-100 dark:bg-surface-700 h-2 rounded-full overflow-hidden">
            <div
              className="bg-emerald-500 h-full rounded-full transition-all duration-300"
              style={{ width: `${total > 0 ? (completed / total) * 100 : 0}%` }}
            />
          </div>
        </div>

        {/* Action button */}
        {!isStarted ? (
          <button
            onClick={() => startMut.mutate()}
            disabled={startMut.isPending}
            className="w-full py-3 rounded-xl font-semibold text-sm text-white bg-blue-600 hover:bg-blue-700 active:bg-blue-800 disabled:opacity-50 transition-colors flex items-center justify-center gap-2 cursor-pointer shadow-md"
          >
            {startMut.isPending ? (
              <>
                <Loader2 className="h-4 w-4 animate-spin" /> Loading Stock onto Truck...
              </>
            ) : (
              <>
                <Play className="h-4 w-4" /> Start Route (Load Stock)
              </>
            )}
          </button>
        ) : (
          <div className="space-y-2 pt-2 border-t border-surface-100 dark:border-surface-700">
            <div className="flex items-center justify-between">
              <div className="flex items-center gap-2 text-xs text-surface-500">
                <Clock className="h-3.5 w-3.5 text-blue-500" />
                <span>Elapsed: {elapsed || 'Just started'}</span>
              </div>
              <button
                onClick={handleOpenCheckIn}
                className={`px-4 py-2 rounded-lg font-semibold text-xs transition-colors flex items-center gap-1.5 cursor-pointer ${
                  allDone
                    ? 'bg-emerald-600 text-white hover:bg-emerald-700 shadow-xs'
                    : 'bg-surface-100 dark:bg-surface-700 text-surface-700 dark:text-surface-300 hover:bg-surface-200'
                }`}
              >
                <Square className="h-3.5 w-3.5" /> End Route & Check-in
              </button>
            </div>

            {isRouteUnsubmitted && (
              <div className="space-y-1">
                <button
                  type="button"
                  onClick={openBulkCashModal}
                  disabled={bulkCashMut.isPending || eligibleBulkDeliveries.length === 0}
                  className={`w-full py-2.5 px-3 rounded-xl font-bold text-xs transition-colors flex items-center justify-center gap-2 ${
                    eligibleBulkDeliveries.length > 0
                      ? 'text-white bg-emerald-600 hover:bg-emerald-700 active:bg-emerald-800 cursor-pointer shadow-xs'
                      : 'text-surface-500 dark:text-surface-400 bg-surface-100 dark:bg-surface-700/70 border border-surface-200 dark:border-surface-600 cursor-not-allowed'
                  } disabled:opacity-60`}
                >
                  <Wallet className="h-4 w-4" />
                  {eligibleBulkDeliveries.length > 0
                    ? `Complete Remaining Deliveries — Cash (${eligibleBulkDeliveries.length} • ${formatCurrency(eligibleBulkTotal)})`
                    : 'Complete Remaining Deliveries — Cash (0 eligible)'}
                </button>
                {eligibleBulkDeliveries.length === 0 && (
                  <p className="text-[10px] text-center text-surface-500 dark:text-surface-400">
                    All pending deliveries on this route have already been completed or handled.
                  </p>
                )}
              </div>
            )}
          </div>
        )}
      </div>

      {/* ── BULK CASH COLLECTION CONFIRMATION MODAL ─────────────────── */}
      {showBulkCashModal && (
        <div className="fixed inset-0 z-50 bg-black/60 backdrop-blur-xs flex items-end sm:items-center justify-center p-0 sm:p-4">
          <div className="bg-white dark:bg-surface-800 border border-surface-200 dark:border-surface-700 rounded-t-3xl sm:rounded-2xl w-full max-w-md max-h-[85vh] flex flex-col shadow-2xl overflow-hidden">
            <div className="p-4 border-b border-surface-200 dark:border-surface-700 flex items-center justify-between bg-emerald-50 dark:bg-emerald-950/30">
              <div className="flex items-center gap-2">
                <div className="h-8 w-8 rounded-lg bg-emerald-600 text-white flex items-center justify-center">
                  <Wallet className="h-4 w-4" />
                </div>
                <div>
                  <h3 className="text-sm font-bold text-surface-900 dark:text-white">
                    Complete Remaining Deliveries — Cash
                  </h3>
                  <p className="text-[11px] text-surface-500 dark:text-surface-400">
                    Completes pending deliveries in full as cash. Deselect any party whose goods were not delivered.
                  </p>
                </div>
              </div>
              <button
                type="button"
                onClick={() => setShowBulkCashModal(false)}
                className="p-1 text-surface-400 hover:text-surface-600 text-sm font-bold cursor-pointer"
              >
                ✕
              </button>
            </div>

            <div className="p-4 overflow-y-auto space-y-2 flex-1">
              {eligibleBulkDeliveries.map((d) => {
                const checked = selectedBulkIds.includes(d.id);
                const amt = Number(d.invoice?.net_amount ?? d.total_amount ?? 0);
                return (
                  <label
                    key={d.id}
                    className={`flex items-center justify-between gap-3 p-2.5 rounded-xl border cursor-pointer transition-colors ${
                      checked
                        ? 'bg-emerald-50/70 dark:bg-emerald-950/20 border-emerald-300 dark:border-emerald-800'
                        : 'bg-surface-50 dark:bg-surface-900/40 border-surface-200 dark:border-surface-700 opacity-70'
                    }`}
                  >
                    <div className="flex items-center gap-2.5 min-w-0">
                      <input
                        type="checkbox"
                        checked={checked}
                        onChange={(e) => {
                          if (e.target.checked) {
                            setSelectedBulkIds((prev) => [...prev, d.id]);
                          } else {
                            setSelectedBulkIds((prev) => prev.filter((id) => id !== d.id));
                          }
                        }}
                        className="h-4 w-4 rounded border-surface-300 text-emerald-600 focus:ring-emerald-500"
                      />
                      <div className="min-w-0">
                        <div className="text-xs font-bold text-surface-900 dark:text-white truncate">
                          {d.party?.name || 'Customer'}
                        </div>
                        <div className="text-[10px] text-surface-500 dark:text-surface-400 font-mono">
                          {d.invoice?.invoice_number ? `Inv #${d.invoice.invoice_number}` : d.party?.code}
                        </div>
                      </div>
                    </div>
                    <span className="text-xs font-black text-emerald-700 dark:text-emerald-400 flex-shrink-0">
                      {formatCurrency(amt)}
                    </span>
                  </label>
                );
              })}
            </div>

            <div className="p-4 border-t border-surface-200 dark:border-surface-700 bg-surface-50 dark:bg-surface-900/50 space-y-3">
              <div className="flex items-center justify-between text-xs">
                <span className="font-semibold text-surface-600 dark:text-surface-300">
                  Selected ({selectedBulkDeliveries.length} parties)
                </span>
                <span className="text-base font-black text-emerald-700 dark:text-emerald-400">
                  {formatCurrency(selectedBulkTotal)}
                </span>
              </div>

              <label className="flex items-start gap-2 text-xs text-surface-700 dark:text-surface-200 cursor-pointer bg-white dark:bg-surface-800 p-2.5 rounded-xl border border-surface-200 dark:border-surface-700">
                <input
                  type="checkbox"
                  checked={confirmCashReceived}
                  onChange={(e) => setConfirmCashReceived(e.target.checked)}
                  className="mt-0.5 h-4 w-4 rounded border-surface-300 text-emerald-600 focus:ring-emerald-500"
                />
                <span className="font-medium">
                  I confirm all selected goods were physically delivered in full and I have physically received <strong>{formatCurrency(selectedBulkTotal)}</strong> in cash.
                </span>
              </label>

              <div className="flex gap-2">
                <button
                  type="button"
                  onClick={() => setShowBulkCashModal(false)}
                  disabled={bulkCashMut.isPending}
                  className="flex-1 py-2.5 rounded-xl border border-surface-300 dark:border-surface-600 text-xs font-bold text-surface-700 dark:text-surface-300 cursor-pointer"
                >
                  Cancel
                </button>
                <button
                  type="button"
                  disabled={
                    bulkCashMut.isPending ||
                    selectedBulkDeliveries.length === 0 ||
                    !confirmCashReceived
                  }
                  onClick={() => bulkCashMut.mutate()}
                  className="flex-1 py-2.5 rounded-xl bg-emerald-600 hover:bg-emerald-700 disabled:opacity-50 text-white text-xs font-bold flex items-center justify-center gap-1.5 cursor-pointer shadow-xs"
                >
                  {bulkCashMut.isPending && <Loader2 className="h-3.5 w-3.5 animate-spin" />}
                  Confirm Cash Collection
                </button>
              </div>
            </div>
          </div>
        </div>
      )}

      {/* ── ROUTE CHECK-IN & RECONCILIATION MODAL ─────────────────────── */}
      {showCheckIn && (
        <div className="fixed inset-0 z-50 bg-black/60 backdrop-blur-xs flex items-center justify-center p-4">
          <div className="bg-white dark:bg-surface-800 border border-surface-200 dark:border-surface-700 rounded-2xl w-full max-w-lg p-5 shadow-2xl space-y-4 max-h-[90vh] flex flex-col">
            {/* Modal Header */}
            <div className="flex items-center justify-between border-b border-surface-100 dark:border-surface-700 pb-3">
              <div>
                <h3 className="text-sm font-bold text-surface-900 dark:text-white flex items-center gap-2">
                  <Boxes className="h-4 w-4 text-blue-600" />
                  Route Physical Stock Check-In
                </h3>
                <p className="text-[11px] text-surface-400">
                  Reconcile vehicle stock with warehouse return before closing.
                </p>
              </div>
              <button
                type="button"
                onClick={() => setShowCheckIn(false)}
                className="text-surface-400 hover:text-surface-600 p-1 text-sm font-bold"
              >
                ✕
              </button>
            </div>

            {/* Check-In Steps */}
            <div className="flex border-b border-surface-200 dark:border-surface-700 text-xs font-semibold">
              <button
                type="button"
                onClick={() => setCheckInStep('stock')}
                className={`flex-1 py-2 text-center border-b-2 ${
                  checkInStep === 'stock'
                    ? 'border-blue-500 text-blue-600'
                    : 'border-transparent text-surface-400'
                }`}
              >
                1. Vehicle Stock Check
              </button>
              <button
                type="button"
                onClick={() => {
                  if (hasDiscrepancy && !adjustmentReason.trim()) {
                    toast.error('Please enter a reason for the stock difference before proceeding');
                    return;
                  }
                  setCheckInStep('finance');
                }}
                className={`flex-1 py-2 text-center border-b-2 ${
                  checkInStep === 'finance'
                    ? 'border-blue-500 text-blue-600'
                    : 'border-transparent text-surface-400'
                }`}
              >
                2. Financial Reconciliation
              </button>
            </div>

            {/* Step 1: Physical Stock Check */}
            {checkInStep === 'stock' && (
              <div className="space-y-3 overflow-y-auto pr-1 flex-1">
                {stockLoading ? (
                  <div className="py-8 flex items-center justify-center">
                    <Loader2 className="h-6 w-6 animate-spin text-blue-500" />
                  </div>
                ) : !stockCheck || stockCheck.items.length === 0 ? (
                  <div className="py-8 text-center text-xs text-surface-400">
                    No ledger stock movements found for this route.
                  </div>
                ) : (
                  <>
                    {/* Summary banner */}
                    <div className="grid grid-cols-4 gap-2 text-center text-xs p-2.5 rounded-xl bg-surface-50 dark:bg-surface-900 border border-surface-200 dark:border-surface-700">
                      <div>
                        <div className="text-[10px] text-surface-400">Loaded</div>
                        <div className="font-bold text-surface-800 dark:text-surface-100">
                          {stockCheck.total_loaded}
                        </div>
                      </div>
                      <div>
                        <div className="text-[10px] text-surface-400">Delivered</div>
                        <div className="font-bold text-emerald-600">
                          {stockCheck.total_delivered}
                        </div>
                      </div>
                      <div>
                        <div className="text-[10px] text-surface-400">Damaged</div>
                        <div className="font-bold text-rose-600">
                          {stockCheck.total_damaged}
                        </div>
                      </div>
                      <div>
                        <div className="text-[10px] text-surface-400">Expected Ret</div>
                        <div className="font-bold text-blue-600">
                          {stockCheck.total_expected_return}
                        </div>
                      </div>
                    </div>

                    {/* Product Rows */}
                    <div className="space-y-2.5">
                      {stockCheck.items.map((it) => {
                        const entry = getEntry(it.product_id, it.expected_vehicle_qty);
                        const enteredReturn = entry.returned_qty;
                        const enteredDamWh = entry.damaged_warehouse_qty;
                        const diff = it.expected_vehicle_qty - (enteredReturn + enteredDamWh);

                        return (
                          <div
                            key={it.product_id}
                            className="p-3 rounded-xl bg-surface-50 dark:bg-surface-900/60 border border-surface-200 dark:border-surface-700 space-y-2 text-xs"
                          >
                            <div className="flex items-start justify-between">
                              <div>
                                <div className="font-bold text-surface-900 dark:text-white">
                                  {getOfficialProductName(it.sku, it.product_name)}
                                </div>
                                <div className="font-mono text-[10px] text-surface-400">
                                  SKU: {it.sku}
                                </div>
                              </div>
                              <span
                                className={`text-[10px] font-bold px-2 py-0.5 rounded-full ${
                                  diff === 0
                                    ? 'bg-emerald-100 text-emerald-800 dark:bg-emerald-950 dark:text-emerald-300'
                                    : 'bg-rose-100 text-rose-800 dark:bg-rose-950 dark:text-rose-300'
                                }`}
                              >
                                {diff === 0
                                  ? 'Balanced'
                                  : diff > 0
                                  ? `Shortage: -${diff}`
                                  : `Surplus: +${Math.abs(diff)}`}
                              </span>
                            </div>

                            <div className="grid grid-cols-3 gap-2 text-[11px] text-surface-600 dark:text-surface-400">
                              <div>
                                Loaded: <span className="font-semibold">{it.loaded_qty}</span>
                              </div>
                              <div>
                                Delivered: <span className="font-semibold">{it.delivered_qty}</span>
                              </div>
                              <div>
                                Expected: <span className="font-bold text-blue-600">{it.expected_vehicle_qty}</span>
                              </div>
                            </div>

                            {/* Return Inputs */}
                            <div className="grid grid-cols-2 gap-2 pt-1 border-t border-surface-200/50 dark:border-surface-700/50">
                              <div>
                                <label className="text-[10px] text-surface-500 font-medium block mb-0.5">
                                  Actual Return to Warehouse:
                                </label>
                                <input
                                  type="number"
                                  min="0"
                                  value={enteredReturn}
                                  onChange={(e) =>
                                    updateEntry(it.product_id, {
                                      returned_qty: Math.max(0, parseInt(e.target.value, 10) || 0),
                                    })
                                  }
                                  className="w-full h-8 px-2 rounded-lg border border-surface-300 dark:border-surface-600 bg-white dark:bg-surface-800 text-xs font-bold text-surface-900 dark:text-white"
                                />
                              </div>
                              <div>
                                <label className="text-[10px] text-rose-600 font-medium block mb-0.5">
                                  Warehouse Damaged:
                                </label>
                                <input
                                  type="number"
                                  min="0"
                                  value={enteredDamWh}
                                  onChange={(e) =>
                                    updateEntry(it.product_id, {
                                      damaged_warehouse_qty: Math.max(
                                        0,
                                        parseInt(e.target.value, 10) || 0
                                      ),
                                    })
                                  }
                                  className="w-full h-8 px-2 rounded-lg border border-rose-300 dark:border-rose-800 bg-white dark:bg-surface-800 text-xs font-bold text-rose-700 dark:text-rose-300"
                                />
                              </div>
                            </div>
                          </div>
                        );
                      })}
                    </div>

                    {/* Discrepancy Alert & Reason (NO ADMIN PIN REQUIRED) */}
                    {hasDiscrepancy ? (
                      <div className="p-3 rounded-xl bg-amber-50 dark:bg-amber-950/30 border border-amber-300 dark:border-amber-800 space-y-2">
                        <div className="flex items-center gap-2 text-amber-800 dark:text-amber-300 font-bold text-xs">
                          <AlertTriangle className="h-4 w-4 text-amber-600" />
                          <span>Stock Difference Found ({discrepantCount} item{discrepantCount > 1 ? 's' : ''}, Net: {totalDiff > 0 ? `-${totalDiff} pcs shortage` : `+${Math.abs(totalDiff)} pcs surplus`})</span>
                        </div>
                        <p className="text-[11px] text-amber-700 dark:text-amber-300">
                          Please provide a reason. Your report will be submitted for Admin/Master review. You do not need to enter an Admin PIN.
                        </p>
                        <div>
                          <label className="text-[10px] font-bold uppercase text-surface-500">
                            Reason for difference (Required)
                          </label>
                          <input
                            type="text"
                            placeholder="e.g. Broken carton on truck, physical count discrepancy"
                            value={adjustmentReason}
                            onChange={(e) => setAdjustmentReason(e.target.value)}
                            className="w-full h-8 px-2 text-xs rounded border border-surface-300 dark:border-surface-700 bg-white dark:bg-surface-800 font-medium"
                          />
                        </div>
                      </div>
                    ) : (
                      <div className="p-2.5 rounded-xl bg-emerald-50 dark:bg-emerald-950/30 border border-emerald-200 dark:border-emerald-800 flex items-center gap-2 text-xs text-emerald-800 dark:text-emerald-300 font-semibold">
                        <CheckCircle2 className="h-4 w-4 text-emerald-600" />
                        <span>✓ Stock Balanced — All physical counts match expected return.</span>
                      </div>
                    )}

                    {/* Button to proceed to financial check */}
                    <button
                      type="button"
                      onClick={() => {
                        if (hasDiscrepancy && !adjustmentReason.trim()) {
                          toast.error('Please enter a brief reason for the stock difference before continuing');
                          return;
                        }
                        setCheckInStep('finance');
                      }}
                      className="w-full py-2.5 rounded-xl font-bold text-xs text-white bg-blue-600 hover:bg-blue-700 transition-colors flex items-center justify-center gap-1.5 cursor-pointer shadow-xs"
                    >
                      Continue to Financial Check <ArrowRight className="h-3.5 w-3.5" />
                    </button>
                  </>
                )}
              </div>
            )}

            {/* Step 2: Financial Reconciliation & Handover */}
            {checkInStep === 'finance' && (
              <div className="space-y-3 overflow-y-auto pr-1 flex-1">
                {isCheckInLoading && (
                  <div className="p-3 rounded-xl bg-blue-50 dark:bg-blue-950/30 border border-blue-200 dark:border-blue-800 flex items-center gap-2 text-xs font-semibold text-blue-700 dark:text-blue-300">
                    <Loader2 className="h-4 w-4 animate-spin" />
                    <span>Loading authoritative stock &amp; cash summary...</span>
                  </div>
                )}
                {hasCheckInDataError && (
                  <div className="p-3 rounded-xl bg-rose-50 dark:bg-rose-950/30 border border-rose-200 dark:border-rose-800 flex items-center justify-between gap-2 text-xs text-rose-700 dark:text-rose-300">
                    <span className="font-semibold">Failed to load stock or cash reconciliation data.</span>
                    <button
                      type="button"
                      onClick={() => {
                        refetchStock();
                        refetchFinances();
                      }}
                      className="px-2.5 py-1 rounded-lg bg-rose-600 text-white font-bold hover:bg-rose-700 cursor-pointer"
                    >
                      Retry
                    </button>
                  </div>
                )}
                {/* 1. Authoritative Collections Breakdown */}
                <div className="p-3 rounded-xl bg-surface-50 dark:bg-surface-900/60 border border-surface-200 dark:border-surface-700 space-y-2">
                  <div className="flex items-center gap-1.5 text-xs font-bold text-surface-700 dark:text-surface-200">
                    <IndianRupee className="h-4 w-4 text-emerald-600" />
                    <span>Authoritative Collections Summary</span>
                  </div>
                  <div className="grid grid-cols-2 gap-2 text-xs">
                    <div className="p-2 rounded-lg bg-white dark:bg-surface-800 border border-surface-200 dark:border-surface-700">
                      <div className="text-[10px] text-surface-400 font-medium uppercase">Cash Collected</div>
                      <div className="font-black text-sm text-emerald-600 dark:text-emerald-400">
                        {isCheckInLoading ? 'Loading…' : formatCurrency(expectedCashAmt)}
                      </div>
                    </div>
                    <div className="p-2 rounded-lg bg-white dark:bg-surface-800 border border-surface-200 dark:border-surface-700">
                      <div className="text-[10px] text-surface-400 font-medium uppercase">UPI Collected</div>
                      <div className="font-black text-sm text-blue-600 dark:text-blue-400">
                        {isCheckInLoading ? 'Loading…' : formatCurrency(expectedUpiAmt)}
                      </div>
                    </div>
                    <div className="p-2 rounded-lg bg-white dark:bg-surface-800 border border-surface-200 dark:border-surface-700">
                      <div className="text-[10px] text-surface-400 font-medium uppercase">Cheques</div>
                      <div className="font-black text-sm text-purple-600 dark:text-purple-400">
                        {isCheckInLoading ? 'Loading…' : formatCurrency(expectedChequeAmt)}
                      </div>
                    </div>
                    <div className="p-2 rounded-lg bg-white dark:bg-surface-800 border border-surface-200 dark:border-surface-700">
                      <div className="text-[10px] text-surface-400 font-medium uppercase">Credit Sales</div>
                      <div className="font-black text-sm text-amber-600 dark:text-amber-400">
                        {isCheckInLoading ? 'Loading…' : formatCurrency(expectedCreditAmt)}
                      </div>
                    </div>
                  </div>
                </div>

                {/* 2. Route Expenses */}
                <div className="space-y-2">
                  <div className="flex items-center justify-between">
                    <span className="text-xs font-semibold text-surface-700 dark:text-surface-300 flex items-center gap-1">
                      <Receipt className="h-3.5 w-3.5 text-surface-400" />
                      Approved Route Expenses (Fuel, Food, Fare)
                    </span>
                    <button
                      type="button"
                      onClick={addExpenseRow}
                      className="text-[11px] font-bold text-blue-600 dark:text-blue-400 hover:underline flex items-center gap-1 cursor-pointer"
                    >
                      + Add Expense
                    </button>
                  </div>

                  {expenseItems.map((item, idx) => (
                    <div
                      key={item.id}
                      className="p-2.5 rounded-xl bg-surface-50 dark:bg-surface-900/60 border border-surface-200 dark:border-surface-700 space-y-2 relative"
                    >
                      <div className="flex items-center justify-between">
                        <span className="text-[10px] font-bold text-surface-500 uppercase">
                          Expense #{idx + 1}
                        </span>
                        {expenseItems.length > 1 && (
                          <button
                            type="button"
                            onClick={() => removeExpenseRow(item.id)}
                            className="text-[10px] text-red-500 hover:underline font-semibold cursor-pointer"
                          >
                            Remove
                          </button>
                        )}
                      </div>

                      <div className="grid grid-cols-2 gap-2">
                        <div>
                          <label className="block text-[10px] text-surface-500 mb-0.5">Category</label>
                          <select
                            value={item.category}
                            onChange={(e) => updateExpenseRow(item.id, 'category', e.target.value)}
                            className="w-full h-8 px-2 rounded-lg border border-surface-300 dark:border-surface-600 bg-white dark:bg-surface-800 text-xs font-medium text-surface-900 dark:text-white outline-none"
                          >
                            <option value="Tea & Refreshment">Tea & Refreshment</option>
                            <option value="Fuel & Vehicle">Fuel & Vehicle</option>
                            <option value="Rent / Travel">Rent / Travel</option>
                            <option value="Auto / Bus Fare">Auto / Bus Fare</option>
                            <option value="Vehicle Repair">Vehicle Repair</option>
                            <option value="Other">Other</option>
                          </select>
                        </div>

                        <div>
                          <label className="block text-[10px] text-surface-500 mb-0.5">Amount (₹)</label>
                          <input
                            type="number"
                            step="0.01"
                            placeholder="0.00"
                            value={item.amount}
                            onChange={(e) => updateExpenseRow(item.id, 'amount', e.target.value)}
                            className="w-full h-8 px-2 rounded-lg border border-surface-300 dark:border-surface-600 bg-white dark:bg-surface-800 text-xs font-bold text-surface-900 dark:text-white outline-none"
                          />
                        </div>
                      </div>

                      <div>
                        <input
                          type="text"
                          placeholder="Notes / Description"
                          value={item.notes}
                          onChange={(e) => updateExpenseRow(item.id, 'notes', e.target.value)}
                          className="w-full h-7 px-2 rounded-lg border border-surface-200 dark:border-surface-700 bg-white dark:bg-surface-800 text-[11px] text-surface-900 dark:text-white outline-none"
                        />
                      </div>
                    </div>
                  ))}
                </div>

                {/* 3. Expected Physical Cash vs Handover */}
                <div className="p-3.5 rounded-xl bg-blue-50/50 dark:bg-blue-950/20 border border-blue-200 dark:border-blue-900/40 space-y-2.5">
                  <div className="flex items-center justify-between text-xs">
                    <span className="text-surface-600 dark:text-surface-400">Cash Collected:</span>
                    <span className="font-semibold text-surface-900 dark:text-white">{formatCurrency(expectedCashAmt)}</span>
                  </div>
                  <div className="flex items-center justify-between text-xs">
                    <span className="text-surface-600 dark:text-surface-400">Total Route Expenses:</span>
                    <span className="font-semibold text-rose-600 dark:text-rose-400">- {formatCurrency(totalRouteExpenses)}</span>
                  </div>
                  <div className="pt-2 border-t border-blue-200 dark:border-blue-800/50 flex items-center justify-between">
                    <div className="text-xs font-bold text-surface-900 dark:text-white flex items-center gap-1.5">
                      <Wallet className="h-4 w-4 text-blue-600" />
                      Net Cash to Hand Over:
                    </div>
                    <div className="text-base font-black text-blue-700 dark:text-blue-300">
                      {formatCurrency(netExpectedCash)}
                    </div>
                  </div>

                  <div className="pt-2 border-t border-blue-200 dark:border-blue-800/50 space-y-1">
                    <label className="block text-[11px] font-bold text-surface-700 dark:text-surface-300">
                      Actual Cash Handed Over (₹):
                    </label>
                    <div className="flex gap-2 items-center">
                      <input
                        type="number"
                        step="0.01"
                        placeholder={netExpectedCash.toString()}
                        value={actualCashHandedOver}
                        onChange={(e) => setActualCashHandedOver(e.target.value)}
                        className="flex-1 h-9 px-3 rounded-lg border border-surface-300 dark:border-surface-600 bg-white dark:bg-surface-800 text-sm font-black text-surface-900 dark:text-white"
                      />
                      <span
                        className={`text-xs font-bold px-2.5 py-1.5 rounded-lg border whitespace-nowrap ${
                          !hasCashDiscrepancy
                            ? 'bg-emerald-100 text-emerald-800 dark:bg-emerald-950 dark:text-emerald-300 border-emerald-200'
                            : 'bg-rose-100 text-rose-800 dark:bg-rose-950 dark:text-rose-300 border-rose-200'
                        }`}
                      >
                        {!hasCashDiscrepancy
                          ? 'Balanced'
                          : cashDiscrepancy > 0
                          ? `Surplus: +₹${cashDiscrepancy.toFixed(2)}`
                          : `Shortage: -₹${Math.abs(cashDiscrepancy).toFixed(2)}`}
                      </span>
                    </div>
                  </div>
                </div>

                {/* 4. Discrepancy Reason (NO ADMIN PIN REQUIRED) */}
                {hasCashDiscrepancy && (
                  <div className="p-3 rounded-xl bg-amber-50 dark:bg-amber-950/30 border border-amber-300 dark:border-amber-800 space-y-2">
                    <div className="flex items-center gap-2 text-amber-800 dark:text-amber-300 font-bold text-xs">
                      <AlertTriangle className="h-4 w-4 text-amber-600" />
                      <span>Cash Difference Found ({cashDiscrepancy > 0 ? `Surplus +₹${cashDiscrepancy.toFixed(2)}` : `Shortage -₹${Math.abs(cashDiscrepancy).toFixed(2)}`})</span>
                    </div>
                    <p className="text-[11px] text-amber-700 dark:text-amber-300">
                      Declared actual cash differs from net expected collections. Please provide a reason. This will be submitted for Admin/Master review without requiring a supervisor PIN.
                    </p>
                    <div>
                      <label className="text-[10px] font-bold uppercase text-surface-500">
                        Reason for cash difference (Required)
                      </label>
                      <input
                        type="text"
                        placeholder="e.g. Counter change shortage, denomination mismatch"
                        value={cashDiscrepancyReason}
                        onChange={(e) => setCashDiscrepancyReason(e.target.value)}
                        className="w-full h-8 px-2 text-xs rounded border border-surface-300 dark:border-surface-700 bg-white dark:bg-surface-800 font-medium"
                      />
                    </div>
                  </div>
                )}

                {/* Final Confirmation Button */}
                <div className="pt-2 space-y-2">
                  <button
                    type="button"
                    onClick={() => {
                      if (hasCashDiscrepancy && !cashDiscrepancyReason.trim()) {
                        toast.error('Please enter a reason for the cash difference before submitting');
                        return;
                      }
                      closeRouteMut.mutate();
                    }}
                    disabled={closeRouteMut.isPending || !canSubmitCheckIn}
                    className="w-full py-3 rounded-xl font-bold text-xs text-white bg-emerald-600 hover:bg-emerald-700 active:bg-emerald-800 disabled:opacity-50 transition-colors flex items-center justify-center gap-2 cursor-pointer shadow-md"
                  >
                    {closeRouteMut.isPending ? (
                      <>
                        <Loader2 className="h-4 w-4 animate-spin" /> Submitting Route Check-In...
                      </>
                    ) : isCheckInLoading ? (
                      <>
                        <Loader2 className="h-4 w-4 animate-spin" /> Loading Stock &amp; Cash Data...
                      </>
                    ) : hasCheckInDataError ? (
                      <>
                        <AlertTriangle className="h-4 w-4" /> Cannot Finalize — Retry Loading Data Above
                      </>
                    ) : (hasDiscrepancy || hasCashDiscrepancy) ? (
                      <>
                        <CheckCircle2 className="h-4 w-4" /> Submit Route with Discrepancy for Review
                      </>
                    ) : (
                      <>
                        <CheckCircle2 className="h-4 w-4" /> Finalize Route & Hand Over Cash
                      </>
                    )}
                  </button>
                  <button
                    type="button"
                    onClick={() => setCheckInStep('stock')}
                    className="w-full py-2 rounded-xl text-xs font-semibold text-surface-600 dark:text-surface-400 border border-surface-200 dark:border-surface-700 hover:bg-surface-100"
                  >
                    ← Back to Stock Counts
                  </button>
                </div>
              </div>
            )}
          </div>
        </div>
      )}

      {/* Party list */}
      {isStarted && (
        <div className="space-y-2">
          <h2 className="text-xs font-semibold text-surface-500 dark:text-surface-400 uppercase tracking-wide">
            Delivery Parties
          </h2>
          {deliveries.map((d, idx) => {
            const isDone =
              d.status === 'delivered' || d.status === 'partial' || d.status === 'refused';
            const canOpen = isStarted && !isDone;
            const canInspectCompleted = isStarted && (d.status === 'delivered' || d.status === 'partial');
            const isExpanded = expandedDeliveryId === d.id;
            const activePays = (d.payments || []).filter(
              (p) =>
                !['reversed', 'cancelled', 'rejected', 'bounced'].includes(p.status) &&
                p.verification_status !== 'rejected'
            );
            const realizedPaid = activePays
              .filter(
                (p) =>
                  (p.payment_mode === 'cash' && ['collected', 'cleared'].includes(p.status)) ||
                  (p.payment_mode === 'cheque' && p.status === 'cleared') ||
                  (p.payment_mode === 'upi' && p.verification_status === 'verified')
              )
              .reduce((s, p) => s + Number(p.amount || 0), 0);
            const pendingSettledAmt = activePays
              .filter(
                (p) =>
                  (p.payment_mode === 'cash' && (p.status === 'pending' || p.verification_status === 'pending_verification')) ||
                  (p.payment_mode === 'upi' && p.verification_status === 'pending_verification') ||
                  (p.payment_mode === 'cheque' && p.status === 'pending')
              )
              .reduce((s, p) => s + Number(p.amount || 0), 0);
            const billAmt = Number(d.delivered_amount || d.total_amount || 0);
            const remainingAmt = Math.max(0, Math.round((billAmt - realizedPaid - pendingSettledAmt) * 100) / 100);
            const isCreditUnpaid =
              (d.is_explicit_credit || d.payment_mode === 'credit') && remainingAmt > 0.01;
            const isCollectLaterUnpaid =
              !isCreditUnpaid && remainingAmt > 0.01 && activePays.length === 0 && d.status === 'delivered';

            return (
              <div
                key={d.id}
                className={`bg-white dark:bg-surface-800 border rounded-xl overflow-hidden transition-colors ${
                  isDone
                    ? 'border-emerald-200 dark:border-emerald-800/50'
                    : canOpen
                    ? 'border-surface-200 dark:border-surface-700 hover:border-blue-300 dark:hover:border-blue-700'
                    : 'border-surface-200 dark:border-surface-700 opacity-60'
                }`}
              >
                <button
                  type="button"
                  onClick={() => {
                    if (canOpen) {
                      navigate(`/w/route/deliver/${d.id}`);
                    } else if (canInspectCompleted) {
                      setExpandedDeliveryId(isExpanded ? null : d.id);
                    }
                  }}
                  disabled={!canOpen && !canInspectCompleted}
                  className="w-full text-left p-3.5 flex items-center gap-3 cursor-pointer disabled:cursor-default"
                >
                  <div className="text-xs font-bold text-surface-400 w-5 text-center">{idx + 1}</div>
                  {getStatusIcon(d)}
                  <div className="flex-1 min-w-0">
                    <div
                      className={`text-sm font-medium truncate flex items-center gap-1.5 ${
                        isDone
                          ? 'text-surface-700 dark:text-surface-200'
                          : 'text-surface-900 dark:text-white'
                      }`}
                    >
                      <span className="truncate">{d.party?.name || 'Unknown Party'}</span>
                      {!isDone && Number(d.party?.outstanding_amount || 0) > 1 && (
                        <span className="no-underline inline-flex items-center text-[9px] font-bold px-1.5 py-0.2 rounded bg-amber-100 text-amber-800 dark:bg-amber-900/50 dark:text-amber-300 flex-shrink-0">
                          Prior Udhar: {formatCurrency(Number(d.party?.outstanding_amount))}
                        </span>
                      )}
                    </div>
                    <div className="text-[10px] text-surface-500 dark:text-surface-400 mt-0.5">
                      {d.party?.code}
                      {d.invoice?.invoice_number ? ` • Inv #${d.invoice.invoice_number}` : ''}
                      {` • ${formatCurrency(d.total_amount)}`}
                      {isDone &&
                        ` • ${
                          isCreditUnpaid
                            ? 'CREDIT'
                            : activePays[0]?.payment_mode
                            ? activePays[0].payment_mode.toUpperCase()
                            : isCollectLaterUnpaid
                            ? 'COLLECT LATER'
                            : (d.payment_mode || 'DONE').toUpperCase()
                        }`}
                    </div>
                  </div>
                  {isDone ? (
                    <div className="text-right flex-shrink-0 flex items-center gap-2">
                      <div>
                        <div className="text-xs font-semibold text-emerald-600 dark:text-emerald-400">
                          {formatCurrency(realizedPaid)}
                        </div>
                        {pendingSettledAmt > 0 && (
                          <div className="text-[10px] font-semibold text-indigo-600 dark:text-indigo-400">
                            Pend: {formatCurrency(pendingSettledAmt)}
                          </div>
                        )}
                        {remainingAmt > 0.01 && (
                          <div className="text-[10px] font-bold text-amber-600 dark:text-amber-400">
                            {isCreditUnpaid ? 'Credit' : 'Unpaid'}: {formatCurrency(remainingAmt)}
                          </div>
                        )}
                      </div>
                      {canInspectCompleted && (
                        isExpanded
                          ? <ChevronUp className="h-4 w-4 text-surface-400" />
                          : <ChevronDown className="h-4 w-4 text-surface-400" />
                      )}
                    </div>
                  ) : canOpen ? (
                    <ChevronRight className="h-4 w-4 text-surface-400" />
                  ) : null}
                </button>

                {/* Inline Payment Summary & Undo/Edit Controls */}
                {isExpanded && canInspectCompleted && (
                  <div className="px-3.5 pb-3.5 pt-2 border-t border-surface-100 dark:border-surface-700 bg-surface-50/70 dark:bg-surface-900/40 space-y-2.5">
                    <div className="grid grid-cols-3 gap-2 text-center bg-white dark:bg-surface-800 p-2 rounded-lg border border-surface-200 dark:border-surface-700 text-[11px]">
                      <div>
                        <span className="text-surface-400 block text-[9px] uppercase">Delivered</span>
                        <span className="font-bold text-surface-900 dark:text-white">{formatCurrency(billAmt)}</span>
                      </div>
                      <div>
                        <span className="text-surface-400 block text-[9px] uppercase">Collected</span>
                        <span className="font-bold text-emerald-600 dark:text-emerald-400">{formatCurrency(realizedPaid)}</span>
                      </div>
                      <div>
                        <span className="text-surface-400 block text-[9px] uppercase">Outstanding</span>
                        <span className="font-bold text-amber-600 dark:text-amber-400">{formatCurrency(remainingAmt)}</span>
                      </div>
                    </div>

                    {activePays.length > 0 && (
                      <div className="space-y-1.5">
                        {activePays.map((pay) => {
                          const isSettledProtected =
                            (pay.payment_mode === 'upi' && pay.verification_status === 'verified') ||
                            (pay.payment_mode === 'cheque' && pay.status === 'cleared');
                          const isAdminOffice =
                            pay.recorded_by_role && ['owner', 'admin', 'master'].includes(pay.recorded_by_role);
                          const canModifyPay = isRouteUnsubmitted && !isSettledProtected && !isAdminOffice;

                          return (
                            <div
                              key={pay.id}
                              className="flex items-center justify-between gap-2 bg-white dark:bg-surface-800 px-2.5 py-2 rounded-lg border border-surface-200 dark:border-surface-700 text-xs"
                            >
                              <div className="min-w-0">
                                <div className="font-bold text-surface-900 dark:text-white">
                                  {pay.payment_mode.toUpperCase()} • {formatCurrency(pay.amount)}
                                </div>
                                <div className="text-[10px] text-surface-500 dark:text-surface-400 truncate">
                                  {pay.payment_mode === 'upi' && pay.verification_status === 'pending_verification'
                                    ? `Pending Verification${pay.reference_number ? ` • UTR ${pay.reference_number}` : ''}`
                                    : pay.payment_mode === 'cheque' && pay.status === 'pending'
                                    ? `Pending Cheque${pay.cheque_number ? ` #${pay.cheque_number}` : ''}`
                                    : isSettledProtected
                                    ? 'Verified / Cleared (Admin required)'
                                    : isAdminOffice
                                    ? 'Admin office collection'
                                    : pay.status}
                                </div>
                              </div>
                              {canModifyPay && (
                                <div className="flex items-center gap-1 flex-shrink-0">
                                  <button
                                    type="button"
                                    onClick={() => {
                                      setPayFormError('');
                                      setPayForm({
                                        amount: Number(pay.amount || 0),
                                        payment_mode: (pay.payment_mode === 'upi' || pay.payment_mode === 'cheque' ? pay.payment_mode : 'cash'),
                                        reference_number: pay.reference_number || '',
                                        cheque_number: pay.cheque_number || '',
                                        cheque_bank: pay.cheque_bank || '',
                                        notes: pay.notes || '',
                                      });
                                      setPayModal({ mode: 'edit', payment: pay, delivery: d });
                                    }}
                                    className="px-2 py-1 rounded-lg bg-blue-50 dark:bg-blue-950/40 text-blue-700 dark:text-blue-300 border border-blue-200 dark:border-blue-800 text-[10px] font-bold flex items-center gap-1 cursor-pointer"
                                  >
                                    <Pencil className="h-2.5 w-2.5" /> Edit
                                  </button>
                                  <button
                                    type="button"
                                    onClick={() => {
                                      setUndoReason('');
                                      setUndoTarget({ payment: pay, partyName: d.party?.name || 'Customer' });
                                    }}
                                    className="px-2 py-1 rounded-lg bg-rose-50 dark:bg-rose-950/40 text-rose-700 dark:text-rose-300 border border-rose-200 dark:border-rose-800 text-[10px] font-bold flex items-center gap-1 cursor-pointer"
                                  >
                                    <RotateCcw className="h-2.5 w-2.5" /> Undo
                                  </button>
                                </div>
                              )}
                            </div>
                          );
                        })}
                      </div>
                    )}

                    {isRouteUnsubmitted && remainingAmt > 0.01 && (
                      <button
                        type="button"
                        onClick={() => {
                          setPayFormError('');
                          setPayForm({
                            amount: remainingAmt,
                            payment_mode: 'cash',
                            reference_number: '',
                            cheque_number: '',
                            cheque_bank: '',
                            notes: isCreditUnpaid
                              ? `Converted from Credit for ${d.party?.name || 'Customer'}`
                              : '',
                          });
                          setPayModal({ mode: 'collect', delivery: d });
                        }}
                        className="w-full py-2 rounded-lg bg-emerald-600 hover:bg-emerald-700 text-white text-xs font-bold cursor-pointer flex items-center justify-center gap-1.5"
                      >
                        <IndianRupee className="h-3.5 w-3.5" />
                        {isCreditUnpaid
                          ? `Change Credit / Collect (${formatCurrency(remainingAmt)})`
                          : `Collect Payment (${formatCurrency(remainingAmt)})`}
                      </button>
                    )}
                  </div>
                )}
              </div>
            );
          })}
        </div>
      )}

      {/* ── Inline Edit / Collect Payment Modal (Active Route) ────────── */}
      {payModal && (
        <div className="fixed inset-0 z-50 bg-black/60 backdrop-blur-xs flex items-end sm:items-center justify-center p-0 sm:p-4">
          <div className="bg-white dark:bg-surface-800 border border-surface-200 dark:border-surface-700 rounded-t-3xl sm:rounded-2xl w-full max-w-sm shadow-2xl overflow-hidden p-4 space-y-3">
            <div className="flex items-center justify-between border-b border-surface-100 dark:border-surface-700 pb-2">
              <div>
                <h3 className="text-sm font-bold text-surface-900 dark:text-white">
                  {payModal.mode === 'edit' ? 'Edit Route Payment' : 'Collect / Change Payment Mode'}
                </h3>
                <p className="text-[11px] text-surface-500 dark:text-surface-400">
                  {payModal.delivery.party?.name}
                </p>
              </div>
              <button
                type="button"
                onClick={() => setPayModal(null)}
                className="p-1 text-surface-400 hover:text-surface-600 text-sm font-bold cursor-pointer"
              >
                ✕
              </button>
            </div>

            <div className="space-y-2.5">
              <div>
                <label className="text-[11px] font-bold text-surface-700 dark:text-surface-300 block mb-1">
                  Payment Mode
                </label>
                <select
                  value={payForm.payment_mode}
                  onChange={(e) => {
                    setPayFormError('');
                    setPayForm({ ...payForm, payment_mode: e.target.value as 'cash' | 'cheque' | 'upi' });
                  }}
                  className="w-full h-9 px-3 text-xs font-semibold border border-surface-300 dark:border-surface-600 rounded-xl bg-white dark:bg-surface-900 text-surface-900 dark:text-white"
                >
                  <option value="cash">💵 Cash</option>
                  <option value="upi">📲 Online / UPI</option>
                  <option value="cheque">🧾 Cheque</option>
                </select>
              </div>

              <div>
                <label className="text-[11px] font-bold text-surface-700 dark:text-surface-300 block mb-1">
                  Amount (₹)
                </label>
                <input
                  type="number"
                  step="0.01"
                  min="1"
                  value={payForm.amount || ''}
                  onChange={(e) => setPayForm({ ...payForm, amount: parseFloat(e.target.value) || 0 })}
                  className="w-full h-9 px-3 text-xs font-bold border border-surface-300 dark:border-surface-600 rounded-xl bg-white dark:bg-surface-900 text-surface-900 dark:text-white"
                />
              </div>

              {payForm.payment_mode === 'upi' && (
                <div>
                  <label className="text-[11px] font-bold text-orange-700 dark:text-orange-300 block mb-1">
                    UPI Reference / UTR *
                  </label>
                  <input
                    type="text"
                    value={payForm.reference_number}
                    onChange={(e) => setPayForm({ ...payForm, reference_number: e.target.value })}
                    placeholder="Enter UTR number"
                    className="w-full h-9 px-3 text-xs font-mono border border-orange-300 dark:border-orange-700 rounded-xl bg-white dark:bg-surface-900 text-surface-900 dark:text-white"
                  />
                </div>
              )}

              {payForm.payment_mode === 'cheque' && (
                <div className="grid grid-cols-2 gap-2">
                  <div>
                    <label className="text-[11px] font-bold text-surface-700 dark:text-surface-300 block mb-1">
                      Cheque # *
                    </label>
                    <input
                      type="text"
                      value={payForm.cheque_number}
                      onChange={(e) => setPayForm({ ...payForm, cheque_number: e.target.value })}
                      className="w-full h-9 px-3 text-xs border border-surface-300 dark:border-surface-600 rounded-xl bg-white dark:bg-surface-900 text-surface-900 dark:text-white"
                    />
                  </div>
                  <div>
                    <label className="text-[11px] font-bold text-surface-700 dark:text-surface-300 block mb-1">
                      Bank
                    </label>
                    <input
                      type="text"
                      value={payForm.cheque_bank}
                      onChange={(e) => setPayForm({ ...payForm, cheque_bank: e.target.value })}
                      className="w-full h-9 px-3 text-xs border border-surface-300 dark:border-surface-600 rounded-xl bg-white dark:bg-surface-900 text-surface-900 dark:text-white"
                    />
                  </div>
                </div>
              )}

              <div>
                <label className="text-[11px] font-bold text-surface-700 dark:text-surface-300 block mb-1">
                  Notes
                </label>
                <input
                  type="text"
                  value={payForm.notes}
                  onChange={(e) => setPayForm({ ...payForm, notes: e.target.value })}
                  placeholder="Optional remarks"
                  className="w-full h-9 px-3 text-xs border border-surface-300 dark:border-surface-600 rounded-xl bg-white dark:bg-surface-900 text-surface-900 dark:text-white"
                />
              </div>

              {payFormError && (
                <div className="p-2 rounded-lg bg-rose-50 dark:bg-rose-950/30 border border-rose-200 dark:border-rose-800 text-[11px] font-semibold text-rose-700 dark:text-rose-300">
                  {payFormError}
                </div>
              )}

              <div className="flex gap-2 pt-1">
                <button
                  type="button"
                  onClick={() => setPayModal(null)}
                  className="flex-1 py-2 rounded-xl border border-surface-300 dark:border-surface-600 text-xs font-bold text-surface-700 dark:text-surface-300 cursor-pointer"
                >
                  Cancel
                </button>
                <button
                  type="button"
                  disabled={inlinePayMut.isPending}
                  onClick={() => inlinePayMut.mutate()}
                  className="flex-1 py-2 rounded-xl bg-blue-600 hover:bg-blue-700 disabled:opacity-60 text-white text-xs font-bold flex items-center justify-center gap-1.5 cursor-pointer"
                >
                  {inlinePayMut.isPending && <Loader2 className="h-3.5 w-3.5 animate-spin" />}
                  {payModal.mode === 'edit' ? 'Save Changes' : 'Save Payment'}
                </button>
              </div>
            </div>
          </div>
        </div>
      )}

      {/* ── Inline Undo Payment Confirmation Modal (Active Route) ─────── */}
      {undoTarget && (
        <div className="fixed inset-0 z-50 bg-black/60 backdrop-blur-xs flex items-end sm:items-center justify-center p-0 sm:p-4">
          <div className="bg-white dark:bg-surface-800 border border-surface-200 dark:border-surface-700 rounded-t-3xl sm:rounded-2xl w-full max-w-sm shadow-2xl overflow-hidden p-4 space-y-3">
            <div className="flex items-center justify-between">
              <div className="flex items-center gap-2 text-rose-600 dark:text-rose-400">
                <RotateCcw className="h-4 w-4" />
                <h3 className="text-sm font-bold">Undo Payment?</h3>
              </div>
              <button
                type="button"
                onClick={() => setUndoTarget(null)}
                className="p-1 text-surface-400 hover:text-surface-600 text-sm font-bold cursor-pointer"
              >
                ✕
              </button>
            </div>
            <p className="text-xs text-surface-600 dark:text-surface-300">
              Undo <strong>{formatCurrency(undoTarget.payment.amount)}</strong> ({undoTarget.payment.payment_mode.toUpperCase()}) for{' '}
              <strong>{undoTarget.partyName}</strong>? Outstanding balance will be restored on this route.
            </p>
            <input
              type="text"
              value={undoReason}
              onChange={(e) => setUndoReason(e.target.value)}
              placeholder="Reason (optional)"
              className="w-full h-9 px-3 text-xs border border-surface-300 dark:border-surface-600 rounded-xl bg-white dark:bg-surface-900 text-surface-900 dark:text-white"
            />
            <div className="flex gap-2">
              <button
                type="button"
                onClick={() => setUndoTarget(null)}
                className="flex-1 py-2 rounded-xl border border-surface-300 dark:border-surface-600 text-xs font-bold text-surface-700 dark:text-surface-300 cursor-pointer"
              >
                Cancel
              </button>
              <button
                type="button"
                disabled={inlineUndoMut.isPending}
                onClick={() => inlineUndoMut.mutate()}
                className="flex-1 py-2 rounded-xl bg-rose-600 hover:bg-rose-700 disabled:opacity-60 text-white text-xs font-bold flex items-center justify-center gap-1.5 cursor-pointer"
              >
                {inlineUndoMut.isPending && <Loader2 className="h-3.5 w-3.5 animate-spin" />}
                Confirm Undo
              </button>
            </div>
          </div>
        </div>
      )}
    </div>
  );
}
