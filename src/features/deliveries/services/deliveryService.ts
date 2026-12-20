import { supabase, isMockMode } from '@/lib/supabase';
import { isArchivedPicklistNumber } from '@/features/picklists/services/picklistService';
import { mockStore } from '@/lib/mockStore';
import type { Delivery, DeliveryItem, PaymentMode } from '@/lib/database.types';

export interface AdminCompleteDeliveryItemInput {
  delivery_item_id: string;
  delivered_qty: number;
  delivered_free_qty: number;
  returned_qty: number;
  returned_free_qty: number;
  damaged_qty: number;
  damaged_free_qty: number;
}

export interface AdminCompleteDeliveryPaymentLine {
  mode: PaymentMode;
  amount: number;
  reference_number?: string;
  cheque_number?: string;
  cheque_date?: string;
  cheque_bank?: string;
  notes?: string;
}

export interface AdminCompleteDeliveryInput {
  deliveryId: string;
  collectorWorkerId: string | null;
  deliveredItems: AdminCompleteDeliveryItemInput[];
  payment: AdminCompleteDeliveryPaymentLine;
  payments?: AdminCompleteDeliveryPaymentLine[];
}

export async function getDeliveries(): Promise<Delivery[]> {
  if (isMockMode()) {
    return mockStore.getDeliveries();
  }

  const { data, error } = await supabase
    .from('deliveries')
    .select('*, party:parties(*), worker:workers(*), invoice:invoices(*), picklist:picklists(*), payments(*)')
    .order('created_at', { ascending: false });

  if (error) {
    throw new Error(`Failed to fetch deliveries: ${error.message}`);
  }
  if (!data) return [];

  // Defense-in-depth: Deduplicate by canonical identity (invoice_id, or picklist_id + party_id)
  // and exclude deliveries belonging to __ARCH_<timestamp> archived reset sessions.
  const seen = new Map<string, Delivery>();
  for (const d of (data as Delivery[])) {
    if (
      isArchivedPicklistNumber(d.picklist?.picklist_number) ||
      isArchivedPicklistNumber(d.invoice?.invoice_number)
    ) {
      continue;
    }
    const key = d.invoice_id
      ? `inv:${d.invoice_id}`
      : (d.picklist_id && d.party_id)
      ? `pl:${d.picklist_id}_${d.party_id}`
      : `id:${d.id}`;
    const existing = seen.get(key);
    if (!existing) {
      seen.set(key, d);
    } else if (Number(existing.total_amount || 0) === 0 && Number(d.total_amount || 0) > 0) {
      seen.set(key, d);
    }
  }
  return Array.from(seen.values());
}

/** Fetch canonical delivery_items for a delivery; auto-heal from invoice_items when missing */
export async function getDeliveryItemsForCompletion(delivery: Pick<Delivery, 'id' | 'invoice_id' | 'picklist_id' | 'party_id'>): Promise<DeliveryItem[]> {
  if (isMockMode()) {
    return mockStore.getDeliveryItems().filter((i) => i.delivery_id === delivery.id);
  }

  const { data: existing, error } = await supabase
    .from('delivery_items')
    .select('*')
    .eq('delivery_id', delivery.id)
    .order('id', { ascending: true });

  if (error) {
    throw new Error(`Failed to fetch delivery items: ${error.message}`);
  }
  if (existing && existing.length > 0) {
    return existing as DeliveryItem[];
  }

  // Auto-heal from invoice_items if invoice_id is linked so complete_delivery_with_ledger gets canonical delivery_item_ids
  if (delivery.invoice_id) {
    const { data: invItems } = await supabase
      .from('invoice_items')
      .select('*')
      .eq('invoice_id', delivery.invoice_id);

    if (invItems && invItems.length > 0) {
      const toInsert = invItems.map((ii) => ({
        delivery_id: delivery.id,
        product_id: ii.product_id,
        sku: ii.sku,
        product_name: ii.product_name,
        ordered_qty: ii.quantity,
        delivered_qty: 0,
        delivered_free_qty: 0,
        returned_qty: 0,
        returned_free_qty: 0,
        damaged_qty: 0,
        damaged_free_qty: 0,
        free_quantity: ii.free_quantity || 0,
        rate: ii.rate,
        amount: ii.amount,
        ordered_amount: ii.amount,
      }));
      const { data: inserted } = await supabase
        .from('delivery_items')
        .insert(toInsert)
        .select('*');
      if (inserted && inserted.length > 0) {
        return inserted as DeliveryItem[];
      }
    }
  }

  return [];
}

/** Unified Admin & Worker delivery completion via authoritative complete_delivery_with_ledger RPC */
export async function completeDeliveryAdmin(input: AdminCompleteDeliveryInput): Promise<Record<string, any>> {
  if (isMockMode()) {
    for (const item of input.deliveredItems) {
      mockStore.updateDeliveryItem(item.delivery_item_id, {
        delivered_qty: item.delivered_qty,
        delivered_free_qty: item.delivered_free_qty,
        returned_qty: item.returned_qty,
        returned_free_qty: item.returned_free_qty,
        damaged_qty: item.damaged_qty,
        damaged_free_qty: item.damaged_free_qty,
      });
    }
    mockStore.saveDelivery({
      id: input.deliveryId,
      status: 'delivered',
      delivered_at: new Date().toISOString(),
      collected_amount: input.payment.mode === 'credit' ? 0 : input.payment.amount,
      payment_mode: input.payment.mode,
    });
    return { success: true };
  }

  const { data, error } = await supabase.rpc('complete_delivery_with_ledger', {
    p_delivery_id: input.deliveryId,
    p_worker_id: input.collectorWorkerId,
    p_items: input.deliveredItems,
    p_payment_mode: input.payment.mode,
    p_payment_amount: input.payment.amount,
    p_reference_number: input.payment.reference_number || null,
    p_cheque_number: input.payment.cheque_number || null,
    p_cheque_date: input.payment.cheque_date || null,
    p_cheque_bank: input.payment.cheque_bank || null,
    p_notes: input.payment.notes || null,
    p_payments: input.payments && input.payments.length > 0 ? input.payments : null,
  });

  if (error) {
    throw new Error(`Delivery completion failed: ${error.message}`);
  }

  return (data as Record<string, any>) || { success: true };
}

export async function updateDeliveryStatus(
  id: string,
  status: Delivery['status'],
  notes?: string
): Promise<void> {
  if (status === 'delivered' || status === 'partial') {
    throw new Error('Cannot directly force delivered/partial status. Use Complete Delivery so items, ledger, and payment are recorded atomically.');
  }

  const updateData: Record<string, unknown> = { status };
  if (notes !== undefined) updateData.notes = notes;

  if (isMockMode()) {
    mockStore.saveDelivery({ id, status, ...(notes !== undefined ? { notes } : {}) });
    return;
  }

  const { error } = await supabase.from('deliveries').update(updateData).eq('id', id);
  if (error) throw new Error(error.message);
}

export async function deleteDelivery(id: string, reason = 'Removed by admin'): Promise<void> {
  if (isMockMode()) {
    mockStore.deleteDelivery(id);
    return;
  }

  const { error } = await supabase.rpc('admin_remove_delivery_from_route', {
    p_delivery_id: id,
    p_reason: reason,
  });
  if (error) throw new Error(error.message);
}

export async function assignDeliveryWorker(id: string, workerId: string | null): Promise<void> {
  if (isMockMode()) {
    mockStore.saveDelivery({ id, worker_id: workerId });
    return;
  }

  const { error } = await supabase.rpc('assign_delivery_worker_admin', {
    p_delivery_id: id,
    p_worker_id: workerId,
  });
  if (error) throw new Error(error.message);
}

export async function addPartyToRouteAdmin(picklistId: string, partyId: string): Promise<{ delivery_id: string }> {
  const { data, error } = await supabase.rpc('admin_add_party_to_route', {
    p_picklist_id: picklistId,
    p_party_id: partyId,
  });
  if (error) throw new Error(error.message);
  return data as { delivery_id: string };
}

export async function mutatePendingDeliveryItemAdmin(params: {
  deliveryId: string;
  action: 'add' | 'update_qty' | 'delete';
  deliveryItemId?: string;
  productId?: string;
  qty?: number;
}): Promise<{ new_total_amount: number }> {
  const { data, error } = await supabase.rpc('admin_mutate_pending_delivery_item', {
    p_delivery_id: params.deliveryId,
    p_action: params.action,
    p_delivery_item_id: params.deliveryItemId ?? null,
    p_product_id: params.productId ?? null,
    p_qty: params.qty ?? null,
  });
  if (error) throw new Error(error.message);
  return data as { new_total_amount: number };
}

export interface DeliveryResetPreview {
  delivery_id: string;
  party_name: string;
  invoice_number: string | null;
  picklist_number: string | null;
  delivery_status: string;
  delivered_amount: number;
  collected_amount: number;
  active_payments_count: number;
  active_payments_amount: number;
  inventory_movements_count: number;
  sale_ledger_amount: number;
  can_reset: boolean;
  block_reason: string | null;
}

export async function getDeliveryResetPreview(deliveryId: string): Promise<DeliveryResetPreview> {
  const { data, error } = await (supabase.rpc as any)('admin_get_delivery_reset_preview', {
    p_delivery_id: deliveryId,
  });
  if (error) throw new Error(error.message);
  return data as DeliveryResetPreview;
}

export async function resetPartyDeliveryAdmin(deliveryId: string, reason: string): Promise<any> {
  if (!reason.trim()) throw new Error('Correction reason is required.');
  const { data, error } = await (supabase.rpc as any)('admin_reset_party_delivery', {
    p_delivery_id: deliveryId,
    p_reason: reason.trim(),
    p_confirm: true,
  });
  if (error) throw new Error(error.message);
  return data;
}
