import { supabase, isMockMode } from '@/lib/supabase';
import { isArchivedPicklistNumber } from '@/features/picklists/services/picklistService';
import { mockStore } from '@/lib/mockStore';
import type { Picklist, Delivery, PaymentMode, PicklistItem, RouteStockCheck, RouteReturnItemInput } from '@/lib/database.types';
import { addNotification } from '@/features/notifications/services/notificationService';
import { getLocalDateString } from '@/shared/utils/format';

// ── Query Functions ──────────────────────────────────────────────

/** Get today's assigned/in-progress picklist for a worker */
export async function getWorkerTodayRoute(workerId: string, workerName?: string): Promise<Picklist | null> {
  try {
    const workerIds = new Set<string>([workerId]);

    // Gather all matching worker IDs (by name if available)
    if (workerName) {
      const { data: matchedWorkers } = await supabase
        .from('workers')
        .select('id')
        .ilike('name', `%${workerName}%`);
      if (matchedWorkers) {
        matchedWorkers.forEach(w => workerIds.add(w.id));
      }
    } else {
      const { data: wRecord } = await supabase
        .from('workers')
        .select('id, name')
        .eq('id', workerId)
        .maybeSingle();
      if (wRecord && wRecord.name) {
        const { data: sameNameWorkers } = await supabase
          .from('workers')
          .select('id')
          .ilike('name', `%${wRecord.name}%`);
        if (sameNameWorkers) {
          sameNameWorkers.forEach(w => workerIds.add(w.id));
        }
      }
    }

    const idList = Array.from(workerIds);

    // 1. Direct picklists assigned to worker (by any matching worker ID)
    const { data: directData } = await supabase
      .from('picklists')
      .select('*, route:routes(*), worker:workers!picklists_worker_id_fkey(*)')
      .in('worker_id', idList)
      .in('status', ['assigned', 'in_progress', 'confirmed', 'draft'])
      .not('picklist_number', 'like', '%\\_\\_ARCH\\_%')
      .order('created_at', { ascending: false })
      .limit(5);

    const activeDirect = (directData ?? []).filter((p) => !isArchivedPicklistNumber(p.picklist_number));
    if (activeDirect.length > 0) {
      const inProgress = activeDirect.find((p) => p.status === 'in_progress');
      return (inProgress || activeDirect[0]) as Picklist;
    }

    // 2. Check picklists where the route is assigned to worker
    const { data: routeData } = await supabase
      .from('routes')
      .select('id')
      .in('assigned_worker_id', idList);

    if (routeData && routeData.length > 0) {
      const routeIds = routeData.map((r) => r.id);
      const { data: picklistData } = await supabase
        .from('picklists')
        .select('*, route:routes(*), worker:workers!picklists_worker_id_fkey(*)')
        .in('route_id', routeIds)
        .in('status', ['assigned', 'in_progress', 'confirmed', 'draft'])
        .not('picklist_number', 'like', '%\\_\\_ARCH\\_%')
        .order('created_at', { ascending: false })
        .limit(5);

      const activeRoutePl = (picklistData ?? []).filter((p) => !isArchivedPicklistNumber(p.picklist_number));
      if (activeRoutePl.length > 0) {
        const inProgress = activeRoutePl.find((p) => p.status === 'in_progress');
        return (inProgress || activeRoutePl[0]) as Picklist;
      }
    }

    // 3. Fallback to mockStore picklists ONLY in explicit mock mode
    if (isMockMode()) {
      const mockPicklists = mockStore.getPicklists();
      const activeMock =
        mockPicklists.find(
          (p) => idList.includes(p.worker_id || '') && p.status === 'in_progress'
        ) ||
        mockPicklists.find(
          (p) =>
            idList.includes(p.worker_id || '') &&
            ['assigned', 'in_progress', 'confirmed', 'draft'].includes(p.status)
        );
      if (activeMock) return activeMock;
    }

    return null;
  } catch {
    if (isMockMode()) {
      const mockPicklists = mockStore.getPicklists();
      const activeMock =
        mockPicklists.find(
          (p) =>
            (p.worker_id === workerId || (workerName && p.notes?.includes(workerName))) &&
            p.status === 'in_progress'
        ) ||
        mockPicklists.find(
          (p) =>
            (p.worker_id === workerId || (workerName && p.notes?.includes(workerName))) &&
            ['assigned', 'in_progress', 'confirmed', 'draft'].includes(p.status)
        );
      return activeMock || null;
    }
    return null;
  }
}

/** Get all deliveries for a picklist, ordered by sequence */
export async function getRouteDeliveries(picklistId: string): Promise<Delivery[]> {
  try {
    const { data, error } = await supabase
      .from('deliveries')
      .select('*, party:parties(*), invoice:invoices(*), items:delivery_items(*), payments:payments(id, amount, payment_mode, status, verification_status, reference_number, cheque_number, cheque_date, cheque_bank, notes, recorded_by_role)')
      .eq('picklist_id', picklistId)
      .order('sequence_order', { ascending: true });
    if (!error && data) {
      return data as Delivery[];
    }
  } catch {
    // fallback
  }

  if (isMockMode()) {
    const deliveries = mockStore.getDeliveries().filter((d) => d.picklist_id === picklistId);
    return deliveries as Delivery[];
  }
  return [];
}

/** Get a single delivery with all details */
export async function getDeliveryDetail(deliveryId: string): Promise<Delivery | null> {
  let delivery: Delivery | null = null;

  // 1. Try fetching from Supabase
  try {
    const { data, error } = await supabase
      .from('deliveries')
      .select('*, party:parties(*), invoice:invoices(*), items:delivery_items(*), payments(*)')
      .eq('id', deliveryId)
      .single();

    if (!error && data) {
      delivery = data as Delivery;
    }
  } catch {
    // ignore
  }

  // 2. Fallback to mockStore ONLY in mock mode
  if (!delivery && isMockMode()) {
    const deliveries = mockStore.getDeliveries();
    const found = deliveries.find((d: Delivery) => d.id === deliveryId);
    if (found) {
      delivery = { ...found };
    }
  }

  if (!delivery) return null;

  // Resolve real party name if party.name was stored as a code (e.g. 'C000727222' or '22228')
  if (delivery.party && (!delivery.party.name || /^[CS]?0*\d+$/i.test(delivery.party.name.trim()))) {
    const codeDigits = (delivery.party.code || delivery.party.name || '').replace(/[^0-9]/g, '');
    const allParties = mockStore.getParties();
    const realParty = allParties.find(
      (p) => p.code.replace(/[^0-9]/g, '') === codeDigits && p.name && !/^[CS]?0*\d+$/i.test(p.name)
    );
    if (realParty) {
      delivery.party.name = realParty.name;
    }
  }
  let items = delivery.items || [];

  // Stage A: Try loading from Supabase delivery_items by delivery_id
  if (items.length === 0) {
    try {
      const { data: delItems } = await supabase
        .from('delivery_items')
        .select('*')
        .eq('delivery_id', delivery.id);
      if (delItems && delItems.length > 0) {
        items = delItems as any;
      }
    } catch {
      // ignore
    }
  }

  // Stage B: Try loading / auto-healing from Supabase invoice_items if invoice_id is present
  if (items.length === 0 && delivery.invoice_id) {
    try {
      const { data: invItems } = await supabase
        .from('invoice_items')
        .select('*')
        .eq('invoice_id', delivery.invoice_id);

      if (invItems && invItems.length > 0) {
        // Auto-heal: Persist canonical delivery_items into Supabase so RPC validation and IDs match
        const toInsert = invItems.map((ii) => ({
          delivery_id: delivery!.id,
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
        }));

        const { data: createdDelItems } = await supabase
          .from('delivery_items')
          .insert(toInsert)
          .select('*');

        if (createdDelItems && createdDelItems.length > 0) {
          items = createdDelItems as any;
        } else {
          const { data: refetched } = await supabase
            .from('delivery_items')
            .select('*')
            .eq('delivery_id', delivery.id);
          if (refetched && refetched.length > 0) {
            items = refetched as any;
          }
        }
      }
    } catch {
      // ignore
    }
  }

  // Stage C: Try loading from Supabase picklist_items if picklist_id is present
  if (items.length === 0 && delivery.picklist_id) {
    try {
      const { data: pliData } = await supabase
        .from('picklist_items')
        .select('*')
        .eq('picklist_id', delivery.picklist_id)
        .or(`party_id.eq.${delivery.party_id},party_id.eq.${delivery.party?.id || ''}`);

      if (pliData && pliData.length > 0) {
        items = pliData.map((pli) => ({
          id: pli.id,
          delivery_id: delivery!.id,
          product_id: pli.product_id,
          sku: pli.sku,
          product_name: pli.product_name,
          ordered_qty: pli.quantity,
          delivered_qty: pli.quantity,
          free_quantity: pli.free_quantity || 0,
          delivered_free_qty: 0,
          returned_qty: 0,
          returned_free_qty: 0,
          damaged_qty: 0,
          damaged_free_qty: 0,
          rate: pli.rate,
          amount: pli.amount,
          notes: null,
        }));
      }
    } catch {
      // ignore
    }
  }

  // Stage D: Search mockStore deliveryItems or picklistItems
  if (items.length === 0) {
    const allDeliveryItems = mockStore.getDeliveryItems();
    const mockDelItems = allDeliveryItems.filter((i: { delivery_id: string }) => i.delivery_id === deliveryId);

    if (mockDelItems.length > 0) {
      items = mockDelItems as any;
    } else {
      const allPickItems = mockStore.getPicklistItems();
      const partyId = delivery.party_id || delivery.party?.id || '';
      const partyCode = (delivery.party?.code || '').replace(/[^a-zA-Z0-9]/g, '').toUpperCase();
      // Numeric digits only (for matching e.g. 'C000727390' -> '727390')
      const partyDigits = partyCode.replace(/[^0-9]/g, '');

      const matchedPickItems = allPickItems.filter((pli: PicklistItem) => {
        // Match by picklist_id + party_id
        if (delivery.picklist_id && pli.picklist_id === delivery.picklist_id) {
          if (!pli.party_id) return true; // no party filter on this item, include all from this picklist
          const pliCode = (pli.party_id || '').replace(/[^a-zA-Z0-9]/g, '').toUpperCase();
          const pliDigits = pliCode.replace(/[^0-9]/g, '');
          if (pli.party_id === partyId) return true;
          if (partyCode && pliCode === partyCode) return true;
          if (partyDigits && pliDigits === partyDigits) return true;
        }
        // Match by party_id directly
        if (pli.party_id === partyId) return true;
        const pliCode = (pli.party_id || '').replace(/[^a-zA-Z0-9]/g, '').toUpperCase();
        const pliDigits = pliCode.replace(/[^0-9]/g, '');
        if (partyCode && pliCode && (pliCode === partyCode || pliCode.includes(partyCode) || partyCode.includes(pliCode))) return true;
        if (partyDigits && pliDigits && pliDigits === partyDigits) return true;
        return false;
      });

      if (matchedPickItems.length > 0) {
        items = matchedPickItems.map((pli: PicklistItem) => ({
          id: pli.id,
          delivery_id: delivery!.id,
          product_id: pli.product_id,
          sku: pli.sku,
          product_name: pli.product_name,
          ordered_qty: pli.quantity,
          delivered_qty: pli.quantity,
          free_quantity: pli.free_quantity || 0,
          delivered_free_qty: 0,
          returned_qty: 0,
          returned_free_qty: 0,
          damaged_qty: 0,
          damaged_free_qty: 0,
          rate: pli.rate,
          amount: pli.amount,
          notes: null,
        }));
      }

      // Stage D2: If still empty and delivery has a picklist_id, pull ALL items from that picklist and narrow by party
      if (items.length === 0 && delivery.picklist_id) {
        const allPlItems = allPickItems.filter((pli: PicklistItem) => pli.picklist_id === delivery.picklist_id);
        if (allPlItems.length > 0) {
          // Group by party and try to find the right party's items
          const partyItems = allPlItems.filter((pli: PicklistItem) => {
            if (!pli.party_id) return false;
            const pliDigits = (pli.party_id || '').replace(/[^0-9]/g, '');
            return pliDigits === partyDigits || pli.party_id === partyId;
          });
          const targetItems = partyItems.length > 0 ? partyItems : [];
          items = targetItems.map((pli: PicklistItem) => ({
            id: pli.id,
            delivery_id: delivery!.id,
            product_id: pli.product_id,
            sku: pli.sku,
            product_name: pli.product_name,
            ordered_qty: pli.quantity,
            delivered_qty: pli.quantity,
            free_quantity: pli.free_quantity || 0,
            delivered_free_qty: 0,
            returned_qty: 0,
            returned_free_qty: 0,
            damaged_qty: 0,
            damaged_free_qty: 0,
            rate: pli.rate,
            amount: pli.amount,
            notes: null,
          }));
        }
      }
    }
  }

  // Stage E: If items are still empty or invoice is missing, search invoices by party or amount
  if (items.length === 0 || !delivery.invoice) {
    try {
      const partyId = delivery.party_id || delivery.party?.id;
      if (partyId) {
        const { data: invList } = await supabase
          .from('invoices')
          .select('*, items:invoice_items(*)')
          .eq('party_id', partyId);

        let foundInv = invList && invList.length > 0 ? invList[0] : null;

        if (!foundInv && delivery.total_amount > 0) {
          const { data: amtInvs } = await supabase
            .from('invoices')
            .select('*, items:invoice_items(*)')
            .gte('net_amount', delivery.total_amount - 5)
            .lte('net_amount', delivery.total_amount + 5);
          if (amtInvs && amtInvs.length > 0) {
            foundInv = amtInvs[0];
          }
        }

        if (foundInv) {
          delivery.invoice = foundInv;
          delivery.invoice_id = foundInv.id;
          if (items.length === 0 && foundInv.items && foundInv.items.length > 0) {
            items = foundInv.items.map((ii: any) => ({
              id: ii.id,
              delivery_id: delivery!.id,
              product_id: ii.product_id,
              sku: ii.sku,
              product_name: ii.product_name,
              ordered_qty: ii.quantity,
              delivered_qty: ii.quantity,
              free_quantity: ii.free_quantity || 0,
              rate: ii.rate,
              amount: ii.amount,
              notes: null,
            }));
          }
        }
      }
    } catch {
      // ignore
    }
  }

  delivery.items = items;
  return delivery;
}

// ── Route Lifecycle ──────────────────────────────────────────────

/** Start a route — atomically moves physical stock from warehouse to vehicle via start_route_with_load */
export async function startRoute(picklistId: string, workerId?: string, _workerName?: string): Promise<void> {
  try {
    const { data, error } = await supabase.rpc('start_route_with_load', {
      p_picklist_id: picklistId,
      p_worker_id: workerId || null,
    });

    if (error) {
      const errMsg = (error.message || '').toLowerCase();
      const isNetworkOrOffline =
        errMsg.includes('fetch failed') ||
        errMsg.includes('failed to fetch') ||
        errMsg.includes('network') ||
        errMsg.includes('could not connect') ||
        errMsg.includes('credentials not configured');

      if (isNetworkOrOffline) {
        console.warn('[ROUTE START] Supabase unreachable or offline, falling back to local route start workflow:', error.message);
      } else {
        // Legitimate database or authorization error (wrong worker, not assigned, invalid state, etc.)
        throw new Error(`Failed to start route: ${error.message}`);
      }
    } else if (data && typeof data === 'object') {
      const res = data as any;
      if (res.had_shortage) {
        console.warn(`[ROUTE START] Route started with ${res.shortage_count} shortage exception(s) logged by server.`);
      }
    }
  } catch (err: any) {
    if (err.message && err.message.toLowerCase().includes('failed to start route')) {
      throw err;
    }
    const errMsg = (err.message || '').toLowerCase();
    const isNetworkOrOffline =
      errMsg.includes('fetch failed') ||
      errMsg.includes('failed to fetch') ||
      errMsg.includes('network') ||
      errMsg.includes('could not connect');

    if (isNetworkOrOffline) {
      console.warn('[ROUTE START] Network or RPC issue calling start_route_with_load, continuing locally:', err);
    } else {
      throw new Error(`Failed to start route: ${err.message || String(err)}`);
    }
  }

  // Sync mockStore and evaluate local stock shortages for offline fallback/consistency
  if (isMockMode()) {
    const pl = mockStore.getPicklists().find((p) => p.id === picklistId);
    if (pl) {
      const assignedWorker = workerId || pl.worker_id;

      mockStore.savePicklist({
        ...pl,
        status: 'in_progress',
        started_at: pl.started_at || new Date().toISOString(),
        worker_id: assignedWorker || pl.worker_id,
      });
    }

    // Update mock deliveries status to out_for_delivery
    mockStore.getDeliveries()
      .filter((d) => d.picklist_id === picklistId && d.status === 'pending')
      .forEach((d) => {
        mockStore.saveDelivery({
          id: d.id,
          status: 'out_for_delivery',
        });
      });
  }
}

/** End a route — finalize picklist, compute totals */
export async function endRoute(picklistId: string): Promise<void> {
  const now = new Date().toISOString();

  // 1. Get all deliveries from Supabase
  let dbDeliveries: any[] = [];
  try {
    const { data } = await supabase
      .from('deliveries')
      .select('*, payments(*)')
      .eq('picklist_id', picklistId);
    if (data) dbDeliveries = data;
  } catch {
    // fallback
  }

  // 2. Also check mockStore deliveries ONLY in mock mode
  const mockDeliveries = isMockMode()
    ? mockStore.getDeliveries().filter((d) => d.picklist_id === picklistId)
    : [];
  const combinedDeliveries = dbDeliveries.length > 0 ? dbDeliveries : mockDeliveries;

  let totalCollected = 0;
  let totalCash = 0;
  let totalUpi = 0;
  let totalCheque = 0;
  let totalCredit = 0;
  let completedParties = 0;

  for (const d of combinedDeliveries) {
    if (d.status === 'delivered' || d.status === 'partial') {
      completedParties++;
    }

    const dCollected = Number(d.collected_amount || 0);
    const dDelivered = Number(d.delivered_amount || d.total_amount || 0);

    // If payments array exists and has entries, use it
    if (d.payments && Array.isArray(d.payments) && d.payments.length > 0) {
      for (const p of d.payments) {
        const amt = Number(p.amount || 0);
        if (p.payment_mode === 'cash') totalCash += amt;
        else if (p.payment_mode === 'upi') totalUpi += amt;
        else if (p.payment_mode === 'cheque') totalCheque += amt;
        else if (p.payment_mode === 'credit') totalCredit += amt;
      }
    } else {
      // Direct delivery fallback
      if (d.payment_mode === 'cash') {
        const amt = dCollected > 0 ? dCollected : dDelivered;
        totalCash += amt;
      } else if (d.payment_mode === 'upi') {
        const amt = dCollected > 0 ? dCollected : dDelivered;
        totalUpi += amt;
      } else if (d.payment_mode === 'cheque') {
        const amt = dCollected > 0 ? dCollected : dDelivered;
        totalCheque += amt;
      } else if (d.payment_mode === 'credit') {
        totalCredit += dDelivered;
      }
    }
  }

  totalCollected = totalCash + totalUpi + totalCheque;

  // Update Supabase
  try {
    await supabase
      .from('picklists')
      .update({
        status: 'completed',
        completed_at: now,
        completed_parties: completedParties,
        total_collected: totalCollected,
        total_cash: totalCash,
        total_upi: totalUpi,
        total_cheque: totalCheque,
        total_credit: totalCredit,
      })
      .eq('id', picklistId);
  } catch (err) {
    console.warn('Could not update picklist in Supabase:', err);
  }

  // Update mockStore ONLY in mock mode
  if (isMockMode()) {
    const pl = mockStore.getPicklists().find((p) => p.id === picklistId);
    if (pl) {
      mockStore.savePicklist({
        ...pl,
        status: 'completed',
        completed_at: now,
        completed_parties: completedParties,
        total_collected: totalCollected,
        total_cash: totalCash,
        total_upi: totalUpi,
        total_cheque: totalCheque,
        total_credit: totalCredit,
      });
    }
  }

  // Audit log: route completed with financial summary
  try {
    await supabase.rpc('log_system_event', {
      p_user_id: '',
      p_user_name: 'Worker',
      p_role: 'worker',
      p_module: 'route',
      p_action: 'route_completed',
      p_status: 'success',
      p_detail: `Route ${picklistId} completed: ${completedParties} deliveries, ₹${totalCollected} collected (Cash ₹${totalCash}, UPI ₹${totalUpi}, Cheque ₹${totalCheque}, Credit ₹${totalCredit})`,
      p_entity_type: 'picklist',
      p_entity_id: picklistId,
    });
  } catch (auditErr) {
    console.warn('[AUDIT] Failed to log route_completed event:', auditErr);
  }
}

// ── Delivery Workflow ────────────────────────────────────────────

export interface CompleteDeliveryItemInput {
  delivery_item_id: string;
  delivered_qty: number;
  delivered_free_qty: number;
  returned_qty: number;
  returned_free_qty: number;
  damaged_qty: number;
  damaged_free_qty: number;
}

export interface CompleteDeliveryInput {
  deliveryId: string;
  picklistId: string;
  partyId: string;
  invoiceId: string | null;
  workerId: string;
  deliveredItems: CompleteDeliveryItemInput[];
  payment: {
    mode: PaymentMode;
    amount: number;
    reference_number?: string;
    cheque_number?: string;
    cheque_date?: string;
    cheque_bank?: string;
    notes?: string;
  };
  payments?: Array<{
    mode: PaymentMode;
    amount: number;
    reference_number?: string;
    cheque_number?: string;
    cheque_date?: string;
    cheque_bank?: string;
    notes?: string;
  }>;
}

/** Complete a party delivery atomically using RPC complete_delivery_with_ledger */
export async function completePartyDelivery(input: CompleteDeliveryInput): Promise<any> {
  const mockDeliveries = mockStore.getDeliveries();
  const targetDel = mockDeliveries.find((d) => d.id === input.deliveryId);

  const { data, error } = await supabase.rpc('complete_delivery_with_ledger', {
    p_delivery_id: input.deliveryId,
    p_worker_id: input.workerId,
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

  // Sync mockStore as fallback ONLY in mock mode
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

    const resultStatus = data?.status || 'delivered';
    const rpcDeliveredAmount = data?.delivered_amount;
    const deliveryTotalAmount = targetDel ? Number((targetDel as any).total_amount || 0) : 0;
    const finalDeliveredAmount = rpcDeliveredAmount > 0
      ? rpcDeliveredAmount
      : deliveryTotalAmount > 0
      ? deliveryTotalAmount
      : input.payment.amount;

    mockStore.saveDelivery({
      id: input.deliveryId,
      status: resultStatus,
      delivered_at: new Date().toISOString(),
      delivered_amount: finalDeliveredAmount,
      collected_amount: input.payment.mode === 'credit' ? 0 : input.payment.amount,
      payment_mode: input.payment.mode,
    });

    mockStore.savePayment({
      delivery_id: input.deliveryId,
      party_id: input.partyId,
      invoice_id: input.invoiceId,
      worker_id: input.workerId,
      amount: input.payment.amount,
      payment_mode: input.payment.mode,
      payment_date: getLocalDateString(),
      cheque_number: input.payment.cheque_number,
      cheque_date: input.payment.cheque_date,
      cheque_bank: input.payment.cheque_bank,
      notes: input.payment.notes,
      status: input.payment.mode === 'credit' ? 'pending' : 'collected',
    });
  }

    // 8. Trigger Realtime Notification
    try {
      const mockParties = mockStore.getParties();
      const partyObj = mockParties.find((p) => p.id === input.partyId);
      const partyName = partyObj?.name || 'Customer';

      const mockWorkers = mockStore.getWorkers();
      const workerObj = mockWorkers.find((w) => w.id === input.workerId);
      const workerName = workerObj?.name || 'Worker';

      const paymentDesc = input.payment.amount > 0
        ? ` (Collected ₹${input.payment.amount.toLocaleString('en-IN')} via ${input.payment.mode.toUpperCase()})`
        : ' (Payment pending)';

      // Notify Admin
      addNotification({
        recipient_role: 'admin',
        type: 'delivery',
        title: `Delivery Completed: ${partyName}`,
        message: `${workerName} completed delivery to ${partyName}${paymentDesc}.`,
        link: '/admin/deliveries',
      });

      // Notify Worker
      if (input.workerId) {
        addNotification({
          recipient_role: 'worker',
          recipient_worker_id: input.workerId,
          type: 'delivery',
          title: `Delivery Confirmed: ${partyName}`,
          message: `Your delivery to ${partyName} was recorded successfully${paymentDesc}.`,
          link: '/w/route',
        });
      }

      // 9. Audit log: delivery completed
      try {
        await supabase.rpc('log_system_event', {
          p_user_id: input.workerId,
          p_user_name: workerName,
          p_role: 'worker',
          p_module: 'delivery',
          p_action: 'delivery_completed',
          p_status: 'success',
          p_detail: `Delivery to ${partyName} — ₹${input.payment.amount} via ${input.payment.mode}`,
          p_entity_type: 'delivery',
          p_entity_id: input.deliveryId,
        });
      } catch (auditErr) {
        console.warn('[AUDIT] Failed to log delivery_completed event:', auditErr);
      }
    } catch (notifyErr) {
      console.error('Failed to dispatch delivery notification:', notifyErr);
    }
  }

// ── Stage 4B Route Stock Check & Reconciliation ───────────────────

/** Query authoritative vehicle stock balance for picklist run from inventory ledger */
export async function getRouteStockCheck(picklistId: string): Promise<RouteStockCheck> {
  const { data, error } = await supabase.rpc('check_route_stock', {
    p_picklist_id: picklistId,
  });

  if (error) {
    throw new Error(`Failed to check route stock: ${error.message}`);
  }

  return data as RouteStockCheck;
}

/** Atomically close route with physical return and reconciliation */
export async function closeRouteReconciliation(
  picklistId: string,
  workerId: string,
  returnItems: RouteReturnItemInput[]
): Promise<any> {
  const { data, error } = await supabase.rpc('close_route_with_reconciliation', {
    p_picklist_id: picklistId,
    p_worker_id: workerId,
    p_return_items: returnItems,
  });

  if (error) {
    throw new Error(`Route reconciliation failed: ${error.message}`);
  }

  // Sync mockStore ONLY in mock mode
  if (isMockMode()) {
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

export interface SubmitRouteCheckinInput {
  picklistId: string;
  workerId: string;
  returnItems: RouteReturnItemInput[];
  actualCash: number;
  expenses?: Array<{
    category: string;
    amount: number;
    description?: string;
    payment_method?: string;
  }>;
  stockReason?: string;
  cashReason?: string;
}

/** Field worker submits route check-in and reconciliation report (NO ADMIN PIN REQUIRED) */
export async function submitRouteCheckin(input: SubmitRouteCheckinInput): Promise<any> {
  const { data, error } = await supabase.rpc('submit_route_checkin_and_reconciliation', {
    p_picklist_id: input.picklistId,
    p_worker_id: input.workerId,
    p_return_items: input.returnItems,
    p_actual_cash: input.actualCash,
    p_expenses: input.expenses && input.expenses.length > 0 ? input.expenses : [],
    p_stock_reason: input.stockReason || null,
    p_cash_reason: input.cashReason || null,
  });

  if (error) {
    throw new Error(`Route check-in failed: ${error.message}`);
  }

  // Sync mockStore ONLY in mock mode
  if (isMockMode()) {
    const pl = mockStore.getPicklists().find((p) => p.id === input.picklistId);
    if (pl) {
      mockStore.savePicklist({
        ...pl,
        status: (data?.status as any) || 'completed',
        completed_at: data?.status === 'completed' ? new Date().toISOString() : pl.completed_at,
      });
    }
  }

  return data;
}

export interface RouteFinancialReconciliationInput {
  picklistId: string;
  workerId: string;
  actualCash: number;
  expenses?: Array<{
    category: string;
    amount: number;
    description?: string;
    payment_method?: string;
  }>;
  discrepancyAuthorized?: boolean;
  discrepancyReason?: string;
  actorId?: string;
}

/** Atomically reconcile route finances (cash, upi, cheque, credit, expenses, discrepancy) */
export async function reconcileRouteFinances(
  input: RouteFinancialReconciliationInput
): Promise<any> {
  const { data, error } = await supabase.rpc('reconcile_and_close_route_finances', {
    p_picklist_id: input.picklistId,
    p_worker_id: input.workerId,
    p_actual_cash: input.actualCash,
    p_expenses: input.expenses && input.expenses.length > 0 ? input.expenses : [],
    p_discrepancy_authorized: input.discrepancyAuthorized ?? false,
    p_discrepancy_reason: input.discrepancyReason || null,
    p_actor_id: input.actorId || input.workerId,
  });

  if (error) {
    throw new Error(`Financial reconciliation failed: ${error.message}`);
  }

  if (input.discrepancyAuthorized) {
    try {
      await supabase.rpc('log_system_event', {
        p_user_id: input.actorId || input.workerId,
        p_user_name: 'Admin',
        p_role: 'admin',
        p_module: 'reconciliation',
        p_action: 'cash_discrepancy_authorized',
        p_status: 'warning',
        p_detail: `Cash discrepancy authorized via PIN for picklist ${input.picklistId}. Reason: ${input.discrepancyReason || 'Authorized'}`,
        p_entity_type: 'picklist',
        p_entity_id: input.picklistId,
      });
    } catch {}
  }

  return data;
}

// ── Salesman Performance & Metrics ────────────────────────────────

export interface WorkerRouteHistoryItem {
  picklist_id: string;
  picklist_number: string;
  date: string;
  route_id: string | null;
  route_name: string | null;
  route_code: string | null;
  status: string;
  financial_reconciliation_status: string | null;
  total_parties: number;
  completed_parties: number;
  planned_invoice_value: number;
  sales: number;
  delivered_revenue: number;
  total_collected: number;
  cash_collected: number;
  worker_held_cash: number;
  online_payments_recorded: number;
  upi_pending_verification: number;
  verified_online_payments: number;
  cheques_received: number;
  cheque_cleared: number;
  cheque_pending: number;
  explicit_credit: number;
  unclassified_pending_payments: number;
  credit_sales: number;
  prior_outstanding_recoveries: number;
  approved_expenses: number;
  route_cash_expenses?: number;
  cash_expenses: number;
  expected_cash: number;
  actual_cash_returned: number | null;
  cash_discrepancy: number | null;
  started_at: string | null;
  completed_at: string | null;
}

export async function getWorkerRouteHistory(workerId: string, limit = 50): Promise<WorkerRouteHistoryItem[]> {
  if (isMockMode()) {
    const pls = mockStore.getPicklists().filter((p) => p.worker_id === workerId && p.status === 'completed');
    return pls.map((p) => ({
      picklist_id: p.id,
      picklist_number: p.picklist_number,
      date: p.date,
      route_id: p.route_id,
      route_name: p.route?.name || p.picklist_number,
      route_code: p.route?.code || null,
      status: p.status,
      financial_reconciliation_status: (p as any).financial_reconciliation_status || null,
      total_parties: p.total_parties || 0,
      completed_parties: p.completed_parties || 0,
      planned_invoice_value: Number(p.total_amount || 0),
      sales: Number(p.total_amount || 0),
      delivered_revenue: Number(p.total_amount || 0),
      total_collected: Number(p.total_collected || 0),
      cash_collected: Number(p.total_cash || 0),
      worker_held_cash: Number(p.total_cash || 0),
      online_payments_recorded: Number(p.total_upi || 0),
      upi_pending_verification: 0,
      verified_online_payments: Number(p.total_upi || 0),
      cheques_received: Number(p.total_cheque || 0),
      cheque_cleared: 0,
      cheque_pending: Number(p.total_cheque || 0),
      explicit_credit: Number(p.total_credit || 0),
      unclassified_pending_payments: 0,
      credit_sales: Number(p.total_credit || 0),
      prior_outstanding_recoveries: 0,
      approved_expenses: 0,
      cash_expenses: 0,
      expected_cash: Number(p.total_cash || 0),
      actual_cash_returned: p.actual_cash_returned ?? null,
      cash_discrepancy: p.cash_discrepancy ?? null,
      started_at: p.started_at || null,
      completed_at: p.completed_at || null,
    }));
  }

  const { data, error } = await supabase.rpc('get_worker_route_history', {
    p_worker_id: workerId || null,
    p_limit: limit,
  });

  if (error) {
    throw new Error(`Failed to fetch worker route history: ${error.message}`);
  }

  return Array.isArray((data as any)?.routes) ? ((data as any).routes as WorkerRouteHistoryItem[]) : [];
}

export interface WorkerPerformanceMetrics {
  totalSales: number;         // Sum of delivered_amount (actual commercial sales value)
  totalCollected: number;     // Sum of realized collections
  totalPendingCredit: number; // Explicit credit + unclassified unpaid
  totalRoutes: number;
  monthlyTarget: number;
  achievedSales: number;      // = totalSales (sales drive target, not collections)
  remainingTarget: number;    // monthlyTarget - achievedSales
  progressPercent: number;
  topProduct: {
    name: string;
    unitsSold: number;
    revenue: number;
  } | null;
  allProductsList: {
    name: string;
    sku: string;
    unitsSold: number;
    revenue: number;
  }[];
  routesList: {
    id: string;
    name: string;
    date: string;
    partiesCount: number;
    completedParties: number;
    plannedAmount: number;
    amount: number;       // Sales value (delivered_amount)
    collected: number;    // Actually realized collected amount
    cashCollected: number;
    onlineRecorded: number;
    pendingVerification: number;
    creditAmount: number;
    unclassifiedPending: number;
    pending: number;      // Total unpaid (explicit credit + unclassified)
    status: string;
  }[];
}

export async function getWorkerPerformanceMetrics(workerId: string, workerName?: string): Promise<WorkerPerformanceMetrics> {
  const workerIds = [workerId];

  // ── 1. Fetch worker's real monthly target from Supabase ──────────
  let monthlyTarget = 0;
  try {
    if (workerName) {
      const { data: matched } = await supabase
        .from('workers')
        .select('id, monthly_target')
        .ilike('name', `%${workerName}%`);
      if (matched && matched.length > 0) {
        monthlyTarget = Number(matched[0].monthly_target ?? 0);
        matched.forEach(w => { if (!workerIds.includes(w.id)) workerIds.push(w.id); });
      }
    }
    if (monthlyTarget === 0) {
      const { data: workerRow } = await supabase
        .from('workers')
        .select('monthly_target')
        .eq('id', workerId)
        .maybeSingle();
      if (workerRow && workerRow.monthly_target) {
        monthlyTarget = Number(workerRow.monthly_target);
      }
    }
  } catch {
    monthlyTarget = 0;
  }

  // Fallback to local store ONLY in mock mode
  if (isMockMode() && monthlyTarget === 0) {
    const mockW = mockStore.getWorkers().find(w => w.id === workerId || (workerName && w.name.toLowerCase().includes(workerName.toLowerCase())));
    if (mockW && mockW.monthly_target) {
      monthlyTarget = Number(mockW.monthly_target);
    }
  }

  // ── 2. Fetch authoritative worker route history from RPC ─────────
  let routesList: WorkerPerformanceMetrics['routesList'] = [];
  let totalRoutes = 0;
  let totalSales = 0;
  let totalCollected = 0;
  let totalPendingCredit = 0;

  try {
    const histRows = await getWorkerRouteHistory(workerId, 50);
    totalRoutes = histRows.filter(
      r => r.status === 'completed' || ['reconciled', 'discrepancy', 'closed'].includes(r.financial_reconciliation_status || '')
    ).length;

    routesList = histRows.map(r => ({
      id: r.picklist_id,
      name: r.route_name || `Route ${r.picklist_number}`,
      date: r.date || '',
      partiesCount: Number(r.total_parties || 0),
      completedParties: Number(r.completed_parties || 0),
      plannedAmount: Number(r.planned_invoice_value || 0),
      amount: Number(r.sales || 0),
      collected: Number(r.total_collected || 0),
      cashCollected: Number(r.cash_collected || 0),
      onlineRecorded: Number(r.online_payments_recorded || 0),
      pendingVerification: Number(r.upi_pending_verification || 0) + Number(r.cheque_pending || 0),
      creditAmount: Number(r.explicit_credit || 0),
      unclassifiedPending: Number(r.unclassified_pending_payments || 0),
      pending: Number(r.explicit_credit || 0) + Number(r.unclassified_pending_payments || 0),
      status: r.status,
    }));

    totalSales = histRows.reduce((s, r) => s + Number(r.sales || 0), 0);
    totalCollected = histRows.reduce((s, r) => s + Number(r.total_collected || 0), 0);
    totalPendingCredit = histRows.reduce(
      (s, r) => s + Number(r.explicit_credit || 0) + Number(r.unclassified_pending_payments || 0),
      0
    );
  } catch (err) {
    console.warn('[WorkerMetrics] getWorkerRouteHistory failed:', err);
  }

  // ── 3. Fetch product performance from delivery_items ────────────
  const productMap: Record<string, { name: string; sku: string; units: number; revenue: number }> = {};

  try {
    const { data: picklists } = await supabase
      .from('picklists')
      .select('id')
      .eq('worker_id', workerId);

    if (picklists && picklists.length > 0) {
      const picklistIds = picklists.map(p => p.id);

      const { data: deliveries } = await supabase
        .from('deliveries')
        .select('id')
        .in('picklist_id', picklistIds)
        .in('status', ['delivered', 'partial']);

      if (deliveries && deliveries.length > 0) {
        const deliveryIds = deliveries.map(d => d.id);

        const { data: items } = await supabase
          .from('delivery_items')
          .select('product_name, sku, delivered_qty, rate, amount')
          .in('delivery_id', deliveryIds);

        if (items) {
          items.forEach(item => {
            const name = item.product_name || 'Unknown Product';
            const sku = item.sku || '';
            const qty = Number(item.delivered_qty ?? 0);
            const revenue = Number(item.amount ?? (qty * Number(item.rate ?? 0)));
            if (!productMap[name]) productMap[name] = { name, sku, units: 0, revenue: 0 };
            productMap[name].units += qty;
            productMap[name].revenue += revenue;
          });
        }
      }
    }
  } catch {
    // Stay empty
  }

  const allProductsList = Object.values(productMap)
    .sort((a, b) => b.revenue - a.revenue)
    .map(p => ({ name: p.name, sku: p.sku, unitsSold: p.units, revenue: p.revenue }));

  const topProduct = allProductsList.length > 0
    ? { name: allProductsList[0].name, unitsSold: allProductsList[0].unitsSold, revenue: allProductsList[0].revenue }
    : null;

  // totalPendingCredit computed above from explicit_credit + unclassified_pending_payments
  // achievedSales = totalSales (sales drive target progress, not collections)
  // A credit sale is a VALID SALE and must count toward target achievement.
  const achievedSales = totalSales;
  const remainingTarget = Math.max(0, monthlyTarget - achievedSales);
  const progressPercent = monthlyTarget > 0
    ? Math.min(100, Math.round((achievedSales / monthlyTarget) * 100))
    : 0;

  return {
    totalSales,
    totalCollected,
    totalPendingCredit,
    totalRoutes,
    monthlyTarget,
    achievedSales,
    remainingTarget,
    progressPercent,
    topProduct,
    allProductsList,
    routesList,
  };
}

/**
 * Atomically collect remaining unpaid, unclassified cash balances for selected
 * fully-delivered invoices on an active, unsubmitted route.
 */
export async function collectRemainingCash(input: {
  picklistId: string;
  deliveryIds: string[];
  confirmCashReceived: boolean;
  idempotencyKey?: string;
}): Promise<{
  success: boolean;
  picklist_id: string;
  collected_count: number;
  total_collected_amount: number;
  payment_ids: string[];
}> {
  if (!input.picklistId) throw new Error('Picklist ID is required.');
  if (!input.deliveryIds || input.deliveryIds.length === 0) {
    throw new Error('Select at least one eligible party to collect cash.');
  }
  if (!input.confirmCashReceived) {
    throw new Error('Please confirm that you have physically received the cash.');
  }

  const { data, error } = await supabase.rpc('worker_collect_remaining_cash_with_ledger', {
    p_picklist_id: input.picklistId,
    p_delivery_ids: input.deliveryIds,
    p_confirm_cash_received: true,
    p_idempotency_key: input.idempotencyKey || `ui_bulk_${Date.now()}`,
  });

  if (error) {
    throw new Error(`Bulk cash collection failed: ${error.message}`);
  }

  return data;
}
