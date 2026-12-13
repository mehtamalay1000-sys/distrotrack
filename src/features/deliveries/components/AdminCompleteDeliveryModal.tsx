import { useEffect, useMemo, useState } from 'react';
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { toast } from 'sonner';
import { AlertCircle, CheckCircle2, QrCode, Split, UserCheck } from 'lucide-react';
import { Button, Input, Modal } from '@/shared/ui';
import { UPIQRPayment } from '@/shared/ui/UPIQRPayment';
import { formatCurrency } from '@/shared/utils/format';
import {
  calculateDeliveryValuation,
  computeDeliveryPaymentCoverage,
  getItemDeliveredNetAmount,
} from '@/shared/utils/deliveryValuation';
import { QK } from '@/lib/queryKeys';
import type { Delivery, DeliveryItem } from '@/lib/database.types';
import {
  completeDeliveryAdmin,
  getDeliveryItemsForCompletion,
  type AdminCompleteDeliveryItemInput,
  type AdminCompleteDeliveryPaymentLine,
} from '../services/deliveryService';

interface AdminCompleteDeliveryModalProps {
  delivery: Delivery;
  onClose: () => void;
  onCompleted?: () => void;
}

type AdminPayChoice = '' | 'cash' | 'upi' | 'cheque' | 'credit' | 'split';

interface ItemDraft {
  delivery_item_id: string;
  product_id: string | null;
  product_name: string;
  sku: string;
  ordered_qty: number;
  free_quantity: number;
  rate: number;
  ordered_amount: number;
  delivered_qty: number;
  returned_qty: number;
  damaged_qty: number;
  delivered_free_qty: number;
  returned_free_qty: number;
  damaged_free_qty: number;
}

export function AdminCompleteDeliveryModal({
  delivery,
  onClose,
  onCompleted,
}: AdminCompleteDeliveryModalProps) {
  const qc = useQueryClient();

  const { data: items = [], isLoading: itemsLoading, error: itemsError } = useQuery({
    queryKey: ['delivery-items-complete', delivery.id],
    queryFn: () => getDeliveryItemsForCompletion(delivery),
  });

  const [drafts, setDrafts] = useState<ItemDraft[]>([]);
  const [payChoice, setPayChoice] = useState<AdminPayChoice>('');
  const [payAmount, setPayAmount] = useState('');
  const [upiRef, setUpiRef] = useState('');
  const [showQr, setShowQr] = useState(false);
  const [chequeNumber, setChequeNumber] = useState('');
  const [chequeBank, setChequeBank] = useState('');
  const [chequeDate, setChequeDate] = useState('');
  const [notes, setNotes] = useState('');

  // Split fields
  const [splitCash, setSplitCash] = useState('');
  const [splitUpi, setSplitUpi] = useState('');
  const [splitUpiRef, setSplitUpiRef] = useState('');
  const [showSplitQr, setShowSplitQr] = useState(false);
  const [splitCheque, setSplitCheque] = useState('');
  const [splitChequeNo, setSplitChequeNo] = useState('');
  const [splitCredit, setSplitCredit] = useState('');

  // Physical collector attribution: Admin office vs Assigned worker
  const [collectedBy, setCollectedBy] = useState<'admin_office' | 'worker'>('admin_office');
  const [formError, setFormError] = useState('');

  useEffect(() => {
    if (!items) return;
    setDrafts(
      items.map((it: DeliveryItem) => ({
        delivery_item_id: it.id,
        product_id: it.product_id,
        product_name: it.product_name,
        sku: it.sku,
        ordered_qty: Number(it.ordered_qty || 0),
        free_quantity: Number(it.free_quantity || 0),
        rate: Number(it.rate || 0),
        ordered_amount: Number(it.ordered_amount ?? it.amount ?? 0),
        delivered_qty: Number(it.ordered_qty || 0),
        returned_qty: 0,
        damaged_qty: 0,
        delivered_free_qty: Number(it.free_quantity || 0),
        returned_free_qty: 0,
        damaged_free_qty: 0,
      }))
    );
  }, [items]);

  const valuation = useMemo(() => {
    return calculateDeliveryValuation({
      delivery,
      items: drafts.map((d) => ({
        ordered_qty: d.ordered_qty,
        delivered_qty: d.delivered_qty,
        free_quantity: d.free_quantity,
        delivered_free_qty: d.delivered_free_qty,
        rate: d.rate,
        amount: d.ordered_amount,
        ordered_amount: d.ordered_amount,
      })),
    });
  }, [delivery, drafts]);

  const deliveredSubtotal = valuation.deliveredTotal;

  const existingPaid = useMemo(() => {
    return computeDeliveryPaymentCoverage(delivery.payments).totalCovered;
  }, [delivery.payments]);

  const remainingPayable = Math.max(0, Number((deliveredSubtotal - existingPaid).toFixed(2)));

  useEffect(() => {
    if (payChoice === 'cash' || payChoice === 'upi' || payChoice === 'cheque') {
      setPayAmount(remainingPayable > 0 ? String(remainingPayable) : '0');
    } else if (payChoice === 'credit') {
      setPayAmount('0');
    }
  }, [payChoice, remainingPayable]);

  const updateDraftQty = (idx: number, field: 'delivered_qty' | 'returned_qty' | 'damaged_qty' | 'delivered_free_qty', raw: number) => {
    setDrafts((prev) =>
      prev.map((row, i) => {
        if (i !== idx) return row;
        const val = Math.max(0, Math.floor(Number.isFinite(raw) ? raw : 0));
        if (field === 'delivered_free_qty') {
          const clampedFree = Math.min(row.free_quantity, val);
          return {
            ...row,
            delivered_free_qty: clampedFree,
            returned_free_qty: Math.max(0, row.free_quantity - clampedFree),
            damaged_free_qty: 0,
          };
        }
        const next = { ...row, [field]: Math.min(row.ordered_qty, val) };
        const sumOther = next.delivered_qty + next.returned_qty + next.damaged_qty;
        if (field === 'delivered_qty') {
          const rem = Math.max(0, row.ordered_qty - next.delivered_qty);
          next.returned_qty = Math.min(row.returned_qty, rem);
          next.damaged_qty = Math.max(0, rem - next.returned_qty);
        } else if (sumOther > row.ordered_qty) {
          next.delivered_qty = Math.max(0, row.ordered_qty - next.returned_qty - next.damaged_qty);
        }
        return next;
      })
    );
  };

  const completeMut = useMutation({
    mutationFn: async () => {
      setFormError('');
      if (!delivery.picklist_id) {
        throw new Error('This delivery has no picklist linkage; cannot complete via ledger RPC.');
      }

      if (remainingPayable > 0 && !payChoice) {
        throw new Error('Please explicitly select Cash, Online/UPI, Cheque, Credit/Udhari, or Split Payment.');
      }

      const deliveredItemsPayload: AdminCompleteDeliveryItemInput[] = drafts.map((d) => ({
        delivery_item_id: d.delivery_item_id,
        delivered_qty: d.delivered_qty,
        delivered_free_qty: d.delivered_free_qty,
        returned_qty: d.returned_qty,
        returned_free_qty: d.returned_free_qty,
        damaged_qty: d.damaged_qty,
        damaged_free_qty: d.damaged_free_qty,
      }));

      let primaryPayment: AdminCompleteDeliveryPaymentLine = {
        mode: 'credit',
        amount: 0,
        notes: notes.trim() || undefined,
      };
      let splitLines: AdminCompleteDeliveryPaymentLine[] | undefined;

      if (remainingPayable === 0) {
        primaryPayment = {
          mode: existingPaid > 0 ? 'cash' : 'credit',
          amount: 0,
          notes: notes.trim() || 'Zero remaining payable at delivery completion',
        };
      } else if (payChoice === 'credit') {
        primaryPayment = {
          mode: 'credit',
          amount: remainingPayable,
          notes: notes.trim() || 'Marked as Credit/Udhari by Admin',
        };
      } else if (payChoice === 'cash') {
        const amt = Number(payAmount);
        if (!Number.isFinite(amt) || amt <= 0) throw new Error('Enter a valid cash amount.');
        if (amt > remainingPayable + 0.01) throw new Error(`Cash amount exceeds remaining payable (${formatCurrency(remainingPayable)}).`);
        primaryPayment = { mode: 'cash', amount: amt, notes: notes.trim() || undefined };
      } else if (payChoice === 'upi') {
        const amt = Number(payAmount);
        const ref = upiRef.trim();
        if (!Number.isFinite(amt) || amt <= 0) throw new Error('Enter a valid UPI amount.');
        if (amt > remainingPayable + 0.01) throw new Error(`UPI amount exceeds remaining payable (${formatCurrency(remainingPayable)}).`);
        if (!ref) throw new Error('UTR / Transaction Reference number is required for Online/UPI payments.');
        primaryPayment = { mode: 'upi', amount: amt, reference_number: ref, notes: notes.trim() || undefined };
      } else if (payChoice === 'cheque') {
        const amt = Number(payAmount);
        if (!Number.isFinite(amt) || amt <= 0) throw new Error('Enter a valid cheque amount.');
        if (amt > remainingPayable + 0.01) throw new Error(`Cheque amount exceeds remaining payable (${formatCurrency(remainingPayable)}).`);
        if (!chequeNumber.trim()) throw new Error('Cheque number is required.');
        primaryPayment = {
          mode: 'cheque',
          amount: amt,
          cheque_number: chequeNumber.trim(),
          cheque_bank: chequeBank.trim() || undefined,
          cheque_date: chequeDate || undefined,
          notes: notes.trim() || undefined,
        };
      } else if (payChoice === 'split') {
        const cashVal = Number(splitCash || 0);
        const upiVal = Number(splitUpi || 0);
        const chkVal = Number(splitCheque || 0);
        const crVal = Number(splitCredit || 0);
        if (cashVal < 0 || upiVal < 0 || chkVal < 0 || crVal < 0) {
          throw new Error('Split payment amounts cannot be negative.');
        }
        const splitTotal = cashVal + upiVal + chkVal + crVal;
        if (Math.abs(splitTotal - remainingPayable) > 0.5) {
          throw new Error(`Split total (${formatCurrency(splitTotal)}) must match remaining payable (${formatCurrency(remainingPayable)}).`);
        }
        if (upiVal > 0 && !splitUpiRef.trim()) {
          throw new Error('UTR / Reference number is required for the UPI portion.');
        }
        if (chkVal > 0 && !splitChequeNo.trim()) {
          throw new Error('Cheque number is required for the Cheque portion.');
        }
        const lines: AdminCompleteDeliveryPaymentLine[] = [];
        if (cashVal > 0) lines.push({ mode: 'cash', amount: cashVal, notes: notes.trim() || undefined });
        if (upiVal > 0) lines.push({ mode: 'upi', amount: upiVal, reference_number: splitUpiRef.trim(), notes: notes.trim() || undefined });
        if (chkVal > 0) lines.push({ mode: 'cheque', amount: chkVal, cheque_number: splitChequeNo.trim(), notes: notes.trim() || undefined });
        if (crVal > 0) lines.push({ mode: 'credit', amount: crVal, notes: notes.trim() || 'Remaining balance marked Credit/Udhari' });
        if (lines.length === 0) throw new Error('Enter at least one split payment amount.');
        splitLines = lines;
        primaryPayment = lines[0];
      }

      const collectorWorkerId = collectedBy === 'worker' ? (delivery.worker_id || null) : null;

      return completeDeliveryAdmin({
        deliveryId: delivery.id,
        collectorWorkerId,
        deliveredItems: deliveredItemsPayload,
        payment: primaryPayment,
        payments: splitLines,
      });
    },
    onSuccess: () => {
      qc.invalidateQueries({ queryKey: QK.deliveries });
      qc.invalidateQueries({ queryKey: QK.payments });
      qc.invalidateQueries({ queryKey: QK.parties });
      qc.invalidateQueries({ queryKey: QK.routes });
      qc.invalidateQueries({ queryKey: QK.picklists });
      qc.invalidateQueries({ queryKey: QK.routeProfitability });
      qc.invalidateQueries({ queryKey: QK.dashboardStats });
      qc.invalidateQueries({ queryKey: QK.workerTodayRouteAny });
      qc.invalidateQueries({ queryKey: QK.workerHistoryAny });
      qc.invalidateQueries({ queryKey: QK.inventory });
      qc.invalidateQueries({ queryKey: QK.masterOperations });
      qc.invalidateQueries({ queryKey: QK.masterAllWorkers });
      toast.success('Delivery completed via authoritative financial ledger!');
      onCompleted?.();
      onClose();
    },
    onError: (e: Error) => {
      setFormError(e.message);
      toast.error(e.message);
    },
  });

  const unresolvedWithoutInvoice = drafts.some((d) => !d.product_id && d.delivered_qty > 0) && !delivery.invoice_id;
  const unresolvedWithInvoice = drafts.some((d) => !d.product_id && d.delivered_qty > 0) && !!delivery.invoice_id;

  return (
    <Modal
      open
      onClose={onClose}
      title={`Complete Delivery — ${delivery.party?.name || 'Customer'}`}
      size="lg"
    >
      <div className="space-y-4">
        <div className="flex flex-wrap items-center justify-between gap-2 text-xs bg-surface-50 dark:bg-surface-900/60 p-3 rounded-xl border border-surface-200 dark:border-surface-700">
          <div>
            <span className="text-surface-500">Invoice / Picklist: </span>
            <span className="font-mono font-bold text-surface-900 dark:text-white">
              {delivery.invoice?.invoice_number || delivery.picklist?.picklist_number || delivery.id.slice(0, 8)}
            </span>
          </div>
          {delivery.worker && (
            <div>
              <span className="text-surface-500">Assigned Worker: </span>
              <span className="font-semibold text-surface-900 dark:text-white">{delivery.worker.name}</span>
            </div>
          )}
        </div>

        {unresolvedWithInvoice && (
          <div className="flex items-start gap-2 p-2.5 rounded-lg bg-amber-50 dark:bg-amber-950/30 border border-amber-200 dark:border-amber-800 text-xs text-amber-800 dark:text-amber-200">
            <AlertCircle className="h-4 w-4 shrink-0 mt-0.5" />
            <span>One or more items have an unresolved SKU. Verified invoice collection proceeds normally; resolve SKUs later under Products → Unresolved Products.</span>
          </div>
        )}

        {unresolvedWithoutInvoice && (
          <div className="flex items-start gap-2 p-2.5 rounded-lg bg-danger-50 dark:bg-danger-950/30 border border-danger-200 dark:border-danger-800 text-xs text-danger-800 dark:text-danger-200">
            <AlertCircle className="h-4 w-4 shrink-0 mt-0.5" />
            <span>Unresolved SKU detected without a verified invoice. Map the SKU in Products before deducting unverified stock, or set delivered quantity to 0.</span>
          </div>
        )}

        {/* Line Items Section */}
        <div className="space-y-2">
          <div className="text-xs font-bold uppercase tracking-wider text-surface-500">
            Line Items (Delivered / Returned / Damaged / Free)
          </div>
          {itemsLoading ? (
            <div className="p-4 text-center text-xs text-surface-500">Loading delivery items...</div>
          ) : itemsError ? (
            <div className="p-3 text-xs text-danger-600 bg-danger-50 rounded-lg">{(itemsError as Error).message}</div>
          ) : drafts.length === 0 ? (
            <div className="p-3 text-xs text-surface-500 border border-dashed rounded-lg text-center">
              Zero item rows linked to this delivery.
            </div>
          ) : (
            <div className="max-h-60 overflow-y-auto space-y-2 pr-1">
              {drafts.map((row, idx) => (
                <div
                  key={row.delivery_item_id}
                  className="p-2.5 rounded-xl border border-surface-200 dark:border-surface-700 bg-white dark:bg-surface-800/70 space-y-2"
                >
                  <div className="flex items-center justify-between gap-2">
                    <div className="min-w-0">
                      <div className="text-xs font-semibold text-surface-900 dark:text-white truncate">{row.product_name}</div>
                      <div className="text-[11px] font-mono text-surface-500">
                        {row.sku} • Ord: {row.ordered_qty} {row.free_quantity > 0 ? `+ ${row.free_quantity} free` : ''} @ {formatCurrency(row.rate)}
                      </div>
                    </div>
                    <div className="text-xs font-bold text-primary-600 dark:text-primary-400">
                      {formatCurrency(
                        getItemDeliveredNetAmount({
                          ordered_qty: row.ordered_qty,
                          delivered_qty: row.delivered_qty,
                          rate: row.rate,
                          amount: row.ordered_amount,
                          ordered_amount: row.ordered_amount,
                        })
                      )}
                    </div>
                  </div>
                  <div className="grid grid-cols-2 sm:grid-cols-4 gap-2 text-[11px]">
                    <label className="block">
                      <span className="text-surface-500 block mb-0.5">Delivered</span>
                      <input
                        type="number"
                        min={0}
                        max={row.ordered_qty}
                        value={row.delivered_qty}
                        onChange={(e) => updateDraftQty(idx, 'delivered_qty', Number(e.target.value))}
                        className="w-full h-8 px-2 rounded border border-surface-300 dark:border-surface-600 bg-surface-50 dark:bg-surface-900 text-surface-900 dark:text-white"
                      />
                    </label>
                    <label className="block">
                      <span className="text-surface-500 block mb-0.5">Returned</span>
                      <input
                        type="number"
                        min={0}
                        max={row.ordered_qty}
                        value={row.returned_qty}
                        onChange={(e) => updateDraftQty(idx, 'returned_qty', Number(e.target.value))}
                        className="w-full h-8 px-2 rounded border border-surface-300 dark:border-surface-600 bg-surface-50 dark:bg-surface-900 text-surface-900 dark:text-white"
                      />
                    </label>
                    <label className="block">
                      <span className="text-surface-500 block mb-0.5">Damaged</span>
                      <input
                        type="number"
                        min={0}
                        max={row.ordered_qty}
                        value={row.damaged_qty}
                        onChange={(e) => updateDraftQty(idx, 'damaged_qty', Number(e.target.value))}
                        className="w-full h-8 px-2 rounded border border-surface-300 dark:border-surface-600 bg-surface-50 dark:bg-surface-900 text-surface-900 dark:text-white"
                      />
                    </label>
                    {row.free_quantity > 0 && (
                      <label className="block">
                        <span className="text-surface-500 block mb-0.5">Free Deliv</span>
                        <input
                          type="number"
                          min={0}
                          max={row.free_quantity}
                          value={row.delivered_free_qty}
                          onChange={(e) => updateDraftQty(idx, 'delivered_free_qty', Number(e.target.value))}
                          className="w-full h-8 px-2 rounded border border-surface-300 dark:border-surface-600 bg-surface-50 dark:bg-surface-900 text-surface-900 dark:text-white"
                        />
                      </label>
                    )}
                  </div>
                </div>
              ))}
            </div>
          )}
        </div>

        {/* Summary Strip */}
        <div className="grid grid-cols-3 gap-2 p-3 rounded-xl bg-surface-50 dark:bg-surface-900 border border-surface-200 dark:border-surface-700 text-xs">
          <div>
            <span className="text-surface-500 block">Delivered Value</span>
            <span className="font-bold text-surface-900 dark:text-white">{formatCurrency(deliveredSubtotal)}</span>
          </div>
          <div>
            <span className="text-surface-500 block">Already Paid</span>
            <span className="font-bold text-emerald-600">{formatCurrency(existingPaid)}</span>
          </div>
          <div>
            <span className="text-surface-500 block">Remaining Payable</span>
            <span className="font-black text-primary-600 dark:text-primary-400">{formatCurrency(remainingPayable)}</span>
          </div>
        </div>

        {/* Physical Collector attribution */}
        {delivery.worker_id && remainingPayable > 0 && (
          <div className="p-2.5 rounded-xl border border-surface-200 dark:border-surface-700 bg-surface-50/70 dark:bg-surface-900/40">
            <div className="text-[11px] font-bold uppercase text-surface-500 mb-1.5 flex items-center gap-1">
              <UserCheck className="h-3.5 w-3.5" /> Physical Cash / Payment Collector
            </div>
            <div className="grid grid-cols-2 gap-2 text-xs">
              <button
                type="button"
                onClick={() => setCollectedBy('admin_office')}
                className={`py-2 px-3 rounded-lg border font-medium text-left transition-colors ${
                  collectedBy === 'admin_office'
                    ? 'border-primary-500 bg-primary-50 dark:bg-primary-950/40 text-primary-700 dark:text-primary-300'
                    : 'border-surface-200 dark:border-surface-700 text-surface-600 dark:text-surface-400'
                }`}
              >
                Admin Office (Direct)
              </button>
              <button
                type="button"
                onClick={() => setCollectedBy('worker')}
                className={`py-2 px-3 rounded-lg border font-medium text-left transition-colors ${
                  collectedBy === 'worker'
                    ? 'border-primary-500 bg-primary-50 dark:bg-primary-950/40 text-primary-700 dark:text-primary-300'
                    : 'border-surface-200 dark:border-surface-700 text-surface-600 dark:text-surface-400'
                }`}
              >
                Assigned Worker ({delivery.worker?.name || 'Worker'})
              </button>
            </div>
          </div>
        )}

        {/* Explicit Payment Mode Selection */}
        {remainingPayable > 0 && (
          <div className="space-y-3">
            <div className="text-xs font-bold uppercase tracking-wider text-surface-500">
              Payment / Settlement Decision (Required)
            </div>
            <div className="grid grid-cols-2 sm:grid-cols-5 gap-2">
              {(
                [
                  { id: 'cash', label: 'Cash' },
                  { id: 'upi', label: 'Online / UPI' },
                  { id: 'cheque', label: 'Cheque' },
                  { id: 'credit', label: 'Credit / Udhari' },
                  { id: 'split', label: 'Split Pay' },
                ] as const
              ).map((opt) => (
                <button
                  key={opt.id}
                  type="button"
                  onClick={() => {
                    setPayChoice(opt.id);
                    setFormError('');
                  }}
                  className={`py-2 px-2.5 rounded-lg border text-xs font-semibold transition-all ${
                    payChoice === opt.id
                      ? 'border-primary-600 bg-primary-600 text-white shadow-xs'
                      : 'border-surface-200 dark:border-surface-700 bg-white dark:bg-surface-800 text-surface-700 dark:text-surface-200 hover:border-primary-400'
                  }`}
                >
                  {opt.id === 'split' && <Split className="h-3 w-3 inline mr-1" />}
                  {opt.label}
                </button>
              ))}
            </div>

            {payChoice === 'credit' && (
              <div className="p-3 rounded-lg bg-amber-50 dark:bg-amber-950/30 border border-amber-200 dark:border-amber-800 text-xs text-amber-800 dark:text-amber-200">
                Remaining <strong>{formatCurrency(remainingPayable)}</strong> will be marked as <strong>Explicit Credit / Udhari</strong>. Zero collection will be counted.
              </div>
            )}

            {(payChoice === 'cash' || payChoice === 'upi' || payChoice === 'cheque') && (
              <div className="space-y-2.5 p-3 rounded-xl border border-surface-200 dark:border-surface-700 bg-surface-50/50 dark:bg-surface-900/30">
                <Input
                  label="Payment Amount (₹)"
                  type="number"
                  min={0.01}
                  step="0.01"
                  max={remainingPayable}
                  value={payAmount}
                  onChange={(e) => setPayAmount(e.target.value)}
                />
                {Number(payAmount || 0) > 0 && Number(payAmount || 0) < remainingPayable && (
                  <p className="text-[11px] text-amber-600 dark:text-amber-400">
                    Partial payment: remaining {formatCurrency(remainingPayable - Number(payAmount || 0))} stays unpaid until paid or explicitly marked Credit.
                  </p>
                )}

                {payChoice === 'upi' && (
                  <div className="space-y-1.5">
                    <div className="flex gap-2 items-end">
                      <div className="flex-1">
                        <Input
                          label="UTR / Transaction Reference *"
                          placeholder="Enter 12-digit UTR or txn ref"
                          value={upiRef}
                          onChange={(e) => setUpiRef(e.target.value)}
                        />
                      </div>
                      <Button
                        type="button"
                        size="sm"
                        variant="outline"
                        icon={<QrCode className="h-4 w-4" />}
                        onClick={() => setShowQr(true)}
                      >
                        QR
                      </Button>
                    </div>
                    <p className="text-[11px] text-amber-600 dark:text-amber-400">
                      Recorded as Pending Bank Verification — not counted as verified until verified.
                    </p>
                  </div>
                )}

                {payChoice === 'cheque' && (
                  <div className="grid grid-cols-1 sm:grid-cols-3 gap-2">
                    <Input label="Cheque No. *" value={chequeNumber} onChange={(e) => setChequeNumber(e.target.value)} />
                    <Input label="Bank Name" value={chequeBank} onChange={(e) => setChequeBank(e.target.value)} />
                    <Input label="Cheque Date" type="date" value={chequeDate} onChange={(e) => setChequeDate(e.target.value)} />
                  </div>
                )}
              </div>
            )}

            {payChoice === 'split' && (
              <div className="space-y-2.5 p-3 rounded-xl border border-surface-200 dark:border-surface-700 bg-surface-50/50 dark:bg-surface-900/30">
                <div className="grid grid-cols-2 sm:grid-cols-4 gap-2">
                  <Input label="Cash (₹)" type="number" min={0} value={splitCash} onChange={(e) => setSplitCash(e.target.value)} />
                  <Input label="UPI (₹)" type="number" min={0} value={splitUpi} onChange={(e) => setSplitUpi(e.target.value)} />
                  <Input label="Cheque (₹)" type="number" min={0} value={splitCheque} onChange={(e) => setSplitCheque(e.target.value)} />
                  <Input label="Credit (₹)" type="number" min={0} value={splitCredit} onChange={(e) => setSplitCredit(e.target.value)} />
                </div>
                {Number(splitUpi || 0) > 0 && (
                  <div className="flex gap-2 items-end">
                    <div className="flex-1">
                      <Input
                        label="UPI UTR / Ref *"
                        placeholder="Required for UPI leg"
                        value={splitUpiRef}
                        onChange={(e) => setSplitUpiRef(e.target.value)}
                      />
                    </div>
                    <Button type="button" size="sm" variant="outline" icon={<QrCode className="h-4 w-4" />} onClick={() => setShowSplitQr(true)}>
                      QR
                    </Button>
                  </div>
                )}
                {Number(splitCheque || 0) > 0 && (
                  <Input label="Cheque No. *" placeholder="Required for Cheque leg" value={splitChequeNo} onChange={(e) => setSplitChequeNo(e.target.value)} />
                )}
              </div>
            )}

            <Input
              label="Notes (Optional — stored separately from UTR)"
              placeholder="Delivery or settlement remarks"
              value={notes}
              onChange={(e) => setNotes(e.target.value)}
            />
          </div>
        )}

        {formError && (
          <div className="p-2.5 rounded-lg bg-danger-50 dark:bg-danger-950/40 border border-danger-200 dark:border-danger-800 text-xs text-danger-700 dark:text-danger-300 flex items-start gap-2">
            <AlertCircle className="h-4 w-4 shrink-0 mt-0.5" />
            <span>{formError}</span>
          </div>
        )}

        <div className="flex justify-end gap-2 pt-2 border-t border-surface-200 dark:border-surface-700">
          <Button variant="secondary" type="button" onClick={onClose}>
            Cancel
          </Button>
          <Button
            variant="primary"
            type="button"
            icon={<CheckCircle2 className="h-4 w-4" />}
            loading={completeMut.isPending}
            disabled={itemsLoading || unresolvedWithoutInvoice}
            onClick={() => completeMut.mutate()}
          >
            Complete Delivery
          </Button>
        </div>
      </div>

      {showQr && (
        <UPIQRPayment
          amount={Number(payAmount) || remainingPayable}
          partyName={delivery.party?.name}
          initialRefNumber={upiRef}
          onClose={() => setShowQr(false)}
          onMarkDone={(ref) => {
            setUpiRef(ref);
            setShowQr(false);
          }}
        />
      )}

      {showSplitQr && (
        <UPIQRPayment
          amount={Number(splitUpi) || 0}
          partyName={delivery.party?.name}
          initialRefNumber={splitUpiRef}
          onClose={() => setShowSplitQr(false)}
          onMarkDone={(ref) => {
            setSplitUpiRef(ref);
            setShowSplitQr(false);
          }}
        />
      )}
    </Modal>
  );
}
