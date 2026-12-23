import { supabase, isMockMode } from '@/lib/supabase';
import { mockStore } from '@/lib/mockStore';
import type { ParsedPicklist, MatchResult } from '../parsers/types';
import { upsertPartyByCode } from '@/features/parties/services/partyService';
import { lookupProductBySku, upsertProductBySku, isValidProductUuid } from '@/features/products/services/productService';
import { resolveCanonicalProductIdentity } from '@/features/products/services/skuResolutionService';
import { validateProductRow } from '../parsers/helpers';
import type { Picklist, Product } from '@/lib/database.types';
import { addNotification } from '@/features/notifications/services/notificationService';

export interface SapPartyValidationItem {
  party_code: string;
  party_name: string;
  status: 'matched' | 'new_party' | 'conflict' | 'ambiguous';
  resolved_party_id?: string;
  db_code?: string;
  db_name?: string;
  reason?: string;
}

export async function validateSapPartiesForImport(
  parties: Array<{ partyCode: string; partyName: string }>
): Promise<SapPartyValidationItem[]> {
  if (isMockMode() || parties.length === 0) return [];
  const payload = parties.map((p) => ({
    party_code: p.partyCode,
    party_name: p.partyName,
  }));
  const { data, error } = await supabase.rpc('validate_sap_parties_for_import', {
    p_parties: payload,
  });
  if (error) {
    console.error('[importService] validate_sap_parties_for_import failed:', error.message);
    return [
      {
        party_code: 'VALIDATION_ERROR',
        party_name: '',
        status: 'conflict',
        reason: `Customer identity validation failed (${error.message}). Import is blocked until verification succeeds.`,
      },
    ];
  }
  if (!Array.isArray(data)) {
    return [
      {
        party_code: 'VALIDATION_ERROR',
        party_name: '',
        status: 'conflict',
        reason: 'Customer identity validation returned an unexpected response. Import is blocked.',
      },
    ];
  }
  return data as SapPartyValidationItem[];
}

interface SkuCandidate {
  sku: string;
  name: string;
  mrp: number;
  rate: number;
}

/**
 * Pre-resolves every SKU in the SAP import to an actual database Product UUID BEFORE any DB writes.
 * Never skips free or unmapped products and never permits synthetic "unmapped-*" IDs.
 */
async function resolveAndCacheImportProducts(
  picklist: ParsedPicklist,
  matchResult: MatchResult
): Promise<Map<string, Product>> {
  const candidates = new Map<string, SkuCandidate>();

  const register = (rawSku: string, rawName: string, mrp: number, rate: number) => {
    const resolved = resolveCanonicalProductIdentity(rawSku, rawName, rate || mrp);
    const finalSku = (resolved.isCanonical && resolved.canonicalSku ? resolved.canonicalSku : rawSku).trim().toUpperCase();
    const finalName = (resolved.isCanonical && resolved.officialName ? resolved.officialName : rawName || finalSku).trim();
    if (!finalSku) return;
    if (!candidates.has(finalSku)) {
      candidates.set(finalSku, {
        sku: finalSku,
        name: finalName,
        mrp: resolved.mrp || mrp || 0,
        rate: rate || mrp || 0,
      });
    }
  };

  for (const lItem of picklist.loadItems || []) {
    const matched = picklist.items.find((it) => it.sku.trim().toUpperCase() === lItem.sku.trim().toUpperCase());
    register(lItem.sku, matched?.productName || lItem.sku, matched?.rate || 0, matched?.rate || 0);
  }
  for (const it of picklist.items || []) {
    register(it.sku, it.productName, it.rate || 0, it.rate || 0);
  }
  for (const pair of matchResult.pairs || []) {
    for (const it of pair.invoice?.items || []) {
      register(it.sku, it.productName, it.mrp || 0, it.rate || 0);
    }
    for (const it of pair.picklistParty?.items || []) {
      register(it.sku, it.productName, it.rate || 0, it.rate || 0);
    }
  }

  const productCache = new Map<string, Product>();
  const unresolvedSkus: string[] = [];

  for (const [normSku, cand] of candidates.entries()) {
    try {
      let prod = await lookupProductBySku(normSku);
      if (!prod) {
        prod = await upsertProductBySku(cand.sku, cand.name, cand.mrp, cand.rate);
      }
      if (!prod || (!isMockMode() && !isValidProductUuid(prod.id))) {
        unresolvedSkus.push(`${cand.sku} (${cand.name})`);
      } else {
        productCache.set(normSku, prod);
      }
    } catch {
      unresolvedSkus.push(`${cand.sku} (${cand.name})`);
    }
  }

  if (unresolvedSkus.length > 0) {
    throw new Error(
      `UNRESOLVED_SKUS: ${unresolvedSkus.join(', ')} are not in Product Master. Add them via the Unmapped tab before importing.`
    );
  }

  return productCache;
}

/**
 * Best-effort rollback of partially created import records if any persistence step fails.
 */
async function cleanupPartialImport(
  picklistId: string,
  createdInvoiceIds: string[],
  createdDeliveryIds: string[]
): Promise<void> {
  if (!picklistId || isMockMode()) return;
  try {
    if (createdDeliveryIds.length > 0) {
      await supabase.from('delivery_items').delete().in('delivery_id', createdDeliveryIds);
    }
    await supabase.from('deliveries').delete().eq('picklist_id', picklistId);
    if (createdInvoiceIds.length > 0) {
      await supabase.from('invoice_items').delete().in('invoice_id', createdInvoiceIds);
    }
    await supabase.from('invoices').delete().eq('picklist_id', picklistId);
    await supabase.from('picklist_items').delete().eq('picklist_id', picklistId);
    await supabase.from('picklist_load_items').delete().eq('picklist_id', picklistId);
    await supabase.from('picklists').delete().eq('id', picklistId);
  } catch (cleanupErr) {
    console.error(`[IMPORT] Failed to clean up partial import for picklist ${picklistId}:`, cleanupErr);
  }
}

/**
 * Commits a fully validated SAP import to Supabase database (or local store).
 * Creates Picklist, Picklist Items, Invoices, Invoice Items, Parties, Products, and Deliveries.
 *
 * IDEMPOTENCY GUARDS:
 * - Picklist: Throws a clear error if a picklist with this number already exists.
 *   Re-importing the same PDF is blocked at the DB level (unique constraint on picklist_number).
 * - Invoice: Skips duplicate invoices (unique constraint on invoice_number), logs a warning.
 * - Delivery: Skips if a delivery for this picklist+party already exists.
 */
export async function confirmImportToDatabase(
  picklist: ParsedPicklist,
  matchResult: MatchResult,
  assignedWorkerId?: string,
  deliveryDate?: string
): Promise<Picklist> {
  // Keep SAP Billing Date and explicitly selected Delivery Date strictly separate
  const scheduledDeliveryDate = deliveryDate || picklist.date;
  const sapBillingDate = picklist.date;
  const partyCount =
    new Set(matchResult.pairs.filter((p) => p.partyCode).map((p) => p.partyCode)).size ||
    picklist.parties.length ||
    0;

  // ── IDEMPOTENCY GUARD: Check if this picklist was already imported ──
  // This is the single most important duplicate-prevention check.
  // A second import of the same PDF must never silently create a second record.
  let hasPendingRetryKey = false;
  try {
    hasPendingRetryKey = Boolean(sessionStorage.getItem(`dt_sap_import_key_${picklist.picklistNumber}`));
  } catch {}

  if (!hasPendingRetryKey) {
  try {
    const { data: existingPicklist } = await supabase
      .from('picklists')
      .select('id, picklist_number, date, status')
      .eq('picklist_number', picklist.picklistNumber)
      .maybeSingle();

    if (existingPicklist) {
      const errMsg = `DUPLICATE IMPORT BLOCKED: Picklist "${picklist.picklistNumber}" was already imported on ${existingPicklist.date} (status: ${existingPicklist.status}). ` +
        `To re-import, first delete the existing picklist from the Admin panel, or use a corrected PDF with a different picklist number.`;
      try {
        await supabase.rpc('log_system_event', {
          p_user_id: assignedWorkerId || '',
          p_user_name: 'Admin',
          p_role: 'admin',
          p_module: 'import',
          p_action: 'import_blocked_duplicate',
          p_status: 'failure',
          p_detail: errMsg,
          p_entity_type: 'picklist',
          p_entity_id: existingPicklist.id,
        });
      } catch {}
      throw new Error(errMsg);
    }
  } catch (err) {
    // Re-throw our own duplicate error immediately
    if (err instanceof Error && err.message.startsWith('DUPLICATE IMPORT BLOCKED')) {
      throw err;
    }
    // For network errors: log and continue (the DB unique constraint will still catch it)
    console.warn('[IMPORT] Could not pre-check for duplicate picklist:', err);
  }
  }

  // 0. Pre-flight SKU resolution BEFORE any DB writes
  const productCache = await resolveAndCacheImportProducts(picklist, matchResult);

  // ── DATABASE-LEVEL ATOMIC IMPORT (Non-Mock Mode) ─────────────────────────
  if (!isMockMode()) {
    const idempStorageKey = `dt_sap_import_key_${picklist.picklistNumber}`;
    let idempotencyKey = '';
    try {
      idempotencyKey = sessionStorage.getItem(idempStorageKey) || '';
      if (!idempotencyKey) {
        idempotencyKey = (typeof crypto !== 'undefined' && crypto.randomUUID)
          ? crypto.randomUUID()
          : `sap-${picklist.picklistNumber}-${Date.now()}`;
        sessionStorage.setItem(idempStorageKey, idempotencyKey);
      }
    } catch {
      idempotencyKey = `sap-${picklist.picklistNumber}-${Date.now()}`;
    }

    const manifestItems = (picklist.loadItems && picklist.loadItems.length > 0)
      ? picklist.loadItems
      : Array.from(
          picklist.items.reduce((acc, it) => {
            const physicalQty = (it.quantity || 0) + (it.freeQuantity || 0);
            if (it.sku && physicalQty > 0) {
              acc.set(it.sku, (acc.get(it.sku) || 0) + it.quantity);
            }
            return acc;
          }, new Map<string, number>()).entries()
        ).map(([sku, quantity]) => ({ sku, quantity }));

    const loadItemsPayload = manifestItems.map((lItem) => {
      const normSku = lItem.sku.trim().toUpperCase();
      const prod = productCache.get(normSku);
      if (!prod || !isValidProductUuid(prod.id)) {
        throw new Error(`UNRESOLVED_SKU: Missing database UUID for load item SKU ${lItem.sku}`);
      }
      return {
        product_id: prod.id,
        sku: lItem.sku.trim(),
        loaded_quantity: lItem.quantity,
      };
    });

    const processedBatchInvoiceNumbers = new Set<string>();
    const stopsPayload: Array<Record<string, unknown>> = [];

    for (const pair of matchResult.pairs) {
      if (!pair.partyCode || pair.status === 'cancelled') continue;
      if (pair.invoice?.invoiceNumber) {
        const normNo = pair.invoice.invoiceNumber.trim().toUpperCase();
        if (processedBatchInvoiceNumbers.has(normNo)) continue;
        processedBatchInvoiceNumbers.add(normNo);
      }

      const invoicePayload = pair.invoice
        ? {
            invoice_number: pair.invoice.invoiceNumber.trim(),
            route_code: pair.invoice.routeCode || picklist.routeCode || 'R-SAP',
            sales_rep: pair.invoice.salesRep || null,
            date: pair.invoice.date || sapBillingDate,
            billing_date: pair.invoice.date || sapBillingDate,
            gross_amount: pair.invoice.grossAmount ?? null,
            discount_amount: pair.invoice.schemeDiscount ?? null,
            taxable_amount: pair.invoice.taxableAmount ?? null,
            tax_amount: pair.invoice.taxAmount ?? 0,
            cgst_amount: pair.invoice.cgstAmount ?? null,
            sgst_amount: pair.invoice.sgstAmount ?? null,
            round_off: pair.invoice.roundOff ?? null,
            total_amount: pair.invoice.totalAmount ?? 0,
            net_amount: pair.invoice.netAmount ?? 0,
            sap_raw_data: pair.invoice.rawText || null,
            items: (pair.invoice.items || [])
              .filter((item) => !validateProductRow({
                sku: item.sku,
                productName: item.productName,
                mrp: item.mrp,
                rate: item.rate,
                quantity: item.quantity,
                freeQuantity: item.freeQuantity || 0,
                amount: item.amount,
              }))
              .map((item) => {
                const resolved = resolveCanonicalProductIdentity(item.sku, item.productName, item.rate || item.mrp);
                const finalSku = (resolved.isCanonical && resolved.canonicalSku ? resolved.canonicalSku : item.sku).trim().toUpperCase();
                const finalName = resolved.isCanonical && resolved.officialName ? resolved.officialName : item.productName;
                const prod = productCache.get(finalSku);
                if (!prod || !isValidProductUuid(prod.id)) {
                  throw new Error(`UNRESOLVED_SKU: Missing database UUID for invoice item SKU ${finalSku}`);
                }
                return {
                  product_id: prod.id,
                  sku: finalSku,
                  product_name: finalName,
                  quantity: item.quantity,
                  free_quantity: item.freeQuantity || 0,
                  mrp: item.mrp,
                  rate: item.rate,
                  amount: item.amount,
                  tax_amount: item.taxAmount,
                };
              }),
          }
        : null;

      const picklistItemsPayload = (pair.picklistParty?.items || [])
        .filter((item) => !validateProductRow({
          sku: item.sku,
          productName: item.productName,
          mrp: item.rate,
          rate: item.rate,
          quantity: item.quantity,
          freeQuantity: item.freeQuantity,
          amount: item.amount,
        }))
        .map((item) => {
          const resolved = resolveCanonicalProductIdentity(item.sku, item.productName, item.rate);
          const finalSku = (resolved.isCanonical && resolved.canonicalSku ? resolved.canonicalSku : item.sku).trim().toUpperCase();
          const finalName = resolved.isCanonical && resolved.officialName ? resolved.officialName : item.productName;
          const prod = productCache.get(finalSku);
          if (!prod || !isValidProductUuid(prod.id)) {
            throw new Error(`UNRESOLVED_SKU: Missing database UUID for picklist item SKU ${finalSku}`);
          }
          return {
            product_id: prod.id,
            sku: finalSku,
            product_name: finalName,
            quantity: item.quantity,
            free_quantity: item.freeQuantity || 0,
            rate: item.rate,
            amount: item.amount,
          };
        });

      const sourceDeliveryItems = (pair.invoice?.items && pair.invoice.items.length > 0)
        ? pair.invoice.items
        : (pair.picklistParty?.items || []);

      const deliveryItemsPayload = sourceDeliveryItems.map((item) => {
        const resolved = resolveCanonicalProductIdentity(item.sku, item.productName, item.rate);
        const finalSku = (resolved.isCanonical && resolved.canonicalSku ? resolved.canonicalSku : item.sku).trim().toUpperCase();
        const finalName = resolved.isCanonical && resolved.officialName ? resolved.officialName : item.productName;
        const prod = productCache.get(finalSku);
        if (!prod || !isValidProductUuid(prod.id)) {
          throw new Error(`UNRESOLVED_SKU: Missing database UUID for delivery item SKU ${finalSku}`);
        }
        return {
          product_id: prod.id,
          sku: finalSku,
          product_name: finalName,
          ordered_qty: item.quantity,
          free_quantity: item.freeQuantity || 0,
          rate: item.rate,
          amount: item.amount,
          ordered_amount: item.amount,
        };
      });

      stopsPayload.push({
        party_code: pair.partyCode,
        party_name: pair.partyName,
        total_amount: pair.invoice?.netAmount || pair.picklistParty?.totalAmount || 0,
        invoice: invoicePayload,
        picklist_items: picklistItemsPayload,
        delivery_items: deliveryItemsPayload,
      });
    }

    const { data: rpcData, error: rpcErr } = await supabase.rpc('import_sap_picklist_atomic', {
      p_payload: {
        picklist_number: picklist.picklistNumber,
        delivery_date: scheduledDeliveryDate,
        billing_date: sapBillingDate,
        route_code: (picklist.routeCode || 'R-SAP').trim(),
        route_name: picklist.routeName || 'SAP Imported Route',
        worker_id: assignedWorkerId || null,
        total_amount: picklist.totalAmount,
        total_items: picklist.totalPhysicalQty || picklist.totalItems,
        total_parties: picklist.activeInvoiceCount ?? partyCount,
        notes: `Imported via SAP PDF. Matched ${matchResult.matchedCount} bills${matchResult.cancelledCount ? `, ${matchResult.cancelledCount} cancelled` : ''}.${
          (picklist.cancelledInvoices && picklist.cancelledInvoices.length > 0)
            ? ` | SAP_CANCELLATIONS=${JSON.stringify(picklist.cancelledInvoices.map((c) => ({
                inv: c.invoiceNumber,
                ref: c.cancellationRef,
                party: c.partyCode,
                orig: c.originalAmount,
                adj: c.cancellationAmount,
                res: c.netPayable,
                type: c.cancellationType,
              })))}`
            : ''
        }`,
        idempotency_key: idempotencyKey,
        load_items: loadItemsPayload,
        stops: stopsPayload,
      },
    });

    if (rpcErr || !rpcData?.success || !rpcData?.picklist) {
      const msg = rpcErr?.message || 'Atomic SAP import RPC failed';
      try {
        if (msg.includes('DUPLICATE IMPORT BLOCKED')) {
          sessionStorage.removeItem(idempStorageKey);
        }
        await supabase.rpc('log_system_event', {
          p_user_id: assignedWorkerId || '',
          p_user_name: 'Admin',
          p_role: 'admin',
          p_module: 'import',
          p_action: msg.includes('DUPLICATE IMPORT BLOCKED') ? 'import_blocked_duplicate' : 'import_failed',
          p_status: 'failure',
          p_detail: msg,
          p_entity_type: 'picklist',
          p_entity_id: picklist.picklistNumber,
        });
      } catch {}
      throw new Error(msg);
    }

    try {
      sessionStorage.removeItem(idempStorageKey);
    } catch {}

    const picklistRecord = rpcData.picklist as Picklist;

    try {
      const formattedDate = new Date(scheduledDeliveryDate + 'T00:00:00').toLocaleDateString('en-IN', {
        weekday: 'short',
        day: 'numeric',
        month: 'short',
      });
      addNotification({
        recipient_role: 'admin',
        type: 'picklist',
        title: `Picklist #${picklistRecord.picklist_number} Imported`,
        message: `Route ${picklist.routeName || picklist.routeCode} scheduled for delivery on ${formattedDate} (${matchResult.pairs.length} stops, ₹${Number(picklist.totalAmount || 0).toLocaleString('en-IN')}).`,
        link: '/admin/picklists',
      });
      if (assignedWorkerId) {
        addNotification({
          recipient_role: 'worker',
          recipient_worker_id: assignedWorkerId,
          type: 'picklist',
          title: `New Route Assigned: ${picklist.routeName || picklist.routeCode}`,
          message: `You have been assigned ${picklist.routeName || picklist.routeCode} for delivery on ${formattedDate} with ${matchResult.pairs.length} customer stops.`,
          link: '/w/route',
        });
      }
      await supabase.rpc('log_system_event', {
        p_user_id: assignedWorkerId || '',
        p_user_name: 'Admin',
        p_role: 'admin',
        p_module: 'import',
        p_action: rpcData.idempotent_replay ? 'import_idempotent_replay' : 'import_completed',
        p_status: 'success',
        p_detail: `Picklist #${picklistRecord.picklist_number} imported atomically (${matchResult.pairs.length} stops, ₹${Number(picklist.totalAmount || 0).toLocaleString('en-IN')})`,
        p_entity_type: 'picklist',
        p_entity_id: picklistRecord.id,
      });
    } catch {}

    return picklistRecord;
  }

  // 1. Resolve Route against existing Route Master without polluting it with combined/ad-hoc SAP routes
  let routeId: string | null = null;
  const targetRouteCode = (picklist.routeCode || 'R-SAP').trim();
  const isCombinedRoute = targetRouteCode.includes(',') || (picklist.routeName || '').includes(',');
  const normalizeRouteToken = (raw: string): string => {
    let tok = raw.trim().toUpperCase().replace(/^VAN\s*1?\s*_?\s*/, '');
    if (tok.includes('/')) tok = tok.split('/')[0];
    tok = tok.replace(/[^A-Z0-9]+/g, '');
    if (tok === 'AASHVI') tok = 'AASHVI1';
    return tok;
  };
  try {
    const { data: allRoutes, error: routeQueryErr } = await supabase
      .from('routes')
      .select('id, code, name, status, assigned_worker_id');

    if (routeQueryErr) {
      throw new Error(`Route lookup failed for "${targetRouteCode}": ${routeQueryErr.message}`);
    }

    const activeRoutes = (allRoutes ?? []).filter((r) => r.status === 'active');
    const tokens = (isCombinedRoute ? targetRouteCode.split(',') : [targetRouteCode])
      .map(normalizeRouteToken)
      .filter(Boolean);

    const matched = activeRoutes.find((r) => {
      const rNorm = normalizeRouteToken(r.code);
      return tokens.includes(rNorm) && (!assignedWorkerId || r.assigned_worker_id === assignedWorkerId);
    }) ?? activeRoutes.find((r) => tokens.includes(normalizeRouteToken(r.code)));

    if (matched) {
      routeId = matched.id;
    }
  } catch (routeErr) {
    if (isMockMode()) {
      const existingMock = mockStore.getRoutes().find((r) => r.code === targetRouteCode);
      if (existingMock) {
        routeId = existingMock.id;
      }
    } else {
      throw routeErr;
    }
  }

  // 2. Create the Picklist record
  let picklistRecord: Picklist;
  try {
    const { data, error } = await supabase
      .from('picklists')
      .insert({
        picklist_number: picklist.picklistNumber,
        date: scheduledDeliveryDate,
        billing_date: sapBillingDate,
        route_id: routeId,
        worker_id: assignedWorkerId || null,
        status: 'confirmed',
        total_amount: picklist.totalAmount,
        total_items: picklist.totalPhysicalQty || picklist.totalItems,
        total_parties: picklist.activeInvoiceCount ?? partyCount,
        notes: `Imported via SAP PDF. Matched ${matchResult.matchedCount} bills${matchResult.cancelledCount ? `, ${matchResult.cancelledCount} cancelled` : ''}.${
          (picklist.cancelledInvoices && picklist.cancelledInvoices.length > 0)
            ? ` | SAP_CANCELLATIONS=${JSON.stringify(picklist.cancelledInvoices.map((c) => ({
                inv: c.invoiceNumber,
                ref: c.cancellationRef,
                party: c.partyCode,
                orig: c.originalAmount,
                adj: c.cancellationAmount,
                res: c.netPayable,
                type: c.cancellationType,
              })))}`
            : ''
        }`,
        sap_raw_data: JSON.stringify({
          picklistNumber: picklist.picklistNumber,
          routeCode: picklist.routeCode,
          routeName: picklist.routeName,
          isCombinedRoute,
          billingDate: sapBillingDate,
        }),
      })
      .select()
      .single();

    if (error || !data) {
      try {
        await supabase.rpc('log_system_event', {
          p_user_id: assignedWorkerId || '',
          p_user_name: 'Admin',
          p_role: 'admin',
          p_module: 'import',
          p_action: 'import_failed',
          p_status: 'failure',
          p_detail: `Failed to persist picklist #${picklist.picklistNumber}: ${error?.message ?? 'Unknown DB error'}`,
          p_entity_type: 'picklist',
          p_entity_id: picklist.picklistNumber,
        });
      } catch {}
      if (isMockMode()) {
        picklistRecord = mockStore.savePicklist({
          picklist_number: picklist.picklistNumber,
          date: scheduledDeliveryDate,
          billing_date: sapBillingDate,
          route_id: routeId,
          worker_id: assignedWorkerId || null,
          status: 'confirmed',
          total_amount: picklist.totalAmount,
          total_items: picklist.totalItems,
          total_parties: partyCount,
          notes: `Imported via SAP PDF. Matched ${matchResult.matchedCount} bills.`,
        });
      } else {
        throw new Error(`Failed to persist picklist #${picklist.picklistNumber}: ${error?.message ?? 'Unknown DB error'}`);
      }
    } else {
      picklistRecord = data as Picklist;
      if (isMockMode()) {
        mockStore.savePicklist(data as Picklist);
      }
    }
  } catch (err: any) {
    if (isMockMode()) {
      picklistRecord = mockStore.savePicklist({
        picklist_number: picklist.picklistNumber,
        date: scheduledDeliveryDate,
        billing_date: sapBillingDate,
        route_id: routeId,
        worker_id: assignedWorkerId || null,
        status: 'confirmed',
        total_amount: picklist.totalAmount,
        total_items: picklist.totalPhysicalQty || picklist.totalItems,
        total_parties: picklist.activeInvoiceCount ?? partyCount,
        notes: `Imported via SAP PDF. Matched ${matchResult.matchedCount} bills${matchResult.cancelledCount ? `, ${matchResult.cancelledCount} cancelled` : ''}.${
          (picklist.cancelledInvoices && picklist.cancelledInvoices.length > 0)
            ? ` | SAP_CANCELLATIONS=${JSON.stringify(picklist.cancelledInvoices.map((c) => ({
                inv: c.invoiceNumber,
                ref: c.cancellationRef,
                party: c.partyCode,
                orig: c.originalAmount,
                adj: c.cancellationAmount,
                res: c.netPayable,
                type: c.cancellationType,
              })))}`
            : ''
        }`,
      });
    } else {
      throw err;
    }
  }

  const createdInvoiceIds: string[] = [];
  const createdDeliveryIds: string[] = [];

  try {
  // Stage 4B: Persist Page 1 load manifest to picklist_load_items
  if (picklistRecord?.id) {
    const manifestItems = (picklist.loadItems && picklist.loadItems.length > 0)
      ? picklist.loadItems
      : Array.from(
          picklist.items.reduce((acc, it) => {
            const physicalQty = (it.quantity || 0) + (it.freeQuantity || 0);
            if (it.sku && physicalQty > 0) {
              acc.set(it.sku, (acc.get(it.sku) || 0) + it.quantity);
            }
            return acc;
          }, new Map<string, number>()).entries()
        ).map(([sku, quantity]) => ({ sku, quantity }));

    for (const lItem of manifestItems) {
      const normSku = lItem.sku.trim().toUpperCase();
      const prod = productCache.get(normSku) || await lookupProductBySku(normSku);
      if (!prod || (!isMockMode() && !isValidProductUuid(prod.id))) {
        throw new Error(`UNRESOLVED_SKU: Missing database UUID for load item SKU ${lItem.sku}`);
      }
      const { error: loadErr } = await supabase.from('picklist_load_items').upsert({
        picklist_id: picklistRecord.id,
        product_id: prod.id,
        sku: lItem.sku,
        loaded_quantity: lItem.quantity,
      }, { onConflict: 'picklist_id,product_id' });
      if (loadErr) {
        throw new Error(`Failed saving picklist_load_item for ${lItem.sku}: ${loadErr.message}`);
      }
    }
  }

  // 3. Process Parties & Products & Deliveries
  const processedBatchInvoiceNumbers = new Set<string>();
  for (const pair of matchResult.pairs) {
    if (!pair.partyCode) continue;

    if (pair.invoice?.invoiceNumber) {
      const normNo = pair.invoice.invoiceNumber.trim().toUpperCase();
      if (processedBatchInvoiceNumbers.has(normNo)) {
        console.warn(`[IMPORT] Invoice ${normNo} already processed in current batch — skipping duplicate.`);
        continue;
      }
      processedBatchInvoiceNumbers.add(normNo);
    }

    const party = await upsertPartyByCode(pair.partyCode, pair.partyName, (!isCombinedRoute && routeId) ? routeId : undefined);

    let invoiceId: string | null = null;
    if (pair.invoice) {
      // Check if this invoice number was already imported (duplicate invoice guard)
      try {
        const cleanInvNo = pair.invoice.invoiceNumber.trim();
        const { data: existingInvoice } = await supabase
          .from('invoices')
          .select('id, invoice_number, net_amount, total_amount')
          .eq('invoice_number', cleanInvNo)
          .maybeSingle();

        if (existingInvoice) {
          console.warn(`[IMPORT] Existing invoice found: ${cleanInvNo} (id: ${existingInvoice.id})`);
          invoiceId = existingInvoice.id;
          // If incoming parsed invoice has authoritative non-zero amount and existing record had 0 or different amount, update it
          if (pair.invoice.netAmount > 0 && (Number(existingInvoice.net_amount) === 0 || Math.abs(Number(existingInvoice.net_amount) - pair.invoice.netAmount) > 0.01)) {
            await supabase
              .from('invoices')
              .update({
                net_amount: pair.invoice.netAmount,
                total_amount: pair.invoice.totalAmount > 0 ? pair.invoice.totalAmount : pair.invoice.netAmount,
                tax_amount: pair.invoice.taxAmount,
              })
              .eq('id', existingInvoice.id);
          }

          // Check if existing invoice is missing invoice_items
          const { count: invItemCount } = await supabase
            .from('invoice_items')
            .select('*', { count: 'exact', head: true })
            .eq('invoice_id', existingInvoice.id);

          if ((invItemCount || 0) === 0 && pair.invoice.items && pair.invoice.items.length > 0) {
            for (const item of pair.invoice.items) {
              const validationError = validateProductRow({
                sku: item.sku,
                productName: item.productName,
                mrp: item.mrp,
                rate: item.rate,
                quantity: item.quantity,
                freeQuantity: item.freeQuantity || 0,
                amount: item.amount,
              });
              if (validationError) {
                console.warn(`[IMPORT] Skipping invalid invoice item: ${validationError}`, item);
                continue;
              }

              const resolved = resolveCanonicalProductIdentity(item.sku, item.productName, item.rate || item.mrp);
              const finalSku = resolved.isCanonical && resolved.canonicalSku ? resolved.canonicalSku : item.sku;
              const finalName = resolved.isCanonical && resolved.officialName ? resolved.officialName : item.productName;

              let product = await lookupProductBySku(finalSku);
              if (!product) {
                product = await upsertProductBySku(finalSku, finalName, item.mrp, item.rate);
              }

              await supabase.from('invoice_items').insert({
                invoice_id: invoiceId,
                product_id: product.id,
                sku: finalSku,
                product_name: finalName,
                quantity: item.quantity,
                free_quantity: item.freeQuantity || 0,
                mrp: item.mrp,
                rate: item.rate,
                amount: item.amount,
                tax_amount: item.taxAmount,
              });
            }
          }
        } else {
          const { data: invRecord, error: invError } = await supabase
            .from('invoices')
            .insert({
              invoice_number: cleanInvNo,
              picklist_id: picklistRecord.id,
              party_id: party.id,
              route_code: pair.invoice.routeCode || picklist.routeCode,
              sales_rep: pair.invoice.salesRep || null,
              date: pair.invoice.date || sapBillingDate,
              billing_date: pair.invoice.date || sapBillingDate,
              gross_amount: pair.invoice.grossAmount ?? null,
              discount_amount: pair.invoice.schemeDiscount ?? null,
              taxable_amount: pair.invoice.taxableAmount ?? null,
              tax_amount: pair.invoice.taxAmount,
              cgst_amount: pair.invoice.cgstAmount ?? null,
              sgst_amount: pair.invoice.sgstAmount ?? null,
              round_off: pair.invoice.roundOff ?? null,
              total_amount: pair.invoice.totalAmount,
              net_amount: pair.invoice.netAmount,
              status: 'pending',
              sap_raw_data: pair.invoice.rawText,
            })
            .select('id')
            .single();

          if (invError || !invRecord) {
            throw new Error(`Failed inserting invoice ${cleanInvNo}: ${invError?.message || 'Unknown error'}`);
          } else if (invRecord) {
            invoiceId = invRecord.id;
            createdInvoiceIds.push(invRecord.id);
            for (const item of pair.invoice.items) {
              // Validate product before upserting to database
              const validationError = validateProductRow({
                sku: item.sku,
                productName: item.productName,
                mrp: item.mrp,
                rate: item.rate,
                quantity: item.quantity,
                freeQuantity: item.freeQuantity || 0,
                amount: item.amount,
              });
              if (validationError) {
                console.warn(`[IMPORT] Skipping invalid invoice item: ${validationError}`, item);
                continue;
              }

              const resolved = resolveCanonicalProductIdentity(item.sku, item.productName, item.rate || item.mrp);
              const finalSku = (resolved.isCanonical && resolved.canonicalSku ? resolved.canonicalSku : item.sku).trim().toUpperCase();
              const finalName = resolved.isCanonical && resolved.officialName ? resolved.officialName : item.productName;

              const product = productCache.get(finalSku) || await lookupProductBySku(finalSku);
              if (!product || (!isMockMode() && !isValidProductUuid(product.id))) {
                throw new Error(`UNRESOLVED_SKU: Missing database UUID for invoice item SKU ${finalSku}`);
              }

              // Store document-specific MRP/rate/free_quantity on the line item, NOT on the product master
              const { error: invItemErr } = await supabase.from('invoice_items').insert({
                invoice_id: invoiceId,
                product_id: product.id,
                sku: finalSku,
                product_name: finalName,
                quantity: item.quantity,
                free_quantity: item.freeQuantity || 0,
                mrp: item.mrp,
                rate: item.rate,
                amount: item.amount,
                tax_amount: item.taxAmount,
              });
              if (invItemErr) {
                throw new Error(`Failed inserting invoice_item ${finalSku} on ${cleanInvNo}: ${invItemErr.message}`);
              }
            }
          }
        }
      } catch (invErr) {
        console.error(`[IMPORT] Error processing invoice ${pair.invoice.invoiceNumber}:`, invErr);
        throw invErr;
      }
    }

    let seq = 0;
    if (pair.picklistParty) {
      for (const item of pair.picklistParty.items) {
        seq++;

        // Validate product before upserting to database
        const validationError = validateProductRow({
          sku: item.sku,
          productName: item.productName,
          mrp: item.rate, // picklist uses rate as MRP
          rate: item.rate,
          quantity: item.quantity,
          freeQuantity: item.freeQuantity,
          amount: item.amount,
        });
        if (validationError) {
          console.warn(`[IMPORT] Skipping invalid picklist item: ${validationError}`, item);
          continue;
        }

        const resolved = resolveCanonicalProductIdentity(item.sku, item.productName, item.rate);
        const finalSku = (resolved.isCanonical && resolved.canonicalSku ? resolved.canonicalSku : item.sku).trim().toUpperCase();
        const finalName = resolved.isCanonical && resolved.officialName ? resolved.officialName : item.productName;

        const product = productCache.get(finalSku) || await lookupProductBySku(finalSku);
        if (!product || (!isMockMode() && !isValidProductUuid(product.id))) {
          throw new Error(`UNRESOLVED_SKU: Missing database UUID for picklist item SKU ${finalSku}`);
        }

        // Store document-specific rate/qty/free_quantity/amount on the line item
        const { error: plItemErr } = await supabase.from('picklist_items').insert({
          picklist_id: picklistRecord.id,
          party_id: party.id,
          product_id: product.id,
          sku: finalSku,
          product_name: finalName,
          quantity: item.quantity,
          free_quantity: item.freeQuantity || 0,
          rate: item.rate,
          amount: item.amount,
        });
        if (plItemErr) {
          throw new Error(`Failed inserting picklist_item ${finalSku}: ${plItemErr.message}`);
        }
        if (isMockMode()) {
          mockStore.savePicklistItem({
            picklist_id: picklistRecord.id,
            party_id: party.id,
            product_id: product.id,
            sku: finalSku,
            product_name: finalName,
            quantity: item.quantity,
            free_quantity: item.freeQuantity || 0,
            rate: item.rate,
            amount: item.amount,
          });
        }
      }
    }

    // Create delivery workload — with duplicate guard
    let deliveryId: string | null = null;
    let isExistingDelivery = false;

    try {
      if (invoiceId) {
        // 1. Invoice-backed delivery: search strictly by invoice_id
        const { data: delByInv } = await supabase
          .from('deliveries')
          .select('id')
          .eq('invoice_id', invoiceId)
          .maybeSingle();

        if (delByInv) {
          deliveryId = delByInv.id;
          isExistingDelivery = true;
          console.warn(`[IMPORT] Delivery for invoice ${invoiceId} already exists (id: ${deliveryId}) — skipping creation.`);
        }
      } else {
        // 2. Picklist-only delivery (no invoice): search by picklist_id + party_id
        const { data: delByParty } = await supabase
          .from('deliveries')
          .select('id')
          .eq('picklist_id', picklistRecord.id)
          .eq('party_id', party.id)
          .is('invoice_id', null)
          .maybeSingle();

        if (delByParty) {
          deliveryId = delByParty.id;
          isExistingDelivery = true;
          console.warn(`[IMPORT] Picklist-only delivery for party ${pair.partyCode} on picklist ${picklist.picklistNumber} already exists (id: ${deliveryId}) — skipping creation.`);
        }
      }

      if (!isExistingDelivery) {
        const { data: delRecord, error: delError } = await supabase.from('deliveries').insert({
          picklist_id: picklistRecord.id,
          party_id: party.id,
          worker_id: assignedWorkerId || null,
          invoice_id: invoiceId,
          status: 'pending',
          sequence_order: seq,
          total_amount: pair.invoice?.netAmount || pair.picklistParty?.totalAmount || 0,
          delivery_date: scheduledDeliveryDate,
          notes: `Generated from SAP Picklist ${picklist.picklistNumber}`,
        }).select('id').single();

        if (delError) {
          console.error(`[IMPORT] Error creating delivery for party ${pair.partyCode}:`, delError.message);
        } else if (delRecord) {
          deliveryId = delRecord.id;
        }
      }
    } catch (delErr) {
      console.error(`[IMPORT] Error querying/creating delivery for party ${pair.partyCode}:`, delErr);
    }

    let targetDelId = deliveryId;
    if (isMockMode()) {
      const mockDel = mockStore.saveDelivery({
        id: deliveryId || undefined,
        picklist_id: picklistRecord.id,
        party_id: party.id,
        worker_id: assignedWorkerId || null,
        invoice_id: invoiceId,
        status: 'pending',
        total_amount: pair.invoice?.netAmount || pair.picklistParty?.totalAmount || 0,
        delivery_date: scheduledDeliveryDate,
        notes: `Generated from SAP Picklist ${picklist.picklistNumber}`,
      });
      targetDelId = deliveryId || mockDel.id;
    }

    // ── Delivery Items: Insert if delivery currently has 0 line items ────────
    // If delivery items already exist, do not duplicate. But if 0 exist, populate them.
    let existingItemCount = 0;
    if (deliveryId) {
      const { count } = await supabase
        .from('delivery_items')
        .select('*', { count: 'exact', head: true })
        .eq('delivery_id', deliveryId);
      existingItemCount = count || 0;
    }

    if ((!isExistingDelivery || existingItemCount === 0) && targetDelId) {
      const sourceItems = (pair.invoice?.items && pair.invoice.items.length > 0)
        ? pair.invoice.items
        : (pair.picklistParty?.items || []);

      for (const item of sourceItems) {
        const resolved = resolveCanonicalProductIdentity(item.sku, item.productName, item.rate);
        const finalSku = (resolved.isCanonical && resolved.canonicalSku ? resolved.canonicalSku : item.sku).trim().toUpperCase();
        const finalName = resolved.isCanonical && resolved.officialName ? resolved.officialName : item.productName;

        const prod = productCache.get(finalSku) || await lookupProductBySku(finalSku);
        if (!prod || (!isMockMode() && !isValidProductUuid(prod.id))) {
          throw new Error(`UNRESOLVED_SKU: Missing database UUID for delivery item SKU ${finalSku}`);
        }

        const { error: delItemErr } = await supabase.from('delivery_items').insert({
          delivery_id: targetDelId,
          product_id: prod.id,
          sku: finalSku,
          product_name: finalName,
          ordered_qty: item.quantity,
          delivered_qty: 0,
          delivered_free_qty: 0,
          returned_qty: 0,
          returned_free_qty: 0,
          damaged_qty: 0,
          damaged_free_qty: 0,
          free_quantity: item.freeQuantity || 0,
          rate: item.rate,
          amount: item.amount,
          ordered_amount: item.amount,
        });
        if (delItemErr) {
          throw new Error(`Failed inserting delivery_item ${finalSku}: ${delItemErr.message}`);
        }
        if (isMockMode() && targetDelId) {
          mockStore.saveDeliveryItem({
            delivery_id: targetDelId,
            product_id: prod?.id || null,
            sku: finalSku,
            product_name: finalName,
            ordered_qty: item.quantity,
            delivered_qty: 0,
            delivered_free_qty: 0,
            returned_qty: 0,
            returned_free_qty: 0,
            damaged_qty: 0,
            damaged_free_qty: 0,
            free_quantity: item.freeQuantity || 0,
            rate: item.rate,
            amount: item.amount,
            ordered_amount: item.amount,
          });
        }
      }
    } else if (isExistingDelivery) {
      console.log(`[IMPORT] Delivery ${targetDelId} already exists — delivery_items insertion skipped.`);
    }
    if (deliveryId && !isExistingDelivery) {
      createdDeliveryIds.push(deliveryId);
    }
  }
  } catch (persistErr) {
    if (picklistRecord?.id) {
      await cleanupPartialImport(picklistRecord.id, createdInvoiceIds, createdDeliveryIds);
    }
    throw persistErr;
  }

  // 4. Trigger Realtime Notifications for Admin and Worker
  try {
    const formattedDate = new Date(scheduledDeliveryDate + 'T00:00:00').toLocaleDateString('en-IN', {
      weekday: 'short',
      day: 'numeric',
      month: 'short',
    });

    // Notify Admin
    addNotification({
      recipient_role: 'admin',
      type: 'picklist',
      title: `Picklist #${picklistRecord.picklist_number} Imported`,
      message: `Route ${picklist.routeName || picklist.routeCode} scheduled for delivery on ${formattedDate} (${matchResult.pairs.length} stops, ₹${Number(picklist.totalAmount || 0).toLocaleString('en-IN')}).`,
      link: '/admin/picklists',
    });

    // Notify Assigned Worker
    if (assignedWorkerId) {
      addNotification({
        recipient_role: 'worker',
        recipient_worker_id: assignedWorkerId,
        type: 'picklist',
        title: `New Route Assigned: ${picklist.routeName || picklist.routeCode}`,
        message: `You have been assigned ${picklist.routeName || picklist.routeCode} for delivery on ${formattedDate} with ${matchResult.pairs.length} customer stops.`,
        link: '/w/route',
      });
    }

    // Log audit event for successful import
    try {
      await supabase.rpc('log_system_event', {
        p_user_id: assignedWorkerId || '',
        p_user_name: 'Admin',
        p_role: 'admin',
        p_module: 'import',
        p_action: 'import_completed',
        p_status: 'success',
        p_detail: `Picklist #${picklistRecord.picklist_number} imported successfully (${matchResult.pairs.length} stops, ₹${Number(picklist.totalAmount || 0).toLocaleString('en-IN')})`,
        p_entity_type: 'picklist',
        p_entity_id: picklistRecord.id,
      });
    } catch {}
  } catch (err) {
    console.error('Failed to dispatch import notification:', err);
  }

  return picklistRecord;
}
