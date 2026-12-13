-- ============================================================================
-- Migration 060: Worker Undo / Edit Payment Before Route Completion
-- Scope: distrotrack-staging ONLY (do not run on production)
-- ============================================================================
-- Allows assigned workers to undo or edit their own eligible payments before
-- the picklist/route is completed or reconciled, reusing existing reversal,
-- ledger, allocation, and overpayment protection logic.
-- ============================================================================

CREATE OR REPLACE FUNCTION public._assert_worker_payment_mutable(
    p_payment_id uuid
)
RETURNS public.payments
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'auth', 'pg_temp'
AS $function$
DECLARE
    v_uid uuid;
    v_worker_id uuid;
    v_payment public.payments%ROWTYPE;
    v_del_picklist_id uuid := NULL;
    v_pl_id uuid;
    v_pl_rec record;
BEGIN
    IF auth.role() = 'service_role' THEN
        NULL;
    ELSE
        v_uid := auth.uid();
        IF v_uid IS NULL THEN
            RAISE EXCEPTION 'Unauthorized: Authentication required.' USING ERRCODE = '42501';
        END IF;
        SELECT COALESCE(worker_id, id) INTO v_worker_id
        FROM public.profiles
        WHERE id = v_uid;
        IF v_worker_id IS NULL THEN
            v_worker_id := v_uid;
        END IF;
    END IF;

    SELECT * INTO v_payment
    FROM public.payments
    WHERE id = p_payment_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Payment % not found.', p_payment_id;
    END IF;

    IF auth.role() <> 'service_role' THEN
        IF NOT public.is_current_user_admin_or_master() THEN
            IF v_payment.worker_id IS DISTINCT FROM v_worker_id
               AND v_payment.received_by_worker_id IS DISTINCT FROM v_worker_id
               AND v_payment.recorded_by_user_id IS DISTINCT FROM v_uid THEN
                RAISE EXCEPTION 'Unauthorized: You can only modify your own recorded payments.'
                    USING ERRCODE = '42501';
            END IF;

            IF v_payment.recorded_by_user_id IS NOT NULL
               AND v_payment.recorded_by_user_id IS DISTINCT FROM v_uid
               AND COALESCE(v_payment.recorded_by_role, 'worker') IN ('owner', 'admin', 'master') THEN
                RAISE EXCEPTION 'Unauthorized: Admin-recorded office collections require Admin intervention.'
                    USING ERRCODE = '42501';
            END IF;
        END IF;
    END IF;

    IF v_payment.status IN ('reversed', 'cancelled', 'rejected', 'bounced') THEN
        RAISE EXCEPTION 'Payment cannot be modified because its status is %.', v_payment.status
            USING ERRCODE = '42501';
    END IF;

    IF v_payment.payment_mode = 'upi' AND COALESCE(v_payment.verification_status, 'not_required') = 'verified' THEN
        RAISE EXCEPTION 'Cannot modify a bank-verified UPI payment. Admin intervention required.'
            USING ERRCODE = '42501';
    END IF;

    IF v_payment.payment_mode = 'cheque' AND v_payment.status = 'cleared' THEN
        RAISE EXCEPTION 'Cannot modify a cleared cheque payment. Admin intervention required.'
            USING ERRCODE = '42501';
    END IF;

    IF v_payment.delivery_id IS NOT NULL THEN
        SELECT picklist_id INTO v_del_picklist_id
        FROM public.deliveries
        WHERE id = v_payment.delivery_id;
    END IF;

    FOR v_pl_id IN
        SELECT DISTINCT u.pl_id
        FROM (
            VALUES (v_payment.picklist_id), (v_payment.collected_picklist_id), (v_del_picklist_id)
        ) AS u(pl_id)
        WHERE u.pl_id IS NOT NULL
    LOOP
        SELECT id, picklist_number, status, financial_reconciliation_status
          INTO v_pl_rec
        FROM public.picklists
        WHERE id = v_pl_id;

        IF FOUND AND (
            v_pl_rec.status IN ('completed', 'pending_reconciliation')
            OR COALESCE(v_pl_rec.financial_reconciliation_status, 'pending') IN ('reconciled', 'closed')
        ) THEN
            RAISE EXCEPTION 'Route % is already submitted/completed (%). Admin intervention required.',
                COALESCE(v_pl_rec.picklist_number, v_pl_id::text), v_pl_rec.status
                USING ERRCODE = '42501';
        END IF;
    END LOOP;

    RETURN v_payment;
END;
$function$;

CREATE OR REPLACE FUNCTION public.worker_undo_payment_with_ledger(
    p_payment_id uuid,
    p_reason text DEFAULT 'Worker undo payment'
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'auth', 'pg_temp'
AS $function$
DECLARE
    v_actor text;
    v_reason text;
BEGIN
    PERFORM public._assert_worker_payment_mutable(p_payment_id);

    v_actor := COALESCE(auth.uid()::text, 'service_role');
    v_reason := COALESCE(NULLIF(trim(p_reason), ''), 'Worker undo payment');

    RETURN public._internal_reverse_or_cancel_payment(p_payment_id, v_reason, v_actor);
END;
$function$;

CREATE OR REPLACE FUNCTION public.worker_edit_payment_with_ledger(
    p_payment_id uuid,
    p_new_amount numeric,
    p_new_payment_mode text,
    p_new_reference_number text DEFAULT NULL,
    p_new_cheque_number text DEFAULT NULL,
    p_new_cheque_date date DEFAULT NULL,
    p_new_cheque_bank text DEFAULT NULL,
    p_new_notes text DEFAULT NULL,
    p_reason text DEFAULT 'Worker edited payment'
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'auth', 'pg_temp'
AS $function$
DECLARE
    v_old public.payments%ROWTYPE;
    v_actor text;
    v_reason text;
    v_undo_res jsonb;
    v_new_res jsonb;
    v_edit_idem text;
BEGIN
    v_old := public._assert_worker_payment_mutable(p_payment_id);

    IF p_new_amount IS NULL OR p_new_amount <= 0 THEN
        RAISE EXCEPTION 'Corrected payment amount must be greater than zero.';
    END IF;
    IF p_new_payment_mode IS NULL OR lower(trim(p_new_payment_mode)) NOT IN ('cash', 'cheque', 'upi') THEN
        RAISE EXCEPTION 'Payment mode must be cash, cheque, or upi. Use Undo to leave balance unpaid.';
    END IF;

    v_actor := COALESCE(auth.uid()::text, 'service_role');
    v_reason := COALESCE(NULLIF(trim(p_reason), ''), 'Worker edited payment');

    v_undo_res := public._internal_reverse_or_cancel_payment(
        p_payment_id,
        'Edited by worker: ' || v_reason,
        v_actor
    );

    v_edit_idem := 'edit:' || p_payment_id::text || ':' || to_char(clock_timestamp(), 'YYYYMMDDHH24MISSUS');

    v_new_res := public.record_party_payment_with_ledger(
        p_party_id := v_old.party_id,
        p_amount := p_new_amount,
        p_payment_mode := lower(trim(p_new_payment_mode)),
        p_worker_id := v_old.worker_id,
        p_invoice_id := v_old.invoice_id,
        p_delivery_id := v_old.delivery_id,
        p_picklist_id := v_old.picklist_id,
        p_route_id := v_old.route_id,
        p_reference_number := NULLIF(trim(COALESCE(p_new_reference_number, '')), ''),
        p_cheque_number := NULLIF(trim(COALESCE(p_new_cheque_number, '')), ''),
        p_cheque_date := p_new_cheque_date,
        p_cheque_bank := NULLIF(trim(COALESCE(p_new_cheque_bank, '')), ''),
        p_notes := NULLIF(trim(COALESCE(p_new_notes, v_old.notes, '')), ''),
        p_payment_date := COALESCE(v_old.payment_date, CURRENT_DATE),
        p_idempotency_key := v_edit_idem,
        p_collection_scope := v_old.collection_scope
    );

    RETURN jsonb_build_object(
        'success', true,
        'action', 'edited',
        'previous_payment_id', p_payment_id,
        'undo_result', v_undo_res,
        'new_payment', v_new_res
    );
END;
$function$;

REVOKE ALL ON FUNCTION public._assert_worker_payment_mutable(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.worker_undo_payment_with_ledger(uuid, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.worker_edit_payment_with_ledger(uuid, numeric, text, text, text, date, text, text, text) TO authenticated;
