-- ============================================================================
-- Migration 059: Fix Admin Route Deletion Eligibility & Add Delete Picklist Session
-- DistroTrack v2 — Operational Integrity & Session Deletion Controls
-- ============================================================================
-- Root Cause Fixed:
--   1. Previously, frontend routeService.ts blocked hard deletion whenever
--      picklists_count > 0 OR deliveries_count > 0, and backend hard_delete_route
--      left orphaned invoices behind and omitted checks for allocations,
--      expenses, inventory_movements, and route_stock_exceptions.
--   2. An imported SAP session (picklist + invoices + pending/uncompleted
--      deliveries + delivery_items) with ZERO payments, ZERO ledger entries,
--      ZERO allocations, ZERO completed/settled deliveries, ZERO expenses,
--      ZERO inventory movements, ZERO stock exceptions, and un-reconciled status
--      is an eligible unused import session — NOT live financial history.
--
-- Features Added:
--   1. Canonical server-side eligibility & preview logic shared 1:1 between
--      get_route_delete_preview and hard_delete_route (including invoices count
--      and deletion of exclusive unused session invoices so re-import works).
--   2. get_picklist_delete_preview(p_picklist_id uuid)
--   3. delete_picklist_session_admin(p_picklist_id uuid, p_confirm boolean, p_reason text)
--      Removes ONLY the selected unused import session while preserving
--      master routes, assigned workers, party masters, product masters,
--      unrelated balances/inventory, and other picklist sessions.
-- ============================================================================

BEGIN;

-- ── 1. Internal Canonical Picklist Session Assessment Helper ───────────────────
CREATE OR REPLACE FUNCTION public._assess_picklist_session_deletion(
    p_picklist_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
    v_pl record;
    v_route record;
    v_delivery_ids uuid[] := '{}';
    v_invoice_ids uuid[] := '{}';

    v_delivery_count integer := 0;
    v_delivery_item_count integer := 0;
    v_invoice_count integer := 0;
    v_invoice_item_count integer := 0;
    v_load_item_count integer := 0;
    v_picklist_item_count integer := 0;

    v_payment_count integer := 0;
    v_ledger_count integer := 0;
    v_allocation_count integer := 0;
    v_expense_count integer := 0;
    v_movement_count integer := 0;
    v_exception_count integer := 0;
    v_settled_delivery_count integer := 0;
    v_is_reconciled_or_closed boolean := false;

    v_can_delete boolean := false;
    v_block_reasons text[] := '{}';
    v_block_reason text := NULL;
BEGIN
    SELECT * INTO v_pl FROM public.picklists WHERE id = p_picklist_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Picklist session % not found', p_picklist_id USING ERRCODE = 'P0002';
    END IF;

    IF v_pl.route_id IS NOT NULL THEN
        SELECT * INTO v_route FROM public.routes WHERE id = v_pl.route_id;
    END IF;

    SELECT COALESCE(ARRAY_AGG(id), '{}') INTO v_delivery_ids
    FROM public.deliveries
    WHERE picklist_id = p_picklist_id;
    v_delivery_count := COALESCE(array_length(v_delivery_ids, 1), 0);

    -- Exclusive invoices created for / owned by this picklist session
    SELECT COALESCE(ARRAY_AGG(DISTINCT i.id), '{}') INTO v_invoice_ids
    FROM public.invoices i
    WHERE (i.picklist_id = p_picklist_id
           OR (v_delivery_count > 0 AND i.id IN (
               SELECT d.invoice_id FROM public.deliveries d
               WHERE d.id = ANY(v_delivery_ids) AND d.invoice_id IS NOT NULL
           )))
      AND NOT EXISTS (
          SELECT 1 FROM public.deliveries d_other
          WHERE d_other.invoice_id = i.id
            AND d_other.picklist_id IS DISTINCT FROM p_picklist_id
      );
    v_invoice_count := COALESCE(array_length(v_invoice_ids, 1), 0);

    IF v_delivery_count > 0 THEN
        SELECT COUNT(*) INTO v_delivery_item_count
        FROM public.delivery_items WHERE delivery_id = ANY(v_delivery_ids);
    END IF;
    IF v_invoice_count > 0 THEN
        SELECT COUNT(*) INTO v_invoice_item_count
        FROM public.invoice_items WHERE invoice_id = ANY(v_invoice_ids);
    END IF;
    SELECT COUNT(*) INTO v_load_item_count FROM public.picklist_load_items WHERE picklist_id = p_picklist_id;
    SELECT COUNT(*) INTO v_picklist_item_count FROM public.picklist_items WHERE picklist_id = p_picklist_id;

    -- Blocking activity checks
    SELECT COUNT(*) INTO v_payment_count
    FROM public.payments pay
    WHERE pay.picklist_id = p_picklist_id
       OR pay.collected_picklist_id = p_picklist_id
       OR (v_delivery_count > 0 AND pay.delivery_id = ANY(v_delivery_ids))
       OR (v_invoice_count > 0 AND pay.invoice_id = ANY(v_invoice_ids));

    SELECT COUNT(*) INTO v_ledger_count
    FROM public.party_financial_ledger pfl
    WHERE pfl.picklist_id = p_picklist_id
       OR (v_delivery_count > 0 AND pfl.delivery_id = ANY(v_delivery_ids))
       OR (v_invoice_count > 0 AND pfl.invoice_id = ANY(v_invoice_ids));

    SELECT COUNT(*) INTO v_allocation_count
    FROM public.invoice_payment_allocations ipa
    WHERE (v_delivery_count > 0 AND ipa.delivery_id = ANY(v_delivery_ids))
       OR (v_invoice_count > 0 AND ipa.invoice_id = ANY(v_invoice_ids));

    IF v_delivery_count > 0 THEN
        SELECT COUNT(*) INTO v_settled_delivery_count
        FROM public.deliveries d
        WHERE d.id = ANY(v_delivery_ids)
          AND (
              d.status IN ('delivered', 'partial', 'refused', 'failed')
              OR COALESCE(d.delivered_amount, 0) > 0
              OR COALESCE(d.collected_amount, 0) > 0
              OR COALESCE(d.is_explicit_credit, false) = true
          );
    END IF;

    SELECT COUNT(*) INTO v_expense_count FROM public.expenses WHERE picklist_id = p_picklist_id;

    SELECT COUNT(*) INTO v_movement_count
    FROM public.inventory_movements im
    WHERE (im.picklist_id = p_picklist_id OR (v_delivery_count > 0 AND im.delivery_id = ANY(v_delivery_ids)))
      AND im.movement_type NOT IN ('purchase_inward', 'sap_sales_baseline', 'opening_balance');

    SELECT COUNT(*) INTO v_exception_count FROM public.route_stock_exceptions WHERE picklist_id = p_picklist_id;

    v_is_reconciled_or_closed := (
        v_pl.status = 'completed'
        OR COALESCE(v_pl.financial_reconciliation_status, 'pending') IN ('reconciled', 'discrepancy')
        OR v_pl.financial_reconciled_at IS NOT NULL
        OR COALESCE(v_pl.actual_cash_returned, 0) > 0
        OR COALESCE(v_pl.total_collected, 0) > 0
    );

    IF v_payment_count > 0 THEN v_block_reasons := array_append(v_block_reasons, v_payment_count || ' payment record(s)'); END IF;
    IF v_ledger_count > 0 THEN v_block_reasons := array_append(v_block_reasons, v_ledger_count || ' financial ledger row(s)'); END IF;
    IF v_allocation_count > 0 THEN v_block_reasons := array_append(v_block_reasons, v_allocation_count || ' payment allocation(s)'); END IF;
    IF v_settled_delivery_count > 0 THEN v_block_reasons := array_append(v_block_reasons, v_settled_delivery_count || ' completed/settled delivery record(s)'); END IF;
    IF v_expense_count > 0 THEN v_block_reasons := array_append(v_block_reasons, v_expense_count || ' expense record(s)'); END IF;
    IF v_movement_count > 0 THEN v_block_reasons := array_append(v_block_reasons, v_movement_count || ' inventory movement(s)'); END IF;
    IF v_exception_count > 0 THEN v_block_reasons := array_append(v_block_reasons, v_exception_count || ' route stock exception(s)'); END IF;
    IF v_is_reconciled_or_closed THEN v_block_reasons := array_append(v_block_reasons, 'reconciled/completed session status (' || v_pl.status || ')'); END IF;

    v_can_delete := (COALESCE(array_length(v_block_reasons, 1), 0) = 0);
    IF NOT v_can_delete THEN
        v_block_reason := 'Blocked: Session has genuine operational or financial history (' || array_to_string(v_block_reasons, ', ') || ').';
    END IF;

    RETURN jsonb_build_object(
        'picklist_id', p_picklist_id,
        'picklist_number', v_pl.picklist_number,
        'route_id', v_pl.route_id,
        'route_code', COALESCE(v_route.code, ''),
        'route_name', COALESCE(v_route.name, ''),
        'status', v_pl.status,
        'financial_reconciliation_status', v_pl.financial_reconciliation_status,
        'deliveries', v_delivery_count,
        'delivery_items', v_delivery_item_count,
        'invoices', v_invoice_count,
        'invoice_items', v_invoice_item_count,
        'picklist_items', v_picklist_item_count,
        'load_items', v_load_item_count,
        'payments', v_payment_count,
        'financial_records', v_ledger_count,
        'allocations', v_allocation_count,
        'settled_deliveries', v_settled_delivery_count,
        'expenses', v_expense_count,
        'inventory_movements', v_movement_count,
        'exceptions', v_exception_count,
        'can_delete', v_can_delete,
        'block_reason', v_block_reason,
        'delivery_ids', to_jsonb(v_delivery_ids),
        'invoice_ids', to_jsonb(v_invoice_ids)
    );
END;
$function$;

REVOKE ALL ON FUNCTION public._assess_picklist_session_deletion(uuid) FROM PUBLIC, anon, authenticated;

-- ── 2. Internal Canonical Route Deletion Assessment Helper ───────────────────
CREATE OR REPLACE FUNCTION public._assess_route_deletion(
    p_route_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
    v_route record;
    v_worker_name text := NULL;
    v_picklist_ids uuid[] := '{}';
    v_delivery_ids uuid[] := '{}';
    v_invoice_ids uuid[] := '{}';

    v_picklist_count integer := 0;
    v_delivery_count integer := 0;
    v_delivery_item_count integer := 0;
    v_invoice_count integer := 0;
    v_payment_count integer := 0;
    v_expense_count integer := 0;
    v_exception_count integer := 0;
    v_movement_count integer := 0;
    v_ledger_count integer := 0;
    v_allocation_count integer := 0;
    v_settled_delivery_count integer := 0;
    v_reconciled_picklist_count integer := 0;
    v_party_count integer := 0;

    v_can_delete boolean := false;
    v_block_reasons text[] := '{}';
    v_block_reason text := NULL;
BEGIN
    SELECT * INTO v_route FROM public.routes WHERE id = p_route_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Route with ID % not found', p_route_id USING ERRCODE = 'P0002';
    END IF;

    IF v_route.assigned_worker_id IS NOT NULL THEN
        SELECT name INTO v_worker_name FROM public.workers WHERE id = v_route.assigned_worker_id;
    END IF;

    SELECT COALESCE(ARRAY_AGG(id), '{}') INTO v_picklist_ids
    FROM public.picklists WHERE route_id = p_route_id;
    v_picklist_count := COALESCE(array_length(v_picklist_ids, 1), 0);

    IF v_picklist_count > 0 THEN
        SELECT COALESCE(ARRAY_AGG(id), '{}') INTO v_delivery_ids
        FROM public.deliveries WHERE picklist_id = ANY(v_picklist_ids);
    END IF;
    v_delivery_count := COALESCE(array_length(v_delivery_ids, 1), 0);

    IF v_picklist_count > 0 OR v_delivery_count > 0 THEN
        SELECT COALESCE(ARRAY_AGG(DISTINCT i.id), '{}') INTO v_invoice_ids
        FROM public.invoices i
        WHERE (
            (v_picklist_count > 0 AND i.picklist_id = ANY(v_picklist_ids))
            OR (v_delivery_count > 0 AND i.id IN (
                SELECT d.invoice_id FROM public.deliveries d
                WHERE d.id = ANY(v_delivery_ids) AND d.invoice_id IS NOT NULL
            ))
        )
        AND NOT EXISTS (
            SELECT 1 FROM public.deliveries d_other
            WHERE d_other.invoice_id = i.id
              AND NOT (d_other.id = ANY(v_delivery_ids))
        );
    END IF;
    v_invoice_count := COALESCE(array_length(v_invoice_ids, 1), 0);

    IF v_delivery_count > 0 THEN
        SELECT COUNT(*) INTO v_delivery_item_count
        FROM public.delivery_items WHERE delivery_id = ANY(v_delivery_ids);
    END IF;

    SELECT COUNT(*) INTO v_payment_count
    FROM public.payments pay
    WHERE pay.route_id = p_route_id
       OR pay.collected_route_id = p_route_id
       OR (v_picklist_count > 0 AND pay.picklist_id = ANY(v_picklist_ids))
       OR (v_delivery_count > 0 AND pay.delivery_id = ANY(v_delivery_ids))
       OR (v_invoice_count > 0 AND pay.invoice_id = ANY(v_invoice_ids));

    SELECT COUNT(*) INTO v_expense_count
    FROM public.expenses ex
    WHERE ex.route_id = p_route_id
       OR (v_picklist_count > 0 AND ex.picklist_id = ANY(v_picklist_ids));

    SELECT COUNT(*) INTO v_exception_count
    FROM public.route_stock_exceptions rse
    WHERE rse.route_id = p_route_id
       OR (v_picklist_count > 0 AND rse.picklist_id = ANY(v_picklist_ids));

    SELECT COUNT(*) INTO v_ledger_count
    FROM public.party_financial_ledger pfl
    WHERE pfl.route_id = p_route_id
       OR (v_picklist_count > 0 AND pfl.picklist_id = ANY(v_picklist_ids))
       OR (v_delivery_count > 0 AND pfl.delivery_id = ANY(v_delivery_ids))
       OR (v_invoice_count > 0 AND pfl.invoice_id = ANY(v_invoice_ids));

    SELECT COUNT(*) INTO v_allocation_count
    FROM public.invoice_payment_allocations ipa
    WHERE (v_delivery_count > 0 AND ipa.delivery_id = ANY(v_delivery_ids))
       OR (v_invoice_count > 0 AND ipa.invoice_id = ANY(v_invoice_ids));

    SELECT COUNT(*) INTO v_movement_count
    FROM public.inventory_movements im
    WHERE (im.route_id = p_route_id
           OR (v_picklist_count > 0 AND im.picklist_id = ANY(v_picklist_ids))
           OR (v_delivery_count > 0 AND im.delivery_id = ANY(v_delivery_ids)))
      AND im.movement_type NOT IN ('purchase_inward', 'sap_sales_baseline', 'opening_balance');

    IF v_delivery_count > 0 THEN
        SELECT COUNT(*) INTO v_settled_delivery_count
        FROM public.deliveries d
        WHERE d.id = ANY(v_delivery_ids)
          AND (
              d.status IN ('delivered', 'partial', 'refused', 'failed')
              OR COALESCE(d.delivered_amount, 0) > 0
              OR COALESCE(d.collected_amount, 0) > 0
              OR COALESCE(d.is_explicit_credit, false) = true
          );
    END IF;

    IF v_picklist_count > 0 THEN
        SELECT COUNT(*) INTO v_reconciled_picklist_count
        FROM public.picklists p
        WHERE p.id = ANY(v_picklist_ids)
          AND (
              p.status = 'completed'
              OR COALESCE(p.financial_reconciliation_status, 'pending') IN ('reconciled', 'discrepancy')
              OR p.financial_reconciled_at IS NOT NULL
              OR COALESCE(p.actual_cash_returned, 0) > 0
              OR COALESCE(p.total_collected, 0) > 0
          );
    END IF;

    SELECT COUNT(*) INTO v_party_count FROM public.parties WHERE route_id = p_route_id;

    -- Eligibility rules (unused imported picklists / pending deliveries do NOT block)
    IF v_payment_count > 0 THEN v_block_reasons := array_append(v_block_reasons, v_payment_count || ' payment record(s)'); END IF;
    IF v_ledger_count > 0 THEN v_block_reasons := array_append(v_block_reasons, v_ledger_count || ' financial ledger row(s)'); END IF;
    IF v_allocation_count > 0 THEN v_block_reasons := array_append(v_block_reasons, v_allocation_count || ' payment allocation(s)'); END IF;
    IF v_settled_delivery_count > 0 THEN v_block_reasons := array_append(v_block_reasons, v_settled_delivery_count || ' completed/settled delivery(ies)'); END IF;
    IF v_expense_count > 0 THEN v_block_reasons := array_append(v_block_reasons, v_expense_count || ' expense record(s)'); END IF;
    IF v_movement_count > 0 THEN v_block_reasons := array_append(v_block_reasons, v_movement_count || ' inventory movement(s)'); END IF;
    IF v_exception_count > 0 THEN v_block_reasons := array_append(v_block_reasons, v_exception_count || ' route stock exception(s)'); END IF;
    IF v_reconciled_picklist_count > 0 THEN v_block_reasons := array_append(v_block_reasons, v_reconciled_picklist_count || ' completed/reconciled picklist(s)'); END IF;

    v_can_delete := (COALESCE(array_length(v_block_reasons, 1), 0) = 0);
    IF NOT v_can_delete THEN
        v_block_reason := format(
            'LIVE ROUTE HARD DELETE BLOCKED: Route "%s" (%s) contains live financial or operational history (%s). Please ARCHIVE this route instead.',
            v_route.name, v_route.code, array_to_string(v_block_reasons, ', ')
        );
    END IF;

    RETURN jsonb_build_object(
        'route_id', p_route_id,
        'route_code', v_route.code,
        'route_name', v_route.name,
        'assigned_worker_id', v_route.assigned_worker_id,
        'assigned_worker_name', v_worker_name,
        'picklists', v_picklist_count,
        'invoices', v_invoice_count,
        'deliveries', v_delivery_count,
        'delivery_items', v_delivery_item_count,
        'payments', v_payment_count,
        'expenses', v_expense_count,
        'returns', 0,
        'inventory_movements', v_movement_count,
        'exceptions', v_exception_count,
        'financial_records', v_ledger_count,
        'allocations', v_allocation_count,
        'settled_deliveries', v_settled_delivery_count,
        'reconciled_picklists', v_reconciled_picklist_count,
        'parties_unlinked', v_party_count,
        'can_delete', v_can_delete,
        'block_reason', v_block_reason,
        'picklist_ids', to_jsonb(v_picklist_ids),
        'delivery_ids', to_jsonb(v_delivery_ids),
        'invoice_ids', to_jsonb(v_invoice_ids)
    );
END;
$function$;

REVOKE ALL ON FUNCTION public._assess_route_deletion(uuid) FROM PUBLIC, anon, authenticated;

-- ── 3. Public Preview RPCs ───────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.get_route_delete_preview(p_route_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $function$
BEGIN
    IF auth.role() <> 'service_role' THEN
        IF auth.uid() IS NULL OR NOT public.is_current_user_admin_or_master() THEN
            RAISE EXCEPTION 'Unauthorized: Only Admin or Master may preview route deletion.' USING ERRCODE = '42501';
        END IF;
    END IF;

    RETURN public._assess_route_deletion(p_route_id) - 'picklist_ids' - 'delivery_ids' - 'invoice_ids';
END;
$function$;

REVOKE ALL ON FUNCTION public.get_route_delete_preview(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_route_delete_preview(uuid) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.get_picklist_delete_preview(p_picklist_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $function$
BEGIN
    IF auth.role() <> 'service_role' THEN
        IF auth.uid() IS NULL OR NOT public.is_current_user_admin_or_master() THEN
            RAISE EXCEPTION 'Unauthorized: Only Admin or Master may preview picklist deletion.' USING ERRCODE = '42501';
        END IF;
    END IF;

    RETURN public._assess_picklist_session_deletion(p_picklist_id) - 'delivery_ids' - 'invoice_ids';
END;
$function$;

REVOKE ALL ON FUNCTION public.get_picklist_delete_preview(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_picklist_delete_preview(uuid) TO authenticated, service_role;

-- ── 4. Updated Route Deletion Trigger (preserves strict guard, respects eligibility) ──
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

    SELECT COUNT(*) INTO v_count FROM public.picklists WHERE route_id = OLD.id;
    IF v_count > 0 THEN v_history_count := v_history_count + v_count; END IF;

    SELECT COUNT(*) INTO v_count
    FROM public.deliveries d
    WHERE d.picklist_id IS NOT NULL
      AND d.picklist_id IN (SELECT id FROM public.picklists WHERE route_id = OLD.id);
    IF v_count > 0 THEN v_history_count := v_history_count + v_count; END IF;

    SELECT COUNT(*) INTO v_count
    FROM public.inventory_movements im
    WHERE im.route_id = OLD.id
       OR (im.picklist_id IS NOT NULL AND im.picklist_id IN (SELECT id FROM public.picklists WHERE route_id = OLD.id));
    IF v_count > 0 THEN v_history_count := v_history_count + v_count; END IF;

    SELECT COUNT(*) INTO v_count FROM public.payments WHERE route_id = OLD.id;
    IF v_count > 0 THEN v_history_count := v_history_count + v_count; END IF;

    SELECT COUNT(*) INTO v_count FROM public.expenses WHERE route_id = OLD.id;
    IF v_count > 0 THEN v_history_count := v_history_count + v_count; END IF;

    SELECT COUNT(*) INTO v_count FROM public.route_stock_exceptions WHERE route_id = OLD.id;
    IF v_count > 0 THEN v_history_count := v_history_count + v_count; END IF;

    SELECT COUNT(*) INTO v_count FROM public.party_financial_ledger WHERE route_id = OLD.id;
    IF v_count > 0 THEN v_history_count := v_history_count + v_count; END IF;

    IF v_history_count > 0 THEN
        RAISE EXCEPTION 'This route contains operational history and cannot be permanently deleted without explicit route hard-delete authorization. Use hard_delete_route.'
            USING ERRCODE = '23503';
    END IF;

    RETURN OLD;
END;
$function$;

-- ── 5. Updated hard_delete_route RPC (preserves 1-arg compatibility + adds optional confirm/reason) ──
DROP FUNCTION IF EXISTS public.hard_delete_route(uuid);

CREATE OR REPLACE FUNCTION public.hard_delete_route(
    p_route_id uuid,
    p_confirm text DEFAULT 'DELETE ROUTE',
    p_reason text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $function$
DECLARE
    v_route record;
    v_assessment jsonb;
    v_picklist_ids uuid[] := '{}';
    v_delivery_ids uuid[] := '{}';
    v_invoice_ids uuid[] := '{}';

    v_picklists_deleted integer := 0;
    v_picklist_items_deleted integer := 0;
    v_invoices_deleted integer := 0;
    v_deliveries_deleted integer := 0;
    v_delivery_items_deleted integer := 0;
    v_parties_unlinked integer := 0;
    v_caller_id uuid;
    v_caller_role text;
BEGIN
    IF auth.role() <> 'service_role' AND (auth.uid() IS NULL OR NOT public.is_current_user_admin_or_master()) THEN
        RAISE EXCEPTION 'Unauthorized: Only Admin or Master can permanently hard delete routes.'
            USING ERRCODE = '42501';
    END IF;

    IF upper(trim(COALESCE(p_confirm, ''))) <> 'DELETE ROUTE' THEN
        RAISE EXCEPTION 'Confirmation text DELETE ROUTE is required.' USING ERRCODE = 'P0001';
    END IF;

    -- Lock target route and its picklist sessions in canonical order
    SELECT * INTO v_route FROM public.routes WHERE id = p_route_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Route with ID % not found', p_route_id USING ERRCODE = 'P0002';
    END IF;

    PERFORM 1 FROM public.picklists WHERE route_id = p_route_id ORDER BY id FOR UPDATE;

    v_assessment := public._assess_route_deletion(p_route_id);

    IF NOT COALESCE((v_assessment->>'can_delete')::boolean, false) THEN
        RAISE EXCEPTION '%', COALESCE(
            v_assessment->>'block_reason',
            format('LIVE ROUTE HARD DELETE BLOCKED: Route "%s" (%s) contains live financial or operational history.', v_route.name, v_route.code)
        ) USING ERRCODE = '23503';
    END IF;

    SELECT COALESCE(ARRAY_AGG(x::uuid), '{}') INTO v_picklist_ids
    FROM jsonb_array_elements_text(v_assessment->'picklist_ids') AS x;
    SELECT COALESCE(ARRAY_AGG(x::uuid), '{}') INTO v_delivery_ids
    FROM jsonb_array_elements_text(v_assessment->'delivery_ids') AS x;
    SELECT COALESCE(ARRAY_AGG(x::uuid), '{}') INTO v_invoice_ids
    FROM jsonb_array_elements_text(v_assessment->'invoice_ids') AS x;

    -- Scoped trigger bindings (exact route UUID + confirmation)
    PERFORM set_config('distrotrack.allow_route_hard_delete', 'true', true);
    PERFORM set_config('distrotrack.delete_target_route_id', p_route_id::text, true);
    PERFORM set_config('distrotrack.route_delete_confirmed', 'true', true);

    IF array_length(v_delivery_ids, 1) > 0 THEN
        DELETE FROM public.delivery_items WHERE delivery_id = ANY(v_delivery_ids);
        GET DIAGNOSTICS v_delivery_items_deleted = ROW_COUNT;
        DELETE FROM public.deliveries WHERE id = ANY(v_delivery_ids);
        GET DIAGNOSTICS v_deliveries_deleted = ROW_COUNT;
    END IF;

    IF array_length(v_invoice_ids, 1) > 0 THEN
        DELETE FROM public.invoice_items WHERE invoice_id = ANY(v_invoice_ids);
        DELETE FROM public.invoices WHERE id = ANY(v_invoice_ids);
        GET DIAGNOSTICS v_invoices_deleted = ROW_COUNT;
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

    -- Preserve all party masters (unlink route_id cleanly)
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
        format('Deleted unused route "%s" (%s). Removed %s picklists, %s invoices, %s deliveries, %s delivery items. Parties unlinked: %s. Reason: %s',
            v_route.name, v_route.code, v_picklists_deleted, v_invoices_deleted, v_deliveries_deleted, v_delivery_items_deleted,
            v_parties_unlinked, COALESCE(NULLIF(trim(p_reason), ''), 'Unused route / import cleanup')),
        'route',
        p_route_id::text
    );

    RETURN jsonb_build_object(
        'success', true,
        'route_id', p_route_id,
        'route_code', v_route.code,
        'route_name', v_route.name,
        'picklists_deleted', v_picklists_deleted,
        'invoices_deleted', v_invoices_deleted,
        'deliveries_deleted', v_deliveries_deleted,
        'delivery_items_deleted', v_delivery_items_deleted,
        'payments_deleted', 0,
        'expenses_deleted', 0,
        'movements_deleted', 0,
        'exceptions_deleted', 0,
        'financial_records_deleted', 0,
        'parties_unlinked', v_parties_unlinked,
        'message', format('Route %s and its unused import records were permanently deleted. Master parties, workers, and products were preserved.', v_route.name)
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.hard_delete_route(uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.hard_delete_route(uuid, text, text) TO authenticated, service_role;

-- ── 6. Admin-Only Delete Picklist Session RPC ─────────────────────────────────
CREATE OR REPLACE FUNCTION public.delete_picklist_session_admin(
    p_picklist_id uuid,
    p_confirm boolean DEFAULT false,
    p_reason text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $function$
DECLARE
    v_pl record;
    v_assessment jsonb;
    v_delivery_ids uuid[] := '{}';
    v_invoice_ids uuid[] := '{}';
    v_deliveries_deleted integer := 0;
    v_delivery_items_deleted integer := 0;
    v_invoices_deleted integer := 0;
    v_invoice_items_deleted integer := 0;
    v_picklist_items_deleted integer := 0;
    v_load_items_deleted integer := 0;
    v_caller_id uuid;
    v_caller_role text;
BEGIN
    IF auth.role() <> 'service_role' AND (auth.uid() IS NULL OR NOT public.is_current_user_admin_or_master()) THEN
        RAISE EXCEPTION 'Unauthorized: Only Admin or Master can delete picklist sessions.'
            USING ERRCODE = '42501';
    END IF;

    IF NOT COALESCE(p_confirm, false) THEN
        RAISE EXCEPTION 'Explicit confirmation is required to delete a picklist session.' USING ERRCODE = 'P0001';
    END IF;

    IF length(trim(COALESCE(p_reason, ''))) < 3 THEN
        RAISE EXCEPTION 'A deletion/correction reason (at least 3 characters) is required.' USING ERRCODE = 'P0001';
    END IF;

    SELECT * INTO v_pl FROM public.picklists WHERE id = p_picklist_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Picklist session % not found', p_picklist_id USING ERRCODE = 'P0002';
    END IF;

    v_assessment := public._assess_picklist_session_deletion(p_picklist_id);

    IF NOT COALESCE((v_assessment->>'can_delete')::boolean, false) THEN
        RAISE EXCEPTION '%', COALESCE(
            v_assessment->>'block_reason',
            format('Cannot delete picklist %s: genuine operational or financial history exists.', v_pl.picklist_number)
        ) USING ERRCODE = '23503';
    END IF;

    SELECT COALESCE(ARRAY_AGG(x::uuid), '{}') INTO v_delivery_ids
    FROM jsonb_array_elements_text(v_assessment->'delivery_ids') AS x;
    SELECT COALESCE(ARRAY_AGG(x::uuid), '{}') INTO v_invoice_ids
    FROM jsonb_array_elements_text(v_assessment->'invoice_ids') AS x;

    IF array_length(v_delivery_ids, 1) > 0 THEN
        DELETE FROM public.delivery_items WHERE delivery_id = ANY(v_delivery_ids);
        GET DIAGNOSTICS v_delivery_items_deleted = ROW_COUNT;
        DELETE FROM public.deliveries WHERE id = ANY(v_delivery_ids);
        GET DIAGNOSTICS v_deliveries_deleted = ROW_COUNT;
    END IF;

    IF array_length(v_invoice_ids, 1) > 0 THEN
        DELETE FROM public.invoice_items WHERE invoice_id = ANY(v_invoice_ids);
        GET DIAGNOSTICS v_invoice_items_deleted = ROW_COUNT;
        DELETE FROM public.invoices WHERE id = ANY(v_invoice_ids);
        GET DIAGNOSTICS v_invoices_deleted = ROW_COUNT;
    END IF;

    DELETE FROM public.picklist_load_items WHERE picklist_id = p_picklist_id;
    GET DIAGNOSTICS v_load_items_deleted = ROW_COUNT;
    DELETE FROM public.picklist_parties WHERE picklist_id = p_picklist_id;
    DELETE FROM public.picklist_items WHERE picklist_id = p_picklist_id;
    GET DIAGNOSTICS v_picklist_items_deleted = ROW_COUNT;
    DELETE FROM public.picklists WHERE id = p_picklist_id;

    v_caller_id := auth.uid();
    SELECT role INTO v_caller_role FROM public.profiles WHERE id = v_caller_id;

    PERFORM public.log_system_event(
        COALESCE(v_caller_id::text, 'service_role'),
        'Admin/Master',
        COALESCE(v_caller_role, 'master'),
        'picklists',
        'delete_picklist_session_admin',
        'success',
        format('Deleted unused picklist session #%s (%s). Removed: %s invoices, %s invoice items, %s deliveries, %s delivery items, %s load items. Reason: %s',
            v_pl.picklist_number, p_picklist_id, v_invoices_deleted, v_invoice_items_deleted,
            v_deliveries_deleted, v_delivery_items_deleted, v_load_items_deleted, trim(p_reason)),
        'picklist',
        p_picklist_id::text
    );

    RETURN jsonb_build_object(
        'success', true,
        'picklist_id', p_picklist_id,
        'picklist_number', v_pl.picklist_number,
        'route_id', v_pl.route_id,
        'invoices_deleted', v_invoices_deleted,
        'invoice_items_deleted', v_invoice_items_deleted,
        'deliveries_deleted', v_deliveries_deleted,
        'delivery_items_deleted', v_delivery_items_deleted,
        'picklist_items_deleted', v_picklist_items_deleted,
        'load_items_deleted', v_load_items_deleted,
        'message', format('Picklist session #%s deleted cleanly. Route, worker, party masters, and product masters were preserved.', v_pl.picklist_number)
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.delete_picklist_session_admin(uuid, boolean, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.delete_picklist_session_admin(uuid, boolean, text) TO authenticated, service_role;

COMMIT;
