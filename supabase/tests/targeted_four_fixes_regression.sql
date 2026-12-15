-- ============================================================================
-- Regression Test Suite: Targeted 4 Fixes (Migration 065)
-- Execute manually in Supabase SQL Editor against distrotrack-staging.
-- Wrapped in BEGIN ... ROLLBACK so zero test data persists.
-- ============================================================================

BEGIN;

DO $$
DECLARE
    v_route_id uuid;
    v_worker_uid uuid;
    v_worker_id uuid;
    v_sap_digits text := '88' || lpad(((floor(random() * 9000000) + 1000000)::bigint)::text, 7, '0');
    v_sap_digits_upi text := '89' || lpad(((floor(random() * 9000000) + 1000000)::bigint)::text, 7, '0');
    v_prod_id uuid;
    v_picklist_id uuid;
    v_picklist_open_id uuid;
    v_picklist_disc_id uuid;
    v_party_unledgered uuid;
    v_party_dup_raw uuid;
    v_party_upi uuid;
    v_res_1 jsonb;
    v_res_2 jsonb;
    v_del_unledgered uuid;
    v_del_upi uuid;
    v_del_worker uuid;
    v_di_worker uuid;
    v_inv_worker uuid;
    v_del_worker_inv uuid;
    v_di_worker_inv uuid;
    v_summary jsonb;
    v_aniket_row jsonb;
    v_upi_row jsonb;
    v_route_res_1 jsonb;
    v_route_res_2 jsonb;
    v_worker_del_res jsonb;
    v_pay_id uuid;
    v_pay_id_2 uuid;
    v_worker_cash_pay_id uuid;
    v_pay_row public.payments%ROWTYPE;
    v_cnt_before int;
    v_cnt_after int;
    v_apr_dup jsonb;
    v_bulk_apr jsonb;
    v_err_caught boolean := false;
BEGIN
    -- Set service_role JWT context for SQL Editor setup & Admin checks
    PERFORM set_config('request.jwt.claim.role', 'service_role', true);
    PERFORM set_config('request.jwt.claim.sub', '', true);

    SELECT p.id, p.worker_id INTO v_worker_uid, v_worker_id
    FROM public.profiles p
    WHERE p.role = 'worker' AND p.worker_id IS NOT NULL
    LIMIT 1;

    IF v_worker_id IS NULL THEN
        INSERT INTO public.workers (name, phone, status)
        VALUES ('Test Worker 065', '9999900065', 'active')
        RETURNING id INTO v_worker_id;
    END IF;

    INSERT INTO public.routes (name, code, assigned_worker_id, status)
    VALUES ('TEST-ROUTE-065', 'TR065-' || substr(gen_random_uuid()::text, 1, 6), v_worker_id, 'active')
    RETURNING id INTO v_route_id;

    INSERT INTO public.products (sku, name, rate, mrp, uom, status)
    VALUES ('SKU065-' || substr(gen_random_uuid()::text, 1, 6), 'Test Product 065', 100, 120, 'EA', 'active')
    RETURNING id INTO v_prod_id;

    -- ── Test 1: Party Outstanding Summary (Incomplete Legacy Ledger) ─────────
    INSERT INTO public.parties (code, name, route_id, outstanding_amount, status)
    VALUES ('C000' || v_sap_digits, 'ANIKET KIRANA TEST', v_route_id, 0, 'active')
    RETURNING id INTO v_party_unledgered;

    INSERT INTO public.picklists (picklist_number, route_id, worker_id, date, status, total_amount)
    VALUES ('PL065-HIST-' || substr(gen_random_uuid()::text, 1, 6), v_route_id, v_worker_id, CURRENT_DATE - 5, 'in_progress', 5027)
    RETURNING id INTO v_picklist_id;

    INSERT INTO public.deliveries (picklist_id, party_id, worker_id, status, total_amount, delivered_amount, collected_amount, delivery_date)
    VALUES (v_picklist_id, v_party_unledgered, v_worker_id, 'delivered', 5027, 5027, 0, CURRENT_DATE - 5)
    RETURNING id INTO v_del_unledgered;

    -- Party with pending UPI must NOT show pending UPI as unpaid credit
    INSERT INTO public.parties (code, name, route_id, outstanding_amount, status)
    VALUES ('C000' || v_sap_digits_upi, 'PENDING UPI PARTY', v_route_id, 1000, 'active')
    RETURNING id INTO v_party_upi;

    INSERT INTO public.deliveries (picklist_id, party_id, worker_id, status, total_amount, delivered_amount, collected_amount, delivery_date)
    VALUES (v_picklist_id, v_party_upi, v_worker_id, 'delivered', 1000, 1000, 0, CURRENT_DATE - 5)
    RETURNING id INTO v_del_upi;

    INSERT INTO public.party_financial_ledger (
        party_id, delivery_id, picklist_id, route_id, entry_type, amount, direction, status, reference_id, idempotency_key
    ) VALUES (
        v_party_upi, v_del_upi, v_picklist_id, v_route_id, 'sale', 1000, 'debit', 'valid', 'TEST065', 'sale_065_' || v_del_upi::text
    );

    INSERT INTO public.payments (
        party_id, delivery_id, picklist_id, route_id, worker_id, received_by_worker_id,
        amount, payment_mode, reference_number, status, verification_status, payment_date, idempotency_key
    ) VALUES (
        v_party_upi, v_del_upi, v_picklist_id, v_route_id, v_worker_id, v_worker_id,
        1000, 'upi', 'UTR065-' || substr(gen_random_uuid()::text, 1, 6), 'pending', 'pending_verification', CURRENT_DATE, 'upi_065_' || v_del_upi::text
    );

    v_summary := public.get_parties_outstanding_summary();
    SELECT elem INTO v_aniket_row FROM jsonb_array_elements(v_summary) elem WHERE (elem->>'party_id')::uuid = v_party_unledgered;
    SELECT elem INTO v_upi_row FROM jsonb_array_elements(v_summary) elem WHERE (elem->>'party_id')::uuid = v_party_upi;

    IF COALESCE((v_aniket_row->>'effective_outstanding')::numeric, 0) <> 5027 THEN
        RAISE EXCEPTION 'Test 1a failed: expected effective_outstanding 5027, got %', v_aniket_row->>'effective_outstanding';
    END IF;
    IF COALESCE((v_aniket_row->>'has_incomplete_ledger')::boolean, false) IS NOT TRUE THEN
        RAISE EXCEPTION 'Test 1b failed: expected has_incomplete_ledger = true';
    END IF;
    IF COALESCE((v_upi_row->>'effective_outstanding')::numeric, -1) <> 0 OR COALESCE((v_upi_row->>'pending_upi_amount')::numeric, 0) <> 1000 THEN
        RAISE EXCEPTION 'Test 1c failed: pending UPI should not appear as unpaid credit (got eff=%, pending_upi=%)',
            v_upi_row->>'effective_outstanding', v_upi_row->>'pending_upi_amount';
    END IF;

    -- ── Test 2: Canonical SAP Customer Code Matching ─────────────────────────
    INSERT INTO public.parties (code, name, route_id, outstanding_amount, status)
    VALUES (v_sap_digits, 'ANIKET KIRANA TEST', v_route_id, 0, 'active')
    RETURNING id INTO v_party_dup_raw;

    v_res_1 := public.find_or_create_party_by_sap_code(v_sap_digits, 'ANIKET KIRANA TEST', v_route_id);
    v_res_2 := public.find_or_create_party_by_sap_code('C000' || v_sap_digits, 'ANIKET KIRANA TEST', v_route_id);
    IF (v_res_1->>'id')::uuid <> (v_res_2->>'id')::uuid THEN
        RAISE EXCEPTION 'Test 2a failed: equivalent SAP codes resolved to different identities (% vs %)',
            v_res_1->>'id', v_res_2->>'id';
    END IF;

    IF public.normalize_party_code('CUST-A1') <> 'CUST-A1' THEN
        RAISE EXCEPTION 'Test 2b failed: non-SAP code CUST-A1 should not be altered';
    END IF;

    v_err_caught := false;
    BEGIN
        PERFORM public.find_or_create_party_by_sap_code(v_sap_digits, 'CONFLICTING CUSTOMER NAME', v_route_id);
    EXCEPTION WHEN OTHERS THEN
        v_err_caught := true;
    END;
    IF NOT v_err_caught THEN
        RAISE EXCEPTION 'Test 2c failed: conflicting customer name on existing SAP code was not rejected';
    END IF;

    -- ── Test 3: Idempotent admin_complete_route & Reconciliation Guard ───────
    INSERT INTO public.picklists (picklist_number, route_id, worker_id, date, status, financial_reconciliation_status, total_amount)
    VALUES ('PL065-DISC-' || substr(gen_random_uuid()::text, 1, 6), v_route_id, v_worker_id, CURRENT_DATE, 'pending_reconciliation', 'discrepancy', 0)
    RETURNING id INTO v_picklist_disc_id;

    v_err_caught := false;
    BEGIN
        PERFORM public.admin_complete_route(v_route_id);
    EXCEPTION WHEN OTHERS THEN
        v_err_caught := true;
    END;
    IF NOT v_err_caught THEN
        RAISE EXCEPTION 'Test 3a failed: admin_complete_route bypassed pending_reconciliation discrepancy';
    END IF;

    UPDATE public.picklists
    SET status = 'completed', financial_reconciliation_status = 'reconciled'
    WHERE id = v_picklist_disc_id;

    SELECT COUNT(*) INTO v_cnt_before FROM public.payments WHERE picklist_id = v_picklist_id;
    v_route_res_1 := public.admin_complete_route(v_route_id);
    v_route_res_2 := public.admin_complete_route(v_route_id);
    SELECT COUNT(*) INTO v_cnt_after FROM public.payments WHERE picklist_id = v_picklist_id;

    IF v_cnt_before <> v_cnt_after THEN
        RAISE EXCEPTION 'Test 3b failed: admin_complete_route created payments (% -> %)', v_cnt_before, v_cnt_after;
    END IF;
    IF COALESCE((v_route_res_2->>'already_completed')::boolean, false) IS NOT TRUE THEN
        RAISE EXCEPTION 'Test 3c failed: second admin_complete_route call was not idempotent';
    END IF;

    -- ── Test 4: Worker Cash Approval, Bulk Approval & Auth Enforcement ─────
    INSERT INTO public.picklists (picklist_number, route_id, worker_id, date, status, total_amount)
    VALUES ('PL065-OPEN-' || substr(gen_random_uuid()::text, 1, 6), v_route_id, v_worker_id, CURRENT_DATE, 'in_progress', 500)
    RETURNING id INTO v_picklist_open_id;

    INSERT INTO public.inventory_movements (
        product_id, sku, movement_type, quantity, direction, from_location, to_location,
        picklist_id, route_id, idempotency_key, notes
    )
    SELECT v_prod_id, sku, 'route_load', 100, 'in', 'warehouse', 'vehicle',
           v_picklist_open_id, v_route_id, 'load_065_' || v_picklist_open_id::text, 'Test 065 stock'
    FROM public.products WHERE id = v_prod_id;

    -- Test real Worker context if a worker profile exists in public.profiles
    IF v_worker_uid IS NOT NULL THEN
        INSERT INTO public.deliveries (picklist_id, party_id, worker_id, status, total_amount, delivery_date)
        VALUES (v_picklist_open_id, v_party_upi, v_worker_id, 'pending', 500, CURRENT_DATE)
        RETURNING id INTO v_del_worker;

        INSERT INTO public.delivery_items (delivery_id, product_id, sku, product_name, ordered_qty, free_quantity, rate, amount, ordered_amount)
        SELECT v_del_worker, v_prod_id, sku, name, 5, 0, 100, 500, 500
        FROM public.products WHERE id = v_prod_id
        RETURNING id INTO v_di_worker;

        -- Switch to authenticated Worker JWT context
        PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
        PERFORM set_config('request.jwt.claim.sub', v_worker_uid::text, true);

        v_worker_del_res := public.complete_delivery_with_ledger(
            v_del_worker, v_worker_id,
            jsonb_build_array(jsonb_build_object(
                'delivery_item_id', v_di_worker, 'delivered_qty', 5, 'delivered_free_qty', 0,
                'returned_qty', 0, 'returned_free_qty', 0, 'damaged_qty', 0, 'damaged_free_qty', 0
            )),
            'cash', 500
        );

        SELECT id INTO v_worker_cash_pay_id
        FROM public.payments WHERE delivery_id = v_del_worker ORDER BY created_at DESC LIMIT 1;

        SELECT * INTO v_pay_row FROM public.payments WHERE id = v_worker_cash_pay_id;
        IF v_pay_row.status <> 'pending' OR v_pay_row.verification_status <> 'pending_verification' THEN
            RAISE EXCEPTION 'Test 4a failed: worker cash must be pending/pending_verification, got status=%, verif=%',
                v_pay_row.status, v_pay_row.verification_status;
        END IF;

        -- Worker MUST NOT be able to approve their own payment
        v_err_caught := false;
        BEGIN
            PERFORM public.approve_worker_payment_with_ledger(v_worker_cash_pay_id);
        EXCEPTION WHEN OTHERS THEN
            v_err_caught := true;
        END;
        IF NOT v_err_caught THEN
            RAISE EXCEPTION 'Test 4b failed: worker was allowed to approve own cash payment';
        END IF;

        -- Also test Worker delivery WITH linked SAP invoice (distinct party on v_picklist_open_id)
        INSERT INTO public.invoices (
            invoice_number, picklist_id, party_id, date, total_amount, net_amount, status
        ) VALUES (
            'INV065-' || substr(gen_random_uuid()::text, 1, 6), v_picklist_open_id, v_party_unledgered, CURRENT_DATE, 500, 500, 'pending'
        ) RETURNING id INTO v_inv_worker;

        INSERT INTO public.deliveries (picklist_id, invoice_id, party_id, worker_id, status, total_amount, delivery_date)
        VALUES (v_picklist_open_id, v_inv_worker, v_party_unledgered, v_worker_id, 'pending', 500, CURRENT_DATE)
        RETURNING id INTO v_del_worker_inv;

        INSERT INTO public.delivery_items (delivery_id, product_id, sku, product_name, ordered_qty, free_quantity, rate, amount, ordered_amount)
        SELECT v_del_worker_inv, v_prod_id, sku, name, 5, 0, 100, 500, 500
        FROM public.products WHERE id = v_prod_id
        RETURNING id INTO v_di_worker_inv;

        PERFORM public.complete_delivery_with_ledger(
            v_del_worker_inv, v_worker_id,
            jsonb_build_array(jsonb_build_object(
                'delivery_item_id', v_di_worker_inv, 'delivered_qty', 5, 'delivered_free_qty', 0,
                'returned_qty', 0, 'returned_free_qty', 0, 'damaged_qty', 0, 'damaged_free_qty', 0
            )),
            'cash', 500
        );

        -- Switch back to service_role for Admin approval checks
        PERFORM set_config('request.jwt.claim.role', 'service_role', true);
        PERFORM set_config('request.jwt.claim.sub', '', true);
    END IF;

    INSERT INTO public.payments (
        party_id, delivery_id, picklist_id, route_id, worker_id, received_by_worker_id,
        amount, payment_mode, status, verification_status, payment_date, idempotency_key
    ) VALUES (
        v_party_unledgered, v_del_unledgered, v_picklist_open_id, v_route_id, v_worker_id, v_worker_id,
        200, 'cash', 'pending', 'pending_verification', CURRENT_DATE, 'test_pending_cash_1_' || gen_random_uuid()::text
    ) RETURNING id INTO v_pay_id;

    INSERT INTO public.payments (
        party_id, delivery_id, picklist_id, route_id, worker_id, received_by_worker_id,
        amount, payment_mode, status, verification_status, payment_date, idempotency_key
    ) VALUES (
        v_party_unledgered, v_del_unledgered, v_picklist_open_id, v_route_id, v_worker_id, v_worker_id,
        300, 'cash', 'pending', 'pending_verification', CURRENT_DATE, 'test_pending_cash_2_' || gen_random_uuid()::text
    ) RETURNING id INTO v_pay_id_2;

    -- Bulk approve
    v_bulk_apr := public.approve_worker_payments_bulk(ARRAY[v_pay_id, v_pay_id_2], 'Bulk approved', 'test_admin');
    IF COALESCE((v_bulk_apr->>'approved_count')::int, 0) <> 2 THEN
        RAISE EXCEPTION 'Test 4c failed: expected approved_count=2, got %', v_bulk_apr->>'approved_count';
    END IF;

    -- Duplicate approval must be idempotent
    v_apr_dup := public.approve_worker_payment_with_ledger(v_pay_id, 'test_admin', 'Dup');
    IF COALESCE((v_apr_dup->>'already_approved')::boolean, false) IS NOT TRUE THEN
        RAISE EXCEPTION 'Test 4d failed: duplicate approval did not return already_approved=true';
    END IF;

    -- Rejecting an already-approved cash payment must fail
    v_err_caught := false;
    BEGIN
        PERFORM public.reject_worker_payment_with_ledger(v_pay_id, 'Should fail', 'test_admin');
    EXCEPTION WHEN OTHERS THEN
        v_err_caught := true;
    END;
    IF NOT v_err_caught THEN
        RAISE EXCEPTION 'Test 4e failed: reject_worker_payment_with_ledger allowed rejecting approved cash';
    END IF;

    SELECT * INTO v_pay_row FROM public.payments WHERE id = v_pay_id;
    IF v_pay_row.status <> 'collected' OR v_pay_row.verification_status <> 'verified' THEN
        RAISE EXCEPTION 'Test 4f failed: approved cash status=%, verif=%', v_pay_row.status, v_pay_row.verification_status;
    END IF;

    RAISE NOTICE 'ALL TARGETED 4-FIXES REGRESSION ASSERTIONS PASSED';
END $$;

ROLLBACK;
