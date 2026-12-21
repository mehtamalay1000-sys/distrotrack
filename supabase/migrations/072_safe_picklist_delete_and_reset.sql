-- ============================================================================
-- Migration 072: Permanent Safe Picklist Delete & Reset
-- ============================================================================
-- Compatible with both Production (069) and Staging (071).
-- Does not modify Master Dashboard V2 tables or migrations.
--
-- Security & Integrity Guarantees:
--   1. Explicit server-side PIN verification required before issuing any
--      privileged_action_tokens row (normal JWT refresh NEVER qualifies).
--   2. Failed PIN attempt counters persist (returns {ok:false} without rollback).
--   3. Single-use token bound to (auth.uid(), 'safe_picklist_delete', picklist_id).
--   4. Preview staleness guard: rejects execution if mode or active payment
--      total changed after preview.
--   5. Preserves expenses, immutable ledger, and unrelated sessions.
-- ============================================================================

BEGIN;

-- ── 1. Server-Side Single-Use Privileged Action Tokens ───────────────────────
CREATE TABLE IF NOT EXISTS public.privileged_action_tokens (
    id                 uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id            uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
    action             text NOT NULL,
    target_id          uuid NOT NULL,
    token_hash         text NOT NULL UNIQUE,
    source_auth_log_id uuid,
    expires_at         timestamptz NOT NULL,
    used_at            timestamptz,
    created_at         timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_priv_action_tokens_lookup
    ON public.privileged_action_tokens (user_id, action, target_id, expires_at);

CREATE UNIQUE INDEX IF NOT EXISTS uq_priv_action_tokens_auth_log
    ON public.privileged_action_tokens (source_auth_log_id)
    WHERE source_auth_log_id IS NOT NULL;

ALTER TABLE public.privileged_action_tokens ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON public.privileged_action_tokens FROM anon, authenticated, PUBLIC;
GRANT ALL ON public.privileged_action_tokens TO service_role;

DROP POLICY IF EXISTS "privileged_action_tokens_deny_all" ON public.privileged_action_tokens;
CREATE POLICY "privileged_action_tokens_deny_all"
    ON public.privileged_action_tokens FOR ALL
    TO anon, authenticated
    USING (false)
    WITH CHECK (false);

-- ── 2. Issue Single-Use Re-Authentication Token ──────────────────────────────
-- Returns jsonb {ok, token, error} so failed PIN attempts commit/persist in
-- pin_attempt_logs instead of rolling back on RAISE EXCEPTION.
-- Never accepts ordinary session refresh (TOKEN_REFRESHED) as re-auth:
--   a) 069 path: verifies p_pin directly against auth.users.encrypted_password.
--   b) 071 path: requires a fresh, unconsumed server-authoritative pin-login
--      event in master_audit_log (created within 30s by pin-login Edge Function).
CREATE OR REPLACE FUNCTION public.issue_safe_delete_reauth_token(
    p_picklist_id uuid,
    p_pin         text DEFAULT NULL,
    p_via_gateway boolean DEFAULT false
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth, extensions, pg_temp
AS $function$
DECLARE
    v_uid         uuid := auth.uid();
    v_role        text;
    v_actor_id    uuid;
    v_rate_id     text;
    v_actor_type  text;
    v_enc_pw      text;
    v_pl_num      text;
    v_auth_log_id uuid;
    v_raw_token   text;
    v_hash        text;
BEGIN
    IF v_uid IS NULL OR NOT public.is_current_user_admin_or_master() THEN
        RAISE EXCEPTION 'Unauthorized: Only Admin or Master may authorize picklist delete/reset.'
            USING ERRCODE = '42501';
    END IF;

    SELECT picklist_number INTO v_pl_num
    FROM public.picklists
    WHERE id = p_picklist_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Picklist session % not found.', p_picklist_id USING ERRCODE = 'P0002';
    END IF;

    IF v_pl_num ~ '__ARCH_[0-9]{14}$' THEN
        RAISE EXCEPTION 'Picklist session % is already archived.', v_pl_num USING ERRCODE = 'P0001';
    END IF;

    SELECT role, COALESCE(pin_user_id, id)
    INTO v_role, v_actor_id
    FROM public.profiles
    WHERE id = v_uid;

    v_actor_type := CASE WHEN v_role = 'master' THEN 'master' ELSE 'admin' END;
    v_rate_id := CASE WHEN v_role = 'master' THEN 'master' ELSE 'admin:' || v_actor_id::text END;

    IF COALESCE(p_via_gateway, false) IS TRUE THEN
        -- 071 Edge Function path: require unconsumed server-authoritative pin-login audit row within 15s
        SELECT l.id INTO v_auth_log_id
        FROM public.master_audit_log l
        WHERE l.system_authoritative = true
          AND l.module = 'auth'
          AND l.action = 'login'
          AND l.status = 'success'
          AND l.entity_type = 'profiles'
          AND l.entity_id = v_uid::text
          AND l.detail LIKE '%via rate-limited gateway%'
          AND l.occurred_at >= (now() - interval '15 seconds')
          AND NOT EXISTS (
              SELECT 1 FROM public.privileged_action_tokens t
              WHERE t.source_auth_log_id = l.id
          )
        ORDER BY l.occurred_at DESC
        LIMIT 1;

        IF v_auth_log_id IS NULL THEN
            RETURN jsonb_build_object(
                'ok', false,
                'error', 'Recent PIN verification via gateway is required (session refresh cannot be used).'
            );
        END IF;
    ELSE
        -- Direct DB PIN verification: verify against master_config (for Master) or auth.users.encrypted_password
        IF NULLIF(trim(COALESCE(p_pin, '')), '') IS NULL THEN
            RETURN jsonb_build_object('ok', false, 'error', 'Admin/Master PIN is required.');
        END IF;

        PERFORM public.check_pin_rate_limit(v_rate_id, 5, interval '15 minutes');

        IF v_role = 'master' THEN
            SELECT master_pin INTO v_enc_pw
            FROM public.master_config
            WHERE id = 1
            LIMIT 1;
        ELSE
            SELECT encrypted_password INTO v_enc_pw
            FROM auth.users
            WHERE id = v_uid;
        END IF;

        IF v_enc_pw IS NULL OR extensions.crypt(trim(p_pin), v_enc_pw) <> v_enc_pw THEN
            PERFORM public.record_pin_attempt(v_rate_id, v_actor_type, false);
            RETURN jsonb_build_object('ok', false, 'error', 'Incorrect Admin/Master PIN.');
        END IF;

        PERFORM public.record_pin_attempt(v_rate_id, v_actor_type, true);
    END IF;

    v_raw_token := encode(extensions.gen_random_bytes(24), 'hex');
    v_hash := encode(extensions.digest(v_raw_token, 'sha256'), 'hex');

    INSERT INTO public.privileged_action_tokens (
        user_id, action, target_id, token_hash, source_auth_log_id, expires_at
    ) VALUES (
        v_uid, 'safe_picklist_delete', p_picklist_id, v_hash, v_auth_log_id, now() + interval '3 minutes'
    );

    RETURN jsonb_build_object('ok', true, 'token', v_raw_token);
END;
$function$;

REVOKE ALL ON FUNCTION public.issue_safe_delete_reauth_token(uuid, text, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.issue_safe_delete_reauth_token(uuid, text, boolean) TO authenticated, service_role;

-- ── 3. Safe Picklist Delete / Reset Preview ──────────────────────────────────
CREATE OR REPLACE FUNCTION public.admin_safe_picklist_delete_preview(
    p_picklist_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $function$
DECLARE
    v_pl                    record;
    v_route_name            text := NULL;
    v_worker_name           text := NULL;
    v_delivery_ids          uuid[] := '{}';
    v_invoice_ids           uuid[] := '{}';
    v_payment_ids           uuid[] := '{}';

    v_delivery_count        integer := 0;
    v_delivery_item_count   integer := 0;
    v_invoice_count         integer := 0;
    v_invoice_item_count    integer := 0;
    v_shared_invoice_count  integer := 0;
    v_picklist_item_count   integer := 0;
    v_load_item_count       integer := 0;
    v_settled_delivery_cnt  integer := 0;

    v_active_pay_count      integer := 0;
    v_cash_count            integer := 0;
    v_cash_amount           numeric(12, 2) := 0;
    v_upi_count             integer := 0;
    v_upi_amount            numeric(12, 2) := 0;
    v_cheque_count          integer := 0;
    v_cheque_amount         numeric(12, 2) := 0;
    v_other_pay_count       integer := 0;
    v_other_pay_amount      numeric(12, 2) := 0;

    v_blocking_upi_cnt      integer := 0;
    v_blocking_cheque_cnt   integer := 0;
    v_cross_alloc_cnt       integer := 0;
    v_ledger_count          integer := 0;
    v_allocation_count      integer := 0;
    v_expense_count         integer := 0;
    v_expense_amount        numeric(12, 2) := 0;
    v_movement_count        integer := 0;
    v_exception_count       integer := 0;

    v_affected_parties_cnt  integer := 0;
    v_invoice_total_amt     numeric(12, 2) := 0;
    v_active_pay_total      numeric(12, 2) := 0;
    v_outstanding_delta     numeric(12, 2) := 0;

    v_block_reasons         text[] := '{}';
    v_mode                  text := 'simple_delete';
    v_can_proceed           boolean := false;
    v_block_reason          text := NULL;
BEGIN
    IF auth.role() <> 'service_role' AND (auth.uid() IS NULL OR NOT public.is_current_user_admin_or_master()) THEN
        RAISE EXCEPTION 'Unauthorized: Only Admin or Master may inspect picklist deletion preview.'
            USING ERRCODE = '42501';
    END IF;

    SELECT * INTO v_pl FROM public.picklists WHERE id = p_picklist_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Picklist session % not found.', p_picklist_id USING ERRCODE = 'P0002';
    END IF;

    IF v_pl.picklist_number ~ '__ARCH_[0-9]{14}$' THEN
        RAISE EXCEPTION 'Picklist session % is already archived.', v_pl.picklist_number USING ERRCODE = 'P0001';
    END IF;

    IF v_pl.route_id IS NOT NULL THEN
        SELECT name INTO v_route_name FROM public.routes WHERE id = v_pl.route_id;
    END IF;
    IF v_pl.worker_id IS NOT NULL THEN
        SELECT name INTO v_worker_name FROM public.workers WHERE id = v_pl.worker_id;
    END IF;

    SELECT COALESCE(ARRAY_AGG(id), '{}')
    INTO v_delivery_ids
    FROM public.deliveries
    WHERE picklist_id = p_picklist_id;
    v_delivery_count := COALESCE(array_length(v_delivery_ids, 1), 0);

    SELECT COUNT(DISTINCT i.id)
    INTO v_shared_invoice_count
    FROM public.invoices i
    WHERE (i.picklist_id = p_picklist_id
           OR (v_delivery_count > 0 AND i.id IN (
               SELECT d.invoice_id FROM public.deliveries d
               WHERE d.id = ANY(v_delivery_ids) AND d.invoice_id IS NOT NULL
           )))
      AND EXISTS (
          SELECT 1 FROM public.deliveries d_other
          WHERE d_other.invoice_id = i.id
            AND d_other.picklist_id IS DISTINCT FROM p_picklist_id
      );

    SELECT COALESCE(ARRAY_AGG(DISTINCT i.id), '{}'),
           COALESCE(SUM(COALESCE(i.net_amount, 0)), 0)
    INTO v_invoice_ids, v_invoice_total_amt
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

        SELECT COUNT(*) INTO v_settled_delivery_cnt
        FROM public.deliveries d
        WHERE d.id = ANY(v_delivery_ids)
          AND (
              d.status IN ('delivered', 'partial', 'refused', 'failed')
              OR COALESCE(d.delivered_amount, 0) > 0
              OR COALESCE(d.collected_amount, 0) > 0
              OR COALESCE(d.is_explicit_credit, false) = true
          );

        SELECT COUNT(DISTINCT party_id) INTO v_affected_parties_cnt
        FROM public.deliveries
        WHERE id = ANY(v_delivery_ids) AND party_id IS NOT NULL;
    END IF;

    IF v_invoice_count > 0 THEN
        SELECT COUNT(*) INTO v_invoice_item_count
        FROM public.invoice_items WHERE invoice_id = ANY(v_invoice_ids);
    END IF;

    SELECT COUNT(*) INTO v_load_item_count FROM public.picklist_load_items WHERE picklist_id = p_picklist_id;
    SELECT COUNT(*) INTO v_picklist_item_count FROM public.picklist_items WHERE picklist_id = p_picklist_id;

    SELECT COALESCE(ARRAY_AGG(DISTINCT p.id), '{}')
    INTO v_payment_ids
    FROM public.payments p
    WHERE p.picklist_id = p_picklist_id
       OR p.collected_picklist_id = p_picklist_id
       OR (v_delivery_count > 0 AND p.delivery_id = ANY(v_delivery_ids))
       OR (v_invoice_count > 0 AND p.invoice_id = ANY(v_invoice_ids));

    IF COALESCE(array_length(v_payment_ids, 1), 0) > 0 THEN
        SELECT
          COUNT(*) FILTER (WHERE status NOT IN ('reversed', 'cancelled', 'rejected', 'bounced')),
          COUNT(*) FILTER (WHERE payment_mode = 'cash' AND status NOT IN ('reversed', 'cancelled', 'rejected', 'bounced')),
          COALESCE(SUM(amount) FILTER (WHERE payment_mode = 'cash' AND status NOT IN ('reversed', 'cancelled', 'rejected', 'bounced')), 0),
          COUNT(*) FILTER (WHERE payment_mode = 'upi' AND status NOT IN ('reversed', 'cancelled', 'rejected', 'bounced')),
          COALESCE(SUM(amount) FILTER (WHERE payment_mode = 'upi' AND status NOT IN ('reversed', 'cancelled', 'rejected', 'bounced')), 0),
          COUNT(*) FILTER (WHERE payment_mode = 'cheque' AND status NOT IN ('reversed', 'cancelled', 'rejected', 'bounced')),
          COALESCE(SUM(amount) FILTER (WHERE payment_mode = 'cheque' AND status NOT IN ('reversed', 'cancelled', 'rejected', 'bounced')), 0),
          COUNT(*) FILTER (WHERE payment_mode NOT IN ('cash', 'upi', 'cheque') AND status NOT IN ('reversed', 'cancelled', 'rejected', 'bounced')),
          COALESCE(SUM(amount) FILTER (WHERE payment_mode NOT IN ('cash', 'upi', 'cheque') AND status NOT IN ('reversed', 'cancelled', 'rejected', 'bounced')), 0),
          COALESCE(SUM(amount) FILTER (WHERE status NOT IN ('reversed', 'cancelled', 'rejected', 'bounced')), 0),
          COUNT(*) FILTER (WHERE payment_mode = 'upi' AND status NOT IN ('reversed', 'cancelled', 'rejected', 'bounced')),
          COUNT(*) FILTER (WHERE payment_mode = 'cheque' AND status NOT IN ('reversed', 'cancelled', 'rejected', 'bounced'))
        INTO
          v_active_pay_count,
          v_cash_count, v_cash_amount,
          v_upi_count, v_upi_amount,
          v_cheque_count, v_cheque_amount,
          v_other_pay_count, v_other_pay_amount,
          v_active_pay_total,
          v_blocking_upi_cnt,
          v_blocking_cheque_cnt
        FROM public.payments
        WHERE id = ANY(v_payment_ids);
    END IF;

    SELECT COUNT(*) INTO v_cross_alloc_cnt
    FROM public.invoice_payment_allocations ipa
    WHERE (ipa.payment_id = ANY(v_payment_ids) AND NOT (ipa.invoice_id = ANY(v_invoice_ids)))
       OR (ipa.invoice_id = ANY(v_invoice_ids) AND NOT (ipa.payment_id = ANY(v_payment_ids)));

    SELECT COUNT(*) INTO v_allocation_count
    FROM public.invoice_payment_allocations ipa
    WHERE (v_delivery_count > 0 AND ipa.delivery_id = ANY(v_delivery_ids))
       OR (v_invoice_count > 0 AND ipa.invoice_id = ANY(v_invoice_ids))
       OR (COALESCE(array_length(v_payment_ids, 1), 0) > 0 AND ipa.payment_id = ANY(v_payment_ids));

    SELECT COUNT(*) INTO v_ledger_count
    FROM public.party_financial_ledger pfl
    WHERE pfl.picklist_id = p_picklist_id
       OR (v_delivery_count > 0 AND pfl.delivery_id = ANY(v_delivery_ids))
       OR (v_invoice_count > 0 AND pfl.invoice_id = ANY(v_invoice_ids))
       OR (COALESCE(array_length(v_payment_ids, 1), 0) > 0 AND pfl.payment_id = ANY(v_payment_ids));

    SELECT COUNT(*), COALESCE(SUM(amount), 0)
    INTO v_expense_count, v_expense_amount
    FROM public.expenses
    WHERE picklist_id = p_picklist_id
      AND status NOT IN ('reversed', 'rejected');

    SELECT COUNT(*) INTO v_movement_count
    FROM public.inventory_movements im
    WHERE (im.picklist_id = p_picklist_id OR (v_delivery_count > 0 AND im.delivery_id = ANY(v_delivery_ids)))
      AND im.movement_type IN ('route_load', 'delivery_fulfilled', 'damaged_transit', 'route_return', 'damaged_warehouse');

    SELECT COUNT(*) INTO v_exception_count
    FROM public.route_stock_exceptions
    WHERE picklist_id = p_picklist_id;

    IF v_blocking_upi_cnt > 0 THEN
        v_block_reasons := array_append(v_block_reasons, v_blocking_upi_cnt || ' active/pending/verified UPI payment(s)');
    END IF;
    IF v_blocking_cheque_cnt > 0 THEN
        v_block_reasons := array_append(v_block_reasons, v_blocking_cheque_cnt || ' pending/cleared cheque payment(s)');
    END IF;
    IF v_shared_invoice_count > 0 THEN
        v_block_reasons := array_append(v_block_reasons, v_shared_invoice_count || ' shared invoice(s) linked to other picklists');
    END IF;
    IF v_cross_alloc_cnt > 0 THEN
        v_block_reasons := array_append(v_block_reasons, v_cross_alloc_cnt || ' cross-session payment allocation(s)');
    END IF;
    IF COALESCE(v_pl.financial_reconciliation_status, 'pending') = 'reconciled' OR v_pl.financial_reconciled_at IS NOT NULL THEN
        v_block_reasons := array_append(v_block_reasons, 'finalized financial reconciliation');
    END IF;

    IF COALESCE(array_length(v_block_reasons, 1), 0) > 0 THEN
        v_mode := 'blocked';
        v_can_proceed := false;
        v_block_reason := 'Blocked: ' || array_to_string(v_block_reasons, '; ') || '.';
    ELSIF COALESCE(array_length(v_payment_ids, 1), 0) = 0
      AND v_ledger_count = 0
      AND v_allocation_count = 0
      AND v_settled_delivery_cnt = 0
      AND v_expense_count = 0
      AND v_movement_count = 0
      AND v_exception_count = 0
      AND v_pl.status NOT IN ('completed', 'pending_reconciliation')
      AND COALESCE(v_pl.actual_cash_returned, 0) = 0
      AND COALESCE(v_pl.total_collected, 0) = 0 THEN
        v_mode := 'simple_delete';
        v_can_proceed := true;
    ELSE
        v_mode := 'reset_and_remove';
        v_can_proceed := true;
    END IF;

    SELECT COALESCE(SUM(
        CASE
            WHEN pfl.direction = 'debit' THEN pfl.amount
            WHEN pfl.direction = 'credit' THEN -pfl.amount
            ELSE 0
        END
    ), 0)
    INTO v_outstanding_delta
    FROM public.party_financial_ledger pfl
    WHERE pfl.status = 'valid'
      AND (
          pfl.picklist_id = p_picklist_id
          OR (v_delivery_count > 0 AND pfl.delivery_id = ANY(v_delivery_ids))
          OR (v_invoice_count > 0 AND pfl.invoice_id = ANY(v_invoice_ids))
          OR (COALESCE(array_length(v_payment_ids, 1), 0) > 0 AND pfl.payment_id = ANY(v_payment_ids))
      );

    RETURN jsonb_build_object(
        'picklist_id', p_picklist_id,
        'picklist_number', v_pl.picklist_number,
        'date', v_pl.date,
        'status', v_pl.status,
        'financial_reconciliation_status', v_pl.financial_reconciliation_status,
        'route_name', v_route_name,
        'worker_name', v_worker_name,
        'total_amount', COALESCE(v_pl.total_amount, 0),
        'mode', v_mode,
        'can_proceed', v_can_proceed,
        'block_reason', v_block_reason,
        'deliveries_count', v_delivery_count,
        'delivery_items_count', v_delivery_item_count,
        'invoices_count', v_invoice_count,
        'invoice_items_count', v_invoice_item_count,
        'shared_invoices_count', v_shared_invoice_count,
        'picklist_items_count', v_picklist_item_count,
        'load_items_count', v_load_item_count,
        'active_payments_count', v_active_pay_count,
        'active_payments_amount', v_active_pay_total,
        'payment_breakdown', jsonb_build_object(
            'cash', jsonb_build_object('count', v_cash_count, 'amount', v_cash_amount),
            'upi', jsonb_build_object('count', v_upi_count, 'amount', v_upi_amount),
            'cheque', jsonb_build_object('count', v_cheque_count, 'amount', v_cheque_amount),
            'other', jsonb_build_object('count', v_other_pay_count, 'amount', v_other_pay_amount)
        ),
        'affected_parties_count', v_affected_parties_cnt,
        'invoice_total_amount', v_invoice_total_amt,
        'outstanding_balance_impact', -v_outstanding_delta,
        'ledger_rows_count', v_ledger_count,
        'expenses_count', v_expense_count,
        'expenses_amount', v_expense_amount,
        'inventory_movements_count', v_movement_count,
        'exceptions_count', v_exception_count,
        'delivery_ids', to_jsonb(v_delivery_ids),
        'invoice_ids', to_jsonb(v_invoice_ids),
        'payment_ids', to_jsonb(v_payment_ids)
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.admin_safe_picklist_delete_preview(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_safe_picklist_delete_preview(uuid) TO authenticated, service_role;

-- ── 4. Atomic Safe Picklist Delete / Reset & Remove ──────────────────────────
CREATE OR REPLACE FUNCTION public.admin_safe_delete_or_reset_picklist(
    p_picklist_id                     uuid,
    p_confirm_picklist_number         text,
    p_reason                          text,
    p_confirm                         boolean DEFAULT false,
    p_idempotency_key                 text DEFAULT NULL,
    p_reauth_token                    text DEFAULT NULL,
    p_expected_mode                   text DEFAULT NULL,
    p_expected_active_payments_amount numeric DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth, extensions, pg_temp
AS $function$
DECLARE
    v_actor              text;
    v_caller_role        text;
    v_token_id           uuid;
    v_pl                 record;
    v_preview            jsonb;
    v_mode               text;
    v_current_pay_total  numeric(12, 2);
    v_delivery_ids       uuid[] := '{}';
    v_invoice_ids        uuid[] := '{}';
    v_payment_ids        uuid[] := '{}';
    v_orig_inv_numbers   text[] := '{}';

    v_other_before       text;
    v_other_after        text;
    v_pay_id             uuid;
    v_del_id             uuid;
    v_rev_cnt            int := 0;
    v_sale_offset_total  numeric(12, 2) := 0;
    v_del_movements      int := 0;
    v_del_exceptions     int := 0;
    v_arch_suffix        text := '__ARCH_' || to_char(now(), 'YYYYMMDDHH24MISS');

    v_rem_pl_cnt         int := 0;
    v_rem_inv_cnt        int := 0;
    v_rem_alloc_cnt      int := 0;
    v_nonzero_party_cnt  int := 0;
    v_idem_existing      text := NULL;
BEGIN
    IF auth.role() = 'service_role' THEN
        v_actor := 'service_role';
        v_caller_role := 'master';
    ELSIF auth.uid() IS NULL OR NOT public.is_current_user_admin_or_master() THEN
        RAISE EXCEPTION 'Unauthorized: Only Admin or Master may delete or reset picklist sessions.'
            USING ERRCODE = '42501';
    ELSE
        v_actor := auth.uid()::text;
        SELECT role INTO v_caller_role FROM public.profiles WHERE id = auth.uid();

        IF NULLIF(trim(COALESCE(p_reauth_token, '')), '') IS NULL THEN
            RAISE EXCEPTION 'Server-side PIN re-authentication token is required.' USING ERRCODE = '42501';
        END IF;

        UPDATE public.privileged_action_tokens
        SET used_at = now()
        WHERE token_hash = encode(extensions.digest(trim(p_reauth_token), 'sha256'), 'hex')
          AND user_id = auth.uid()
          AND action = 'safe_picklist_delete'
          AND target_id = p_picklist_id
          AND used_at IS NULL
          AND expires_at > now()
        RETURNING id INTO v_token_id;

        IF v_token_id IS NULL THEN
            RAISE EXCEPTION 'Invalid, expired, or already-used re-authentication token for this picklist.'
                USING ERRCODE = '42501';
        END IF;
    END IF;

    IF COALESCE(p_confirm, false) IS NOT TRUE THEN
        RAISE EXCEPTION 'Explicit confirmation (p_confirm = true) is required.' USING ERRCODE = 'P0001';
    END IF;

    IF length(trim(COALESCE(p_reason, ''))) < 3 THEN
        RAISE EXCEPTION 'Correction reason (at least 3 characters) is required.' USING ERRCODE = 'P0001';
    END IF;

    IF NULLIF(trim(COALESCE(p_idempotency_key, '')), '') IS NOT NULL THEN
        SELECT detail INTO v_idem_existing
        FROM public.master_audit_log
        WHERE entity_type = 'picklist'
          AND entity_id = p_picklist_id::text
          AND action IN ('admin_safe_picklist_simple_delete', 'admin_safe_picklist_reset_and_remove')
          AND detail LIKE '%[idem:' || trim(p_idempotency_key) || ']%'
        LIMIT 1;
        IF v_idem_existing IS NOT NULL THEN
            RETURN jsonb_build_object(
                'success', true,
                'idempotent_replay', true,
                'picklist_id', p_picklist_id,
                'message', 'Picklist delete/reset already completed for this request.'
            );
        END IF;
    END IF;

    SELECT * INTO v_pl FROM public.picklists WHERE id = p_picklist_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Picklist session % not found.', p_picklist_id USING ERRCODE = 'P0002';
    END IF;

    IF v_pl.picklist_number ~ '__ARCH_[0-9]{14}$' THEN
        RAISE EXCEPTION 'Picklist session % is already archived and cannot be reset twice.', v_pl.picklist_number
            USING ERRCODE = 'P0001';
    END IF;

    IF trim(COALESCE(p_confirm_picklist_number, '')) <> v_pl.picklist_number THEN
        RAISE EXCEPTION 'Confirmation picklist number does not match "%".', v_pl.picklist_number USING ERRCODE = 'P0001';
    END IF;

    v_preview := public.admin_safe_picklist_delete_preview(p_picklist_id);
    v_mode := v_preview->>'mode';
    v_current_pay_total := COALESCE((v_preview->>'active_payments_amount')::numeric, 0);

    IF COALESCE((v_preview->>'can_proceed')::boolean, false) IS NOT TRUE THEN
        RAISE EXCEPTION '%', COALESCE(v_preview->>'block_reason', 'Picklist session cannot be safely deleted or reset.')
            USING ERRCODE = '23503';
    END IF;

    -- Preview staleness guard: require renewed confirmation if mode or payment total changed
    IF p_expected_mode IS NOT NULL AND trim(p_expected_mode) <> v_mode THEN
        RAISE EXCEPTION 'Preview is stale: picklist mode changed (% -> %). Please refresh preview and confirm again.',
            p_expected_mode, v_mode USING ERRCODE = '40001';
    END IF;

    IF p_expected_active_payments_amount IS NOT NULL
       AND ABS(v_current_pay_total - p_expected_active_payments_amount) > 0.01 THEN
        RAISE EXCEPTION 'Preview is stale: active payment total changed (% -> %). Please refresh preview and confirm again.',
            p_expected_active_payments_amount, v_current_pay_total USING ERRCODE = '40001';
    END IF;

    SELECT COALESCE(ARRAY_AGG(x::uuid), '{}') INTO v_delivery_ids
    FROM jsonb_array_elements_text(v_preview->'delivery_ids') AS x;
    SELECT COALESCE(ARRAY_AGG(x::uuid), '{}') INTO v_invoice_ids
    FROM jsonb_array_elements_text(v_preview->'invoice_ids') AS x;
    SELECT COALESCE(ARRAY_AGG(x::uuid), '{}') INTO v_payment_ids
    FROM jsonb_array_elements_text(v_preview->'payment_ids') AS x;

    IF array_length(v_invoice_ids, 1) > 0 THEN
        SELECT COALESCE(ARRAY_AGG(invoice_number), '{}') INTO v_orig_inv_numbers
        FROM public.invoices WHERE id = ANY(v_invoice_ids);
    END IF;

    SELECT string_agg(
        pl.id::text || ':' || pl.picklist_number || ':' || pl.status || ':' || COALESCE(pl.total_amount, 0)::text || ':' ||
        (SELECT COUNT(*) FROM public.deliveries d WHERE d.picklist_id = pl.id)::text || ':' ||
        (SELECT COUNT(*) FROM public.payments p WHERE p.picklist_id = pl.id OR p.collected_picklist_id = pl.id)::text,
        '|' ORDER BY pl.id
    )
    INTO v_other_before
    FROM public.picklists pl
    WHERE pl.id <> p_picklist_id;

    IF v_mode = 'simple_delete' THEN
        IF array_length(v_delivery_ids, 1) > 0 THEN
            DELETE FROM public.delivery_items WHERE delivery_id = ANY(v_delivery_ids);
            DELETE FROM public.deliveries WHERE id = ANY(v_delivery_ids);
        END IF;
        IF array_length(v_invoice_ids, 1) > 0 THEN
            DELETE FROM public.invoice_items WHERE invoice_id = ANY(v_invoice_ids);
            DELETE FROM public.invoices WHERE id = ANY(v_invoice_ids);
        END IF;
        DELETE FROM public.picklist_load_items WHERE picklist_id = p_picklist_id;
        DELETE FROM public.picklist_parties WHERE picklist_id = p_picklist_id;
        DELETE FROM public.picklist_items WHERE picklist_id = p_picklist_id;
        DELETE FROM public.picklists WHERE id = p_picklist_id;

        PERFORM public.log_system_event(
            v_actor, 'Admin/Master', COALESCE(v_caller_role, 'owner'), 'picklists',
            'admin_safe_picklist_simple_delete', 'success',
            format('Simple deleted unused picklist #%s (%s). Reason: %s%s',
                v_pl.picklist_number, p_picklist_id, trim(p_reason),
                CASE WHEN p_idempotency_key IS NOT NULL THEN ' [idem:' || trim(p_idempotency_key) || ']' ELSE '' END),
            'picklist', p_picklist_id::text
        );
    ELSE
        IF array_length(v_payment_ids, 1) > 0 THEN
            PERFORM 1 FROM public.payments WHERE id = ANY(v_payment_ids) FOR UPDATE;
        END IF;

        IF EXISTS (
            SELECT 1 FROM public.payments p
            WHERE (p.picklist_id = p_picklist_id
                   OR p.collected_picklist_id = p_picklist_id
                   OR (array_length(v_delivery_ids, 1) > 0 AND p.delivery_id = ANY(v_delivery_ids))
                   OR (array_length(v_invoice_ids, 1) > 0 AND p.invoice_id = ANY(v_invoice_ids)))
              AND p.payment_mode IN ('upi', 'cheque')
              AND p.status NOT IN ('reversed', 'cancelled', 'rejected', 'bounced')
        ) THEN
            RAISE EXCEPTION 'ABORT: Concurrent UPI or cheque payment detected on picklist %.', v_pl.picklist_number
                USING ERRCODE = '23503';
        END IF;

        FOR v_pay_id IN
            SELECT id FROM public.payments
            WHERE id = ANY(v_payment_ids)
              AND status NOT IN ('reversed', 'cancelled', 'rejected', 'bounced')
            ORDER BY id
        LOOP
            PERFORM public._internal_reverse_or_cancel_payment(
                v_pay_id,
                'Safe picklist reset & remove: ' || trim(p_reason),
                v_actor
            );
            PERFORM public._release_reversed_payment_idempotency(v_pay_id);
            v_rev_cnt := v_rev_cnt + 1;
        END LOOP;

        IF array_length(v_delivery_ids, 1) > 0 THEN
            FOREACH v_del_id IN ARRAY v_delivery_ids
            LOOP
                v_sale_offset_total := v_sale_offset_total + COALESCE(
                    public._offset_delivery_sale_ledger(v_del_id, 'Safe picklist reset & remove: ' || trim(p_reason), v_actor),
                    0
                );
            END LOOP;
        END IF;

        DELETE FROM public.inventory_movements
        WHERE (picklist_id = p_picklist_id OR (array_length(v_delivery_ids, 1) > 0 AND delivery_id = ANY(v_delivery_ids)))
          AND movement_type IN ('route_load', 'delivery_fulfilled', 'damaged_transit', 'route_return', 'damaged_warehouse');
        GET DIAGNOSTICS v_del_movements = ROW_COUNT;

        DELETE FROM public.route_stock_exceptions WHERE picklist_id = p_picklist_id;
        GET DIAGNOSTICS v_del_exceptions = ROW_COUNT;

        IF array_length(v_delivery_ids, 1) > 0 THEN
            UPDATE public.delivery_items
            SET delivered_qty = 0, delivered_free_qty = 0, returned_qty = 0,
                returned_free_qty = 0, damaged_qty = 0, damaged_free_qty = 0, updated_at = now()
            WHERE delivery_id = ANY(v_delivery_ids);

            UPDATE public.deliveries
            SET status = 'cancelled', delivered_amount = 0, collected_amount = 0, returned_amount = 0,
                payment_mode = NULL, is_explicit_credit = false, credit_marked_at = NULL,
                credit_marked_by = NULL, delivered_at = NULL,
                notes = COALESCE(notes || ' | ', '') || '[ARCHIVED_RESET]', updated_at = now()
            WHERE id = ANY(v_delivery_ids);
        END IF;

        IF array_length(v_invoice_ids, 1) > 0 THEN
            UPDATE public.invoices
            SET status = 'cancelled', invoice_number = invoice_number || v_arch_suffix, updated_at = now()
            WHERE id = ANY(v_invoice_ids);
        END IF;

        UPDATE public.picklists
        SET status = 'draft', worker_id = NULL, route_id = NULL, started_at = NULL, completed_at = NULL,
            total_amount = 0, total_items = 0, total_parties = 0, completed_parties = 0,
            total_collected = 0, total_cash = 0, total_upi = 0, total_cheque = 0, total_credit = 0,
            expected_cash = 0, expected_upi = 0, expected_cheque = 0, expected_credit = 0,
            actual_cash_returned = 0, cash_discrepancy = 0, total_expenses = 0, net_cash_deposit = 0,
            financial_reconciliation_status = 'pending', financial_reconciled_at = NULL,
            reconciled_by_worker_id = NULL,
            picklist_number = picklist_number || v_arch_suffix,
            notes = '[ARCHIVED_RESET] ' || trim(p_reason),
            updated_at = now()
        WHERE id = p_picklist_id;

        SELECT COUNT(*) INTO v_rem_alloc_cnt
        FROM public.invoice_payment_allocations
        WHERE ((array_length(v_invoice_ids, 1) > 0 AND invoice_id = ANY(v_invoice_ids))
            OR (array_length(v_payment_ids, 1) > 0 AND payment_id = ANY(v_payment_ids)))
          AND allocation_status IN ('active', 'pending');
        IF v_rem_alloc_cnt <> 0 THEN
            RAISE EXCEPTION 'ABORT: % active/pending allocation(s) remain after reset.', v_rem_alloc_cnt;
        END IF;

        SELECT COUNT(*) INTO v_nonzero_party_cnt
        FROM (
            SELECT pfl.party_id,
                   SUM(CASE WHEN pfl.direction = 'debit' THEN pfl.amount ELSE -pfl.amount END) AS net_amt
            FROM public.party_financial_ledger pfl
            WHERE pfl.status = 'valid'
              AND (pfl.picklist_id = p_picklist_id
                   OR (array_length(v_delivery_ids, 1) > 0 AND pfl.delivery_id = ANY(v_delivery_ids))
                   OR (array_length(v_invoice_ids, 1) > 0 AND pfl.invoice_id = ANY(v_invoice_ids))
                   OR (array_length(v_payment_ids, 1) > 0 AND pfl.payment_id = ANY(v_payment_ids)))
            GROUP BY pfl.party_id
            HAVING ABS(SUM(CASE WHEN pfl.direction = 'debit' THEN pfl.amount ELSE -pfl.amount END)) > 0.01
        ) s;
        IF v_nonzero_party_cnt <> 0 THEN
            RAISE EXCEPTION 'ABORT: % party(ies) have non-zero net ledger effect after reset.', v_nonzero_party_cnt;
        END IF;

        PERFORM public.log_system_event(
            v_actor, 'Admin/Master', COALESCE(v_caller_role, 'owner'), 'picklists',
            'admin_safe_picklist_reset_and_remove', 'warning',
            format('Reset & archived picklist #%s (%s). Reversed payments=%s, sale_offset=%s, inv_mov=%s, exceptions=%s. Reason: %s%s',
                v_pl.picklist_number, p_picklist_id, v_rev_cnt, v_sale_offset_total, v_del_movements, v_del_exceptions, trim(p_reason),
                CASE WHEN p_idempotency_key IS NOT NULL THEN ' [idem:' || trim(p_idempotency_key) || ']' ELSE '' END),
            'picklist', p_picklist_id::text
        );
    END IF;

    SELECT string_agg(
        pl.id::text || ':' || pl.picklist_number || ':' || pl.status || ':' || COALESCE(pl.total_amount, 0)::text || ':' ||
        (SELECT COUNT(*) FROM public.deliveries d WHERE d.picklist_id = pl.id)::text || ':' ||
        (SELECT COUNT(*) FROM public.payments p WHERE p.picklist_id = pl.id OR p.collected_picklist_id = pl.id)::text,
        '|' ORDER BY pl.id
    )
    INTO v_other_after
    FROM public.picklists pl
    WHERE pl.id <> p_picklist_id;

    IF v_other_before IS DISTINCT FROM v_other_after THEN
        RAISE EXCEPTION 'ABORT: Unrelated picklist sessions changed during delete/reset. Rolling back.';
    END IF;

    SELECT COUNT(*) INTO v_rem_pl_cnt FROM public.picklists WHERE picklist_number = v_pl.picklist_number;
    IF v_rem_pl_cnt <> 0 THEN
        RAISE EXCEPTION 'ABORT: Original picklist_number % still active.', v_pl.picklist_number;
    END IF;

    IF array_length(v_orig_inv_numbers, 1) > 0 THEN
        SELECT COUNT(*) INTO v_rem_inv_cnt FROM public.invoices WHERE invoice_number = ANY(v_orig_inv_numbers);
        IF v_rem_inv_cnt <> 0 THEN
            RAISE EXCEPTION 'ABORT: % original invoice_number(s) still active.', v_rem_inv_cnt;
        END IF;
    END IF;

    RETURN jsonb_build_object(
        'success', true,
        'mode', v_mode,
        'picklist_id', p_picklist_id,
        'picklist_number', v_pl.picklist_number,
        'payments_reversed', v_rev_cnt,
        'sale_ledger_offset', v_sale_offset_total,
        'inventory_movements_removed', v_del_movements,
        'exceptions_removed', v_del_exceptions,
        'message', CASE WHEN v_mode = 'simple_delete'
            THEN format('Unused picklist #%s deleted cleanly and ready for SAP re-import.', v_pl.picklist_number)
            ELSE format('Picklist #%s reversed, archived, and freed for SAP re-import.', v_pl.picklist_number)
        END
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.admin_safe_delete_or_reset_picklist(uuid, text, text, boolean, text, text, text, numeric) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_safe_delete_or_reset_picklist(uuid, text, text, boolean, text, text, text, numeric) TO authenticated, service_role;

COMMIT;
