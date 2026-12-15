-- ============================================================================
-- Migration 069: Worker Bulk Cash Direct Collection & Expense Approval Workflow
-- ============================================================================
-- 1. Worker Bulk Cash payments directly become 'collected' (without Admin
--    payment approval), posting ledger credit and reducing outstanding once.
--    Individual Worker Cash payments retain Admin approval.
-- 2. Admin-created expenses save as 'approved' immediately.
-- 3. Worker expenses on an assigned completed route auto-approve without
--    reopening the route, while keeping reimbursement_status = 'unpaid'.
-- ============================================================================

BEGIN;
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
SET search_path TO 'public', 'pg_temp'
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
    v_invoice_net_amount numeric := 0;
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
    v_inv_item_amt numeric;
    v_item_ordered_net numeric;
    v_line_del_net numeric;
    v_veh_stock numeric;
    v_item_count integer;
    v_input_count integer;
    v_ordered_items_sum numeric := 0;
    v_delivered_items_sum numeric := 0;
    v_authoritative_total numeric := 0;
    v_final_delivered_amount numeric := 0;
    v_all_delivered boolean := true;
    v_all_commercial_delivered boolean := true;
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
        IF FOUND THEN
            v_invoice_net_amount := COALESCE(v_invoice.net_amount, 0);
        END IF;
    END IF;

    SELECT * INTO v_delivery FROM public.deliveries WHERE id = p_delivery_id FOR UPDATE;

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

    v_authoritative_total := COALESCE(
        NULLIF(v_invoice_net_amount, 0),
        NULLIF(v_delivery.total_amount, 0),
        0
    );

    IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array' THEN
        RAISE EXCEPTION 'Delivery items array is required';
    END IF;

    SELECT count(*) INTO v_item_count FROM public.delivery_items WHERE delivery_id = p_delivery_id;
    v_input_count := jsonb_array_length(p_items);

    IF v_item_count <> v_input_count THEN
        RAISE EXCEPTION 'Item count mismatch: expected %, received %', v_item_count, v_input_count;
    END IF;

    IF v_item_count = 0 THEN
        IF v_authoritative_total > 0 THEN
            RAISE EXCEPTION 'Delivery % has total_amount ₹% but zero delivery_items; cannot complete without items.',
                p_delivery_id, v_authoritative_total;
        END IF;
        v_all_delivered := false;
        v_all_commercial_delivered := false;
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

            v_inv_item_amt := NULL;
            IF v_delivery.invoice_id IS NOT NULL THEN
                SELECT ii.amount INTO v_inv_item_amt
                FROM public.invoice_items ii
                WHERE ii.invoice_id = v_delivery.invoice_id
                  AND upper(trim(ii.sku)) = upper(trim(v_item.sku))
                  AND ii.quantity = v_item.ordered_qty
                ORDER BY ABS(COALESCE(ii.free_quantity, 0) - COALESCE(v_item.free_quantity, 0)) ASC
                LIMIT 1;
            END IF;

            v_item_ordered_net := CASE
                WHEN COALESCE(v_item.ordered_qty, 0) <= 0 THEN 0
                ELSE COALESCE(
                    NULLIF(v_item.ordered_amount, 0),
                    NULLIF(v_inv_item_amt, 0),
                    NULLIF(v_item.amount, 0),
                    ROUND(v_item.ordered_qty * v_item_rate, 2)
                )
            END;

            IF COALESCE(v_item.ordered_qty, 0) <= 0 OR v_del_qty <= 0 THEN
                v_line_del_net := 0;
            ELSIF v_del_qty = v_item.ordered_qty THEN
                v_line_del_net := ROUND(v_item_ordered_net, 2);
            ELSE
                v_line_del_net := ROUND(v_item_ordered_net * (v_del_qty / v_item.ordered_qty), 2);
            END IF;

            v_ordered_items_sum := v_ordered_items_sum + v_item_ordered_net;
            v_delivered_items_sum := v_delivered_items_sum + v_line_del_net;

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
                ordered_amount = COALESCE(NULLIF(ordered_amount, 0), ROUND(v_item_ordered_net, 2)),
                amount = ROUND(v_line_del_net, 2)
            WHERE id = v_item_id;

            IF v_del_qty <> v_item.ordered_qty THEN
                v_all_commercial_delivered := false;
                v_all_delivered := false;
            ELSIF v_del_free <> v_item.free_quantity THEN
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

        IF v_authoritative_total <= 0 THEN
            v_authoritative_total := ROUND(v_ordered_items_sum, 2);
        END IF;

        IF v_all_delivered THEN
            v_final_status := 'delivered';
            v_final_delivered_amount := ROUND(COALESCE(NULLIF(v_authoritative_total, 0), v_delivered_items_sum), 2);
        ELSIF v_all_zero THEN
            v_final_status := 'refused';
            v_final_delivered_amount := 0;
        ELSE
            v_final_status := 'partial';
            IF v_all_commercial_delivered AND v_authoritative_total > 0 THEN
                v_final_delivered_amount := ROUND(v_authoritative_total, 2);
            ELSIF v_authoritative_total > 0 AND v_ordered_items_sum > 0 THEN
                v_final_delivered_amount := ROUND(v_authoritative_total * (v_delivered_items_sum / v_ordered_items_sum), 2);
            ELSE
                v_final_delivered_amount := ROUND(v_delivered_items_sum, 2);
            END IF;
        END IF;
    END IF;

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

    IF v_final_delivered_amount > 0 AND v_final_status IN ('delivered', 'partial') THEN
        IF COALESCE((
            SELECT SUM(
                CASE
                    WHEN entry_type = 'sale' AND direction = 'debit' THEN amount
                    WHEN entry_type = 'credit_adjustment' AND direction = 'credit' AND reference_id LIKE 'RESET_SALE:' || p_delivery_id::text || '%' THEN -amount
                    ELSE 0
                END
            )
            FROM public.party_financial_ledger
            WHERE delivery_id = p_delivery_id AND status = 'valid'
        ), 0) <= 0 THEN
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
                'sale:' || p_delivery_id::text || CASE WHEN EXISTS (SELECT 1 FROM public.party_financial_ledger WHERE delivery_id = p_delivery_id AND entry_type = 'sale') THEN ':' || to_char(clock_timestamp(), 'YYYYMMDDHH24MISSUS') ELSE '' END
            ) ON CONFLICT (idempotency_key) DO NOTHING;

            GET DIAGNOSTICS v_idx = ROW_COUNT;
            IF v_idx > 0 THEN
                v_sale_inserted := true;
                v_ledger_delta := v_ledger_delta + ROUND(v_final_delivered_amount, 2);
            END IF;
            v_idx := 0;
        END IF;
    END IF;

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
                IF v_is_admin OR current_setting('distrotrack.bulk_cash_direct', true) = 'on' THEN
                    v_pay_status := 'collected';
                    v_pay_verif_status := 'not_required';
                    v_pay_alloc_status := 'active';
                ELSE
                    v_pay_status := 'pending';
                    v_pay_verif_status := 'pending_verification';
                    v_pay_alloc_status := 'pending';
                END IF;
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

                IF v_pay_mode = 'cash' AND v_pay_status = 'collected' THEN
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
                        'ledg:' || v_payment_id::text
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
                IF v_is_admin OR current_setting('distrotrack.bulk_cash_direct', true) = 'on' THEN
                    v_pay_status := 'collected';
                    v_pay_verif_status := 'not_required';
                    v_pay_alloc_status := 'active';
                ELSE
                    v_pay_status := 'pending';
                    v_pay_verif_status := 'pending_verification';
                    v_pay_alloc_status := 'pending';
                END IF;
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

                IF v_pay_mode = 'cash' AND v_pay_status = 'collected' THEN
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
                        'ledg:' || v_payment_id::text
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
        returned_amount = GREATEST(0, COALESCE(NULLIF(v_authoritative_total, 0), total_amount) - ROUND(v_final_delivered_amount, 2)),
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
        'returned_amount', GREATEST(0, COALESCE(NULLIF(v_authoritative_total, 0), v_delivery.total_amount) - ROUND(v_final_delivered_amount, 2)),
        'is_explicit_credit', v_is_explicit_credit,
        'unresolved_sku_deferred', v_unresolved_sku_deferred,
        'party_outstanding', v_new_outstanding
    );
END;
$function$;

CREATE OR REPLACE FUNCTION public.worker_collect_remaining_cash_with_ledger(
    p_picklist_id uuid,
    p_delivery_ids uuid[] DEFAULT NULL::uuid[],
    p_confirm_cash_received boolean DEFAULT false,
    p_idempotency_key text DEFAULT NULL::text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'auth', 'pg_temp'
AS $function$
DECLARE
    v_uid uuid;
    v_is_admin boolean := false;
    v_current_worker uuid;
    v_picklist public.picklists%ROWTYPE;
    v_del record;
    v_has_active_payment boolean;
    v_amt numeric(12, 2);
    v_items jsonb;
    v_comp_res jsonb;
    v_pay_id uuid;
    v_payment_ids uuid[] := ARRAY[]::uuid[];
    v_total_collected numeric(12, 2) := 0;
    v_collected_count int := 0;
    v_requested_count int := 0;
BEGIN
    IF p_picklist_id IS NULL THEN
        RAISE EXCEPTION 'Picklist ID is required.';
    END IF;

    IF p_confirm_cash_received IS NOT TRUE THEN
        RAISE EXCEPTION 'Confirmation that selected goods were delivered and cash was physically received is required.';
    END IF;

    IF auth.role() = 'service_role' THEN
        v_is_admin := true;
    ELSE
        v_uid := auth.uid();
        IF v_uid IS NULL THEN
            RAISE EXCEPTION 'Unauthorized: Authentication required.' USING ERRCODE = '42501';
        END IF;
        v_is_admin := public.is_current_user_admin_or_master();
        IF NOT v_is_admin AND NOT public.is_current_user_worker() THEN
            RAISE EXCEPTION 'Unauthorized' USING ERRCODE = '42501';
        END IF;
        v_current_worker := public.get_current_worker_id();
    END IF;

    SELECT * INTO v_picklist
    FROM public.picklists
    WHERE id = p_picklist_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Picklist % not found.', p_picklist_id;
    END IF;

    IF NOT v_is_admin AND v_picklist.worker_id IS DISTINCT FROM v_current_worker THEN
        RAISE EXCEPTION 'Unauthorized: Route % is not assigned to you.',
            COALESCE(v_picklist.picklist_number, p_picklist_id::text)
            USING ERRCODE = '42501';
    END IF;

    IF v_picklist.status IN ('completed', 'pending_reconciliation')
       OR COALESCE(v_picklist.financial_reconciliation_status, 'pending') IN ('reconciled', 'closed') THEN
        RAISE EXCEPTION 'Route % is already submitted/completed (%). Bulk cash completion is only allowed on active unsubmitted routes.',
            COALESCE(v_picklist.picklist_number, p_picklist_id::text), v_picklist.status
            USING ERRCODE = '42501';
    END IF;

    IF p_delivery_ids IS NOT NULL THEN
        v_requested_count := COALESCE(array_length(p_delivery_ids, 1), 0);
        IF v_requested_count = 0 THEN
            RAISE EXCEPTION 'Select at least one eligible pending delivery to complete with cash.';
        END IF;
    END IF;

    FOR v_del IN
        SELECT d.*, COALESCE(i.net_amount, d.total_amount, 0) AS sap_net_payable
        FROM public.deliveries d
        LEFT JOIN public.invoices i ON i.id = d.invoice_id
        WHERE d.picklist_id = p_picklist_id
          AND (p_delivery_ids IS NULL OR d.id = ANY(p_delivery_ids))
        ORDER BY d.id
        FOR UPDATE OF d
    LOOP
        v_amt := ROUND(COALESCE(v_del.sap_net_payable, 0), 2);

        SELECT EXISTS (
            SELECT 1
            FROM public.payments pay
            WHERE (pay.delivery_id = v_del.id OR (v_del.invoice_id IS NOT NULL AND pay.invoice_id = v_del.invoice_id))
              AND pay.status NOT IN ('reversed', 'cancelled', 'rejected', 'bounced')
              AND COALESCE(pay.verification_status, 'not_required') <> 'rejected'
        ) INTO v_has_active_payment;

        IF v_del.status NOT IN ('pending', 'out_for_delivery')
           OR v_amt <= 0
           OR COALESCE(v_del.is_explicit_credit, false) = true
           OR COALESCE(v_del.payment_mode, '') = 'credit'
           OR COALESCE(v_del.collected_amount, 0) > 0
           OR v_has_active_payment THEN
            IF p_delivery_ids IS NOT NULL THEN
                RAISE EXCEPTION 'Delivery % is not eligible for bulk cash completion (already completed, credit, UPI/cheque, partial, refused, or has existing payment).', v_del.id;
            END IF;
            CONTINUE;
        END IF;

        SELECT jsonb_agg(jsonb_build_object(
            'delivery_item_id', di.id,
            'delivered_qty', COALESCE(di.ordered_qty, 0),
            'delivered_free_qty', COALESCE(di.free_quantity, 0),
            'returned_qty', 0,
            'returned_free_qty', 0,
            'damaged_qty', 0,
            'damaged_free_qty', 0
        )) INTO v_items
        FROM public.delivery_items di
        WHERE di.delivery_id = v_del.id;

        IF v_items IS NULL OR jsonb_array_length(v_items) = 0 THEN
            IF p_delivery_ids IS NOT NULL THEN
                RAISE EXCEPTION 'Delivery % has no delivery items to complete.', v_del.id;
            END IF;
            CONTINUE;
        END IF;

        PERFORM set_config('distrotrack.bulk_cash_direct', 'on', true);
        v_comp_res := public.complete_delivery_with_ledger(
            p_delivery_id := v_del.id,
            p_worker_id := COALESCE(v_del.worker_id, v_picklist.worker_id),
            p_items := v_items,
            p_payment_mode := 'cash',
            p_payment_amount := v_amt,
            p_notes := 'Bulk cash completion (' || COALESCE(v_picklist.picklist_number, p_picklist_id::text) || ')'
        );

        SELECT pay.id INTO v_pay_id
        FROM public.payments pay
        WHERE pay.delivery_id = v_del.id
          AND pay.payment_mode = 'cash'
          AND pay.status IN ('collected', 'pending')
          AND COALESCE(pay.verification_status, 'not_required') <> 'rejected'
        ORDER BY pay.created_at DESC
        LIMIT 1;

        IF v_pay_id IS NOT NULL THEN
            v_payment_ids := array_append(v_payment_ids, v_pay_id);
        END IF;

        PERFORM set_config('distrotrack.bulk_cash_direct', 'off', true);
        v_total_collected := v_total_collected + v_amt;
        v_collected_count := v_collected_count + 1;
    END LOOP;

    IF v_collected_count = 0 THEN
        RAISE EXCEPTION 'No eligible pending deliveries remaining for bulk cash completion.';
    END IF;

    IF p_delivery_ids IS NOT NULL AND v_collected_count <> v_requested_count THEN
        RAISE EXCEPTION 'One or more selected deliveries were not found on picklist %.', COALESCE(v_picklist.picklist_number, p_picklist_id::text);
    END IF;

    RETURN jsonb_build_object(
        'success', true,
        'picklist_id', p_picklist_id,
        'collected_count', v_collected_count,
        'total_collected_amount', v_total_collected,
        'payment_ids', to_jsonb(v_payment_ids)
    );
END;
$function$;

-- Explicit CREATE OR REPLACE for submit_route_checkin_and_reconciliation (based on deployed baseline)

ALTER TABLE public.expenses
    ADD COLUMN IF NOT EXISTS reimbursement_status TEXT NOT NULL DEFAULT 'unpaid',
    ADD COLUMN IF NOT EXISTS reimbursed_at TIMESTAMPTZ,
    ADD COLUMN IF NOT EXISTS reimbursed_by TEXT;

ALTER TABLE public.expenses DROP CONSTRAINT IF EXISTS chk_expenses_reimbursement_status;
ALTER TABLE public.expenses ADD CONSTRAINT chk_expenses_reimbursement_status
    CHECK (reimbursement_status IN ('unpaid', 'paid', 'not_applicable'));

CREATE OR REPLACE FUNCTION public.create_expense_with_idempotency(
    p_category TEXT,
    p_amount NUMERIC,
    p_date DATE DEFAULT CURRENT_DATE,
    p_payment_method TEXT DEFAULT 'cash',
    p_description TEXT DEFAULT NULL,
    p_worker_id UUID DEFAULT NULL,
    p_route_id UUID DEFAULT NULL,
    p_picklist_id UUID DEFAULT NULL,
    p_expense_type TEXT DEFAULT 'route_operating',
    p_status TEXT DEFAULT 'pending',
    p_receipt_url TEXT DEFAULT NULL,
    p_visible_to_worker BOOLEAN DEFAULT true,
    p_idempotency_key TEXT DEFAULT NULL,
    p_actor_id TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
    v_existing record;
    v_resolved_route_id uuid := p_route_id;
    v_id uuid;
    v_status text;
    v_reimbursement_status text := 'unpaid';
    v_approved_at timestamptz := NULL;
    v_approved_by text := NULL;
    v_effective_worker uuid := p_worker_id;
    v_is_admin boolean := false;
    v_is_worker boolean := false;
    v_pl public.picklists%ROWTYPE;
BEGIN
    IF auth.role() = 'service_role' THEN
        v_is_admin := true;
    ELSE
        IF auth.uid() IS NULL THEN
            RAISE EXCEPTION 'Unauthorized: Authentication required.' USING ERRCODE = '42501';
        END IF;
        v_is_admin := public.is_current_user_admin_or_master();
        v_is_worker := public.is_current_user_worker();
        IF NOT v_is_admin AND NOT v_is_worker THEN
            RAISE EXCEPTION 'Unauthorized' USING ERRCODE = '42501';
        END IF;
    END IF;

    -- Check idempotency first
    IF p_idempotency_key IS NOT NULL THEN
        SELECT * INTO v_existing
        FROM public.expenses
        WHERE idempotency_key = p_idempotency_key;

        IF FOUND THEN
            RETURN jsonb_build_object(
                'success', true,
                'already_recorded', true,
                'expense_id', v_existing.id,
                'status', v_existing.status,
                'reimbursement_status', v_existing.reimbursement_status,
                'amount', v_existing.amount,
                'category', v_existing.category
            );
        END IF;
    END IF;

    IF p_amount IS NULL OR p_amount <= 0 THEN
        RAISE EXCEPTION 'Expense amount must be greater than zero';
    END IF;

    IF p_payment_method NOT IN ('cash', 'upi', 'bank', 'other') THEN
        RAISE EXCEPTION 'Invalid expense payment method: %', p_payment_method;
    END IF;

    IF p_expense_type NOT IN ('route_operating', 'worker_personal') THEN
        RAISE EXCEPTION 'Invalid expense type: %', p_expense_type;
    END IF;

    IF v_is_admin THEN
        -- Admin-created expenses are immediately approved by default
        v_status := COALESCE(NULLIF(trim(p_status), ''), 'approved');
        IF v_status = 'pending' THEN
            v_status := 'approved';
        END IF;
        IF v_status = 'approved' THEN
            v_approved_at := now();
            v_approved_by := COALESCE(auth.uid()::text, p_actor_id, 'admin');
        END IF;
        v_reimbursement_status := CASE WHEN v_effective_worker IS NOT NULL THEN 'unpaid' ELSE 'not_applicable' END;

        IF p_picklist_id IS NOT NULL AND v_resolved_route_id IS NULL THEN
            SELECT route_id INTO v_resolved_route_id FROM public.picklists WHERE id = p_picklist_id;
        END IF;
    ELSE
        -- Worker submission
        v_effective_worker := public.get_current_worker_id();
        IF v_effective_worker IS NULL THEN
            RAISE EXCEPTION 'Unauthorized: Worker profile not linked.' USING ERRCODE = '42501';
        END IF;
        v_reimbursement_status := 'unpaid';

        IF p_picklist_id IS NOT NULL THEN
            SELECT * INTO v_pl
            FROM public.picklists
            WHERE id = p_picklist_id
            FOR UPDATE;

            IF NOT FOUND THEN
                RAISE EXCEPTION 'Picklist % not found.', p_picklist_id;
            END IF;

            IF v_pl.worker_id IS DISTINCT FROM v_effective_worker THEN
                RAISE EXCEPTION 'Unauthorized: You can only submit expenses for your own assigned routes.'
                    USING ERRCODE = '42501';
            END IF;

            v_resolved_route_id := COALESCE(v_pl.route_id, p_route_id);

            IF v_pl.status = 'completed' THEN
                -- Duplicate claim protection on completed routes
                IF EXISTS (
                    SELECT 1 FROM public.expenses e
                    WHERE e.picklist_id = p_picklist_id
                      AND e.worker_id = v_effective_worker
                      AND e.category = p_category
                      AND ROUND(e.amount, 2) = ROUND(p_amount, 2)
                      AND e.date = COALESCE(p_date, CURRENT_DATE)
                      AND COALESCE(trim(e.description), '') = COALESCE(trim(p_description), '')
                      AND e.status IN ('pending', 'approved')
                ) THEN
                    RAISE EXCEPTION 'Duplicate expense submission detected for this completed route.';
                END IF;

                -- Auto-approve without reopening the completed route; reimbursement remains unpaid
                v_status := 'approved';
                v_approved_at := now();
                v_approved_by := 'auto_completed_route:' || COALESCE(auth.uid()::text, v_effective_worker::text);
            ELSE
                v_status := 'pending';
                v_approved_at := NULL;
                v_approved_by := NULL;
            END IF;
        ELSE
            IF p_route_id IS NOT NULL AND NOT EXISTS (
                SELECT 1 FROM public.routes WHERE id = p_route_id AND assigned_worker_id = v_effective_worker
            ) THEN
                RAISE EXCEPTION 'Unauthorized: Route % is not assigned to you.', p_route_id USING ERRCODE = '42501';
            END IF;
            v_status := 'pending';
            v_approved_at := NULL;
            v_approved_by := NULL;
        END IF;
    END IF;

    IF v_status NOT IN ('pending', 'approved', 'rejected', 'reversed') THEN
        RAISE EXCEPTION 'Invalid expense status: %', v_status;
    END IF;

    INSERT INTO public.expenses (
        category, amount, date, payment_method, description, worker_id, route_id,
        picklist_id, expense_type, status, reimbursement_status, receipt_url, visible_to_worker,
        idempotency_key, approved_at, approved_by
    ) VALUES (
        p_category, ROUND(p_amount, 2), COALESCE(p_date, CURRENT_DATE), p_payment_method, p_description,
        v_effective_worker, v_resolved_route_id, p_picklist_id, p_expense_type, v_status, v_reimbursement_status,
        p_receipt_url, COALESCE(p_visible_to_worker, true), p_idempotency_key,
        v_approved_at, v_approved_by
    )
    RETURNING id INTO v_id;

    -- Include immediately in picklist total_expenses when approved on a picklist without reopening route
    IF v_status = 'approved' AND p_picklist_id IS NOT NULL THEN
        UPDATE public.picklists
        SET total_expenses = (
                SELECT COALESCE(SUM(e.amount), 0)
                FROM public.expenses e
                WHERE e.picklist_id = p_picklist_id
                  AND e.status = 'approved'
            ),
            updated_at = now()
        WHERE id = p_picklist_id;
    END IF;

    PERFORM public.log_system_event(
        COALESCE(auth.uid()::text, p_actor_id, v_effective_worker::text, 'system'),
        CASE WHEN v_is_admin THEN 'Admin/Master' ELSE 'Worker' END,
        'expense',
        'expense_created',
        'success',
        'Expense ' || v_id || ' of ₹' || ROUND(p_amount, 2) || ' (' || p_category || ') created with status: ' || v_status || ' (reimbursement: ' || v_reimbursement_status || ')',
        'expense',
        v_id::text
    );

    RETURN jsonb_build_object(
        'success', true,
        'expense_id', v_id,
        'status', v_status,
        'reimbursement_status', v_reimbursement_status,
        'amount', ROUND(p_amount, 2),
        'category', p_category,
        'is_approved', (v_status = 'approved')
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.create_expense_with_idempotency(TEXT, NUMERIC, DATE, TEXT, TEXT, UUID, UUID, UUID, TEXT, TEXT, TEXT, BOOLEAN, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_expense_with_idempotency(TEXT, NUMERIC, DATE, TEXT, TEXT, UUID, UUID, UUID, TEXT, TEXT, TEXT, BOOLEAN, TEXT, TEXT) TO authenticated, service_role;

COMMIT;