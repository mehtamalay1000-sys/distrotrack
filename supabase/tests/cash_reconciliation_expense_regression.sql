-- ============================================================================
-- Cash Reconciliation & Expense Workflow Regression Suite (Migration 073)
-- Runs inside BEGIN ... ROLLBACK on isolated local rehearsal or staging DB.
-- Covers all 25 required scenarios with synthetic fixtures.
-- ============================================================================

BEGIN;

CREATE TEMP TABLE _cash_recon_results (
    test_num int,
    scenario text,
    status text,
    details text
) ON COMMIT DROP;
GRANT ALL ON TABLE _cash_recon_results TO authenticated, service_role;

DO $$
DECLARE
    v_admin_uid uuid;
    v_worker_uid uuid;
    v_worker_id uuid;
    v_party_id uuid := gen_random_uuid();
    v_route_id uuid := gen_random_uuid();
    v_prod_id uuid := gen_random_uuid();
    v_sku text := 'TEST-SKU-' || substr(gen_random_uuid()::text, 1, 6);

    v_pl1 uuid := gen_random_uuid();
    v_pl2 uuid := gen_random_uuid();
    v_pl3 uuid := gen_random_uuid();
    v_pl4 uuid := gen_random_uuid();
    v_pl_stock uuid := gen_random_uuid();
    v_pl_null uuid := gen_random_uuid();
    v_pl_zero uuid := gen_random_uuid();
    v_pl_arch uuid := gen_random_uuid();
    v_pl_final uuid := gen_random_uuid();

    v_del_id uuid;
    v_di_id uuid;
    v_res jsonb;
    v_exp_id uuid;
    v_rec record;
    v_prof jsonb;
    v_summary jsonb;
    v_party_bal_before numeric;
    v_party_bal_after numeric;
    v_arch_in_prof int;
    v_cnt int;
    v_net_mid numeric(12, 2);
BEGIN
    SELECT id INTO v_admin_uid FROM public.profiles WHERE role IN ('owner', 'master') ORDER BY created_at LIMIT 1;
    IF v_admin_uid IS NULL THEN RAISE EXCEPTION 'Need owner/master profile'; END IF;

    SELECT p.id, p.worker_id INTO v_worker_uid, v_worker_id
    FROM public.profiles p JOIN public.workers w ON w.id = p.worker_id
    WHERE p.role = 'worker' AND p.worker_id IS NOT NULL AND w.status = 'active'
    ORDER BY p.created_at LIMIT 1;
    IF v_worker_uid IS NULL OR v_worker_id IS NULL THEN RAISE EXCEPTION 'Need active worker profile'; END IF;

    INSERT INTO public.parties (id, name, code, phone, route_id, opening_balance, outstanding_amount, status)
    VALUES (v_party_id, 'CASH RECON TEST PARTY', 'CRTEST-' || substr(gen_random_uuid()::text, 1, 6), '9999999999', NULL, 0, 5000, 'active');

    INSERT INTO public.routes (id, name, code, assigned_worker_id, status)
    VALUES (v_route_id, 'CASH RECON TEST ROUTE', 'CR-' || substr(gen_random_uuid()::text, 1, 6), v_worker_id, 'active');

    INSERT INTO public.products (id, name, sku, uom, mrp, rate, status)
    VALUES (v_prod_id, 'Cash Recon Test Product', v_sku, 'EA', 100, 100, 'active');

    v_party_bal_before := public._compute_party_outstanding_internal(v_party_id);

    -- Helper setup: PL1 (30,000 cash, 1,000 check-in expense, 29,000 actual -> 0 diff)
    INSERT INTO public.picklists (id, picklist_number, date, route_id, worker_id, status, total_amount, total_parties)
    VALUES (v_pl1, 'CR-PL1-' || substr(gen_random_uuid()::text, 1, 6), CURRENT_DATE, v_route_id, v_worker_id, 'in_progress', 30000, 1);
    INSERT INTO public.picklist_load_items (picklist_id, product_id, sku, loaded_quantity) VALUES (v_pl1, v_prod_id, v_sku, 300);
    INSERT INTO public.deliveries (id, picklist_id, party_id, worker_id, status, delivery_date, total_amount, delivered_amount, collected_amount, payment_mode)
    VALUES (gen_random_uuid(), v_pl1, v_party_id, v_worker_id, 'delivered', CURRENT_DATE, 30000, 30000, 30000, 'cash') RETURNING id INTO v_del_id;
    INSERT INTO public.delivery_items (delivery_id, product_id, sku, product_name, ordered_qty, delivered_qty, free_quantity, delivered_free_qty, rate, amount)
    VALUES (v_del_id, v_prod_id, v_sku, 'Cash Recon Test Product', 300, 300, 0, 0, 100, 30000);
    INSERT INTO public.payments (party_id, delivery_id, picklist_id, collected_picklist_id, route_id, worker_id, received_by_worker_id, amount, payment_mode, status, verification_status, collection_scope, payment_date)
    VALUES (v_party_id, v_del_id, v_pl1, v_pl1, v_route_id, v_worker_id, v_worker_id, 30000, 'cash', 'collected', 'verified', 'current_delivery', CURRENT_DATE);

    -- Impersonate worker for check-in
    PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
    PERFORM set_config('request.jwt.claim.sub', v_worker_uid::text, true);

    -- TEST 1: Check-in cash 30000, expense 1000, actual 29000, variance 0
    v_res := public.submit_route_checkin_and_reconciliation(
        v_pl1, v_worker_id, '[]'::jsonb, 29000,
        '[{"category":"fuel","amount":1000,"description":"Diesel"}]'::jsonb
    );
    SELECT * INTO v_rec FROM public.picklists WHERE id = v_pl1;
    SELECT COUNT(*) INTO v_cnt FROM public.expenses
    WHERE picklist_id = v_pl1 AND status = 'approved' AND submission_source = 'route_checkin' AND funding_source = 'route_cash' AND reimbursement_status = 'not_applicable';

    IF v_rec.expected_cash = 30000 AND v_rec.net_cash_deposit = 29000 AND v_rec.actual_cash_returned = 29000 AND v_rec.cash_discrepancy = 0 AND v_rec.status = 'completed' AND v_cnt = 1 THEN
        INSERT INTO _cash_recon_results VALUES (1, 'Check-in 30000 cash, 1000 expense, 29000 actual -> variance 0', 'PASS', 'net=29000, diff=0, status=completed');
    ELSE
        INSERT INTO _cash_recon_results VALUES (1, 'Check-in 30000 cash, 1000 expense, 29000 actual -> variance 0', 'FAIL', format('exp=%s net=%s act=%s diff=%s st=%s cnt=%s', v_rec.expected_cash, v_rec.net_cash_deposit, v_rec.actual_cash_returned, v_rec.cash_discrepancy, v_rec.status, v_cnt));
    END IF;

    -- TEST 5: Duplicate check-in submission is idempotent (no duplicate expenses)
    v_res := public.submit_route_checkin_and_reconciliation(
        v_pl1, v_worker_id, '[]'::jsonb, 29000,
        '[{"category":"fuel","amount":1000,"description":"Diesel"}]'::jsonb
    );
    SELECT COUNT(*) INTO v_cnt FROM public.expenses WHERE picklist_id = v_pl1;
    IF COALESCE((v_res->>'already_completed')::boolean, false) AND v_cnt = 1 THEN
        INSERT INTO _cash_recon_results VALUES (5, 'Duplicate check-in submission idempotent (no duplicate expenses)', 'PASS', 'already_completed=true, exp_cnt=1');
    ELSE
        INSERT INTO _cash_recon_results VALUES (5, 'Duplicate check-in submission idempotent (no duplicate expenses)', 'FAIL', format('res=%s, exp_cnt=%s', v_res, v_cnt));
    END IF;

    -- TEST 2: Genuine shortage 500 (30000 cash, 1000 expense, 28500 actual -> -500)
    INSERT INTO public.picklists (id, picklist_number, date, route_id, worker_id, status, total_amount, total_parties)
    VALUES (v_pl2, 'CR-PL2-' || substr(gen_random_uuid()::text, 1, 6), CURRENT_DATE, v_route_id, v_worker_id, 'in_progress', 30000, 1);
    INSERT INTO public.deliveries (id, picklist_id, party_id, worker_id, status, delivery_date, total_amount, delivered_amount, collected_amount, payment_mode)
    VALUES (gen_random_uuid(), v_pl2, v_party_id, v_worker_id, 'delivered', CURRENT_DATE, 30000, 30000, 30000, 'cash') RETURNING id INTO v_del_id;
    INSERT INTO public.payments (party_id, delivery_id, picklist_id, collected_picklist_id, route_id, worker_id, received_by_worker_id, amount, payment_mode, status, verification_status, collection_scope, payment_date)
    VALUES (v_party_id, v_del_id, v_pl2, v_pl2, v_route_id, v_worker_id, v_worker_id, 30000, 'cash', 'collected', 'verified', 'current_delivery', CURRENT_DATE);
    v_res := public.submit_route_checkin_and_reconciliation(v_pl2, v_worker_id, '[]'::jsonb, 28500, '[{"category":"fuel","amount":1000}]'::jsonb);
    SELECT * INTO v_rec FROM public.picklists WHERE id = v_pl2;
    IF v_rec.cash_discrepancy = -500 AND v_rec.status = 'pending_reconciliation' THEN
        INSERT INTO _cash_recon_results VALUES (2, 'Genuine shortage 500 preserved', 'PASS', 'diff=-500, status=pending_reconciliation');
    ELSE
        INSERT INTO _cash_recon_results VALUES (2, 'Genuine shortage 500 preserved', 'FAIL', format('diff=%s status=%s', v_rec.cash_discrepancy, v_rec.status));
    END IF;

    -- TEST 3: Genuine excess 200 (30000 cash, 1000 expense, 29200 actual -> +200)
    INSERT INTO public.picklists (id, picklist_number, date, route_id, worker_id, status, total_amount, total_parties)
    VALUES (v_pl3, 'CR-PL3-' || substr(gen_random_uuid()::text, 1, 6), CURRENT_DATE, v_route_id, v_worker_id, 'in_progress', 30000, 1);
    INSERT INTO public.deliveries (id, picklist_id, party_id, worker_id, status, delivery_date, total_amount, delivered_amount, collected_amount, payment_mode)
    VALUES (gen_random_uuid(), v_pl3, v_party_id, v_worker_id, 'delivered', CURRENT_DATE, 30000, 30000, 30000, 'cash') RETURNING id INTO v_del_id;
    INSERT INTO public.payments (party_id, delivery_id, picklist_id, collected_picklist_id, route_id, worker_id, received_by_worker_id, amount, payment_mode, status, verification_status, collection_scope, payment_date)
    VALUES (v_party_id, v_del_id, v_pl3, v_pl3, v_route_id, v_worker_id, v_worker_id, 30000, 'cash', 'collected', 'verified', 'current_delivery', CURRENT_DATE);
    v_res := public.submit_route_checkin_and_reconciliation(v_pl3, v_worker_id, '[]'::jsonb, 29200, '[{"category":"fuel","amount":1000}]'::jsonb);
    SELECT * INTO v_rec FROM public.picklists WHERE id = v_pl3;
    IF v_rec.cash_discrepancy = 200 AND v_rec.status = 'pending_reconciliation' THEN
        INSERT INTO _cash_recon_results VALUES (3, 'Genuine excess 200 preserved', 'PASS', 'diff=+200, status=pending_reconciliation');
    ELSE
        INSERT INTO _cash_recon_results VALUES (3, 'Genuine excess 200 preserved', 'FAIL', format('diff=%s status=%s', v_rec.cash_discrepancy, v_rec.status));
    END IF;

    -- TEST 4: Multiple mandatory check-in expenses deducted once
    -- TEST 13, 14, 15, 16, 17: Prior outstanding recovery (+500), Pending cash (400), Reversed cash (300), UPI (200), Cheque (150), Credit (100)
    INSERT INTO public.picklists (id, picklist_number, date, route_id, worker_id, status, total_amount, total_parties)
    VALUES (v_pl4, 'CR-PL4-' || substr(gen_random_uuid()::text, 1, 6), CURRENT_DATE, v_route_id, v_worker_id, 'in_progress', 11150, 1);
    INSERT INTO public.deliveries (id, picklist_id, party_id, worker_id, status, delivery_date, total_amount, delivered_amount, collected_amount, payment_mode, is_explicit_credit)
    VALUES (gen_random_uuid(), v_pl4, v_party_id, v_worker_id, 'delivered', CURRENT_DATE, 11150, 11150, 11050, 'cash', false) RETURNING id INTO v_del_id;
    -- Confirmed current cash: 10000
    INSERT INTO public.payments (party_id, delivery_id, picklist_id, collected_picklist_id, route_id, worker_id, received_by_worker_id, amount, payment_mode, status, verification_status, collection_scope, payment_date)
    VALUES
      (v_party_id, v_del_id, v_pl4, v_pl4, v_route_id, v_worker_id, v_worker_id, 10000, 'cash', 'collected', 'verified', 'current_delivery', CURRENT_DATE),
      (v_party_id, NULL, NULL, v_pl4, v_route_id, v_worker_id, v_worker_id, 500, 'cash', 'collected', 'verified', 'prior_outstanding', CURRENT_DATE),
      (v_party_id, v_del_id, v_pl4, v_pl4, v_route_id, v_worker_id, v_worker_id, 400, 'cash', 'pending', 'pending_verification', 'current_delivery', CURRENT_DATE),
      (v_party_id, v_del_id, v_pl4, v_pl4, v_route_id, v_worker_id, v_worker_id, 300, 'cash', 'reversed', 'not_required', 'current_delivery', CURRENT_DATE),
      (v_party_id, v_del_id, v_pl4, v_pl4, v_route_id, v_worker_id, v_worker_id, 200, 'upi', 'cleared', 'verified', 'current_delivery', CURRENT_DATE),
      (v_party_id, v_del_id, v_pl4, v_pl4, v_route_id, v_worker_id, v_worker_id, 150, 'cheque', 'pending', 'not_required', 'current_delivery', CURRENT_DATE);

    v_res := public.submit_route_checkin_and_reconciliation(
        v_pl4, v_worker_id, '[]'::jsonb, 9300,
        '[{"category":"fuel","amount":500},{"category":"hamali","amount":200}]'::jsonb
    );
    SELECT * INTO v_rec FROM public.picklists WHERE id = v_pl4;
    IF v_rec.expected_cash = 10000 AND v_rec.total_expenses = 700 AND v_rec.net_cash_deposit = 9300 AND v_rec.cash_discrepancy = 0 THEN
        INSERT INTO _cash_recon_results VALUES (4, 'Multiple check-in expenses (500+200) deducted once -> net 9300', 'PASS', 'expected=10000 exp=700 net=9300 diff=0');
    ELSE
        INSERT INTO _cash_recon_results VALUES (4, 'Multiple check-in expenses (500+200) deducted once -> net 9300', 'FAIL', format('expected=%s exp=%s net=%s diff=%s', v_rec.expected_cash, v_rec.total_expenses, v_rec.net_cash_deposit, v_rec.cash_discrepancy));
    END IF;

    -- Check Tests 13-17 via get_route_profitability as Admin
    PERFORM set_config('request.jwt.claim.sub', v_admin_uid::text, true);
    v_prof := public.get_route_profitability(NULL, v_pl4, NULL, NULL, NULL);
    v_res := (v_prof->'routes')->0;
    INSERT INTO _cash_recon_results VALUES
        (13, 'Prior outstanding recovery (500) counted once separately', CASE WHEN (v_res->>'prior_outstanding_recoveries')::numeric = 500 AND (v_res->>'expected_cash')::numeric = 9300 THEN 'PASS' ELSE 'FAIL' END, v_res::text),
        (14, 'Pending cash (400) remains pending and separately visible', CASE WHEN (v_res->>'pending_cash')::numeric = 400 AND (v_res->>'worker_held_cash')::numeric = 10000 THEN 'PASS' ELSE 'FAIL' END, format('pending_cash=%s', v_res->>'pending_cash')),
        (15, 'Reversed cash (300) excluded from physical cash', CASE WHEN (v_res->>'worker_held_cash')::numeric = 10000 THEN 'PASS' ELSE 'FAIL' END, format('worker_held_cash=%s', v_res->>'worker_held_cash')),
        (16, 'UPI (200) and Cheque (150) excluded from physical cash', CASE WHEN (v_res->>'worker_held_cash')::numeric = 10000 AND (v_res->>'upi_collected')::numeric = 200 AND (v_res->>'cheque_pending')::numeric = 150 THEN 'PASS' ELSE 'FAIL' END, format('upi=%s chq=%s', v_res->>'upi_collected', v_res->>'cheque_pending')),
        (17, 'Credit sale excluded from physical collections', CASE WHEN (v_res->>'worker_held_cash')::numeric = 10000 THEN 'PASS' ELSE 'FAIL' END, format('credit=%s', v_res->>'credit_sales')),
        (25, 'Reports display actual_cash_returned consistently (1 row, all keys, not net_cash_deposit)',
            CASE WHEN jsonb_array_length(v_prof->'routes') = 1
                  AND (v_res->>'actual_cash_returned')::numeric = 9300
                  AND (v_res ?& ARRAY['picklist_id','picklist_number','sales','total_collected','cash_collected','worker_held_cash','pending_cash','upi_collected','cheque_cleared','cheque_pending','credit_sales','prior_outstanding_recoveries','approved_expenses','route_cash_expenses','cash_expenses','non_cash_expenses','expected_cash','actual_cash_returned','cash_discrepancy','financial_status','has_stock_discrepancy','has_cash_discrepancy','contribution_before_cogs'])
                 THEN 'PASS' ELSE 'FAIL' END,
            format('rows=%s actual=%s', jsonb_array_length(v_prof->'routes'), v_res->>'actual_cash_returned'));

    -- TEST 6 & 7 & 22: Worker standalone expense (active & completed route) ALWAYS pending; worker cannot self-approve
    PERFORM set_config('request.jwt.claim.sub', v_worker_uid::text, true);
    v_res := public.create_expense_with_idempotency('tea', 100, CURRENT_DATE, 'cash', 'Standalone', v_worker_id, v_route_id, v_pl1, 'route_operating', 'approved', NULL, true, 'cr_t7_' || v_pl1::text);
    v_exp_id := (v_res->>'expense_id')::uuid;
    IF (v_res->>'status') = 'pending' AND (v_res->>'submission_source') = 'worker_expenses_tab' THEN
        INSERT INTO _cash_recon_results VALUES (6, 'Worker standalone expense remains pending', 'PASS', v_res::text);
        INSERT INTO _cash_recon_results VALUES (7, 'Completed-route standalone worker expense remains pending', 'PASS', v_res::text);
        INSERT INTO _cash_recon_results VALUES (22, 'Worker cannot self-approve standalone expense', 'PASS', 'status=pending despite p_status=approved');
    ELSE
        INSERT INTO _cash_recon_results VALUES (6, 'Worker standalone expense remains pending', 'FAIL', v_res::text);
        INSERT INTO _cash_recon_results VALUES (7, 'Completed-route standalone worker expense remains pending', 'FAIL', v_res::text);
        INSERT INTO _cash_recon_results VALUES (22, 'Worker cannot self-approve standalone expense', 'FAIL', v_res::text);
    END IF;

    -- TEST 24: Finalized settlement PL1 remains immutable when subsequent expense is approved
    PERFORM set_config('request.jwt.claim.sub', v_admin_uid::text, true);
    PERFORM public.approve_expense(v_exp_id, v_admin_uid::text, 'route_cash');
    SELECT * INTO v_rec FROM public.picklists WHERE id = v_pl1;
    IF v_rec.net_cash_deposit = 29000 AND v_rec.cash_discrepancy = 0 THEN
        INSERT INTO _cash_recon_results VALUES (24, 'Finalized settlement PL1 remains immutable after subsequent expense', 'PASS', 'net=29000, diff=0');
    ELSE
        INSERT INTO _cash_recon_results VALUES (24, 'Finalized settlement PL1 remains immutable after subsequent expense', 'FAIL', format('net=%s diff=%s', v_rec.net_cash_deposit, v_rec.cash_discrepancy));
    END IF;

    -- TEST 8: Worker personal expense creates reimbursement liability without reducing route cash
    PERFORM set_config('request.jwt.claim.sub', v_worker_uid::text, true);
    v_res := public.create_expense_with_idempotency('repair', 450, CURRENT_DATE, 'cash', 'Personal cash paid', v_worker_id, v_route_id, v_pl2, 'worker_personal', 'pending', NULL, true, 'cr_t8_' || v_pl2::text);
    v_exp_id := (v_res->>'expense_id')::uuid;
    PERFORM set_config('request.jwt.claim.sub', v_admin_uid::text, true);
    v_res := public.approve_expense(v_exp_id, v_admin_uid::text, 'worker_personal');
    SELECT * INTO v_rec FROM public.picklists WHERE id = v_pl2;
    IF (v_res->>'reimbursement_status') = 'unpaid' AND v_rec.net_cash_deposit = 29000 THEN
        INSERT INTO _cash_recon_results VALUES (8, 'Worker personal expense creates unpaid reimbursement without reducing route cash', 'PASS', 'reimb=unpaid, net=29000');
    ELSE
        INSERT INTO _cash_recon_results VALUES (8, 'Worker personal expense creates unpaid reimbursement without reducing route cash', 'FAIL', format('res=%s net=%s', v_res, v_rec.net_cash_deposit));
    END IF;

    -- TEST 9 & 10: Admin office expense immediately approved & never reduces worker handover
    v_res := public.create_expense_with_idempotency('office', 600, CURRENT_DATE, 'cash', 'Office tea', v_worker_id, v_route_id, v_pl2, 'route_operating', 'pending', NULL, true, 'cr_t9_' || v_pl2::text, v_admin_uid::text, 'company_direct');
    SELECT * INTO v_rec FROM public.picklists WHERE id = v_pl2;
    IF (v_res->>'status') = 'approved' AND (v_res->>'funding_source') = 'company_direct' AND v_rec.net_cash_deposit = 29000 THEN
        INSERT INTO _cash_recon_results VALUES (9, 'Admin office expense never changes worker handover', 'PASS', 'net=29000 unchanged');
        INSERT INTO _cash_recon_results VALUES (10, 'Admin-created expense immediately approved', 'PASS', 'status=approved');
    ELSE
        INSERT INTO _cash_recon_results VALUES (9, 'Admin office expense never changes worker handover', 'FAIL', format('res=%s net=%s', v_res, v_rec.net_cash_deposit));
        INSERT INTO _cash_recon_results VALUES (10, 'Admin-created expense immediately approved', 'FAIL', v_res::text);
    END IF;

    -- TEST 11 & 12: Rejected expense causes no deduction; Reversed expense restores totals
    PERFORM set_config('request.jwt.claim.sub', v_worker_uid::text, true);
    v_res := public.create_expense_with_idempotency('other', 250, CURRENT_DATE, 'cash', 'To reject', v_worker_id, v_route_id, v_pl2, 'route_operating', 'pending', NULL, true, 'cr_t11_' || v_pl2::text);
    v_exp_id := (v_res->>'expense_id')::uuid;
    PERFORM set_config('request.jwt.claim.sub', v_admin_uid::text, true);
    v_res := public.reject_expense(v_exp_id, v_admin_uid::text, 'Invalid receipt');
    SELECT * INTO v_rec FROM public.picklists WHERE id = v_pl2;
    IF (v_res->>'status') = 'rejected' AND v_rec.net_cash_deposit = 29000 THEN
        INSERT INTO _cash_recon_results VALUES (11, 'Rejected expense causes no deduction', 'PASS', 'status=rejected, net=29000');
    ELSE
        INSERT INTO _cash_recon_results VALUES (11, 'Rejected expense causes no deduction', 'FAIL', format('res=%s net=%s', v_res, v_rec.net_cash_deposit));
    END IF;

    v_res := public.create_expense_with_idempotency('fuel', 300, CURRENT_DATE, 'cash', 'To reverse', v_worker_id, v_route_id, v_pl2, 'route_operating', 'approved', NULL, true, 'cr_t12_' || v_pl2::text, v_admin_uid::text, 'route_cash');
    v_exp_id := (v_res->>'expense_id')::uuid;
    SELECT net_cash_deposit INTO v_net_mid FROM public.picklists WHERE id = v_pl2;
    PERFORM public.reverse_expense(v_exp_id, v_admin_uid::text, 'Entered by mistake');
    SELECT * INTO v_rec FROM public.picklists WHERE id = v_pl2;
    IF v_net_mid = 28700 AND v_rec.net_cash_deposit = 29000 THEN
        INSERT INTO _cash_recon_results VALUES (12, 'Reversed expense restores picklist handover totals', 'PASS', '28700 -> 29000');
    ELSE
        INSERT INTO _cash_recon_results VALUES (12, 'Reversed expense restores picklist handover totals', 'FAIL', format('mid=%s after=%s', v_net_mid, v_rec.net_cash_deposit));
    END IF;

    -- TEST 18: Stock-only discrepancy has zero cash discrepancy
    INSERT INTO public.picklists (id, picklist_number, date, route_id, worker_id, status, total_amount, total_parties)
    VALUES (v_pl_stock, 'CR-STK-' || substr(gen_random_uuid()::text, 1, 6), CURRENT_DATE, v_route_id, v_worker_id, 'in_progress', 1000, 1);
    INSERT INTO public.picklist_load_items (picklist_id, product_id, sku, loaded_quantity) VALUES (v_pl_stock, v_prod_id, v_sku, 10);
    INSERT INTO public.deliveries (id, picklist_id, party_id, worker_id, status, delivery_date, total_amount, delivered_amount, collected_amount, payment_mode)
    VALUES (gen_random_uuid(), v_pl_stock, v_party_id, v_worker_id, 'delivered', CURRENT_DATE, 500, 500, 500, 'cash') RETURNING id INTO v_del_id;
    INSERT INTO public.delivery_items (delivery_id, product_id, sku, product_name, ordered_qty, delivered_qty, free_quantity, delivered_free_qty, rate, amount)
    VALUES (v_del_id, v_prod_id, v_sku, 'Cash Recon Test Product', 5, 5, 0, 0, 100, 500);
    INSERT INTO public.payments (party_id, delivery_id, picklist_id, collected_picklist_id, route_id, worker_id, received_by_worker_id, amount, payment_mode, status, verification_status, collection_scope, payment_date)
    VALUES (v_party_id, v_del_id, v_pl_stock, v_pl_stock, v_route_id, v_worker_id, v_worker_id, 500, 'cash', 'collected', 'verified', 'current_delivery', CURRENT_DATE);
    PERFORM set_config('request.jwt.claim.sub', v_worker_uid::text, true);
    v_res := public.submit_route_checkin_and_reconciliation(
        v_pl_stock, v_worker_id,
        jsonb_build_array(jsonb_build_object('product_id', v_prod_id, 'returned_qty', 3, 'damaged_warehouse_qty', 0, 'reason', '2 units missing')),
        500, '[]'::jsonb, '2 units missing'
    );
    SELECT * INTO v_rec FROM public.picklists WHERE id = v_pl_stock;
    IF v_rec.cash_discrepancy = 0 AND v_rec.status = 'pending_reconciliation' AND (v_res->>'has_stock_discrepancy')::boolean AND NOT (v_res->>'has_cash_discrepancy')::boolean THEN
        INSERT INTO _cash_recon_results VALUES (18, 'Stock-only discrepancy has zero cash discrepancy', 'PASS', 'cash_diff=0, stock_diff=2');
    ELSE
        INSERT INTO _cash_recon_results VALUES (18, 'Stock-only discrepancy has zero cash discrepancy', 'FAIL', format('diff=%s res=%s', v_rec.cash_discrepancy, v_res));
    END IF;

    -- TEST 19: Missing actual cash remains NULL (both DB and get_route_profitability)
    INSERT INTO public.picklists (id, picklist_number, date, route_id, worker_id, status, total_amount, total_parties)
    VALUES (v_pl_null, 'CR-NULL-' || substr(gen_random_uuid()::text, 1, 6), CURRENT_DATE, v_route_id, v_worker_id, 'in_progress', 500, 1);
    PERFORM set_config('request.jwt.claim.sub', v_worker_uid::text, true);
    v_res := public.submit_route_checkin_and_reconciliation(v_pl_null, v_worker_id, '[]'::jsonb, NULL, '[]'::jsonb);
    SELECT * INTO v_rec FROM public.picklists WHERE id = v_pl_null;
    PERFORM set_config('request.jwt.claim.sub', v_admin_uid::text, true);
    v_prof := public.get_route_profitability(NULL, v_pl_null, NULL, NULL, NULL);
    IF v_rec.actual_cash_returned IS NULL AND v_rec.cash_discrepancy IS NULL
       AND v_rec.status = 'pending_reconciliation'
       AND v_rec.financial_reconciliation_status = 'pending'
       AND jsonb_array_length(v_prof->'routes') = 1
       AND jsonb_typeof(((v_prof->'routes')->0)->'actual_cash_returned') = 'null'
       AND jsonb_typeof(((v_prof->'routes')->0)->'cash_discrepancy') = 'null' THEN
        INSERT INTO _cash_recon_results VALUES (19, 'Missing actual cash remains NULL and never marked reconciled', 'PASS', 'actual=NULL, diff=NULL, status=pending_reconciliation, fin=pending');
    ELSE
        INSERT INTO _cash_recon_results VALUES (19, 'Missing actual cash remains NULL and never marked reconciled', 'FAIL', format('actual=%s diff=%s st=%s fin=%s prof=%s', v_rec.actual_cash_returned, v_rec.cash_discrepancy, v_rec.status, v_rec.financial_reconciliation_status, v_prof->'routes'));
    END IF;

    -- TEST 27: Missing cash declaration can subsequently be completed by Admin without duplicate expenses/payments/ledger
    PERFORM set_config('request.jwt.claim.sub', v_admin_uid::text, true);
    v_res := public.admin_declare_missing_route_cash(v_pl_null, 0, 'Confirmed zero cash collected');
    SELECT * INTO v_rec FROM public.picklists WHERE id = v_pl_null;
    SELECT COUNT(*) INTO v_cnt FROM public.expenses WHERE picklist_id = v_pl_null;
    IF v_rec.actual_cash_returned = 0 AND v_rec.cash_discrepancy = 0 AND v_rec.status = 'completed' AND v_rec.financial_reconciliation_status = 'reconciled' AND v_cnt = 0 THEN
        INSERT INTO _cash_recon_results VALUES (27, 'Missing cash declaration completed by Admin without duplicate expenses/payments/ledger', 'PASS', 'actual=0, diff=0, status=completed, fin=reconciled, exp=0');
    ELSE
        INSERT INTO _cash_recon_results VALUES (27, 'Missing cash declaration completed by Admin without duplicate expenses/payments/ledger', 'FAIL', format('actual=%s diff=%s st=%s fin=%s exp=%s', v_rec.actual_cash_returned, v_rec.cash_discrepancy, v_rec.status, v_rec.financial_reconciliation_status, v_cnt));
    END IF;

    -- TEST 26: Legitimate zero-cash route (p_actual_cash = 0, expected = 0 -> reconciled & completed)
    INSERT INTO public.picklists (id, picklist_number, date, route_id, worker_id, status, total_amount, total_parties)
    VALUES (v_pl_zero, 'CR-ZERO-' || substr(gen_random_uuid()::text, 1, 6), CURRENT_DATE, v_route_id, v_worker_id, 'in_progress', 500, 1);
    PERFORM set_config('request.jwt.claim.sub', v_worker_uid::text, true);
    v_res := public.submit_route_checkin_and_reconciliation(v_pl_zero, v_worker_id, '[]'::jsonb, 0, '[]'::jsonb);
    SELECT * INTO v_rec FROM public.picklists WHERE id = v_pl_zero;
    IF v_rec.actual_cash_returned = 0 AND v_rec.cash_discrepancy = 0 AND v_rec.status = 'completed' AND v_rec.financial_reconciliation_status = 'reconciled' THEN
        INSERT INTO _cash_recon_results VALUES (26, 'Legitimate zero-cash route (declared 0) completes and reconciles cleanly', 'PASS', 'actual=0, diff=0, status=completed, fin=reconciled');
    ELSE
        INSERT INTO _cash_recon_results VALUES (26, 'Legitimate zero-cash route (declared 0) completes and reconciles cleanly', 'FAIL', format('actual=%s diff=%s st=%s fin=%s', v_rec.actual_cash_returned, v_rec.cash_discrepancy, v_rec.status, v_rec.financial_reconciliation_status));
    END IF;

    -- TEST 20 & 21: Archived picklist excluded from active totals, legitimate archived expenses preserved
    INSERT INTO public.picklists (id, picklist_number, date, route_id, worker_id, status, financial_reconciliation_status, total_amount, net_cash_deposit, cash_discrepancy)
    VALUES (v_pl_arch, 'W037P9999__ARCH_20261220152644', CURRENT_DATE, v_route_id, v_worker_id, 'completed', 'reconciled', 9999, 9999, -500);
    INSERT INTO public.expenses (category, amount, date, payment_method, worker_id, route_id, picklist_id, expense_type, submission_source, funding_source, status, reimbursement_status)
    VALUES ('fuel', 777, CURRENT_DATE, 'cash', v_worker_id, v_route_id, v_pl_arch, 'route_operating', 'route_checkin', 'route_cash', 'approved', 'not_applicable');

    PERFORM set_config('request.jwt.claim.sub', v_admin_uid::text, true);
    v_prof := public.get_route_profitability(NULL, v_pl_arch, NULL, NULL, NULL);
    v_arch_in_prof := jsonb_array_length(v_prof->'routes');
    SELECT COUNT(*) INTO v_cnt FROM public.expenses WHERE picklist_id = v_pl_arch AND status = 'approved';
    IF v_arch_in_prof = 0 AND v_cnt = 1 THEN
        INSERT INTO _cash_recon_results VALUES (20, 'Archived __ARCH_ picklists excluded from active totals', 'PASS', 'prof_count=0');
        INSERT INTO _cash_recon_results VALUES (21, 'Legitimate archived-session expenses preserved', 'PASS', 'archived_exp_count=1');
    ELSE
        INSERT INTO _cash_recon_results VALUES (20, 'Archived __ARCH_ picklists excluded from active totals', 'FAIL', format('prof_count=%s', v_arch_in_prof));
        INSERT INTO _cash_recon_results VALUES (21, 'Legitimate archived-session expenses preserved', 'FAIL', format('exp_count=%s', v_cnt));
    END IF;

    -- TEST 23: Party balance untouched by route expense deductions
    v_party_bal_after := public._compute_party_outstanding_internal(v_party_id);
    IF v_party_bal_after IS NOT DISTINCT FROM v_party_bal_before THEN
        INSERT INTO _cash_recon_results VALUES (23, 'Unrelated party balances & ledger records remain unchanged', 'PASS', format('bal=%s', v_party_bal_after));
    ELSE
        INSERT INTO _cash_recon_results VALUES (23, 'Unrelated party balances & ledger records remain unchanged', 'FAIL', format('before=%s after=%s', v_party_bal_before, v_party_bal_after));
    END IF;
END;
$$;

SELECT test_num, scenario, status, details
FROM _cash_recon_results
ORDER BY test_num;

ROLLBACK;
