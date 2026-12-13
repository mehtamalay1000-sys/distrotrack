-- ============================================================================
-- DistroTrack v2 — Migration 056: Remove non-existent d.route_id reference
-- from prevent_payment_deletion & prevent_financial_ledger_modification
-- ============================================================================

CREATE OR REPLACE FUNCTION public.prevent_payment_deletion()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE
    v_is_admin boolean := (auth.role() = 'service_role' OR public.is_current_user_admin_or_master());
BEGIN
    IF NOT v_is_admin THEN
        RAISE EXCEPTION 'Unauthorized: Direct deletion of payments is prohibited.' USING ERRCODE = '42501';
    END IF;

    -- Case 1: Single unsettled/erroneous payment deletion via admin_delete_payment
    IF current_setting('distrotrack.delete_confirmed', true) = 'true'
       AND COALESCE(trim(current_setting('distrotrack.delete_reason', true)), '') <> ''
       AND NULLIF(current_setting('distrotrack.delete_target_payment_id', true), '') = OLD.id::text THEN
        RETURN OLD;
    END IF;

    -- Case 2: Authorized test/empty route hard deletion via hard_delete_route
    IF current_setting('distrotrack.route_delete_confirmed', true) = 'true'
       AND NULLIF(current_setting('distrotrack.delete_target_route_id', true), '') IS NOT NULL
       AND (
           OLD.route_id::text = current_setting('distrotrack.delete_target_route_id', true)
           OR EXISTS (
               SELECT 1 FROM public.picklists pl
               WHERE pl.id = OLD.picklist_id
                 AND pl.route_id::text = current_setting('distrotrack.delete_target_route_id', true)
           )
           OR EXISTS (
               SELECT 1 FROM public.deliveries d
               JOIN public.picklists pl2 ON pl2.id = d.picklist_id
               WHERE d.id = OLD.delivery_id
                 AND pl2.route_id::text = current_setting('distrotrack.delete_target_route_id', true)
           )
       ) THEN
        RETURN OLD;
    END IF;

    -- Case 3: Authorized pre-golive reset via admin_pre_golive_reset
    IF current_setting('distrotrack.pre_golive_reset_confirmed', true) = 'true'
       AND COALESCE(trim(current_setting('distrotrack.pre_golive_reset_reason', true)), '') <> '' THEN
        RETURN OLD;
    END IF;

    RAISE EXCEPTION 'Direct deletion of payments is prohibited. Use authorized payment reversal or Admin Delete.';
END;
$$;

CREATE OR REPLACE FUNCTION public.prevent_financial_ledger_modification()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE
    v_is_admin boolean := (auth.role() = 'service_role' OR public.is_current_user_admin_or_master());
BEGIN
    IF TG_OP = 'UPDATE' THEN
        RAISE EXCEPTION 'party_financial_ledger is append-only. UPDATE operations are prohibited.';
    END IF;

    IF NOT v_is_admin THEN
        RAISE EXCEPTION 'Unauthorized: Deletion of financial ledger rows is prohibited.' USING ERRCODE = '42501';
    END IF;

    -- Case 1: Single unsettled/erroneous payment cleanup via admin_delete_payment
    IF TG_OP = 'DELETE'
       AND OLD.entry_type = 'payment'
       AND OLD.payment_id IS NOT NULL
       AND current_setting('distrotrack.delete_confirmed', true) = 'true'
       AND COALESCE(trim(current_setting('distrotrack.delete_reason', true)), '') <> ''
       AND NULLIF(current_setting('distrotrack.delete_target_payment_id', true), '') = OLD.payment_id::text THEN
        RETURN OLD;
    END IF;

    -- Case 2: Authorized test/empty route hard deletion via hard_delete_route
    IF TG_OP = 'DELETE'
       AND current_setting('distrotrack.route_delete_confirmed', true) = 'true'
       AND NULLIF(current_setting('distrotrack.delete_target_route_id', true), '') IS NOT NULL
       AND (
           OLD.route_id::text = current_setting('distrotrack.delete_target_route_id', true)
           OR EXISTS (
               SELECT 1 FROM public.picklists pl
               WHERE pl.id = OLD.picklist_id
                 AND pl.route_id::text = current_setting('distrotrack.delete_target_route_id', true)
           )
           OR EXISTS (
               SELECT 1 FROM public.deliveries d
               JOIN public.picklists pl2 ON pl2.id = d.picklist_id
               WHERE d.id = OLD.delivery_id
                 AND pl2.route_id::text = current_setting('distrotrack.delete_target_route_id', true)
           )
       ) THEN
        RETURN OLD;
    END IF;

    -- Case 3: Authorized pre-golive reset via admin_pre_golive_reset
    IF TG_OP = 'DELETE'
       AND current_setting('distrotrack.pre_golive_reset_confirmed', true) = 'true'
       AND COALESCE(trim(current_setting('distrotrack.pre_golive_reset_reason', true)), '') <> '' THEN
        RETURN OLD;
    END IF;

    RAISE EXCEPTION 'party_financial_ledger is append-only. UPDATE and unauthorized DELETE operations are prohibited.';
END;
$$;
