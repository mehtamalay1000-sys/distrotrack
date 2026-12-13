-- ============================================================================
-- Migration 061: Complete Remaining Deliveries — Cash (Atomic Bulk Action)
-- Scope: distrotrack-staging ONLY (do not run on production)
-- ============================================================================
-- Completes all eligible pending/out_for_delivery deliveries in full using
-- complete_delivery_with_ledger and records their exact SAP Net Payable as
-- cash collected, while preserving all exception parties (Cheque, UPI,
-- Credit, Partial, Refused, Split, already completed).
-- ============================================================================

CREATE OR REPLACE FUNCTION public.worker_collect_remaining_cash_with_ledger(
    p_picklist_id uuid,
    p_delivery_ids uuid[] DEFAULT NULL,
    p_confirm_cash_received boolean DEFAULT false,
    p_idempotency_key text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'auth', 'pg_temp'
AS $function$
DECLARE
    v_uid uuid;
    v_is_admin boolean := false;
    v_current_worker uuid;
    v_picklist public.picklists%ROWTYPE;
    v_del record;
    v_has_active_payment boolean;
    v_amt numeric(12, 2);
    v_items jsonb;
    v_comp_res jsonb;
    v_pay_id uuid;
    v_payment_ids uuid[] := ARRAY[]::uuid[];
    v_total_collected numeric(12, 2) := 0;
    v_collected_count int := 0;
    v_requested_count int := 0;
BEGIN
    IF p_picklist_id IS NULL THEN
        RAISE EXCEPTION 'Picklist ID is required.';
    END IF;

    IF p_confirm_cash_received IS NOT TRUE THEN
        RAISE EXCEPTION 'Confirmation that selected goods were delivered and cash was physically received is required.';
    END IF;

    IF auth.role() = 'service_role' THEN
        v_is_admin := true;
    ELSE
        v_uid := auth.uid();
        IF v_uid IS NULL THEN
            RAISE EXCEPTION 'Unauthorized: Authentication required.' USING ERRCODE = '42501';
        END IF;
        v_is_admin := public.is_current_user_admin_or_master();
        IF NOT v_is_admin AND NOT public.is_current_user_worker() THEN
            RAISE EXCEPTION 'Unauthorized' USING ERRCODE = '42501';
        END IF;
        v_current_worker := public.get_current_worker_id();
    END IF;

    -- Lock picklist first to serialize concurrent bulk completions or route submission
    SELECT * INTO v_picklist
    FROM public.picklists
    WHERE id = p_picklist_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Picklist % not found.', p_picklist_id;
    END IF;

    IF NOT v_is_admin AND v_picklist.worker_id IS DISTINCT FROM v_current_worker THEN
        RAISE EXCEPTION 'Unauthorized: Route % is not assigned to you.',
            COALESCE(v_picklist.picklist_number, p_picklist_id::text)
            USING ERRCODE = '42501';
    END IF;

    IF v_picklist.status IN ('completed', 'pending_reconciliation')
       OR COALESCE(v_picklist.financial_reconciliation_status, 'pending') IN ('reconciled', 'closed') THEN
        RAISE EXCEPTION 'Route % is already submitted/completed (%). Bulk cash completion is only allowed on active unsubmitted routes.',
            COALESCE(v_picklist.picklist_number, p_picklist_id::text), v_picklist.status
            USING ERRCODE = '42501';
    END IF;

    IF p_delivery_ids IS NOT NULL THEN
        v_requested_count := COALESCE(array_length(p_delivery_ids, 1), 0);
        IF v_requested_count = 0 THEN
            RAISE EXCEPTION 'Select at least one eligible pending delivery to complete with cash.';
        END IF;
    END IF;

    FOR v_del IN
        SELECT d.*, COALESCE(i.net_amount, d.total_amount, 0) AS sap_net_payable
        FROM public.deliveries d
        LEFT JOIN public.invoices i ON i.id = d.invoice_id
        WHERE d.picklist_id = p_picklist_id
          AND (p_delivery_ids IS NULL OR d.id = ANY(p_delivery_ids))
        ORDER BY d.id
        FOR UPDATE OF d
    LOOP
        v_amt := ROUND(COALESCE(v_del.sap_net_payable, 0), 2);

        SELECT EXISTS (
            SELECT 1
            FROM public.payments pay
            WHERE (pay.delivery_id = v_del.id OR (v_del.invoice_id IS NOT NULL AND pay.invoice_id = v_del.invoice_id))
              AND pay.status NOT IN ('reversed', 'cancelled', 'rejected', 'bounced')
              AND COALESCE(pay.verification_status, 'not_required') <> 'rejected'
        ) INTO v_has_active_payment;

        -- Only pending / out_for_delivery, non-credit, 0-payment deliveries with positive SAP Net Payable
        IF v_del.status NOT IN ('pending', 'out_for_delivery')
           OR v_amt <= 0
           OR COALESCE(v_del.is_explicit_credit, false) = true
           OR COALESCE(v_del.payment_mode, '') = 'credit'
           OR COALESCE(v_del.collected_amount, 0) > 0
           OR v_has_active_payment THEN
            IF p_delivery_ids IS NOT NULL THEN
                RAISE EXCEPTION 'Delivery % is not eligible for bulk cash completion (already completed, credit, UPI/cheque, partial, refused, or has existing payment).', v_del.id;
            END IF;
            CONTINUE;
        END IF;

        SELECT jsonb_agg(jsonb_build_object(
            'delivery_item_id', di.id,
            'delivered_qty', COALESCE(di.ordered_qty, 0),
            'delivered_free_qty', COALESCE(di.free_quantity, 0),
            'returned_qty', 0,
            'returned_free_qty', 0,
            'damaged_qty', 0,
            'damaged_free_qty', 0
        )) INTO v_items
        FROM public.delivery_items di
        WHERE di.delivery_id = v_del.id;

        IF v_items IS NULL OR jsonb_array_length(v_items) = 0 THEN
            IF p_delivery_ids IS NOT NULL THEN
                RAISE EXCEPTION 'Delivery % has no delivery items to complete.', v_del.id;
            END IF;
            CONTINUE;
        END IF;

        v_comp_res := public.complete_delivery_with_ledger(
            p_delivery_id := v_del.id,
            p_worker_id := COALESCE(v_del.worker_id, v_picklist.worker_id),
            p_items := v_items,
            p_payment_mode := 'cash',
            p_payment_amount := v_amt,
            p_notes := 'Bulk cash completion (' || COALESCE(v_picklist.picklist_number, p_picklist_id::text) || ')'
        );

        SELECT pay.id INTO v_pay_id
        FROM public.payments pay
        WHERE pay.delivery_id = v_del.id
          AND pay.payment_mode = 'cash'
          AND pay.status = 'collected'
        ORDER BY pay.created_at DESC
        LIMIT 1;

        IF v_pay_id IS NOT NULL THEN
            v_payment_ids := array_append(v_payment_ids, v_pay_id);
        END IF;

        v_total_collected := v_total_collected + v_amt;
        v_collected_count := v_collected_count + 1;
    END LOOP;

    IF v_collected_count = 0 THEN
        RAISE EXCEPTION 'No eligible pending deliveries remaining for bulk cash completion.';
    END IF;

    IF p_delivery_ids IS NOT NULL AND v_collected_count <> v_requested_count THEN
        RAISE EXCEPTION 'One or more selected deliveries were not found on picklist %.', COALESCE(v_picklist.picklist_number, p_picklist_id::text);
    END IF;

    RETURN jsonb_build_object(
        'success', true,
        'picklist_id', p_picklist_id,
        'collected_count', v_collected_count,
        'total_collected_amount', v_total_collected,
        'payment_ids', to_jsonb(v_payment_ids)
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.worker_collect_remaining_cash_with_ledger(uuid, uuid[], boolean, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.worker_collect_remaining_cash_with_ledger(uuid, uuid[], boolean, text) TO authenticated;
