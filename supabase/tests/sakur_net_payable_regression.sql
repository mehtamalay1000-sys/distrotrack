-- ============================================================================
-- DistroTrack v2 — SAKUR Net Payable & Delivery Valuation Staging Regression
-- File: supabase/tests/sakur_net_payable_regression.sql
-- ============================================================================
-- Executes inside BEGIN ... ROLLBACK against distrotrack-staging (bpmgcqmpxoobypbqtrcw)
-- using the actual imported SAKUR deliveries (A37A512879 GANESH SUPER SHOPPY and
-- A37A512859 OM SAI MEDICAL) plus isolated clones of A37A512879 for every settlement path.
-- Zero persistent writes.
-- ============================================================================

BEGIN;

CREATE TEMPORARY TABLE _sakur_test_results (
    test_num INT PRIMARY KEY,
    scenario TEXT NOT NULL,
    status TEXT NOT NULL,
    details TEXT
);
GRANT ALL ON TABLE _sakur_test_results TO PUBLIC;

CREATE OR REPLACE FUNCTION _sakur_rec(p_num INT, p_name TEXT, p_ok BOOLEAN, p_det TEXT)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
AS $$
BEGIN
    INSERT INTO _sakur_test_results(test_num, scenario, status, details)
    VALUES (p_num, p_name, CASE WHEN p_ok THEN 'PASS' ELSE 'FAIL' END, p_det);
END;
$$;
GRANT EXECUTE ON FUNCTION _sakur_rec(INT, TEXT, BOOLEAN, TEXT) TO PUBLIC;

DO $$
DECLARE
    v_admin_uid uuid;
    v_del_879 uuid;
    v_del_859 uuid;
    v_src_inv record;
    v_src_del record;
    v_picklist_id uuid;

    -- Cloned isolated deliveries matching A37A512879's exact items & net amounts
    v_inv_c1 uuid; v_del_c1 uuid; v_party_c1 uuid; v_items_c1 jsonb;
    v_inv_c2 uuid; v_del_c2 uuid; v_party_c2 uuid; v_items_c2 jsonb;
    v_inv_c3 uuid; v_del_c3 uuid; v_party_c3 uuid; v_items_c3 jsonb;
    v_inv_c4 uuid; v_del_c4 uuid; v_party_c4 uuid; v_items_c4 jsonb;

    v_items_879 jsonb;
    v_items_859 jsonb;
    v_val jsonb;
    v_res jsonb;
    v_caught boolean := false;
    v_err text := '';
BEGIN
    SELECT id INTO v_admin_uid FROM public.profiles WHERE role IN ('owner', 'master') LIMIT 1;
    SELECT d.*, i.invoice_number AS inv_no, i.net_amount AS inv_net, i.total_amount AS inv_tot
    INTO v_src_del
    FROM public.deliveries d
    JOIN public.invoices i ON i.id = d.invoice_id
    WHERE i.invoice_number = 'A37A512879' LIMIT 1;

    SELECT * INTO v_src_inv FROM public.invoices WHERE id = v_src_del.invoice_id;
    SELECT d.id INTO v_del_859 FROM public.deliveries d JOIN public.invoices i ON i.id = d.invoice_id WHERE i.invoice_number = 'A37A512859' LIMIT 1;

    IF v_src_del.id IS NULL OR v_del_859 IS NULL THEN
        RAISE EXCEPTION 'SAKUR deliveries A37A512879 / A37A512859 not found on staging';
    END IF;

    v_del_879 := v_src_del.id;
    v_picklist_id := v_src_del.picklist_id;

    PERFORM set_config('request.jwt.claim.sub', v_admin_uid::text, true);
    PERFORM set_config('role', 'authenticated', true);

    SELECT jsonb_agg(jsonb_build_object(
        'delivery_item_id', di.id, 'delivered_qty', di.ordered_qty, 'delivered_free_qty', di.free_quantity,
        'returned_qty', 0, 'returned_free_qty', 0, 'damaged_qty', 0, 'damaged_free_qty', 0
    ) ORDER BY di.id) INTO v_items_879 FROM public.delivery_items di WHERE di.delivery_id = v_del_879;

    -- 1. Preview on live staging A37A512879 returns exact ₹4,914.00
    v_val := public.preview_delivery_valuation(v_del_879, v_items_879);
    PERFORM _sakur_rec(1, 'A37A512879 preview_delivery_valuation full (4914 vs 4980 bug)',
        (v_val->>'official_bill_total')::numeric = 4914.00
        AND (v_val->>'delivered_total')::numeric = 4914.00
        AND (v_val->>'remaining_payable')::numeric = 4914.00,
        'official=' || (v_val->>'official_bill_total') || ', delivered=' || (v_val->>'delivered_total'));

    -- 2. Inflated ₹4,980.00 overpayment on A37A512879 is rejected cleanly by backend
    BEGIN
        PERFORM public.complete_delivery_with_ledger(v_del_879, NULL, v_items_879, 'cash', 4980.00);
    EXCEPTION WHEN OTHERS THEN
        v_caught := true;
        v_err := SQLERRM;
    END;
    PERFORM _sakur_rec(2, 'A37A512879 inflated 4980 overpayment rejected', v_caught, v_err);

    -- 3. Complete full cash ₹4,914.00 on actual staging A37A512879 & preserve net item amounts
    v_res := public.complete_delivery_with_ledger(v_del_879, NULL, v_items_879, 'cash', 4914.00);
    PERFORM _sakur_rec(3, 'A37A512879 full cash 4914 succeeds & preserves net item amounts',
        (v_res->>'delivered_amount')::numeric = 4914.00
        AND (v_res->>'collected_amount')::numeric = 4914.00
        AND ABS((SELECT sum(amount) FROM public.delivery_items WHERE delivery_id = v_del_879) - 4913.62) < 0.02,
        'delivered=' || (v_res->>'delivered_amount') || ', collected=' || (v_res->>'collected_amount'));

    -- 4. Partial delivery (12/24 of 61029554) = ₹4,101.43 on exact clone of A37A512879
    INSERT INTO public.parties (code, name, outstanding_amount, status)
    VALUES ('SAK-SYN-1', 'SAKUR Clone 1', 0, 'active') RETURNING id INTO v_party_c1;
    INSERT INTO public.invoices (invoice_number, picklist_id, party_id, total_amount, net_amount, tax_amount, status)
    VALUES ('SAK-CLONE-1', v_picklist_id, v_party_c1, v_src_inv.total_amount, v_src_inv.net_amount, v_src_inv.tax_amount, 'pending')
    RETURNING id INTO v_inv_c1;
    INSERT INTO public.deliveries (picklist_id, party_id, worker_id, invoice_id, status, delivery_date, total_amount)
    VALUES (v_picklist_id, v_party_c1, v_src_del.worker_id, v_inv_c1, 'pending', v_src_del.delivery_date, v_src_del.total_amount)
    RETURNING id INTO v_del_c1;
    INSERT INTO public.delivery_items (delivery_id, product_id, sku, product_name, ordered_qty, free_quantity, rate, amount, ordered_amount)
    SELECT v_del_c1, product_id, sku, product_name, ordered_qty, free_quantity, rate, amount, ordered_amount
    FROM public.delivery_items WHERE delivery_id = v_del_879;

    SELECT jsonb_agg(jsonb_build_object(
        'delivery_item_id', di.id,
        'delivered_qty', CASE WHEN di.sku = '61029554' THEN 12 ELSE di.ordered_qty END,
        'delivered_free_qty', di.free_quantity,
        'returned_qty', CASE WHEN di.sku = '61029554' THEN di.ordered_qty - 12 ELSE 0 END,
        'returned_free_qty', 0, 'damaged_qty', 0, 'damaged_free_qty', 0
    ) ORDER BY di.id) INTO v_items_c1 FROM public.delivery_items di WHERE di.delivery_id = v_del_c1;

    v_val := public.preview_delivery_valuation(v_del_c1, v_items_c1);
    v_res := public.complete_delivery_with_ledger(v_del_c1, NULL, v_items_c1, 'cash', (v_val->>'delivered_total')::numeric);
    PERFORM _sakur_rec(4, 'A37A512879 clone partial delivery net prorating parity',
        (v_val->>'delivered_total')::numeric = 4101.43
        AND (v_res->>'delivered_amount')::numeric = 4101.43
        AND (v_res->>'collected_amount')::numeric = 4101.43
        AND (v_res->>'status') = 'partial',
        'preview=' || (v_val->>'delivered_total') || ' rpc=' || (v_res->>'delivered_amount'));

    -- 5. Full credit on exact clone of A37A512879
    INSERT INTO public.parties (code, name, outstanding_amount, status)
    VALUES ('SAK-SYN-2', 'SAKUR Clone 2', 0, 'active') RETURNING id INTO v_party_c2;
    INSERT INTO public.invoices (invoice_number, picklist_id, party_id, total_amount, net_amount, tax_amount, status)
    VALUES ('SAK-CLONE-2', v_picklist_id, v_party_c2, v_src_inv.total_amount, v_src_inv.net_amount, v_src_inv.tax_amount, 'pending')
    RETURNING id INTO v_inv_c2;
    INSERT INTO public.deliveries (picklist_id, party_id, worker_id, invoice_id, status, delivery_date, total_amount)
    VALUES (v_picklist_id, v_party_c2, v_src_del.worker_id, v_inv_c2, 'pending', v_src_del.delivery_date, v_src_del.total_amount)
    RETURNING id INTO v_del_c2;
    INSERT INTO public.delivery_items (delivery_id, product_id, sku, product_name, ordered_qty, free_quantity, rate, amount, ordered_amount)
    SELECT v_del_c2, product_id, sku, product_name, ordered_qty, free_quantity, rate, amount, ordered_amount
    FROM public.delivery_items WHERE delivery_id = v_del_879;

    SELECT jsonb_agg(jsonb_build_object(
        'delivery_item_id', di.id, 'delivered_qty', di.ordered_qty, 'delivered_free_qty', di.free_quantity,
        'returned_qty', 0, 'returned_free_qty', 0, 'damaged_qty', 0, 'damaged_free_qty', 0
    ) ORDER BY di.id) INTO v_items_c2 FROM public.delivery_items di WHERE di.delivery_id = v_del_c2;

    v_res := public.complete_delivery_with_ledger(v_del_c2, NULL, v_items_c2, 'credit', 4914.00);
    PERFORM _sakur_rec(5, 'A37A512879 clone full credit',
        (v_res->>'delivered_amount')::numeric = 4914.00
        AND (v_res->>'collected_amount')::numeric = 0
        AND (v_res->>'is_explicit_credit')::boolean = true
        AND public.get_party_outstanding(v_party_c2) = 4914.00,
        'delivered=' || (v_res->>'delivered_amount') || ', collected=' || (v_res->>'collected_amount'));

    -- 6. Split ₹2,000 cash + ₹2,914 credit on exact clone of A37A512879
    INSERT INTO public.parties (code, name, outstanding_amount, status)
    VALUES ('SAK-SYN-3', 'SAKUR Clone 3', 0, 'active') RETURNING id INTO v_party_c3;
    INSERT INTO public.invoices (invoice_number, picklist_id, party_id, total_amount, net_amount, tax_amount, status)
    VALUES ('SAK-CLONE-3', v_picklist_id, v_party_c3, v_src_inv.total_amount, v_src_inv.net_amount, v_src_inv.tax_amount, 'pending')
    RETURNING id INTO v_inv_c3;
    INSERT INTO public.deliveries (picklist_id, party_id, worker_id, invoice_id, status, delivery_date, total_amount)
    VALUES (v_picklist_id, v_party_c3, v_src_del.worker_id, v_inv_c3, 'pending', v_src_del.delivery_date, v_src_del.total_amount)
    RETURNING id INTO v_del_c3;
    INSERT INTO public.delivery_items (delivery_id, product_id, sku, product_name, ordered_qty, free_quantity, rate, amount, ordered_amount)
    SELECT v_del_c3, product_id, sku, product_name, ordered_qty, free_quantity, rate, amount, ordered_amount
    FROM public.delivery_items WHERE delivery_id = v_del_879;

    SELECT jsonb_agg(jsonb_build_object(
        'delivery_item_id', di.id, 'delivered_qty', di.ordered_qty, 'delivered_free_qty', di.free_quantity,
        'returned_qty', 0, 'returned_free_qty', 0, 'damaged_qty', 0, 'damaged_free_qty', 0
    ) ORDER BY di.id) INTO v_items_c3 FROM public.delivery_items di WHERE di.delivery_id = v_del_c3;

    v_res := public.complete_delivery_with_ledger(
        v_del_c3, NULL, v_items_c3, 'split', 0, NULL, NULL, NULL, NULL, NULL,
        jsonb_build_array(
            jsonb_build_object('mode', 'cash', 'amount', 2000),
            jsonb_build_object('mode', 'credit', 'amount', 2914)
        )
    );
    PERFORM _sakur_rec(6, 'A37A512879 clone split cash 2000 + credit 2914',
        (v_res->>'delivered_amount')::numeric = 4914.00
        AND (v_res->>'collected_amount')::numeric = 2000.00
        AND (v_res->>'is_explicit_credit')::boolean = true
        AND public.get_party_outstanding(v_party_c3) = 2914.00,
        'delivered=' || (v_res->>'delivered_amount') || ', collected=' || (v_res->>'collected_amount'));

    -- 7. Free scheme item zero commercial charge (actual staging A37A512859 = ₹3,300.00)
    SELECT jsonb_agg(jsonb_build_object(
        'delivery_item_id', di.id, 'delivered_qty', di.ordered_qty, 'delivered_free_qty', 0,
        'returned_qty', 0, 'returned_free_qty', di.free_quantity, 'damaged_qty', 0, 'damaged_free_qty', 0
    ) ORDER BY di.id) INTO v_items_859 FROM public.delivery_items di WHERE di.delivery_id = v_del_859;

    v_res := public.complete_delivery_with_ledger(v_del_859, NULL, v_items_859, 'cash', 3300.00);
    PERFORM _sakur_rec(7, 'A37A512859 free item zero commercial impact preserves 3300',
        (v_res->>'delivered_amount')::numeric = 3300.00
        AND (v_res->>'collected_amount')::numeric = 3300.00,
        'delivered=' || (v_res->>'delivered_amount') || ', collected=' || (v_res->>'collected_amount'));

    -- 8. Pre-existing partial payment ₹1,000 before completing A37A512879 leaves ₹3,914
    INSERT INTO public.parties (code, name, outstanding_amount, status)
    VALUES ('SAK-SYN-4', 'SAKUR Clone 4', 0, 'active') RETURNING id INTO v_party_c4;
    INSERT INTO public.invoices (invoice_number, picklist_id, party_id, total_amount, net_amount, tax_amount, status)
    VALUES ('SAK-CLONE-4', v_picklist_id, v_party_c4, v_src_inv.total_amount, v_src_inv.net_amount, v_src_inv.tax_amount, 'pending')
    RETURNING id INTO v_inv_c4;
    INSERT INTO public.deliveries (picklist_id, party_id, worker_id, invoice_id, status, delivery_date, total_amount)
    VALUES (v_picklist_id, v_party_c4, v_src_del.worker_id, v_inv_c4, 'pending', v_src_del.delivery_date, v_src_del.total_amount)
    RETURNING id INTO v_del_c4;
    INSERT INTO public.delivery_items (delivery_id, product_id, sku, product_name, ordered_qty, free_quantity, rate, amount, ordered_amount)
    SELECT v_del_c4, product_id, sku, product_name, ordered_qty, free_quantity, rate, amount, ordered_amount
    FROM public.delivery_items WHERE delivery_id = v_del_879;

    SELECT jsonb_agg(jsonb_build_object(
        'delivery_item_id', di.id, 'delivered_qty', di.ordered_qty, 'delivered_free_qty', di.free_quantity,
        'returned_qty', 0, 'returned_free_qty', 0, 'damaged_qty', 0, 'damaged_free_qty', 0
    ) ORDER BY di.id) INTO v_items_c4 FROM public.delivery_items di WHERE di.delivery_id = v_del_c4;

    PERFORM public.record_party_payment_with_ledger(
        p_party_id => v_party_c4,
        p_amount => 1000.00,
        p_payment_mode => 'cash',
        p_delivery_id => v_del_c4,
        p_notes => 'Pre-payment',
        p_idempotency_key => 'sakur-pre-c4',
        p_collection_scope => 'current_delivery'
    );
    v_val := public.preview_delivery_valuation(v_del_c4, v_items_c4);
    v_res := public.complete_delivery_with_ledger(v_del_c4, NULL, v_items_c4, 'cash', 3914.00);
    PERFORM _sakur_rec(8, 'A37A512879 clone pre-payment 1000 + remaining 3914 = 4914',
        (v_val->>'remaining_payable')::numeric = 3914.00
        AND (v_res->>'collected_amount')::numeric = 4914.00,
        'rem=' || (v_val->>'remaining_payable') || ' collected=' || (v_res->>'collected_amount'));
END $$;

SELECT test_num, scenario, status, details
FROM _sakur_test_results
ORDER BY test_num;

ROLLBACK;
