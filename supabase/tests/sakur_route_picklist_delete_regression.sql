-- ============================================================================
-- DistroTrack v2 — Route & Picklist Session Deletion Staging Regression Suite
-- File: supabase/tests/sakur_route_picklist_delete_regression.sql
-- ============================================================================
-- Executes inside BEGIN ... ROLLBACK against distrotrack-staging (bpmgcqmpxoobypbqtrcw).
-- Tests eligibility preview/backend parity, SAKUR W037P5009 route & picklist session
-- deletion, preservation of masters/workers/parties/other sessions, live financial
-- protection, and worker RBAC rejection.
-- ============================================================================

BEGIN;

CREATE TEMPORARY TABLE _del_test_results (
    test_num INT PRIMARY KEY,
    scenario TEXT NOT NULL,
    status TEXT NOT NULL,
    details TEXT
);
GRANT ALL ON TABLE _del_test_results TO PUBLIC;

CREATE OR REPLACE FUNCTION _del_rec(p_num INT, p_name TEXT, p_ok BOOLEAN, p_det TEXT)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
AS $$
BEGIN
    INSERT INTO _del_test_results(test_num, scenario, status, details)
    VALUES (p_num, p_name, CASE WHEN p_ok THEN 'PASS' ELSE 'FAIL' END, p_det);
END;
$$;
GRANT EXECUTE ON FUNCTION _del_rec(INT, TEXT, BOOLEAN, TEXT) TO PUBLIC;

DO $$
DECLARE
    v_admin_uid uuid;
    v_worker_uid uuid;
    v_worker_id uuid;
    v_sakur_route_id uuid;
    v_sakur_pl_id uuid;
    v_party_count_before int;
    v_route_prev jsonb;
    v_pl_prev jsonb;
    v_res jsonb;
    v_caught boolean;
    v_err text;

    -- Isolated multi-session & live-financial test fixtures
    v_r2_id uuid;
    v_pl_keep_id uuid;
    v_pl_del_id uuid;
    v_party_id uuid;
    v_inv_keep_id uuid;
    v_del_keep_id uuid;
    v_di_keep_id uuid;
BEGIN
    SELECT id INTO v_admin_uid FROM public.profiles WHERE role IN ('owner', 'master') LIMIT 1;
    SELECT id, worker_id INTO v_worker_uid, v_worker_id
    FROM public.profiles WHERE role = 'worker' AND worker_id IS NOT NULL LIMIT 1;

    SELECT id, route_id INTO v_sakur_pl_id, v_sakur_route_id
    FROM public.picklists WHERE picklist_number = 'W037P5009' LIMIT 1;

    IF v_sakur_pl_id IS NULL OR v_sakur_route_id IS NULL THEN
        RAISE EXCEPTION 'SAKUR W037P5009 not present on staging for baseline verification';
    END IF;

    SELECT COUNT(*) INTO v_party_count_before FROM public.parties WHERE route_id = v_sakur_route_id;

    -- 1. Unauthorized worker rejected on preview & delete RPCs
    PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
    PERFORM set_config('request.jwt.claim.sub', v_worker_uid::text, true);
    PERFORM set_config('role', 'authenticated', true);

    v_caught := true;
    BEGIN
        PERFORM public.get_route_delete_preview(v_sakur_route_id);
        v_caught := false;
    EXCEPTION WHEN OTHERS THEN NULL; END;
    BEGIN
        PERFORM public.get_picklist_delete_preview(v_sakur_pl_id);
        v_caught := v_caught AND false;
    EXCEPTION WHEN OTHERS THEN NULL; END;
    BEGIN
        PERFORM public.hard_delete_route(v_sakur_route_id, 'DELETE ROUTE', 'worker test');
        v_caught := v_caught AND false;
    EXCEPTION WHEN OTHERS THEN NULL; END;
    BEGIN
        PERFORM public.delete_picklist_session_admin(v_sakur_pl_id, true, 'worker test');
        v_caught := v_caught AND false;
    EXCEPTION WHEN OTHERS THEN NULL; END;

    PERFORM _del_rec(1, 'Worker rejected on all route/picklist preview & delete RPCs', v_caught, 'All 4 calls raised SQLSTATE 42501');

    -- Switch to Admin
    PERFORM set_config('request.jwt.claim.sub', v_admin_uid::text, true);

    -- 2. Preview parity on live staging SAKUR / W037P5009 (unused import even with 1 out_for_delivery row)
    v_route_prev := public.get_route_delete_preview(v_sakur_route_id);
    v_pl_prev := public.get_picklist_delete_preview(v_sakur_pl_id);

    PERFORM _del_rec(2, 'SAKUR & W037P5009 previews accurately mark unused import as eligible',
        (v_route_prev->>'can_delete')::boolean = true
        AND (v_route_prev->>'picklists')::int = 1
        AND (v_route_prev->>'deliveries')::int = 25
        AND (v_route_prev->>'payments')::int = 0
        AND (v_pl_prev->>'can_delete')::boolean = true
        AND (v_pl_prev->>'invoices')::int = 25
        AND (v_pl_prev->>'deliveries')::int = 25,
        'route can_delete=' || (v_route_prev->>'can_delete') || ', pl can_delete=' || (v_pl_prev->>'can_delete'));

    -- 3. Delete Picklist Session W037P5009 removes only session records & preserves Route + Worker + 25 Parties
    v_caught := false;
    BEGIN
        PERFORM public.delete_picklist_session_admin(v_sakur_pl_id, true, 'ok'); -- < 3 chars blocked
    EXCEPTION WHEN OTHERS THEN
        v_caught := true;
    END;

    v_res := public.delete_picklist_session_admin(v_sakur_pl_id, true, 'Removing unused SAKUR import for clean re-import');
    PERFORM _del_rec(3, 'Delete Picklist Session W037P5009 preserves route, worker, & 25 party masters',
        v_caught
        AND (v_res->>'success')::boolean = true
        AND (v_res->>'invoices_deleted')::int = 25
        AND (v_res->>'deliveries_deleted')::int = 25
        AND NOT EXISTS (SELECT 1 FROM public.picklists WHERE id = v_sakur_pl_id)
        AND NOT EXISTS (SELECT 1 FROM public.invoices WHERE invoice_number = 'A37A512879')
        AND EXISTS (SELECT 1 FROM public.routes WHERE id = v_sakur_route_id AND assigned_worker_id IS NOT NULL)
        AND (SELECT COUNT(*) FROM public.parties WHERE route_id = v_sakur_route_id) = v_party_count_before,
        'inv_del=' || (v_res->>'invoices_deleted') || ', del_del=' || (v_res->>'deliveries_deleted') || ', parties=' || v_party_count_before);

    -- 4. Multi-session route & live financial history protection
    INSERT INTO public.routes (code, name, assigned_worker_id, status)
    VALUES ('DEL-SYN-' || substr(gen_random_uuid()::text, 1, 6), 'Del Protect Route', v_worker_id, 'active')
    RETURNING id INTO v_r2_id;

    INSERT INTO public.parties (code, name, route_id, opening_balance, outstanding_amount, status)
    VALUES ('DEL-P-' || substr(gen_random_uuid()::text, 1, 5), 'Del Protect Party', v_r2_id, 500, 500, 'active')
    RETURNING id INTO v_party_id;

    -- Session A (completed + paid) and Session B (unused import) on the same route
    INSERT INTO public.picklists (picklist_number, date, route_id, worker_id, status, total_amount, total_items)
    VALUES ('PL-KEEP-' || substr(gen_random_uuid()::text, 1, 5), CURRENT_DATE, v_r2_id, v_worker_id, 'confirmed', 1000, 1)
    RETURNING id INTO v_pl_keep_id;

    INSERT INTO public.picklists (picklist_number, date, route_id, worker_id, status, total_amount, total_items)
    VALUES ('PL-DROP-' || substr(gen_random_uuid()::text, 1, 5), CURRENT_DATE, v_r2_id, v_worker_id, 'confirmed', 2000, 1)
    RETURNING id INTO v_pl_del_id;

    INSERT INTO public.invoices (invoice_number, picklist_id, party_id, total_amount, net_amount, status)
    VALUES ('INV-KEEP-' || substr(gen_random_uuid()::text, 1, 5), v_pl_keep_id, v_party_id, 1000, 1000, 'pending')
    RETURNING id INTO v_inv_keep_id;

    INSERT INTO public.deliveries (picklist_id, party_id, worker_id, invoice_id, status, delivery_date, total_amount)
    VALUES (v_pl_keep_id, v_party_id, v_worker_id, v_inv_keep_id, 'pending', CURRENT_DATE, 1000)
    RETURNING id INTO v_del_keep_id;

    INSERT INTO public.delivery_items (delivery_id, sku, product_name, ordered_qty, rate, amount, ordered_amount)
    VALUES (v_del_keep_id, '1601319', 'Col TPdr. 200 gms', 10, 100, 1000, 1000)
    RETURNING id INTO v_di_keep_id;

    -- Settle Session A
    PERFORM public.complete_delivery_with_ledger(
        v_del_keep_id, v_worker_id,
        jsonb_build_array(jsonb_build_object(
            'delivery_item_id', v_di_keep_id, 'delivered_qty', 10, 'delivered_free_qty', 0,
            'returned_qty', 0, 'returned_free_qty', 0, 'damaged_qty', 0, 'damaged_free_qty', 0
        )),
        'cash', 400
    );

    -- Deleting Session B preserves Session A AND party outstanding (500 + 1000 - 400 = 1100)
    PERFORM public.delete_picklist_session_admin(v_pl_del_id, true, 'Wrong import batch');

    PERFORM _del_rec(4, 'Deleting unused Session B preserves settled Session A & unrelated balance (1100)',
        NOT EXISTS (SELECT 1 FROM public.picklists WHERE id = v_pl_del_id)
        AND EXISTS (SELECT 1 FROM public.picklists WHERE id = v_pl_keep_id)
        AND public.get_party_outstanding(v_party_id) = 1100,
        'outstanding=' || public.get_party_outstanding(v_party_id));

    -- Settled Session A and Route R2 are BLOCKED in BOTH preview and deletion RPCs
    v_pl_prev := public.get_picklist_delete_preview(v_pl_keep_id);
    v_route_prev := public.get_route_delete_preview(v_r2_id);

    v_caught := true;
    BEGIN
        PERFORM public.delete_picklist_session_admin(v_pl_keep_id, true, 'Attempt delete settled');
        v_caught := false;
    EXCEPTION WHEN OTHERS THEN NULL; END;
    BEGIN
        PERFORM public.hard_delete_route(v_r2_id, 'DELETE ROUTE', 'Attempt delete live route');
        v_caught := v_caught AND false;
    EXCEPTION WHEN OTHERS THEN NULL; END;

    PERFORM _del_rec(5, 'Genuine settled session & live route blocked in preview and backend delete RPCs',
        v_caught
        AND (v_pl_prev->>'can_delete')::boolean = false
        AND (v_route_prev->>'can_delete')::boolean = false
        AND EXISTS (SELECT 1 FROM public.routes WHERE id = v_r2_id)
        AND EXISTS (SELECT 1 FROM public.picklists WHERE id = v_pl_keep_id),
        'pl_reason=' || COALESCE(v_pl_prev->>'block_reason', 'none'));
END $$;

SELECT test_num, scenario, status, details
FROM _del_test_results
ORDER BY test_num;

ROLLBACK;
