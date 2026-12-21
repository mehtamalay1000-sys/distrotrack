import { supabase, isMockMode } from '@/lib/supabase';
import { mockStore } from '@/lib/mockStore';
import type { Route, RouteDeletePreview } from '@/lib/database.types';

export interface ActorInfo {
  userId?: string;
  userName?: string;
  role?: string;
}

export async function getRoutes(): Promise<Route[]> {
  try {
    const { data, error } = await supabase
      .from('routes')
      .select('*, worker:workers(*)')
      .order('code');
    if (error || !data) {
      return isMockMode() ? mockStore.getRoutes() : [];
    }
    return data as Route[];
  } catch {
    return isMockMode() ? mockStore.getRoutes() : [];
  }
}


export async function createRoute(input: { name: string; code: string; description?: string; assigned_worker_id?: string }): Promise<Route> {
  try {
    const { data, error } = await supabase
      .from('routes')
      .insert({
        name: input.name,
        code: input.code,
        description: input.description ?? null,
        assigned_worker_id: input.assigned_worker_id || null,
        status: 'active',
      })
      .select()
      .single();
    if (error || !data) {
      if (isMockMode()) {
        return mockStore.saveRoute(input);
      }
      throw new Error(`Failed to create route: ${error?.message || 'Unknown database error'}`);
    }
    if (isMockMode()) {
      mockStore.saveRoute(data as Route);
    }
    return data as Route;
  } catch (err: any) {
    if (isMockMode()) {
      return mockStore.saveRoute(input);
    }
    throw err;
  }
}

export async function updateRoute(id: string, input: Partial<Route>): Promise<Route> {
  try {
    const { data, error } = await supabase
      .from('routes')
      .update(input)
      .eq('id', id)
      .select()
      .single();

    // If worker assigned, propagate to picklists and deliveries on this route
    if (input.assigned_worker_id !== undefined) {
      const workerId = input.assigned_worker_id;
      await supabase
        .from('picklists')
        .update({
          worker_id: workerId,
          status: workerId ? 'assigned' : 'confirmed',
        })
        .eq('route_id', id)
        .neq('status', 'completed');

      await supabase
        .from('deliveries')
        .update({ worker_id: workerId })
        .in(
          'picklist_id',
          (await supabase.from('picklists').select('id').eq('route_id', id)).data?.map((p) => p.id) || []
        );
    }

    if (error || !data) {
      if (isMockMode()) {
        return mockStore.saveRoute({ id, ...input });
      }
      throw new Error(`Failed to update route: ${error?.message || 'Unknown database error'}`);
    }
    if (isMockMode()) {
      mockStore.saveRoute(data as Route);
    }
    return data as Route;
  } catch (err: any) {
    if (isMockMode()) {
      return mockStore.saveRoute({ id, ...input });
    }
    throw err;
  }
}

export interface ActorInfo {
  userId?: string;
  userName?: string;
  role?: string;
}

export async function getRouteDeletePreview(id: string): Promise<RouteDeletePreview> {
  const isOnline = typeof window === 'undefined' || typeof navigator === 'undefined' || navigator.onLine !== false;

  // 1. Try Supabase RPC
  try {
    const { data, error } = await (supabase.rpc as any)('get_route_delete_preview', { p_route_id: id });
    if (!error && data) {
      const preview = data as any;
      const backendCanDelete = preview.can_delete !== undefined ? Boolean(preview.can_delete) : true;
      const canDelete = isOnline && backendCanDelete;
      const blockReason = !isOnline
        ? 'Cannot delete route while offline.'
        : (preview.block_reason || null);
      return {
        route_id: preview.route_id || id,
        route_code: preview.route_code || '',
        route_name: preview.route_name || '',
        assigned_worker_id: preview.assigned_worker_id || null,
        assigned_worker_name: preview.assigned_worker_name || null,
        assignments_count: preview.assigned_worker_id ? 1 : 0,
        picklists_count: Number(preview.picklists || 0),
        invoices_count: Number(preview.invoices || 0),
        deliveries_count: Number(preview.deliveries || 0),
        delivery_items_count: Number(preview.delivery_items || 0),
        payments_count: Number(preview.payments || 0),
        expenses_count: Number(preview.expenses || 0),
        returns_count: Number(preview.returns || 0),
        inventory_movements_count: Number(preview.inventory_movements || 0),
        financial_records_count: Number(preview.financial_records || 0),
        exceptions_count: Number(preview.exceptions || 0),
        parties_unlinked_count: Number(preview.parties_unlinked || 0),
        has_pending_offline_mutations: !isOnline,
        can_delete: canDelete,
        block_reason: blockReason,
      };
    }
  } catch (err) {
    console.warn('[ROUTE] get_route_delete_preview RPC failed, using table/store inspection:', err);
  }

  // 2. Direct Supabase table inspection fallback
  try {
    const { data: route } = await supabase.from('routes').select('*, worker:workers(*)').eq('id', id).maybeSingle();
    if (route) {
      const { data: picklists } = await supabase.from('picklists').select('id').eq('route_id', id);
      const plIds = (picklists || []).map((p: any) => p.id);

      let deliveries: any[] = [];
      if (plIds.length > 0) {
        const { data: dPl } = await supabase.from('deliveries').select('id').in('picklist_id', plIds);
        deliveries = dPl || [];
      }
      const delIds = deliveries.map((d) => d.id);

      let deliveryItemCount = 0;
      if (delIds.length > 0) {
        const { count } = await supabase.from('delivery_items').select('id', { count: 'exact', head: true }).in('delivery_id', delIds);
        deliveryItemCount = count || 0;
      }

      // Payments
      let paymentCount = 0;
      const { count: pRoute } = await supabase.from('payments').select('id', { count: 'exact', head: true }).eq('route_id', id);
      paymentCount = pRoute || 0;
      if (plIds.length > 0) {
        const { count: pPl } = await supabase.from('payments').select('id', { count: 'exact', head: true }).in('picklist_id', plIds);
        paymentCount += (pPl || 0);
      }

      // Expenses
      let expenseCount = 0;
      const { count: eRoute } = await supabase.from('expenses').select('id', { count: 'exact', head: true }).eq('route_id', id);
      expenseCount = eRoute || 0;

      // Stock exceptions
      let excCount = 0;
      const { count: excRes } = await supabase.from('route_stock_exceptions').select('id', { count: 'exact', head: true }).eq('route_id', id);
      excCount = excRes || 0;

      // Financial ledger
      let finCount = 0;
      const { count: pflRes } = await supabase.from('party_financial_ledger').select('id', { count: 'exact', head: true }).eq('route_id', id);
      finCount = pflRes || 0;

      // Route inventory movements
      let movCount = 0;
      const { count: movRes } = await supabase
        .from('inventory_movements')
        .select('id', { count: 'exact', head: true })
        .eq('route_id', id)
        .not('movement_type', 'in', '("purchase_inward","sap_sales_baseline","opening_balance")');
      movCount = movRes || 0;

      // Parties
      const { count: partiesCount } = await supabase.from('parties').select('id', { count: 'exact', head: true }).eq('route_id', id);

      return {
        route_id: route.id,
        route_code: route.code,
        route_name: route.name,
        assigned_worker_id: route.assigned_worker_id,
        assigned_worker_name: route.worker?.name || null,
        assignments_count: route.assigned_worker_id ? 1 : 0,
        picklists_count: picklists?.length || 0,
        deliveries_count: deliveries.length,
        delivery_items_count: deliveryItemCount,
        payments_count: paymentCount,
        expenses_count: expenseCount,
        returns_count: 0,
        inventory_movements_count: movCount,
        financial_records_count: finCount,
        exceptions_count: excCount,
        parties_unlinked_count: partiesCount || 0,
        has_pending_offline_mutations: !isOnline,
        can_delete: isOnline,
        block_reason: !isOnline ? 'Cannot delete route while offline.' : null,
      };
    }
  } catch (directErr) {
    console.warn('[ROUTE] Direct table inspection failed, using mockStore:', directErr);
  }

  // 3. Fallback to mockStore ONLY in mock mode
  if (isMockMode()) {
    const msPreview = mockStore.getRouteDeletePreview(id);
    return {
      ...msPreview,
      has_pending_offline_mutations: !isOnline,
      can_delete: isOnline,
      block_reason: !isOnline ? 'Cannot delete route while offline.' : null,
    };
  }

  return {
    route_id: id,
    route_code: '',
    route_name: '',
    assigned_worker_id: null,
    assigned_worker_name: null,
    assignments_count: 0,
    picklists_count: 0,
    deliveries_count: 0,
    delivery_items_count: 0,
    payments_count: 0,
    expenses_count: 0,
    returns_count: 0,
    inventory_movements_count: 0,
    financial_records_count: 0,
    exceptions_count: 0,
    parties_unlinked_count: 0,
    has_pending_offline_mutations: !isOnline,
    can_delete: isOnline,
    block_reason: !isOnline ? 'Cannot delete route while offline.' : null,
  };
}

export async function deleteRoute(
  id: string,
  _force: boolean = true,
  _hardDelete: boolean = true,
  actor?: ActorInfo,
  confirmText: string = 'DELETE ROUTE',
  reason?: string
): Promise<void> {
  // 1. Guard against offline deletion
  const isOnline = typeof window === 'undefined' || typeof navigator === 'undefined' || navigator.onLine !== false;
  if (!isOnline) {
    throw new Error('Route hard delete cannot be performed offline. Please connect to the internet.');
  }

  // 2. Authorize role if actor provided
  if (actor !== undefined) {
    const r = (actor.role || '').toLowerCase().trim();
    if (!['owner', 'master', 'admin'].includes(r)) {
      throw new Error('Unauthorized: Only Admin or Master can delete routes.');
    }
  }

  // 2.5 Eligibility check matching authoritative backend rules:
  // Unused imported picklists/invoices/pending deliveries are eligible ONLY when no
  // payments, ledger entries, allocations, completed/settled deliveries, expenses,
  // inventory movements, stock exceptions, or reconciled states exist.
  const preview = await getRouteDeletePreview(id).catch(() => null);
  if (preview && !preview.can_delete) {
    throw new Error(
      preview.block_reason ||
      `LIVE ROUTE HARD DELETE BLOCKED: Route "${preview.route_name}" contains live financial/operational history. Please ARCHIVE this route instead.`
    );
  }

  // 3. Authoritative server-side atomic deletion via hard_delete_route RPC
  if (!isMockMode()) {
    const { error: rpcError } = await (supabase.rpc as any)('hard_delete_route', {
      p_route_id: id,
      p_confirm: confirmText,
      p_reason: reason?.trim() || null,
    });
    if (rpcError) {
      throw new Error(rpcError.message || 'Route deletion rejected by backend.');
    }
    return;
  }

  // Mock-mode local cleanup
  mockStore.deleteRoute(id, _force, _hardDelete);
}

export async function archiveRoute(id: string): Promise<Route | undefined> {
  const { error: rpcError } = await (supabase.rpc as any)('archive_route', { p_route_id: id });
  if (rpcError) {
    const { error: updError } = await supabase
      .from('routes')
      .update({ status: 'archived', updated_at: new Date().toISOString() })
      .eq('id', id);
    if (updError) {
      throw new Error(updError.message || rpcError.message);
    }
  }
  if (isMockMode()) {
    return mockStore.archiveRoute(id);
  }
  return undefined;
}

export async function unarchiveRoute(id: string): Promise<Route | undefined> {
  const { error: rpcError } = await (supabase.rpc as any)('unarchive_route', { p_route_id: id });
  if (rpcError) {
    const { error: updError } = await supabase
      .from('routes')
      .update({ status: 'active', updated_at: new Date().toISOString() })
      .eq('id', id);
    if (updError) {
      throw new Error(updError.message || rpcError.message);
    }
  }
  if (isMockMode()) {
    return mockStore.unarchiveRoute(id);
  }
  return undefined;
}

export const OFFICIAL_ROUTES = [
  // ── Worker 1: Mahendra Rashinkar (w-mahindra) — Sangamner 1 to 6 ──
  { code: 'SANGAMNER_1', name: 'SANGAMNER 1', worker_id: 'w-mahindra' },
  { code: 'SANGAMNER_2', name: 'SANGAMNER 2', worker_id: 'w-mahindra' },
  { code: 'SANGAMNER_3', name: 'SANGAMNER 3', worker_id: 'w-mahindra' },
  { code: 'SANGAMNER_4', name: 'SANGAMNER 4', worker_id: 'w-mahindra' },
  { code: 'SANGAMNER_5', name: 'SANGAMNER 5', worker_id: 'w-mahindra' },
  { code: 'SANGAMNER_6', name: 'SANGAMNER 6', worker_id: 'w-mahindra' },

  // ── Worker 2: Balu Murtadak (w-balu) — Rajur, Akole, Kotul, etc. ──
  { code: 'RAJUR_1', name: 'RAJUR 1', worker_id: 'w-balu' },
  { code: 'RAJUR_2', name: 'RAJUR 2', worker_id: 'w-balu' },
  { code: 'AASHVI_1', name: 'AASHVI 1', worker_id: 'w-balu' },
  { code: 'AKOLE_1', name: 'AKOLE 1', worker_id: 'w-balu' },
  { code: 'GHULEWADI', name: 'GHULEWADI', worker_id: 'w-balu' },
  { code: 'AKOLE_2', name: 'AKOLE 2', worker_id: 'w-balu' },
  { code: 'KOTUL_1', name: 'KOTUL 1', worker_id: 'w-balu' },
  { code: 'KOTUL_2', name: 'KOTUL 2', worker_id: 'w-balu' },
  { code: 'SAKUR', name: 'SAKUR', worker_id: 'w-balu' },
  { code: 'JORVE', name: 'JORVE', worker_id: 'w-balu' },
  { code: 'SAYKHINDI', name: 'SAYKHINDI', worker_id: 'w-balu' },
  { code: 'AKLAPUR', name: 'AKLAPUR', worker_id: 'w-balu' },
  { code: 'SAMSHERPUR', name: 'SAMSHERPUR', worker_id: 'w-balu' },
  { code: 'KUMBEPHAL', name: 'KUMBEPHAL', worker_id: 'w-balu' },
];

export async function seedOfficialRoutes(): Promise<void> {
  if (isMockMode()) {
    for (const r of OFFICIAL_ROUTES) {
      const existing = mockStore.getRoutes().find((rt) => rt.code === r.code);
      if (existing) {
        mockStore.saveRoute({
          ...existing,
          name: r.name,
          assigned_worker_id: r.worker_id,
          status: 'active',
        });
      } else {
        mockStore.saveRoute({
          code: r.code,
          name: r.name,
          assigned_worker_id: r.worker_id,
          status: 'active',
        });
      }
    }
    return;
  }

  // Resolve real worker UUIDs from public.workers instead of using mock IDs ('w-mahindra', 'w-balu')
  const { data: dbWorkers, error: workersErr } = await supabase
    .from('workers')
    .select('id, name');
  if (workersErr) {
    throw new Error(`Failed to load workers for official route sync: ${workersErr.message}`);
  }

  const findWorkerUuid = (mockKey: string): string | null => {
    const list = dbWorkers ?? [];
    if (mockKey === 'w-mahindra') {
      return list.find((w) => /mahindra|mahendra/i.test(w.name))?.id ?? null;
    }
    if (mockKey === 'w-balu') {
      return list.find((w) => /balu/i.test(w.name))?.id ?? null;
    }
    return null;
  };

  for (const r of OFFICIAL_ROUTES) {
    const resolvedWorkerId = findWorkerUuid(r.worker_id);
    const { data: existing, error: selErr } = await supabase
      .from('routes')
      .select('id')
      .eq('code', r.code)
      .maybeSingle();

    if (selErr) {
      throw new Error(`Failed to check route ${r.code}: ${selErr.message}`);
    }

    if (existing) {
      const { error: updErr } = await supabase
        .from('routes')
        .update({
          name: r.name,
          assigned_worker_id: resolvedWorkerId,
          status: 'active',
        })
        .eq('id', existing.id);
      if (updErr) {
        throw new Error(`Failed to update official route ${r.code}: ${updErr.message}`);
      }
    } else {
      const { error: insErr } = await supabase.from('routes').insert({
        code: r.code,
        name: r.name,
        assigned_worker_id: resolvedWorkerId,
        status: 'active',
      });
      if (insErr) {
        throw new Error(`Failed to insert official route ${r.code}: ${insErr.message}`);
      }
    }
  }
}
