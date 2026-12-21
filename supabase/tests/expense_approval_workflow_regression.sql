-- ============================================================================
-- Expense Approval Workflow Regression Suite (Migration 069)
-- Runs inside BEGIN ... ROLLBACK on staging or local rehearsal DB.
-- ============================================================================
BEGIN;

CREATE TEMP TABLE _exp_results (
    test_num int,
    scenario text,
    status text,
    details text
) ON COMMIT DROP;
GRANT ALL ON TABLE _exp_results TO authenticated, service_role;

DO $$
DECLARE
    v_admin_uid uuid;
    v_worker1_uid uuid;
    v_worker1_id uuid;
    v_worker2_uid uuid;
    v_route_id uuid := gen_random_uuid();
    v_pl_completed uuid := gen_random_uuid();
    v_pl_active uuid := gen_random_uuid();
    v_res jsonb;
    v_exp_id uuid;
    v_status text;
    v_funding text;
    v_reimb text;
    v_pl_status text;
    v_pl_expenses numeric(12, 2);
    v_summary_exp_before numeric(12, 2);
    v_summary_exp_after numeric(12, 2);
BEGIN
    SELECT id INTO v_admin_uid FROM public.profiles WHERE role IN ('owner', 'master') ORDER BY created_at LIMIT 1;
    IF v_admin_uid IS NULL THEN RAISE EXCEPTION 'Need owner/master profile'; END IF;

    SELECT p.id, p.worker_id INTO v_worker1_uid, v_worker1_id
    FROM public.profiles p JOIN public.workers w ON w.id = p.worker_id
    WHERE p.role = 'worker' AND p.worker_id IS NOT NULL AND w.status = 'active'
    ORDER BY p.created_at LIMIT 1;
    IF v_worker1_uid IS NULL OR v_worker1_id IS NULL THEN RAISE EXCEPTION 'Need active worker profile'; END IF;

    SELECT p.id INTO v_worker2_uid
    FROM public.profiles p JOIN public.workers w ON w.id = p.worker_id
    WHERE p.role = 'worker' AND p.worker_id IS NOT NULL AND w.status = 'active' AND p.id <> v_worker1_uid
    ORDER BY p.created_at LIMIT 1;
    IF v_worker2_uid IS NULL THEN v_worker2_uid := gen_random_uuid(); END IF;

    INSERT INTO public.routes (id, name, code, assigned_worker_id, status)
    VALUES (v_route_id, 'EXPENSE TEST ROUTE', 'EXP-' || substr(gen_random_uuid()::text, 1, 6), v_worker1_id, 'active');

    INSERT INTO public.picklists (id, picklist_number, date, route_id, worker_id, status, total_amount, total_parties, total_expenses)
    VALUES
        (v_pl_completed, 'EXP-COMP-' || substr(gen_random_uuid()::text, 1, 6), CURRENT_DATE, v_route_id, v_worker1_id, 'completed', 1000, 1, 0),
        (v_pl_active,    'EXP-ACT-'  || substr(gen_random_uuid()::text, 1, 6), CURRENT_DATE, v_route_id, v_worker1_id, 'confirmed', 1000, 1, 0);

    -- Impersonate Admin
    PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
    PERFORM set_config('request.jwt.claim.sub', v_admin_uid::text, true);

    SELECT COALESCE((public.get_financial_summary(CURRENT_DATE, CURRENT_DATE)->>'expenses')::numeric, 0)
    INTO v_summary_exp_before;

    -- TEST 1: Admin-created expense (even with worker_id) is immediately approved
    v_res := public.create_expense_with_idempotency(
        p_category := 'fuel',
        p_amount := 250,
        p_date := CURRENT_DATE,
        p_payment_method := 'cash',
        p_description := 'Admin fuel entry',
        p_worker_id := v_worker1_id,
        p_route_id := v_route_id,
        p_status := 'pending',
        p_idempotency_key := 'exp_test_admin:' || v_route_id::text
    );
    v_exp_id := (v_res->>'expense_id')::uuid;
    SELECT status, funding_source, reimbursement_status INTO v_status, v_funding, v_reimb FROM public.expenses WHERE id = v_exp_id;

    IF v_status = 'approved' AND v_funding = 'company_direct' AND v_reimb = 'not_applicable' THEN
        INSERT INTO _exp_results VALUES (1, 'Admin-created company-funded expense immediately approved (reimbursement not_applicable)', 'PASS', format('status=%s, funding=%s, reimb=%s', v_status, v_funding, v_reimb));
    ELSE
        INSERT INTO _exp_results VALUES (1, 'Admin-created company-funded expense immediately approved (reimbursement not_applicable)', 'FAIL', format('status=%s, funding=%s, reimb=%s', v_status, v_funding, v_reimb));
    END IF;

    -- TEST 2: Worker standalone expense on assigned completed route remains PENDING until Admin approval
    PERFORM set_config('request.jwt.claim.sub', v_worker1_uid::text, true);
    v_res := public.create_expense_with_idempotency(
        p_category := 'toll',
        p_amount := 120,
        p_date := CURRENT_DATE,
        p_payment_method := 'cash',
        p_description := 'Toll after route completion',
        p_worker_id := v_worker1_id,
        p_route_id := v_route_id,
        p_picklist_id := v_pl_completed,
        p_idempotency_key := 'exp_test_w_comp:' || v_pl_completed::text
    );
    v_exp_id := (v_res->>'expense_id')::uuid;
    SELECT status, reimbursement_status INTO v_status, v_reimb FROM public.expenses WHERE id = v_exp_id;
    SELECT status, total_expenses INTO v_pl_status, v_pl_expenses FROM public.picklists WHERE id = v_pl_completed;

    PERFORM set_config('request.jwt.claim.sub', v_admin_uid::text, true);
    SELECT COALESCE((public.get_financial_summary(CURRENT_DATE, CURRENT_DATE)->>'expenses')::numeric, 0)
    INTO v_summary_exp_after;

    IF v_status = 'pending'
       AND v_pl_status = 'completed'
       AND v_pl_expenses = 0
       AND v_summary_exp_after = v_summary_exp_before + 250 THEN
        INSERT INTO _exp_results VALUES (2, 'Worker standalone completed-route expense stays pending, no pre-approval deduction', 'PASS', format('status=%s, pl=%s, pl_exp=%s, delta=%s', v_status, v_pl_status, v_pl_expenses, v_summary_exp_after - v_summary_exp_before));
    ELSE
        INSERT INTO _exp_results VALUES (2, 'Worker standalone completed-route expense stays pending, no pre-approval deduction', 'FAIL', format('status=%s, pl=%s, pl_exp=%s, delta=%s', v_status, v_pl_status, v_pl_expenses, v_summary_exp_after - v_summary_exp_before));
    END IF;

    -- TEST 3: Duplicate completed-route expense submission prevented
    PERFORM set_config('request.jwt.claim.sub', v_worker1_uid::text, true);
    BEGIN
        PERFORM public.create_expense_with_idempotency(
            p_category := 'toll',
            p_amount := 120,
            p_date := CURRENT_DATE,
            p_payment_method := 'cash',
            p_description := 'Toll after route completion',
            p_worker_id := v_worker1_id,
            p_route_id := v_route_id,
            p_picklist_id := v_pl_completed,
            p_idempotency_key := 'exp_test_dup_diff_key:' || v_pl_completed::text
        );
        INSERT INTO _exp_results VALUES (3, 'Duplicate completed-route expense submission rejected', 'FAIL', 'Duplicate claim succeeded');
    EXCEPTION WHEN OTHERS THEN
        INSERT INTO _exp_results VALUES (3, 'Duplicate completed-route expense submission rejected', 'PASS', SQLERRM);
    END;

    -- TEST 4: Unauthorized worker cannot submit expense for another worker route
    PERFORM set_config('request.jwt.claim.sub', v_worker2_uid::text, true);
    BEGIN
        PERFORM public.create_expense_with_idempotency(
            p_category := 'fuel',
            p_amount := 100,
            p_date := CURRENT_DATE,
            p_payment_method := 'cash',
            p_description := 'Unauthorized claim',
            p_picklist_id := v_pl_completed,
            p_idempotency_key := 'exp_test_unauth:' || v_pl_completed::text
        );
        INSERT INTO _exp_results VALUES (4, 'Unauthorized worker rejected on another worker route expense', 'FAIL', 'Unauthorized worker succeeded');
    EXCEPTION WHEN OTHERS THEN
        IF SQLSTATE = '42501' THEN
            INSERT INTO _exp_results VALUES (4, 'Unauthorized worker rejected on another worker route expense', 'PASS', 'SQLSTATE 42501');
        ELSE
            INSERT INTO _exp_results VALUES (4, 'Unauthorized worker rejected on another worker route expense', 'FAIL', SQLERRM);
        END IF;
    END;

    -- TEST 5: Worker expense on active (uncompleted) route remains pending
    PERFORM set_config('request.jwt.claim.sub', v_worker1_uid::text, true);
    v_res := public.create_expense_with_idempotency(
        p_category := 'food',
        p_amount := 80,
        p_date := CURRENT_DATE,
        p_payment_method := 'cash',
        p_description := 'Active route tea',
        p_worker_id := v_worker1_id,
        p_route_id := v_route_id,
        p_picklist_id := v_pl_active,
        p_idempotency_key := 'exp_test_active:' || v_pl_active::text
    );
    v_exp_id := (v_res->>'expense_id')::uuid;
    SELECT status INTO v_status FROM public.expenses WHERE id = v_exp_id;
    IF v_status = 'pending' THEN
        INSERT INTO _exp_results VALUES (5, 'Worker expense on active route remains pending', 'PASS', 'status=pending');
    ELSE
        INSERT INTO _exp_results VALUES (5, 'Worker expense on active route remains pending', 'FAIL', 'status=' || COALESCE(v_status, 'NULL'));
    END IF;

    -- TEST 6: Personally funded expense (approved by Admin) creates unpaid reimbursement liability
    PERFORM set_config('request.jwt.claim.sub', v_admin_uid::text, true);
    v_res := public.approve_expense(v_exp_id, v_admin_uid::text, 'worker_personal');
    SELECT status, funding_source, reimbursement_status INTO v_status, v_funding, v_reimb FROM public.expenses WHERE id = v_exp_id;
    IF v_status = 'approved' AND v_funding = 'worker_personal' AND v_reimb = 'unpaid' THEN
        INSERT INTO _exp_results VALUES (6, 'Personally funded approved expense sets reimbursement_status = unpaid', 'PASS', format('status=%s, funding=%s, reimb=%s', v_status, v_funding, v_reimb));
    ELSE
        INSERT INTO _exp_results VALUES (6, 'Personally funded approved expense sets reimbursement_status = unpaid', 'FAIL', format('status=%s, funding=%s, reimb=%s', v_status, v_funding, v_reimb));
    END IF;
END $$;

SELECT test_num, scenario, status, details FROM _exp_results ORDER BY test_num;

ROLLBACK;
