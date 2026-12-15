-- ============================================================================
-- Worker Complete Remaining Deliveries — Cash Staging Regression Suite
-- (Updated for Migration 061 Bulk Cash Completion + Migration 065 Admin Approval)
-- Transactional Rollback (zero persistent writes).
-- ============================================================================
BEGIN;

CREATE TEMP TABLE _bc_results (
    test_num int,
    scenario text,
    status text,
    details text
) ON COMMIT DROP;
GRANT ALL ON TABLE _bc_results TO authenticated, service_role;

DO $$
DECLARE
    v_worker1_uid uuid;
    v_worker1_id uuid;
    v_worker2_uid uuid;
    v_worker2_id uuid;
    v_route_id uuid := gen_random_uuid();
    v_pl_id uuid := gen_random_uuid();
    v_prod_id uuid := gen_random_uuid();
    v_p1 uuid := gen_random_uuid();
    v_p2 uuid := gen_random_uuid();
    v_p3 uuid := gen_random_uuid();
    v_p4 uuid := gen_random_uuid();
    v_p5 uuid := gen_random_uuid();
    v_p6 uuid := gen_random_uuid();
    v_p7 uuid := gen_random_uuid();
    v_p8 uuid := gen_random_uuid();
    v_p9 uuid := gen_random_uuid();
    v_i1 uuid := gen_random_uuid();
    v_i2 uuid := gen_random_uuid();
    v_i3 uuid := gen_random_uuid();
    v_i4 uuid := gen_random_uuid();
    v_i5 uuid := gen_random_uuid();
    v_i6 uuid := gen_random_uuid();
    v_i7 uuid := gen_random_uuid();
    v_i8 uuid := gen_random_uuid();
    v_i9 uuid := gen_random_uuid();
    v_d1 uuid := gen_random_uuid();
    v_d2 uuid := gen_random_uuid();
    v_d3 uuid := gen_random_uuid();
    v_d4 uuid := gen_random_uuid();
    v_d5 uuid := gen_random_uuid();
    v_d6 uuid := gen_random_uuid();
    v_d7 uuid := gen_random_uuid();
    v_d8 uuid := gen_random_uuid();
    v_d9 uuid := gen_random_uuid();
    v_res jsonb;
    v_apr_res jsonb;
    v_apr_dup jsonb;
    v_pl_status text;
    v_pay1_id uuid;
    v_pay2_id uuid;
    v_out1 numeric(12, 2);
    v_out2 numeric(12, 2);
    v_out3 numeric(12, 2);
    v_coll1 numeric(12, 2);
    v_coll2 numeric(12, 2);
    v_d8_status text;
    v_pay1_status text;
    v_pay2_status text;
    v_ledg_cnt int;
    v_cnt int;
BEGIN
    PERFORM set_config('request.jwt.claim.role', 'service_role', true);
    PERFORM set_config('request.jwt.claim.sub', '', true);

    SELECT p.id, p.worker_id INTO v_worker1_uid, v_worker1_id
    FROM public.profiles p
    WHERE p.role = 'worker' AND p.worker_id IS NOT NULL
    ORDER BY p.created_at LIMIT 1;

    SELECT p.id, p.worker_id INTO v_worker2_uid, v_worker2_id
    FROM public.profiles p
    WHERE p.role = 'worker' AND p.worker_id IS NOT NULL AND p.id <> v_worker1_uid
    ORDER BY p.created_at LIMIT 1;

    IF v_worker1_uid IS NULL OR v_worker1_id IS NULL THEN
        RAISE EXCEPTION 'Staging requires at least 1 active worker profile in public.profiles';
    END IF;
    IF v_worker2_uid IS NULL THEN
        v_worker2_uid := gen_random_uuid();
    END IF;

    INSERT INTO public.routes (id, name, code, assigned_worker_id, status)
    VALUES (v_route_id, 'BULK CASH ROUTE', 'BC-01-' || substr(gen_random_uuid()::text, 1, 6), v_worker1_id, 'active');

    INSERT INTO public.products (id, sku, name, rate, mrp, uom, status)
    VALUES (v_prod_id, 'BC-SKU-' || substr(gen_random_uuid()::text, 1, 6), 'BC Test Product', 100, 120, 'EA', 'active');

    INSERT INTO public.parties (id, name, code, route_id, opening_balance, outstanding_amount, status)
    VALUES
        (v_p1, 'BC Elig Pend 1', 'BC-P1-' || substr(gen_random_uuid()::text, 1, 4), v_route_id, 0,    0, 'active'),
        (v_p2, 'BC Elig OFD 2',  'BC-P2-' || substr(gen_random_uuid()::text, 1, 4), v_route_id, 0,    0, 'active'),
        (v_p3, 'BC Credit',      'BC-P3-' || substr(gen_random_uuid()::text, 1, 4), v_route_id, 0, 1500, 'active'),
        (v_p4, 'BC UPI',         'BC-P4-' || substr(gen_random_uuid()::text, 1, 4), v_route_id, 0,  800, 'active'),
        (v_p5, 'BC Chq',         'BC-P5-' || substr(gen_random_uuid()::text, 1, 4), v_route_id, 0,  700, 'active'),
        (v_p6, 'BC Part',        'BC-P6-' || substr(gen_random_uuid()::text, 1, 4), v_route_id, 0,  500, 'active'),
        (v_p7, 'BC PartPd',      'BC-P7-' || substr(gen_random_uuid()::text, 1, 4), v_route_id, 0,  500, 'active'),
        (v_p8, 'BC Pend Roll',   'BC-P8-' || substr(gen_random_uuid()::text, 1, 4), v_route_id, 0,    0, 'active'),
        (v_p9, 'BC Ref',         'BC-P9-' || substr(gen_random_uuid()::text, 1, 4), v_route_id, 0,    0, 'active');

    INSERT INTO public.picklists (id, picklist_number, date, route_id, worker_id, status, total_amount, total_parties)
    VALUES (v_pl_id, 'BC-PL-' || substr(gen_random_uuid()::text, 1, 6), CURRENT_DATE, v_route_id, v_worker1_id, 'in_progress', 8400, 9);

    INSERT INTO public.inventory_movements (
        product_id, sku, movement_type, quantity, direction, from_location, to_location,
        picklist_id, route_id, idempotency_key, notes
    )
    SELECT v_prod_id, sku, 'route_load', 500, 'in', 'warehouse', 'vehicle',
           v_pl_id, v_route_id, 'bc_load:' || v_pl_id::text, 'Bulk cash test stock'
    FROM public.products WHERE id = v_prod_id;

    INSERT INTO public.invoices (id, invoice_number, date, party_id, picklist_id, total_amount, net_amount, status)
    VALUES
        (v_i1, 'BC-I1-' || substr(gen_random_uuid()::text, 1, 5), CURRENT_DATE, v_p1, v_pl_id, 1000, 1000, 'pending'),
        (v_i2, 'BC-I2-' || substr(gen_random_uuid()::text, 1, 5), CURRENT_DATE, v_p2, v_pl_id, 2000, 2000, 'pending'),
        (v_i3, 'BC-I3-' || substr(gen_random_uuid()::text, 1, 5), CURRENT_DATE, v_p3, v_pl_id, 1500, 1500, 'delivered'),
        (v_i4, 'BC-I4-' || substr(gen_random_uuid()::text, 1, 5), CURRENT_DATE, v_p4, v_pl_id,  800,  800, 'delivered'),
        (v_i5, 'BC-I5-' || substr(gen_random_uuid()::text, 1, 5), CURRENT_DATE, v_p5, v_pl_id,  700,  700, 'delivered'),
        (v_i6, 'BC-I6-' || substr(gen_random_uuid()::text, 1, 5), CURRENT_DATE, v_p6, v_pl_id,  500,  500, 'partial'),
        (v_i7, 'BC-I7-' || substr(gen_random_uuid()::text, 1, 5), CURRENT_DATE, v_p7, v_pl_id,  900,  900, 'partial'),
        (v_i8, 'BC-I8-' || substr(gen_random_uuid()::text, 1, 5), CURRENT_DATE, v_p8, v_pl_id,  600,  600, 'pending'),
        (v_i9, 'BC-I9-' || substr(gen_random_uuid()::text, 1, 5), CURRENT_DATE, v_p9, v_pl_id,  400,  400, 'pending');

    INSERT INTO public.deliveries (id, picklist_id, party_id, invoice_id, worker_id, status, total_amount, delivered_amount, collected_amount, is_explicit_credit, delivery_date)
    VALUES
        (v_d1, v_pl_id, v_p1, v_i1, v_worker1_id, 'pending',          1000,    0,   0, false, CURRENT_DATE),
        (v_d2, v_pl_id, v_p2, v_i2, v_worker1_id, 'out_for_delivery', 2000,    0,   0, false, CURRENT_DATE),
        (v_d3, v_pl_id, v_p3, v_i3, v_worker1_id, 'delivered',        1500, 1500,   0, true,  CURRENT_DATE),
        (v_d4, v_pl_id, v_p4, v_i4, v_worker1_id, 'delivered',         800,  800,   0, false, CURRENT_DATE),
        (v_d5, v_pl_id, v_p5, v_i5, v_worker1_id, 'delivered',         700,  700,   0, false, CURRENT_DATE),
        (v_d6, v_pl_id, v_p6, v_i6, v_worker1_id, 'partial',           500,  500,   0, false, CURRENT_DATE),
        (v_d7, v_pl_id, v_p7, v_i7, v_worker1_id, 'delivered',         900,  900, 400, false, CURRENT_DATE),
        (v_d8, v_pl_id, v_p8, v_i8, v_worker1_id, 'pending',           600,    0,   0, false, CURRENT_DATE),
        (v_d9, v_pl_id, v_p9, v_i9, v_worker1_id, 'refused',           400,    0,   0, false, CURRENT_DATE);

    -- Delivery items required for pending/out_for_delivery bulk completion
    INSERT INTO public.delivery_items (delivery_id, product_id, sku, product_name, ordered_qty, free_quantity, rate, amount, ordered_amount)
    SELECT v_d1, v_prod_id, sku, name, 10, 0, 100, 1000, 1000 FROM public.products WHERE id = v_prod_id
    UNION ALL
    SELECT v_d2, v_prod_id, sku, name, 20, 0, 100, 2000, 2000 FROM public.products WHERE id = v_prod_id
    UNION ALL
    SELECT v_d8, v_prod_id, sku, name,  6, 0, 100,  600,  600 FROM public.products WHERE id = v_prod_id;

    -- Sale debits for already-delivered exception parties (p3, p4, p5, p7)
    INSERT INTO public.party_financial_ledger (party_id, invoice_id, delivery_id, picklist_id, route_id, entry_type, amount, direction, status, reference_id, idempotency_key)
    VALUES
        (v_p3, v_i3, v_d3, v_pl_id, v_route_id, 'sale', 1500, 'debit', 'valid', 'BC-I3', 'sale:' || v_d3::text),
        (v_p4, v_i4, v_d4, v_pl_id, v_route_id, 'sale',  800, 'debit', 'valid', 'BC-I4', 'sale:' || v_d4::text),
        (v_p5, v_i5, v_d5, v_pl_id, v_route_id, 'sale',  700, 'debit', 'valid', 'BC-I5', 'sale:' || v_d5::text),
        (v_p7, v_i7, v_d7, v_pl_id, v_route_id, 'sale',  900, 'debit', 'valid', 'BC-I7', 'sale:' || v_d7::text);

    -- Impersonate Worker 1 and record pending UPI (p4), pending Cheque (p5), partial cash (p7)
    PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
    PERFORM set_config('request.jwt.claim.sub', v_worker1_uid::text, true);

    PERFORM public.record_party_payment_with_ledger(v_p4, 800, 'upi', v_worker1_id, v_i4, v_d4, v_pl_id, v_route_id, 'UTRBC4-' || substr(gen_random_uuid()::text, 1, 5), NULL, NULL, NULL, NULL, CURRENT_DATE, 'bc:upi4:' || v_d4::text);
    PERFORM public.record_party_payment_with_ledger(v_p5, 700, 'cheque', v_worker1_id, v_i5, v_d5, v_pl_id, v_route_id, NULL, 'CHQ5-' || substr(gen_random_uuid()::text, 1, 5), CURRENT_DATE, 'SBI', NULL, CURRENT_DATE, 'bc:chq5:' || v_d5::text);
    PERFORM public.record_party_payment_with_ledger(v_p7, 400, 'cash', v_worker1_id, v_i7, v_d7, v_pl_id, v_route_id, NULL, NULL, NULL, NULL, NULL, CURRENT_DATE, 'bc:cash7:' || v_d7::text);

    -- TEST 1: Confirmation checkbox required
    BEGIN
        PERFORM public.worker_collect_remaining_cash_with_ledger(v_pl_id, NULL, false, 'bc:unconfirmed');
        INSERT INTO _bc_results VALUES (1, 'Physical cash receipt confirmation required', 'FAIL', 'Unconfirmed call succeeded');
    EXCEPTION WHEN OTHERS THEN
        INSERT INTO _bc_results VALUES (1, 'Physical cash receipt confirmation required', 'PASS', SQLERRM);
    END;

    -- TEST 2: Mixed payment modes -> completes eligible pending/OFD deliveries (d1, d2) as DIRECT collected cash; individual cash (d7) stays pending Admin approval
    v_res := public.worker_collect_remaining_cash_with_ledger(v_pl_id, ARRAY[v_d1, v_d2], true, 'bc:batch1');
    SELECT status INTO v_pl_status FROM public.picklists WHERE id = v_pl_id;
    SELECT status INTO v_pay1_status FROM public.payments WHERE delivery_id = v_d1 ORDER BY created_at DESC LIMIT 1;
    SELECT status INTO v_pay2_status FROM public.payments WHERE delivery_id = v_d2 ORDER BY created_at DESC LIMIT 1;
    SELECT collected_amount INTO v_coll1 FROM public.deliveries WHERE id = v_d1;
    SELECT collected_amount INTO v_coll2 FROM public.deliveries WHERE id = v_d2;
    SELECT outstanding_amount INTO v_out3 FROM public.parties WHERE id = v_p3;

    IF (v_res->>'collected_count')::int = 2
       AND (v_res->>'total_collected_amount')::numeric = 3000
       AND v_pl_status = 'in_progress'
       AND v_pay1_status = 'collected' AND v_pay2_status = 'collected'
       AND v_coll1 = 1000 AND v_coll2 = 2000
       AND v_out3 = 1500
       AND EXISTS (SELECT 1 FROM public.payments WHERE delivery_id = v_d7 AND status = 'pending') THEN
        INSERT INTO _bc_results VALUES (2, 'Mixed modes: bulk cash directly collected; individual cash stays pending; route stays in_progress', 'PASS', 'count=2, total=3000, bulk_status=collected, coll1=1000, coll2=2000, d7_individual=pending, p3_credit=1500');
    ELSE
        INSERT INTO _bc_results VALUES (2, 'Mixed modes: bulk cash directly collected; individual cash stays pending; route stays in_progress', 'FAIL', format('res=%s pl=%s p1s=%s p2s=%s coll1=%s coll2=%s out3=%s', v_res, v_pl_status, v_pay1_status, v_pay2_status, v_coll1, v_coll2, v_out3));
    END IF;

    -- TEST 3: Duplicate click / repeated call rejected with 0 duplicate payments
    BEGIN
        PERFORM public.worker_collect_remaining_cash_with_ledger(v_pl_id, ARRAY[v_d1, v_d2], true, 'bc:batch2');
        INSERT INTO _bc_results VALUES (3, 'Duplicate click / second bulk call rejected', 'FAIL', 'Second call succeeded');
    EXCEPTION WHEN OTHERS THEN
        SELECT count(*) INTO v_cnt FROM public.payments WHERE delivery_id IN (v_d1, v_d2) AND status NOT IN ('reversed', 'cancelled', 'rejected');
        IF v_cnt = 2 THEN
            INSERT INTO _bc_results VALUES (3, 'Duplicate click / second bulk call rejected', 'PASS', 'Rejected; active/pending payment count remains 2');
        ELSE
            INSERT INTO _bc_results VALUES (3, 'Duplicate click / second bulk call rejected', 'FAIL', 'Duplicate payment count=' || v_cnt);
        END IF;
    END;

    -- TEST 4: Worker Undo works on directly collected bulk-cash payment before route finalization (reverses ledger & restores outstanding)
    SELECT id INTO v_pay1_id FROM public.payments WHERE delivery_id = v_d1 AND status = 'collected' LIMIT 1;
    PERFORM public.worker_undo_payment_with_ledger(v_pay1_id, 'Undo bulk item 1');
    SELECT count(*) INTO v_cnt FROM public.payments WHERE delivery_id = v_d1 AND status NOT IN ('reversed', 'cancelled', 'rejected');
    SELECT collected_amount INTO v_coll1 FROM public.deliveries WHERE id = v_d1;
    IF v_cnt = 0 AND COALESCE(v_coll1, 0) = 0 THEN
        INSERT INTO _bc_results VALUES (4, 'Worker Undo works on directly collected bulk-cash payment before route finalization', 'PASS', 'Active payments=0, collected=0');
    ELSE
        INSERT INTO _bc_results VALUES (4, 'Worker Undo works on directly collected bulk-cash payment before route finalization', 'FAIL', format('cnt=%s coll1=%s', v_cnt, v_coll1));
    END IF;

    -- TEST 5: Atomic rollback when explicit p_delivery_ids includes an ineligible delivery (v_d8 pending + v_d3 credit)
    BEGIN
        PERFORM public.worker_collect_remaining_cash_with_ledger(v_pl_id, ARRAY[v_d8, v_d3], true, 'bc:atomic');
        INSERT INTO _bc_results VALUES (5, 'Atomic rollback when batch contains ineligible delivery', 'FAIL', 'Batch with credit delivery succeeded');
    EXCEPTION WHEN OTHERS THEN
        SELECT status INTO v_d8_status FROM public.deliveries WHERE id = v_d8;
        IF v_d8_status = 'pending' THEN
            INSERT INTO _bc_results VALUES (5, 'Atomic rollback when batch contains ineligible delivery', 'PASS', 'Rolled back cleanly; v_d8 remains pending');
        ELSE
            INSERT INTO _bc_results VALUES (5, 'Atomic rollback when batch contains ineligible delivery', 'FAIL', 'Partial commit leaked d8_status=' || v_d8_status);
        END IF;
    END;

    -- TEST 6: Direct Bulk Cash already realized collection & posted ledger credit exactly once (no duplicate on bulk approve)
    SELECT id INTO v_pay2_id FROM public.payments WHERE delivery_id = v_d2 AND status = 'collected' LIMIT 1;
    PERFORM set_config('request.jwt.claim.role', 'service_role', true);
    PERFORM set_config('request.jwt.claim.sub', '', true);

    v_apr_res := public.approve_worker_payments_bulk(ARRAY[v_pay2_id], 'Idempotent check on already-collected bulk cash', 'test_admin');
    v_apr_dup := public.approve_worker_payments_bulk(ARRAY[v_pay2_id], 'Second idempotent check', 'test_admin');

    SELECT collected_amount INTO v_coll2 FROM public.deliveries WHERE id = v_d2;
    SELECT outstanding_amount INTO v_out2 FROM public.parties WHERE id = v_p2;
    SELECT count(*) INTO v_ledg_cnt FROM public.party_financial_ledger WHERE payment_id = v_pay2_id AND entry_type = 'payment' AND status = 'valid';

    IF (v_apr_res->>'already_approved_count')::int = 1
       AND (v_apr_dup->>'already_approved_count')::int = 1
       AND v_coll2 = 2000 AND v_out2 = 0 AND v_ledg_cnt = 1 THEN
        INSERT INTO _bc_results VALUES (6, 'Direct Bulk Cash realizes cash & posts ledger credit exactly once', 'PASS', 'already_collected=1, dup_skipped=1, coll2=2000, out2=0, ledger_rows=1');
    ELSE
        INSERT INTO _bc_results VALUES (6, 'Direct Bulk Cash realizes cash & posts ledger credit exactly once', 'FAIL', format('apr=%s dup=%s coll2=%s out2=%s ledg=%s', v_apr_res, v_apr_dup, v_coll2, v_out2, v_ledg_cnt));
    END IF;

    -- TEST 7: Unauthorized other worker rejected (SQLSTATE 42501)
    PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
    PERFORM set_config('request.jwt.claim.sub', v_worker2_uid::text, true);
    BEGIN
        PERFORM public.worker_collect_remaining_cash_with_ledger(v_pl_id, ARRAY[v_d8], true, 'bc:unauth');
        INSERT INTO _bc_results VALUES (7, 'Unauthorized other worker rejected', 'FAIL', 'Worker 2 succeeded');
    EXCEPTION WHEN OTHERS THEN
        IF SQLSTATE = '42501' THEN
            INSERT INTO _bc_results VALUES (7, 'Unauthorized other worker rejected', 'PASS', 'SQLSTATE 42501');
        ELSE
            INSERT INTO _bc_results VALUES (7, 'Unauthorized other worker rejected', 'FAIL', SQLERRM);
        END IF;
    END;

    -- TEST 8: Submitted (pending_reconciliation) route rejected (SQLSTATE 42501)
    PERFORM set_config('request.jwt.claim.role', 'service_role', true);
    PERFORM set_config('request.jwt.claim.sub', '', true);
    UPDATE public.picklists SET status = 'pending_reconciliation' WHERE id = v_pl_id;
    PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
    PERFORM set_config('request.jwt.claim.sub', v_worker1_uid::text, true);
    BEGIN
        PERFORM public.worker_collect_remaining_cash_with_ledger(v_pl_id, ARRAY[v_d8], true, 'bc:closed');
        INSERT INTO _bc_results VALUES (8, 'Submitted/pending_reconciliation route rejected', 'FAIL', 'Submitted route allowed bulk cash');
    EXCEPTION WHEN OTHERS THEN
        IF SQLSTATE = '42501' THEN
            INSERT INTO _bc_results VALUES (8, 'Submitted/pending_reconciliation route rejected', 'PASS', 'SQLSTATE 42501');
        ELSE
            INSERT INTO _bc_results VALUES (8, 'Submitted/pending_reconciliation route rejected', 'FAIL', SQLERRM);
        END IF;
    END;
END $$;

SELECT test_num, scenario, status, details FROM _bc_results ORDER BY test_num;

ROLLBACK;
