import type { Delivery, DeliveryItem, Payment } from '@/lib/database.types';

export interface ValuationItemInput {
  ordered_qty: number;
  delivered_qty: number;
  free_quantity?: number;
  delivered_free_qty?: number;
  rate: number;
  /** Net commercial line amount from SAP invoice/delivery item (after scheme discount & GST). */
  amount?: number | null;
  /** Original ordered net commercial line amount, preserved across partial edits/completions. */
  ordered_amount?: number | null;
}

export interface DeliveryValuationResult {
  officialBillTotal: number;
  orderedItemsNetSum: number;
  deliveredItemsNetSum: number;
  deliveredTotal: number;
  isFullCommercialDelivery: boolean;
  isAllZeroDelivery: boolean;
}

export function round2(value: number): number {
  return Math.round((Number(value || 0) + Number.EPSILON) * 100) / 100;
}

/**
 * Authoritative ordered net commercial amount for one line item.
 * Free scheme lines (ordered_qty <= 0) always have 0 commercial value.
 * Prefers stored SAP net line amount (`ordered_amount` / `amount`), falling back
 * to `ordered_qty * rate` only when no stored net line amount is present.
 */
export function getItemOrderedNetAmount(item: ValuationItemInput): number {
  const orderedQty = Number(item.ordered_qty || 0);
  if (orderedQty <= 0) return 0;

  const storedOrdered = Number(item.ordered_amount || 0);
  if (storedOrdered > 0) return round2(storedOrdered);

  const storedAmount = Number(item.amount || 0);
  if (storedAmount > 0) return round2(storedAmount);

  return round2(orderedQty * Number(item.rate || 0));
}

/**
 * Delivered net commercial value for a single line item, prorated cleanly from
 * its authoritative SAP net amount (`ordered_amount` / `amount`). Free quantities
 * always carry ₹0 commercial charge.
 */
export function getItemDeliveredNetAmount(item: ValuationItemInput): number {
  const orderedQty = Number(item.ordered_qty || 0);
  const deliveredQty = Number(item.delivered_qty || 0);
  if (orderedQty <= 0 || deliveredQty <= 0) return 0;

  const orderedNet = getItemOrderedNetAmount(item);
  if (deliveredQty >= orderedQty) return orderedNet;

  return round2(orderedNet * (deliveredQty / orderedQty));
}

/**
 * Single authoritative frontend delivery valuation helper matching backend
 * PostgreSQL `complete_delivery_with_ledger` and `preview_delivery_valuation`.
 *
 * - Full commercial delivery uses verified SAP `net_amount` (`officialBillTotal`),
 *   preserving scheme discounts, GST, and SAP invoice round-off exactly.
 * - Partial delivery prorates verified item net amounts and any invoice round-off
 *   proportionally; free quantities never add commercial value.
 */
export function calculateDeliveryValuation(params: {
  delivery?: Pick<Delivery, 'total_amount' | 'invoice'> | null;
  officialBillTotal?: number;
  items: ValuationItemInput[];
}): DeliveryValuationResult {
  const officialBillTotal = round2(
    params.officialBillTotal !== undefined
      ? params.officialBillTotal
      : Number(params.delivery?.invoice?.net_amount || params.delivery?.total_amount || 0)
  );

  if (!params.items || params.items.length === 0) {
    return {
      officialBillTotal,
      orderedItemsNetSum: 0,
      deliveredItemsNetSum: 0,
      deliveredTotal: officialBillTotal,
      isFullCommercialDelivery: officialBillTotal > 0,
      isAllZeroDelivery: officialBillTotal === 0,
    };
  }

  let orderedItemsNetSum = 0;
  let deliveredItemsNetSum = 0;
  let isFullCommercialDelivery = true;
  let isAllZeroDelivery = true;

  for (const item of params.items) {
    const orderedQty = Number(item.ordered_qty || 0);
    const deliveredQty = Number(item.delivered_qty || 0);
    const deliveredFree = Number(item.delivered_free_qty || 0);

    if (deliveredQty !== orderedQty) {
      isFullCommercialDelivery = false;
    }
    if (deliveredQty > 0 || deliveredFree > 0) {
      isAllZeroDelivery = false;
    }

    orderedItemsNetSum += getItemOrderedNetAmount(item);
    deliveredItemsNetSum += getItemDeliveredNetAmount(item);
  }

  orderedItemsNetSum = round2(orderedItemsNetSum);
  deliveredItemsNetSum = round2(deliveredItemsNetSum);

  let deliveredTotal = 0;
  if (isAllZeroDelivery && deliveredItemsNetSum === 0) {
    deliveredTotal = 0;
  } else if (isFullCommercialDelivery && officialBillTotal > 0) {
    deliveredTotal = officialBillTotal;
  } else if (officialBillTotal > 0 && orderedItemsNetSum > 0) {
    deliveredTotal = round2(officialBillTotal * (deliveredItemsNetSum / orderedItemsNetSum));
  } else {
    deliveredTotal = deliveredItemsNetSum;
  }

  return {
    officialBillTotal,
    orderedItemsNetSum,
    deliveredItemsNetSum,
    deliveredTotal,
    isFullCommercialDelivery,
    isAllZeroDelivery,
  };
}

/**
 * Computes active realized + pending settlement (UPI pending verification, pending cheque)
 * coverage for a delivery, excluding reversed, bounced, cancelled, rejected, and credit entries.
 */
export function computeDeliveryPaymentCoverage(payments: Payment[] | undefined | null): {
  realizedPaid: number;
  pendingSettlementPaid: number;
  totalCovered: number;
} {
  let realizedPaid = 0;
  let pendingSettlementPaid = 0;

  for (const p of payments || []) {
    if (['reversed', 'bounced', 'cancelled', 'rejected'].includes(p.status)) continue;
    if (p.verification_status === 'rejected') continue;
    if (p.payment_mode === 'credit') continue;

    const amt = Number(p.amount || 0);
    if (amt <= 0) continue;

    if (
      (p.payment_mode === 'cash' && ['collected', 'cleared'].includes(p.status)) ||
      (p.payment_mode === 'cheque' && p.status === 'cleared') ||
      (p.payment_mode === 'upi' && p.verification_status === 'verified' && ['collected', 'cleared'].includes(p.status))
    ) {
      realizedPaid += amt;
    } else if (
      (p.payment_mode === 'upi' && p.verification_status === 'pending_verification') ||
      (p.payment_mode === 'cheque' && p.status === 'pending')
    ) {
      pendingSettlementPaid += amt;
    }
  }

  realizedPaid = round2(realizedPaid);
  pendingSettlementPaid = round2(pendingSettlementPaid);
  return {
    realizedPaid,
    pendingSettlementPaid,
    totalCovered: round2(realizedPaid + pendingSettlementPaid),
  };
}

export function getAuthoritativeDeliveryItemOrderedAmount(item: Pick<DeliveryItem, 'ordered_amount' | 'amount' | 'ordered_qty' | 'rate'>): number {
  return getItemOrderedNetAmount({
    ordered_qty: Number(item.ordered_qty || 0),
    delivered_qty: Number(item.ordered_qty || 0),
    rate: Number(item.rate || 0),
    amount: Number(item.amount || 0),
    ordered_amount: item.ordered_amount != null ? Number(item.ordered_amount) : null,
  });
}
