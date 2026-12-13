-- ============================================================================
-- Worker Collect All Remaining Cash Staging Regression Suite (Transactional Rollback)
-- ============================================================================
BEGIN;

CREATE TEMP TABLE _bc_results (
    test_num int,
    scenario text,
    status text,
    details text
) ON COMMIT DROP;
GRANT ALL ON TABLE _bc_results TO authenticated;

DO $$
DECLARE
    v_worker1_uid uuid;
    v_worker2_uid uuid;
    v_route_id uuid := gen_random_uuid();
    v_pl_id uuid := gen_random_uuid();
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
    v_pl_status text;
    v_pay1_id uuid;
    v_out1 numeric(12, 2);
    v_out2 numeric(12, 2);
    v_out3 numeric(12, 2);
    v_coll1 numeric(12, 2);
    v_cnt int;
BEGIN
    SELECT id INTO v_worker1_uid FROM public.workers WHERE status = 'active' ORDER BY created_at LIMIT 1;
    SELECT id INTO v_worker2_uid FROM public.workers WHERE status = 'active' AND id <> v_worker1_uid ORDER BY created_at LIMIT 1;

    INSERT INTO public.routes (id, name, code, assigned_worker_id, status)
    VALUES (v_route_id, 'BULK CASH ROUTE', 'BC-01', v_worker1_uid, 'active');

    INSERT INTO public.parties (id, name, code, route_id, opening_balance, outstanding_amount, status)
    VALUES
        (v_p1, 'BC Elig 1', 'BC-P1', v_route_id, 0, 1000, 'active'),
        (v_p2, 'BC Elig 2', 'BC-P2', v_route_id, 0, 2000, 'active'),
        (v_p3, 'BC Credit', 'BC-P3', v_route_id, 0, 1500, 'active'),
        (v_p4, 'BC UPI',    'BC-P4', v_route_id, 0,  800, 'active'),
        (v_p5, 'BC Chq',    'BC-P5', v_route_id, 0,  700, 'active'),
        (v_p6, 'BC Part',   'BC-P6', v_route_id, 0,  500, 'active'),
        (v_p7, 'BC PartPd', 'BC-P7', v_route_id, 0,  500, 'active'),
        (v_p8, 'BC Pend',   'BC-P8', v_route_id, 0,    0, 'active'),
        (v_p9, 'BC Ref',    'BC-P9', v_route_id, 0,    0, 'active');

    INSERT INTO public.picklists (id, picklist_number, date, route_id, worker_id, status, total_amount, total_parties)
    VALUES (v_pl_id, 'BC-PL-001', CURRENT_DATE, v_route_id, v_worker1_uid, 'in_progress', 8400, 9);

    INSERT INTO public.invoices (id, invoice_number, date, billing_date, party_id, picklist_id, total_amount, net_amount, status)
    VALUES
        (v_i1, 'BC-I1', CURRENT_DATE, CURRENT_DATE, v_p1, v_pl_id, 1000, 1000, 'delivered'),
        (v_i2, 'BC-I2', CURRENT_DATE, CURRENT_DATE, v_p2, v_pl_id, 2000, 2000, 'delivered'),
        (v_i3, 'BC-I3', CURRENT_DATE, CURRENT_DATE, v_p3, v_pl_id, 1500, 1500, 'delivered'),
        (v_i4, 'BC-I4', CURRENT_DATE, CURRENT_DATE, v_p4, v_pl_id,  800,  800, 'delivered'),
        (v_i5, 'BC-I5', CURRENT_DATE, CURRENT_DATE, v_p5, v_pl_id,  700,  700, 'delivered'),
        (v_i6, 'BC-I6', CURRENT_DATE, CURRENT_DATE, v_p6, v_pl_id,  500,  500, 'partial'),
        (v_i7, 'BC-I7', CURRENT_DATE, CURRENT_DATE, v_p7, v_pl_id,  900,  900, 'partial'),
        (v_i8, 'BC-I8', CURRENT_DATE, CURRENT_DATE, v_p8, v_pl_id,  600,  600, 'pending'),
        (v_i9, 'BC-I9', CURRENT_DATE, CURRENT_DATE, v_p9, v_pl_id,  400,  400, 'refused');

    INSERT INTO public.deliveries (id, picklist_id, party_id, invoice_id, worker_id, status, total_amount, delivered_amount, collected_amount, is_explicit_credit, delivery_date)
    VALUES
        (v_d1, v_pl_id, v_p1, v_i1, v_worker1_uid, 'delivered', 1000, 1000,   0, false, CURRENT_DATE),
        (v_d2, v_pl_id, v_p2, v_i2, v_worker1_uid, 'delivered', 2000, 2000,   0, false, CURRENT_DATE),
        (v_d3, v_pl_id, v_p3, v_i3, v_worker1_uid, 'delivered', 1500, 1500,   0, true,  CURRENT_DATE),
        (v_d4, v_pl_id, v_p4, v_i4, v_worker1_uid, 'delivered',  800,  800,   0, false, CURRENT_DATE),
        (v_d5, v_pl_id, v_p5, v_i5, v_worker1_uid, 'delivered',  700,  700,   0, false, CURRENT_DATE),
        (v_d6, v_pl_id, v_p6, v_i6, v_worker1_uid, 'partial',    500,  500,   0, false, CURRENT_DATE),
        (v_d7, v_pl_id, v_p7, v_i7, v_worker1_uid, 'delivered',  900,  900, 400, false, CURRENT_DATE),
        (v_d8, v_pl_id, v_p8, v_i8, v_worker1_uid, 'pending',    600,    0,   0, false, CURRENT_DATE),
        (v_d9, v_pl_id, v_p9, v_i9, v_worker1_uid, 'refused',    400,    0,   0, false, CURRENT_DATE);

    -- Sale debits for delivered parties
    INSERT INTO public.party_financial_ledger (party_id, invoice_id, delivery_id, picklist_id, route_id, entry_type, amount, direction, status, reference_id, idempotency_key)
    VALUES
        (v_p1, v_i1, v_d1, v_pl_id, v_route_id, 'sale', 1000, 'debit', 'valid', 'BC-I1', 'sale:' || v_d1::text),
        (v_p2, v_i2, v_d2, v_pl_id, v_route_id, 'sale', 2000, 'debit', 'valid', 'BC-I2', 'sale:' || v_d2::text),
        (v_p3, v_i3, v_d3, v_pl_id, v_route_id, 'sale', 1500, 'debit', 'valid', 'BC-I3', 'sale:' || v_d3::text);

    -- Impersonate Worker 1 and record pending UPI (p4), pending Cheque (p5), partial cash (p7)
    PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
    PERFORM set_config('request.jwt.claim.sub', v_worker1_uid::text, true);
    PERFORM set_config('role', 'authenticated', true);

    PERFORM public.record_party_payment_with_ledger(v_p4, 800, 'upi', v_worker1_uid, v_i4, v_d4, v_pl_id, v_route_id, 'UTRBC4', NULL, NULL, NULL, NULL, CURRENT_DATE, 'bc:upi4');
    PERFORM public.record_party_payment_with_ledger(v_p5, 700, 'cheque', v_worker1_uid, v_i5, v_d5, v_pl_id, v_route_id, NULL, 'CHQ5', CURRENT_DATE, 'SBI', NULL, CURRENT_DATE, 'bc:chq5');
    PERFORM public.record_party_payment_with_ledger(v_p7, 400, 'cash', v_worker1_uid, v_i7, v_d7, v_pl_id, v_route_id, NULL, NULL, NULL, NULL, NULL, CURRENT_DATE, 'bc:cash7');

    -- TEST 1: Confirmation checkbox required
    BEGIN
        PERFORM public.worker_collect_remaining_cash_with_ledger(v_pl_id, NULL, false, 'bc:unconfirmed');
        INSERT INTO _bc_results VALUES (1, 'Physical cash receipt confirmation required', 'FAIL', 'Unconfirmed call succeeded');
    EXCEPTION WHEN OTHERS THEN
        INSERT INTO _bc_results VALUES (1, 'Physical cash receipt confirmation required', 'PASS', SQLERRM);
    END;

    -- TEST 2: Mixed payment modes & eligibility + route not auto-submitted
    v_res := public.worker_collect_remaining_cash_with_ledger(v_pl_id, NULL, true, 'bc:batch1');
    SELECT status INTO v_pl_status FROM public.picklists WHERE id = v_pl_id;
    SELECT outstanding_amount INTO v_out1 FROM public.parties WHERE id = v_p1;
    SELECT outstanding_amount INTO v_out2 FROM public.parties WHERE id = v_p2;
    SELECT outstanding_amount INTO v_out3 FROM public.parties WHERE id = v_p3;

    IF (v_res->>'collected_count')::int = 2
       AND (v_res->>'total_collected_amount')::numeric = 3000
       AND v_pl_status = 'in_progress'
       AND v_out1 = 0 AND v_out2 = 0 AND v_out3 = 1500 THEN
        INSERT INTO _bc_results VALUES (2, 'Mixed modes: collects only eligible unpaid (2 parties, 3000); route stays in_progress', 'PASS', 'count=2, total=3000, status=in_progress, p3_credit=1500');
    ELSE
        INSERT INTO _bc_results VALUES (2, 'Mixed modes: collects only eligible unpaid (2 parties, 3000); route stays in_progress', 'FAIL', format('res=%s pl=%s out1=%s out2=%s out3=%s', v_res, v_pl_status, v_out1, v_out2, v_out3));
    END IF;

    -- TEST 3: Duplicate click / repeated call rejected with 0 duplicate payments
    BEGIN
        PERFORM public.worker_collect_remaining_cash_with_ledger(v_pl_id, NULL, true, 'bc:batch2');
        INSERT INTO _bc_results VALUES (3, 'Duplicate click / second bulk call rejected', 'FAIL', 'Second call succeeded');
    EXCEPTION WHEN OTHERS THEN
        SELECT count(*) INTO v_cnt FROM public.payments WHERE delivery_id IN (v_d1, v_d2) AND status = 'collected';
        IF v_cnt = 2 THEN
            INSERT INTO _bc_results VALUES (3, 'Duplicate click / second bulk call rejected', 'PASS', 'Rejected; payment count remains 2');
        ELSE
            INSERT INTO _bc_results VALUES (3, 'Duplicate click / second bulk call rejected', 'FAIL', 'Duplicate payment count=' || v_cnt);
        END IF;
    END;

    -- TEST 4: Worker Undo compatibility on bulk-collected payment
    SELECT id INTO v_pay1_id FROM public.payments WHERE delivery_id = v_d1 AND status = 'collected' LIMIT 1;
    PERFORM public.worker_undo_payment_with_ledger(v_pay1_id, 'Undo bulk item 1');
    SELECT outstanding_amount INTO v_out1 FROM public.parties WHERE id = v_p1;
    SELECT collected_amount INTO v_coll1 FROM public.deliveries WHERE id = v_d1;
    IF v_out1 = 1000 AND v_coll1 = 0 THEN
        INSERT INTO _bc_results VALUES (4, 'Worker Undo works on bulk-collected payment & restores balance', 'PASS', 'Party 1 outstanding=1000, collected=0');
    ELSE
        INSERT INTO _bc_results VALUES (4, 'Worker Undo works on bulk-collected payment & restores balance', 'FAIL', format('out1=%s coll1=%s', v_out1, v_coll1));
    END IF;

    -- TEST 5: Atomic rollback when explicit p_delivery_ids includes an ineligible delivery (v_d1 + v_d3)
    BEGIN
        PERFORM public.worker_collect_remaining_cash_with_ledger(v_pl_id, ARRAY[v_d1, v_d3], true, 'bc:atomic');
        INSERT INTO _bc_results VALUES (5, 'Atomic rollback when batch contains ineligible delivery', 'FAIL', 'Batch with credit delivery succeeded');
    EXCEPTION WHEN OTHERS THEN
        SELECT collected_amount INTO v_coll1 FROM public.deliveries WHERE id = v_d1;
        IF v_coll1 = 0 THEN
            INSERT INTO _bc_results VALUES (5, 'Atomic rollback when batch contains ineligible delivery', 'PASS', 'Rolled back cleanly; v_d1 collected remains 0');
        ELSE
            INSERT INTO _bc_results VALUES (5, 'Atomic rollback when batch contains ineligible delivery', 'FAIL', 'Partial commit leaked coll1=' || v_coll1);
        END IF;
    END;

    -- TEST 6: Unauthorized other worker rejected (SQLSTATE 42501)
    PERFORM set_config('request.jwt.claim.sub', v_worker2_uid::text, true);
    BEGIN
        PERFORM public.worker_collect_remaining_cash_with_ledger(v_pl_id, ARRAY[v_d1], true, 'bc:unauth');
        INSERT INTO _bc_results VALUES (6, 'Unauthorized other worker rejected', 'FAIL', 'Worker 2 succeeded');
    EXCEPTION WHEN OTHERS THEN
        IF SQLSTATE = '42501' THEN
            INSERT INTO _bc_results VALUES (6, 'Unauthorized other worker rejected', 'PASS', 'SQLSTATE 42501');
        ELSE
            INSERT INTO _bc_results VALUES (6, 'Unauthorized other worker rejected', 'FAIL', SQLERRM);
        END IF;
    END;

    -- TEST 7: Submitted (pending_reconciliation) route rejected (SQLSTATE 42501)
    PERFORM set_config('role', 'service_role', true);
    UPDATE public.picklists SET status = 'pending_reconciliation' WHERE id = v_pl_id;
    PERFORM set_config('role', 'authenticated', true);
    PERFORM set_config('request.jwt.claim.sub', v_worker1_uid::text, true);
    BEGIN
        PERFORM public.worker_collect_remaining_cash_with_ledger(v_pl_id, ARRAY[v_d1], true, 'bc:closed');
        INSERT INTO _bc_results VALUES (7, 'Submitted/pending_reconciliation route rejected', 'FAIL', 'Submitted route allowed bulk cash');
    EXCEPTION WHEN OTHERS THEN
        IF SQLSTATE = '42501' THEN
            INSERT INTO _bc_results VALUES (7, 'Submitted/pending_reconciliation route rejected', 'PASS', 'SQLSTATE 42501');
        ELSE
            INSERT INTO _bc_results VALUES (7, 'Submitted/pending_reconciliation route rejected', 'FAIL', SQLERRM);
        END IF;
    END;
END $$;

SELECT test_num, scenario, status, details FROM _bc_results ORDER BY test_num;

ROLLBACK;
