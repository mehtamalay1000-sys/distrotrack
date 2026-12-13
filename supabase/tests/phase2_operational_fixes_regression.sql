-- ============================================================================
-- DistroTrack v2 — Phase 2: Operational Fixes & E2E Staging Regression Suite
-- File: supabase/tests/phase2_operational_fixes_regression.sql
-- ============================================================================
-- Execute against isolated distrotrack-staging (bpmgcqmpxoobypbqtrcw):
-- Covers Scenarios 1..15 in Section 10 inside BEGIN ... ROLLBACK (zero persistent writes).
-- Companion Scenario 16 re-runs phase1_financial_foundation_regression.sql (30/30).
-- ============================================================================

BEGIN;

CREATE TEMPORARY TABLE _p2_test_results (
    test_num INT PRIMARY KEY,
    scenario TEXT NOT NULL,
    status TEXT NOT NULL,
    details TEXT
);
GRANT ALL ON TABLE _p2_test_results TO PUBLIC;

CREATE OR REPLACE FUNCTION _p2_record(p_num INT, p_name TEXT, p_ok BOOLEAN, p_det TEXT)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
AS $$
BEGIN
    INSERT INTO _p2_test_results(test_num, scenario, status, details)
    VALUES (p_num, p_name, CASE WHEN p_ok THEN 'PASS' ELSE 'FAIL' END, p_det);
END;
$$;
GRANT EXECUTE ON FUNCTION _p2_record(INT, TEXT, BOOLEAN, TEXT) TO PUBLIC;

DO $$
DECLARE
    v_admin_uid uuid;
    v_worker_a_uid uuid;
    v_worker_b_uid uuid;
    v_worker_a_id uuid;
    v_worker_b_id uuid;

    v_route_id uuid;
    v_route_s3_id uuid;
    v_other_route_id uuid;
    v_prod_id uuid;
    v_prod_map_id uuid;
    v_picklist_id uuid;
    v_pl_s3_id uuid;
    v_pl_del_id uuid;

    v_party_1 uuid;
    v_party_2 uuid;
    v_party_3 uuid;
    v_party_4 uuid;
    v_party_5 uuid;
    v_party_6 uuid;
    v_party_s3_1 uuid;
    v_party_s3_2 uuid;
    v_party_s3_3 uuid;
    v_party_unres uuid;
    v_party_reset uuid;

    v_inv_1 uuid; v_del_1 uuid; v_di_1 uuid;
    v_inv_2 uuid; v_del_2 uuid; v_di_2 uuid;
    v_inv_3 uuid; v_del_3 uuid; v_di_3 uuid;
    v_inv_4 uuid; v_del_4 uuid; v_di_4 uuid;
    v_inv_6 uuid; v_del_6 uuid; v_di_6 uuid;
    v_inv_9 uuid; v_del_9 uuid; v_di_9 uuid;
    v_inv_10 uuid; v_del_10 uuid; v_di_10 uuid;
    v_inv_unres uuid; v_del_unres uuid; v_di_unres uuid;
    v_inv_reset uuid; v_del_reset uuid;

    v_inv_s3_1 uuid; v_del_s3_1 uuid; v_di_s3_1 uuid;
    v_inv_s3_2 uuid; v_del_s3_2 uuid; v_di_s3_2 uuid;
    v_inv_s3_3 uuid; v_del_s3_3 uuid; v_di_s3_3 uuid;

    v_pay_admin_upi uuid;
    v_pay_worker_upi uuid;
    v_pay_rev_cash uuid;
    v_pay_err_id uuid;

    v_res jsonb;
    v_res2 jsonb;
    v_rp_row jsonb;
    v_wh_row jsonb;
    v_unres_res jsonb;
    v_caught boolean;
    v_num numeric;
    v_cnt int;
    v_cnt2 int;
    v_rt_cnt int;
BEGIN
    SELECT id INTO v_admin_uid FROM public.profiles WHERE role IN ('owner', 'master') LIMIT 1;
    SELECT p.id, p.worker_id INTO v_worker_a_uid, v_worker_a_id
    FROM public.profiles p WHERE p.role = 'worker' AND p.worker_id IS NOT NULL LIMIT 1;
    SELECT p.id, p.worker_id INTO v_worker_b_uid, v_worker_b_id
    FROM public.profiles p WHERE p.role = 'worker' AND p.worker_id IS NOT NULL AND p.id <> v_worker_a_uid LIMIT 1;

    IF v_admin_uid IS NULL OR v_worker_a_uid IS NULL OR v_worker_a_id IS NULL THEN
        RAISE EXCEPTION 'Staging sandbox requires at least 1 owner/master and 1 worker profile';
    END IF;
    IF v_worker_b_id IS NULL THEN
        INSERT INTO public.workers (name, status) VALUES ('P2 Worker B', 'active') RETURNING id INTO v_worker_b_id;
    END IF;

    INSERT INTO public.routes (name, code, assigned_worker_id, status)
    VALUES ('P2 Route Main', 'P2-MAIN-' || substr(gen_random_uuid()::text, 1, 6), v_worker_a_id, 'active')
    RETURNING id INTO v_route_id;

    INSERT INTO public.routes (name, code, assigned_worker_id, status)
    VALUES ('SANGAMNER-3-SYNTH', 'S3-SYN-' || substr(gen_random_uuid()::text, 1, 6), v_worker_a_id, 'active')
    RETURNING id INTO v_route_s3_id;

    INSERT INTO public.routes (name, code, assigned_worker_id, status)
    VALUES ('P2 Reset Route', 'P2-RST-' || substr(gen_random_uuid()::text, 1, 6), v_worker_a_id, 'active')
    RETURNING id INTO v_other_route_id;

    INSERT INTO public.products (sku, name, rate, mrp, uom, status)
    VALUES ('P2-SKU-' || substr(gen_random_uuid()::text, 1, 6), 'P2 Synthetic Product', 1000, 1200, 'DOZ', 'active')
    RETURNING id INTO v_prod_id;

    INSERT INTO public.products (sku, name, rate, mrp, uom, status)
    VALUES ('P2-MAP-' || substr(gen_random_uuid()::text, 1, 6), 'P2 Canonical Target', 500, 600, 'DOZ', 'active')
    RETURNING id INTO v_prod_map_id;

    INSERT INTO public.picklists (picklist_number, date, route_id, worker_id, status, total_amount, total_parties)
    VALUES ('P2-PL-' || substr(gen_random_uuid()::text, 1, 6), CURRENT_DATE, v_route_id, v_worker_a_id, 'in_progress', 90000, 0)
    RETURNING id INTO v_picklist_id;

    INSERT INTO public.picklists (picklist_number, date, route_id, worker_id, status, total_amount, total_parties)
    VALUES ('P2-PL-S3-' || substr(gen_random_uuid()::text, 1, 6), CURRENT_DATE, v_route_s3_id, v_worker_a_id, 'in_progress', 74706, 0)
    RETURNING id INTO v_pl_s3_id;

    INSERT INTO public.picklists (picklist_number, date, route_id, worker_id, status, total_amount, total_parties)
    VALUES ('P2-PL-RST-' || substr(gen_random_uuid()::text, 1, 6), CURRENT_DATE, v_other_route_id, v_worker_a_id, 'in_progress', 5000, 0)
    RETURNING id INTO v_pl_del_id;

    INSERT INTO public.inventory_movements (
        product_id, sku, movement_type, quantity, direction, from_location, to_location,
        picklist_id, route_id, idempotency_key, notes
    )
    SELECT v_prod_id, sku, 'route_load', 500, 'in', 'warehouse', 'vehicle',
           v_picklist_id, v_route_id, 'p2_load_main:' || v_picklist_id::text, 'P2 stock main'
    FROM public.products WHERE id = v_prod_id
    UNION ALL
    SELECT v_prod_id, sku, 'route_load', 500, 'in', 'warehouse', 'vehicle',
           v_pl_s3_id, v_route_s3_id, 'p2_load_s3:' || v_pl_s3_id::text, 'P2 stock s3'
    FROM public.products WHERE id = v_prod_id;

    -- Create parties
    INSERT INTO public.parties (code, name, route_id) VALUES ('P2-1-' || substr(gen_random_uuid()::text, 1, 5), 'P2 Full Credit', v_route_id) RETURNING id INTO v_party_1;
    INSERT INTO public.parties (code, name, route_id) VALUES ('P2-2-' || substr(gen_random_uuid()::text, 1, 5), 'P2 Partial+Credit', v_route_id) RETURNING id INTO v_party_2;
    INSERT INTO public.parties (code, name, route_id) VALUES ('P2-3-' || substr(gen_random_uuid()::text, 1, 5), 'P2 Admin UPI', v_route_id) RETURNING id INTO v_party_3;
    INSERT INTO public.parties (code, name, route_id) VALUES ('P2-4-' || substr(gen_random_uuid()::text, 1, 5), 'P2 Worker UPI', v_route_id) RETURNING id INTO v_party_4;
    INSERT INTO public.parties (code, name, route_id) VALUES ('P2-5-' || substr(gen_random_uuid()::text, 1, 5), 'P2 Reject UPI', v_route_id) RETURNING id INTO v_party_5;
    INSERT INTO public.parties (code, name, route_id) VALUES ('P2-6-' || substr(gen_random_uuid()::text, 1, 5), 'P2 Admin OnBehalf', v_route_id) RETURNING id INTO v_party_6;
    INSERT INTO public.parties (code, name, route_id) VALUES ('P2-U-' || substr(gen_random_uuid()::text, 1, 5), 'P2 Unresolved SKU', v_route_id) RETURNING id INTO v_party_unres;
    INSERT INTO public.parties (code, name, route_id) VALUES ('P2-R-' || substr(gen_random_uuid()::text, 1, 5), 'P2 Reset Party', v_other_route_id) RETURNING id INTO v_party_reset;
    INSERT INTO public.parties (code, name, route_id) VALUES ('S3-1-' || substr(gen_random_uuid()::text, 1, 5), 'S3 Store 1', v_route_s3_id) RETURNING id INTO v_party_s3_1;
    INSERT INTO public.parties (code, name, route_id) VALUES ('S3-2-' || substr(gen_random_uuid()::text, 1, 5), 'S3 Store 2', v_route_s3_id) RETURNING id INTO v_party_s3_2;
    INSERT INTO public.parties (code, name, route_id) VALUES ('S3-3-' || substr(gen_random_uuid()::text, 1, 5), 'S3 Store 3', v_route_s3_id) RETURNING id INTO v_party_s3_3;

    -- Scenario 1: Admin marks a full invoice as Credit/Udhari
    INSERT INTO public.invoices (invoice_number, picklist_id, party_id, total_amount, net_amount, status)
    VALUES ('P2-INV-1-' || substr(gen_random_uuid()::text, 1, 6), v_picklist_id, v_party_1, 10000, 10000, 'pending') RETURNING id INTO v_inv_1;
    INSERT INTO public.deliveries (picklist_id, party_id, worker_id, invoice_id, status, delivery_date, total_amount)
    VALUES (v_picklist_id, v_party_1, v_worker_a_id, v_inv_1, 'pending', CURRENT_DATE, 10000) RETURNING id INTO v_del_1;
    INSERT INTO public.delivery_items (delivery_id, product_id, sku, product_name, ordered_qty, rate, amount)
    SELECT v_del_1, id, sku, name, 10, 1000, 10000 FROM public.products WHERE id = v_prod_id RETURNING id INTO v_di_1;

    PERFORM set_config('role', 'authenticated', true);
    PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
    PERFORM set_config('request.jwt.claim.sub', v_admin_uid::text, true);

    v_res := public.complete_delivery_with_ledger(
        v_del_1, NULL,
        jsonb_build_array(jsonb_build_object('delivery_item_id', v_di_1, 'delivered_qty', 10, 'delivered_free_qty', 0, 'returned_qty', 0, 'returned_free_qty', 0, 'damaged_qty', 0, 'damaged_free_qty', 0)),
        'cash', 0
    );
    v_res2 := public.mark_delivery_credit_with_ledger(v_del_1, 'Customer requested credit terms');
    PERFORM _p2_record(1, 'Admin marks full invoice as Credit/Udhari',
        (SELECT status FROM public.invoices WHERE id = v_inv_1) = 'delivered'
        AND (SELECT is_explicit_credit FROM public.deliveries WHERE id = v_del_1) = true
        AND (SELECT collected_amount FROM public.deliveries WHERE id = v_del_1) = 0
        AND (SELECT COUNT(*) FROM public.payments WHERE delivery_id = v_del_1) = 0
        AND public.get_party_outstanding(v_party_1) = 10000,
        'Invoice=delivered, is_explicit_credit=true, collected=0, payments=0, outstanding=10000'
    );

    -- Scenario 2: Admin records partial cash (4,000) + marks remaining (6,000) as Credit/Udhari
    INSERT INTO public.invoices (invoice_number, picklist_id, party_id, total_amount, net_amount, status)
    VALUES ('P2-INV-2-' || substr(gen_random_uuid()::text, 1, 6), v_picklist_id, v_party_2, 10000, 10000, 'pending') RETURNING id INTO v_inv_2;
    INSERT INTO public.deliveries (picklist_id, party_id, worker_id, invoice_id, status, delivery_date, total_amount)
    VALUES (v_picklist_id, v_party_2, v_worker_a_id, v_inv_2, 'pending', CURRENT_DATE, 10000) RETURNING id INTO v_del_2;
    INSERT INTO public.delivery_items (delivery_id, product_id, sku, product_name, ordered_qty, rate, amount)
    SELECT v_del_2, id, sku, name, 10, 1000, 10000 FROM public.products WHERE id = v_prod_id RETURNING id INTO v_di_2;

    PERFORM public.complete_delivery_with_ledger(
        v_del_2, NULL,
        jsonb_build_array(jsonb_build_object('delivery_item_id', v_di_2, 'delivered_qty', 10, 'delivered_free_qty', 0, 'returned_qty', 0, 'returned_free_qty', 0, 'damaged_qty', 0, 'damaged_free_qty', 0)),
        'cash', 4000
    );
    v_res := public.mark_delivery_credit_with_ledger(v_del_2, 'Remaining balance Udhari after ₹4,000 cash');
    PERFORM _p2_record(2, 'Admin records partial cash + marks remaining credit',
        (SELECT collected_amount FROM public.deliveries WHERE id = v_del_2) = 4000
        AND (SELECT is_explicit_credit FROM public.deliveries WHERE id = v_del_2) = true
        AND (SELECT status FROM public.invoices WHERE id = v_inv_2) = 'partial'
        AND public.get_party_outstanding(v_party_2) = 6000
        AND (v_res->>'credit_amount')::numeric = 6000,
        'Preserved ₹4,000 cash collection, remaining ₹6,000 marked credit, invoice=partial'
    );

    -- Scenario 3: Admin records online payment using manual UTR (starts pending_verification, not verified until Admin confirms)
    INSERT INTO public.invoices (invoice_number, picklist_id, party_id, total_amount, net_amount, status)
    VALUES ('P2-INV-3-' || substr(gen_random_uuid()::text, 1, 6), v_picklist_id, v_party_3, 8000, 8000, 'pending') RETURNING id INTO v_inv_3;
    INSERT INTO public.deliveries (picklist_id, party_id, worker_id, invoice_id, status, delivery_date, total_amount)
    VALUES (v_picklist_id, v_party_3, v_worker_a_id, v_inv_3, 'pending', CURRENT_DATE, 8000) RETURNING id INTO v_del_3;
    INSERT INTO public.delivery_items (delivery_id, product_id, sku, product_name, ordered_qty, rate, amount)
    SELECT v_del_3, id, sku, name, 8, 1000, 8000 FROM public.products WHERE id = v_prod_id RETURNING id INTO v_di_3;

    PERFORM public.complete_delivery_with_ledger(
        v_del_3, NULL,
        jsonb_build_array(jsonb_build_object('delivery_item_id', v_di_3, 'delivered_qty', 8, 'delivered_free_qty', 0, 'returned_qty', 0, 'returned_free_qty', 0, 'damaged_qty', 0, 'damaged_free_qty', 0)),
        'upi', 8000, 'UTR-ADM-P2-003'
    );
    SELECT id INTO v_pay_admin_upi FROM public.payments WHERE delivery_id = v_del_3;
    PERFORM _p2_record(3, 'Admin records online payment with manual UTR (pending verification)',
        v_pay_admin_upi IS NOT NULL
        AND (SELECT reference_number FROM public.payments WHERE id = v_pay_admin_upi) = 'UTR-ADM-P2-003'
        AND (SELECT verification_status FROM public.payments WHERE id = v_pay_admin_upi) = 'pending_verification'
        AND (SELECT collected_amount FROM public.deliveries WHERE id = v_del_3) = 0
        AND public.get_party_outstanding(v_party_3) = 8000,
        'Manual UTR stored cleanly in reference_number; verification=pending_verification; collected=0 until verified'
    );

    -- Scenario 4 & 5: Worker records online payment + Admin verifies & rejects
    INSERT INTO public.invoices (invoice_number, picklist_id, party_id, total_amount, net_amount, status)
    VALUES ('P2-INV-4-' || substr(gen_random_uuid()::text, 1, 6), v_picklist_id, v_party_4, 5000, 5000, 'pending') RETURNING id INTO v_inv_4;
    INSERT INTO public.deliveries (picklist_id, party_id, worker_id, invoice_id, status, delivery_date, total_amount)
    VALUES (v_picklist_id, v_party_4, v_worker_a_id, v_inv_4, 'pending', CURRENT_DATE, 5000) RETURNING id INTO v_del_4;
    INSERT INTO public.delivery_items (delivery_id, product_id, sku, product_name, ordered_qty, rate, amount)
    SELECT v_del_4, id, sku, name, 5, 1000, 5000 FROM public.products WHERE id = v_prod_id RETURNING id INTO v_di_4;

    PERFORM set_config('request.jwt.claim.sub', v_worker_a_uid::text, true);
    v_res := public.complete_delivery_with_ledger(
        v_del_4, v_worker_a_id,
        jsonb_build_array(jsonb_build_object('delivery_item_id', v_di_4, 'delivered_qty', 5, 'delivered_free_qty', 0, 'returned_qty', 0, 'returned_free_qty', 0, 'damaged_qty', 0, 'damaged_free_qty', 0)),
        'upi', 5000, 'UTR-WRK-P2-004'
    );
    SELECT id INTO v_pay_worker_upi FROM public.payments WHERE delivery_id = v_del_4;

    PERFORM _p2_record(4, 'Worker records online payment with UTR and completes delivery',
        (v_res->>'status') = 'delivered'
        AND v_pay_worker_upi IS NOT NULL
        AND (SELECT verification_status FROM public.payments WHERE id = v_pay_worker_upi) = 'pending_verification',
        'Worker route completion proceeds; UPI awaiting bank verification'
    );

    -- Admin verifies worker UPI & rejects another pending UPI
    PERFORM set_config('request.jwt.claim.sub', v_admin_uid::text, true);
    v_res := public.verify_upi_payment_with_ledger(v_pay_worker_upi, v_admin_uid::text, 'Verified against HDFC statement');
    v_res2 := public.reject_upi_payment_with_ledger(v_pay_admin_upi, 'UTR not found in bank feed', v_admin_uid::text);

    PERFORM _p2_record(5, 'Admin verifies & rejects pending online payments',
        (SELECT verification_status FROM public.payments WHERE id = v_pay_worker_upi) = 'verified'
        AND (SELECT collected_amount FROM public.deliveries WHERE id = v_del_4) = 5000
        AND public.get_party_outstanding(v_party_4) = 0
        AND (SELECT verification_status FROM public.payments WHERE id = v_pay_admin_upi) = 'rejected'
        AND (SELECT status FROM public.payments WHERE id = v_pay_admin_upi) = 'rejected'
        AND public.get_party_outstanding(v_party_3) = 8000,
        'Verified UPI settled ₹5,000 & closed outstanding; rejected UPI excluded & kept ₹8,000 receivable'
    );

    -- Scenario 6: Admin completes worker-assigned delivery (Admin office collector -> received_by_worker_id IS NULL while worker_id preserved)
    INSERT INTO public.invoices (invoice_number, picklist_id, party_id, total_amount, net_amount, status)
    VALUES ('P2-INV-6-' || substr(gen_random_uuid()::text, 1, 6), v_picklist_id, v_party_6, 6000, 6000, 'pending') RETURNING id INTO v_inv_6;
    INSERT INTO public.deliveries (picklist_id, party_id, worker_id, invoice_id, status, delivery_date, total_amount)
    VALUES (v_picklist_id, v_party_6, v_worker_a_id, v_inv_6, 'pending', CURRENT_DATE, 6000) RETURNING id INTO v_del_6;
    INSERT INTO public.delivery_items (delivery_id, product_id, sku, product_name, ordered_qty, rate, amount)
    SELECT v_del_6, id, sku, name, 6, 1000, 6000 FROM public.products WHERE id = v_prod_id RETURNING id INTO v_di_6;

    PERFORM public.complete_delivery_with_ledger(
        v_del_6, NULL,
        jsonb_build_array(jsonb_build_object('delivery_item_id', v_di_6, 'delivered_qty', 6, 'delivered_free_qty', 0, 'returned_qty', 0, 'returned_free_qty', 0, 'damaged_qty', 0, 'damaged_free_qty', 0)),
        'cash', 6000
    );
    PERFORM _p2_record(6, 'Admin completes worker-assigned delivery preserving assigned worker vs office collector',
        (SELECT worker_id FROM public.deliveries WHERE id = v_del_6) = v_worker_a_id
        AND (SELECT received_by_worker_id FROM public.payments WHERE delivery_id = v_del_6) IS NULL
        AND (SELECT recorded_by_user_id FROM public.payments WHERE delivery_id = v_del_6) = v_admin_uid,
        'worker_id retained, received_by_worker_id=NULL (admin office), recorded_by_user_id=admin'
    );

    -- Scenario 7 & 8: SANGAMNER-3 regression check (Delivered Sales = 74,706, Cash = 15,154, Credit = 59,552, Distinct Parties = 3)
    INSERT INTO public.invoices (invoice_number, picklist_id, party_id, total_amount, net_amount, status)
    VALUES ('S3-INV-1-' || substr(gen_random_uuid()::text, 1, 5), v_pl_s3_id, v_party_s3_1, 15154, 15154, 'pending') RETURNING id INTO v_inv_s3_1;
    INSERT INTO public.deliveries (picklist_id, party_id, worker_id, invoice_id, status, delivery_date, total_amount)
    VALUES (v_pl_s3_id, v_party_s3_1, v_worker_a_id, v_inv_s3_1, 'pending', CURRENT_DATE, 15154) RETURNING id INTO v_del_s3_1;
    INSERT INTO public.delivery_items (delivery_id, product_id, sku, product_name, ordered_qty, rate, amount)
    SELECT v_del_s3_1, id, sku, name, 1, 15154, 15154 FROM public.products WHERE id = v_prod_id RETURNING id INTO v_di_s3_1;

    INSERT INTO public.invoices (invoice_number, picklist_id, party_id, total_amount, net_amount, status)
    VALUES ('S3-INV-2-' || substr(gen_random_uuid()::text, 1, 5), v_pl_s3_id, v_party_s3_2, 30000, 30000, 'pending') RETURNING id INTO v_inv_s3_2;
    INSERT INTO public.deliveries (picklist_id, party_id, worker_id, invoice_id, status, delivery_date, total_amount)
    VALUES (v_pl_s3_id, v_party_s3_2, v_worker_a_id, v_inv_s3_2, 'pending', CURRENT_DATE, 30000) RETURNING id INTO v_del_s3_2;
    INSERT INTO public.delivery_items (delivery_id, product_id, sku, product_name, ordered_qty, rate, amount)
    SELECT v_del_s3_2, id, sku, name, 30, 1000, 30000 FROM public.products WHERE id = v_prod_id RETURNING id INTO v_di_s3_2;

    INSERT INTO public.invoices (invoice_number, picklist_id, party_id, total_amount, net_amount, status)
    VALUES ('S3-INV-3-' || substr(gen_random_uuid()::text, 1, 5), v_pl_s3_id, v_party_s3_3, 29552, 29552, 'pending') RETURNING id INTO v_inv_s3_3;
    INSERT INTO public.deliveries (picklist_id, party_id, worker_id, invoice_id, status, delivery_date, total_amount)
    VALUES (v_pl_s3_id, v_party_s3_3, v_worker_a_id, v_inv_s3_3, 'pending', CURRENT_DATE, 29552) RETURNING id INTO v_del_s3_3;
    INSERT INTO public.delivery_items (delivery_id, product_id, sku, product_name, ordered_qty, rate, amount)
    SELECT v_del_s3_3, id, sku, name, 1, 29552, 29552 FROM public.products WHERE id = v_prod_id RETURNING id INTO v_di_s3_3;

    -- Worker completes S3 deliveries: ₹15,154 cash + ₹59,552 credit
    PERFORM set_config('request.jwt.claim.sub', v_worker_a_uid::text, true);
    PERFORM public.complete_delivery_with_ledger(
        v_del_s3_1, v_worker_a_id,
        jsonb_build_array(jsonb_build_object('delivery_item_id', v_di_s3_1, 'delivered_qty', 1, 'delivered_free_qty', 0, 'returned_qty', 0, 'returned_free_qty', 0, 'damaged_qty', 0, 'damaged_free_qty', 0)),
        'cash', 15154
    );
    PERFORM public.complete_delivery_with_ledger(
        v_del_s3_2, v_worker_a_id,
        jsonb_build_array(jsonb_build_object('delivery_item_id', v_di_s3_2, 'delivered_qty', 30, 'delivered_free_qty', 0, 'returned_qty', 0, 'returned_free_qty', 0, 'damaged_qty', 0, 'damaged_free_qty', 0)),
        'credit', 30000
    );
    PERFORM public.complete_delivery_with_ledger(
        v_del_s3_3, v_worker_a_id,
        jsonb_build_array(jsonb_build_object('delivery_item_id', v_di_s3_3, 'delivered_qty', 1, 'delivered_free_qty', 0, 'returned_qty', 0, 'returned_free_qty', 0, 'damaged_qty', 0, 'damaged_free_qty', 0)),
        'credit', 29552
    );

    -- Check Worker route history + Admin route profitability both match 74,706 / 15,154 / 59,552 / 3 parties
    SELECT elem INTO v_wh_row
    FROM jsonb_array_elements((public.get_worker_route_history(v_worker_a_id, 50))->'routes') AS elem
    WHERE (elem->>'picklist_id')::uuid = v_pl_s3_id;

    PERFORM set_config('request.jwt.claim.sub', v_admin_uid::text, true);
    SELECT elem INTO v_rp_row
    FROM jsonb_array_elements((public.get_route_profitability(v_route_s3_id, v_pl_s3_id))->'routes') AS elem
    WHERE (elem->>'picklist_id')::uuid = v_pl_s3_id;

    PERFORM _p2_record(7, 'Worker route history reflects live updates (no stale zero counts)',
        v_wh_row IS NOT NULL
        AND (v_wh_row->>'total_parties')::int = 3
        AND (v_wh_row->>'completed_parties')::int = 3,
        'get_worker_route_history total_parties=3, completed_parties=3'
    );

    PERFORM _p2_record(8, 'SANGAMNER-3 route history accuracy (Sales=74706, Cash=15154, Credit=59552, Parties=3)',
        (v_wh_row->>'sales')::numeric = 74706
        AND (v_wh_row->>'cash_collected')::numeric = 15154
        AND (v_wh_row->>'explicit_credit')::numeric = 59552
        AND (v_rp_row->>'sales')::numeric = 74706
        AND (v_rp_row->>'cash_collected')::numeric = 15154
        AND (v_rp_row->>'explicit_credit')::numeric = 59552,
        'Both RPCs show Sales=74706, Cash=15154, ExplicitCredit=59552'
    );

    -- Scenario 9: Admin reverses an incorrectly recorded cash payment (makes invoice payable again & preserves original payment)
    INSERT INTO public.invoices (invoice_number, picklist_id, party_id, total_amount, net_amount, status)
    VALUES ('P2-INV-9-' || substr(gen_random_uuid()::text, 1, 6), v_picklist_id, v_party_5, 4000, 4000, 'pending') RETURNING id INTO v_inv_9;
    INSERT INTO public.deliveries (picklist_id, party_id, worker_id, invoice_id, status, delivery_date, total_amount)
    VALUES (v_picklist_id, v_party_5, v_worker_a_id, v_inv_9, 'pending', CURRENT_DATE, 4000) RETURNING id INTO v_del_9;
    INSERT INTO public.delivery_items (delivery_id, product_id, sku, product_name, ordered_qty, rate, amount)
    SELECT v_del_9, id, sku, name, 4, 1000, 4000 FROM public.products WHERE id = v_prod_id RETURNING id INTO v_di_9;

    PERFORM public.complete_delivery_with_ledger(
        v_del_9, NULL,
        jsonb_build_array(jsonb_build_object('delivery_item_id', v_di_9, 'delivered_qty', 4, 'delivered_free_qty', 0, 'returned_qty', 0, 'returned_free_qty', 0, 'damaged_qty', 0, 'damaged_free_qty', 0)),
        'cash', 4000
    );
    SELECT id INTO v_pay_rev_cash FROM public.payments WHERE delivery_id = v_del_9 AND payment_mode = 'cash';
    v_res := public.reverse_payment_with_ledger(v_pay_rev_cash, v_admin_uid::text, 'Recorded cash on wrong customer');

    PERFORM _p2_record(9, 'Admin reverses incorrectly recorded cash payment & reopens invoice',
        (SELECT status FROM public.payments WHERE id = v_pay_rev_cash) = 'reversed'
        AND (SELECT collected_amount FROM public.deliveries WHERE id = v_del_9) = 0
        AND (SELECT status FROM public.invoices WHERE id = v_inv_9) IN ('delivered', 'pending')
        AND public.get_party_outstanding(v_party_5) = 4000,
        'Original cash payment preserved as reversed; delivery collected=0; outstanding restored to ₹4,000'
    );

    -- Scenario 10: Admin controlled deletion of unsettled erroneous record (while blocking settled reversal bypass)
    v_res2 := public.record_party_payment_with_ledger(
        p_party_id := v_party_5,
        p_amount := 1500,
        p_payment_mode := 'upi',
        p_invoice_id := v_inv_9,
        p_delivery_id := v_del_9,
        p_reference_number := 'UTR-ERR-DUP-10',
        p_notes := 'Typo UPI entry'
    );
    v_pay_err_id := (v_res2->>'payment_id')::uuid;
    v_res := public.admin_delete_payment(v_pay_err_id, 'Duplicate typo UPI with zero ledger credit', true);

    PERFORM _p2_record(10, 'Admin deletes eligible unsettled erroneous record cleanly',
        (v_res->>'success')::boolean = true
        AND NOT EXISTS (SELECT 1 FROM public.payments WHERE id = v_pay_err_id)
        AND public.get_party_outstanding(v_party_5) = 4000,
        'Erroneous unsettled UPI deleted cleanly; outstanding unaffected (₹4,000)'
    );

    -- Scenario 11 & 12: Unresolved SKU collection + Admin SKU mapping without fake inventory movements
    INSERT INTO public.invoices (invoice_number, picklist_id, party_id, total_amount, net_amount, status)
    VALUES ('P2-INV-UNR-' || substr(gen_random_uuid()::text, 1, 6), v_picklist_id, v_party_unres, 3500, 3500, 'pending') RETURNING id INTO v_inv_unres;
    INSERT INTO public.deliveries (picklist_id, party_id, worker_id, invoice_id, status, delivery_date, total_amount)
    VALUES (v_picklist_id, v_party_unres, v_worker_a_id, v_inv_unres, 'pending', CURRENT_DATE, 3500) RETURNING id INTO v_del_unres;
    INSERT INTO public.delivery_items (delivery_id, product_id, sku, product_name, ordered_qty, rate, amount)
    VALUES (v_del_unres, NULL, 'SAP-UNMAPPED-TEST99', 'Unmapped Synthetic Item', 7, 500, 3500) RETURNING id INTO v_di_unres;

    -- Scenario 12: Payment collection on verified invoice succeeds while SKU is unresolved
    PERFORM set_config('request.jwt.claim.sub', v_worker_a_uid::text, true);
    v_res := public.complete_delivery_with_ledger(
        v_del_unres, v_worker_a_id,
        jsonb_build_array(jsonb_build_object('delivery_item_id', v_di_unres, 'delivered_qty', 7, 'delivered_free_qty', 0, 'returned_qty', 0, 'returned_free_qty', 0, 'damaged_qty', 0, 'damaged_free_qty', 0)),
        'cash', 3500
    );
    PERFORM set_config('request.jwt.claim.sub', v_admin_uid::text, true);
    PERFORM _p2_record(12, 'Verified invoice payment collection allowed while SKU resolution pending',
        (v_res->>'status') = 'delivered'
        AND (v_res->>'collected_amount')::numeric = 3500
        AND EXISTS (SELECT 1 FROM public.unmapped_sku_exceptions WHERE upper(trim(sku)) = 'SAP-UNMAPPED-TEST99' AND status = 'unresolved'),
        'Collected ₹3,500 on verified invoice; logged unresolved SKU without fake stock movement'
    );

    -- Scenario 11: Admin resolves unresolved SKU atomically -> links delivery_items + clears unresolved count + zero fake stock movements
    SELECT COUNT(*) INTO v_cnt FROM public.inventory_movements WHERE delivery_id = v_del_unres;
    v_unres_res := public.get_unresolved_skus_summary();
    v_res := public.resolve_unresolved_sku_admin('SAP-UNMAPPED-TEST99', v_prod_map_id, NULL, 'Mapped to P2 Canonical Target');
    SELECT COUNT(*) INTO v_cnt2 FROM public.inventory_movements WHERE delivery_id = v_del_unres;

    PERFORM _p2_record(11, 'Admin unresolved SKU summary & atomic mapping without fake stock movement',
        (v_unres_res->>'unresolved_count')::int >= 1
        AND (v_res->>'success')::boolean = true
        AND (SELECT product_id FROM public.delivery_items WHERE id = v_di_unres) = v_prod_map_id
        AND (SELECT status FROM public.unmapped_sku_exceptions WHERE upper(trim(sku)) = 'SAP-UNMAPPED-TEST99') = 'resolved'
        AND v_cnt = 0 AND v_cnt2 = 0,
        'Mapped delivery_items to canonical product; marked exception resolved; zero fake inventory movements'
    );

    -- Scenario 13: Existing route deletion compatibility (045/050) + non-admin GUC bypass protection
    v_caught := false;
    -- 1. Non-admin calling hard_delete_route must be rejected
    PERFORM set_config('request.jwt.claim.sub', v_worker_a_uid::text, true);
    BEGIN
        PERFORM public.hard_delete_route(v_other_route_id);
    EXCEPTION WHEN OTHERS THEN
        v_caught := true;
    END;
    -- 2. Non-admin spoofing route delete GUCs and attempting direct DELETE deletes 0 rows
    PERFORM set_config('distrotrack.route_delete_confirmed', 'true', true);
    PERFORM set_config('distrotrack.delete_target_route_id', v_route_id::text, true);
    BEGIN
        DELETE FROM public.payments WHERE delivery_id = v_del_6;
    EXCEPTION WHEN OTHERS THEN NULL;
    END;
    PERFORM set_config('distrotrack.route_delete_confirmed', 'false', true);
    PERFORM set_config('distrotrack.delete_target_route_id', '', true);

    -- 3. Trigger itself (even as admin without scoped target GUC) blocks direct DELETE FROM payments
    PERFORM set_config('request.jwt.claim.sub', v_admin_uid::text, true);
    v_cnt := 0;
    -- Note: authenticated RLS blocks DELETE (0 rows); test trigger protection directly via service_role / postgres context
    PERFORM set_config('role', 'postgres', true);
    BEGIN
        DELETE FROM public.payments WHERE delivery_id = v_del_6;
    EXCEPTION WHEN OTHERS THEN
        v_cnt := 1;
    END;
    PERFORM set_config('role', 'authenticated', true);
    PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
    PERFORM set_config('request.jwt.claim.sub', v_admin_uid::text, true);

    INSERT INTO public.deliveries (picklist_id, party_id, worker_id, status, delivery_date, total_amount)
    VALUES (v_pl_del_id, v_party_reset, v_worker_a_id, 'pending', CURRENT_DATE, 5000) RETURNING id INTO v_del_reset;
    v_res := public.hard_delete_route(v_other_route_id);

    PERFORM _p2_record(13, 'Scoped route reset/delete compatibility & custom GUC bypass blocked for non-admin',
        v_caught AND v_cnt = 1
        AND EXISTS (SELECT 1 FROM public.payments WHERE delivery_id = v_del_6)
        AND (v_res->>'success')::boolean = true
        AND NOT EXISTS (SELECT 1 FROM public.routes WHERE id = v_other_route_id),
        format('worker_rej=%s admin_trg=%s pay_exists=%s hdr_ok=%s route_gone=%s',
            v_caught, v_cnt,
            EXISTS (SELECT 1 FROM public.payments WHERE delivery_id = v_del_6),
            COALESCE((v_res->>'success')::text, 'null'),
            NOT EXISTS (SELECT 1 FROM public.routes WHERE id = v_other_route_id)
        )
    );

    -- Scenario 14: Worker permissions & unauthorized Admin RPC rejections
    PERFORM set_config('request.jwt.claim.sub', v_worker_a_uid::text, true);
    v_caught := true;
    BEGIN
        PERFORM public.get_unresolved_skus_summary();
        v_caught := false;
    EXCEPTION WHEN OTHERS THEN NULL; END;

    BEGIN
        PERFORM public.verify_upi_payment_with_ledger(v_pay_worker_upi, NULL, 'Self verify');
        v_caught := false;
    EXCEPTION WHEN OTHERS THEN NULL; END;

    BEGIN
        PERFORM public.assign_delivery_worker_admin(v_del_1, v_worker_b_id);
        v_caught := false;
    EXCEPTION WHEN OTHERS THEN NULL; END;

    PERFORM _p2_record(14, 'Worker unauthorized access to Admin RPCs rejected',
        v_caught,
        'Worker rejected on get_unresolved_skus_summary, verify_upi_payment_with_ledger, assign_delivery_worker_admin'
    );

    -- Scenario 15: Realtime publication check
    SELECT COUNT(*) INTO v_rt_cnt
    FROM pg_publication_tables
    WHERE pubname = 'supabase_realtime'
      AND schemaname = 'public'
      AND tablename IN ('routes', 'picklists', 'deliveries', 'payments', 'parties', 'unmapped_sku_exceptions');

    PERFORM _p2_record(15, 'Supabase Realtime publication active for required tables',
        v_rt_cnt = 6,
        'Published table count matched 6/6 core sync tables'
    );

    IF EXISTS (SELECT 1 FROM _p2_test_results WHERE status = 'FAIL') THEN
        RAISE WARNING 'One or more Phase 2 assertions FAILED!';
    END IF;
END;
$$;

SELECT test_num, scenario, status, details
FROM _p2_test_results
ORDER BY test_num;

ROLLBACK;
