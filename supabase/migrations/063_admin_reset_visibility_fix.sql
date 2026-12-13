-- ============================================================================
-- Migration 063: Reopen non-reconciled picklist when Admin resets a party delivery
-- Scope: distrotrack-staging ONLY (do not run on production)
-- ============================================================================

CREATE OR REPLACE FUNCTION public.admin_reset_party_delivery(
    p_delivery_id uuid,
    p_reason text,
    p_confirm boolean DEFAULT false
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'auth', 'pg_temp'
AS $function$
DECLARE
    v_actor text;
    v_preview jsonb;
    v_del record;
    v_pay record;
    v_rev_cnt int := 0;
    v_inv_del_cnt int := 0;
    v_sale_offset numeric(12, 2) := 0;
BEGIN
    IF auth.role() = 'service_role' THEN
        v_actor := 'service_role';
    ELSIF auth.uid() IS NULL OR NOT public.is_current_user_admin_or_master() THEN
        RAISE EXCEPTION 'Unauthorized: Only Admin or Master can reset a party delivery.' USING ERRCODE = '42501';
    ELSE
        v_actor := auth.uid()::text;
    END IF;

    IF p_confirm IS NOT TRUE THEN
        RAISE EXCEPTION 'Explicit confirmation (p_confirm = true) is required.';
    END IF;
    IF p_reason IS NULL OR trim(p_reason) = '' THEN
        RAISE EXCEPTION 'Correction reason is required.';
    END IF;

    v_preview := public.admin_get_delivery_reset_preview(p_delivery_id);
    IF COALESCE((v_preview->>'can_reset')::boolean, false) IS NOT TRUE THEN
        RAISE EXCEPTION '%', COALESCE(v_preview->>'block_reason', 'Delivery cannot be reset.');
    END IF;

    SELECT d.*, pl.status AS pl_status
      INTO v_del
    FROM public.deliveries d
    LEFT JOIN public.picklists pl ON pl.id = d.picklist_id
    WHERE d.id = p_delivery_id;

    -- Lock in canonical order: party -> picklist -> invoice -> delivery
    PERFORM 1 FROM public.parties WHERE id = v_del.party_id FOR UPDATE;
    IF v_del.picklist_id IS NOT NULL THEN
        PERFORM 1 FROM public.picklists WHERE id = v_del.picklist_id FOR UPDATE;
    END IF;
    IF v_del.invoice_id IS NOT NULL THEN
        PERFORM 1 FROM public.invoices WHERE id = v_del.invoice_id FOR UPDATE;
    END IF;
    PERFORM 1 FROM public.deliveries WHERE id = p_delivery_id FOR UPDATE;

    -- 1. Reverse/cancel active & pending payments on this delivery
    FOR v_pay IN
        SELECT id
        FROM public.payments
        WHERE delivery_id = p_delivery_id
          AND status NOT IN ('reversed', 'cancelled', 'rejected', 'bounced')
        ORDER BY id
        FOR UPDATE
    LOOP
        PERFORM public._internal_reverse_or_cancel_payment(v_pay.id, 'Reset party delivery: ' || trim(p_reason), v_actor);
        PERFORM public._release_reversed_payment_idempotency(v_pay.id);
        v_rev_cnt := v_rev_cnt + 1;
    END LOOP;

    -- 2. Offset sale debit on ledger
    v_sale_offset := public._offset_delivery_sale_ledger(p_delivery_id, p_reason, v_actor);

    -- 3. Reverse delivery-related inventory movements (returns stock to vehicle)
    DELETE FROM public.inventory_movements
    WHERE delivery_id = p_delivery_id
      AND movement_type IN ('delivery_fulfilled', 'damaged_transit');
    GET DIAGNOSTICS v_inv_del_cnt = ROW_COUNT;

    -- 4. Restore delivery_items & delivery to original pending state (preserving ordered quantities & invoice)
    UPDATE public.delivery_items
    SET delivered_qty = 0,
        delivered_free_qty = 0,
        returned_qty = 0,
        returned_free_qty = 0,
        damaged_qty = 0,
        damaged_free_qty = 0,
        updated_at = now()
    WHERE delivery_id = p_delivery_id;

    UPDATE public.deliveries
    SET status = 'pending',
        delivered_amount = 0,
        collected_amount = 0,
        returned_amount = 0,
        payment_mode = NULL,
        is_explicit_credit = false,
        credit_marked_at = NULL,
        credit_marked_by = NULL,
        delivered_at = NULL,
        updated_at = now()
    WHERE id = p_delivery_id;

    IF v_del.invoice_id IS NOT NULL THEN
        UPDATE public.invoices
        SET status = 'pending',
            updated_at = now()
        WHERE id = v_del.invoice_id;
    END IF;

    -- 5. Reopen picklist if it was completed/pending_reconciliation (non-reconciled) so it appears on the worker's route
    IF v_del.picklist_id IS NOT NULL THEN
        UPDATE public.picklists
        SET status = CASE
                WHEN status IN ('completed', 'pending_reconciliation') THEN
                    CASE WHEN started_at IS NOT NULL THEN 'in_progress' ELSE 'confirmed' END
                ELSE status
            END,
            completed_at = CASE WHEN status IN ('completed', 'pending_reconciliation') THEN NULL ELSE completed_at END,
            financial_reconciliation_status = CASE
                WHEN financial_reconciliation_status = 'discrepancy' AND status IN ('completed', 'pending_reconciliation') THEN 'pending'
                ELSE financial_reconciliation_status
            END,
            updated_at = now()
        WHERE id = v_del.picklist_id;

        PERFORM public._recompute_financial_aggregates(NULL, NULL, v_del.picklist_id);
    END IF;

    PERFORM public.log_system_event(
        v_actor, 'Admin/Master', 'master', 'financial', 'admin_reset_party_delivery', 'warning',
        'Reset party delivery ' || p_delivery_id || ' (payments_reversed=' || v_rev_cnt || ', sale_offset=₹' || v_sale_offset || ', inv_mov_reversed=' || v_inv_del_cnt || '). Reason: ' || trim(p_reason),
        'delivery', p_delivery_id::text
    );

    RETURN jsonb_build_object(
        'success', true,
        'delivery_id', p_delivery_id,
        'payments_reversed', v_rev_cnt,
        'sale_ledger_offset', v_sale_offset,
        'inventory_movements_reversed', v_inv_del_cnt,
        'message', 'Party delivery reset to pending; ordered quantities and SAP invoice preserved.'
    );
END;
$function$;
