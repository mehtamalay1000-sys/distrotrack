-- ============================================================================
-- DistroTrack v2 — Migration 055: Fix check_route_deletion_allowed trigger &
-- get_route_delete_preview RPC (remove non-existent deliveries.route_id &
-- enforce Admin/Master auth + scoped route GUC check)
-- ============================================================================

CREATE OR REPLACE FUNCTION public.check_route_deletion_allowed()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $function$
DECLARE
    v_history_count bigint := 0;
    v_count bigint := 0;
BEGIN
    IF (auth.role() = 'service_role' OR public.is_current_user_admin_or_master())
       AND current_setting('distrotrack.allow_route_hard_delete', true) = 'true'
       AND current_setting('distrotrack.route_delete_confirmed', true) = 'true'
       AND current_setting('distrotrack.delete_target_route_id', true) = OLD.id::text THEN
        RETURN OLD;
    END IF;

    -- 1. Check picklists
    SELECT COUNT(*) INTO v_count FROM public.picklists WHERE route_id = OLD.id;
    IF v_count > 0 THEN v_history_count := v_history_count + v_count; END IF;

    -- 2. Check deliveries (linked via picklist_id -> picklists.route_id)
    SELECT COUNT(*) INTO v_count
    FROM public.deliveries d
    WHERE d.picklist_id IS NOT NULL
      AND d.picklist_id IN (SELECT id FROM public.picklists WHERE route_id = OLD.id);
    IF v_count > 0 THEN v_history_count := v_history_count + v_count; END IF;

    -- 3. Check inventory movements (route-owned only)
    SELECT COUNT(*) INTO v_count
    FROM public.inventory_movements im
    WHERE im.route_id = OLD.id
       OR (im.picklist_id IS NOT NULL AND im.picklist_id IN (SELECT id FROM public.picklists WHERE route_id = OLD.id));
    IF v_count > 0 THEN v_history_count := v_history_count + v_count; END IF;

    -- 4. Check payments linked to this route
    SELECT COUNT(*) INTO v_count FROM public.payments WHERE route_id = OLD.id;
    IF v_count > 0 THEN v_history_count := v_history_count + v_count; END IF;

    -- 5. Check expenses linked to this route
    SELECT COUNT(*) INTO v_count FROM public.expenses WHERE route_id = OLD.id;
    IF v_count > 0 THEN v_history_count := v_history_count + v_count; END IF;

    -- 6. Check route_stock_exceptions linked to this route
    SELECT COUNT(*) INTO v_count FROM public.route_stock_exceptions WHERE route_id = OLD.id;
    IF v_count > 0 THEN v_history_count := v_history_count + v_count; END IF;

    -- 7. Check party_financial_ledger linked to this route
    SELECT COUNT(*) INTO v_count FROM public.party_financial_ledger WHERE route_id = OLD.id;
    IF v_count > 0 THEN v_history_count := v_history_count + v_count; END IF;

    IF v_history_count > 0 THEN
        RAISE EXCEPTION 'This route contains operational history and cannot be permanently deleted without explicit route hard-delete authorization. Use hard_delete_route.'
            USING ERRCODE = '23503';
    END IF;

    RETURN OLD;
END;
$function$;


CREATE OR REPLACE FUNCTION public.get_route_delete_preview(p_route_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $function$
DECLARE
    v_route record;
    v_picklist_ids uuid[] := '{}';
    v_delivery_ids uuid[] := '{}';
    v_payment_count integer := 0;
    v_expense_count integer := 0;
    v_exception_count integer := 0;
    v_movement_count integer := 0;
    v_ledger_count integer := 0;
    v_delivery_count integer := 0;
    v_delivery_item_count integer := 0;
    v_picklist_count integer := 0;
    v_party_count integer := 0;
BEGIN
    IF auth.role() <> 'service_role' THEN
        IF auth.uid() IS NULL OR NOT public.is_current_user_admin_or_master() THEN
            RAISE EXCEPTION 'Unauthorized: Only Admin or Master may preview route deletion.' USING ERRCODE = '42501';
        END IF;
    END IF;

    SELECT * INTO v_route FROM public.routes WHERE id = p_route_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Route with ID % not found', p_route_id
            USING ERRCODE = 'P0002';
    END IF;

    SELECT ARRAY_AGG(id) INTO v_picklist_ids FROM public.picklists WHERE route_id = p_route_id;
    IF v_picklist_ids IS NULL THEN v_picklist_ids := '{}'; END IF;
    v_picklist_count := COALESCE(ARRAY_LENGTH(v_picklist_ids, 1), 0);

    IF v_picklist_count > 0 THEN
        SELECT ARRAY_AGG(id) INTO v_delivery_ids
        FROM public.deliveries
        WHERE picklist_id = ANY(v_picklist_ids);
    END IF;
    IF v_delivery_ids IS NULL THEN v_delivery_ids := '{}'; END IF;
    v_delivery_count := COALESCE(ARRAY_LENGTH(v_delivery_ids, 1), 0);

    IF v_delivery_count > 0 THEN
        SELECT COUNT(*) INTO v_delivery_item_count FROM public.delivery_items WHERE delivery_id = ANY(v_delivery_ids);
    END IF;

    SELECT COUNT(*) INTO v_payment_count
    FROM public.payments
    WHERE route_id = p_route_id
       OR (picklist_id IS NOT NULL AND picklist_id = ANY(v_picklist_ids))
       OR (delivery_id IS NOT NULL AND delivery_id = ANY(v_delivery_ids));

    SELECT COUNT(*) INTO v_expense_count
    FROM public.expenses
    WHERE route_id = p_route_id
       OR (picklist_id IS NOT NULL AND picklist_id = ANY(v_picklist_ids));

    SELECT COUNT(*) INTO v_exception_count
    FROM public.route_stock_exceptions
    WHERE route_id = p_route_id
       OR (picklist_id IS NOT NULL AND picklist_id = ANY(v_picklist_ids));

    SELECT COUNT(*) INTO v_ledger_count
    FROM public.party_financial_ledger
    WHERE route_id = p_route_id
       OR (picklist_id IS NOT NULL AND picklist_id = ANY(v_picklist_ids))
       OR (delivery_id IS NOT NULL AND delivery_id = ANY(v_delivery_ids));

    SELECT COUNT(*) INTO v_movement_count
    FROM public.inventory_movements
    WHERE (route_id = p_route_id OR (picklist_id IS NOT NULL AND picklist_id = ANY(v_picklist_ids)))
      AND movement_type NOT IN ('purchase_inward', 'sap_sales_baseline', 'opening_balance');

    SELECT COUNT(*) INTO v_party_count FROM public.parties WHERE route_id = p_route_id;

    RETURN jsonb_build_object(
        'route_id', p_route_id,
        'route_code', v_route.code,
        'route_name', v_route.name,
        'assigned_worker_id', v_route.assigned_worker_id,
        'picklists', v_picklist_count,
        'deliveries', v_delivery_count,
        'delivery_items', v_delivery_item_count,
        'payments', v_payment_count,
        'expenses', v_expense_count,
        'returns', 0,
        'inventory_movements', v_movement_count,
        'exceptions', v_exception_count,
        'financial_records', v_ledger_count,
        'parties_unlinked', v_party_count
    );
END;
$function$;

REVOKE EXECUTE ON FUNCTION public.get_route_delete_preview(uuid) FROM anon, PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_route_delete_preview(uuid) TO authenticated, service_role;
