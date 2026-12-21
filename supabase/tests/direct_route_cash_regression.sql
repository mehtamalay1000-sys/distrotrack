-- ============================================================================
-- DistroTrack — Option B: Direct Current-Delivery Cash & Pending Prior
-- Outstanding Recovery Regression (Migration 074 + 065/069/073)
-- Separates Mixed Cash+UPI+Credit (v_party_mix) from Isolated Option B
-- Prior Outstanding Recovery (v_party_optb) with full diagnostic snapshots.
-- ============================================================================

BEGIN;

DO $$
DECLARE
  v_worker_id uuid := gen_random_uuid();
  v_worker_prof uuid;
  v_other_worker_id uuid := gen_random_uuid();
  v_other_worker_prof uuid;
  v_admin_id uuid := gen_random_uuid();
  v_admin_prof uuid;
  v_route_id uuid := gen_random_uuid();
  v_other_route_id uuid := gen_random_uuid();
  v_prod_id uuid := gen_random_uuid();

  v_party_cash uuid := gen_random_uuid();
  v_party_mix  uuid := gen_random_uuid();
  v_party_optb uuid := gen_random_uuid();
  v_other_party uuid := gen_random_uuid();

  v_pl_id uuid := gen_random_uuid();
  v_del_cash uuid := gen_random_uuid();
  v_del_mix  uuid := gen_random_uuid();
  v_del_optb uuid := gen_random_uuid();
  v_di_cash uuid := gen_random_uuid();
  v_di_mix  uuid := gen_random_uuid();
  v_di_optb uuid := gen_random_uuid();

  v_pay_status text;
  v_verif text;
  v_alloc_status text;
  v_out numeric;
  v_cnt int;
  v_prior_res jsonb;
  v_prior_id uuid;
  v_prior_id_2 uuid;
  v_apr_res jsonb;
  v_dup_caught boolean := false;
  v_unauth_caught boolean := false;

  v_snap text;
BEGIN
  INSERT INTO public.pin_users (id, name, phone, pin, role, status)
  VALUES (v_admin_id, '__SYN_074_ADMIN__', '9999000073', '4321', 'owner', 'active');
  SELECT p.id INTO v_admin_prof FROM public.profiles p WHERE p.pin_user_id = v_admin_id LIMIT 1;

  INSERT INTO public.workers (id, name, phone, pin, status)
  VALUES
    (v_worker_id, '__SYN_074_WORKER__', '9999000074', '5678', 'active'),
    (v_other_worker_id, '__SYN_074_OTHER_W__', '9999000075', '6789', 'active');
  SELECT p.id INTO v_worker_prof FROM public.profiles p WHERE p.worker_id = v_worker_id LIMIT 1;
  SELECT p.id INTO v_other_worker_prof FROM public.profiles p WHERE p.worker_id = v_other_worker_id LIMIT 1;
  IF v_worker_prof IS NULL OR v_other_worker_prof IS NULL OR v_admin_prof IS NULL THEN RAISE EXCEPTION 'Profile trigger did not fire'; END IF;

  INSERT INTO public.routes (id, name, code, assigned_worker_id, status)
  VALUES
    (v_route_id, '074 Test Route', '__074_RT__', v_worker_id, 'active'),
    (v_other_route_id, '074 Other Route', '__074_RT_2__', v_other_worker_id, 'active');

  INSERT INTO public.products (id, name, sku, uom, mrp, rate, status)
  VALUES (v_prod_id, '074 Test SKU', '__074_SKU__', 'EA', 100, 100, 'active');

  INSERT INTO public.parties (id, name, code, route_id, opening_balance, outstanding_amount, status)
  VALUES
    (v_party_cash, '074 Cash Party', '__074_PTY_C__', v_route_id, 0, 0, 'active'),
    (v_party_mix,  '074 Mix Party',  '__074_PTY_M__', v_route_id, 0, 0, 'active'),
    (v_party_optb, '074 OptB Party', '__074_PTY_B__', v_route_id, 0, 0, 'active'),
    (v_other_party,'074 Other Party','__074_PTY_O__', v_other_route_id, 0, 100, 'active');

  INSERT INTO public.picklists (id, picklist_number, date, route_id, worker_id, status, total_amount)
  VALUES (v_pl_id, '__074_PL__', CURRENT_DATE, v_route_id, v_worker_id, 'in_progress', 1750);

  INSERT INTO public.picklist_load_items (picklist_id, product_id, sku, loaded_quantity)
  VALUES (v_pl_id, v_prod_id, '__074_SKU__', 18);

  INSERT INTO public.deliveries (id, picklist_id, party_id, worker_id, status, total_amount)
  VALUES
    (v_del_cash, v_pl_id, v_party_cash, v_worker_id, 'out_for_delivery', 500),
    (v_del_mix,  v_pl_id, v_party_mix,  v_worker_id, 'out_for_delivery', 1000),
    (v_del_optb, v_pl_id, v_party_optb, v_worker_id, 'out_for_delivery', 250);

  INSERT INTO public.delivery_items (id, delivery_id, product_id, sku, product_name, ordered_qty, free_quantity, rate, amount, ordered_amount)
  VALUES
    (v_di_cash, v_del_cash, v_prod_id, '__074_SKU__', '074 Test SKU', 5, 0, 100, 500, 500),
    (v_di_mix,  v_del_mix,  v_prod_id, '__074_SKU__', '074 Test SKU', 10, 0, 100, 1000, 1000),
    (v_di_optb, v_del_optb, v_prod_id, '__074_SKU__', '074 Test SKU', 2.5, 0, 100, 250, 250);

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_worker_prof, 'role', 'authenticated')::text, true);
  EXECUTE 'SET LOCAL ROLE authenticated';

  -- 1. Individual Worker cash collection -> directly collected
  PERFORM public.complete_delivery_with_ledger(
    p_delivery_id => v_del_cash,
    p_worker_id => v_worker_id,
    p_items => jsonb_build_array(jsonb_build_object('delivery_item_id', v_di_cash, 'delivered_qty', 5, 'delivered_free_qty', 0, 'returned_qty', 0, 'returned_free_qty', 0, 'damaged_qty', 0, 'damaged_free_qty', 0)),
    p_payment_mode => 'cash'::text,
    p_payment_amount => 500::numeric
  );

  -- 2. Mixed cash (400) + UPI (350 pending_verif) + credit (250) => outstanding = 600 (350 pending UPI + 250 credit)
  PERFORM public.complete_delivery_with_ledger(
    p_delivery_id => v_del_mix,
    p_worker_id => v_worker_id,
    p_items => jsonb_build_array(jsonb_build_object('delivery_item_id', v_di_mix, 'delivered_qty', 10, 'delivered_free_qty', 0, 'returned_qty', 0, 'returned_free_qty', 0, 'damaged_qty', 0, 'damaged_free_qty', 0)),
    p_payment_mode => 'cash'::text,
    p_payment_amount => 0::numeric,
    p_payments => jsonb_build_array(
      jsonb_build_object('mode', 'cash', 'amount', 400),
      jsonb_build_object('mode', 'upi', 'amount', 350, 'reference_number', 'UTR074TEST999'),
      jsonb_build_object('mode', 'credit', 'amount', 250)
    )
  );

  -- 2b. Isolated Option B party: ₹250 pure credit delivery -> outstanding = 250
  PERFORM public.complete_delivery_with_ledger(
    p_delivery_id => v_del_optb,
    p_worker_id => v_worker_id,
    p_items => jsonb_build_array(jsonb_build_object('delivery_item_id', v_di_optb, 'delivered_qty', 2.5, 'delivered_free_qty', 0, 'returned_qty', 0, 'returned_free_qty', 0, 'damaged_qty', 0, 'damaged_free_qty', 0)),
    p_payment_mode => 'credit'::text,
    p_payment_amount => 0::numeric
  );

  RESET ROLE;

  -- Verify Mixed Party outstanding = 600 (1000 sale - 400 collected cash; 350 pending UPI still open)
  SELECT outstanding_amount INTO v_out FROM public.parties WHERE id = v_party_mix;
  IF v_out <> 600 THEN RAISE EXCEPTION 'TEST 2 FAILED: Mixed party expected outstanding=600 (250 credit + 350 pending UPI), got %', v_out; END IF;

  -- Snapshot before Option B ₹100 prior recovery
  SELECT format('stored_out=%s, ledger_net=%s, pending_cash=%s',
    pt.outstanding_amount,
    COALESCE((SELECT SUM(CASE WHEN direction='debit' THEN amount ELSE -amount END) FROM public.party_financial_ledger WHERE party_id=pt.id AND status='valid'), 0),
    COALESCE((SELECT SUM(amount) FROM public.payments WHERE party_id=pt.id AND payment_mode='cash' AND status='pending'), 0)
  ) INTO v_snap FROM public.parties pt WHERE pt.id = v_party_optb;
  RAISE NOTICE 'OPTB_BEFORE_PRIOR_RECOVERY: %', v_snap;

  -- 3. Worker prior outstanding cash recovery (100 of 250) on isolated v_party_optb -> MUST stay pending
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_worker_prof, 'role', 'authenticated')::text, true);
  EXECUTE 'SET LOCAL ROLE authenticated';

  SELECT public.record_party_payment_with_ledger(
    p_party_id => v_party_optb,
    p_amount => 100::numeric,
    p_payment_mode => 'cash'::text,
    p_worker_id => v_worker_id,
    p_route_id => v_route_id,
    p_notes => 'Prior udhari partial cash'::text,
    p_payment_date => CURRENT_DATE,
    p_idempotency_key => 'idem-prior-100'::text,
    p_collection_scope => 'prior_outstanding'::text
  ) INTO v_prior_res;
  v_prior_id := (v_prior_res->>'payment_id')::uuid;

  -- Duplicate/over-collection against reserved pending amount (100 pending + 200 > 250) must be blocked
  BEGIN
    PERFORM public.record_party_payment_with_ledger(
      p_party_id => v_party_optb,
      p_amount => 200::numeric,
      p_payment_mode => 'cash'::text,
      p_worker_id => v_worker_id,
      p_route_id => v_route_id,
      p_notes => 'Duplicate over-collection'::text,
      p_payment_date => CURRENT_DATE,
      p_idempotency_key => 'idem-prior-200-fail'::text,
      p_collection_scope => 'prior_outstanding'::text
    );
  EXCEPTION WHEN raise_exception THEN
    v_dup_caught := true;
  END;
  IF NOT v_dup_caught THEN RAISE EXCEPTION 'TEST 3b FAILED: Pending reservation did not block duplicate collection'; END IF;

  -- Negative auth: worker cannot collect for party on another route
  v_unauth_caught := false;
  BEGIN
    PERFORM public.record_party_payment_with_ledger(
      p_party_id => v_other_party,
      p_amount => 50::numeric,
      p_payment_mode => 'cash'::text,
      p_worker_id => v_worker_id,
      p_route_id => v_route_id,
      p_idempotency_key => 'idem-unauth-party'::text,
      p_collection_scope => 'prior_outstanding'::text
    );
  EXCEPTION WHEN insufficient_privilege THEN
    v_unauth_caught := true;
  END;
  IF NOT v_unauth_caught THEN RAISE EXCEPTION 'TEST 3d FAILED: Worker collected for unauthorized party'; END IF;

  -- Negative auth: worker cannot approve their own pending payment
  v_unauth_caught := false;
  BEGIN
    PERFORM public.approve_worker_payment_with_ledger(
      p_payment_id => v_prior_id,
      p_actor_id => 'worker'::text,
      p_notes => 'Self approval attempt'::text
    );
  EXCEPTION WHEN insufficient_privilege THEN
    v_unauth_caught := true;
  END;
  IF NOT v_unauth_caught THEN RAISE EXCEPTION 'TEST 3e FAILED: Worker approved own pending payment'; END IF;

  RESET ROLE;

  -- Negative auth: unassigned worker cannot collect on v_route_id
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_other_worker_prof, 'role', 'authenticated')::text, true);
  EXECUTE 'SET LOCAL ROLE authenticated';
  v_unauth_caught := false;
  BEGIN
    PERFORM public.record_party_payment_with_ledger(
      p_party_id => v_party_optb,
      p_amount => 50::numeric,
      p_payment_mode => 'cash'::text,
      p_worker_id => v_other_worker_id,
      p_route_id => v_route_id,
      p_idempotency_key => 'idem-unauth-worker'::text,
      p_collection_scope => 'prior_outstanding'::text
    );
  EXCEPTION WHEN insufficient_privilege THEN
    v_unauth_caught := true;
  END;
  RESET ROLE;
  IF NOT v_unauth_caught THEN RAISE EXCEPTION 'TEST 3f FAILED: Unassigned worker collected on route'; END IF;

  SELECT status, verification_status INTO v_pay_status, v_verif FROM public.payments WHERE delivery_id = v_del_cash AND payment_mode = 'cash';
  IF v_pay_status <> 'collected' OR v_verif <> 'not_required' THEN RAISE EXCEPTION 'TEST 1 FAILED: Individual cash status=%, verif=%', v_pay_status, v_verif; END IF;

  SELECT status, verification_status INTO v_pay_status, v_verif FROM public.payments WHERE id = v_prior_id;
  IF v_pay_status <> 'pending' OR v_verif <> 'pending_verification' THEN RAISE EXCEPTION 'TEST 3a FAILED: Prior cash status=%, verif=%', v_pay_status, v_verif; END IF;

  SELECT outstanding_amount INTO v_out FROM public.parties WHERE id = v_party_optb;
  SELECT COUNT(*) INTO v_cnt FROM public.party_financial_ledger WHERE party_id = v_party_optb AND entry_type = 'payment' AND status = 'valid';
  IF v_out <> 250 OR v_cnt <> 0 THEN RAISE EXCEPTION 'TEST 3c FAILED: Pre-approval out=% (exp 250), payment ledger cnt=% (exp 0)', v_out, v_cnt; END IF;

  -- 4. Admin approval -> collected, active allocation, ledger credit once, outstanding 250 -> 150
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_admin_prof, 'role', 'authenticated')::text, true);
  EXECUTE 'SET LOCAL ROLE authenticated';

  SELECT public.approve_worker_payment_with_ledger(
    p_payment_id => v_prior_id,
    p_actor_id => 'admin'::text,
    p_notes => 'Cash received'::text
  ) INTO v_apr_res;
  IF (v_apr_res->>'success')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'TEST 4a FAILED: Approval failed %', v_apr_res; END IF;

  -- Repeated / idempotent approval -> already_approved = true, no double reduction
  SELECT public.approve_worker_payment_with_ledger(
    p_payment_id => v_prior_id,
    p_actor_id => 'admin'::text,
    p_notes => 'Dup approval'::text
  ) INTO v_apr_res;
  IF COALESCE((v_apr_res->>'already_approved')::boolean, false) IS NOT TRUE THEN RAISE EXCEPTION 'TEST 4b FAILED: Repeated approval not idempotent'; END IF;

  RESET ROLE;

  SELECT outstanding_amount INTO v_out FROM public.parties WHERE id = v_party_optb;
  SELECT COUNT(*) INTO v_cnt FROM public.party_financial_ledger WHERE party_id = v_party_optb AND entry_type = 'payment' AND status = 'valid';
  IF v_out <> 150 OR v_cnt <> 1 THEN RAISE EXCEPTION 'TEST 4c FAILED: Post-approval out=% (exp 150), payment ledger cnt=% (exp 1)', v_out, v_cnt; END IF;

  -- 5. Rejection releases reservation & preserves outstanding
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_worker_prof, 'role', 'authenticated')::text, true);
  EXECUTE 'SET LOCAL ROLE authenticated';
  SELECT public.record_party_payment_with_ledger(
    p_party_id => v_party_optb,
    p_amount => 150::numeric,
    p_payment_mode => 'cash'::text,
    p_worker_id => v_worker_id,
    p_route_id => v_route_id,
    p_notes => 'Second prior recovery'::text,
    p_payment_date => CURRENT_DATE,
    p_idempotency_key => 'idem-prior-150'::text,
    p_collection_scope => 'prior_outstanding'::text
  ) INTO v_prior_res;
  v_prior_id_2 := (v_prior_res->>'payment_id')::uuid;
  RESET ROLE;

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_admin_prof, 'role', 'authenticated')::text, true);
  EXECUTE 'SET LOCAL ROLE authenticated';
  PERFORM public.reject_worker_payment_with_ledger(
    p_payment_id => v_prior_id_2,
    p_reason => 'Cash not handed over'::text,
    p_actor_id => 'admin'::text
  );
  SELECT allocation_status INTO v_alloc_status FROM public.invoice_payment_allocations WHERE payment_id = v_prior_id_2 LIMIT 1;
  IF v_alloc_status IS NOT NULL AND v_alloc_status <> 'released' THEN
    RAISE EXCEPTION 'TEST 5a FAILED: Expected released allocation after reject, got %', v_alloc_status;
  END IF;

  -- Reversal of approved 100 payment restores 150 -> 250
  PERFORM public.reverse_payment_with_ledger(
    p_payment_id => v_prior_id,
    p_actor_id => 'admin'::text,
    p_reason => 'Test reversal'::text
  );
  RESET ROLE;

  SELECT outstanding_amount INTO v_out FROM public.parties WHERE id = v_party_optb;
  IF v_out <> 250 THEN RAISE EXCEPTION 'TEST 5b FAILED: Expected outstanding=250 after reject+reverse, got %', v_out; END IF;

  SELECT COUNT(*) INTO v_cnt FROM public.party_financial_ledger WHERE party_id = v_party_cash AND entry_type = 'payment' AND status = 'valid';
  IF v_cnt <> 1 THEN RAISE EXCEPTION 'TEST 6 FAILED: Expected 1 cash ledger credit, got %', v_cnt; END IF;

  RAISE NOTICE 'ALL MIGRATION 074 DIRECT ROUTE CASH REGRESSION TESTS PASSED';
END $$;

ROLLBACK;
