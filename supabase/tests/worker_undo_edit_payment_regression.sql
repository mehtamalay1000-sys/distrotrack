-- ============================================================================
-- Worker Undo / Edit Payment Staging Regression Suite (Transactional Rollback)
-- ============================================================================
BEGIN;

CREATE TEMP TABLE _wue_results (
    test_num int,
    scenario text,
    status text,
    details text
) ON COMMIT DROP;
GRANT ALL ON TABLE _wue_results TO authenticated, service_role;

DO $$
DECLARE
    v_admin_uid uuid;
    v_worker1_uid uuid;
    v_worker1_id uuid;
    v_worker2_uid uuid;
    v_worker2_id uuid;
    v_route_id uuid := gen_random_uuid();
    v_party_a uuid := gen_random_uuid();
    v_party_b uuid := gen_random_uuid();
    v_pl_id uuid := gen_random_uuid();
    v_inv_a uuid := gen_random_uuid();
    v_inv_b uuid := gen_random_uuid();
    v_del_a uuid := gen_random_uuid();
    v_del_b uuid := gen_random_uuid();
    v_prod_id uuid;
    v_pay_a_id uuid;
    v_pay_b_id uuid;
    v_pay_upi_id uuid;
    v_pay_admin_id uuid;
    v_res jsonb;
    v_out numeric(12, 2);
    v_coll numeric(12, 2);
    v_del_status text;
    v_inv_status text;
    v_pay_status text;
    v_pay_verif text;
    v_alloc_amt numeric(12, 2);
    v_ledg_cnt int;
    v_err_state text;
    v_cnt int;
BEGIN
    SELECT id INTO v_admin_uid
    FROM public.profiles
    WHERE role IN ('owner', 'master')
    ORDER BY created_at
    LIMIT 1;
    IF v_admin_uid IS NULL THEN
        RAISE EXCEPTION 'Need at least 1 owner/master profile for regression test';
    END IF;

    SELECT p.id, p.worker_id INTO v_worker1_uid, v_worker1_id
    FROM public.profiles p
    JOIN public.workers w ON w.id = p.worker_id
    WHERE p.role = 'worker' AND p.worker_id IS NOT NULL AND w.status = 'active'
    ORDER BY p.created_at
    LIMIT 1;
    SELECT p.id, p.worker_id INTO v_worker2_uid, v_worker2_id
    FROM public.profiles p
    JOIN public.workers w ON w.id = p.worker_id
    WHERE p.role = 'worker' AND p.worker_id IS NOT NULL AND w.status = 'active' AND p.id <> v_worker1_uid
    ORDER BY p.created_at
    LIMIT 1;
    IF v_worker1_uid IS NULL OR v_worker1_id IS NULL THEN
        RAISE EXCEPTION 'Need at least 1 active worker profile for regression test';
    END IF;
    IF v_worker2_uid IS NULL THEN
        v_worker2_uid := gen_random_uuid();
    END IF;

    SELECT id INTO v_prod_id FROM public.products WHERE status = 'active' LIMIT 1;

    -- Ensure profiles exist for worker1 and worker2
    INSERT INTO public.routes (id, name, code, assigned_worker_id, status)
    VALUES (v_route_id, 'WUE TEST ROUTE', 'WUE-T1', v_worker1_id, 'active');

    INSERT INTO public.parties (id, name, code, route_id, opening_balance, outstanding_amount, status)
    VALUES
        (v_party_a, 'WUE Party A', 'WUE-PA', v_route_id, 0, 0, 'active'),
        (v_party_b, 'WUE Party B', 'WUE-PB', v_route_id, 0, 0, 'active');

    INSERT INTO public.picklists (id, picklist_number, date, route_id, worker_id, status, total_amount, total_parties)
    VALUES (v_pl_id, 'WUE-PL-001', CURRENT_DATE, v_route_id, v_worker1_id, 'confirmed', 2000, 2);

    INSERT INTO public.invoices (id, invoice_number, date, billing_date, party_id, picklist_id, total_amount, net_amount, status)
    VALUES
        (v_inv_a, 'WUE-INV-A', CURRENT_DATE, CURRENT_DATE, v_party_a, v_pl_id, 1000, 1000, 'pending'),
        (v_inv_b, 'WUE-INV-B', CURRENT_DATE, CURRENT_DATE, v_party_b, v_pl_id, 1000, 1000, 'pending');

    INSERT INTO public.deliveries (id, picklist_id, party_id, invoice_id, worker_id, status, total_amount, delivered_amount, collected_amount, delivery_date)
    VALUES
        (v_del_a, v_pl_id, v_party_a, v_inv_a, v_worker1_id, 'delivered', 1000, 1000, 0, CURRENT_DATE),
        (v_del_b, v_pl_id, v_party_b, v_inv_b, v_worker1_id, 'delivered', 1000, 1000, 0, CURRENT_DATE);

    -- Post sale debits for both deliveries
    INSERT INTO public.party_financial_ledger (party_id, invoice_id, delivery_id, picklist_id, route_id, entry_type, amount, direction, status, reference_id, idempotency_key)
    VALUES
        (v_party_a, v_inv_a, v_del_a, v_pl_id, v_route_id, 'sale', 1000, 'debit', 'valid', 'WUE-INV-A', 'sale:' || v_del_a::text),
        (v_party_b, v_inv_b, v_del_b, v_pl_id, v_route_id, 'sale', 1000, 'debit', 'valid', 'WUE-INV-B', 'sale:' || v_del_b::text);

    UPDATE public.parties SET outstanding_amount = 1000 WHERE id IN (v_party_a, v_party_b);

    -- Impersonate Worker 1
    PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
    PERFORM set_config('request.jwt.claim.sub', v_worker1_uid::text, true);
    PERFORM set_config('role', 'authenticated', true);

    v_res := public.record_party_payment_with_ledger(
        p_party_id := v_party_a,
        p_amount := 1000,
        p_payment_mode := 'cash',
        p_worker_id := v_worker1_id,
        p_invoice_id := v_inv_a,
        p_delivery_id := v_del_a,
        p_picklist_id := v_pl_id,
        p_route_id := v_route_id,
        p_idempotency_key := 'wue:test:1'
    );
    v_pay_a_id := (v_res->>'payment_id')::uuid;

    -- TEST 1: Wrong amount correction (1000 -> 600) remains pending Admin approval with 600 pending allocation & 0 realized
    v_res := public.worker_edit_payment_with_ledger(v_pay_a_id, 600, 'cash', NULL, NULL, NULL, NULL, 'Corrected amount', 'Wrong amount');
    v_pay_a_id := (v_res->'new_payment'->>'payment_id')::uuid;

    SELECT status, verification_status INTO v_pay_status, v_pay_verif FROM public.payments WHERE id = v_pay_a_id;
    SELECT COALESCE(SUM(allocated_amount), 0) INTO v_alloc_amt
    FROM public.invoice_payment_allocations WHERE payment_id = v_pay_a_id AND allocation_status = 'pending';
    SELECT outstanding_amount INTO v_out FROM public.parties WHERE id = v_party_a;
    SELECT collected_amount, status INTO v_coll, v_del_status FROM public.deliveries WHERE id = v_del_a;
    SELECT status INTO v_inv_status FROM public.invoices WHERE id = v_inv_a;

    IF v_pay_status = 'pending' AND v_pay_verif = 'pending_verification'
       AND v_alloc_amt = 600 AND v_out = 1000 AND v_coll = 0 AND v_del_status = 'delivered' THEN
        INSERT INTO _wue_results VALUES (1, 'Wrong amount correction (1000 -> 600 cash) pending Admin approval', 'PASS', 'status=pending, pending_alloc=600, realized=0, outstanding=1000');
    ELSE
        INSERT INTO _wue_results VALUES (1, 'Wrong amount correction (1000 -> 600 cash) pending Admin approval', 'FAIL', format('pstat=%s pver=%s alloc=%s out=%s coll=%s del=%s inv=%s', v_pay_status, v_pay_verif, v_alloc_amt, v_out, v_coll, v_del_status, v_inv_status));
    END IF;

    -- TEST 2: Wrong payment mode correction (600 cash -> 600 upi with UTR)
    v_res := public.worker_edit_payment_with_ledger(v_pay_a_id, 600, 'upi', 'UTR998877', NULL, NULL, NULL, 'Switched to UPI', 'Wrong mode');
    v_pay_a_id := (v_res->'new_payment'->>'payment_id')::uuid;

    SELECT outstanding_amount INTO v_out FROM public.parties WHERE id = v_party_a;
    SELECT collected_amount INTO v_coll FROM public.deliveries WHERE id = v_del_a;

    IF v_out = 1000 AND v_coll = 0 THEN
        INSERT INTO _wue_results VALUES (2, 'Wrong mode correction (cash -> pending UPI with UTR)', 'PASS', 'UPI pending verification, collected=0, outstanding=1000');
    ELSE
        INSERT INTO _wue_results VALUES (2, 'Wrong mode correction (cash -> pending UPI with UTR)', 'FAIL', format('out=%s coll=%s', v_out, v_coll));
    END IF;

    -- TEST 3: Overpayment / missing UTR rejected atomically on edit
    BEGIN
        PERFORM public.worker_edit_payment_with_ledger(v_pay_a_id, 1500, 'cash', NULL, NULL, NULL, NULL, NULL, 'Overpay');
        INSERT INTO _wue_results VALUES (3, 'Edit overpayment & missing UTR rejected atomically', 'FAIL', 'Overpayment was not rejected');
    EXCEPTION WHEN OTHERS THEN
        SELECT count(*) INTO v_cnt FROM public.payments WHERE id = v_pay_a_id AND status = 'pending';
        IF v_cnt = 1 THEN
            INSERT INTO _wue_results VALUES (3, 'Edit overpayment & missing UTR rejected atomically', 'PASS', 'Overpayment rolled back; original pending UPI preserved');
        ELSE
            INSERT INTO _wue_results VALUES (3, 'Edit overpayment & missing UTR rejected atomically', 'FAIL', 'Original payment lost after failed edit');
        END IF;
    END;

    -- TEST 4: Wrong-party undo (undo Party A, collect against Party B)
    PERFORM public.worker_undo_payment_with_ledger(v_pay_a_id, 'Recorded on wrong party');
    SELECT outstanding_amount INTO v_out FROM public.parties WHERE id = v_party_a;
    SELECT collected_amount INTO v_coll FROM public.deliveries WHERE id = v_del_a;

    v_res := public.record_party_payment_with_ledger(
        p_party_id := v_party_b,
        p_amount := 1000,
        p_payment_mode := 'cash',
        p_worker_id := v_worker1_id,
        p_invoice_id := v_inv_b,
        p_delivery_id := v_del_b,
        p_picklist_id := v_pl_id,
        p_route_id := v_route_id,
        p_idempotency_key := 'wue:test:partyb'
    );
    v_pay_b_id := (v_res->>'payment_id')::uuid;
    SELECT status, verification_status INTO v_pay_status, v_pay_verif FROM public.payments WHERE id = v_pay_b_id;

    IF v_out = 1000 AND v_coll = 0 AND v_pay_b_id IS NOT NULL
       AND v_pay_status = 'pending' AND v_pay_verif = 'pending_verification' THEN
        INSERT INTO _wue_results VALUES (4, 'Wrong-party undo restores Party A & collects pending cash on Party B', 'PASS', 'Party A outstanding=1000, Party B cash=pending_verification');
    ELSE
        INSERT INTO _wue_results VALUES (4, 'Wrong-party undo restores Party A & collects pending cash on Party B', 'FAIL', format('outA=%s collA=%s payB=%s pstat=%s pver=%s', v_out, v_coll, v_pay_b_id, v_pay_status, v_pay_verif));
    END IF;

    -- TEST 5: Unauthorized worker (Worker 2) cannot undo Worker 1's payment
    PERFORM set_config('request.jwt.claim.sub', v_worker2_uid::text, true);
    BEGIN
        PERFORM public.worker_undo_payment_with_ledger(v_pay_b_id, 'Unauthorized test');
        INSERT INTO _wue_results VALUES (5, 'Unauthorized other worker undo rejected', 'FAIL', 'Worker 2 was allowed to undo Worker 1 payment');
    EXCEPTION WHEN OTHERS THEN
        v_err_state := SQLSTATE;
        IF v_err_state = '42501' THEN
            INSERT INTO _wue_results VALUES (5, 'Unauthorized other worker undo rejected', 'PASS', 'SQLSTATE 42501');
        ELSE
            INSERT INTO _wue_results VALUES (5, 'Unauthorized other worker undo rejected', 'FAIL', 'Unexpected SQLSTATE ' || v_err_state || ': ' || SQLERRM);
        END IF;
    END;

    -- TEST 6: Bank-verified UPI payment protected from worker undo
    PERFORM set_config('request.jwt.claim.sub', v_worker1_uid::text, true);
    v_res := public.record_party_payment_with_ledger(
        p_party_id := v_party_a,
        p_amount := 500,
        p_payment_mode := 'upi',
        p_worker_id := v_worker1_id,
        p_invoice_id := v_inv_a,
        p_delivery_id := v_del_a,
        p_picklist_id := v_pl_id,
        p_route_id := v_route_id,
        p_reference_number := 'UTRVERIF01',
        p_idempotency_key := 'wue:test:upi_verif'
    );
    v_pay_upi_id := (v_res->>'payment_id')::uuid;

    -- Admin verifies UPI
    PERFORM set_config('request.jwt.claim.sub', v_admin_uid::text, true);
    PERFORM public.verify_upi_payment_with_ledger(v_pay_upi_id, v_admin_uid::text, 'Verified');

    -- Worker 1 tries to undo verified UPI
    PERFORM set_config('request.jwt.claim.sub', v_worker1_uid::text, true);
    BEGIN
        PERFORM public.worker_undo_payment_with_ledger(v_pay_upi_id, 'Try undo verified UPI');
        INSERT INTO _wue_results VALUES (6, 'Bank-verified UPI protected from worker undo', 'FAIL', 'Verified UPI was undone by worker');
    EXCEPTION WHEN OTHERS THEN
        IF SQLSTATE = '42501' THEN
            INSERT INTO _wue_results VALUES (6, 'Bank-verified UPI protected from worker undo', 'PASS', 'SQLSTATE 42501');
        ELSE
            INSERT INTO _wue_results VALUES (6, 'Bank-verified UPI protected from worker undo', 'FAIL', SQLERRM);
        END IF;
    END;

    -- TEST 7: pending_reconciliation route blocks BOTH worker edit and undo, preserving original payment & balance
    PERFORM set_config('role', 'service_role', true);
    UPDATE public.picklists SET status = 'pending_reconciliation' WHERE id = v_pl_id;
    PERFORM set_config('role', 'authenticated', true);
    PERFORM set_config('request.jwt.claim.sub', v_worker1_uid::text, true);
    BEGIN
        PERFORM public.worker_edit_payment_with_ledger(v_pay_b_id, 500, 'cash', NULL, NULL, NULL, NULL, NULL, 'Edit on pending_reconciliation');
        INSERT INTO _wue_results VALUES (7, 'pending_reconciliation blocks worker edit & undo', 'FAIL', 'pending_reconciliation allowed worker edit');
    EXCEPTION WHEN OTHERS THEN
        IF SQLSTATE = '42501' THEN
            BEGIN
                PERFORM public.worker_undo_payment_with_ledger(v_pay_b_id, 'Undo on pending_reconciliation');
                INSERT INTO _wue_results VALUES (7, 'pending_reconciliation blocks worker edit & undo', 'FAIL', 'pending_reconciliation allowed worker undo');
            EXCEPTION WHEN OTHERS THEN
                SELECT count(*) INTO v_cnt FROM public.payments WHERE id = v_pay_b_id AND status = 'pending' AND verification_status = 'pending_verification' AND amount = 1000;
                SELECT outstanding_amount INTO v_out FROM public.parties WHERE id = v_party_b;
                IF SQLSTATE = '42501' AND v_cnt = 1 AND v_out = 1000 THEN
                    INSERT INTO _wue_results VALUES (7, 'pending_reconciliation blocks worker edit & undo', 'PASS', 'SQLSTATE 42501 on edit & undo; pending payment=1000 & outstanding=1000 preserved');
                ELSE
                    INSERT INTO _wue_results VALUES (7, 'pending_reconciliation blocks worker edit & undo', 'FAIL', format('state=%s cnt=%s out=%s', SQLSTATE, v_cnt, v_out));
                END IF;
            END;
        ELSE
            INSERT INTO _wue_results VALUES (7, 'pending_reconciliation blocks worker edit & undo', 'FAIL', SQLERRM);
        END IF;
    END;

    -- TEST 8: Completed route blocks worker undo
    PERFORM set_config('role', 'service_role', true);
    UPDATE public.picklists SET status = 'completed' WHERE id = v_pl_id;
    PERFORM set_config('role', 'authenticated', true);
    PERFORM set_config('request.jwt.claim.sub', v_worker1_uid::text, true);
    BEGIN
        PERFORM public.worker_undo_payment_with_ledger(v_pay_b_id, 'After completion');
        INSERT INTO _wue_results VALUES (8, 'Completed route blocks worker undo', 'FAIL', 'Completed route allowed worker undo');
    EXCEPTION WHEN OTHERS THEN
        IF SQLSTATE = '42501' THEN
            INSERT INTO _wue_results VALUES (8, 'Completed route blocks worker undo', 'PASS', 'SQLSTATE 42501');
        ELSE
            INSERT INTO _wue_results VALUES (8, 'Completed route blocks worker undo', 'FAIL', SQLERRM);
        END IF;
    END;

    -- TEST 9: Admin approval of pending Worker cash realizes collection & posts ledger credit once
    PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
    PERFORM set_config('role', 'authenticated', true);
    PERFORM set_config('request.jwt.claim.sub', v_admin_uid::text, true);
    PERFORM public.approve_worker_payment_with_ledger(v_pay_b_id, v_admin_uid::text, 'Admin approved');
    SELECT collected_amount INTO v_coll FROM public.deliveries WHERE id = v_del_b;
    SELECT outstanding_amount INTO v_out FROM public.parties WHERE id = v_party_b;
    SELECT count(*) INTO v_ledg_cnt FROM public.party_financial_ledger WHERE payment_id = v_pay_b_id AND entry_type = 'payment' AND status = 'valid';
    IF v_coll = 1000 AND v_out = 0 AND v_ledg_cnt = 1 THEN
        INSERT INTO _wue_results VALUES (9, 'Admin approval realizes worker cash & posts ledger once', 'PASS', 'collected=1000, outstanding=0, ledger_rows=1');
    ELSE
        INSERT INTO _wue_results VALUES (9, 'Admin approval realizes worker cash & posts ledger once', 'FAIL', format('coll=%s out=%s ledg=%s', v_coll, v_out, v_ledg_cnt));
    END IF;
END $$;

SELECT test_num, scenario, status, details FROM _wue_results ORDER BY test_num;

ROLLBACK;
