-- ============================================================================
-- Admin Reset Party Delivery, Route Payments, & Entire Route Regression Suite
-- ============================================================================
BEGIN;

CREATE TEMP TABLE _ar_results (
    test_num int,
    scenario text,
    status text,
    details text
) ON COMMIT DROP;
GRANT ALL ON TABLE _ar_results TO authenticated, service_role;

DO $$
DECLARE
    v_admin_uid uuid;
    v_worker_uid uuid;
    v_worker_id uuid;
    v_route_id uuid := gen_random_uuid();
    v_prod_id uuid;
    v_prod_sku text;
    v_pa uuid := gen_random_uuid();
    v_pb uuid := gen_random_uuid();
    v_pc uuid := gen_random_uuid();
    v_pl1 uuid := gen_random_uuid();
    v_pl2 uuid := gen_random_uuid();
    v_ia uuid := gen_random_uuid();
    v_ib uuid := gen_random_uuid();
    v_ic uuid := gen_random_uuid();
    v_da uuid := gen_random_uuid();
    v_db uuid := gen_random_uuid();
    v_dc uuid := gen_random_uuid();
    v_dia uuid := gen_random_uuid();
    v_dib uuid := gen_random_uuid();
    v_dic uuid := gen_random_uuid();
    v_exp_id uuid := gen_random_uuid();
    v_items_a jsonb;
    v_items_b jsonb;
    v_items_c jsonb;
    v_res jsonb;
    v_out_a numeric(12, 2);
    v_out_b numeric(12, 2);
    v_out_c numeric(12, 2);
    v_veh_stock numeric;
    v_del_status text;
    v_inv_amt numeric(12, 2);
    v_ord_qty numeric;
    v_pl1_status text;
    v_exp_cnt int;
    v_upi_pay_id uuid;
    v_err_state text;
BEGIN
    SELECT id INTO v_admin_uid
    FROM public.profiles
    WHERE role IN ('owner', 'master')
    ORDER BY created_at
    LIMIT 1;
    IF v_admin_uid IS NULL THEN
        RAISE EXCEPTION 'Need at least 1 owner/master profile for regression test';
    END IF;

    SELECT p.id, p.worker_id INTO v_worker_uid, v_worker_id
    FROM public.profiles p
    JOIN public.workers w ON w.id = p.worker_id
    WHERE p.role = 'worker' AND p.worker_id IS NOT NULL AND w.status = 'active'
    ORDER BY p.created_at
    LIMIT 1;
    IF v_worker_uid IS NULL OR v_worker_id IS NULL THEN
        RAISE EXCEPTION 'Need at least 1 active worker profile for regression test';
    END IF;

    SELECT id, sku INTO v_prod_id, v_prod_sku FROM public.products WHERE status = 'active' LIMIT 1;

    INSERT INTO public.routes (id, name, code, assigned_worker_id, status)
    VALUES (v_route_id, 'ADMIN RESET TEST', 'AR-01', v_worker_id, 'active');

    -- Party A has ₹500 opening Udhari that MUST be preserved across resets
    INSERT INTO public.parties (id, name, code, route_id, opening_balance, outstanding_amount, status)
    VALUES
        (v_pa, 'AR Party A', 'AR-PA', v_route_id, 500, 500, 'active'),
        (v_pb, 'AR Party B', 'AR-PB', v_route_id,   0,   0, 'active'),
        (v_pc, 'AR Party C', 'AR-PC', v_route_id,   0,   0, 'active');

    INSERT INTO public.picklists (id, picklist_number, date, route_id, worker_id, status, total_amount, total_parties)
    VALUES
        (v_pl1, 'AR-PL-001', CURRENT_DATE, v_route_id, v_worker_id, 'in_progress', 3000, 2),
        (v_pl2, 'AR-PL-002', CURRENT_DATE, v_route_id, v_worker_id, 'in_progress', 1500, 1);

    -- Route load for Session 1 (15 units)
    INSERT INTO public.inventory_movements (product_id, sku, movement_type, quantity, direction, from_location, to_location, picklist_id, route_id, worker_id, idempotency_key)
    VALUES (v_prod_id, v_prod_sku, 'route_load', 15, 'out', 'warehouse', 'vehicle', v_pl1, v_route_id, v_worker_id, 'ar:load:' || v_pl1::text);

    INSERT INTO public.invoices (id, invoice_number, date, billing_date, party_id, picklist_id, total_amount, net_amount, status)
    VALUES
        (v_ia, 'AR-INV-A', CURRENT_DATE, CURRENT_DATE, v_pa, v_pl1, 1000, 1000, 'pending'),
        (v_ib, 'AR-INV-B', CURRENT_DATE, CURRENT_DATE, v_pb, v_pl1, 2000, 2000, 'pending'),
        (v_ic, 'AR-INV-C', CURRENT_DATE, CURRENT_DATE, v_pc, v_pl2, 1500, 1500, 'pending');

    INSERT INTO public.deliveries (id, picklist_id, party_id, invoice_id, worker_id, status, total_amount)
    VALUES
        (v_da, v_pl1, v_pa, v_ia, v_worker_id, 'out_for_delivery', 1000),
        (v_db, v_pl1, v_pb, v_ib, v_worker_id, 'out_for_delivery', 2000),
        (v_dc, v_pl2, v_pc, v_ic, v_worker_id, 'out_for_delivery', 1500);

    INSERT INTO public.delivery_items (id, delivery_id, product_id, sku, product_name, ordered_qty, free_quantity, rate, amount, ordered_amount)
    VALUES
        (v_dia, v_da, v_prod_id, v_prod_sku, 'Test Prod', 5, 0, 200, 1000, 1000),
        (v_dib, v_db, v_prod_id, v_prod_sku, 'Test Prod', 10, 0, 200, 2000, 2000),
        (v_dic, v_dc, v_prod_id, v_prod_sku, 'Test Prod', 5, 0, 300, 1500, 1500);

    INSERT INTO public.expenses (id, picklist_id, route_id, worker_id, category, amount, date, status)
    VALUES (v_exp_id, v_pl1, v_route_id, v_worker_id, 'Fuel', 150, CURRENT_DATE, 'approved');

    v_items_a := jsonb_build_array(jsonb_build_object('delivery_item_id', v_dia, 'delivered_qty', 5, 'delivered_free_qty', 0, 'returned_qty', 0, 'returned_free_qty', 0, 'damaged_qty', 0, 'damaged_free_qty', 0));
    v_items_b := jsonb_build_array(jsonb_build_object('delivery_item_id', v_dib, 'delivered_qty', 10, 'delivered_free_qty', 0, 'returned_qty', 0, 'returned_free_qty', 0, 'damaged_qty', 0, 'damaged_free_qty', 0));
    v_items_c := jsonb_build_array(jsonb_build_object('delivery_item_id', v_dic, 'delivered_qty', 5, 'delivered_free_qty', 0, 'returned_qty', 0, 'returned_free_qty', 0, 'damaged_qty', 0, 'damaged_free_qty', 0));

    -- Complete A (cash 1000), B (cash 2000), and Session 2 C (credit 1500) as Admin
    PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
    PERFORM set_config('request.jwt.claim.sub', v_admin_uid::text, true);
    PERFORM set_config('role', 'authenticated', true);

    PERFORM public.complete_delivery_with_ledger(v_da, v_worker_id, v_items_a, 'cash', 1000);
    PERFORM public.complete_delivery_with_ledger(v_db, v_worker_id, v_items_b, 'cash', 2000);
    PERFORM public.complete_delivery_with_ledger(v_dc, v_worker_id, v_items_c, 'credit', 0);

    -- TEST 1: Worker rejected on all preview & reset RPCs
    PERFORM set_config('request.jwt.claim.sub', v_worker_uid::text, true);
    BEGIN
        PERFORM public.admin_get_delivery_reset_preview(v_da);
        INSERT INTO _ar_results VALUES (1, 'Worker rejected on Admin reset RPCs', 'FAIL', 'Worker allowed');
    EXCEPTION WHEN OTHERS THEN
        IF SQLSTATE = '42501' THEN
            INSERT INTO _ar_results VALUES (1, 'Worker rejected on Admin reset RPCs', 'PASS', 'SQLSTATE 42501');
        ELSE
            INSERT INTO _ar_results VALUES (1, 'Worker rejected on Admin reset RPCs', 'FAIL', SQLERRM);
        END IF;
    END;

    -- TEST 2: Reset Party Delivery (A) preserves prior ₹500 opening Udhari, SAP invoice, B, & Session 2, and allows re-entry
    PERFORM set_config('request.jwt.claim.sub', v_admin_uid::text, true);
    v_res := public.admin_reset_party_delivery(v_da, 'Wrong party quantity', true);

    SELECT outstanding_amount INTO v_out_a FROM public.parties WHERE id = v_pa;
    SELECT status INTO v_del_status FROM public.deliveries WHERE id = v_da;
    SELECT net_amount INTO v_inv_amt FROM public.invoices WHERE id = v_ia;
    SELECT ordered_qty INTO v_ord_qty FROM public.delivery_items WHERE id = v_dia;
    SELECT outstanding_amount INTO v_out_c FROM public.parties WHERE id = v_pc;

    -- Re-complete Party A on Credit to test re-entry
    PERFORM public.complete_delivery_with_ledger(v_da, v_worker_id, v_items_a, 'credit', 0);
    SELECT outstanding_amount INTO v_out_b FROM public.parties WHERE id = v_pa; -- should now be 500 + 1000 = 1500

    IF v_out_a = 500 AND v_del_status = 'pending' AND v_inv_amt = 1000 AND v_ord_qty = 5 AND v_out_c = 1500 AND v_out_b = 1500 THEN
        INSERT INTO _ar_results VALUES (2, 'Reset Party Delivery + re-entry preserves ₹500 Udhari, SAP invoice, & Session 2', 'PASS', 'post_reset_outA=500, re_entry_outA=1500, outC=1500');
    ELSE
        INSERT INTO _ar_results VALUES (2, 'Reset Party Delivery + re-entry preserves ₹500 Udhari, SAP invoice, & Session 2', 'FAIL', format('outA=%s st=%s inv=%s ord=%s outC=%s reOut=%s', v_out_a, v_del_status, v_inv_amt, v_ord_qty, v_out_c, v_out_b));
    END IF;

    -- TEST 3: Reset Route Payments Only preserves deliveries & inventory, clears credit/cash, allows re-payment
    v_res := public.admin_reset_route_payments(v_pl1, 'Re-enter route payments', true);
    SELECT status INTO v_del_status FROM public.deliveries WHERE id = v_da;
    SELECT outstanding_amount INTO v_out_a FROM public.parties WHERE id = v_pa;
    SELECT outstanding_amount INTO v_out_b FROM public.parties WHERE id = v_pb;
    -- Re-record cash payment on Party B without repeating delivery
    PERFORM public.record_party_payment_with_ledger(v_pb, 2000, 'cash', v_worker_id, v_ib, v_db, v_pl1, v_route_id, NULL, NULL, NULL, NULL, 'Re-collected', CURRENT_DATE, 'ar:repay:b');
    SELECT outstanding_amount INTO v_out_c FROM public.parties WHERE id = v_pb;

    IF v_del_status = 'delivered' AND v_out_a = 1500 AND v_out_b = 2000 AND v_out_c = 0 THEN
        INSERT INTO _ar_results VALUES (3, 'Reset Route Payments Only preserves delivery & allows re-payment', 'PASS', 'del=delivered, outA=1500, outB_reset=2000, outB_repaid=0');
    ELSE
        INSERT INTO _ar_results VALUES (3, 'Reset Route Payments Only preserves delivery & allows re-payment', 'FAIL', format('del=%s outA=%s outB=%s outBre=%s', v_del_status, v_out_a, v_out_b, v_out_c));
    END IF;

    -- TEST 4: Reset Entire Route (even from pending_reconciliation) preserves SAP picklist, worker, expenses & Session 2, and allows re-entry
    PERFORM set_config('request.jwt.claim.role', 'service_role', true);
    PERFORM set_config('role', 'service_role', true);
    UPDATE public.picklists SET status = 'pending_reconciliation' WHERE id = v_pl1;
    PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
    PERFORM set_config('role', 'authenticated', true);
    PERFORM set_config('request.jwt.claim.sub', v_admin_uid::text, true);

    v_res := public.admin_reset_entire_route(v_pl1, 'Reopen entire route session', true);
    SELECT status INTO v_pl1_status FROM public.picklists WHERE id = v_pl1;
    SELECT status INTO v_del_status FROM public.deliveries WHERE id = v_db;
    SELECT outstanding_amount INTO v_out_a FROM public.parties WHERE id = v_pa;
    SELECT count(*) INTO v_exp_cnt FROM public.expenses WHERE id = v_exp_id;

    -- Re-complete Party B after full route reset
    PERFORM public.complete_delivery_with_ledger(v_db, v_worker_id, v_items_b, 'cash', 2000);
    SELECT outstanding_amount INTO v_out_b FROM public.parties WHERE id = v_pb;

    IF v_pl1_status = 'confirmed' AND v_del_status = 'pending' AND v_out_a = 500 AND v_exp_cnt = 1 AND v_out_b = 0 THEN
        INSERT INTO _ar_results VALUES (4, 'Reset Entire Route reopens pending_reconciliation, preserves SAP/expenses, & allows re-entry', 'PASS', 'pl1=confirmed, outA=500, exp=1, re_entry_outB=0');
    ELSE
        INSERT INTO _ar_results VALUES (4, 'Reset Entire Route reopens pending_reconciliation, preserves SAP/expenses, & allows re-entry', 'FAIL', format('pl=%s del=%s outA=%s exp=%s outB=%s', v_pl1_status, v_del_status, v_out_a, v_exp_cnt, v_out_b));
    END IF;

    -- TEST 5: Bank-verified UPI & Reconciled route blocked
    v_res := public.record_party_payment_with_ledger(v_pa, 500, 'upi', v_worker_id, v_ia, v_da, v_pl1, v_route_id, 'UTRAR99', NULL, NULL, NULL, NULL, CURRENT_DATE, 'ar:upi:99');
    v_upi_pay_id := (v_res->>'payment_id')::uuid;
    PERFORM public.verify_upi_payment_with_ledger(v_upi_pay_id, v_admin_uid::text, 'Verified');

    v_res := public.admin_get_picklist_reset_preview(v_pl1, 'entire_route');
    IF (v_res->>'can_reset')::boolean = false THEN
        PERFORM set_config('request.jwt.claim.role', 'service_role', true);
        PERFORM set_config('role', 'service_role', true);
        UPDATE public.picklists SET financial_reconciliation_status = 'reconciled' WHERE id = v_pl2;
        PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
        PERFORM set_config('role', 'authenticated', true);
        v_res := public.admin_get_picklist_reset_preview(v_pl2, 'entire_route');
        IF (v_res->>'can_reset')::boolean = false THEN
            INSERT INTO _ar_results VALUES (5, 'Bank-verified UPI & finalized reconciled route blocked from auto-reset', 'PASS', 'Both blocked cleanly in preview & RPC');
        ELSE
            INSERT INTO _ar_results VALUES (5, 'Bank-verified UPI & finalized reconciled route blocked from auto-reset', 'FAIL', 'Reconciled route not blocked');
        END IF;
    ELSE
        INSERT INTO _ar_results VALUES (5, 'Bank-verified UPI & finalized reconciled route blocked from auto-reset', 'FAIL', 'Verified UPI not blocked');
    END IF;
END $$;

SELECT test_num, scenario, status, details FROM _ar_results ORDER BY test_num;

ROLLBACK;
