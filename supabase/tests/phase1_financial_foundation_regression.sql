-- ============================================================================
-- DistroTrack v2 — Phase 1: Actual PostgreSQL Financial Regression Suite
-- File: supabase/tests/phase1_financial_foundation_regression.sql
-- ============================================================================
-- Run inside an isolated local/staging PostgreSQL database after applying 051:
--   psql "$STAGING_DB_URL" -v ON_ERROR_STOP=1 -f supabase/tests/phase1_financial_foundation_regression.sql
--
-- Covers all 30 scenarios inside BEGIN ... ROLLBACK (zero persistent writes).
-- Note: Cross-connection lock concurrency tests (concurrent duplicate UTR &
-- concurrent Admin/Worker transactions) require 2 parallel psql sessions; see
-- companion concurrency SQL snippet at the bottom of this file.
-- ============================================================================

BEGIN;

CREATE TEMPORARY TABLE _p1_test_results (
    test_num INT PRIMARY KEY,
    scenario TEXT NOT NULL,
    status TEXT NOT NULL,
    details TEXT
);
GRANT ALL ON TABLE _p1_test_results TO PUBLIC;

CREATE OR REPLACE FUNCTION _p1_record(p_num INT, p_name TEXT, p_ok BOOLEAN, p_det TEXT)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
AS $$
BEGIN
    INSERT INTO _p1_test_results(test_num, scenario, status, details)
    VALUES (p_num, p_name, CASE WHEN p_ok THEN 'PASS' ELSE 'FAIL' END, p_det);
END;
$$;
GRANT EXECUTE ON FUNCTION _p1_record(INT, TEXT, BOOLEAN, TEXT) TO PUBLIC;

DO $$
DECLARE
    v_admin_uid uuid;
    v_worker_a_uid uuid;
    v_worker_b_uid uuid;
    v_worker_a_id uuid;
    v_worker_b_id uuid;
    v_route_id uuid;
    v_other_route_id uuid;
    v_prod_id uuid;
    v_picklist_id uuid;
    v_closed_pl_id uuid;
    v_multi_pl_id uuid;

    -- Isolated parties
    v_party_1 uuid; v_party_2 uuid; v_party_3 uuid; v_party_4 uuid;
    v_party_5 uuid; v_party_6 uuid; v_party_11 uuid; v_party_14 uuid;
    v_party_16 uuid; v_party_outside uuid; v_party_hist uuid; v_party_free uuid;
    v_party_invdir uuid; v_party_adminpre uuid; v_party_multi uuid;

    -- Deliveries, items, invoices
    v_del_1 uuid; v_di_1 uuid; v_inv_1 uuid;
    v_del_2 uuid; v_di_2 uuid; v_inv_2 uuid;
    v_del_3 uuid; v_di_3 uuid; v_inv_3 uuid;
    v_del_4 uuid; v_di_4 uuid; v_inv_4 uuid;
    v_del_5 uuid; v_di_5 uuid; v_inv_5 uuid;
    v_del_6 uuid; v_di_6 uuid; v_inv_6 uuid;
    v_del_7 uuid; v_di_7 uuid; v_inv_7 uuid;
    v_del_8 uuid; v_di_8 uuid; v_inv_8 uuid;
    v_del_11 uuid; v_di_11 uuid; v_inv_11 uuid;
    v_del_13 uuid; v_inv_13 uuid;
    v_del_16 uuid; v_di_16 uuid; v_inv_16 uuid;
    v_del_dup uuid; v_di_dup uuid; v_di_dup2 uuid; v_inv_dup uuid;
    v_del_free uuid; v_di_free uuid; v_inv_free uuid;
    v_del_zero uuid; v_inv_zero uuid;
    v_del_closed uuid; v_di_closed uuid; v_inv_closed uuid;
    v_del_pre uuid; v_di_pre uuid; v_inv_pre uuid;
    v_inv_direct uuid;
    v_del_multi1 uuid; v_del_multi2 uuid; v_inv_multi1 uuid; v_inv_multi2 uuid;
    v_del_hist_miss uuid;

    v_res jsonb;
    v_res2 jsonb;
    v_pay_id uuid;
    v_pay_upi_id uuid;
    v_pay_upi_ver_id uuid;
    v_pay_bogus_credit uuid;
    v_caught boolean;
    v_cnt int;
    v_cnt2 int;
    v_num numeric;
    v_stock jsonb;
BEGIN
    SELECT id INTO v_admin_uid FROM public.profiles WHERE role IN ('owner', 'master') LIMIT 1;
    SELECT p.id, p.worker_id INTO v_worker_a_uid, v_worker_a_id
    FROM public.profiles p WHERE p.role = 'worker' AND p.worker_id IS NOT NULL LIMIT 1;
    SELECT p.id, p.worker_id INTO v_worker_b_uid, v_worker_b_id
    FROM public.profiles p WHERE p.role = 'worker' AND p.worker_id IS NOT NULL AND p.id <> v_worker_a_uid LIMIT 1;

    IF v_admin_uid IS NULL OR v_worker_a_uid IS NULL OR v_worker_a_id IS NULL THEN
        RAISE EXCEPTION 'Sandbox requires at least 1 owner/master profile and 1 worker profile in public.profiles';
    END IF;
    IF v_worker_b_id IS NULL THEN
        INSERT INTO public.workers (name, status) VALUES ('P1 Test Worker B', 'active') RETURNING id INTO v_worker_b_id;
    END IF;

    -- Seed isolated routes, product, and picklists
    INSERT INTO public.routes (name, code, assigned_worker_id, status)
    VALUES ('P1 Route A', 'P1-RTA-' || substr(gen_random_uuid()::text, 1, 6), v_worker_a_id, 'active')
    RETURNING id INTO v_route_id;

    INSERT INTO public.routes (name, code, assigned_worker_id, status)
    VALUES ('P1 Route B', 'P1-RTB-' || substr(gen_random_uuid()::text, 1, 6), v_worker_b_id, 'active')
    RETURNING id INTO v_other_route_id;

    INSERT INTO public.products (sku, name, rate, mrp, uom, status)
    VALUES ('P1-SKU-' || substr(gen_random_uuid()::text, 1, 6), 'P1 Test Biscuits', 1000, 1200, 'DOZ', 'active')
    RETURNING id INTO v_prod_id;

    INSERT INTO public.picklists (picklist_number, date, route_id, worker_id, status, total_amount, total_parties)
    VALUES ('P1-PL-' || substr(gen_random_uuid()::text, 1, 6), CURRENT_DATE, v_route_id, v_worker_a_id, 'in_progress', 150000, 0)
    RETURNING id INTO v_picklist_id;

    INSERT INTO public.inventory_movements (
        product_id, sku, movement_type, quantity, direction, from_location, to_location,
        picklist_id, route_id, idempotency_key, notes
    )
    SELECT v_prod_id, sku, 'route_load', 1000, 'in', 'warehouse', 'vehicle',
           v_picklist_id, v_route_id, 'p1_test_load:' || v_picklist_id::text, 'Phase 1 stock'
    FROM public.products WHERE id = v_prod_id;

    -- Parties
    INSERT INTO public.parties (code, name, route_id, opening_balance, outstanding_amount)
    VALUES ('P1-C1-' || substr(gen_random_uuid()::text, 1, 6), 'Cash Party', v_route_id, 0, 0) RETURNING id INTO v_party_1;
    INSERT INTO public.parties (code, name, route_id, opening_balance, outstanding_amount)
    VALUES ('P1-C2-' || substr(gen_random_uuid()::text, 1, 6), 'Credit Party', v_route_id, 0, 0) RETURNING id INTO v_party_2;
    INSERT INTO public.parties (code, name, route_id, opening_balance, outstanding_amount)
    VALUES ('P1-C3-' || substr(gen_random_uuid()::text, 1, 6), 'Partial Party', v_route_id, 0, 0) RETURNING id INTO v_party_3;
    INSERT INTO public.parties (code, name, route_id, opening_balance, outstanding_amount)
    VALUES ('P1-C4-' || substr(gen_random_uuid()::text, 1, 6), 'Pending Chq Party', v_route_id, 0, 0) RETURNING id INTO v_party_4;
    INSERT INTO public.parties (code, name, route_id, opening_balance, outstanding_amount)
    VALUES ('P1-C5-' || substr(gen_random_uuid()::text, 1, 6), 'Clear Chq Party', v_route_id, 0, 0) RETURNING id INTO v_party_5;
    INSERT INTO public.parties (code, name, route_id, opening_balance, outstanding_amount)
    VALUES ('P1-C6-' || substr(gen_random_uuid()::text, 1, 6), 'Bounce Chq Party', v_route_id, 0, 0) RETURNING id INTO v_party_6;
    INSERT INTO public.parties (code, name, route_id, opening_balance, outstanding_amount)
    VALUES ('P1-C11-' || substr(gen_random_uuid()::text, 1, 6), 'Admin Coll Party', v_route_id, 0, 0) RETURNING id INTO v_party_11;
    INSERT INTO public.parties (code, name, route_id, opening_balance, outstanding_amount)
    VALUES ('P1-C14-' || substr(gen_random_uuid()::text, 1, 6), 'Opening Bal Party', v_route_id, 5000, 5000) RETURNING id INTO v_party_14;
    INSERT INTO public.parties (code, name, route_id, opening_balance, outstanding_amount)
    VALUES ('P1-C16-' || substr(gen_random_uuid()::text, 1, 6), 'Split Partial Party', v_route_id, 0, 0) RETURNING id INTO v_party_16;
    INSERT INTO public.parties (code, name, route_id, opening_balance, outstanding_amount)
    VALUES ('P1-OUT-' || substr(gen_random_uuid()::text, 1, 6), 'Outside Route Party', v_other_route_id, 10000, 10000) RETURNING id INTO v_party_outside;
    INSERT INTO public.parties (code, name, route_id, opening_balance, outstanding_amount)
    VALUES ('P1-HIST-' || substr(gen_random_uuid()::text, 1, 6), 'Incomplete Hist Party', v_route_id, 0, 8000) RETURNING id INTO v_party_hist;
    INSERT INTO public.parties (code, name, route_id, opening_balance, outstanding_amount)
    VALUES ('P1-FREE-' || substr(gen_random_uuid()::text, 1, 6), 'Free Qty Party', v_route_id, 0, 0) RETURNING id INTO v_party_free;
    INSERT INTO public.parties (code, name, route_id, opening_balance, outstanding_amount)
    VALUES ('P1-INVD-' || substr(gen_random_uuid()::text, 1, 6), 'Direct Inv Party', v_route_id, 0, 0) RETURNING id INTO v_party_invdir;
    INSERT INTO public.parties (code, name, route_id, opening_balance, outstanding_amount)
    VALUES ('P1-ADMPRE-' || substr(gen_random_uuid()::text, 1, 6), 'Admin PrePay Party', v_route_id, 0, 0) RETURNING id INTO v_party_adminpre;
    INSERT INTO public.parties (code, name, route_id, opening_balance, outstanding_amount)
    VALUES ('P1-MULTI-' || substr(gen_random_uuid()::text, 1, 6), 'Multi Inv Party', v_route_id, 0, 0) RETURNING id INTO v_party_multi;

    -- Deliveries for Scenarios 1..16
    INSERT INTO public.invoices (invoice_number, picklist_id, party_id, total_amount, net_amount, status)
    VALUES ('P1-I1-' || substr(gen_random_uuid()::text, 1, 6), v_picklist_id, v_party_1, 10000, 10000, 'pending') RETURNING id INTO v_inv_1;
    INSERT INTO public.deliveries (picklist_id, party_id, worker_id, invoice_id, status, delivery_date, total_amount)
    VALUES (v_picklist_id, v_party_1, v_worker_a_id, v_inv_1, 'pending', CURRENT_DATE, 10000) RETURNING id INTO v_del_1;
    INSERT INTO public.delivery_items (delivery_id, product_id, sku, product_name, ordered_qty, rate, amount)
    SELECT v_del_1, id, sku, name, 10, 1000, 10000 FROM public.products WHERE id = v_prod_id RETURNING id INTO v_di_1;

    INSERT INTO public.invoices (invoice_number, picklist_id, party_id, total_amount, net_amount, status)
    VALUES ('P1-I2-' || substr(gen_random_uuid()::text, 1, 6), v_picklist_id, v_party_2, 10000, 10000, 'pending') RETURNING id INTO v_inv_2;
    INSERT INTO public.deliveries (picklist_id, party_id, worker_id, invoice_id, status, delivery_date, total_amount)
    VALUES (v_picklist_id, v_party_2, v_worker_a_id, v_inv_2, 'pending', CURRENT_DATE, 10000) RETURNING id INTO v_del_2;
    INSERT INTO public.delivery_items (delivery_id, product_id, sku, product_name, ordered_qty, rate, amount)
    SELECT v_del_2, id, sku, name, 10, 1000, 10000 FROM public.products WHERE id = v_prod_id RETURNING id INTO v_di_2;

    INSERT INTO public.invoices (invoice_number, picklist_id, party_id, total_amount, net_amount, status)
    VALUES ('P1-I3-' || substr(gen_random_uuid()::text, 1, 6), v_picklist_id, v_party_3, 10000, 10000, 'pending') RETURNING id INTO v_inv_3;
    INSERT INTO public.deliveries (picklist_id, party_id, worker_id, invoice_id, status, delivery_date, total_amount)
    VALUES (v_picklist_id, v_party_3, v_worker_a_id, v_inv_3, 'pending', CURRENT_DATE, 10000) RETURNING id INTO v_del_3;
    INSERT INTO public.delivery_items (delivery_id, product_id, sku, product_name, ordered_qty, rate, amount)
    SELECT v_del_3, id, sku, name, 10, 1000, 10000 FROM public.products WHERE id = v_prod_id RETURNING id INTO v_di_3;

    INSERT INTO public.invoices (invoice_number, picklist_id, party_id, total_amount, net_amount, status)
    VALUES ('P1-I4-' || substr(gen_random_uuid()::text, 1, 6), v_picklist_id, v_party_4, 10000, 10000, 'pending') RETURNING id INTO v_inv_4;
    INSERT INTO public.deliveries (picklist_id, party_id, worker_id, invoice_id, status, delivery_date, total_amount)
    VALUES (v_picklist_id, v_party_4, v_worker_a_id, v_inv_4, 'pending', CURRENT_DATE, 10000) RETURNING id INTO v_del_4;
    INSERT INTO public.delivery_items (delivery_id, product_id, sku, product_name, ordered_qty, rate, amount)
    SELECT v_del_4, id, sku, name, 10, 1000, 10000 FROM public.products WHERE id = v_prod_id RETURNING id INTO v_di_4;

    INSERT INTO public.invoices (invoice_number, picklist_id, party_id, total_amount, net_amount, status)
    VALUES ('P1-I5-' || substr(gen_random_uuid()::text, 1, 6), v_picklist_id, v_party_5, 10000, 10000, 'pending') RETURNING id INTO v_inv_5;
    INSERT INTO public.deliveries (picklist_id, party_id, worker_id, invoice_id, status, delivery_date, total_amount)
    VALUES (v_picklist_id, v_party_5, v_worker_a_id, v_inv_5, 'pending', CURRENT_DATE, 10000) RETURNING id INTO v_del_5;
    INSERT INTO public.delivery_items (delivery_id, product_id, sku, product_name, ordered_qty, rate, amount)
    SELECT v_del_5, id, sku, name, 10, 1000, 10000 FROM public.products WHERE id = v_prod_id RETURNING id INTO v_di_5;

    INSERT INTO public.invoices (invoice_number, picklist_id, party_id, total_amount, net_amount, status)
    VALUES ('P1-I6-' || substr(gen_random_uuid()::text, 1, 6), v_picklist_id, v_party_6, 10000, 10000, 'pending') RETURNING id INTO v_inv_6;
    INSERT INTO public.deliveries (picklist_id, party_id, worker_id, invoice_id, status, delivery_date, total_amount)
    VALUES (v_picklist_id, v_party_6, v_worker_a_id, v_inv_6, 'pending', CURRENT_DATE, 10000) RETURNING id INTO v_del_6;
    INSERT INTO public.delivery_items (delivery_id, product_id, sku, product_name, ordered_qty, rate, amount)
    SELECT v_del_6, id, sku, name, 10, 1000, 10000 FROM public.products WHERE id = v_prod_id RETURNING id INTO v_di_6;

    INSERT INTO public.invoices (invoice_number, picklist_id, party_id, total_amount, net_amount, status)
    VALUES ('P1-I7-' || substr(gen_random_uuid()::text, 1, 6), v_picklist_id, v_party_1, 10000, 10000, 'pending') RETURNING id INTO v_inv_7;
    INSERT INTO public.deliveries (picklist_id, party_id, worker_id, invoice_id, status, delivery_date, total_amount)
    VALUES (v_picklist_id, v_party_1, v_worker_a_id, v_inv_7, 'pending', CURRENT_DATE, 10000) RETURNING id INTO v_del_7;
    INSERT INTO public.delivery_items (delivery_id, product_id, sku, product_name, ordered_qty, rate, amount)
    SELECT v_del_7, id, sku, name, 10, 1000, 10000 FROM public.products WHERE id = v_prod_id RETURNING id INTO v_di_7;

    INSERT INTO public.invoices (invoice_number, picklist_id, party_id, total_amount, net_amount, status)
    VALUES ('P1-I8-' || substr(gen_random_uuid()::text, 1, 6), v_picklist_id, v_party_2, 10000, 10000, 'pending') RETURNING id INTO v_inv_8;
    INSERT INTO public.deliveries (picklist_id, party_id, worker_id, invoice_id, status, delivery_date, total_amount)
    VALUES (v_picklist_id, v_party_2, v_worker_a_id, v_inv_8, 'pending', CURRENT_DATE, 10000) RETURNING id INTO v_del_8;
    INSERT INTO public.delivery_items (delivery_id, product_id, sku, product_name, ordered_qty, rate, amount)
    SELECT v_del_8, id, sku, name, 10, 1000, 10000 FROM public.products WHERE id = v_prod_id RETURNING id INTO v_di_8;

    INSERT INTO public.invoices (invoice_number, picklist_id, party_id, total_amount, net_amount, status)
    VALUES ('P1-I11-' || substr(gen_random_uuid()::text, 1, 6), v_picklist_id, v_party_11, 10000, 10000, 'pending') RETURNING id INTO v_inv_11;
    INSERT INTO public.deliveries (picklist_id, party_id, worker_id, invoice_id, status, delivery_date, total_amount)
    VALUES (v_picklist_id, v_party_11, v_worker_a_id, v_inv_11, 'pending', CURRENT_DATE, 10000) RETURNING id INTO v_del_11;
    INSERT INTO public.delivery_items (delivery_id, product_id, sku, product_name, ordered_qty, rate, amount)
    SELECT v_del_11, id, sku, name, 10, 1000, 10000 FROM public.products WHERE id = v_prod_id RETURNING id INTO v_di_11;

    INSERT INTO public.invoices (invoice_number, picklist_id, party_id, total_amount, net_amount, status)
    VALUES ('P1-I13-' || substr(gen_random_uuid()::text, 1, 6), v_picklist_id, v_party_1, 10000, 10000, 'pending') RETURNING id INTO v_inv_13;
    INSERT INTO public.deliveries (picklist_id, party_id, worker_id, invoice_id, status, delivery_date, total_amount)
    VALUES (v_picklist_id, v_party_1, v_worker_a_id, v_inv_13, 'cancelled', CURRENT_DATE, 10000) RETURNING id INTO v_del_13;

    INSERT INTO public.invoices (invoice_number, picklist_id, party_id, total_amount, net_amount, status)
    VALUES ('P1-I16-' || substr(gen_random_uuid()::text, 1, 6), v_picklist_id, v_party_16, 10000, 10000, 'pending') RETURNING id INTO v_inv_16;
    INSERT INTO public.deliveries (picklist_id, party_id, worker_id, invoice_id, status, delivery_date, total_amount)
    VALUES (v_picklist_id, v_party_16, v_worker_a_id, v_inv_16, 'pending', CURRENT_DATE, 10000) RETURNING id INTO v_del_16;
    INSERT INTO public.delivery_items (delivery_id, product_id, sku, product_name, ordered_qty, rate, amount)
    SELECT v_del_16, id, sku, name, 10, 1000, 10000 FROM public.products WHERE id = v_prod_id RETURNING id INTO v_di_16;

    -- ── Execute Scenarios 1..16 ──────────────────────────────────────────────
    PERFORM set_config('role', 'authenticated', true);
    PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
    PERFORM set_config('request.jwt.claim.sub', v_worker_a_uid::text, true);

    -- 1. Full cash
    v_res := public.complete_delivery_with_ledger(
        v_del_1, v_worker_a_id,
        jsonb_build_array(jsonb_build_object('delivery_item_id', v_di_1, 'delivered_qty', 10, 'delivered_free_qty', 0, 'returned_qty', 0, 'returned_free_qty', 0, 'damaged_qty', 0, 'damaged_free_qty', 0)),
        'cash', 10000
    );
    PERFORM _p1_record(1, '10,000 full cash payment',
        (v_res->>'status' = 'delivered') AND ((v_res->>'collected_amount')::numeric = 10000) AND ((SELECT status FROM public.invoices WHERE id = v_inv_1) = 'paid') AND (public.get_party_outstanding(v_party_1) = 0),
        'Delivered=10000, Collected=10000, Invoice=paid, Outstanding=0'
    );

    -- 2. Full credit invoice with 0 collection
    v_res := public.complete_delivery_with_ledger(
        v_del_2, v_worker_a_id,
        jsonb_build_array(jsonb_build_object('delivery_item_id', v_di_2, 'delivered_qty', 10, 'delivered_free_qty', 0, 'returned_qty', 0, 'returned_free_qty', 0, 'damaged_qty', 0, 'damaged_free_qty', 0)),
        'credit', 10000
    );
    v_caught := false;
    BEGIN
        PERFORM public.record_party_payment_with_ledger(v_party_2, 10000, 'credit', NULL, v_inv_2, v_del_2);
    EXCEPTION WHEN OTHERS THEN v_caught := true;
    END;
    PERFORM _p1_record(2, '10,000 full credit invoice with zero collection',
        v_caught AND (SELECT COUNT(*) FROM public.payments WHERE delivery_id = v_del_2) = 0 AND ((v_res->>'collected_amount')::numeric = 0) AND ((SELECT status FROM public.invoices WHERE id = v_inv_2) = 'delivered') AND (public.get_party_outstanding(v_party_2) = 10000),
        '0 payment rows created, invoice=delivered, outstanding=10000, credit payment RPC rejected'
    );

    -- 3. 4,000 cash + 6,000 outstanding
    v_res := public.complete_delivery_with_ledger(
        v_del_3, v_worker_a_id,
        jsonb_build_array(jsonb_build_object('delivery_item_id', v_di_3, 'delivered_qty', 10, 'delivered_free_qty', 0, 'returned_qty', 0, 'returned_free_qty', 0, 'damaged_qty', 0, 'damaged_free_qty', 0)),
        'cash', 4000
    );
    PERFORM _p1_record(3, '10,000 invoice with 4,000 cash and 6,000 outstanding',
        ((v_res->>'collected_amount')::numeric = 4000) AND ((SELECT status FROM public.invoices WHERE id = v_inv_3) = 'partial') AND ((SELECT is_explicit_credit FROM public.deliveries WHERE id = v_del_3) = false) AND (public.get_party_outstanding(v_party_3) = 6000),
        'Collected=4000, Outstanding=6000, Invoice=partial, is_explicit_credit=false'
    );

    -- 4. Cheque pending
    v_res := public.complete_delivery_with_ledger(
        v_del_4, v_worker_a_id,
        jsonb_build_array(jsonb_build_object('delivery_item_id', v_di_4, 'delivered_qty', 10, 'delivered_free_qty', 0, 'returned_qty', 0, 'returned_free_qty', 0, 'damaged_qty', 0, 'damaged_free_qty', 0)),
        'cheque', 10000, NULL, 'CHQ-P1-004', CURRENT_DATE, 'HDFC'
    );
    PERFORM _p1_record(4, 'Cheque received but not cleared',
        ((v_res->>'collected_amount')::numeric = 0) AND ((SELECT status FROM public.invoices WHERE id = v_inv_4) = 'delivered') AND (public.get_party_outstanding(v_party_4) = 10000),
        'Pending cheque keeps collected=0, invoice=delivered, outstanding=10000'
    );

    -- 5 & 17. Cleared cheque + repeated clearance idempotency
    PERFORM public.complete_delivery_with_ledger(
        v_del_5, v_worker_a_id,
        jsonb_build_array(jsonb_build_object('delivery_item_id', v_di_5, 'delivered_qty', 10, 'delivered_free_qty', 0, 'returned_qty', 0, 'returned_free_qty', 0, 'damaged_qty', 0, 'damaged_free_qty', 0)),
        'cheque', 10000, NULL, 'CHQ-P1-005', CURRENT_DATE, 'SBI'
    );
    PERFORM set_config('request.jwt.claim.sub', v_admin_uid::text, true);
    SELECT id INTO v_pay_id FROM public.payments WHERE delivery_id = v_del_5;
    v_res := public.update_cheque_status(v_pay_id, 'cleared', v_admin_uid::text, 'Cleared');
    v_res2 := public.update_cheque_status(v_pay_id, 'cleared', v_admin_uid::text, 'Repeat clear');
    SELECT COUNT(*) INTO v_cnt FROM public.party_financial_ledger WHERE payment_id = v_pay_id AND entry_type = 'payment' AND status = 'valid';
    PERFORM _p1_record(5, 'Cleared cheque (incl. repeated clearance check)',
        ((v_res->>'new_status') = 'cleared') AND ((v_res2->>'already_in_status')::boolean = true) AND v_cnt = 1 AND ((SELECT collected_amount FROM public.deliveries WHERE id = v_del_5) = 10000) AND ((SELECT status FROM public.invoices WHERE id = v_inv_5) = 'paid') AND (public.get_party_outstanding(v_party_5) = 0),
        'Single credit entry on clear, idempotent on repeat, collected=10000, invoice=paid'
    );

    -- 6. Bounced cheque
    PERFORM set_config('request.jwt.claim.sub', v_worker_a_uid::text, true);
    PERFORM public.complete_delivery_with_ledger(
        v_del_6, v_worker_a_id,
        jsonb_build_array(jsonb_build_object('delivery_item_id', v_di_6, 'delivered_qty', 10, 'delivered_free_qty', 0, 'returned_qty', 0, 'returned_free_qty', 0, 'damaged_qty', 0, 'damaged_free_qty', 0)),
        'cheque', 10000, NULL, 'CHQ-P1-006', CURRENT_DATE, 'ICICI'
    );
    PERFORM set_config('request.jwt.claim.sub', v_admin_uid::text, true);
    SELECT id INTO v_pay_id FROM public.payments WHERE delivery_id = v_del_6;
    v_res := public.update_cheque_status(v_pay_id, 'bounced', v_admin_uid::text, 'NSF');
    PERFORM _p1_record(6, 'Bounced cheque',
        ((v_res->>'new_status') = 'bounced') AND ((SELECT collected_amount FROM public.deliveries WHERE id = v_del_6) = 0) AND (public.get_party_outstanding(v_party_6) = 10000),
        'Bounced cheque keeps collected=0, outstanding=10000'
    );

    -- 7. Online payment without UTR rejected
    PERFORM set_config('request.jwt.claim.sub', v_worker_a_uid::text, true);
    v_caught := false;
    BEGIN
        PERFORM public.complete_delivery_with_ledger(
            v_del_7, v_worker_a_id,
            jsonb_build_array(jsonb_build_object('delivery_item_id', v_di_7, 'delivered_qty', 10, 'delivered_free_qty', 0, 'returned_qty', 0, 'returned_free_qty', 0, 'damaged_qty', 0, 'damaged_free_qty', 0)),
            'upi', 10000, '   ', NULL, NULL, NULL, 'UPI Ref: notes-only'
        );
    EXCEPTION WHEN OTHERS THEN v_caught := true;
    END;
    PERFORM _p1_record(7, 'Online payment without UTR rejected', v_caught, 'Blank UTR rejected');

    -- 8 & 17. Online payment transitions: pending -> verified (single credit) AND pending/verified -> rejected
    v_res := public.complete_delivery_with_ledger(
        v_del_7, v_worker_a_id,
        jsonb_build_array(jsonb_build_object('delivery_item_id', v_di_7, 'delivered_qty', 10, 'delivered_free_qty', 0, 'returned_qty', 0, 'returned_free_qty', 0, 'damaged_qty', 0, 'damaged_free_qty', 0)),
        'upi', 10000, 'UTR-P1-008'
    );
    SELECT id INTO v_pay_upi_id FROM public.payments WHERE delivery_id = v_del_7;
    -- Pending UPI must NOT reduce outstanding or count as collected yet!
    SELECT COUNT(*) INTO v_cnt FROM public.party_financial_ledger WHERE payment_id = v_pay_upi_id AND status = 'valid';
    v_num := public.get_party_outstanding(v_party_1); -- Party 1 now owes 10000 because UPI pending verification!
    PERFORM set_config('request.jwt.claim.sub', v_admin_uid::text, true);
    v_res2 := public.verify_upi_payment_with_ledger(v_pay_upi_id, v_admin_uid::text, 'Verified on SBI stmt');
    SELECT COUNT(*) INTO v_cnt2 FROM public.party_financial_ledger WHERE payment_id = v_pay_upi_id AND entry_type = 'payment' AND status = 'valid';
    PERFORM _p1_record(8, 'Online payment pending_verification -> verified (single ledger credit)',
        ((v_res->>'collected_amount')::numeric = 0) AND v_cnt = 0 AND v_num = 10000
        AND ((v_res2->>'status') = 'cleared') AND ((v_res2->>'verification_status') = 'verified')
        AND v_cnt2 = 1 AND ((SELECT collected_amount FROM public.deliveries WHERE id = v_del_7) = 10000)
        AND (public.get_party_outstanding(v_party_1) = 0),
        'Pending UPI ledger=0, collected=0, outstanding=10000; post-verify ledger=1, collected=10000, outstanding=0'
    );

    -- Test UPI rejection on pending_verification (posts 0 reversal debit!)
    PERFORM set_config('request.jwt.claim.sub', v_worker_a_uid::text, true);
    PERFORM public.complete_delivery_with_ledger(
        v_del_8, v_worker_a_id,
        jsonb_build_array(jsonb_build_object('delivery_item_id', v_di_8, 'delivered_qty', 10, 'delivered_free_qty', 0, 'returned_qty', 0, 'returned_free_qty', 0, 'damaged_qty', 0, 'damaged_free_qty', 0)),
        'upi', 10000, 'UTR-P1-008-REJ'
    );
    SELECT id INTO v_pay_upi_ver_id FROM public.payments WHERE delivery_id = v_del_8;
    PERFORM set_config('request.jwt.claim.sub', v_admin_uid::text, true);
    v_res := public.reject_upi_payment_with_ledger(v_pay_upi_ver_id, 'UTR not found in bank statement', v_admin_uid::text);
    SELECT COUNT(*) INTO v_cnt FROM public.party_financial_ledger WHERE payment_id = v_pay_upi_ver_id;
    PERFORM _p1_record(17, 'UPI pending rejection posts zero reversal debit and frees invoice',
        ((v_res->>'status') = 'rejected') AND ((v_res->>'ledger_reversed_amount')::numeric = 0) AND v_cnt = 0 AND ((SELECT status FROM public.invoices WHERE id = v_inv_8) = 'delivered'),
        'Rejected pending UPI creates 0 ledger rows and leaves invoice unpaid'
    );

    -- 9 & 22. Duplicate submission, duplicate UTR & conflicting idempotency payload
    v_res := public.record_party_payment_with_ledger(
        v_party_3, 1000, 'cash', NULL, v_inv_3, v_del_3, v_picklist_id, v_route_id, NULL, NULL, NULL, NULL, 'Partial', CURRENT_DATE, 'p1-k9'
    );
    v_res2 := public.record_party_payment_with_ledger(
        v_party_3, 1000, 'cash', NULL, v_inv_3, v_del_3, v_picklist_id, v_route_id, NULL, NULL, NULL, NULL, 'Retry', CURRENT_DATE, 'p1-k9'
    );
    v_caught := false;
    BEGIN
        PERFORM public.record_party_payment_with_ledger(
            v_party_3, 2000, 'cash', NULL, v_inv_3, v_del_3, v_picklist_id, v_route_id, NULL, NULL, NULL, NULL, 'Tampered', CURRENT_DATE, 'p1-k9'
        );
    EXCEPTION WHEN OTHERS THEN v_caught := (SQLSTATE = '23505');
    END;
    PERFORM _p1_record(9, 'Duplicate idempotency returns same payment; conflicting payload throws 23505',
        ((v_res2->>'already_recorded')::boolean = true) AND v_caught,
        'Same payload idempotent; modified amount on same key rejected with 23505'
    );

    -- 10. Repeated delivery completion without duplicate sale debits
    v_res2 := public.complete_delivery_with_ledger(
        v_del_2, v_worker_a_id,
        jsonb_build_array(jsonb_build_object('delivery_item_id', v_di_2, 'delivered_qty', 10, 'delivered_free_qty', 0, 'returned_qty', 0, 'returned_free_qty', 0, 'damaged_qty', 0, 'damaged_free_qty', 0)),
        'credit', 0
    );
    SELECT COUNT(*) INTO v_cnt FROM public.party_financial_ledger WHERE delivery_id = v_del_2 AND entry_type = 'sale' AND status = 'valid';
    PERFORM _p1_record(10, 'Repeated delivery completion without duplicate sale ledger debits',
        ((v_res2->>'already_completed')::boolean = true) AND v_cnt = 1,
        'Sale debit count remains 1'
    );

    -- 11. Admin payment recorded against worker's delivery
    PERFORM set_config('request.jwt.claim.sub', v_worker_a_uid::text, true);
    PERFORM public.complete_delivery_with_ledger(
        v_del_11, v_worker_a_id,
        jsonb_build_array(jsonb_build_object('delivery_item_id', v_di_11, 'delivered_qty', 10, 'delivered_free_qty', 0, 'returned_qty', 0, 'returned_free_qty', 0, 'damaged_qty', 0, 'damaged_free_qty', 0)),
        'credit', 0
    );
    PERFORM set_config('request.jwt.claim.sub', v_admin_uid::text, true);
    v_res := public.record_party_payment_with_ledger(
        v_party_11, 10000, 'cash', NULL, NULL, v_del_11, NULL, NULL, NULL, NULL, NULL, NULL, 'Office cash', CURRENT_DATE, 'p1-k11'
    );
    PERFORM _p1_record(11, 'Admin payment on worker delivery derives context & distinguishes actor',
        ((v_res->>'picklist_id')::uuid = v_picklist_id) AND ((v_res->>'worker_id')::uuid = v_worker_a_id)
        AND (v_res->>'received_by_worker_id' IS NULL) AND ((v_res->>'recorded_by_user_id')::uuid = v_admin_uid)
        AND ((SELECT status FROM public.invoices WHERE id = v_inv_11) = 'paid'),
        'Derived picklist/route/worker; recorded_by_user_id=admin, received_by_worker_id=null'
    );

    -- 12. Invalid or conflicting identifiers rejected
    v_caught := false;
    BEGIN
        PERFORM public.record_party_payment_with_ledger(v_party_1, 1000, 'cash', NULL, v_inv_2, v_del_11);
    EXCEPTION WHEN OTHERS THEN v_caught := true;
    END;
    PERFORM _p1_record(12, 'Invalid or conflicting payment identifiers rejected', v_caught, 'Mismatched party/invoice rejected');

    -- 13. Cancelled delivery rejected
    v_caught := false;
    BEGIN
        PERFORM public.record_party_payment_with_ledger(v_party_1, 1000, 'cash', NULL, v_inv_13, v_del_13);
    EXCEPTION WHEN OTHERS THEN v_caught := true;
    END;
    PERFORM _p1_record(13, 'Failed or cancelled deliveries reject payment', v_caught, 'Cancelled delivery rejected');

    -- 14. Opening balance recovery
    v_res := public.record_party_payment_with_ledger(
        v_party_14, 3000, 'cash', NULL, NULL, NULL, v_picklist_id, v_route_id, NULL, NULL, NULL, NULL, 'Recovery', CURRENT_DATE, 'p1-k14'
    );
    PERFORM _p1_record(14, 'Recovery of previous outstanding balance preserves opening_balance',
        ((v_res->>'collection_scope') = 'prior_outstanding') AND (public.get_party_outstanding(v_party_14) = 2000),
        '5000 opening - 3000 cash = 2000'
    );

    -- 15. Unauthorized worker blocked on another worker's delivery & unauthorized get_party_outstanding / standalone party / idempotency reuse
    IF v_worker_b_uid IS NOT NULL THEN
        PERFORM set_config('request.jwt.claim.sub', v_worker_b_uid::text, true);
    ELSE
        PERFORM set_config('request.jwt.claim.sub', NULL, true);
        PERFORM set_config('role', 'anon', true);
    END IF;
    v_caught := false;
    BEGIN
        PERFORM public.get_party_outstanding(v_party_1);
    EXCEPTION WHEN OTHERS THEN v_caught := true;
    END;
    PERFORM _p1_record(15, 'Unauthorized get_party_outstanding blocked', v_caught, 'Scope enforced via auth.uid()/role check');

    -- Worker A trying standalone collection for v_party_outside (belongs to Route B) -> blocked!
    PERFORM set_config('role', 'authenticated', true);
    PERFORM set_config('request.jwt.claim.sub', v_worker_a_uid::text, true);
    v_caught := false;
    BEGIN
        PERFORM public.record_party_payment_with_ledger(
            v_party_outside, 500, 'cash', NULL, NULL, NULL, v_picklist_id, v_route_id, NULL, NULL, NULL, NULL, 'Unauthorized cross-route', CURRENT_DATE, 'p1-k-unauth-party'
        );
    EXCEPTION WHEN OTHERS THEN v_caught := (SQLSTATE = '42501');
    END;
    PERFORM _p1_record(18, 'Unauthorized standalone party payment outside worker route rejected', v_caught, 'SQLSTATE 42501');

    -- Worker A trying to reuse Admin idempotency key p1-k11 with conflicting/unowned scope
    v_caught := false;
    BEGIN
        PERFORM public.record_party_payment_with_ledger(
            v_party_outside, 10000, 'cash', NULL, NULL, NULL, v_picklist_id, v_route_id, NULL, NULL, NULL, NULL, 'Hijack key', CURRENT_DATE, 'p1-k11'
        );
    EXCEPTION WHEN OTHERS THEN v_caught := true;
    END;
    PERFORM _p1_record(19, 'Unauthorized or mismatched idempotency key reuse rejected', v_caught, 'No cross-party leak');

    -- 16. Partial qty + split cash + UPI + consistent explicit credit remainder
    v_res := public.complete_delivery_with_ledger(
        v_del_16, v_worker_a_id,
        jsonb_build_array(jsonb_build_object('delivery_item_id', v_di_16, 'delivered_qty', 5, 'delivered_free_qty', 0, 'returned_qty', 5, 'returned_free_qty', 0, 'damaged_qty', 0, 'damaged_free_qty', 0)),
        'split', 0, NULL, NULL, NULL, NULL, 'Partial + split',
        jsonb_build_array(
            jsonb_build_object('mode', 'cash', 'amount', 2000),
            jsonb_build_object('mode', 'upi', 'amount', 1500, 'reference_number', 'UTR-SPLIT-16'),
            jsonb_build_object('mode', 'credit', 'amount', 1500)
        )
    );
    -- Delivered=5000, cash settled=2000, UPI=1500 pending verification, credit=1500 -> outstanding=3000 until UPI verified, then 1500!
    v_num := public.get_party_outstanding(v_party_16);
    PERFORM set_config('request.jwt.claim.sub', v_admin_uid::text, true);
    SELECT id INTO v_pay_id FROM public.payments WHERE delivery_id = v_del_16 AND payment_mode = 'upi';
    PERFORM public.verify_upi_payment_with_ledger(v_pay_id, v_admin_uid::text, 'Verify split UPI');
    PERFORM _p1_record(16, 'Partial + split cash + pending UPI + credit validates & settles cleanly',
        (v_res->>'status' = 'partial') AND ((v_res->>'collected_amount')::numeric = 2000) AND v_num = 3000
        AND ((SELECT collected_amount FROM public.deliveries WHERE id = v_del_16) = 3500)
        AND (public.get_party_outstanding(v_party_16) = 1500),
        'Pre-UPI verify collected=2000, out=3000; Post-UPI verify collected=3500, out=1500'
    );

    -- 20. Pre-existing Admin payment followed by Worker delivery completion (overpayment guard!)
    INSERT INTO public.invoices (invoice_number, picklist_id, party_id, total_amount, net_amount, status)
    VALUES ('P1-IPRE-' || substr(gen_random_uuid()::text, 1, 6), v_picklist_id, v_party_adminpre, 10000, 10000, 'pending') RETURNING id INTO v_inv_pre;
    INSERT INTO public.deliveries (picklist_id, party_id, worker_id, invoice_id, status, delivery_date, total_amount)
    VALUES (v_picklist_id, v_party_adminpre, v_worker_a_id, v_inv_pre, 'pending', CURRENT_DATE, 10000) RETURNING id INTO v_del_pre;
    INSERT INTO public.delivery_items (delivery_id, product_id, sku, product_name, ordered_qty, rate, amount)
    SELECT v_del_pre, id, sku, name, 10, 1000, 10000 FROM public.products WHERE id = v_prod_id RETURNING id INTO v_di_pre;

    PERFORM set_config('request.jwt.claim.sub', v_admin_uid::text, true);
    PERFORM public.record_party_payment_with_ledger(
        v_party_adminpre, 7000, 'cash', NULL, v_inv_pre, v_del_pre, v_picklist_id, v_route_id, NULL, NULL, NULL, NULL, 'Admin advance', CURRENT_DATE, 'p1-pre-admin'
    );
    PERFORM set_config('request.jwt.claim.sub', v_worker_a_uid::text, true);
    v_caught := false;
    BEGIN
        -- Worker tries to collect 5000 more (7000 + 5000 = 12000 > 10000) -> must reject!
        PERFORM public.complete_delivery_with_ledger(
            v_del_pre, v_worker_a_id,
            jsonb_build_array(jsonb_build_object('delivery_item_id', v_di_pre, 'delivered_qty', 10, 'delivered_free_qty', 0, 'returned_qty', 0, 'returned_free_qty', 0, 'damaged_qty', 0, 'damaged_free_qty', 0)),
            'cash', 5000
        );
    EXCEPTION WHEN OTHERS THEN v_caught := true;
    END;
    v_res := public.complete_delivery_with_ledger(
        v_del_pre, v_worker_a_id,
        jsonb_build_array(jsonb_build_object('delivery_item_id', v_di_pre, 'delivered_qty', 10, 'delivered_free_qty', 0, 'returned_qty', 0, 'returned_free_qty', 0, 'damaged_qty', 0, 'damaged_free_qty', 0)),
        'cash', 3000
    );
    PERFORM _p1_record(20, 'Pre-recorded Admin payment counts toward Worker delivery completion overpayment cap',
        v_caught AND ((v_res->>'collected_amount')::numeric = 10000) AND ((SELECT status FROM public.invoices WHERE id = v_inv_pre) = 'paid'),
        'Excess 5000 rejected; exact remaining 3000 succeeds -> collected=10000, invoice=paid'
    );

    -- 21. Direct invoice-linked payment (delivery_id IS NULL)
    INSERT INTO public.invoices (invoice_number, picklist_id, party_id, total_amount, net_amount, status)
    VALUES ('P1-IDIR-' || substr(gen_random_uuid()::text, 1, 6), v_picklist_id, v_party_invdir, 6000, 6000, 'delivered') RETURNING id INTO v_inv_direct;
    PERFORM set_config('request.jwt.claim.sub', v_admin_uid::text, true);
    v_res := public.record_party_payment_with_ledger(
        v_party_invdir, 6000, 'cash', NULL, v_inv_direct, NULL, NULL, NULL, NULL, NULL, NULL, NULL, 'Direct inv pay', CURRENT_DATE, 'p1-dir-inv'
    );
    PERFORM _p1_record(21, 'Direct invoice-linked payment (delivery_id NULL) settles invoice cleanly',
        ((SELECT status FROM public.invoices WHERE id = v_inv_direct) = 'paid')
        AND ((SELECT COUNT(*) FROM public.invoice_payment_allocations WHERE invoice_id = v_inv_direct AND allocation_status = 'active') = 1),
        'Invoice marked paid via invoice_payment_allocations'
    );

    -- 22. Duplicate delivery_item_id rejected
    INSERT INTO public.invoices (invoice_number, picklist_id, party_id, total_amount, net_amount, status)
    VALUES ('P1-IDUP-' || substr(gen_random_uuid()::text, 1, 6), v_picklist_id, v_party_1, 2000, 2000, 'pending') RETURNING id INTO v_inv_dup;
    INSERT INTO public.deliveries (picklist_id, party_id, worker_id, invoice_id, status, delivery_date, total_amount)
    VALUES (v_picklist_id, v_party_1, v_worker_a_id, v_inv_dup, 'pending', CURRENT_DATE, 2000) RETURNING id INTO v_del_dup;
    INSERT INTO public.delivery_items (delivery_id, product_id, sku, product_name, ordered_qty, rate, amount)
    SELECT v_del_dup, id, sku, name, 1, 1000, 1000 FROM public.products WHERE id = v_prod_id RETURNING id INTO v_di_dup;
    INSERT INTO public.delivery_items (delivery_id, product_id, sku, product_name, ordered_qty, rate, amount)
    SELECT v_del_dup, id, sku, name, 1, 1000, 1000 FROM public.products WHERE id = v_prod_id RETURNING id INTO v_di_dup2;

    PERFORM set_config('request.jwt.claim.sub', v_worker_a_uid::text, true);
    v_caught := false;
    BEGIN
        PERFORM public.complete_delivery_with_ledger(
            v_del_dup, v_worker_a_id,
            jsonb_build_array(
                jsonb_build_object('delivery_item_id', v_di_dup, 'delivered_qty', 1, 'delivered_free_qty', 0, 'returned_qty', 0, 'returned_free_qty', 0, 'damaged_qty', 0, 'damaged_free_qty', 0),
                jsonb_build_object('delivery_item_id', v_di_dup, 'delivered_qty', 1, 'delivered_free_qty', 0, 'returned_qty', 0, 'returned_free_qty', 0, 'damaged_qty', 0, 'damaged_free_qty', 0)
            ),
            'cash', 2000
        );
    EXCEPTION WHEN OTHERS THEN v_caught := true;
    END;
    PERFORM _p1_record(22, 'Duplicate delivery_item_id in completion payload rejected', v_caught, 'Rejected duplicate item ID even though array length = 2');

    -- 23. Free quantity check in check_route_stock
    PERFORM set_config('role', 'postgres', true);
    INSERT INTO public.picklists (picklist_number, date, route_id, worker_id, status, total_amount, total_parties)
    VALUES ('P1-PLFREE-' || substr(gen_random_uuid()::text, 1, 6), CURRENT_DATE, v_route_id, v_worker_a_id, 'in_progress', 5000, 1) RETURNING id INTO v_multi_pl_id;
    INSERT INTO public.picklist_load_items (picklist_id, product_id, sku, loaded_quantity)
    SELECT v_multi_pl_id, id, sku, 12 FROM public.products WHERE id = v_prod_id;
    INSERT INTO public.inventory_movements (product_id, sku, movement_type, quantity, direction, from_location, to_location, picklist_id, route_id, idempotency_key)
    SELECT v_prod_id, sku, 'route_load', 12, 'in', 'warehouse', 'vehicle', v_multi_pl_id, v_route_id, 'p1-load-free:' || v_multi_pl_id::text FROM public.products WHERE id = v_prod_id;
    INSERT INTO public.invoices (invoice_number, picklist_id, party_id, total_amount, net_amount, status)
    VALUES ('P1-IFREE-' || substr(gen_random_uuid()::text, 1, 6), v_multi_pl_id, v_party_free, 10000, 10000, 'pending') RETURNING id INTO v_inv_free;
    INSERT INTO public.deliveries (picklist_id, party_id, worker_id, invoice_id, status, delivery_date, total_amount)
    VALUES (v_multi_pl_id, v_party_free, v_worker_a_id, v_inv_free, 'pending', CURRENT_DATE, 10000) RETURNING id INTO v_del_free;
    INSERT INTO public.delivery_items (delivery_id, product_id, sku, product_name, ordered_qty, free_quantity, rate, amount)
    SELECT v_del_free, id, sku, name, 10, 2, 1000, 10000 FROM public.products WHERE id = v_prod_id RETURNING id INTO v_di_free;

    PERFORM set_config('role', 'authenticated', true);
    PERFORM set_config('request.jwt.claim.sub', v_worker_a_uid::text, true);
    PERFORM public.complete_delivery_with_ledger(
        v_del_free, v_worker_a_id,
        jsonb_build_array(jsonb_build_object('delivery_item_id', v_di_free, 'delivered_qty', 10, 'delivered_free_qty', 2, 'returned_qty', 0, 'returned_free_qty', 0, 'damaged_qty', 0, 'damaged_free_qty', 0)),
        'cash', 10000
    );
    v_stock := public.check_route_stock(v_multi_pl_id);
    PERFORM _p1_record(23, 'Delivered free_quantity subtracted in check_route_stock (expected_return = 0)',
        ((v_stock->>'total_loaded')::numeric = 12)
        AND ((v_stock->>'total_delivered')::numeric = 10)
        AND ((v_stock->>'total_delivered_free')::numeric = 2)
        AND ((v_stock->>'total_expected_return')::numeric = 0),
        '12 loaded - 10 comm - 2 free = 0 expected return'
    );

    -- 24. Zero-item / Zero-value delivery rejects payment & writes 0 ledger debit
    PERFORM set_config('role', 'postgres', true);
    INSERT INTO public.invoices (invoice_number, picklist_id, party_id, total_amount, net_amount, status)
    VALUES ('P1-IZERO-' || substr(gen_random_uuid()::text, 1, 6), v_picklist_id, v_party_1, 0, 0, 'pending') RETURNING id INTO v_inv_zero;
    INSERT INTO public.deliveries (picklist_id, party_id, worker_id, invoice_id, status, delivery_date, total_amount)
    VALUES (v_picklist_id, v_party_1, v_worker_a_id, v_inv_zero, 'pending', CURRENT_DATE, 0) RETURNING id INTO v_del_zero;
    PERFORM set_config('role', 'authenticated', true);
    PERFORM set_config('request.jwt.claim.sub', v_worker_a_uid::text, true);
    v_caught := false;
    BEGIN
        PERFORM public.complete_delivery_with_ledger(v_del_zero, v_worker_a_id, '[]'::jsonb, 'cash', 100);
    EXCEPTION WHEN OTHERS THEN v_caught := true;
    END;
    v_res := public.complete_delivery_with_ledger(v_del_zero, v_worker_a_id, '[]'::jsonb, 'cash', 0);
    PERFORM _p1_record(24, 'Zero-item / zero-value delivery rejects payment and posts 0 sale debit',
        v_caught AND (v_res->>'status' = 'refused') AND ((v_res->>'delivered_amount')::numeric = 0),
        'Payment rejected; zero-value finalized as refused with 0 debit'
    );

    -- 25. Incomplete historical ledger guard preserves pre-051 outstanding balance
    -- Simulate pre-051 unledgered delivery (delivered_amount=8000 with 0 sale debit in ledger & party outstanding_amount=8000)
    PERFORM set_config('role', 'postgres', true);
    INSERT INTO public.deliveries (picklist_id, party_id, worker_id, status, delivery_date, total_amount, delivered_amount, collected_amount)
    VALUES (v_picklist_id, v_party_hist, v_worker_a_id, 'delivered', CURRENT_DATE - 5, 8000, 8000, 0) RETURNING id INTO v_del_hist_miss;
    PERFORM set_config('role', 'authenticated', true);
    PERFORM set_config('request.jwt.claim.sub', v_admin_uid::text, true);
    v_res := public.record_party_payment_with_ledger(
        v_party_hist, 3000, 'cash', NULL, NULL, v_del_hist_miss, v_picklist_id, v_route_id, NULL, NULL, NULL, NULL, 'Pay pre-051 credit', CURRENT_DATE, 'p1-hist-25'
    );
    PERFORM _p1_record(25, 'Incomplete historical ledger protects pre-051 party outstanding (8000 -> 5000, not -3000)',
        ((v_res->>'party_outstanding')::numeric = 5000) AND (public.get_party_outstanding(v_party_hist) = 5000),
        'Incremental delta applied safely without wiping unledgered balance'
    );

    -- 26. Controlled Admin delete (Override P0-1): requires confirmation + reason, blocks settled cash, deletes unsettled/bogus erroneous records & reconciles balances
    PERFORM set_config('role', 'authenticated', true);
    PERFORM set_config('request.jwt.claim.sub', v_admin_uid::text, true);

    -- 26a: Rejects missing p_confirm or settled Cash payment
    SELECT id INTO v_pay_id FROM public.payments WHERE delivery_id = v_del_1 AND payment_mode = 'cash' LIMIT 1;
    PERFORM set_config('role', 'postgres', true);
    INSERT INTO public.payments (party_id, delivery_id, invoice_id, picklist_id, route_id, worker_id, amount, payment_mode, status, payment_date, idempotency_key)
    VALUES (v_party_2, v_del_2, v_inv_2, v_picklist_id, v_route_id, v_worker_a_id, 5000, 'credit', 'collected', CURRENT_DATE, 'p1-bogus-credit-26')
    RETURNING id INTO v_pay_bogus_credit;
    PERFORM set_config('role', 'authenticated', true);
    PERFORM set_config('request.jwt.claim.sub', v_admin_uid::text, true);

    v_caught := false;
    BEGIN
        PERFORM public.admin_delete_payment(v_pay_bogus_credit, 'Missing confirm', false);
    EXCEPTION WHEN OTHERS THEN v_caught := true;
    END;

    v_res := 'false'::jsonb;
    BEGIN
        PERFORM public.admin_delete_payment(v_pay_id, 'Try deleting genuine settled cash', true);
    EXCEPTION WHEN OTHERS THEN v_res := 'true'::jsonb;
    END;

    -- 26b: Controlled deletion succeeds on confirmed unsettled/erroneous bogus record
    v_res2 := public.admin_delete_payment(v_pay_bogus_credit, 'Confirmed bogus pre-051 credit entry cleanup', true);
    PERFORM _p1_record(26, 'Controlled admin_delete_payment enforces confirm+reason, blocks settled cash, deletes bogus record & logs audit',
        v_caught
        AND (v_res::boolean)
        AND ((v_res2->>'action') = 'deleted')
        AND NOT EXISTS (SELECT 1 FROM public.payments WHERE id = v_pay_bogus_credit)
        AND EXISTS (SELECT 1 FROM public.deliveries WHERE id = v_del_2 AND status = 'delivered')
        AND EXISTS (SELECT 1 FROM public.master_audit_log WHERE action = 'payment_deleted' AND entity_id = v_pay_bogus_credit::text),
        'Settled cash delete rejected; confirmed erroneous record deleted, unrelated delivery/sale preserved, audit logged'
    );

    -- 27. Completed route protection for worker
    PERFORM set_config('role', 'postgres', true);
    INSERT INTO public.picklists (picklist_number, date, route_id, worker_id, status, financial_reconciliation_status, total_amount)
    VALUES ('P1-PLCLOSED-' || substr(gen_random_uuid()::text, 1, 6), CURRENT_DATE, v_route_id, v_worker_a_id, 'completed', 'reconciled', 1000)
    RETURNING id INTO v_closed_pl_id;
    INSERT INTO public.deliveries (picklist_id, party_id, worker_id, status, delivery_date, total_amount)
    VALUES (v_closed_pl_id, v_party_1, v_worker_a_id, 'pending', CURRENT_DATE, 1000) RETURNING id INTO v_del_closed;
    INSERT INTO public.delivery_items (delivery_id, product_id, sku, product_name, ordered_qty, rate, amount)
    SELECT v_del_closed, id, sku, name, 1, 1000, 1000 FROM public.products WHERE id = v_prod_id RETURNING id INTO v_di_closed;
    PERFORM set_config('role', 'authenticated', true);
    PERFORM set_config('request.jwt.claim.sub', v_worker_a_uid::text, true);
    v_caught := false;
    BEGIN
        PERFORM public.complete_delivery_with_ledger(
            v_del_closed, v_worker_a_id,
            jsonb_build_array(jsonb_build_object('delivery_item_id', v_di_closed, 'delivered_qty', 1, 'delivered_free_qty', 0, 'returned_qty', 0, 'returned_free_qty', 0, 'damaged_qty', 0, 'damaged_free_qty', 0)),
            'cash', 1000
        );
    EXCEPTION WHEN OTHERS THEN v_caught := (SQLSTATE = '42501');
    END;
    PERFORM _p1_record(27, 'Completed route blocks worker delivery modification', v_caught, 'SQLSTATE 42501 on completed/reconciled picklist');

    -- 28. Financial protection trigger enforcement (DELETE payments without scoped confirmation / DELETE sale ledger / UPDATE ledger blocked)
    PERFORM set_config('role', 'postgres', true);
    v_caught := false;
    BEGIN
        DELETE FROM public.payments WHERE id = v_pay_id;
    EXCEPTION WHEN OTHERS THEN v_caught := true;
    END;
    v_res := 'false'::jsonb;
    BEGIN
        UPDATE public.party_financial_ledger SET amount = 99999 WHERE delivery_id = v_del_2;
    EXCEPTION WHEN OTHERS THEN v_res := 'true'::jsonb;
    END;
    v_res2 := 'false'::jsonb;
    BEGIN
        PERFORM set_config('distrotrack.delete_target_payment_id', v_pay_id::text, true);
        PERFORM set_config('distrotrack.delete_reason', 'Attempt delete sale row', true);
        PERFORM set_config('distrotrack.delete_confirmed', 'true', true);
        DELETE FROM public.party_financial_ledger WHERE delivery_id = v_del_2 AND entry_type = 'sale';
    EXCEPTION WHEN OTHERS THEN v_res2 := 'true'::jsonb;
    END;
    PERFORM set_config('distrotrack.delete_target_payment_id', '', true);
    PERFORM set_config('distrotrack.delete_reason', '', true);
    PERFORM set_config('distrotrack.delete_confirmed', '', true);
    PERFORM _p1_record(28, 'Scoped financial triggers block raw DELETE payments, UPDATE ledger, & DELETE sale entries',
        v_caught AND (v_res::boolean) AND (v_res2::boolean),
        'trg_payments_no_delete & trg_party_financial_ledger_immutable block direct/sale/UPDATE mutations'
    );

    -- 29. Party union & multi-invoice completed unique party count (P1-10)
    -- v_multi_pl_id has 1 picklist_party for v_party_free (completed) + add another party only in picklist_parties + add second invoice for v_party_multi (1 delivered, 1 pending)
    PERFORM set_config('role', 'postgres', true);
    INSERT INTO public.picklist_parties (picklist_id, party_id, sequence_order) VALUES (v_multi_pl_id, v_party_multi, 1);
    INSERT INTO public.picklist_parties (picklist_id, party_id, sequence_order) VALUES (v_multi_pl_id, v_party_11, 2);
    INSERT INTO public.deliveries (picklist_id, party_id, worker_id, status, delivery_date, total_amount, delivered_amount)
    VALUES (v_multi_pl_id, v_party_multi, v_worker_a_id, 'delivered', CURRENT_DATE, 1000, 1000);
    INSERT INTO public.deliveries (picklist_id, party_id, worker_id, status, delivery_date, total_amount)
    VALUES (v_multi_pl_id, v_party_multi, v_worker_a_id, 'pending', CURRENT_DATE, 1000);
    PERFORM public._recompute_financial_aggregates(NULL, NULL, v_multi_pl_id);
    PERFORM _p1_record(29, 'Unique party union & BOOL_AND completed parties across multi-invoice party',
        ((SELECT total_parties FROM public.picklists WHERE id = v_multi_pl_id) = 3)
        AND ((SELECT completed_parties FROM public.picklists WHERE id = v_multi_pl_id) = 1),
        'Union {free, multi, 11}=3; completed={free}=1 (multi incomplete until both deliveries done)'
    );

    -- 30. Audited reversal of genuine settled cash payment reconciles ledger, party balance, delivery, invoice & route totals
    PERFORM set_config('role', 'authenticated', true);
    PERFORM set_config('request.jwt.claim.sub', v_admin_uid::text, true);
    v_num := (SELECT total_collected FROM public.picklists WHERE id = v_picklist_id);
    v_res := public.reverse_payment_with_ledger(v_pay_id, v_admin_uid::text, 'Wrong party selected on genuine cash collection');
    PERFORM _p1_record(30, 'Audited reversal of genuine cash payment preserves rows & reconciles party/delivery/invoice/route totals',
        ((v_res->>'status') = 'reversed')
        AND ((v_res->>'ledger_debit_posted')::numeric = 10000)
        AND EXISTS (SELECT 1 FROM public.payments WHERE id = v_pay_id AND status = 'reversed')
        AND ((SELECT collected_amount FROM public.deliveries WHERE id = v_del_1) = 0)
        AND ((SELECT status FROM public.invoices WHERE id = v_inv_1) = 'delivered')
        AND ((SELECT total_collected FROM public.picklists WHERE id = v_picklist_id) = v_num - 10000),
        'Cash payment preserved as reversed; payment_reversal debit posted; outstanding/delivery/invoice/route totals reconciled'
    );
END $$;

SELECT test_num, scenario, status, details FROM _p1_test_results ORDER BY test_num;

ROLLBACK;

-- ============================================================================
-- Concurrency Regression Instructions (2 parallel psql sessions after deploy):
-- Session A & Session B run simultaneously against a test party & pending UPI:
--   BEGIN; SELECT public.record_party_payment_with_ledger(..., p_payment_mode=>'upi', p_reference_number=>'CONC-UTR-1');
-- Session 1 commits; Session 2 blocks on pg_advisory_xact_lock(hashtext('upi:CONC-UTR-1'))
-- and then raises 'Duplicate UPI reference number CONC-UTR-1: already recorded in system'.
-- ============================================================================
