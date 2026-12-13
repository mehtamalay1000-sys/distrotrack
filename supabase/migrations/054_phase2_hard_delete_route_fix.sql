-- ============================================================================
-- DistroTrack v2 — Migration 054: Fix public.hard_delete_route deliveries query
-- (deliveries links to routes via picklist_id, not deliveries.route_id)
-- ============================================================================

CREATE OR REPLACE FUNCTION public.hard_delete_route(
    p_route_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE
    v_route record;
    v_picklist_ids uuid[] := '{}';
    v_delivery_ids uuid[] := '{}';
    v_payment_ids uuid[] := '{}';
    v_expense_ids uuid[] := '{}';
    v_exception_ids uuid[] := '{}';
    v_movement_ids uuid[] := '{}';
    v_ledger_ids uuid[] := '{}';

    v_picklists_deleted integer := 0;
    v_picklist_items_deleted integer := 0;
    v_deliveries_deleted integer := 0;
    v_delivery_items_deleted integer := 0;
    v_payments_deleted integer := 0;
    v_expenses_deleted integer := 0;
    v_exceptions_deleted integer := 0;
    v_movements_deleted integer := 0;
    v_ledger_records_deleted integer := 0;
    v_parties_unlinked integer := 0;
    v_caller_id uuid;
    v_caller_role text;
    v_is_test_route boolean := false;
    v_has_financial_or_operational_history boolean := false;
BEGIN
    IF auth.role() <> 'service_role' AND (auth.uid() IS NULL OR NOT public.is_current_user_admin_or_master()) THEN
        RAISE EXCEPTION 'Unauthorized: Only Admin or Master can permanently hard delete routes.'
            USING ERRCODE = '42501';
    END IF;

    SELECT * INTO v_route FROM public.routes WHERE id = p_route_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Route with ID % not found', p_route_id USING ERRCODE = 'P0002';
    END IF;

    SELECT ARRAY_AGG(id) INTO v_picklist_ids FROM public.picklists WHERE route_id = p_route_id;
    IF v_picklist_ids IS NULL THEN v_picklist_ids := '{}'; END IF;

    IF array_length(v_picklist_ids, 1) > 0 THEN
        SELECT ARRAY_AGG(id) INTO v_delivery_ids
        FROM public.deliveries
        WHERE picklist_id = ANY(v_picklist_ids);
    END IF;
    IF v_delivery_ids IS NULL THEN v_delivery_ids := '{}'; END IF;

    SELECT ARRAY_AGG(id) INTO v_payment_ids
    FROM public.payments
    WHERE route_id = p_route_id
       OR (picklist_id IS NOT NULL AND picklist_id = ANY(v_picklist_ids))
       OR (delivery_id IS NOT NULL AND delivery_id = ANY(v_delivery_ids));
    IF v_payment_ids IS NULL THEN v_payment_ids := '{}'; END IF;

    SELECT ARRAY_AGG(id) INTO v_expense_ids
    FROM public.expenses
    WHERE route_id = p_route_id OR (picklist_id IS NOT NULL AND picklist_id = ANY(v_picklist_ids));
    IF v_expense_ids IS NULL THEN v_expense_ids := '{}'; END IF;

    SELECT ARRAY_AGG(id) INTO v_exception_ids
    FROM public.route_stock_exceptions
    WHERE route_id = p_route_id OR (picklist_id IS NOT NULL AND picklist_id = ANY(v_picklist_ids));
    IF v_exception_ids IS NULL THEN v_exception_ids := '{}'; END IF;

    SELECT ARRAY_AGG(id) INTO v_ledger_ids
    FROM public.party_financial_ledger
    WHERE route_id = p_route_id
       OR (picklist_id IS NOT NULL AND picklist_id = ANY(v_picklist_ids))
       OR (delivery_id IS NOT NULL AND delivery_id = ANY(v_delivery_ids));
    IF v_ledger_ids IS NULL THEN v_ledger_ids := '{}'; END IF;

    SELECT ARRAY_AGG(id) INTO v_movement_ids
    FROM public.inventory_movements
    WHERE (route_id = p_route_id OR (picklist_id IS NOT NULL AND picklist_id = ANY(v_picklist_ids)))
      AND movement_type NOT IN ('purchase_inward', 'sap_sales_baseline', 'opening_balance');
    IF v_movement_ids IS NULL THEN v_movement_ids := '{}'; END IF;

    v_is_test_route := (COALESCE(v_route.code, '') ~* '^(TEST|DEMO|VERIF|SAMPLE)')
                    OR (COALESCE(v_route.name, '') ~* '^(TEST|DEMO|VERIF|SAMPLE)');

    v_has_financial_or_operational_history :=
        COALESCE(array_length(v_payment_ids, 1), 0) > 0 OR
        COALESCE(array_length(v_ledger_ids, 1), 0) > 0 OR
        EXISTS (SELECT 1 FROM public.deliveries WHERE id = ANY(v_delivery_ids) AND status IN ('delivered', 'partial')) OR
        EXISTS (SELECT 1 FROM public.picklists WHERE id = ANY(v_picklist_ids) AND status = 'completed');

    IF NOT v_is_test_route AND v_has_financial_or_operational_history THEN
        RAISE EXCEPTION 'LIVE ROUTE HARD DELETE BLOCKED: Route "%" (%) contains live financial or operational history (% payments, % ledger rows). Please ARCHIVE this route instead.',
            v_route.name, v_route.code, COALESCE(array_length(v_payment_ids, 1), 0), COALESCE(array_length(v_ledger_ids, 1), 0)
            USING ERRCODE = '23503';
    END IF;

    -- Scoped trigger bindings (exact route UUID + confirmation)
    PERFORM set_config('distrotrack.allow_route_hard_delete', 'true', true);
    PERFORM set_config('distrotrack.delete_target_route_id', p_route_id::text, true);
    PERFORM set_config('distrotrack.route_delete_confirmed', 'true', true);

    IF array_length(v_exception_ids, 1) > 0 THEN
        DELETE FROM public.route_stock_exceptions WHERE id = ANY(v_exception_ids);
        GET DIAGNOSTICS v_exceptions_deleted = ROW_COUNT;
    END IF;

    IF array_length(v_movement_ids, 1) > 0 THEN
        DELETE FROM public.inventory_movements WHERE id = ANY(v_movement_ids);
        GET DIAGNOSTICS v_movements_deleted = ROW_COUNT;
    END IF;

    IF array_length(v_ledger_ids, 1) > 0 THEN
        DELETE FROM public.party_financial_ledger WHERE id = ANY(v_ledger_ids);
        GET DIAGNOSTICS v_ledger_records_deleted = ROW_COUNT;
    END IF;

    IF array_length(v_payment_ids, 1) > 0 THEN
        DELETE FROM public.invoice_payment_allocations WHERE payment_id = ANY(v_payment_ids);
        DELETE FROM public.payments WHERE id = ANY(v_payment_ids);
        GET DIAGNOSTICS v_payments_deleted = ROW_COUNT;
    END IF;

    IF array_length(v_expense_ids, 1) > 0 THEN
        DELETE FROM public.expenses WHERE id = ANY(v_expense_ids);
        GET DIAGNOSTICS v_expenses_deleted = ROW_COUNT;
    END IF;

    IF array_length(v_delivery_ids, 1) > 0 THEN
        DELETE FROM public.delivery_items WHERE delivery_id = ANY(v_delivery_ids);
        GET DIAGNOSTICS v_delivery_items_deleted = ROW_COUNT;
        DELETE FROM public.deliveries WHERE id = ANY(v_delivery_ids);
        GET DIAGNOSTICS v_deliveries_deleted = ROW_COUNT;
    END IF;

    IF array_length(v_picklist_ids, 1) > 0 THEN
        DELETE FROM public.picklist_load_items WHERE picklist_id = ANY(v_picklist_ids);
        DELETE FROM public.picklist_parties WHERE picklist_id = ANY(v_picklist_ids);
        DELETE FROM public.picklist_items WHERE picklist_id = ANY(v_picklist_ids);
        GET DIAGNOSTICS v_picklist_items_deleted = ROW_COUNT;
        DELETE FROM public.picklists WHERE id = ANY(v_picklist_ids);
        GET DIAGNOSTICS v_picklists_deleted = ROW_COUNT;
    END IF;

    PERFORM set_config('distrotrack.delete_target_route_id', '', true);
    PERFORM set_config('distrotrack.route_delete_confirmed', '', true);
    PERFORM set_config('distrotrack.allow_route_hard_delete', '', true);

    UPDATE public.parties SET route_id = NULL, updated_at = now() WHERE route_id = p_route_id;
    GET DIAGNOSTICS v_parties_unlinked = ROW_COUNT;

    DELETE FROM public.routes WHERE id = p_route_id;

    v_caller_id := auth.uid();
    SELECT role INTO v_caller_role FROM public.profiles WHERE id = v_caller_id;

    PERFORM public.log_system_event(
        COALESCE(v_caller_id::text, 'service_role'),
        'Admin/Master',
        COALESCE(v_caller_role, 'master'),
        'routes',
        'hard_delete_route',
        'success',
        format('Permanently deleted route "%s" (%s). Deleted: %s picklists, %s deliveries, %s payments, %s ledger records.',
            v_route.name, v_route.code, v_picklists_deleted, v_deliveries_deleted, v_payments_deleted, v_ledger_records_deleted),
        'route',
        p_route_id::text
    );

    RETURN jsonb_build_object(
        'success', true,
        'route_id', p_route_id,
        'route_code', v_route.code,
        'route_name', v_route.name,
        'picklists_deleted', v_picklists_deleted,
        'deliveries_deleted', v_deliveries_deleted,
        'delivery_items_deleted', v_delivery_items_deleted,
        'payments_deleted', v_payments_deleted,
        'expenses_deleted', v_expenses_deleted,
        'movements_deleted', v_movements_deleted,
        'exceptions_deleted', v_exceptions_deleted,
        'financial_records_deleted', v_ledger_records_deleted,
        'parties_unlinked', v_parties_unlinked,
        'message', format('Route %s permanently deleted with scoped test child records.', v_route.name)
    );
END;
$$;
