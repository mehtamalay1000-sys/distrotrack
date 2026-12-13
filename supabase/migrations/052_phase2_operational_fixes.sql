-- ============================================================================
-- Migration 052: Phase 2 — Operational Fixes, Credit/Udhari, Unresolved SKUs,
--                Admin Route/Delivery RPCs, Worker Route History,
--                Realtime Publications & Scoped Reset Compatibility
-- ============================================================================
-- Applied exclusively after Migration 051 (does NOT modify 001–051).
-- Preserves all Phase 1 financial protection triggers & RLS boundaries.
-- No Training Mode implemented.
-- ============================================================================

-- ── 1. Mark Delivery Remaining Unpaid Balance as Explicit Credit/Udhari ─────
-- Replaces invalid "credit as collected payment" workflows.
-- Preserves all existing legitimate collections on the delivery/invoice.

CREATE OR REPLACE FUNCTION public.mark_delivery_credit_with_ledger(
    p_delivery_id UUID,
    p_reason TEXT DEFAULT NULL,
    p_actor_id TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $function$
DECLARE
    v_actor_uid uuid;
    v_actor_role text;
    v_current_worker uuid;
    v_is_admin boolean := false;
    v_is_worker boolean := false;

    v_pre_del record;
    v_picklist record;
    v_invoice record;
    v_delivery record;

    v_existing_covered numeric(12, 2) := 0;
    v_settled_collected numeric(12, 2) := 0;
    v_remaining numeric(12, 2) := 0;
    v_ledger_delta numeric(12, 2) := 0;
    v_new_outstanding numeric(12, 2) := 0;
    v_row_cnt integer := 0;
BEGIN
    IF auth.role() = 'service_role' THEN
        v_is_admin := true;
        v_actor_role := 'service_role';
    ELSIF auth.uid() IS NULL THEN
        RAISE EXCEPTION 'Unauthorized: Authentication required' USING ERRCODE = '42501';
    ELSE
        v_actor_uid := auth.uid();
        v_is_admin := public.is_current_user_admin_or_master();
        v_is_worker := public.is_current_user_worker();
        IF NOT v_is_admin AND NOT v_is_worker THEN
            RAISE EXCEPTION 'Unauthorized' USING ERRCODE = '42501';
        END IF;
        v_actor_role := public.get_current_app_role();
        v_current_worker := public.get_current_worker_id();
    END IF;

    IF p_delivery_id IS NULL THEN
        RAISE EXCEPTION 'Delivery ID is required.';
    END IF;

    SELECT id, party_id, picklist_id, invoice_id, worker_id
      INTO v_pre_del
    FROM public.deliveries
    WHERE id = p_delivery_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Delivery % not found', p_delivery_id;
    END IF;

    -- Canonical lock order: parties -> picklists -> invoices -> deliveries -> payments
    PERFORM 1 FROM public.parties WHERE id = v_pre_del.party_id FOR UPDATE;

    IF v_pre_del.picklist_id IS NOT NULL THEN
        SELECT * INTO v_picklist FROM public.picklists WHERE id = v_pre_del.picklist_id FOR UPDATE;
    END IF;
    IF v_pre_del.invoice_id IS NOT NULL THEN
        SELECT * INTO v_invoice FROM public.invoices WHERE id = v_pre_del.invoice_id FOR UPDATE;
    END IF;
    SELECT * INTO v_delivery FROM public.deliveries WHERE id = p_delivery_id FOR UPDATE;

    IF v_is_worker THEN
        IF v_delivery.worker_id IS DISTINCT FROM v_current_worker
           AND (v_delivery.picklist_id IS NULL OR v_picklist.worker_id IS DISTINCT FROM v_current_worker) THEN
            RAISE EXCEPTION 'Unauthorized: Delivery does not belong to authenticated worker.' USING ERRCODE = '42501';
        END IF;
        IF v_delivery.picklist_id IS NOT NULL AND (
            v_picklist.status = 'completed'
            OR COALESCE(v_picklist.financial_reconciliation_status, 'pending') IN ('reconciled', 'discrepancy', 'closed')
        ) THEN
            RAISE EXCEPTION 'Unauthorized: Route picklist is already closed.' USING ERRCODE = '42501';
        END IF;
    END IF;

    IF v_delivery.status NOT IN ('delivered', 'partial') THEN
        RAISE EXCEPTION 'Delivery must be completed (delivered or partial) before marking unpaid balance as Credit/Udhari. Current status: %.', v_delivery.status;
    END IF;

    IF COALESCE(v_delivery.delivered_amount, 0) <= 0 THEN
        RAISE EXCEPTION 'Cannot mark Credit/Udhari on a zero-value or refused delivery (delivered_amount = ₹0).';
    END IF;

    -- Compute all existing settled + pending settlement coverage without altering or deleting any payment
    WITH cov AS (
        SELECT ipa.allocated_amount AS amt
        FROM public.invoice_payment_allocations ipa
        WHERE ipa.delivery_id = p_delivery_id
          AND ipa.allocation_status IN ('active', 'pending')
        UNION ALL
        SELECT pay.amount AS amt
        FROM public.payments pay
        WHERE pay.delivery_id = p_delivery_id
          AND (public._is_payment_realized(pay.payment_mode, pay.status, pay.verification_status)
               OR public._is_payment_pending_settlement(pay.payment_mode, pay.status, pay.verification_status))
          AND NOT EXISTS (SELECT 1 FROM public.invoice_payment_allocations ipa2 WHERE ipa2.payment_id = pay.id)
    )
    SELECT COALESCE(SUM(amt), 0) INTO v_existing_covered FROM cov;

    v_remaining := ROUND(GREATEST(0, COALESCE(v_delivery.delivered_amount, 0) - v_existing_covered), 2);
    IF v_remaining <= 0.01 THEN
        RAISE EXCEPTION 'Delivery is already fully covered (₹%) by recorded/pending payments; zero remaining balance to mark as credit.',
            ROUND(v_existing_covered, 2);
    END IF;

    -- Ensure single authoritative SALE debit exists if missing (only inserts once; respects incomplete historical guard)
    IF NOT EXISTS (
        SELECT 1 FROM public.party_financial_ledger
        WHERE delivery_id = p_delivery_id
          AND entry_type = 'sale'
          AND status = 'valid'
    ) THEN
        IF NOT public._party_has_incomplete_ledger(v_delivery.party_id) THEN
            INSERT INTO public.party_financial_ledger (
                party_id, invoice_id, delivery_id, payment_id, picklist_id, route_id,
                entry_type, amount, direction, status, reference_id, notes, created_by, idempotency_key
            ) VALUES (
                v_delivery.party_id, v_delivery.invoice_id, p_delivery_id, NULL,
                v_delivery.picklist_id, CASE WHEN v_delivery.picklist_id IS NOT NULL THEN v_picklist.route_id ELSE NULL END,
                'sale', ROUND(v_delivery.delivered_amount, 2), 'debit', 'valid',
                COALESCE(v_delivery.invoice_id::text, 'DEL:' || p_delivery_id::text),
                'Commercial sale recorded on credit marking',
                COALESCE(v_actor_uid::text, p_actor_id, 'admin'),
                'sale:' || p_delivery_id::text
            ) ON CONFLICT (idempotency_key) DO NOTHING;

            GET DIAGNOSTICS v_row_cnt = ROW_COUNT;
            IF v_row_cnt > 0 THEN
                v_ledger_delta := ROUND(v_delivery.delivered_amount, 2);
            END IF;
        END IF;
    END IF;

    UPDATE public.deliveries
    SET is_explicit_credit = true,
        credit_marked_at = COALESCE(credit_marked_at, now()),
        credit_marked_by = COALESCE(credit_marked_by, v_actor_uid),
        payment_mode = CASE
            WHEN v_existing_covered > 0.01 THEN 'split'
            ELSE 'credit'
        END,
        notes = CASE
            WHEN p_reason IS NOT NULL AND trim(p_reason) <> '' THEN
                COALESCE(NULLIF(trim(notes), '') || ' | ', '') || 'Credit marked: ' || trim(p_reason)
            ELSE notes
        END,
        updated_at = now()
    WHERE id = p_delivery_id;

    PERFORM public._recompute_financial_aggregates(p_delivery_id, v_delivery.invoice_id, v_delivery.picklist_id);
    v_new_outstanding := public._apply_party_balance_update(v_delivery.party_id, v_ledger_delta);

    SELECT collected_amount INTO v_settled_collected FROM public.deliveries WHERE id = p_delivery_id;

    PERFORM public.log_system_event(
        COALESCE(v_actor_uid::text, p_actor_id, 'admin'),
        CASE WHEN v_is_admin THEN 'Admin/Master' ELSE 'Worker' END,
        COALESCE(v_actor_role, 'master'),
        'financial',
        'delivery_marked_credit',
        'success',
        'Marked remaining balance ₹' || v_remaining || ' of delivery ' || p_delivery_id
            || ' (delivered ₹' || v_delivery.delivered_amount || ', collected ₹' || COALESCE(v_settled_collected, 0)
            || ') as Credit/Udhari.' || COALESCE(' Reason: ' || NULLIF(trim(p_reason), ''), ''),
        'delivery',
        p_delivery_id::text
    );

    RETURN jsonb_build_object(
        'success', true,
        'delivery_id', p_delivery_id,
        'party_id', v_delivery.party_id,
        'delivered_amount', v_delivery.delivered_amount,
        'collected_amount', COALESCE(v_settled_collected, 0),
        'credit_amount', v_remaining,
        'is_explicit_credit', true,
        'party_outstanding', v_new_outstanding
    );
END;
$function$;

REVOKE EXECUTE ON FUNCTION public.mark_delivery_credit_with_ledger(UUID, TEXT, TEXT) FROM anon, PUBLIC;
GRANT EXECUTE ON FUNCTION public.mark_delivery_credit_with_ledger(UUID, TEXT, TEXT) TO authenticated, service_role;


-- ── 2. Allow Verified Invoice Payment Collection Even If SKU Unresolved ──────
-- Updates complete_delivery_with_ledger (same 11-param signature) so a verified
-- invoice item with product_id IS NULL skips stock movement cleanly and records
-- an unmapped_sku_exceptions row instead of blocking invoice settlement.

CREATE OR REPLACE FUNCTION public.complete_delivery_with_ledger(
    p_delivery_id uuid,
    p_worker_id uuid,
    p_items jsonb,
    p_payment_mode text DEFAULT 'cash'::text,
    p_payment_amount numeric DEFAULT 0,
    p_reference_number text DEFAULT NULL::text,
    p_cheque_number text DEFAULT NULL::text,
    p_cheque_date date DEFAULT NULL::date,
    p_cheque_bank text DEFAULT NULL::text,
    p_notes text DEFAULT NULL::text,
    p_payments jsonb DEFAULT NULL::jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
    v_actor_uid uuid;
    v_actor_role text;
    v_current_worker uuid;
    v_is_admin boolean := false;
    v_is_worker boolean := false;

    v_pre_del record;
    v_delivery record;
    v_picklist record;
    v_invoice record;
    v_item record;
    v_item_input jsonb;
    v_item_id uuid;
    v_seen_item_ids uuid[] := '{}';
    v_del_qty numeric;
    v_del_free numeric;
    v_ret_qty numeric;
    v_ret_free numeric;
    v_dam_qty numeric;
    v_dam_free numeric;
    v_phys_del numeric;
    v_phys_dam numeric;
    v_item_rate numeric;
    v_veh_stock numeric;
    v_item_count integer;
    v_input_count integer;
    v_ordered_items_sum numeric := 0;
    v_delivered_items_sum numeric := 0;
    v_final_delivered_amount numeric := 0;
    v_all_delivered boolean := true;
    v_all_zero boolean := true;
    v_final_status text;

    v_existing_del_covered numeric(12, 2) := 0;
    v_existing_inv_covered numeric(12, 2) := 0;
    v_inv_total_billable numeric(12, 2) := 0;
    v_pay_item jsonb;
    v_pay_mode text;
    v_pay_amt numeric;
    v_pay_ref text;
    v_pay_chk_num text;
    v_pay_chk_date date;
    v_pay_chk_bank text;
    v_pay_notes text;
    v_pay_status text;
    v_pay_verif_status text;
    v_pay_alloc_status text;
    v_real_payment_count integer := 0;
    v_last_real_mode text := NULL;
    v_new_real_total numeric := 0;
    v_split_credit_total numeric := 0;
    v_credit_line_count integer := 0;
    v_is_explicit_credit boolean := false;
    v_remaining_after_real numeric := 0;
    v_payment_id uuid;
    v_idx integer := 0;
    v_assigned_worker_id uuid;
    v_received_by_worker_id uuid;
    v_effective_delivery_date date;
    v_settled_collected numeric := 0;
    v_ledger_delta numeric(12, 2) := 0;
    v_new_outstanding numeric(12, 2) := 0;
    v_sale_inserted boolean := false;
    v_unresolved_sku_deferred boolean := false;
BEGIN
    -- 0. Verified caller auth (P0-2)
    IF auth.role() = 'service_role' THEN
        v_is_admin := true;
        v_actor_role := 'service_role';
    ELSIF auth.uid() IS NULL THEN
        RAISE EXCEPTION 'Unauthorized: Authentication required' USING ERRCODE = '42501';
    ELSE
        v_actor_uid := auth.uid();
        v_is_admin := public.is_current_user_admin_or_master();
        v_is_worker := public.is_current_user_worker();
        IF NOT v_is_admin AND NOT v_is_worker THEN
            RAISE EXCEPTION 'Unauthorized' USING ERRCODE = '42501';
        END IF;
        v_actor_role := public.get_current_app_role();
        v_current_worker := public.get_current_worker_id();
    END IF;

    -- 1. Pre-fetch FKs without locks to establish CANONICAL LOCK ORDER (P0-4):
    --    parties -> picklists -> invoices -> deliveries -> delivery_items -> payments
    SELECT id, party_id, picklist_id, invoice_id, worker_id
    INTO v_pre_del
    FROM public.deliveries
    WHERE id = p_delivery_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Delivery % not found', p_delivery_id;
    END IF;

    PERFORM 1 FROM public.parties WHERE id = v_pre_del.party_id FOR UPDATE;

    IF v_pre_del.picklist_id IS NOT NULL THEN
        SELECT * INTO v_picklist FROM public.picklists WHERE id = v_pre_del.picklist_id FOR UPDATE;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'Picklist % for delivery % not found', v_pre_del.picklist_id, p_delivery_id;
        END IF;
    ELSE
        RAISE EXCEPTION 'Picklist linkage is required to complete delivery %', p_delivery_id;
    END IF;

    IF v_pre_del.invoice_id IS NOT NULL THEN
        SELECT * INTO v_invoice FROM public.invoices WHERE id = v_pre_del.invoice_id FOR UPDATE;
    END IF;

    SELECT * INTO v_delivery FROM public.deliveries WHERE id = p_delivery_id FOR UPDATE;

    -- Horizontal scope check & completed-route protection
    IF v_is_worker THEN
        IF v_delivery.worker_id IS DISTINCT FROM v_current_worker
           AND v_picklist.worker_id IS DISTINCT FROM v_current_worker THEN
            RAISE EXCEPTION 'Unauthorized: Authenticated worker % is not assigned to delivery %', v_current_worker, p_delivery_id USING ERRCODE = '42501';
        END IF;
        IF v_picklist.status = 'completed' OR v_picklist.financial_reconciliation_status IN ('reconciled', 'discrepancy') THEN
            RAISE EXCEPTION 'Unauthorized: Route picklist % is already closed (%).', v_picklist.picklist_number, v_picklist.status USING ERRCODE = '42501';
        END IF;
    END IF;

    IF v_delivery.status IN ('delivered', 'partial', 'refused', 'failed', 'cancelled') THEN
        RETURN jsonb_build_object(
            'success', true,
            'already_completed', true,
            'delivery_id', p_delivery_id,
            'status', v_delivery.status,
            'delivered_amount', v_delivery.delivered_amount,
            'collected_amount', v_delivery.collected_amount,
            'message', 'Delivery was already finalized'
        );
    END IF;

    v_assigned_worker_id := COALESCE(v_delivery.worker_id, v_picklist.worker_id, p_worker_id);
    v_received_by_worker_id := CASE
        WHEN v_is_worker THEN v_current_worker
        ELSE p_worker_id
    END;
    v_effective_delivery_date := COALESCE(v_delivery.delivery_date, v_picklist.date, CURRENT_DATE);

    IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array' THEN
        RAISE EXCEPTION 'Delivery items array is required';
    END IF;

    SELECT count(*) INTO v_item_count FROM public.delivery_items WHERE delivery_id = p_delivery_id;
    v_input_count := jsonb_array_length(p_items);

    IF v_item_count <> v_input_count THEN
        RAISE EXCEPTION 'Item count mismatch: expected %, received %', v_item_count, v_input_count;
    END IF;

    IF v_item_count = 0 THEN
        IF COALESCE(v_delivery.total_amount, 0) > 0 THEN
            RAISE EXCEPTION 'Delivery % has total_amount ₹% but zero delivery_items; cannot complete without items.',
                p_delivery_id, v_delivery.total_amount;
        END IF;
        v_all_delivered := false;
        v_all_zero := true;
        v_final_status := 'refused';
        v_final_delivered_amount := 0;
    ELSE
        PERFORM 1 FROM public.delivery_items WHERE delivery_id = p_delivery_id ORDER BY id FOR UPDATE;

        FOR v_item_input IN SELECT * FROM jsonb_array_elements(p_items) LOOP
            v_item_id := (v_item_input->>'delivery_item_id')::uuid;
            IF v_item_id IS NULL THEN
                RAISE EXCEPTION 'delivery_item_id cannot be null';
            END IF;
            IF v_item_id = ANY(v_seen_item_ids) THEN
                RAISE EXCEPTION 'Duplicate delivery_item_id % submitted in p_items payload', v_item_id;
            END IF;
            v_seen_item_ids := array_append(v_seen_item_ids, v_item_id);

            v_del_qty := COALESCE((v_item_input->>'delivered_qty')::numeric, 0);
            v_del_free := COALESCE((v_item_input->>'delivered_free_qty')::numeric, 0);
            v_ret_qty := COALESCE((v_item_input->>'returned_qty')::numeric, 0);
            v_ret_free := COALESCE((v_item_input->>'returned_free_qty')::numeric, 0);
            v_dam_qty := COALESCE((v_item_input->>'damaged_qty')::numeric, 0);
            v_dam_free := COALESCE((v_item_input->>'damaged_free_qty')::numeric, 0);

            SELECT * INTO v_item
            FROM public.delivery_items
            WHERE id = v_item_id AND delivery_id = p_delivery_id;

            IF NOT FOUND THEN
                RAISE EXCEPTION 'Delivery item % not found for delivery %', v_item_id, p_delivery_id;
            END IF;

            IF v_del_qty < 0 OR v_del_free < 0 OR v_ret_qty < 0 OR v_ret_free < 0 OR v_dam_qty < 0 OR v_dam_free < 0 THEN
                RAISE EXCEPTION 'Negative quantity submitted for SKU %', v_item.sku;
            END IF;

            IF (v_del_qty + v_ret_qty + v_dam_qty) <> v_item.ordered_qty THEN
                RAISE EXCEPTION 'Commercial quantity mismatch for SKU %: delivered (%) + returned (%) + damaged (%) must equal ordered (%)',
                    v_item.sku, v_del_qty, v_ret_qty, v_dam_qty, v_item.ordered_qty;
            END IF;

            IF (v_del_free + v_ret_free + v_dam_free) <> v_item.free_quantity THEN
                RAISE EXCEPTION 'Free quantity mismatch for SKU %: delivered free (%) + returned free (%) + damaged free (%) must equal ordered free (%)',
                    v_item.sku, v_del_free, v_ret_free, v_dam_free, v_item.free_quantity;
            END IF;

            v_phys_del := v_del_qty + v_del_free;
            v_phys_dam := v_dam_qty + v_dam_free;
            v_item_rate := COALESCE(v_item.rate, 0);

            v_ordered_items_sum := v_ordered_items_sum + (v_item.ordered_qty * v_item_rate);
            v_delivered_items_sum := v_delivered_items_sum + (v_del_qty * v_item_rate);

            -- Keep financial collection independent of unresolved inventory movements:
            -- Only require product_id when creating inventory movements; for verified invoice
            -- items lacking product_id, defer stock movement and surface exception for Admin SKU mapping.
            IF (v_phys_del > 0 OR v_phys_dam > 0) THEN
                IF v_item.product_id IS NULL THEN
                    IF v_delivery.invoice_id IS NULL AND (v_item.sku IS NULL OR trim(v_item.sku) = '') THEN
                        RAISE EXCEPTION 'Product identity unresolved: item % (%) lacks invoice & SKU identity.',
                            COALESCE(v_item.product_name, 'Unknown'), v_item_id;
                    END IF;
                    v_unresolved_sku_deferred := true;
                    IF NULLIF(trim(COALESCE(v_item.sku, '')), '') IS NOT NULL THEN
                        INSERT INTO public.unmapped_sku_exceptions (
                            sku, imported_product_name, source_type, source_reference, status, notes
                        ) VALUES (
                            trim(v_item.sku),
                            NULLIF(trim(COALESCE(v_item.product_name, '')), ''),
                            CASE WHEN v_delivery.invoice_id IS NOT NULL THEN 'bill' ELSE 'picklist' END,
                            COALESCE(v_picklist.picklist_number, p_delivery_id::text),
                            'unresolved',
                            'Encountered during delivery completion; financial settlement proceeded without fake stock movement.'
                        )
                        ON CONFLICT (sku) DO UPDATE
                            SET last_seen_at = now(),
                                imported_product_name = COALESCE(unmapped_sku_exceptions.imported_product_name, EXCLUDED.imported_product_name),
                                status = CASE WHEN unmapped_sku_exceptions.status = 'ignored' THEN 'unresolved' ELSE unmapped_sku_exceptions.status END;
                    END IF;
                ELSE
                    v_veh_stock := public.get_vehicle_stock(v_delivery.picklist_id, v_item.product_id);
                    IF v_veh_stock < (v_phys_del + v_phys_dam) THEN
                        INSERT INTO public.route_stock_exceptions (
                            picklist_id, route_id, worker_id, product_id, sku, product_name,
                            required_quantity, recorded_warehouse_stock, shortage_quantity, status, notes
                        ) VALUES (
                            v_delivery.picklist_id, v_picklist.route_id, v_assigned_worker_id,
                            v_item.product_id, v_item.sku, v_item.product_name,
                            (v_phys_del + v_phys_dam), v_veh_stock, (v_phys_del + v_phys_dam) - v_veh_stock,
                            'open', 'Stock shortage detected during delivery completion. Non-blocking operational exception recorded.'
                        );
                    END IF;
                END IF;
            END IF;

            IF v_item.product_id IS NOT NULL AND v_phys_del > 0 THEN
                INSERT INTO public.inventory_movements (
                    product_id, sku, movement_type, quantity, direction,
                    from_location, to_location, picklist_id, route_id, delivery_id,
                    party_id, worker_id, reference_number, notes, idempotency_key
                ) VALUES (
                    v_item.product_id, v_item.sku, 'delivery_fulfilled', v_phys_del, 'out',
                    'vehicle', 'customer', v_delivery.picklist_id, v_picklist.route_id, p_delivery_id,
                    v_delivery.party_id, v_assigned_worker_id, 'DEL:' || p_delivery_id::text,
                    'Delivered to customer: ' || v_item.sku,
                    'del-mov:' || p_delivery_id::text || ':' || v_item_id::text || ':del'
                ) ON CONFLICT (idempotency_key) DO NOTHING;
            END IF;

            IF v_item.product_id IS NOT NULL AND v_phys_dam > 0 THEN
                INSERT INTO public.inventory_movements (
                    product_id, sku, movement_type, quantity, direction,
                    from_location, to_location, picklist_id, route_id, delivery_id,
                    party_id, worker_id, reference_number, notes, idempotency_key
                ) VALUES (
                    v_item.product_id, v_item.sku, 'damaged_transit', v_phys_dam, 'out',
                    'vehicle', 'damaged_quarantine', v_delivery.picklist_id, v_picklist.route_id, p_delivery_id,
                    v_delivery.party_id, v_assigned_worker_id, 'DEL:' || p_delivery_id::text,
                    'Damaged in transit: ' || v_item.sku,
                    'del-mov:' || p_delivery_id::text || ':' || v_item_id::text || ':dam'
                ) ON CONFLICT (idempotency_key) DO NOTHING;
            END IF;

            UPDATE public.delivery_items
            SET delivered_qty = v_del_qty,
                delivered_free_qty = v_del_free,
                returned_qty = v_ret_qty,
                returned_free_qty = v_ret_free,
                damaged_qty = v_dam_qty,
                damaged_free_qty = v_dam_free,
                amount = v_del_qty * v_item_rate
            WHERE id = v_item_id;

            IF v_del_qty <> v_item.ordered_qty OR v_del_free <> v_item.free_quantity THEN
                v_all_delivered := false;
            END IF;
            IF v_phys_del > 0 THEN
                v_all_zero := false;
            END IF;
        END LOOP;

        IF EXISTS (
            SELECT 1 FROM public.delivery_items
            WHERE delivery_id = p_delivery_id AND NOT (id = ANY(v_seen_item_ids))
        ) THEN
            RAISE EXCEPTION 'Missing delivery_items in submission for delivery %', p_delivery_id;
        END IF;

        IF v_all_delivered THEN
            v_final_status := 'delivered';
            v_final_delivered_amount := COALESCE(NULLIF(v_delivery.total_amount, 0), v_delivered_items_sum);
        ELSIF v_all_zero THEN
            v_final_status := 'refused';
            v_final_delivered_amount := 0;
        ELSE
            v_final_status := 'partial';
            IF v_delivery.total_amount > 0 AND v_ordered_items_sum > 0 THEN
                v_final_delivered_amount := ROUND(v_delivery.total_amount * (v_delivered_items_sum / v_ordered_items_sum), 2);
            ELSE
                v_final_delivered_amount := v_delivered_items_sum;
            END IF;
        END IF;
    END IF;

    -- 3. Pre-existing active + pending coverage
    WITH pre_del_cov AS (
        SELECT ipa.allocated_amount AS amt
        FROM public.invoice_payment_allocations ipa
        WHERE ipa.delivery_id = p_delivery_id
          AND ipa.allocation_status IN ('active', 'pending')
        UNION ALL
        SELECT pay.amount AS amt
        FROM public.payments pay
        WHERE pay.delivery_id = p_delivery_id
          AND (public._is_payment_realized(pay.payment_mode, pay.status, pay.verification_status)
               OR public._is_payment_pending_settlement(pay.payment_mode, pay.status, pay.verification_status))
          AND NOT EXISTS (
              SELECT 1 FROM public.invoice_payment_allocations ipa2 WHERE ipa2.payment_id = pay.id
          )
    )
    SELECT COALESCE(SUM(amt), 0) INTO v_existing_del_covered FROM pre_del_cov;

    IF v_delivery.invoice_id IS NOT NULL THEN
        WITH pre_inv_cov AS (
            SELECT ipa.allocated_amount AS amt
            FROM public.invoice_payment_allocations ipa
            WHERE ipa.invoice_id = v_delivery.invoice_id
              AND ipa.allocation_status IN ('active', 'pending')
            UNION ALL
            SELECT pay.amount AS amt
            FROM public.payments pay
            WHERE (pay.invoice_id = v_delivery.invoice_id OR pay.delivery_id IN (SELECT d.id FROM public.deliveries d WHERE d.invoice_id = v_delivery.invoice_id))
              AND (public._is_payment_realized(pay.payment_mode, pay.status, pay.verification_status)
                   OR public._is_payment_pending_settlement(pay.payment_mode, pay.status, pay.verification_status))
              AND NOT EXISTS (
                  SELECT 1 FROM public.invoice_payment_allocations ipa2 WHERE ipa2.payment_id = pay.id
              )
        )
        SELECT COALESCE(SUM(amt), 0) INTO v_existing_inv_covered FROM pre_inv_cov;

        SELECT COALESCE(SUM(
            CASE
                WHEN d.id = p_delivery_id THEN v_final_delivered_amount
                WHEN d.status IN ('delivered', 'partial') THEN COALESCE(d.delivered_amount, 0)
                WHEN d.status IN ('pending', 'out_for_delivery') THEN COALESCE(d.total_amount, 0)
                ELSE 0
            END
        ), 0)
        INTO v_inv_total_billable
        FROM public.deliveries d
        WHERE d.invoice_id = v_delivery.invoice_id;
    END IF;

    IF v_existing_del_covered > v_final_delivered_amount + 0.01 THEN
        RAISE EXCEPTION 'Existing pre-recorded payments ₹% exceed final delivered value ₹%. Reverse/adjust prior payment before finalizing as %.',
            v_existing_del_covered, v_final_delivered_amount, v_final_status;
    END IF;

    -- 4. Authoritative SALE debit
    IF v_final_delivered_amount > 0 AND v_final_status IN ('delivered', 'partial') THEN
        IF NOT EXISTS (
            SELECT 1 FROM public.party_financial_ledger
            WHERE delivery_id = p_delivery_id
              AND entry_type = 'sale'
              AND status = 'valid'
        ) THEN
            INSERT INTO public.party_financial_ledger (
                party_id, invoice_id, delivery_id, payment_id, picklist_id, route_id,
                entry_type, amount, direction, status, reference_id, notes, created_by, idempotency_key
            ) VALUES (
                v_delivery.party_id, v_delivery.invoice_id, p_delivery_id, NULL,
                v_delivery.picklist_id, v_picklist.route_id,
                'sale', ROUND(v_final_delivered_amount, 2), 'debit', 'valid',
                COALESCE(v_delivery.invoice_id::text, 'DEL:' || p_delivery_id::text),
                'Commercial sale delivered (' || v_final_status || ')',
                COALESCE(v_actor_uid::text, v_received_by_worker_id::text, v_assigned_worker_id::text, 'system'),
                'sale:' || p_delivery_id::text
            ) ON CONFLICT (idempotency_key) DO NOTHING;

            GET DIAGNOSTICS v_idx = ROW_COUNT;
            IF v_idx > 0 THEN
                v_sale_inserted := true;
                v_ledger_delta := v_ledger_delta + ROUND(v_final_delivered_amount, 2);
            END IF;
            v_idx := 0;
        END IF;
    END IF;

    -- 5. Payments (split or single)
    IF p_payments IS NOT NULL AND jsonb_typeof(p_payments) = 'array' AND jsonb_array_length(p_payments) > 0 THEN
        FOR v_pay_item IN SELECT * FROM jsonb_array_elements(p_payments) LOOP
            v_pay_mode := COALESCE(v_pay_item->>'mode', v_pay_item->>'payment_mode', 'cash');
            v_pay_amt := COALESCE((v_pay_item->>'amount')::numeric, 0);

            IF v_pay_amt < 0 THEN
                RAISE EXCEPTION 'Negative payment amount in split payment is not allowed';
            END IF;
            IF v_pay_mode NOT IN ('cash', 'upi', 'cheque', 'credit') THEN
                RAISE EXCEPTION 'Invalid payment mode in split payment: %', v_pay_mode;
            END IF;

            IF v_pay_mode = 'credit' THEN
                v_credit_line_count := v_credit_line_count + 1;
                IF v_credit_line_count > 1 THEN
                    RAISE EXCEPTION 'Multiple credit entries inside one split payment payload are not allowed';
                END IF;
                IF v_pay_amt <= 0 THEN
                    RAISE EXCEPTION 'Credit amount in split payment must be greater than zero';
                END IF;
                v_is_explicit_credit := true;
                v_split_credit_total := v_split_credit_total + v_pay_amt;
            ELSIF v_pay_amt > 0 THEN
                v_new_real_total := v_new_real_total + v_pay_amt;
            END IF;
        END LOOP;

        IF v_new_real_total > 0 AND (v_final_status = 'refused' OR v_final_delivered_amount <= 0) THEN
            RAISE EXCEPTION 'Cannot record payment for a refused or zero-amount delivery';
        END IF;

        IF (v_existing_del_covered + v_new_real_total) > v_final_delivered_amount + 0.01 THEN
            RAISE EXCEPTION 'Overpayment rejected: existing delivery payments ₹% + new split ₹% exceeds delivered amount ₹%',
                v_existing_del_covered, v_new_real_total, v_final_delivered_amount;
        END IF;

        IF v_delivery.invoice_id IS NOT NULL AND (v_existing_inv_covered + v_new_real_total) > v_inv_total_billable + 0.01 THEN
            RAISE EXCEPTION 'Invoice overpayment rejected: invoice payments ₹% + new split ₹% exceeds invoice payable ₹%',
                v_existing_inv_covered, v_new_real_total, v_inv_total_billable;
        END IF;

        v_remaining_after_real := GREATEST(0, ROUND(v_final_delivered_amount - v_existing_del_covered - v_new_real_total, 2));
        IF v_is_explicit_credit THEN
            IF v_remaining_after_real <= 0.01 THEN
                RAISE EXCEPTION 'Cannot mark ₹% as credit when zero balance remains after payments.', v_split_credit_total;
            END IF;
            IF ABS(v_split_credit_total - v_remaining_after_real) > 0.01 THEN
                RAISE EXCEPTION 'Inconsistent split credit amount ₹%: remaining unpaid balance is ₹%',
                    v_split_credit_total, v_remaining_after_real;
            END IF;
        END IF;

        FOR v_pay_item IN SELECT * FROM jsonb_array_elements(p_payments) LOOP
            v_pay_mode := COALESCE(v_pay_item->>'mode', v_pay_item->>'payment_mode', 'cash');
            v_pay_amt := COALESCE((v_pay_item->>'amount')::numeric, 0);
            v_pay_ref := NULLIF(trim(COALESCE(v_pay_item->>'reference_number', '')), '');
            v_pay_chk_num := NULLIF(trim(COALESCE(v_pay_item->>'cheque_number', '')), '');
            v_pay_chk_date := NULLIF(trim(COALESCE(v_pay_item->>'cheque_date', '')), '')::date;
            v_pay_chk_bank := NULLIF(trim(COALESCE(v_pay_item->>'cheque_bank', '')), '');
            v_pay_notes := v_pay_item->>'notes';

            IF v_pay_mode = 'credit' OR v_pay_amt <= 0 THEN
                CONTINUE;
            END IF;

            IF v_pay_mode = 'upi' THEN
                IF v_pay_ref IS NULL THEN
                    RAISE EXCEPTION 'UPI reference number / UTR is required for online/UPI payment';
                END IF;
                PERFORM pg_advisory_xact_lock(hashtext('upi:' || upper(v_pay_ref)));
                IF EXISTS (
                    SELECT 1 FROM public.payments
                    WHERE payment_mode = 'upi'
                      AND upper(trim(reference_number)) = upper(v_pay_ref)
                      AND status NOT IN ('reversed', 'bounced', 'cancelled', 'rejected')
                ) THEN
                    RAISE EXCEPTION 'Duplicate UPI reference number %: already recorded in system', v_pay_ref;
                END IF;
                v_pay_status := 'pending';
                v_pay_verif_status := 'pending_verification';
                v_pay_alloc_status := 'pending';
            ELSIF v_pay_mode = 'cheque' THEN
                IF v_pay_chk_num IS NULL THEN
                    RAISE EXCEPTION 'Cheque number is required for cheque payment';
                END IF;
                PERFORM pg_advisory_xact_lock(hashtext('chq:' || v_delivery.party_id::text || ':' || upper(v_pay_chk_num)));
                IF EXISTS (
                    SELECT 1 FROM public.payments
                    WHERE payment_mode = 'cheque'
                      AND party_id = v_delivery.party_id
                      AND upper(trim(cheque_number)) = upper(v_pay_chk_num)
                      AND status IN ('pending', 'cleared')
                ) THEN
                    RAISE EXCEPTION 'Duplicate cheque number % for this party: active cheque already exists', v_pay_chk_num;
                END IF;
                v_pay_status := 'pending';
                v_pay_verif_status := 'not_required';
                v_pay_alloc_status := 'pending';
            ELSE
                v_pay_status := 'collected';
                v_pay_verif_status := 'not_required';
                v_pay_alloc_status := 'active';
            END IF;

            v_idx := v_idx + 1;
            v_real_payment_count := v_real_payment_count + 1;
            v_last_real_mode := v_pay_mode;

            INSERT INTO public.payments (
                delivery_id, party_id, invoice_id, worker_id, received_by_worker_id,
                recorded_by_user_id, recorded_by_role, picklist_id, route_id,
                collected_picklist_id, collected_route_id,
                amount, payment_mode, reference_number, cheque_number, cheque_date, cheque_bank,
                notes, payment_date, status, verification_status, collection_scope, idempotency_key
            ) VALUES (
                p_delivery_id, v_delivery.party_id, v_delivery.invoice_id,
                v_assigned_worker_id, v_received_by_worker_id,
                v_actor_uid, v_actor_role, v_delivery.picklist_id, v_picklist.route_id,
                v_delivery.picklist_id, v_picklist.route_id,
                ROUND(v_pay_amt, 2), v_pay_mode, v_pay_ref, v_pay_chk_num, v_pay_chk_date, v_pay_chk_bank,
                v_pay_notes, v_effective_delivery_date, v_pay_status, v_pay_verif_status, 'current_delivery',
                'split:' || p_delivery_id::text || ':' || v_idx::text
            )
            ON CONFLICT (idempotency_key) DO NOTHING
            RETURNING id INTO v_payment_id;

            IF v_payment_id IS NOT NULL THEN
                PERFORM public._allocate_payment_to_invoice(
                    v_payment_id, v_delivery.invoice_id, p_delivery_id, ROUND(v_pay_amt, 2), v_pay_alloc_status
                );

                IF v_pay_mode = 'cash' THEN
                    INSERT INTO public.party_financial_ledger (
                        party_id, invoice_id, delivery_id, payment_id, picklist_id, route_id,
                        entry_type, amount, direction, status, reference_id, notes, created_by, idempotency_key
                    ) VALUES (
                        v_delivery.party_id, v_delivery.invoice_id, p_delivery_id, v_payment_id,
                        v_delivery.picklist_id, v_picklist.route_id,
                        'payment', ROUND(v_pay_amt, 2), 'credit', 'valid',
                        'COLL:' || p_delivery_id::text,
                        'Cash payment collected during delivery',
                        COALESCE(v_actor_uid::text, v_received_by_worker_id::text, v_assigned_worker_id::text, 'system'),
                        'ledg:' || p_delivery_id::text || ':' || v_idx::text
                    ) ON CONFLICT (idempotency_key) DO NOTHING;

                    v_ledger_delta := v_ledger_delta - ROUND(v_pay_amt, 2);
                END IF;
            END IF;
        END LOOP;
    ELSE
        v_pay_mode := COALESCE(p_payment_mode, 'cash');
        IF v_pay_mode NOT IN ('cash', 'upi', 'cheque', 'credit') THEN
            RAISE EXCEPTION 'Invalid payment mode: %', v_pay_mode;
        END IF;
        IF COALESCE(p_payment_amount, 0) < 0 THEN
            RAISE EXCEPTION 'Payment amount cannot be negative';
        END IF;

        IF v_pay_mode = 'credit' THEN
            IF v_final_delivered_amount > 0 THEN
                v_is_explicit_credit := true;
            END IF;
        ELSIF COALESCE(p_payment_amount, 0) > 0 THEN
            IF v_final_status = 'refused' OR v_final_delivered_amount <= 0 THEN
                RAISE EXCEPTION 'Cannot record payment for a refused or zero-amount delivery';
            END IF;
            IF (v_existing_del_covered + p_payment_amount) > v_final_delivered_amount + 0.01 THEN
                RAISE EXCEPTION 'Overpayment rejected: existing delivery payments ₹% + new payment ₹% exceeds delivered commercial value ₹%',
                    v_existing_del_covered, p_payment_amount, v_final_delivered_amount;
            END IF;
            IF v_delivery.invoice_id IS NOT NULL AND (v_existing_inv_covered + p_payment_amount) > v_inv_total_billable + 0.01 THEN
                RAISE EXCEPTION 'Invoice overpayment rejected: invoice payments ₹% + ₹% exceeds invoice payable ₹%',
                    v_existing_inv_covered, p_payment_amount, v_inv_total_billable;
            END IF;

            v_pay_ref := NULLIF(trim(COALESCE(p_reference_number, '')), '');
            v_pay_chk_num := NULLIF(trim(COALESCE(p_cheque_number, '')), '');

            IF v_pay_mode = 'upi' THEN
                IF v_pay_ref IS NULL THEN
                    RAISE EXCEPTION 'UPI reference number / UTR is required for online/UPI payment';
                END IF;
                PERFORM pg_advisory_xact_lock(hashtext('upi:' || upper(v_pay_ref)));
                IF EXISTS (
                    SELECT 1 FROM public.payments
                    WHERE payment_mode = 'upi'
                      AND upper(trim(reference_number)) = upper(v_pay_ref)
                      AND status NOT IN ('reversed', 'bounced', 'cancelled', 'rejected')
                ) THEN
                    RAISE EXCEPTION 'Duplicate UPI reference number %: already recorded in system', v_pay_ref;
                END IF;
                v_pay_status := 'pending';
                v_pay_verif_status := 'pending_verification';
                v_pay_alloc_status := 'pending';
            ELSIF v_pay_mode = 'cheque' THEN
                IF v_pay_chk_num IS NULL THEN
                    RAISE EXCEPTION 'Cheque number is required for cheque payment';
                END IF;
                PERFORM pg_advisory_xact_lock(hashtext('chq:' || v_delivery.party_id::text || ':' || upper(v_pay_chk_num)));
                IF EXISTS (
                    SELECT 1 FROM public.payments
                    WHERE payment_mode = 'cheque'
                      AND party_id = v_delivery.party_id
                      AND upper(trim(cheque_number)) = upper(v_pay_chk_num)
                      AND status IN ('pending', 'cleared')
                ) THEN
                    RAISE EXCEPTION 'Duplicate cheque number % for this party: active cheque already exists', v_pay_chk_num;
                END IF;
                v_pay_status := 'pending';
                v_pay_verif_status := 'not_required';
                v_pay_alloc_status := 'pending';
            ELSE
                v_pay_status := 'collected';
                v_pay_verif_status := 'not_required';
                v_pay_alloc_status := 'active';
            END IF;

            v_real_payment_count := 1;
            v_last_real_mode := v_pay_mode;

            INSERT INTO public.payments (
                delivery_id, party_id, invoice_id, worker_id, received_by_worker_id,
                recorded_by_user_id, recorded_by_role, picklist_id, route_id,
                collected_picklist_id, collected_route_id,
                amount, payment_mode, reference_number, cheque_number, cheque_date, cheque_bank,
                notes, payment_date, status, verification_status, collection_scope, idempotency_key
            ) VALUES (
                p_delivery_id, v_delivery.party_id, v_delivery.invoice_id,
                v_assigned_worker_id, v_received_by_worker_id,
                v_actor_uid, v_actor_role, v_delivery.picklist_id, v_picklist.route_id,
                v_delivery.picklist_id, v_picklist.route_id,
                ROUND(p_payment_amount, 2), v_pay_mode, v_pay_ref, v_pay_chk_num, p_cheque_date, NULLIF(trim(COALESCE(p_cheque_bank, '')), ''),
                p_notes, v_effective_delivery_date, v_pay_status, v_pay_verif_status, 'current_delivery',
                'pmt:' || p_delivery_id::text
            )
            ON CONFLICT (idempotency_key) DO NOTHING
            RETURNING id INTO v_payment_id;

            IF v_payment_id IS NOT NULL THEN
                PERFORM public._allocate_payment_to_invoice(
                    v_payment_id, v_delivery.invoice_id, p_delivery_id, ROUND(p_payment_amount, 2), v_pay_alloc_status
                );

                IF v_pay_mode = 'cash' THEN
                    INSERT INTO public.party_financial_ledger (
                        party_id, invoice_id, delivery_id, payment_id, picklist_id, route_id,
                        entry_type, amount, direction, status, reference_id, notes, created_by, idempotency_key
                    ) VALUES (
                        v_delivery.party_id, v_delivery.invoice_id, p_delivery_id, v_payment_id,
                        v_delivery.picklist_id, v_picklist.route_id,
                        'payment', ROUND(p_payment_amount, 2), 'credit', 'valid',
                        'COLL:' || p_delivery_id::text,
                        'Cash payment collected during delivery',
                        COALESCE(v_actor_uid::text, v_received_by_worker_id::text, v_assigned_worker_id::text, 'system'),
                        'ledg:' || p_delivery_id::text || ':1'
                    ) ON CONFLICT (idempotency_key) DO NOTHING;

                    v_ledger_delta := v_ledger_delta - ROUND(p_payment_amount, 2);
                END IF;
            END IF;
        END IF;
    END IF;

    UPDATE public.deliveries
    SET status = v_final_status,
        delivery_date = COALESCE(delivery_date, v_effective_delivery_date),
        delivered_at = now(),
        delivered_amount = ROUND(v_final_delivered_amount, 2),
        returned_amount = GREATEST(0, total_amount - ROUND(v_final_delivered_amount, 2)),
        is_explicit_credit = v_is_explicit_credit,
        credit_marked_at = CASE WHEN v_is_explicit_credit THEN now() ELSE credit_marked_at END,
        credit_marked_by = CASE WHEN v_is_explicit_credit THEN v_actor_uid ELSE credit_marked_by END,
        payment_mode = CASE
            WHEN v_real_payment_count > 1 OR (v_real_payment_count >= 1 AND v_is_explicit_credit) THEN 'split'
            WHEN v_real_payment_count = 1 THEN v_last_real_mode
            WHEN v_is_explicit_credit THEN 'credit'
            ELSE NULL
        END,
        notes = COALESCE(p_notes, notes),
        updated_at = now()
    WHERE id = p_delivery_id;

    PERFORM public._recompute_financial_aggregates(p_delivery_id, v_delivery.invoice_id, v_delivery.picklist_id);
    v_new_outstanding := public._apply_party_balance_update(v_delivery.party_id, v_ledger_delta);

    SELECT collected_amount INTO v_settled_collected FROM public.deliveries WHERE id = p_delivery_id;

    PERFORM public.log_system_event(
        COALESCE(v_actor_uid::text, v_assigned_worker_id::text, 'unknown'),
        CASE WHEN v_is_admin THEN 'Admin/Master' ELSE 'Worker' END,
        CASE WHEN v_is_admin THEN COALESCE(v_actor_role, 'master') ELSE 'worker' END,
        'delivery',
        'delivery_completed',
        'success',
        'Delivery ' || p_delivery_id || ' completed (' || v_final_status || '), delivered ₹' || v_final_delivered_amount || ', collected ₹' || COALESCE(v_settled_collected, 0) || CASE WHEN v_is_explicit_credit THEN ' [Credit/Udhari]' ELSE '' END,
        'delivery',
        p_delivery_id::text
    );

    RETURN jsonb_build_object(
        'success', true,
        'delivery_id', p_delivery_id,
        'status', v_final_status,
        'delivered_amount', ROUND(v_final_delivered_amount, 2),
        'collected_amount', COALESCE(v_settled_collected, 0),
        'returned_amount', GREATEST(0, v_delivery.total_amount - ROUND(v_final_delivered_amount, 2)),
        'is_explicit_credit', v_is_explicit_credit,
        'unresolved_sku_deferred', v_unresolved_sku_deferred,
        'party_outstanding', v_new_outstanding
    );
END;
$function$;


-- ── 3. Admin Unresolved SKU Summary & Atomic Resolution RPCs ─────────────────

CREATE OR REPLACE FUNCTION public.get_unresolved_skus_summary()
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $function$
DECLARE
    v_items jsonb := '[]'::jsonb;
BEGIN
    IF auth.role() <> 'service_role' THEN
        IF auth.uid() IS NULL OR NOT public.is_current_user_admin_or_master() THEN
            RAISE EXCEPTION 'Unauthorized: Only Admin or Master may view unresolved SKUs.' USING ERRCODE = '42501';
        END IF;
    END IF;

    WITH raw_skus AS (
        SELECT
            upper(trim(u.sku)) AS norm_sku,
            trim(u.sku) AS display_sku,
            u.imported_product_name AS name_hint,
            u.source_type,
            u.source_reference,
            u.first_seen_at,
            u.last_seen_at,
            u.id AS exception_id
        FROM public.unmapped_sku_exceptions u
        WHERE u.status = 'unresolved'
        UNION ALL
        SELECT
            upper(trim(di.sku)) AS norm_sku,
            trim(di.sku) AS display_sku,
            di.product_name AS name_hint,
            'delivery'::text AS source_type,
            d.id::text AS source_reference,
            d.created_at AS first_seen_at,
            d.created_at AS last_seen_at,
            NULL::uuid AS exception_id
        FROM public.delivery_items di
        JOIN public.deliveries d ON d.id = di.delivery_id
        WHERE NULLIF(trim(COALESCE(di.sku, '')), '') IS NOT NULL
          AND (di.product_id IS NULL OR upper(trim(di.sku)) LIKE 'SAP-UNMAPPED-%')
        UNION ALL
        SELECT
            upper(trim(pi.sku)) AS norm_sku,
            trim(pi.sku) AS display_sku,
            pi.product_name AS name_hint,
            'picklist'::text AS source_type,
            pl.picklist_number AS source_reference,
            pl.created_at AS first_seen_at,
            pl.created_at AS last_seen_at,
            NULL::uuid AS exception_id
        FROM public.picklist_items pi
        JOIN public.picklists pl ON pl.id = pi.picklist_id
        WHERE NULLIF(trim(COALESCE(pi.sku, '')), '') IS NOT NULL
          AND (pi.product_id IS NULL OR upper(trim(pi.sku)) LIKE 'SAP-UNMAPPED-%')
        UNION ALL
        SELECT
            upper(trim(ii.sku)) AS norm_sku,
            trim(ii.sku) AS display_sku,
            ii.product_name AS name_hint,
            'bill'::text AS source_type,
            inv.invoice_number AS source_reference,
            inv.created_at AS first_seen_at,
            inv.created_at AS last_seen_at,
            NULL::uuid AS exception_id
        FROM public.invoice_items ii
        JOIN public.invoices inv ON inv.id = ii.invoice_id
        WHERE NULLIF(trim(COALESCE(ii.sku, '')), '') IS NOT NULL
          AND (ii.product_id IS NULL OR upper(trim(ii.sku)) LIKE 'SAP-UNMAPPED-%')
    ),
    grouped AS (
        SELECT
            norm_sku,
            MIN(display_sku) AS sku,
            COALESCE(MAX(NULLIF(trim(name_hint), '')), MIN(display_sku)) AS imported_product_name,
            MIN(source_type) AS source_type,
            MAX(source_reference) AS source_reference,
            MIN(first_seen_at) AS first_seen_at,
            MAX(last_seen_at) AS last_seen_at
        FROM raw_skus
        WHERE norm_sku <> ''
          AND NOT EXISTS (
              SELECT 1 FROM public.unmapped_sku_exceptions ue
              WHERE upper(trim(ue.sku)) = raw_skus.norm_sku
                AND ue.status = 'resolved'
                AND NOT EXISTS (
                    SELECT 1 FROM public.delivery_items di2
                    WHERE upper(trim(di2.sku)) = raw_skus.norm_sku AND di2.product_id IS NULL
                )
          )
        GROUP BY norm_sku
    )
    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'sku', g.sku,
            'imported_product_name', g.imported_product_name,
            'source_type', g.source_type,
            'source_reference', g.source_reference,
            'first_seen_at', g.first_seen_at,
            'last_seen_at', g.last_seen_at,
            'affected_delivery_items', (
                SELECT COUNT(*) FROM public.delivery_items di
                WHERE upper(trim(di.sku)) = g.norm_sku AND (di.product_id IS NULL OR upper(trim(di.sku)) LIKE 'SAP-UNMAPPED-%')
            ),
            'affected_invoices', COALESCE((
                SELECT jsonb_agg(DISTINCT jsonb_build_object('invoice_id', inv.id, 'invoice_number', inv.invoice_number))
                FROM public.invoices inv
                WHERE inv.id IN (
                    SELECT ii.invoice_id FROM public.invoice_items ii
                    WHERE upper(trim(ii.sku)) = g.norm_sku AND (ii.product_id IS NULL OR upper(trim(ii.sku)) LIKE 'SAP-UNMAPPED-%')
                    UNION
                    SELECT d.invoice_id FROM public.deliveries d
                    JOIN public.delivery_items di ON di.delivery_id = d.id
                    WHERE d.invoice_id IS NOT NULL AND upper(trim(di.sku)) = g.norm_sku AND (di.product_id IS NULL OR upper(trim(di.sku)) LIKE 'SAP-UNMAPPED-%')
                )
            ), '[]'::jsonb),
            'affected_deliveries', COALESCE((
                SELECT jsonb_agg(DISTINCT jsonb_build_object('delivery_id', d.id, 'status', d.status))
                FROM public.deliveries d
                JOIN public.delivery_items di ON di.delivery_id = d.id
                WHERE upper(trim(di.sku)) = g.norm_sku AND (di.product_id IS NULL OR upper(trim(di.sku)) LIKE 'SAP-UNMAPPED-%')
            ), '[]'::jsonb),
            'affected_routes', COALESCE((
                SELECT jsonb_agg(DISTINCT jsonb_build_object(
                    'route_id', r.id,
                    'route_name', r.name,
                    'route_code', r.code,
                    'picklist_number', pl.picklist_number
                ))
                FROM public.picklists pl
                JOIN public.routes r ON r.id = pl.route_id
                WHERE pl.id IN (
                    SELECT d.picklist_id FROM public.deliveries d
                    JOIN public.delivery_items di ON di.delivery_id = d.id
                    WHERE d.picklist_id IS NOT NULL AND upper(trim(di.sku)) = g.norm_sku AND (di.product_id IS NULL OR upper(trim(di.sku)) LIKE 'SAP-UNMAPPED-%')
                    UNION
                    SELECT pi.picklist_id FROM public.picklist_items pi
                    WHERE upper(trim(pi.sku)) = g.norm_sku AND (pi.product_id IS NULL OR upper(trim(pi.sku)) LIKE 'SAP-UNMAPPED-%')
                )
            ), '[]'::jsonb)
        )
        ORDER BY g.last_seen_at DESC NULLS LAST, g.sku ASC
    ), '[]'::jsonb)
    INTO v_items
    FROM grouped g;

    RETURN jsonb_build_object(
        'success', true,
        'unresolved_count', jsonb_array_length(v_items),
        'items', v_items
    );
END;
$function$;

REVOKE EXECUTE ON FUNCTION public.get_unresolved_skus_summary() FROM anon, PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_unresolved_skus_summary() TO authenticated, service_role;


CREATE OR REPLACE FUNCTION public.resolve_unresolved_sku_admin(
    p_source_sku TEXT,
    p_target_product_id UUID DEFAULT NULL,
    p_new_product JSONB DEFAULT NULL,
    p_notes TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $function$
DECLARE
    v_actor text;
    v_source_norm text;
    v_prod record;
    v_new_sku text;
    v_new_name text;
    v_new_uom text;
    v_new_rate numeric(10, 2);
    v_new_mrp numeric(10, 2);
    v_created_new boolean := false;
    v_del_updated integer := 0;
    v_pl_updated integer := 0;
    v_inv_updated integer := 0;
    v_pur_updated integer := 0;
BEGIN
    IF auth.role() = 'service_role' THEN
        v_actor := 'service_role';
    ELSIF auth.uid() IS NULL OR NOT public.is_current_user_admin_or_master() THEN
        RAISE EXCEPTION 'Unauthorized: Only Admin or Master may resolve unresolved SKUs.' USING ERRCODE = '42501';
    ELSE
        v_actor := COALESCE(auth.uid()::text, 'admin');
    END IF;

    v_source_norm := upper(trim(COALESCE(p_source_sku, '')));
    IF v_source_norm = '' THEN
        RAISE EXCEPTION 'Source SKU is required.';
    END IF;

    IF p_target_product_id IS NOT NULL THEN
        SELECT * INTO v_prod FROM public.products WHERE id = p_target_product_id FOR UPDATE;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'Target product % not found.', p_target_product_id;
        END IF;
    ELSIF p_new_product IS NOT NULL THEN
        v_new_sku := trim(COALESCE(p_new_product->>'sku', ''));
        v_new_name := trim(COALESCE(p_new_product->>'name', ''));
        v_new_uom := COALESCE(NULLIF(trim(COALESCE(p_new_product->>'uom', '')), ''), 'DOZ');
        v_new_rate := COALESCE((p_new_product->>'rate')::numeric, 0);
        v_new_mrp := COALESCE((p_new_product->>'mrp')::numeric, 0);

        IF v_new_sku = '' OR upper(v_new_sku) LIKE 'SAP-UNMAPPED-%' OR upper(v_new_sku) = 'UNMAPPED-SKU' THEN
            RAISE EXCEPTION 'A valid canonical product SKU is required (cannot save placeholder SAP-UNMAPPED SKU).';
        END IF;
        IF v_new_name = '' THEN
            RAISE EXCEPTION 'Product name is required when creating a new verified product.';
        END IF;

        SELECT * INTO v_prod
        FROM public.products
        WHERE upper(trim(sku)) = upper(v_new_sku)
        FOR UPDATE
        LIMIT 1;

        IF NOT FOUND THEN
            INSERT INTO public.products (
                sku, name, uom, unit, rate, mrp, category, brand, status, source, is_sap_master
            ) VALUES (
                v_new_sku,
                v_new_name,
                v_new_uom,
                v_new_uom,
                v_new_rate,
                v_new_mrp,
                NULLIF(trim(COALESCE(p_new_product->>'category', '')), ''),
                NULLIF(trim(COALESCE(p_new_product->>'brand', '')), ''),
                'active',
                'admin_resolved',
                true
            ) RETURNING * INTO v_prod;
            v_created_new := true;
        END IF;
    ELSE
        RAISE EXCEPTION 'Provide either p_target_product_id or p_new_product details.';
    END IF;

    -- Atomic linking of eligible unmapped line items (does NOT fabricate inventory movements!)
    UPDATE public.delivery_items
    SET product_id = v_prod.id,
        sku = v_prod.sku,
        updated_at = now()
    WHERE upper(trim(sku)) = v_source_norm
      AND (product_id IS NULL OR upper(trim(sku)) LIKE 'SAP-UNMAPPED-%' OR product_id <> v_prod.id);
    GET DIAGNOSTICS v_del_updated = ROW_COUNT;

    UPDATE public.picklist_items
    SET product_id = v_prod.id,
        sku = v_prod.sku
    WHERE upper(trim(sku)) = v_source_norm
      AND (product_id IS NULL OR upper(trim(sku)) LIKE 'SAP-UNMAPPED-%' OR product_id <> v_prod.id);
    GET DIAGNOSTICS v_pl_updated = ROW_COUNT;

    UPDATE public.invoice_items
    SET product_id = v_prod.id,
        sku = v_prod.sku
    WHERE upper(trim(sku)) = v_source_norm
      AND (product_id IS NULL OR upper(trim(sku)) LIKE 'SAP-UNMAPPED-%' OR product_id <> v_prod.id);
    GET DIAGNOSTICS v_inv_updated = ROW_COUNT;

    UPDATE public.sap_purchase_import_items
    SET product_id = v_prod.id,
        sku = v_prod.sku
    WHERE upper(trim(sku)) = v_source_norm
      AND (product_id IS NULL OR upper(trim(sku)) LIKE 'SAP-UNMAPPED-%' OR product_id <> v_prod.id);
    GET DIAGNOSTICS v_pur_updated = ROW_COUNT;

    INSERT INTO public.unmapped_sku_exceptions (
        sku, imported_product_name, source_type, status, notes
    ) VALUES (
        trim(p_source_sku), v_prod.name, 'other', 'resolved',
        COALESCE(NULLIF(trim(p_notes), ''), 'Resolved to SKU ' || v_prod.sku || ' (' || v_prod.name || ') by ' || v_actor)
    )
    ON CONFLICT (sku) DO UPDATE
        SET status = 'resolved',
            notes = COALESCE(NULLIF(trim(p_notes), ''), 'Resolved to SKU ' || v_prod.sku || ' (' || v_prod.name || ') by ' || v_actor),
            updated_at = now();

    PERFORM public.log_system_event(
        v_actor,
        'Admin/Master',
        'master',
        'product_master',
        'resolve_unresolved_sku',
        'success',
        'Resolved SKU "' || trim(p_source_sku) || '" -> product ' || v_prod.sku || ' (' || v_prod.name
            || '). Updated delivery_items=' || v_del_updated || ', picklist_items=' || v_pl_updated
            || ', invoice_items=' || v_inv_updated || ', purchase_items=' || v_pur_updated,
        'products',
        v_prod.id::text
    );

    RETURN jsonb_build_object(
        'success', true,
        'source_sku', trim(p_source_sku),
        'target_product_id', v_prod.id,
        'target_sku', v_prod.sku,
        'target_name', v_prod.name,
        'created_new_product', v_created_new,
        'updated_counts', jsonb_build_object(
            'delivery_items', v_del_updated,
            'picklist_items', v_pl_updated,
            'invoice_items', v_inv_updated,
            'purchase_items', v_pur_updated
        )
    );
END;
$function$;

REVOKE EXECUTE ON FUNCTION public.resolve_unresolved_sku_admin(TEXT, UUID, JSONB, TEXT) FROM anon, PUBLIC;
GRANT EXECUTE ON FUNCTION public.resolve_unresolved_sku_admin(TEXT, UUID, JSONB, TEXT) TO authenticated, service_role;


-- ── 4. Admin Delivery & Route Editor Authoritative RPCs ──────────────────────

CREATE OR REPLACE FUNCTION public.assign_delivery_worker_admin(
    p_delivery_id UUID,
    p_worker_id UUID DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $function$
DECLARE
    v_actor text;
    v_del record;
BEGIN
    IF auth.role() = 'service_role' THEN
        v_actor := 'service_role';
    ELSIF auth.uid() IS NULL OR NOT public.is_current_user_admin_or_master() THEN
        RAISE EXCEPTION 'Unauthorized: Only Admin or Master may reassign delivery workers.' USING ERRCODE = '42501';
    ELSE
        v_actor := COALESCE(auth.uid()::text, 'admin');
    END IF;

    IF p_worker_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.workers WHERE id = p_worker_id) THEN
        RAISE EXCEPTION 'Worker % not found.', p_worker_id;
    END IF;

    SELECT * INTO v_del FROM public.deliveries WHERE id = p_delivery_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Delivery % not found.', p_delivery_id;
    END IF;

    IF v_del.status NOT IN ('pending', 'out_for_delivery') THEN
        RAISE EXCEPTION 'Cannot reassign worker on completed/finalized delivery (status: %).', v_del.status;
    END IF;

    UPDATE public.deliveries
    SET worker_id = p_worker_id,
        updated_at = now()
    WHERE id = p_delivery_id;

    PERFORM public.log_system_event(
        v_actor, 'Admin/Master', 'master', 'delivery', 'assign_worker', 'success',
        'Assigned worker ' || COALESCE(p_worker_id::text, 'UNASSIGNED') || ' to delivery ' || p_delivery_id,
        'delivery', p_delivery_id::text
    );

    RETURN jsonb_build_object('success', true, 'delivery_id', p_delivery_id, 'worker_id', p_worker_id);
END;
$function$;

REVOKE EXECUTE ON FUNCTION public.assign_delivery_worker_admin(UUID, UUID) FROM anon, PUBLIC;
GRANT EXECUTE ON FUNCTION public.assign_delivery_worker_admin(UUID, UUID) TO authenticated, service_role;


CREATE OR REPLACE FUNCTION public.admin_add_party_to_route(
    p_picklist_id UUID,
    p_party_id UUID
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $function$
DECLARE
    v_actor text;
    v_pl record;
    v_pt record;
    v_del_id uuid;
    v_seq integer;
BEGIN
    IF auth.role() = 'service_role' THEN
        v_actor := 'service_role';
    ELSIF auth.uid() IS NULL OR NOT public.is_current_user_admin_or_master() THEN
        RAISE EXCEPTION 'Unauthorized: Only Admin or Master may modify route parties.' USING ERRCODE = '42501';
    ELSE
        v_actor := COALESCE(auth.uid()::text, 'admin');
    END IF;

    SELECT * INTO v_pt FROM public.parties WHERE id = p_party_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Party % not found.', p_party_id; END IF;

    SELECT * INTO v_pl FROM public.picklists WHERE id = p_picklist_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Picklist % not found.', p_picklist_id; END IF;

    IF v_pl.status = 'completed' OR COALESCE(v_pl.financial_reconciliation_status, 'pending') IN ('reconciled', 'closed') THEN
        RAISE EXCEPTION 'Cannot add party to completed/reconciled route picklist %.', v_pl.picklist_number;
    END IF;

    IF EXISTS (SELECT 1 FROM public.deliveries WHERE picklist_id = p_picklist_id AND party_id = p_party_id) THEN
        RAISE EXCEPTION 'Party % is already in picklist %.', v_pt.name, v_pl.picklist_number;
    END IF;

    SELECT COALESCE(MAX(sequence_order), 0) + 1 INTO v_seq FROM public.picklist_parties WHERE picklist_id = p_picklist_id;

    INSERT INTO public.picklist_parties (picklist_id, party_id, sequence_order)
    VALUES (p_picklist_id, p_party_id, v_seq)
    ON CONFLICT (picklist_id, party_id) DO NOTHING;

    INSERT INTO public.deliveries (
        picklist_id, party_id, worker_id, status, sequence_order, delivery_date, total_amount, delivered_amount, collected_amount
    ) VALUES (
        p_picklist_id, p_party_id, v_pl.worker_id,
        CASE WHEN v_pl.status = 'in_progress' THEN 'out_for_delivery' ELSE 'pending' END,
        v_seq, COALESCE(v_pl.date, CURRENT_DATE), 0, 0, 0
    ) RETURNING id INTO v_del_id;

    IF v_pt.route_id IS NULL THEN
        UPDATE public.parties SET route_id = v_pl.route_id, updated_at = now() WHERE id = p_party_id;
    END IF;

    PERFORM public._recompute_financial_aggregates(v_del_id, NULL, p_picklist_id);

    PERFORM public.log_system_event(
        v_actor, 'Admin/Master', 'master', 'routes', 'admin_add_party_to_route', 'success',
        'Added party ' || v_pt.name || ' to picklist ' || v_pl.picklist_number,
        'delivery', v_del_id::text
    );

    RETURN jsonb_build_object('success', true, 'delivery_id', v_del_id, 'picklist_id', p_picklist_id, 'party_id', p_party_id);
END;
$function$;

REVOKE EXECUTE ON FUNCTION public.admin_add_party_to_route(UUID, UUID) FROM anon, PUBLIC;
GRANT EXECUTE ON FUNCTION public.admin_add_party_to_route(UUID, UUID) TO authenticated, service_role;


CREATE OR REPLACE FUNCTION public.admin_remove_delivery_from_route(
    p_delivery_id UUID,
    p_reason TEXT DEFAULT 'Removed by admin'
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $function$
DECLARE
    v_actor text;
    v_pre_del record;
    v_pl record;
    v_del record;
BEGIN
    IF auth.role() = 'service_role' THEN
        v_actor := 'service_role';
    ELSIF auth.uid() IS NULL OR NOT public.is_current_user_admin_or_master() THEN
        RAISE EXCEPTION 'Unauthorized: Only Admin or Master may remove deliveries.' USING ERRCODE = '42501';
    ELSE
        v_actor := COALESCE(auth.uid()::text, 'admin');
    END IF;

    SELECT id, party_id, picklist_id, invoice_id INTO v_pre_del FROM public.deliveries WHERE id = p_delivery_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'Delivery % not found.', p_delivery_id; END IF;

    PERFORM 1 FROM public.parties WHERE id = v_pre_del.party_id FOR UPDATE;
    IF v_pre_del.picklist_id IS NOT NULL THEN
        SELECT * INTO v_pl FROM public.picklists WHERE id = v_pre_del.picklist_id FOR UPDATE;
        IF v_pl.status = 'completed' OR COALESCE(v_pl.financial_reconciliation_status, 'pending') IN ('reconciled', 'closed') THEN
            RAISE EXCEPTION 'Cannot remove delivery from completed/reconciled picklist.';
        END IF;
    END IF;
    SELECT * INTO v_del FROM public.deliveries WHERE id = p_delivery_id FOR UPDATE;

    IF v_del.status NOT IN ('pending', 'out_for_delivery') THEN
        RAISE EXCEPTION 'Cannot remove already finalized delivery (status: %).', v_del.status;
    END IF;
    IF EXISTS (SELECT 1 FROM public.payments WHERE delivery_id = p_delivery_id) THEN
        RAISE EXCEPTION 'Cannot remove delivery with linked payments.';
    END IF;
    IF EXISTS (SELECT 1 FROM public.party_financial_ledger WHERE delivery_id = p_delivery_id) THEN
        RAISE EXCEPTION 'Cannot remove delivery with financial ledger entries.';
    END IF;
    IF EXISTS (SELECT 1 FROM public.inventory_movements WHERE delivery_id = p_delivery_id) THEN
        RAISE EXCEPTION 'Cannot remove delivery with inventory movements.';
    END IF;

    DELETE FROM public.delivery_items WHERE delivery_id = p_delivery_id;
    DELETE FROM public.deliveries WHERE id = p_delivery_id;

    IF v_del.picklist_id IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM public.deliveries WHERE picklist_id = v_del.picklist_id AND party_id = v_del.party_id
    ) THEN
        DELETE FROM public.picklist_parties WHERE picklist_id = v_del.picklist_id AND party_id = v_del.party_id;
    END IF;

    IF v_del.picklist_id IS NOT NULL THEN
        UPDATE public.picklists pl
        SET total_amount = COALESCE((SELECT SUM(total_amount) FROM public.deliveries d WHERE d.picklist_id = pl.id), 0),
            updated_at = now()
        WHERE pl.id = v_del.picklist_id;
        PERFORM public._recompute_financial_aggregates(NULL, v_del.invoice_id, v_del.picklist_id);
    END IF;

    PERFORM public.log_system_event(
        v_actor, 'Admin/Master', 'master', 'routes', 'admin_remove_delivery', 'warning',
        'Removed unfinalized delivery ' || p_delivery_id || '. Reason: ' || COALESCE(p_reason, 'Admin cleanup'),
        'delivery', p_delivery_id::text
    );

    RETURN jsonb_build_object('success', true, 'delivery_id', p_delivery_id);
END;
$function$;

REVOKE EXECUTE ON FUNCTION public.admin_remove_delivery_from_route(UUID, TEXT) FROM anon, PUBLIC;
GRANT EXECUTE ON FUNCTION public.admin_remove_delivery_from_route(UUID, TEXT) TO authenticated, service_role;


CREATE OR REPLACE FUNCTION public.admin_mutate_pending_delivery_item(
    p_delivery_id UUID,
    p_action TEXT,
    p_delivery_item_id UUID DEFAULT NULL,
    p_product_id UUID DEFAULT NULL,
    p_qty NUMERIC DEFAULT 1
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $function$
DECLARE
    v_actor text;
    v_pre_del record;
    v_pl record;
    v_del record;
    v_prod record;
    v_item record;
    v_new_total numeric(12, 2);
BEGIN
    IF auth.role() = 'service_role' THEN
        v_actor := 'service_role';
    ELSIF auth.uid() IS NULL OR NOT public.is_current_user_admin_or_master() THEN
        RAISE EXCEPTION 'Unauthorized: Only Admin or Master may edit delivery items.' USING ERRCODE = '42501';
    ELSE
        v_actor := COALESCE(auth.uid()::text, 'admin');
    END IF;

    IF p_action NOT IN ('add', 'update_qty', 'delete') THEN
        RAISE EXCEPTION 'Invalid action: %', p_action;
    END IF;

    SELECT id, party_id, picklist_id, invoice_id INTO v_pre_del FROM public.deliveries WHERE id = p_delivery_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'Delivery % not found.', p_delivery_id; END IF;

    PERFORM 1 FROM public.parties WHERE id = v_pre_del.party_id FOR UPDATE;
    IF v_pre_del.picklist_id IS NOT NULL THEN
        SELECT * INTO v_pl FROM public.picklists WHERE id = v_pre_del.picklist_id FOR UPDATE;
        IF v_pl.status = 'completed' OR COALESCE(v_pl.financial_reconciliation_status, 'pending') IN ('reconciled', 'closed') THEN
            RAISE EXCEPTION 'Cannot edit delivery items on closed/reconciled picklist.';
        END IF;
    END IF;
    IF v_pre_del.invoice_id IS NOT NULL THEN
        PERFORM 1 FROM public.invoices WHERE id = v_pre_del.invoice_id FOR UPDATE;
    END IF;
    SELECT * INTO v_del FROM public.deliveries WHERE id = p_delivery_id FOR UPDATE;

    IF v_del.status NOT IN ('pending', 'out_for_delivery') THEN
        RAISE EXCEPTION 'Cannot edit items on already finalized delivery (status: %).', v_del.status;
    END IF;

    PERFORM 1 FROM public.delivery_items WHERE delivery_id = p_delivery_id FOR UPDATE;

    IF p_action = 'add' THEN
        IF p_product_id IS NULL OR COALESCE(p_qty, 0) <= 0 THEN
            RAISE EXCEPTION 'Product ID and positive quantity are required.';
        END IF;
        SELECT * INTO v_prod FROM public.products WHERE id = p_product_id;
        IF NOT FOUND THEN RAISE EXCEPTION 'Product % not found.', p_product_id; END IF;

        INSERT INTO public.delivery_items (
            delivery_id, product_id, sku, product_name, ordered_qty, delivered_qty, free_quantity, rate, amount
        ) VALUES (
            p_delivery_id, v_prod.id, v_prod.sku, v_prod.name, p_qty, 0, 0, COALESCE(v_prod.rate, 0), ROUND(p_qty * COALESCE(v_prod.rate, 0), 2)
        );
    ELSIF p_action = 'update_qty' THEN
        IF p_delivery_item_id IS NULL OR COALESCE(p_qty, 0) <= 0 THEN
            RAISE EXCEPTION 'Item ID and positive quantity are required.';
        END IF;
        SELECT * INTO v_item FROM public.delivery_items WHERE id = p_delivery_item_id AND delivery_id = p_delivery_id;
        IF NOT FOUND THEN RAISE EXCEPTION 'Delivery item % not found.', p_delivery_item_id; END IF;

        UPDATE public.delivery_items
        SET ordered_qty = p_qty,
            amount = ROUND(p_qty * COALESCE(v_item.rate, 0), 2),
            updated_at = now()
        WHERE id = p_delivery_item_id;
    ELSIF p_action = 'delete' THEN
        IF p_delivery_item_id IS NULL THEN RAISE EXCEPTION 'Item ID is required.'; END IF;
        DELETE FROM public.delivery_items WHERE id = p_delivery_item_id AND delivery_id = p_delivery_id;
    END IF;

    SELECT COALESCE(SUM(amount), 0) INTO v_new_total FROM public.delivery_items WHERE delivery_id = p_delivery_id;

    UPDATE public.deliveries
    SET total_amount = v_new_total,
        updated_at = now()
    WHERE id = p_delivery_id;

    IF v_del.invoice_id IS NOT NULL THEN
        UPDATE public.invoices
        SET total_amount = v_new_total,
            net_amount = v_new_total,
            updated_at = now()
        WHERE id = v_del.invoice_id;
    END IF;

    IF v_del.picklist_id IS NOT NULL THEN
        UPDATE public.picklists pl
        SET total_amount = COALESCE((SELECT SUM(total_amount) FROM public.deliveries d WHERE d.picklist_id = pl.id), 0),
            updated_at = now()
        WHERE pl.id = v_del.picklist_id;
    END IF;

    PERFORM public.log_system_event(
        v_actor, 'Admin/Master', 'master', 'routes', 'admin_mutate_delivery_item_' || p_action, 'success',
        'Updated delivery ' || p_delivery_id || ' items cleanly; new delivery total_amount = ₹' || v_new_total,
        'delivery', p_delivery_id::text
    );

    RETURN jsonb_build_object('success', true, 'delivery_id', p_delivery_id, 'new_total_amount', v_new_total);
END;
$function$;

REVOKE EXECUTE ON FUNCTION public.admin_mutate_pending_delivery_item(UUID, TEXT, UUID, UUID, NUMERIC) FROM anon, PUBLIC;
GRANT EXECUTE ON FUNCTION public.admin_mutate_pending_delivery_item(UUID, TEXT, UUID, UUID, NUMERIC) TO authenticated, service_role;


-- ── 5. Authoritative Worker Route History RPC (Consistent with 051/Master) ───

CREATE OR REPLACE FUNCTION public.get_worker_route_history(
    p_worker_id UUID DEFAULT NULL,
    p_limit INTEGER DEFAULT 50
)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $function$
DECLARE
    v_target_worker_id uuid;
    v_current_worker uuid;
    v_rows jsonb := '[]'::jsonb;
BEGIN
    IF auth.role() = 'service_role' OR public.is_current_user_admin_or_master() THEN
        v_target_worker_id := p_worker_id;
    ELSIF public.is_current_user_worker() THEN
        v_current_worker := public.get_current_worker_id();
        IF p_worker_id IS NOT NULL AND p_worker_id IS DISTINCT FROM v_current_worker THEN
            RAISE EXCEPTION 'Unauthorized: Workers may only view their own route history.' USING ERRCODE = '42501';
        END IF;
        v_target_worker_id := v_current_worker;
    ELSE
        RAISE EXCEPTION 'Unauthorized' USING ERRCODE = '42501';
    END IF;

    WITH target_pl AS (
        SELECT p.*
        FROM public.picklists p
        WHERE (v_target_worker_id IS NULL OR p.worker_id = v_target_worker_id)
          AND (p.status IN ('completed', 'pending_reconciliation', 'in_progress') OR p.financial_reconciliation_status IN ('reconciled', 'discrepancy', 'closed'))
        ORDER BY p.date DESC, p.created_at DESC
        LIMIT GREATEST(1, LEAST(COALESCE(p_limit, 50), 200))
    ),
    del_cov AS (
        SELECT
            d.id AS delivery_id,
            COALESCE((
                SELECT SUM(x.amt) FROM (
                    SELECT ipa.allocated_amount AS amt
                    FROM public.invoice_payment_allocations ipa
                    WHERE ipa.delivery_id = d.id AND ipa.allocation_status IN ('active', 'pending')
                    UNION ALL
                    SELECT pay.amount AS amt
                    FROM public.payments pay
                    WHERE pay.delivery_id = d.id
                      AND (public._is_payment_realized(pay.payment_mode, pay.status, pay.verification_status)
                           OR public._is_payment_pending_settlement(pay.payment_mode, pay.status, pay.verification_status))
                      AND NOT EXISTS (SELECT 1 FROM public.invoice_payment_allocations ipa2 WHERE ipa2.payment_id = pay.id)
                ) x
            ), 0) AS covered_amt
        FROM public.deliveries d
        WHERE d.picklist_id IN (SELECT id FROM target_pl)
    ),
    del_agg AS (
        SELECT
            d.picklist_id,
            COALESCE(SUM(CASE WHEN d.status IN ('delivered', 'partial') THEN COALESCE(d.delivered_amount, 0) ELSE 0 END), 0) AS delivered_sales,
            COALESCE(SUM(CASE
                WHEN d.status IN ('delivered', 'partial') AND (COALESCE(d.is_explicit_credit, false) OR COALESCE(d.payment_mode, '') = 'credit')
                THEN GREATEST(0, COALESCE(d.delivered_amount, 0) - COALESCE(dc.covered_amt, 0))
                ELSE 0
            END), 0) AS explicit_credit,
            COALESCE(SUM(CASE
                WHEN d.status IN ('delivered', 'partial') AND NOT (COALESCE(d.is_explicit_credit, false) OR COALESCE(d.payment_mode, '') = 'credit')
                THEN GREATEST(0, COALESCE(d.delivered_amount, 0) - COALESCE(dc.covered_amt, 0))
                ELSE 0
            END), 0) AS unclassified_pending,
            COALESCE(SUM(CASE
                WHEN d.status IN ('delivered', 'partial')
                THEN GREATEST(0, COALESCE(d.delivered_amount, 0) - COALESCE(dc.covered_amt, 0))
                ELSE 0
            END), 0) AS total_unpaid
        FROM public.deliveries d
        LEFT JOIN del_cov dc ON dc.delivery_id = d.id
        WHERE d.picklist_id IN (SELECT id FROM target_pl)
        GROUP BY d.picklist_id
    ),
    party_agg AS (
        SELECT
            pl.id AS picklist_id,
            (SELECT COUNT(DISTINCT u.party_id) FROM (
                SELECT pp.party_id FROM public.picklist_parties pp WHERE pp.picklist_id = pl.id
                UNION
                SELECT d.party_id FROM public.deliveries d WHERE d.picklist_id = pl.id
            ) u) AS total_parties,
            (SELECT COUNT(*) FROM (
                SELECT d.party_id FROM public.deliveries d WHERE d.picklist_id = pl.id
                GROUP BY d.party_id HAVING BOOL_AND(d.status IN ('delivered', 'partial', 'refused', 'failed', 'cancelled'))
            ) cp) AS completed_parties
        FROM target_pl pl
    ),
    pay_agg AS (
        SELECT
            COALESCE(pay.collected_picklist_id, pay.picklist_id) AS pl_id,
            COALESCE(SUM(CASE WHEN pay.payment_mode = 'cash' AND pay.status IN ('collected', 'cleared') THEN pay.amount ELSE 0 END), 0) AS cash_collected,
            COALESCE(SUM(CASE WHEN pay.payment_mode = 'cash' AND pay.status IN ('collected', 'cleared')
                              AND (pay.received_by_worker_id IS NOT NULL OR (pay.received_by_worker_id IS NULL AND pay.recorded_by_user_id IS NULL)) THEN pay.amount ELSE 0 END), 0) AS worker_held_cash,
            COALESCE(SUM(CASE WHEN pay.payment_mode = 'upi' AND pay.status NOT IN ('reversed', 'bounced', 'cancelled', 'rejected')
                              AND COALESCE(pay.verification_status, 'not_required') <> 'rejected' THEN pay.amount ELSE 0 END), 0) AS online_payments_recorded,
            COALESCE(SUM(CASE WHEN pay.payment_mode = 'upi' AND (pay.status = 'pending' OR pay.verification_status = 'pending_verification')
                              AND pay.status NOT IN ('reversed', 'bounced', 'cancelled', 'rejected') THEN pay.amount ELSE 0 END), 0) AS upi_pending_verification,
            COALESCE(SUM(CASE WHEN pay.payment_mode = 'upi' AND pay.status IN ('cleared', 'collected') AND pay.verification_status = 'verified' THEN pay.amount ELSE 0 END), 0) AS verified_online_payments,
            COALESCE(SUM(CASE WHEN pay.payment_mode = 'cheque' AND pay.status NOT IN ('reversed', 'bounced', 'cancelled', 'rejected') THEN pay.amount ELSE 0 END), 0) AS cheques_received,
            COALESCE(SUM(CASE WHEN pay.payment_mode = 'cheque' AND pay.status = 'cleared' THEN pay.amount ELSE 0 END), 0) AS cheque_cleared,
            COALESCE(SUM(CASE WHEN pay.payment_mode = 'cheque' AND pay.status = 'pending' THEN pay.amount ELSE 0 END), 0) AS cheque_pending,
            COALESCE(SUM(CASE WHEN public._is_payment_realized(pay.payment_mode, pay.status, pay.verification_status) THEN pay.amount ELSE 0 END), 0) AS total_collected,
            COALESCE(SUM(CASE WHEN pay.collection_scope = 'prior_outstanding' AND public._is_payment_realized(pay.payment_mode, pay.status, pay.verification_status) THEN pay.amount ELSE 0 END), 0) AS prior_outstanding_recoveries
        FROM public.payments pay
        WHERE COALESCE(pay.collected_picklist_id, pay.picklist_id) IN (SELECT id FROM target_pl)
        GROUP BY COALESCE(pay.collected_picklist_id, pay.picklist_id)
    ),
    exp_agg AS (
        SELECT
            e.picklist_id,
            COALESCE(SUM(CASE WHEN e.status = 'approved' THEN e.amount ELSE 0 END), 0) AS approved_expenses,
            COALESCE(SUM(CASE WHEN e.status = 'approved' AND e.payment_method = 'cash' THEN e.amount ELSE 0 END), 0) AS cash_expenses
        FROM public.expenses e
        WHERE e.picklist_id IN (SELECT id FROM target_pl)
        GROUP BY e.picklist_id
    )
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'picklist_id', pl.id,
        'picklist_number', pl.picklist_number,
        'date', pl.date,
        'route_id', pl.route_id,
        'route_name', r.name,
        'route_code', r.code,
        'status', pl.status,
        'financial_reconciliation_status', pl.financial_reconciliation_status,
        'total_parties', COALESCE(pta.total_parties, 0),
        'completed_parties', COALESCE(pta.completed_parties, 0),
        'planned_invoice_value', COALESCE(pl.total_amount, 0),
        'sales', COALESCE(da.delivered_sales, 0),
        'delivered_revenue', COALESCE(da.delivered_sales, 0),
        'total_collected', COALESCE(pa.total_collected, 0),
        'cash_collected', COALESCE(pa.cash_collected, 0),
        'worker_held_cash', COALESCE(pa.worker_held_cash, 0),
        'online_payments_recorded', COALESCE(pa.online_payments_recorded, 0),
        'upi_pending_verification', COALESCE(pa.upi_pending_verification, 0),
        'verified_online_payments', COALESCE(pa.verified_online_payments, 0),
        'cheques_received', COALESCE(pa.cheques_received, 0),
        'cheque_cleared', COALESCE(pa.cheque_cleared, 0),
        'cheque_pending', COALESCE(pa.cheque_pending, 0),
        'explicit_credit', COALESCE(da.explicit_credit, 0),
        'unclassified_pending_payments', COALESCE(da.unclassified_pending, 0),
        'credit_sales', COALESCE(da.total_unpaid, 0),
        'prior_outstanding_recoveries', COALESCE(pa.prior_outstanding_recoveries, 0),
        'approved_expenses', COALESCE(ea.approved_expenses, 0),
        'cash_expenses', COALESCE(ea.cash_expenses, 0),
        'expected_cash', (COALESCE(pa.worker_held_cash, 0) - COALESCE(ea.cash_expenses, 0)),
        'actual_cash_returned', COALESCE(pl.net_cash_deposit, 0),
        'cash_discrepancy', COALESCE(pl.cash_discrepancy, 0),
        'started_at', pl.started_at,
        'completed_at', pl.completed_at
    ) ORDER BY pl.date DESC, pl.created_at DESC), '[]'::jsonb)
    INTO v_rows
    FROM target_pl pl
    LEFT JOIN public.routes r ON r.id = pl.route_id
    LEFT JOIN del_agg da ON da.picklist_id = pl.id
    LEFT JOIN party_agg pta ON pta.picklist_id = pl.id
    LEFT JOIN pay_agg pa ON pa.pl_id = pl.id
    LEFT JOIN exp_agg ea ON ea.picklist_id = pl.id;

    RETURN jsonb_build_object('success', true, 'routes', v_rows);
END;
$function$;

REVOKE EXECUTE ON FUNCTION public.get_worker_route_history(UUID, INTEGER) FROM anon, PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_worker_route_history(UUID, INTEGER) TO authenticated, service_role;


-- ── 6. Scoped Reset/Delete Compatibility for 045 / 049 / 050 (Req #8) ────────
-- Replaces blanket bypasses while keeping Admin/Master role verification inside
-- triggers so custom GUCs alone can NEVER bypass financial protection.

CREATE OR REPLACE FUNCTION public.prevent_payment_deletion()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE
    v_is_admin boolean := (auth.role() = 'service_role' OR public.is_current_user_admin_or_master());
BEGIN
    IF NOT v_is_admin THEN
        RAISE EXCEPTION 'Unauthorized: Direct deletion of payments is prohibited.' USING ERRCODE = '42501';
    END IF;

    -- Case 1: Single unsettled/erroneous payment deletion via admin_delete_payment
    IF current_setting('distrotrack.delete_confirmed', true) = 'true'
       AND COALESCE(trim(current_setting('distrotrack.delete_reason', true)), '') <> ''
       AND NULLIF(current_setting('distrotrack.delete_target_payment_id', true), '') = OLD.id::text THEN
        RETURN OLD;
    END IF;

    -- Case 2: Authorized test/empty route hard deletion via hard_delete_route (050)
    IF current_setting('distrotrack.route_delete_confirmed', true) = 'true'
       AND NULLIF(current_setting('distrotrack.delete_target_route_id', true), '') IS NOT NULL
       AND (
           OLD.route_id::text = current_setting('distrotrack.delete_target_route_id', true)
           OR EXISTS (
               SELECT 1 FROM public.picklists pl
               WHERE pl.id = OLD.picklist_id
                 AND pl.route_id::text = current_setting('distrotrack.delete_target_route_id', true)
           )
           OR EXISTS (
               SELECT 1 FROM public.deliveries d
               LEFT JOIN public.picklists pl2 ON pl2.id = d.picklist_id
               WHERE d.id = OLD.delivery_id
                 AND (d.route_id::text = current_setting('distrotrack.delete_target_route_id', true)
                      OR pl2.route_id::text = current_setting('distrotrack.delete_target_route_id', true))
           )
       ) THEN
        RETURN OLD;
    END IF;

    -- Case 3: Authorized pre-golive reset via admin_pre_golive_reset (045/049)
    IF current_setting('distrotrack.pre_golive_reset_confirmed', true) = 'true'
       AND COALESCE(trim(current_setting('distrotrack.pre_golive_reset_reason', true)), '') <> '' THEN
        RETURN OLD;
    END IF;

    RAISE EXCEPTION 'Direct deletion of payments is prohibited. Use authorized payment reversal or Admin Delete.';
END;
$$;

CREATE OR REPLACE FUNCTION public.prevent_financial_ledger_modification()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE
    v_is_admin boolean := (auth.role() = 'service_role' OR public.is_current_user_admin_or_master());
BEGIN
    IF TG_OP = 'UPDATE' THEN
        RAISE EXCEPTION 'party_financial_ledger is append-only. UPDATE operations are prohibited.';
    END IF;

    IF NOT v_is_admin THEN
        RAISE EXCEPTION 'Unauthorized: Deletion of financial ledger rows is prohibited.' USING ERRCODE = '42501';
    END IF;

    -- Case 1: Single unsettled/erroneous payment cleanup via admin_delete_payment
    IF TG_OP = 'DELETE'
       AND OLD.entry_type = 'payment'
       AND OLD.payment_id IS NOT NULL
       AND current_setting('distrotrack.delete_confirmed', true) = 'true'
       AND COALESCE(trim(current_setting('distrotrack.delete_reason', true)), '') <> ''
       AND NULLIF(current_setting('distrotrack.delete_target_payment_id', true), '') = OLD.payment_id::text THEN
        RETURN OLD;
    END IF;

    -- Case 2: Authorized test/empty route hard deletion via hard_delete_route (050)
    IF TG_OP = 'DELETE'
       AND current_setting('distrotrack.route_delete_confirmed', true) = 'true'
       AND NULLIF(current_setting('distrotrack.delete_target_route_id', true), '') IS NOT NULL
       AND (
           OLD.route_id::text = current_setting('distrotrack.delete_target_route_id', true)
           OR EXISTS (
               SELECT 1 FROM public.picklists pl
               WHERE pl.id = OLD.picklist_id
                 AND pl.route_id::text = current_setting('distrotrack.delete_target_route_id', true)
           )
           OR EXISTS (
               SELECT 1 FROM public.deliveries d
               LEFT JOIN public.picklists pl2 ON pl2.id = d.picklist_id
               WHERE d.id = OLD.delivery_id
                 AND (d.route_id::text = current_setting('distrotrack.delete_target_route_id', true)
                      OR pl2.route_id::text = current_setting('distrotrack.delete_target_route_id', true))
           )
       ) THEN
        RETURN OLD;
    END IF;

    -- Case 3: Authorized pre-golive reset via admin_pre_golive_reset (045/049)
    IF TG_OP = 'DELETE'
       AND current_setting('distrotrack.pre_golive_reset_confirmed', true) = 'true'
       AND COALESCE(trim(current_setting('distrotrack.pre_golive_reset_reason', true)), '') <> '' THEN
        RETURN OLD;
    END IF;

    RAISE EXCEPTION 'party_financial_ledger is append-only. UPDATE and unauthorized DELETE operations are prohibited.';
END;
$$;

CREATE OR REPLACE FUNCTION public.prevent_expense_deletion()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE
    v_is_admin boolean := (auth.role() = 'service_role' OR public.is_current_user_admin_or_master());
BEGIN
    IF NOT v_is_admin THEN
        RAISE EXCEPTION 'Unauthorized: Direct deletion of expenses is prohibited.' USING ERRCODE = '42501';
    END IF;

    IF current_setting('distrotrack.route_delete_confirmed', true) = 'true'
       AND NULLIF(current_setting('distrotrack.delete_target_route_id', true), '') IS NOT NULL
       AND (
           OLD.route_id::text = current_setting('distrotrack.delete_target_route_id', true)
           OR EXISTS (
               SELECT 1 FROM public.picklists pl
               WHERE pl.id = OLD.picklist_id
                 AND pl.route_id::text = current_setting('distrotrack.delete_target_route_id', true)
           )
       ) THEN
        RETURN OLD;
    END IF;

    IF current_setting('distrotrack.pre_golive_reset_confirmed', true) = 'true'
       AND COALESCE(trim(current_setting('distrotrack.pre_golive_reset_reason', true)), '') <> '' THEN
        RETURN OLD;
    END IF;

    RAISE EXCEPTION 'Direct deletion of expenses is prohibited. Use authorized expense rejection or reversal.';
END;
$$;


-- Update hard_delete_route (050) for scoped triggers & invoice_payment_allocations cleanup
CREATE OR REPLACE FUNCTION public.hard_delete_route(
    p_route_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE
    v_route record;
    v_picklist_ids uuid[] := '{}';
    v_delivery_ids uuid[] := '{}';
    v_payment_ids uuid[] := '{}';
    v_expense_ids uuid[] := '{}';
    v_exception_ids uuid[] := '{}';
    v_movement_ids uuid[] := '{}';
    v_ledger_ids uuid[] := '{}';

    v_picklists_deleted integer := 0;
    v_picklist_items_deleted integer := 0;
    v_deliveries_deleted integer := 0;
    v_delivery_items_deleted integer := 0;
    v_payments_deleted integer := 0;
    v_expenses_deleted integer := 0;
    v_exceptions_deleted integer := 0;
    v_movements_deleted integer := 0;
    v_ledger_records_deleted integer := 0;
    v_parties_unlinked integer := 0;
    v_caller_id uuid;
    v_caller_role text;
    v_is_test_route boolean := false;
    v_has_financial_or_operational_history boolean := false;
BEGIN
    IF auth.role() <> 'service_role' AND (auth.uid() IS NULL OR NOT public.is_current_user_admin_or_master()) THEN
        RAISE EXCEPTION 'Unauthorized: Only Admin or Master can permanently hard delete routes.'
            USING ERRCODE = '42501';
    END IF;

    SELECT * INTO v_route FROM public.routes WHERE id = p_route_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Route with ID % not found', p_route_id USING ERRCODE = 'P0002';
    END IF;

    SELECT ARRAY_AGG(id) INTO v_picklist_ids FROM public.picklists WHERE route_id = p_route_id;
    IF v_picklist_ids IS NULL THEN v_picklist_ids := '{}'; END IF;

    SELECT ARRAY_AGG(id) INTO v_delivery_ids
    FROM public.deliveries
    WHERE route_id = p_route_id OR (picklist_id IS NOT NULL AND picklist_id = ANY(v_picklist_ids));
    IF v_delivery_ids IS NULL THEN v_delivery_ids := '{}'; END IF;

    SELECT ARRAY_AGG(id) INTO v_payment_ids
    FROM public.payments
    WHERE route_id = p_route_id
       OR (picklist_id IS NOT NULL AND picklist_id = ANY(v_picklist_ids))
       OR (delivery_id IS NOT NULL AND delivery_id = ANY(v_delivery_ids));
    IF v_payment_ids IS NULL THEN v_payment_ids := '{}'; END IF;

    SELECT ARRAY_AGG(id) INTO v_expense_ids
    FROM public.expenses
    WHERE route_id = p_route_id OR (picklist_id IS NOT NULL AND picklist_id = ANY(v_picklist_ids));
    IF v_expense_ids IS NULL THEN v_expense_ids := '{}'; END IF;

    SELECT ARRAY_AGG(id) INTO v_exception_ids
    FROM public.route_stock_exceptions
    WHERE route_id = p_route_id OR (picklist_id IS NOT NULL AND picklist_id = ANY(v_picklist_ids));
    IF v_exception_ids IS NULL THEN v_exception_ids := '{}'; END IF;

    SELECT ARRAY_AGG(id) INTO v_ledger_ids
    FROM public.party_financial_ledger
    WHERE route_id = p_route_id
       OR (picklist_id IS NOT NULL AND picklist_id = ANY(v_picklist_ids))
       OR (delivery_id IS NOT NULL AND delivery_id = ANY(v_delivery_ids));
    IF v_ledger_ids IS NULL THEN v_ledger_ids := '{}'; END IF;

    SELECT ARRAY_AGG(id) INTO v_movement_ids
    FROM public.inventory_movements
    WHERE (route_id = p_route_id OR (picklist_id IS NOT NULL AND picklist_id = ANY(v_picklist_ids)))
      AND movement_type NOT IN ('purchase_inward', 'sap_sales_baseline', 'opening_balance');
    IF v_movement_ids IS NULL THEN v_movement_ids := '{}'; END IF;

    v_is_test_route := (COALESCE(v_route.code, '') ~* '^(TEST|DEMO|VERIF|SAMPLE)')
                    OR (COALESCE(v_route.name, '') ~* '^(TEST|DEMO|VERIF|SAMPLE)');

    v_has_financial_or_operational_history :=
        array_length(v_payment_ids, 1) > 0 OR
        array_length(v_ledger_ids, 1) > 0 OR
        EXISTS (SELECT 1 FROM public.deliveries WHERE id = ANY(v_delivery_ids) AND status IN ('delivered', 'partial')) OR
        EXISTS (SELECT 1 FROM public.picklists WHERE id = ANY(v_picklist_ids) AND status = 'completed');

    IF NOT v_is_test_route AND v_has_financial_or_operational_history THEN
        RAISE EXCEPTION 'LIVE ROUTE HARD DELETE BLOCKED: Route "%" (%) contains live financial or operational history (% payments, % ledger rows). Please ARCHIVE this route instead.',
            v_route.name, v_route.code, COALESCE(array_length(v_payment_ids, 1), 0), COALESCE(array_length(v_ledger_ids, 1), 0)
            USING ERRCODE = '23503';
    END IF;

    -- Scoped trigger bindings (exact route UUID + confirmation)
    PERFORM set_config('distrotrack.allow_route_hard_delete', 'true', true);
    PERFORM set_config('distrotrack.delete_target_route_id', p_route_id::text, true);
    PERFORM set_config('distrotrack.route_delete_confirmed', 'true', true);

    IF array_length(v_exception_ids, 1) > 0 THEN
        DELETE FROM public.route_stock_exceptions WHERE id = ANY(v_exception_ids);
        GET DIAGNOSTICS v_exceptions_deleted = ROW_COUNT;
    END IF;

    IF array_length(v_movement_ids, 1) > 0 THEN
        DELETE FROM public.inventory_movements WHERE id = ANY(v_movement_ids);
        GET DIAGNOSTICS v_movements_deleted = ROW_COUNT;
    END IF;

    IF array_length(v_ledger_ids, 1) > 0 THEN
        DELETE FROM public.party_financial_ledger WHERE id = ANY(v_ledger_ids);
        GET DIAGNOSTICS v_ledger_records_deleted = ROW_COUNT;
    END IF;

    IF array_length(v_payment_ids, 1) > 0 THEN
        DELETE FROM public.invoice_payment_allocations WHERE payment_id = ANY(v_payment_ids);
        DELETE FROM public.payments WHERE id = ANY(v_payment_ids);
        GET DIAGNOSTICS v_payments_deleted = ROW_COUNT;
    END IF;

    IF array_length(v_expense_ids, 1) > 0 THEN
        DELETE FROM public.expenses WHERE id = ANY(v_expense_ids);
        GET DIAGNOSTICS v_expenses_deleted = ROW_COUNT;
    END IF;

    IF array_length(v_delivery_ids, 1) > 0 THEN
        DELETE FROM public.delivery_items WHERE delivery_id = ANY(v_delivery_ids);
        GET DIAGNOSTICS v_delivery_items_deleted = ROW_COUNT;
        DELETE FROM public.deliveries WHERE id = ANY(v_delivery_ids);
        GET DIAGNOSTICS v_deliveries_deleted = ROW_COUNT;
    END IF;

    IF array_length(v_picklist_ids, 1) > 0 THEN
        DELETE FROM public.picklist_load_items WHERE picklist_id = ANY(v_picklist_ids);
        DELETE FROM public.picklist_parties WHERE picklist_id = ANY(v_picklist_ids);
        DELETE FROM public.picklist_items WHERE picklist_id = ANY(v_picklist_ids);
        GET DIAGNOSTICS v_picklist_items_deleted = ROW_COUNT;
        DELETE FROM public.picklists WHERE id = ANY(v_picklist_ids);
        GET DIAGNOSTICS v_picklists_deleted = ROW_COUNT;
    END IF;

    PERFORM set_config('distrotrack.delete_target_route_id', '', true);
    PERFORM set_config('distrotrack.route_delete_confirmed', '', true);
    PERFORM set_config('distrotrack.allow_route_hard_delete', '', true);

    UPDATE public.parties SET route_id = NULL, updated_at = now() WHERE route_id = p_route_id;
    GET DIAGNOSTICS v_parties_unlinked = ROW_COUNT;

    DELETE FROM public.routes WHERE id = p_route_id;

    v_caller_id := auth.uid();
    SELECT role INTO v_caller_role FROM public.profiles WHERE id = v_caller_id;

    PERFORM public.log_system_event(
        COALESCE(v_caller_id::text, 'service_role'),
        'Admin/Master',
        COALESCE(v_caller_role, 'master'),
        'routes',
        'hard_delete_route',
        'success',
        format('Permanently deleted route "%s" (%s). Deleted: %s picklists, %s deliveries, %s payments, %s ledger records.',
            v_route.name, v_route.code, v_picklists_deleted, v_deliveries_deleted, v_payments_deleted, v_ledger_records_deleted),
        'route',
        p_route_id::text
    );

    RETURN jsonb_build_object(
        'success', true,
        'route_id', p_route_id,
        'route_code', v_route.code,
        'route_name', v_route.name,
        'picklists_deleted', v_picklists_deleted,
        'deliveries_deleted', v_deliveries_deleted,
        'delivery_items_deleted', v_delivery_items_deleted,
        'payments_deleted', v_payments_deleted,
        'expenses_deleted', v_expenses_deleted,
        'movements_deleted', v_movements_deleted,
        'exceptions_deleted', v_exceptions_deleted,
        'financial_records_deleted', v_ledger_records_deleted,
        'parties_unlinked', v_parties_unlinked,
        'message', format('Route %s permanently deleted with scoped test child records.', v_route.name)
    );
END;
$$;


-- Update admin_pre_golive_reset (045/049) with scoped GUCs & invoice_payment_allocations cleanup
CREATE OR REPLACE FUNCTION public.admin_pre_golive_reset(
    p_reason TEXT DEFAULT 'Authorized Pre-Go-Live Test Data Reset'
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE
    v_pre_routes integer := 0; v_pre_picklists integer := 0; v_pre_deliveries integer := 0;
    v_pre_delivery_items integer := 0; v_pre_invoices integer := 0; v_pre_payments integer := 0;
    v_pre_ledger integer := 0; v_pre_expenses integer := 0; v_pre_inv_movements integer := 0;
    v_pre_stock_exc integer := 0; v_pre_unmapped_exc integer := 0;
    v_products integer := 0; v_parties integer := 0; v_workers integer := 0; v_profiles integer := 0;
    v_actor_id text; v_actor_role text;
BEGIN
    IF auth.role() <> 'service_role' AND (auth.uid() IS NULL OR NOT public.is_current_user_admin_or_master()) THEN
        RAISE EXCEPTION 'ADMIN_PRE_GOLIVE_RESET: Unauthorized. Only Admin/Master may execute this operation.'
            USING ERRCODE = '42501';
    END IF;
    IF p_reason IS NULL OR trim(p_reason) = '' THEN
        RAISE EXCEPTION 'Reason is required for admin_pre_golive_reset.';
    END IF;

    v_actor_id := COALESCE(auth.uid()::text, 'service_role');
    v_actor_role := COALESCE(public.get_current_app_role(), 'master');

    SELECT COUNT(*) INTO v_products FROM public.products;
    SELECT COUNT(*) INTO v_parties FROM public.parties;
    SELECT COUNT(*) INTO v_workers FROM public.workers;
    SELECT COUNT(*) INTO v_profiles FROM public.profiles;
    IF v_products < 1 THEN RAISE EXCEPTION 'SAFETY ABORT: products table is empty.'; END IF;
    IF v_parties < 1 THEN RAISE EXCEPTION 'SAFETY ABORT: parties table is empty.'; END IF;

    SELECT COUNT(*) INTO v_pre_routes FROM public.routes;
    SELECT COUNT(*) INTO v_pre_picklists FROM public.picklists;
    SELECT COUNT(*) INTO v_pre_deliveries FROM public.deliveries;
    SELECT COUNT(*) INTO v_pre_delivery_items FROM public.delivery_items;
    SELECT COUNT(*) INTO v_pre_invoices FROM public.invoices;
    SELECT COUNT(*) INTO v_pre_payments FROM public.payments;
    SELECT COUNT(*) INTO v_pre_ledger FROM public.party_financial_ledger;
    SELECT COUNT(*) INTO v_pre_expenses FROM public.expenses;
    SELECT COUNT(*) INTO v_pre_inv_movements FROM public.inventory_movements;
    SELECT COUNT(*) INTO v_pre_stock_exc FROM public.route_stock_exceptions;
    SELECT COUNT(*) INTO v_pre_unmapped_exc FROM public.unmapped_sku_exceptions;

    PERFORM set_config('distrotrack.pre_golive_reset_confirmed', 'true', true);
    PERFORM set_config('distrotrack.pre_golive_reset_reason', trim(p_reason), true);
    PERFORM set_config('distrotrack.allow_route_hard_delete', 'true', true);

    DELETE FROM public.sap_stock_reconciliation_items WHERE true;
    DELETE FROM public.sap_stock_reconciliations WHERE true;
    DELETE FROM public.sap_sales_import_items WHERE true;
    DELETE FROM public.sap_sales_imports WHERE true;
    DELETE FROM public.sap_purchase_import_items WHERE true;
    DELETE FROM public.sap_purchase_imports WHERE true;
    DELETE FROM public.inventory_movements WHERE true;
    DELETE FROM public.route_stock_exceptions WHERE true;
    DELETE FROM public.unmapped_sku_exceptions WHERE true;
    DELETE FROM public.invoice_payment_allocations WHERE true;
    DELETE FROM public.party_financial_ledger WHERE true;
    DELETE FROM public.payments WHERE true;
    DELETE FROM public.expenses WHERE true;
    DELETE FROM public.delivery_items WHERE true;
    DELETE FROM public.deliveries WHERE true;
    DELETE FROM public.invoices WHERE true;
    DELETE FROM public.picklist_load_items WHERE true;
    DELETE FROM public.picklist_parties WHERE true;
    DELETE FROM public.picklist_items WHERE true;
    DELETE FROM public.picklists WHERE true;
    UPDATE public.parties SET route_id = NULL, outstanding_amount = opening_balance, updated_at = now()
      WHERE route_id IS NOT NULL OR outstanding_amount <> opening_balance;
    DELETE FROM public.routes WHERE true;

    PERFORM set_config('distrotrack.pre_golive_reset_confirmed', '', true);
    PERFORM set_config('distrotrack.pre_golive_reset_reason', '', true);
    PERFORM set_config('distrotrack.allow_route_hard_delete', '', true);

    PERFORM public.log_system_event(
        v_actor_id, 'Admin/Master', v_actor_role, 'system', 'PRE_GOLIVE_TEST_DATA_RESET', 'success',
        'AUTHORIZED PRE-GO-LIVE RESET. Reason: ' || trim(p_reason),
        'system', 'pre-golive-reset-' || to_char(now(), 'YYYYMMDD-HH24MISS')
    );

    RETURN jsonb_build_object(
        'success', true,
        'message', 'PRE-GO-LIVE CLEANUP COMPLETE',
        'deleted', jsonb_build_object(
            'routes', v_pre_routes, 'picklists', v_pre_picklists, 'deliveries', v_pre_deliveries,
            'invoices', v_pre_invoices, 'payments', v_pre_payments, 'party_financial_ledger', v_pre_ledger,
            'expenses', v_pre_expenses, 'inventory_movements', v_pre_inv_movements,
            'route_stock_exceptions', v_pre_stock_exc, 'unmapped_sku_exceptions', v_pre_unmapped_exc
        ),
        'preserved', jsonb_build_object('products', v_products, 'parties', v_parties, 'workers', v_workers, 'profiles', v_profiles)
    );
END;
$$;


-- ── 7. Enable Supabase Realtime Publications for Live Admin-Worker Sync ──────

DO $$
DECLARE
    v_tbl text;
    v_tables text[] := ARRAY[
        'routes',
        'picklists',
        'deliveries',
        'delivery_items',
        'payments',
        'invoices',
        'invoice_payment_allocations',
        'parties',
        'expenses',
        'products',
        'unmapped_sku_exceptions',
        'inventory_movements'
    ];
BEGIN
    IF EXISTS (SELECT 1 FROM pg_publication WHERE pubname = 'supabase_realtime') THEN
        FOREACH v_tbl IN ARRAY v_tables LOOP
            IF EXISTS (
                SELECT 1 FROM information_schema.tables
                WHERE table_schema = 'public' AND table_name = v_tbl
            ) AND NOT EXISTS (
                SELECT 1 FROM pg_publication_tables
                WHERE pubname = 'supabase_realtime'
                  AND schemaname = 'public'
                  AND tablename = v_tbl
            ) THEN
                EXECUTE format('ALTER PUBLICATION supabase_realtime ADD TABLE public.%I', v_tbl);
            END IF;
        END LOOP;
    END IF;
END $$;
