import { supabase, isMockMode } from '@/lib/supabase';
import { mockStore } from '@/lib/mockStore';
import type { Picklist, PicklistItem, PicklistDeletePreview, PicklistDeleteResult } from '@/lib/database.types';

const ARCHIVED_SUFFIX_RE = /__ARCH_\d{14}$/;

export function isArchivedPicklistNumber(value?: string | null): boolean {
  return typeof value === 'string' && ARCHIVED_SUFFIX_RE.test(value);
}

export async function getPicklists(): Promise<Picklist[]> {
  try {
    const { data, error } = await supabase
      .from('picklists')
      .select('*, route:routes(id, name, code), worker:workers!picklists_worker_id_fkey(id, name)')
      .not('picklist_number', 'like', '%\\_\\_ARCH\\_%')
      .order('created_at', { ascending: false });
    if (error || !data) {
      return isMockMode()
        ? mockStore.getPicklists().filter((pl) => !isArchivedPicklistNumber(pl.picklist_number))
        : [];
    }
    return (data as Picklist[]).filter((pl) => !isArchivedPicklistNumber(pl.picklist_number));
  } catch {
    return isMockMode()
      ? mockStore.getPicklists().filter((pl) => !isArchivedPicklistNumber(pl.picklist_number))
      : [];
  }
}

export async function getPicklist(id: string): Promise<Picklist> {
  try {
    const { data: picklist, error: plErr } = await supabase
      .from('picklists')
      .select('*, route:routes(id, name, code), worker:workers!picklists_worker_id_fkey(id, name)')
      .eq('id', id)
      .single();

    if (plErr || !picklist) {
      if (isMockMode()) {
        const found = mockStore.getPicklists().find((pl) => pl.id === id);
        if (found) return found;
      }
      throw new Error('Picklist not found');
    }

    const { data: items } = await supabase
      .from('picklist_items')
      .select('*, party:parties(id, name, code), product:products(id, name, sku)')
      .eq('picklist_id', id);

    return {
      ...(picklist as Picklist),
      items: (items ?? []) as PicklistItem[],
    };
  } catch (err) {
    if (isMockMode()) {
      const found = mockStore.getPicklists().find((pl) => pl.id === id);
      if (found) return found;
    }
    throw err instanceof Error ? err : new Error('Picklist not found');
  }
}

export async function assignPicklistWorker(id: string, workerId: string | null): Promise<void> {
  try {
    const updateData: Partial<Picklist> = {
      worker_id: workerId,
      status: workerId ? 'assigned' : 'confirmed',
    };
    await supabase.from('picklists').update(updateData).eq('id', id);
    await supabase.from('deliveries').update({ worker_id: workerId }).eq('picklist_id', id);
  } catch {
    // fallback
  }
  if (isMockMode()) {
    mockStore.savePicklist({ id, worker_id: workerId, status: workerId ? 'assigned' : 'confirmed' });
  }
}

export async function updatePicklistStatus(id: string, status: Picklist['status'], workerId?: string): Promise<void> {
  try {
    const updateData: Partial<Picklist> = { status };
    if (workerId) updateData.worker_id = workerId;

    await supabase
      .from('picklists')
      .update(updateData)
      .eq('id', id);
  } catch {
    // fallback
  }
  if (isMockMode()) {
    mockStore.savePicklist({ id, status, worker_id: workerId });
  }
}

export async function getPicklistDeletePreview(picklistId: string): Promise<PicklistDeletePreview> {
  if (isMockMode()) {
    const pl = mockStore.getPicklists().find((p) => p.id === picklistId);
    const deliveries = mockStore.getDeliveries().filter((d) => d.picklist_id === picklistId);
    const payments = mockStore.getPayments().filter((p) => p.picklist_id === picklistId);
    const settledDeliveries = deliveries.filter((d) => ['delivered', 'partial', 'refused', 'failed'].includes(d.status)).length;
    const canDelete = payments.length === 0 && settledDeliveries === 0 && pl?.status !== 'completed';
    return {
      picklist_id: picklistId,
      picklist_number: pl?.picklist_number || '',
      route_id: pl?.route_id || null,
      route_code: '',
      route_name: '',
      status: pl?.status || 'draft',
      deliveries: deliveries.length,
      delivery_items: 0,
      invoices: 0,
      invoice_items: 0,
      picklist_items: 0,
      load_items: 0,
      payments: payments.length,
      financial_records: 0,
      allocations: 0,
      settled_deliveries: settledDeliveries,
      expenses: 0,
      inventory_movements: 0,
      exceptions: 0,
      can_delete: canDelete,
      block_reason: canDelete ? null : 'Blocked: Picklist session contains completed deliveries or payment history.',
    };
  }

  const { data, error } = await (supabase.rpc as any)('get_picklist_delete_preview', {
    p_picklist_id: picklistId,
  });

  if (error || !data) {
    throw new Error(error?.message || 'Failed to inspect picklist session deletion eligibility.');
  }

  return data as PicklistDeletePreview;
}

export async function deletePicklistSessionAdmin(
  picklistId: string,
  reason: string
): Promise<PicklistDeleteResult> {
  if (isMockMode()) {
    mockStore.deletePicklist(picklistId);
    return {
      success: true,
      picklist_id: picklistId,
      picklist_number: '',
      route_id: null,
      invoices_deleted: 0,
      invoice_items_deleted: 0,
      deliveries_deleted: 0,
      delivery_items_deleted: 0,
      picklist_items_deleted: 0,
      load_items_deleted: 0,
      message: 'Picklist deleted from mock store.',
    };
  }

  const { data, error } = await (supabase.rpc as any)('delete_picklist_session_admin', {
    p_picklist_id: picklistId,
    p_confirm: true,
    p_reason: reason.trim(),
  });

  if (error) {
    throw new Error(error.message || 'Picklist session deletion rejected.');
  }

  return data as PicklistDeleteResult;
}

export async function deletePicklist(id: string, reason: string = 'Admin picklist session deletion'): Promise<void> {
  await deletePicklistSessionAdmin(id, reason);
}

export async function adminAuthorizeRouteReconciliation(
  picklistId: string,
  action: 'approve' | 'reject',
  notes?: string
): Promise<any> {
  const { data, error } = await supabase.rpc('admin_authorize_route_reconciliation', {
    p_picklist_id: picklistId,
    p_action: action,
    p_notes: notes || null,
  });

  if (error) {
    throw new Error(`Reconciliation authorization failed: ${error.message}`);
  }

  // Update mockStore ONLY in mock mode
  if (isMockMode() && action === 'approve') {
    const pl = mockStore.getPicklists().find((p) => p.id === picklistId);
    if (pl) {
      mockStore.savePicklist({
        ...pl,
        status: 'completed',
        completed_at: new Date().toISOString(),
      });
    }
  }

  return data;
}

export async function getRouteStockExceptions(picklistId: string) {
  const { data, error } = await supabase
    .from('route_stock_exceptions')
    .select('*')
    .eq('picklist_id', picklistId)
    .order('created_at', { ascending: false });

  if (error) return [];
  return data || [];
}

export interface PicklistResetPreview {
  picklist_id: string;
  picklist_number: string;
  route_name: string | null;
  picklist_status: string;
  mode: 'payments_only' | 'entire_route';
  deliveries_count: number;
  completed_deliveries_count: number;
  credit_deliveries_count: number;
  active_payments_count: number;
  active_payments_amount: number;
  inventory_movements_count: number;
  can_reset: boolean;
  block_reason: string | null;
}

export async function getPicklistResetPreview(
  picklistId: string,
  mode: 'payments_only' | 'entire_route'
): Promise<PicklistResetPreview> {
  const { data, error } = await (supabase.rpc as any)('admin_get_picklist_reset_preview', {
    p_picklist_id: picklistId,
    p_mode: mode,
  });
  if (error) throw new Error(error.message);
  return data as PicklistResetPreview;
}

export async function resetRoutePaymentsAdmin(picklistId: string, reason: string): Promise<any> {
  if (!reason.trim()) throw new Error('Correction reason is required.');
  const { data, error } = await (supabase.rpc as any)('admin_reset_route_payments', {
    p_picklist_id: picklistId,
    p_reason: reason.trim(),
    p_confirm: true,
  });
  if (error) throw new Error(error.message);
  return data;
}

export async function resetEntireRouteAdmin(picklistId: string, reason: string): Promise<any> {
  if (!reason.trim()) throw new Error('Correction reason is required.');
  const { data, error } = await (supabase.rpc as any)('admin_reset_entire_route', {
    p_picklist_id: picklistId,
    p_reason: reason.trim(),
    p_confirm: true,
  });
  if (error) throw new Error(error.message);
  return data;
}
