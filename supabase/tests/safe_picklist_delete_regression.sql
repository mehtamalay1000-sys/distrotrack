-- ============================================================================
-- DistroTrack — Safe Picklist Delete & Reset Regression Suite (Migration 072)
-- ============================================================================
-- Safe for staging SQL Editor / psql: wrapped in BEGIN ... ROLLBACK.
-- Uses synthetic pin_users & workers (auto-provisioned into auth.users +
-- public.profiles via existing triggers) so FK constraints are 100% satisfied
-- without touching real staging accounts.
-- ============================================================================

BEGIN;

DO $$
DECLARE
  v_syn_admin_id   uuid := gen_random_uuid();
  v_admin_prof_id  uuid;
  v_syn_worker_id  uuid := gen_random_uuid();
  v_worker_prof    uuid;
  v_master_id      uuid;
  v_route_a        uuid;
  v_route_b        uuid;
  v_party_id       uuid := gen_random_uuid();
  v_party_p_cash   uuid := gen_random_uuid();
  v_party_p_cred   uuid := gen_random_uuid();
  v_party_p_pend   uuid := gen_random_uuid();
  v_now_epoch      bigint := EXTRACT(EPOCH FROM now())::bigint;

  v_pl_fresh       uuid := gen_random_uuid();
  v_pl_cash        uuid := gen_random_uuid();
  v_pl_partial     uuid := gen_random_uuid();
  v_pl_pending     uuid := gen_random_uuid();
  v_pl_credit      uuid := gen_random_uuid();
  v_pl_upi         uuid := gen_random_uuid();
  v_pl_pend_upi    uuid := gen_random_uuid();
  v_pl_chq         uuid := gen_random_uuid();
  v_pl_pend_chq    uuid := gen_random_uuid();
  v_pl_worker_keep uuid := gen_random_uuid();
  v_pl_other_route uuid := gen_random_uuid();

  v_inv_id         uuid;
  v_del_id         uuid;
  v_pay_id         uuid;
  v_exp_id         uuid := gen_random_uuid();
  v_exp_partial_id uuid := gen_random_uuid();
  v_auth_res       jsonb;
  v_token          text;
  v_token_other    text;
  v_preview        jsonb;
  v_res            jsonb;
  v_blocked        boolean;
  v_cnt            int;
  v_fail_before    int;
  v_fail_after     int;
  v_keep_before    text;
  v_keep_after     text;
  v_reimp_pl_id    uuid;
BEGIN
  -- 1. Provision isolated synthetic Admin (owner) & Worker via existing identity triggers
  INSERT INTO public.pin_users (id, name, phone, pin, role, status)
  VALUES (v_syn_admin_id, '__SYN_SAFE_DEL_ADMIN__', '9999000001', '4321', 'owner', 'active');

  SELECT p.id INTO v_admin_prof_id
  FROM public.profiles p
  JOIN auth.users au ON au.id = p.id
  WHERE p.pin_user_id = v_syn_admin_id
  LIMIT 1;

  INSERT INTO public.workers (id, name, phone, pin, status)
  VALUES (v_syn_worker_id, '__SYN_SAFE_DEL_WORKER__', '9999000002', '5678', 'active');

  SELECT p.id INTO v_worker_prof
  FROM public.profiles p
  JOIN auth.users au ON au.id = p.id
  WHERE p.worker_id = v_syn_worker_id
  LIMIT 1;

  SELECT p.id INTO v_master_id
  FROM public.profiles p
  JOIN auth.users au ON au.id = p.id
  WHERE p.role = 'master'
  ORDER BY p.created_at ASC
  LIMIT 1;

  SELECT id INTO v_route_a FROM public.routes ORDER BY id LIMIT 1;
  SELECT id INTO v_route_b FROM public.routes WHERE id <> v_route_a ORDER BY id LIMIT 1;
  IF v_route_b IS NULL THEN v_route_b := v_route_a; END IF;

  IF v_admin_prof_id IS NULL OR v_worker_prof IS NULL OR v_master_id IS NULL OR v_route_a IS NULL THEN
    RAISE EXCEPTION 'Precondition failed: Synthetic admin/worker or master/route missing.';
  END IF;

  INSERT INTO public.parties (id, code, name, route_id, outstanding_amount)
  VALUES
    (v_party_id, '__SAFE_DEL_PARTY__', 'Safe Delete Test Party', v_route_a, 0),
    (v_party_p_cash, '__SAFE_DEL_PARTY_CASH__', 'Safe Delete Test Party Cash', v_route_a, 0),
    (v_party_p_cred, '__SAFE_DEL_PARTY_CRED__', 'Safe Delete Test Party Credit', v_route_a, 0),
    (v_party_p_pend, '__SAFE_DEL_PARTY_PEND__', 'Safe Delete Test Party Pending', v_route_a, 0);

  -- Preserved sessions: same worker + same party on different route (with cash payment & ledger)
  INSERT INTO public.picklists (id, picklist_number, date, route_id, worker_id, status, total_amount, total_collected, total_cash)
  VALUES
    (v_pl_worker_keep, 'TEST_KEEP_WORKER_01', CURRENT_DATE, v_route_a, v_syn_worker_id, 'assigned', 500, 0, 0),
    (v_pl_other_route, 'TEST_KEEP_PARTY_02', CURRENT_DATE, v_route_b, v_syn_worker_id, 'completed', 800, 800, 800);

  v_inv_id := gen_random_uuid();
  v_del_id := gen_random_uuid();
  v_pay_id := gen_random_uuid();
  INSERT INTO public.invoices (id, invoice_number, picklist_id, party_id, date, total_amount, net_amount, status)
  VALUES (v_inv_id, 'INV_KEEP_PARTY_02', v_pl_other_route, v_party_id, CURRENT_DATE, 800, 800, 'paid');
  INSERT INTO public.deliveries (id, picklist_id, party_id, worker_id, invoice_id, status, total_amount, delivered_amount, collected_amount, payment_mode)
  VALUES (v_del_id, v_pl_other_route, v_party_id, v_syn_worker_id, v_inv_id, 'delivered', 800, 800, 800, 'cash');
  INSERT INTO public.payments (id, delivery_id, party_id, invoice_id, picklist_id, route_id, worker_id, amount, payment_mode, status, payment_date)
  VALUES (v_pay_id, v_del_id, v_party_id, v_inv_id, v_pl_other_route, v_route_b, v_syn_worker_id, 800, 'cash', 'collected', CURRENT_DATE);

  -- Record- & value-level BEFORE snapshot for preserved sessions
  SELECT string_agg(
    pl.id::text || ':' || pl.picklist_number || ':' || pl.status || ':' ||
    COALESCE(pl.total_amount, 0)::text || ':' || COALESCE(pl.total_collected, 0)::text || ':' ||
    COALESCE((SELECT SUM(d.delivered_amount) FROM public.deliveries d WHERE d.picklist_id = pl.id), 0)::text || ':' ||
    COALESCE((SELECT SUM(p.amount) FROM public.payments p WHERE p.picklist_id = pl.id AND p.status = 'collected'), 0)::text,
    '|' ORDER BY pl.id
  )
  INTO v_keep_before
  FROM public.picklists pl
  WHERE pl.id IN (v_pl_worker_keep, v_pl_other_route);

  -- ── TEST 1: Re-auth token security & failed PIN persistence ──────────────
  INSERT INTO public.picklists (id, picklist_number, date, route_id, worker_id, status, total_amount)
  VALUES (v_pl_fresh, 'TEST_FRESH_01', CURRENT_DATE, v_route_a, v_syn_worker_id, 'assigned', 1200);

  v_inv_id := gen_random_uuid();
  INSERT INTO public.invoices (id, invoice_number, picklist_id, party_id, date, total_amount, net_amount, status)
  VALUES (v_inv_id, 'INV_FRESH_01', v_pl_fresh, v_party_id, CURRENT_DATE, 1200, 1200, 'pending');
  INSERT INTO public.deliveries (picklist_id, party_id, worker_id, invoice_id, status, total_amount)
  VALUES (v_pl_fresh, v_party_id, v_syn_worker_id, v_inv_id, 'pending', 1200);

  SELECT COUNT(*) INTO v_fail_before FROM public.pin_attempt_logs WHERE success = false;

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_admin_prof_id, 'role', 'authenticated')::text, true);
  EXECUTE 'SET LOCAL ROLE authenticated';

  -- Direct table access to privileged_action_tokens must be denied
  v_blocked := false;
  BEGIN
    EXECUTE 'SELECT COUNT(*) FROM public.privileged_action_tokens';
  EXCEPTION WHEN insufficient_privilege THEN
    v_blocked := true;
  END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'TEST 1a FAILED: authenticated could read privileged_action_tokens'; END IF;

  -- Session refresh alone (p_via_gateway=true with no pin-login log) must be rejected
  SELECT public.issue_safe_delete_reauth_token(v_pl_fresh, NULL, true) INTO v_auth_res;
  IF COALESCE((v_auth_res->>'ok')::boolean, true) IS NOT FALSE THEN
    RAISE EXCEPTION 'TEST 1b FAILED: Session refresh without pin-login qualified for token: %', v_auth_res;
  END IF;

  -- Wrong PIN returns {ok:false} AND persists failed attempt in pin_attempt_logs
  SELECT public.issue_safe_delete_reauth_token(v_pl_fresh, '0000', false) INTO v_auth_res;
  IF COALESCE((v_auth_res->>'ok')::boolean, true) IS NOT FALSE THEN
    RAISE EXCEPTION 'TEST 1c FAILED: Wrong PIN was accepted';
  END IF;

  -- Missing token in destructive RPC must be rejected
  v_blocked := false;
  BEGIN
    PERFORM public.admin_safe_delete_or_reset_picklist(v_pl_fresh, 'TEST_FRESH_01', 'No token', true, NULL, NULL);
  EXCEPTION WHEN insufficient_privilege THEN
    v_blocked := true;
  END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'TEST 1d FAILED: Missing reauth token was not rejected'; END IF;

  RESET ROLE;

  SELECT COUNT(*) INTO v_fail_after FROM public.pin_attempt_logs WHERE success = false;
  IF v_fail_after <= v_fail_before THEN
    RAISE EXCEPTION 'TEST 1e FAILED: Failed PIN attempt did not persist (% -> %)', v_fail_before, v_fail_after;
  END IF;

  -- Valid PIN ('4321') mints token bound to v_pl_worker_keep; using it on v_pl_fresh must fail
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_admin_prof_id, 'role', 'authenticated')::text, true);
  EXECUTE 'SET LOCAL ROLE authenticated';

  SELECT public.issue_safe_delete_reauth_token(v_pl_worker_keep, '4321', false) INTO v_auth_res;
  v_token_other := v_auth_res->>'token';
  IF v_token_other IS NULL THEN RAISE EXCEPTION 'TEST 1f FAILED: Valid PIN did not mint token: %', v_auth_res; END IF;

  v_blocked := false;
  BEGIN
    PERFORM public.admin_safe_delete_or_reset_picklist(v_pl_fresh, 'TEST_FRESH_01', 'Wrong target token', true, NULL, v_token_other);
  EXCEPTION WHEN insufficient_privilege THEN
    v_blocked := true;
  END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'TEST 1g FAILED: Token bound to different picklist was accepted'; END IF;

  -- Valid PIN mints token for v_pl_fresh, executes simple_delete, then replay fails
  v_token := (public.issue_safe_delete_reauth_token(v_pl_fresh, '4321', false))->>'token';
  SELECT public.admin_safe_delete_or_reset_picklist(v_pl_fresh, 'TEST_FRESH_01', 'Test simple delete', true, 'idem-fresh-1', v_token, 'simple_delete', 0) INTO v_res;
  IF v_res->>'mode' <> 'simple_delete' THEN RAISE EXCEPTION 'TEST 1h FAILED: Expected simple_delete, got %', v_res; END IF;

  v_blocked := false;
  BEGIN
    PERFORM public.admin_safe_delete_or_reset_picklist(v_pl_worker_keep, 'TEST_KEEP_WORKER_01', 'Replay token', true, NULL, v_token);
  EXCEPTION WHEN insufficient_privilege THEN
    v_blocked := true;
  END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'TEST 1i FAILED: Replayed token was accepted'; END IF;
  RESET ROLE;

  -- ── TEST 2: Stale preview rejection + Completed cash removal + Expense preservation + Re-import ─
  INSERT INTO public.picklists (id, picklist_number, date, route_id, worker_id, status, total_amount, total_collected, total_cash)
  VALUES (v_pl_cash, 'TEST_CASH_02', CURRENT_DATE, v_route_a, v_syn_worker_id, 'completed', 1000, 1000, 1000);

  v_inv_id := gen_random_uuid();
  v_del_id := gen_random_uuid();
  v_pay_id := gen_random_uuid();
  INSERT INTO public.invoices (id, invoice_number, picklist_id, party_id, date, total_amount, net_amount, status)
  VALUES (v_inv_id, 'INV_CASH_02', v_pl_cash, v_party_id, CURRENT_DATE, 1000, 1000, 'paid');
  INSERT INTO public.deliveries (id, picklist_id, party_id, worker_id, invoice_id, status, total_amount, delivered_amount, collected_amount, payment_mode)
  VALUES (v_del_id, v_pl_cash, v_party_id, v_syn_worker_id, v_inv_id, 'delivered', 1000, 1000, 1000, 'cash');
  INSERT INTO public.payments (id, delivery_id, party_id, invoice_id, picklist_id, route_id, worker_id, amount, payment_mode, status, payment_date)
  VALUES (v_pay_id, v_del_id, v_party_id, v_inv_id, v_pl_cash, v_route_a, v_syn_worker_id, 1000, 'cash', 'collected', CURRENT_DATE);
  INSERT INTO public.invoice_payment_allocations (payment_id, invoice_id, delivery_id, allocated_amount, allocation_status)
  VALUES (v_pay_id, v_inv_id, v_del_id, 1000, 'active');
  INSERT INTO public.party_financial_ledger (party_id, invoice_id, delivery_id, picklist_id, route_id, entry_type, amount, direction, status)
  VALUES (v_party_id, v_inv_id, v_del_id, v_pl_cash, v_route_a, 'sale', 1000, 'debit', 'valid');
  INSERT INTO public.party_financial_ledger (party_id, invoice_id, delivery_id, payment_id, picklist_id, route_id, entry_type, amount, direction, status)
  VALUES (v_party_id, v_inv_id, v_del_id, v_pay_id, v_pl_cash, v_route_a, 'payment', 1000, 'credit', 'valid');
  INSERT INTO public.expenses (id, category, amount, date, payment_method, status, expense_type, worker_id, route_id, picklist_id)
  VALUES (v_exp_id, 'Fuel', 150, CURRENT_DATE, 'cash', 'approved', 'route_operating', v_syn_worker_id, v_route_a, v_pl_cash);

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_admin_prof_id, 'role', 'authenticated')::text, true);
  EXECUTE 'SET LOCAL ROLE authenticated';
  v_token := (public.issue_safe_delete_reauth_token(v_pl_cash, '4321', false))->>'token';
  v_blocked := false;
  BEGIN
    PERFORM public.admin_safe_delete_or_reset_picklist(v_pl_cash, 'TEST_CASH_02', 'Stale preview test', true, NULL, v_token, 'reset_and_remove', 500);
  EXCEPTION WHEN serialization_failure THEN
    v_blocked := true;
  END;
  IF NOT v_blocked THEN RAISE EXCEPTION 'TEST 2a FAILED: Stale payment total was not rejected'; END IF;

  v_token := (public.issue_safe_delete_reauth_token(v_pl_cash, '4321', false))->>'token';
  SELECT public.admin_safe_delete_or_reset_picklist(v_pl_cash, 'TEST_CASH_02', 'Test completed cash reset', true, 'idem-cash-2', v_token, 'reset_and_remove', 1000) INTO v_res;
  IF v_res->>'mode' <> 'reset_and_remove' OR (v_res->>'payments_reversed')::int <> 1 THEN
    RAISE EXCEPTION 'TEST 2b FAILED: Unexpected result %', v_res;
  END IF;

  -- Archived session cannot be reset twice
  v_blocked := false;
  BEGIN
    PERFORM public.issue_safe_delete_reauth_token(v_pl_cash, '4321', false);
  EXCEPTION WHEN raise_exception THEN
    v_blocked := true;
  END;
  RESET ROLE;
  IF NOT v_blocked THEN RAISE EXCEPTION 'TEST 2c FAILED: Archived session was not protected from second reset'; END IF;

  SELECT COUNT(*) INTO v_cnt FROM public.expenses WHERE id = v_exp_id;
  IF v_cnt <> 1 THEN RAISE EXCEPTION 'TEST 2d FAILED: Expense was deleted instead of preserved'; END IF;

  INSERT INTO public.picklists (picklist_number, date, route_id, worker_id, status, total_amount)
  VALUES ('TEST_CASH_02', CURRENT_DATE, v_route_a, v_syn_worker_id, 'assigned', 1000) RETURNING id INTO v_reimp_pl_id;
  INSERT INTO public.invoices (invoice_number, picklist_id, party_id, date, total_amount, net_amount, status)
  VALUES ('INV_CASH_02', v_reimp_pl_id, v_party_id, CURRENT_DATE, 1000, 1000, 'pending');

  -- ── TEST 3: Partially completed picklist (cash + credit + pending) ───────
  INSERT INTO public.picklists (id, picklist_number, date, route_id, worker_id, status, total_amount, total_collected, total_cash, total_credit)
  VALUES (v_pl_partial, 'TEST_PARTIAL_08', CURRENT_DATE, v_route_a, v_syn_worker_id, 'in_progress', 1200, 500, 500, 300);

  -- 3a. Cash delivery (500)
  v_inv_id := gen_random_uuid(); v_del_id := gen_random_uuid(); v_pay_id := gen_random_uuid();
  INSERT INTO public.invoices (id, invoice_number, picklist_id, party_id, date, total_amount, net_amount, status)
  VALUES (v_inv_id, 'INV_PART_CASH', v_pl_partial, v_party_p_cash, CURRENT_DATE, 500, 500, 'paid');
  INSERT INTO public.deliveries (id, picklist_id, party_id, worker_id, invoice_id, status, total_amount, delivered_amount, collected_amount, payment_mode)
  VALUES (v_del_id, v_pl_partial, v_party_p_cash, v_syn_worker_id, v_inv_id, 'delivered', 500, 500, 500, 'cash');
  INSERT INTO public.payments (id, delivery_id, party_id, invoice_id, picklist_id, route_id, worker_id, amount, payment_mode, status, payment_date)
  VALUES (v_pay_id, v_del_id, v_party_p_cash, v_inv_id, v_pl_partial, v_route_a, v_syn_worker_id, 500, 'cash', 'collected', CURRENT_DATE);
  INSERT INTO public.invoice_payment_allocations (payment_id, invoice_id, delivery_id, allocated_amount, allocation_status)
  VALUES (v_pay_id, v_inv_id, v_del_id, 500, 'active');
  INSERT INTO public.party_financial_ledger (party_id, invoice_id, delivery_id, picklist_id, route_id, entry_type, amount, direction, status)
  VALUES (v_party_p_cash, v_inv_id, v_del_id, v_pl_partial, v_route_a, 'sale', 500, 'debit', 'valid');
  INSERT INTO public.party_financial_ledger (party_id, invoice_id, delivery_id, payment_id, picklist_id, route_id, entry_type, amount, direction, status)
  VALUES (v_party_p_cash, v_inv_id, v_del_id, v_pay_id, v_pl_partial, v_route_a, 'payment', 500, 'credit', 'valid');

  -- 3b. Credit delivery (300)
  v_inv_id := gen_random_uuid(); v_del_id := gen_random_uuid();
  INSERT INTO public.invoices (id, invoice_number, picklist_id, party_id, date, total_amount, net_amount, status)
  VALUES (v_inv_id, 'INV_PART_CRED', v_pl_partial, v_party_p_cred, CURRENT_DATE, 300, 300, 'unpaid');
  INSERT INTO public.deliveries (id, picklist_id, party_id, worker_id, invoice_id, status, total_amount, delivered_amount, is_explicit_credit)
  VALUES (v_del_id, v_pl_partial, v_party_p_cred, v_syn_worker_id, v_inv_id, 'delivered', 300, 300, true);
  INSERT INTO public.party_financial_ledger (party_id, invoice_id, delivery_id, picklist_id, route_id, entry_type, amount, direction, status)
  VALUES (v_party_p_cred, v_inv_id, v_del_id, v_pl_partial, v_route_a, 'sale', 300, 'debit', 'valid');

  -- 3c. Pending delivery (400) + expense (90)
  v_inv_id := gen_random_uuid();
  INSERT INTO public.invoices (id, invoice_number, picklist_id, party_id, date, total_amount, net_amount, status)
  VALUES (v_inv_id, 'INV_PART_PEND', v_pl_partial, v_party_p_pend, CURRENT_DATE, 400, 400, 'pending');
  INSERT INTO public.deliveries (picklist_id, party_id, worker_id, invoice_id, status, total_amount)
  VALUES (v_pl_partial, v_party_p_pend, v_syn_worker_id, v_inv_id, 'pending', 400);
  INSERT INTO public.expenses (id, category, amount, date, payment_method, status, expense_type, worker_id, route_id, picklist_id)
  VALUES (v_exp_partial_id, 'Food/Batta', 90, CURRENT_DATE, 'cash', 'pending', 'route_operating', v_syn_worker_id, v_route_a, v_pl_partial);

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_admin_prof_id, 'role', 'authenticated')::text, true);
  EXECUTE 'SET LOCAL ROLE authenticated';
  v_token := (public.issue_safe_delete_reauth_token(v_pl_partial, '4321', false))->>'token';
  SELECT public.admin_safe_delete_or_reset_picklist(v_pl_partial, 'TEST_PARTIAL_08', 'Partial picklist reset', true, NULL, v_token, 'reset_and_remove', 500) INTO v_res;
  RESET ROLE;

  IF (v_res->>'payments_reversed')::int <> 1 OR COALESCE((v_res->>'sale_ledger_offset')::numeric, 0) <> 800 THEN
    RAISE EXCEPTION 'TEST 3 FAILED: Partial picklist expected rev=1, offset=800, got %', v_res;
  END IF;
  SELECT COUNT(*) INTO v_cnt FROM public.expenses WHERE id = v_exp_partial_id;
  IF v_cnt <> 1 THEN RAISE EXCEPTION 'TEST 3b FAILED: Partial picklist expense was not preserved'; END IF;
  IF EXISTS (
    SELECT 1 FROM public.parties
    WHERE id IN (v_party_p_cash, v_party_p_cred, v_party_p_pend, v_party_id)
      AND COALESCE(outstanding_amount, 0) <> 0
  ) THEN
    RAISE EXCEPTION 'TEST 3c FAILED: Party outstanding_amount was not zeroed after partial picklist reset';
  END IF;

  -- ── TEST 4: Master authorization on pending_reconciliation ───────────────
  INSERT INTO public.picklists (id, picklist_number, date, route_id, worker_id, status, financial_reconciliation_status, total_amount)
  VALUES (v_pl_pending, 'TEST_PEND_REC_03', CURRENT_DATE, v_route_a, v_syn_worker_id, 'pending_reconciliation', 'pending', 500);

  INSERT INTO public.master_audit_log (user_id, user_name, role, module, action, status, detail, entity_type, entity_id, system_authoritative)
  VALUES (v_master_id::text, 'Master', 'master', 'auth', 'login', 'success', 'master signed in via rate-limited gateway', 'profiles', v_master_id::text, true);

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_master_id, 'role', 'authenticated')::text, true);
  EXECUTE 'SET LOCAL ROLE authenticated';
  v_token := (public.issue_safe_delete_reauth_token(v_pl_pending, NULL, true))->>'token';
  SELECT public.admin_safe_delete_or_reset_picklist(v_pl_pending, 'TEST_PEND_REC_03', 'Master pending rec removal', true, NULL, v_token, 'reset_and_remove', 0) INTO v_res;
  RESET ROLE;
  IF COALESCE((v_res->>'success')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'TEST 4 FAILED: Master could not remove pending_reconciliation picklist';
  END IF;

  -- ── TEST 5: Verified/Pending UPI & Cleared/Pending Cheques ALL blocked ───
  INSERT INTO public.picklists (id, picklist_number, date, route_id, worker_id, status, total_amount)
  VALUES
    (v_pl_upi, 'TEST_UPI_05', CURRENT_DATE, v_route_a, v_syn_worker_id, 'completed', 400),
    (v_pl_pend_upi, 'TEST_PUP_05B', CURRENT_DATE, v_route_a, v_syn_worker_id, 'completed', 300),
    (v_pl_chq, 'TEST_CHQ_06', CURRENT_DATE, v_route_a, v_syn_worker_id, 'completed', 600),
    (v_pl_pend_chq, 'TEST_PCH_06B', CURRENT_DATE, v_route_a, v_syn_worker_id, 'completed', 200);

  INSERT INTO public.payments (party_id, picklist_id, route_id, worker_id, amount, payment_mode, status, verification_status, payment_date)
  VALUES
    (v_party_id, v_pl_upi, v_route_a, v_syn_worker_id, 400, 'upi', 'collected', 'verified', CURRENT_DATE),
    (v_party_id, v_pl_pend_upi, v_route_a, v_syn_worker_id, 300, 'upi', 'pending', 'pending_verification', CURRENT_DATE),
    (v_party_id, v_pl_chq, v_route_a, v_syn_worker_id, 600, 'cheque', 'cleared', 'verified', CURRENT_DATE),
    (v_party_id, v_pl_pend_chq, v_route_a, v_syn_worker_id, 200, 'cheque', 'pending', 'pending_verification', CURRENT_DATE);

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_admin_prof_id, 'role', 'authenticated')::text, true);
  EXECUTE 'SET LOCAL ROLE authenticated';
  FOREACH v_del_id IN ARRAY ARRAY[v_pl_upi, v_pl_pend_upi, v_pl_chq, v_pl_pend_chq]
  LOOP
    SELECT public.admin_safe_picklist_delete_preview(v_del_id) INTO v_preview;
    IF COALESCE((v_preview->>'can_proceed')::boolean, true) IS NOT FALSE THEN
      RAISE EXCEPTION 'TEST 5 FAILED: UPI/Cheque picklist % was not blocked', v_del_id;
    END IF;
  END LOOP;
  RESET ROLE;

  -- ── TEST 6: Worker authorization rejection ───────────────────────────────
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_worker_prof, 'role', 'authenticated')::text, true);
  EXECUTE 'SET LOCAL ROLE authenticated';
  v_blocked := false;
  BEGIN
    PERFORM public.issue_safe_delete_reauth_token(v_pl_worker_keep, '5678', false);
  EXCEPTION WHEN insufficient_privilege THEN
    v_blocked := true;
  END;
  RESET ROLE;
  IF NOT v_blocked THEN RAISE EXCEPTION 'TEST 6 FAILED: Worker was allowed to mint reauth token'; END IF;

  -- ── TEST 7: Record- & value-level verification of preserved sessions ─────
  SELECT string_agg(
    pl.id::text || ':' || pl.picklist_number || ':' || pl.status || ':' ||
    COALESCE(pl.total_amount, 0)::text || ':' || COALESCE(pl.total_collected, 0)::text || ':' ||
    COALESCE((SELECT SUM(d.delivered_amount) FROM public.deliveries d WHERE d.picklist_id = pl.id), 0)::text || ':' ||
    COALESCE((SELECT SUM(p.amount) FROM public.payments p WHERE p.picklist_id = pl.id AND p.status = 'collected'), 0)::text,
    '|' ORDER BY pl.id
  )
  INTO v_keep_after
  FROM public.picklists pl
  WHERE pl.id IN (v_pl_worker_keep, v_pl_other_route);

  IF v_keep_before IS DISTINCT FROM v_keep_after THEN
    RAISE EXCEPTION 'TEST 7 FAILED: Preserved session records/values mutated (% -> %)', v_keep_before, v_keep_after;
  END IF;

  RAISE NOTICE 'ALL SAFE PICKLIST DELETE & RESET REGRESSION TESTS PASSED';
END $$;

ROLLBACK;
