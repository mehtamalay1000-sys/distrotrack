-- ============================================================================
-- Migration 065: Targeted Fixes (Atomic Transaction)
--   1. Authoritative party outstanding summary (excluding pending bank/cash from unpaid credit)
--   2. Canonical SAP customer code matching (validated SAP formats only)
--   3. Idempotent, transactional admin_complete_route RPC (respecting reconciliation)
--   4. Mandatory Admin approval for worker-recorded cash payments (incl. Bulk Cash)
--      + Admin bulk approval RPC + strict pending-only rejection
-- ============================================================================

BEGIN;

-- ── 1. Authoritative Party Outstanding Summary (Issue 1) ─────────────────────

CREATE OR REPLACE FUNCTION public.get_parties_outstanding_summary()
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_result jsonb;
BEGIN
    IF auth.role() <> 'service_role' THEN
        IF auth.uid() IS NULL OR NOT public.is_current_user_admin_or_master() THEN
            RAISE EXCEPTION 'Unauthorized: Only Owner or Master may query all party balances.' USING ERRCODE = '42501';
        END IF;
    END IF;

    WITH unledgered_sales AS (
        SELECT
            d.party_id,
            COALESCE(SUM(COALESCE(d.delivered_amount, 0)), 0)::numeric(12, 2) AS unledgered_sale_amt
        FROM public.deliveries d
        WHERE d.status IN ('delivered', 'partial')
          AND COALESCE(d.delivered_amount, 0) > 0
          AND NOT EXISTS (
              SELECT 1
              FROM public.party_financial_ledger l
              WHERE l.delivery_id = d.id
                AND l.entry_type = 'sale'
                AND l.status = 'valid'
          )
        GROUP BY d.party_id
    ),
    unledgered_payments AS (
        SELECT
            pay.party_id,
            COALESCE(SUM(pay.amount), 0)::numeric(12, 2) AS unledgered_pay_amt
        FROM public.payments pay
        WHERE public._is_payment_realized(pay.payment_mode, pay.status, pay.verification_status)
          AND NOT EXISTS (
              SELECT 1
              FROM public.party_financial_ledger l
              WHERE l.payment_id = pay.id
                AND l.entry_type = 'payment'
                AND l.status = 'valid'
          )
        GROUP BY pay.party_id
    ),
    pending_settlements AS (
        SELECT
            pay.party_id,
            COALESCE(SUM(CASE WHEN pay.payment_mode = 'upi' THEN pay.amount ELSE 0 END), 0)::numeric(12, 2) AS pending_upi,
            COALESCE(SUM(CASE WHEN pay.payment_mode = 'cheque' THEN pay.amount ELSE 0 END), 0)::numeric(12, 2) AS pending_cheque,
            COALESCE(SUM(CASE WHEN pay.payment_mode = 'cash' THEN pay.amount ELSE 0 END), 0)::numeric(12, 2) AS pending_cash_approval
        FROM public.payments pay
        WHERE public._is_payment_pending_settlement(pay.payment_mode, pay.status, pay.verification_status)
        GROUP BY pay.party_id
    ),
    ledger_presence AS (
        SELECT DISTINCT l.party_id
        FROM public.party_financial_ledger l
        WHERE l.status = 'valid'
    )
    SELECT jsonb_agg(row_to_json(t)) INTO v_result
    FROM (
        SELECT
            pt.id AS party_id,
            COALESCE(pt.outstanding_amount, 0)::numeric(12, 2) AS cached_outstanding,
            ROUND(
                COALESCE(pt.outstanding_amount, 0)
                + COALESCE(us.unledgered_sale_amt, 0)
                - COALESCE(up.unledgered_pay_amt, 0),
                2
            )::numeric(12, 2) AS gross_outstanding,
            -- Unpaid credit excludes pending UPI, pending cheques, and pending-approval worker cash
            CASE
                WHEN ROUND(
                    COALESCE(pt.outstanding_amount, 0)
                    + COALESCE(us.unledgered_sale_amt, 0)
                    - COALESCE(up.unledgered_pay_amt, 0),
                    2
                ) < 0 THEN
                    ROUND(
                        COALESCE(pt.outstanding_amount, 0)
                        + COALESCE(us.unledgered_sale_amt, 0)
                        - COALESCE(up.unledgered_pay_amt, 0),
                        2
                    )::numeric(12, 2)
                ELSE
                    GREATEST(
                        0,
                        ROUND(
                            COALESCE(pt.outstanding_amount, 0)
                            + COALESCE(us.unledgered_sale_amt, 0)
                            - COALESCE(up.unledgered_pay_amt, 0)
                            - COALESCE(ps.pending_upi, 0)
                            - COALESCE(ps.pending_cheque, 0)
                            - COALESCE(ps.pending_cash_approval, 0),
                            2
                        )
                    )::numeric(12, 2)
            END AS effective_outstanding,
            COALESCE(ps.pending_upi, 0)::numeric(12, 2) AS pending_upi_amount,
            COALESCE(ps.pending_cheque, 0)::numeric(12, 2) AS pending_cheque_amount,
            COALESCE(ps.pending_cash_approval, 0)::numeric(12, 2) AS pending_cash_approval_amount,
            (
                COALESCE(us.unledgered_sale_amt, 0) > 0
                OR (
                    COALESCE(pt.opening_balance, 0) = 0
                    AND COALESCE(pt.outstanding_amount, 0) <> 0
                    AND lp.party_id IS NULL
                )
            ) AS has_incomplete_ledger
        FROM public.parties pt
        LEFT JOIN unledgered_sales us ON us.party_id = pt.id
        LEFT JOIN unledgered_payments up ON up.party_id = pt.id
        LEFT JOIN pending_settlements ps ON ps.party_id = pt.id
        LEFT JOIN ledger_presence lp ON lp.party_id = pt.id
    ) t;

    RETURN COALESCE(v_result, '[]'::jsonb);
END;
$$;

REVOKE ALL ON FUNCTION public.get_parties_outstanding_summary() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_parties_outstanding_summary() TO authenticated, service_role;

-- ── 2. Canonical SAP Customer Code Matching (Issue 2) ────────────────────────

CREATE OR REPLACE FUNCTION public.normalize_party_code(p_code TEXT)
RETURNS TEXT
LANGUAGE plpgsql
IMMUTABLE
AS $$
DECLARE
    v_clean text := upper(trim(COALESCE(p_code, '')));
    v_digits text;
BEGIN
    IF v_clean = '' THEN
        RETURN '';
    END IF;

    -- Restrict normalization strictly to validated SAP numeric/C/S-prefixed customer codes
    IF v_clean ~ '^[CS]?0*[0-9]+$' THEN
        v_digits := regexp_replace(regexp_replace(v_clean, '^[CS]', ''), '^0+', '');
        RETURN COALESCE(NULLIF(v_digits, ''), '0');
    END IF;

    RETURN v_clean;
END;
$$;

CREATE OR REPLACE FUNCTION public.find_or_create_party_by_sap_code(
    p_code TEXT,
    p_name TEXT,
    p_route_id UUID DEFAULT NULL,
    p_city TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_trimmed_code text;
    v_clean_code text;
    v_norm_code text;
    v_is_sap_format boolean := false;
    v_party public.parties%ROWTYPE;
BEGIN
    IF auth.role() <> 'service_role' THEN
        IF auth.uid() IS NULL OR NOT public.is_current_user_admin_or_master() THEN
            RAISE EXCEPTION 'Unauthorized: Only Owner or Master may upsert SAP parties.' USING ERRCODE = '42501';
        END IF;
    END IF;

    v_trimmed_code := trim(COALESCE(p_code, ''));
    IF v_trimmed_code = '' THEN
        RAISE EXCEPTION 'Party code is required.';
    END IF;

    v_clean_code := upper(v_trimmed_code);
    v_is_sap_format := (v_clean_code ~ '^[CS]?0*[0-9]+$');
    v_norm_code := public.normalize_party_code(v_trimmed_code);

    -- Serialize concurrent upserts for the same canonical customer code
    PERFORM pg_advisory_xact_lock(hashtext('party_sap:' || v_norm_code));

    IF v_is_sap_format THEN
        -- Always resolve equivalent SAP codes (e.g. C000727813 and 727813) to ONE canonical identity
        SELECT pt.* INTO v_party
        FROM public.parties pt
        WHERE public.normalize_party_code(pt.code) = v_norm_code
        ORDER BY
            (CASE WHEN upper(trim(pt.code)) ~ '^C0*[0-9]+$' THEN 0 ELSE 1 END) ASC,
            (CASE WHEN EXISTS (SELECT 1 FROM public.deliveries d WHERE d.party_id = pt.id) THEN 0 ELSE 1 END) ASC,
            pt.created_at ASC,
            pt.id ASC
        LIMIT 1;
    ELSE
        SELECT pt.* INTO v_party
        FROM public.parties pt
        WHERE upper(trim(pt.code)) = v_clean_code
        ORDER BY pt.created_at ASC, pt.id ASC
        LIMIT 1;
    END IF;

    IF FOUND THEN
        RETURN to_jsonb(v_party);
    END IF;

    INSERT INTO public.parties (
        code, name, route_id, city, outstanding_amount, status
    ) VALUES (
        v_trimmed_code,
        COALESCE(NULLIF(trim(COALESCE(p_name, '')), ''), v_trimmed_code),
        p_route_id,
        NULLIF(trim(COALESCE(p_city, '')), ''),
        0,
        'active'
    )
    RETURNING * INTO v_party;

    RETURN to_jsonb(v_party);
END;
$$;

REVOKE ALL ON FUNCTION public.find_or_create_party_by_sap_code(TEXT, TEXT, UUID, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.find_or_create_party_by_sap_code(TEXT, TEXT, UUID, TEXT) TO authenticated, service_role;

-- ── 3. Idempotent, Transactional Admin Route Completion (Issue 3) ────────────

CREATE OR REPLACE FUNCTION public.admin_complete_route(
    p_route_id UUID,
    p_picklist_id UUID DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_actor_uid uuid;
    v_route public.routes%ROWTYPE;
    v_unfinished_count integer := 0;
    v_discrepancy_count integer := 0;
    v_open_picklists_count integer := 0;
    v_remaining_open integer := 0;
    v_closed_picklists integer := 0;
    v_total_cash numeric(12, 2) := 0;
BEGIN
    IF auth.role() = 'service_role' THEN
        v_actor_uid := NULL;
    ELSIF auth.uid() IS NULL OR NOT public.is_current_user_admin_or_master() THEN
        RAISE EXCEPTION 'Unauthorized: Only Owner or Master may complete a route.' USING ERRCODE = '42501';
    ELSE
        v_actor_uid := auth.uid();
    END IF;

    IF p_route_id IS NULL THEN
        RAISE EXCEPTION 'Route ID is required.';
    END IF;

    -- Canonical lock order: route -> picklists -> deliveries
    SELECT * INTO v_route
    FROM public.routes
    WHERE id = p_route_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Route % not found.', p_route_id;
    END IF;

    PERFORM 1
    FROM public.picklists
    WHERE route_id = p_route_id
      AND (p_picklist_id IS NULL OR id = p_picklist_id)
    ORDER BY id
    FOR UPDATE;

    PERFORM 1
    FROM public.deliveries d
    JOIN public.picklists pl ON pl.id = d.picklist_id
    WHERE pl.route_id = p_route_id
      AND (p_picklist_id IS NULL OR pl.id = p_picklist_id)
    ORDER BY d.id
    FOR UPDATE;

    IF p_picklist_id IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM public.picklists WHERE id = p_picklist_id AND route_id = p_route_id
    ) THEN
        RAISE EXCEPTION 'Picklist % does not belong to route %.', p_picklist_id, p_route_id;
    END IF;

    -- Protect reconciliation workflows: do not bypass pending_reconciliation discrepancies
    SELECT COUNT(*) INTO v_discrepancy_count
    FROM public.picklists
    WHERE route_id = p_route_id
      AND (p_picklist_id IS NULL OR id = p_picklist_id)
      AND (
          status = 'pending_reconciliation'
          OR COALESCE(financial_reconciliation_status, 'pending') = 'discrepancy'
      );

    IF v_discrepancy_count > 0 THEN
        RAISE EXCEPTION 'Route % has % picklist(s) awaiting Admin reconciliation approval. Authorize or resolve discrepancies before marking complete.',
            v_route.name, v_discrepancy_count;
    END IF;

    SELECT COUNT(*) INTO v_open_picklists_count
    FROM public.picklists
    WHERE route_id = p_route_id
      AND (p_picklist_id IS NULL OR id = p_picklist_id)
      AND status <> 'completed';

    -- Pure idempotency: if already completed and no open target picklists remain, return without mutating anything
    IF (p_picklist_id IS NOT NULL AND v_open_picklists_count = 0)
       OR (p_picklist_id IS NULL AND v_route.status = 'completed' AND v_open_picklists_count = 0) THEN
        SELECT COALESCE(SUM(pay.amount), 0) INTO v_total_cash
        FROM public.payments pay
        JOIN public.picklists pl ON pl.id = COALESCE(pay.collected_picklist_id, pay.picklist_id)
        WHERE pl.route_id = p_route_id
          AND (p_picklist_id IS NULL OR pl.id = p_picklist_id)
          AND pay.payment_mode = 'cash'
          AND public._is_payment_realized(pay.payment_mode, pay.status, pay.verification_status);

        RETURN jsonb_build_object(
            'success', true,
            'already_completed', true,
            'route_id', p_route_id,
            'closed_picklists', 0,
            'total_cash', v_total_cash
        );
    END IF;

    SELECT COUNT(*) INTO v_unfinished_count
    FROM public.deliveries d
    JOIN public.picklists pl ON pl.id = d.picklist_id
    WHERE pl.route_id = p_route_id
      AND (p_picklist_id IS NULL OR pl.id = p_picklist_id)
      AND pl.status <> 'completed'
      AND d.status IN ('pending', 'out_for_delivery');

    IF v_unfinished_count > 0 THEN
        RAISE EXCEPTION '% pending delivery/deliveries remain on %. Complete each bill explicitly (or mark refused/credit) before closing the route.',
            v_unfinished_count, v_route.name;
    END IF;

    UPDATE public.picklists
    SET status = 'completed',
        completed_at = COALESCE(completed_at, now()),
        updated_at = now()
    WHERE route_id = p_route_id
      AND (p_picklist_id IS NULL OR id = p_picklist_id)
      AND status <> 'completed';

    GET DIAGNOSTICS v_closed_picklists = ROW_COUNT;

    SELECT COUNT(*) INTO v_remaining_open
    FROM public.picklists
    WHERE route_id = p_route_id
      AND status <> 'completed';

    IF v_remaining_open = 0 AND v_route.status <> 'completed' THEN
        UPDATE public.routes
        SET status = 'completed',
            updated_at = now()
        WHERE id = p_route_id;
    END IF;

    SELECT COALESCE(SUM(pay.amount), 0) INTO v_total_cash
    FROM public.payments pay
    JOIN public.picklists pl ON pl.id = COALESCE(pay.collected_picklist_id, pay.picklist_id)
    WHERE pl.route_id = p_route_id
      AND (p_picklist_id IS NULL OR pl.id = p_picklist_id)
      AND pay.payment_mode = 'cash'
      AND public._is_payment_realized(pay.payment_mode, pay.status, pay.verification_status);

    PERFORM public.log_system_event(
        COALESCE(v_actor_uid::text, 'admin'),
        'Admin/Master',
        'master',
        'routes',
        'admin_complete_route',
        'success',
        'Route ' || v_route.name || ' (' || v_route.code || ') marked complete. Closed picklists: ' || v_closed_picklists || '.',
        'route',
        p_route_id::text
    );

    RETURN jsonb_build_object(
        'success', true,
        'already_completed', false,
        'route_id', p_route_id,
        'closed_picklists', v_closed_picklists,
        'total_cash', v_total_cash
    );
END;
$$;

REVOKE ALL ON FUNCTION public.admin_complete_route(UUID, UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_complete_route(UUID, UUID) TO authenticated, service_role;

-- ── 4. Mandatory Admin Approval for Worker-Recorded Cash Payments (Issue 4) ──

CREATE OR REPLACE FUNCTION public._is_payment_realized(
    p_mode text,
    p_status text,
    p_verif_status text
)
RETURNS BOOLEAN
LANGUAGE sql
IMMUTABLE
AS $$
    SELECT CASE
        WHEN p_mode = 'cash' AND p_status IN ('collected', 'cleared')
             AND COALESCE(p_verif_status, 'not_required') NOT IN ('pending_verification', 'rejected') THEN true
        WHEN p_mode = 'cheque' AND p_status = 'cleared' THEN true
        WHEN p_mode = 'upi' AND p_status IN ('cleared', 'collected')
             AND COALESCE(p_verif_status, 'not_required') NOT IN ('pending_verification', 'rejected') THEN true
        ELSE false
    END;
$$;

CREATE OR REPLACE FUNCTION public._is_payment_pending_settlement(
    p_mode text,
    p_status text,
    p_verif_status text
)
RETURNS BOOLEAN
LANGUAGE sql
IMMUTABLE
AS $$
    SELECT CASE
        WHEN p_mode = 'cash' AND (p_status = 'pending' OR COALESCE(p_verif_status, 'not_required') = 'pending_verification')
             AND p_status NOT IN ('reversed', 'bounced', 'cancelled', 'rejected')
             AND COALESCE(p_verif_status, 'not_required') <> 'rejected' THEN true
        WHEN p_mode = 'cheque' AND p_status = 'pending' THEN true
        WHEN p_mode = 'upi' AND p_status = 'pending' AND COALESCE(p_verif_status, 'pending_verification') = 'pending_verification' THEN true
        ELSE false
    END;
$$;

CREATE OR REPLACE FUNCTION public._assert_worker_payment_mutable(p_payment_id uuid)
RETURNS public.payments
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'auth', 'pg_temp'
AS $function$
DECLARE
    v_uid uuid;
    v_is_admin boolean := false;
    v_current_worker uuid;
    v_payment public.payments%ROWTYPE;
    v_del_picklist_id uuid;
    v_pl_id uuid;
    v_pl_rec record;
BEGIN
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

    SELECT * INTO v_payment
    FROM public.payments
    WHERE id = p_payment_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Payment % not found.', p_payment_id;
    END IF;

    IF NOT v_is_admin THEN
        IF v_current_worker IS NULL THEN
            RAISE EXCEPTION 'Unauthorized: Worker profile not linked.' USING ERRCODE = '42501';
        END IF;

        IF v_payment.received_by_worker_id IS DISTINCT FROM v_current_worker
           AND v_payment.worker_id IS DISTINCT FROM v_current_worker THEN
            RAISE EXCEPTION 'Unauthorized: You may only modify payments that you recorded.' USING ERRCODE = '42501';
        END IF;

        IF v_payment.recorded_by_user_id IS NOT NULL AND v_payment.recorded_by_user_id IS DISTINCT FROM v_uid THEN
            IF COALESCE(v_payment.recorded_by_role, 'worker') IN ('owner', 'admin', 'master') THEN
                RAISE EXCEPTION 'Unauthorized: Admin-recorded office collections require Admin intervention.'
                    USING ERRCODE = '42501';
            END IF;
        END IF;
    END IF;

    IF v_payment.status IN ('reversed', 'cancelled', 'rejected', 'bounced') THEN
        RAISE EXCEPTION 'Payment cannot be modified because its status is %.', v_payment.status
            USING ERRCODE = '42501';
    END IF;

    IF v_payment.payment_mode = 'cash' AND COALESCE(v_payment.verification_status, 'not_required') = 'verified' THEN
        RAISE EXCEPTION 'Cannot modify an Admin-approved cash payment. Admin intervention required.'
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
        WHERE id = v_pl_id
        FOR UPDATE;

        IF FOUND AND (
            v_pl_rec.status IN ('completed', 'pending_reconciliation')
            OR COALESCE(v_pl_rec.financial_reconciliation_status, 'pending') IN ('reconciled', 'discrepancy', 'closed')
        ) THEN
            RAISE EXCEPTION 'Route % is already submitted/reconciled (%). Admin intervention required.',
                COALESCE(v_pl_rec.picklist_number, v_pl_id::text), v_pl_rec.status
                USING ERRCODE = '42501';
        END IF;
    END LOOP;

    RETURN v_payment;
END;
$function$;

REVOKE ALL ON FUNCTION public._assert_worker_payment_mutable(uuid) FROM PUBLIC, anon, authenticated;

-- Explicit CREATE OR REPLACE for record_party_payment_with_ledger (based on deployed baseline)
CREATE OR REPLACE FUNCTION public.record_party_payment_with_ledger(
    p_party_id uuid,
    p_amount numeric,
    p_payment_mode text,
    p_worker_id uuid DEFAULT NULL::uuid,
    p_invoice_id uuid DEFAULT NULL::uuid,
    p_delivery_id uuid DEFAULT NULL::uuid,
    p_picklist_id uuid DEFAULT NULL::uuid,
    p_route_id uuid DEFAULT NULL::uuid,
    p_reference_number text DEFAULT NULL::text,
    p_cheque_number text DEFAULT NULL::text,
    p_cheque_date date DEFAULT NULL::date,
    p_cheque_bank text DEFAULT NULL::text,
    p_notes text DEFAULT NULL::text,
    p_payment_date date DEFAULT CURRENT_DATE,
    p_idempotency_key text DEFAULT NULL::text,
    p_collection_scope text DEFAULT NULL::text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
    v_actor_uid uuid;
    v_actor_role text;
    v_current_worker uuid;
    v_is_admin boolean := false;
    v_is_worker boolean := false;

    v_pre_del record;
    v_pre_inv record;
    v_pre_pl_worker_id uuid := NULL;
    v_party record;
    v_picklist record;
    v_invoice record;
    v_delivery record;

    v_lock_picklist_id uuid := p_picklist_id;
    v_lock_invoice_id uuid := p_invoice_id;
    v_resolved_picklist_id uuid;
    v_resolved_route_id uuid;
    v_resolved_invoice_id uuid;
    v_assigned_worker_id uuid;
    v_received_by_worker_id uuid;
    v_collected_picklist_id uuid;
    v_collected_route_id uuid;
    v_resolved_scope text;

    v_effective_payment_date date := COALESCE(p_payment_date, CURRENT_DATE);
    v_trimmed_idemp text := NULLIF(trim(COALESCE(p_idempotency_key, '')), '');
    v_trimmed_ref text := NULLIF(trim(COALESCE(p_reference_number, '')), '');
    v_trimmed_chq text := NULLIF(trim(COALESCE(p_cheque_number, '')), '');
    v_payload_hash text;
    v_existing_payment record;

    v_status text;
    v_verification_status text;
    v_alloc_status text;
    v_payment_id uuid;

    v_cap numeric(12, 2) := 0;
    v_existing_active numeric(12, 2) := 0;
    v_inv_cap numeric(12, 2) := 0;
    v_inv_active numeric(12, 2) := 0;
    v_party_outstanding numeric(12, 2) := 0;
    v_party_pending_settlement numeric(12, 2) := 0;
    v_effective_due numeric(12, 2) := 0;
    v_ledger_delta numeric(12, 2) := 0;
    v_new_outstanding numeric(12, 2) := 0;
BEGIN
    IF auth.role() = 'service_role' THEN
        v_is_admin := true;
        v_actor_role := 'service_role';
    ELSIF auth.uid() IS NULL THEN
        RAISE EXCEPTION 'Unauthorized: Authentication required' USING ERRCODE = '42501';
    ELSE
        v_actor_uid := auth.uid();
        v_is_admin := public.is_current_user_admin_or_master();
        v_is_worker := public.is_current_user_worker();
        IF NOT v_is_admin AND NOT v_is_worker THEN
            RAISE EXCEPTION 'Unauthorized' USING ERRCODE = '42501';
        END IF;
        v_actor_role := public.get_current_app_role();
        v_current_worker := public.get_current_worker_id();
    END IF;

    IF p_party_id IS NULL THEN
        RAISE EXCEPTION 'Party ID is required';
    END IF;
    IF p_amount IS NULL OR p_amount <= 0 THEN
        RAISE EXCEPTION 'Payment amount must be greater than zero';
    END IF;
    IF p_payment_mode = 'credit' THEN
        RAISE EXCEPTION 'Credit/Udhari is an unpaid receivable and cannot be recorded as a collected payment.';
    END IF;
    IF p_payment_mode NOT IN ('cash', 'upi', 'cheque') THEN
        RAISE EXCEPTION 'Invalid payment mode: %', p_payment_mode;
    END IF;
    IF p_payment_mode = 'upi' AND v_trimmed_ref IS NULL THEN
        RAISE EXCEPTION 'UPI reference number / UTR is required for online/UPI payments';
    END IF;
    IF p_payment_mode = 'cheque' AND v_trimmed_chq IS NULL THEN
        RAISE EXCEPTION 'Cheque number is required for cheque payments';
    END IF;

    IF v_is_worker AND p_worker_id IS NOT NULL AND p_worker_id IS DISTINCT FROM v_current_worker THEN
        RAISE EXCEPTION 'Unauthorized: Worker cannot impersonate another worker (%)' , p_worker_id USING ERRCODE = '42501';
    END IF;
    IF p_worker_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.workers WHERE id = p_worker_id) THEN
        RAISE EXCEPTION 'Worker % not found', p_worker_id;
    END IF;

    IF p_delivery_id IS NOT NULL THEN
        SELECT id, party_id, picklist_id, invoice_id, worker_id, status
        INTO v_pre_del
        FROM public.deliveries
        WHERE id = p_delivery_id;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'Delivery % not found', p_delivery_id;
        END IF;
        v_lock_picklist_id := COALESCE(v_pre_del.picklist_id, p_picklist_id);
        v_lock_invoice_id := COALESCE(v_pre_del.invoice_id, p_invoice_id);
    ELSIF p_invoice_id IS NOT NULL THEN
        SELECT id, picklist_id, party_id INTO v_pre_inv
        FROM public.invoices
        WHERE id = p_invoice_id;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'Invoice % not found', p_invoice_id;
        END IF;
        v_lock_picklist_id := COALESCE(v_pre_inv.picklist_id, p_picklist_id);
    END IF;

    IF v_is_worker THEN
        IF p_delivery_id IS NOT NULL THEN
            IF v_lock_picklist_id IS NOT NULL THEN
                SELECT worker_id INTO v_pre_pl_worker_id FROM public.picklists WHERE id = v_lock_picklist_id;
            END IF;
            IF v_pre_del.worker_id IS DISTINCT FROM v_current_worker
               AND (v_pre_pl_worker_id IS NULL OR v_pre_pl_worker_id IS DISTINCT FROM v_current_worker) THEN
                RAISE EXCEPTION 'Unauthorized: Delivery does not belong to authenticated worker.' USING ERRCODE = '42501';
            END IF;
        ELSIF v_lock_picklist_id IS NOT NULL THEN
            DECLARE
                v_pl_chk record;
            BEGIN
                SELECT id, worker_id, route_id, status INTO v_pl_chk FROM public.picklists WHERE id = v_lock_picklist_id;
                IF NOT FOUND OR v_pl_chk.worker_id IS DISTINCT FROM v_current_worker THEN
                    RAISE EXCEPTION 'Unauthorized: Picklist does not belong to authenticated worker.' USING ERRCODE = '42501';
                END IF;
                IF NOT EXISTS (
                    SELECT 1 FROM public.picklist_parties WHERE picklist_id = v_lock_picklist_id AND party_id = p_party_id
                ) AND NOT EXISTS (
                    SELECT 1 FROM public.deliveries WHERE picklist_id = v_lock_picklist_id AND party_id = p_party_id
                ) AND NOT EXISTS (
                    SELECT 1 FROM public.parties pt WHERE pt.id = p_party_id AND pt.route_id = v_pl_chk.route_id
                ) THEN
                    RAISE EXCEPTION 'Unauthorized: Party % does not belong to assigned picklist/route.' , p_party_id USING ERRCODE = '42501';
                END IF;
            END;
        ELSIF p_route_id IS NOT NULL THEN
            IF NOT EXISTS (
                SELECT 1 FROM public.routes WHERE id = p_route_id AND assigned_worker_id = v_current_worker
            ) THEN
                RAISE EXCEPTION 'Unauthorized: Route does not belong to authenticated worker.' USING ERRCODE = '42501';
            END IF;
            IF NOT EXISTS (
                SELECT 1 FROM public.parties WHERE id = p_party_id AND route_id = p_route_id
            ) THEN
                RAISE EXCEPTION 'Unauthorized: Party % does not belong to route %.', p_party_id, p_route_id USING ERRCODE = '42501';
            END IF;
        ELSE
            RAISE EXCEPTION 'Unauthorized: Workers may only record payments against assigned deliveries, active picklists, or assigned routes.' USING ERRCODE = '42501';
        END IF;
    END IF;

    v_payload_hash := md5(concat_ws('|',
        p_party_id::text,
        ROUND(p_amount, 2)::text,
        p_payment_mode,
        COALESCE(p_delivery_id::text, ''),
        COALESCE(p_invoice_id::text, ''),
        upper(COALESCE(v_trimmed_ref, '')),
        upper(COALESCE(v_trimmed_chq, ''))
    ));

    IF v_trimmed_idemp IS NOT NULL THEN
        PERFORM pg_advisory_xact_lock(hashtext('idemp:' || v_trimmed_idemp));
        SELECT * INTO v_existing_payment
        FROM public.payments
        WHERE idempotency_key = v_trimmed_idemp;

        IF FOUND THEN
            IF v_existing_payment.payload_hash IS NOT NULL AND v_existing_payment.payload_hash IS DISTINCT FROM v_payload_hash THEN
                RAISE EXCEPTION 'Idempotency key conflict: ""%"" was already used for a different payment request.', v_trimmed_idemp
                    USING ERRCODE = '23505';
            ELSIF v_existing_payment.payload_hash IS NULL AND (
                v_existing_payment.party_id IS DISTINCT FROM p_party_id
                OR ROUND(v_existing_payment.amount, 2) IS DISTINCT FROM ROUND(p_amount, 2)
                OR v_existing_payment.payment_mode IS DISTINCT FROM p_payment_mode
                OR v_existing_payment.delivery_id IS DISTINCT FROM p_delivery_id
                OR v_existing_payment.invoice_id IS DISTINCT FROM p_invoice_id
            ) THEN
                RAISE EXCEPTION 'Idempotency key conflict: ""%"" was already used with conflicting parameters.', v_trimmed_idemp
                    USING ERRCODE = '23505';
            END IF;

            RETURN jsonb_build_object(
                'success', true,
                'already_recorded', true,
                'payment_id', v_existing_payment.id,
                'party_id', v_existing_payment.party_id,
                'delivery_id', v_existing_payment.delivery_id,
                'invoice_id', v_existing_payment.invoice_id,
                'picklist_id', v_existing_payment.picklist_id,
                'route_id', v_existing_payment.route_id,
                'worker_id', v_existing_payment.worker_id,
                'received_by_worker_id', v_existing_payment.received_by_worker_id,
                'amount', v_existing_payment.amount,
                'payment_mode', v_existing_payment.payment_mode,
                'status', v_existing_payment.status,
                'verification_status', v_existing_payment.verification_status,
                'collection_scope', v_existing_payment.collection_scope
            );
        END IF;
    END IF;

    IF p_payment_mode = 'upi' THEN
        PERFORM pg_advisory_xact_lock(hashtext('upi:' || upper(v_trimmed_ref)));
        IF EXISTS (
            SELECT 1 FROM public.payments
            WHERE payment_mode = 'upi'
              AND upper(trim(reference_number)) = upper(v_trimmed_ref)
              AND status NOT IN ('reversed', 'bounced', 'cancelled', 'rejected')
        ) THEN
            RAISE EXCEPTION 'Duplicate UPI reference number %: already recorded in system', v_trimmed_ref;
        END IF;
    ELSIF p_payment_mode = 'cheque' THEN
        PERFORM pg_advisory_xact_lock(hashtext('chq:' || p_party_id::text || ':' || upper(v_trimmed_chq)));
        IF EXISTS (
            SELECT 1 FROM public.payments
            WHERE payment_mode = 'cheque'
              AND party_id = p_party_id
              AND upper(trim(cheque_number)) = upper(v_trimmed_chq)
              AND status IN ('pending', 'cleared')
        ) THEN
            RAISE EXCEPTION 'Duplicate cheque number % for this party: active cheque already exists', v_trimmed_chq;
        END IF;
    END IF;

    SELECT * INTO v_party FROM public.parties WHERE id = p_party_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Party % not found', p_party_id;
    END IF;

    IF v_lock_picklist_id IS NOT NULL THEN
        SELECT * INTO v_picklist FROM public.picklists WHERE id = v_lock_picklist_id FOR UPDATE;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'Picklist % not found', v_lock_picklist_id;
        END IF;
    END IF;

    IF v_lock_invoice_id IS NOT NULL THEN
        SELECT * INTO v_invoice FROM public.invoices WHERE id = v_lock_invoice_id FOR UPDATE;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'Invoice % not found', v_lock_invoice_id;
        END IF;
    END IF;

    IF p_delivery_id IS NOT NULL THEN
        SELECT * INTO v_delivery FROM public.deliveries WHERE id = p_delivery_id FOR UPDATE;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'Delivery % not found', p_delivery_id;
        END IF;
    END IF;

    IF p_delivery_id IS NOT NULL THEN
        IF v_delivery.status IN ('failed', 'cancelled', 'refused') THEN
            RAISE EXCEPTION 'Cannot record payment against a % delivery (%)', v_delivery.status, p_delivery_id;
        END IF;
        IF v_delivery.party_id IS DISTINCT FROM p_party_id THEN
            RAISE EXCEPTION 'Conflicting party_id %: delivery % belongs to party %', p_party_id, p_delivery_id, v_delivery.party_id;
        END IF;
        IF p_invoice_id IS NOT NULL AND v_delivery.invoice_id IS NOT NULL AND p_invoice_id IS DISTINCT FROM v_delivery.invoice_id THEN
            RAISE EXCEPTION 'Conflicting invoice_id %: delivery % is linked to invoice %', p_invoice_id, p_delivery_id, v_delivery.invoice_id;
        END IF;
        v_resolved_invoice_id := COALESCE(v_delivery.invoice_id, p_invoice_id);
        IF v_resolved_invoice_id IS NOT NULL AND v_invoice.party_id IS NOT NULL AND v_invoice.party_id IS DISTINCT FROM p_party_id THEN
            RAISE EXCEPTION 'Conflicting invoice_id %: belongs to party %', v_resolved_invoice_id, v_invoice.party_id;
        END IF;

        IF p_picklist_id IS NOT NULL AND v_delivery.picklist_id IS NOT NULL AND p_picklist_id IS DISTINCT FROM v_delivery.picklist_id THEN
            RAISE EXCEPTION 'Conflicting picklist_id %: delivery % belongs to picklist %', p_picklist_id, p_delivery_id, v_delivery.picklist_id;
        END IF;
        v_resolved_picklist_id := COALESCE(v_delivery.picklist_id, p_picklist_id);

        IF v_picklist.id IS NOT NULL AND p_route_id IS NOT NULL AND v_picklist.route_id IS NOT NULL AND p_route_id IS DISTINCT FROM v_picklist.route_id THEN
            RAISE EXCEPTION 'Conflicting route_id %: picklist % belongs to route %', p_route_id, v_resolved_picklist_id, v_picklist.route_id;
        END IF;
        v_resolved_route_id := COALESCE(v_picklist.route_id, p_route_id);

        IF v_is_worker AND v_picklist.id IS NOT NULL
           AND v_picklist.status IN ('completed', 'pending_reconciliation')
           AND COALESCE(p_collection_scope, '') <> 'prior_outstanding'
           AND COALESCE(v_delivery.delivery_date, v_picklist.date, v_delivery.delivered_at::date) >= v_effective_payment_date THEN
            RAISE EXCEPTION 'Route picklist % is already % and cannot accept same-day delivery collections.', v_picklist.picklist_number, v_picklist.status;
        END IF;

        v_assigned_worker_id := COALESCE(v_delivery.worker_id, v_picklist.worker_id, p_worker_id);

        v_cap := CASE
            WHEN v_delivery.status IN ('delivered', 'partial') THEN COALESCE(v_delivery.delivered_amount, 0)
            ELSE COALESCE(v_delivery.total_amount, 0)
        END;
        IF v_cap <= 0 THEN
            RAISE EXCEPTION 'Cannot record payment: delivery % has zero payable balance', p_delivery_id;
        END IF;

        WITH del_active AS (
            SELECT ipa.allocated_amount AS amt
            FROM public.invoice_payment_allocations ipa
            WHERE ipa.delivery_id = p_delivery_id
              AND ipa.allocation_status IN ('active', 'pending')
            UNION ALL
            SELECT pay.amount AS amt
            FROM public.payments pay
            WHERE pay.delivery_id = p_delivery_id
              AND (public._is_payment_realized(pay.payment_mode, pay.status, pay.verification_status)
                   OR public._is_payment_pending_settlement(pay.payment_mode, pay.status, pay.verification_status))
              AND NOT EXISTS (
                  SELECT 1 FROM public.invoice_payment_allocations ipa2 WHERE ipa2.payment_id = pay.id
              )
        )
        SELECT COALESCE(SUM(amt), 0) INTO v_existing_active FROM del_active;

        IF v_existing_active + p_amount > v_cap + 0.01 THEN
            RAISE EXCEPTION 'Overpayment rejected: payment ₹% plus active/pending delivery payments ₹% exceeds delivery payable ₹%',
                p_amount, v_existing_active, v_cap;
        END IF;

        IF v_resolved_invoice_id IS NOT NULL THEN
            SELECT COALESCE(SUM(
                CASE
                    WHEN d.status IN ('delivered', 'partial') THEN COALESCE(d.delivered_amount, 0)
                    WHEN d.status IN ('pending', 'out_for_delivery') THEN COALESCE(d.total_amount, 0)
                    ELSE 0
                END
            ), 0)
            INTO v_inv_cap
            FROM public.deliveries d
            WHERE d.invoice_id = v_resolved_invoice_id;

            WITH inv_active AS (
                SELECT ipa.allocated_amount AS amt
                FROM public.invoice_payment_allocations ipa
                WHERE ipa.invoice_id = v_resolved_invoice_id
                  AND ipa.allocation_status IN ('active', 'pending')
                UNION ALL
                SELECT pay.amount AS amt
                FROM public.payments pay
                WHERE (pay.invoice_id = v_resolved_invoice_id OR pay.delivery_id IN (SELECT d.id FROM public.deliveries d WHERE d.invoice_id = v_resolved_invoice_id))
                  AND (public._is_payment_realized(pay.payment_mode, pay.status, pay.verification_status)
                       OR public._is_payment_pending_settlement(pay.payment_mode, pay.status, pay.verification_status))
                  AND NOT EXISTS (
                      SELECT 1 FROM public.invoice_payment_allocations ipa2 WHERE ipa2.payment_id = pay.id
                  )
            )
            SELECT COALESCE(SUM(amt), 0) INTO v_inv_active FROM inv_active;

            IF v_inv_active + p_amount > v_inv_cap + 0.01 THEN
                RAISE EXCEPTION 'Invoice overpayment rejected: invoice payments ₹% + ₹% exceeds invoice payable ₹%',
                    v_inv_active, p_amount, v_inv_cap;
            END IF;
        END IF;

        IF p_collection_scope IN ('current_delivery', 'prior_outstanding', 'advance', 'unspecified') THEN
            v_resolved_scope := p_collection_scope;
        ELSIF (v_picklist.id IS NOT NULL AND v_picklist.status IN ('completed', 'pending_reconciliation'))
              OR COALESCE(v_delivery.delivery_date, v_picklist.date, v_delivery.delivered_at::date) < v_effective_payment_date THEN
            v_resolved_scope := 'prior_outstanding';
        ELSE
            v_resolved_scope := 'current_delivery';
        END IF;
    ELSE
        IF v_resolved_invoice_id IS NOT NULL OR p_invoice_id IS NOT NULL THEN
            v_resolved_invoice_id := p_invoice_id;
            IF v_invoice.party_id IS NOT NULL AND v_invoice.party_id IS DISTINCT FROM p_party_id THEN
                RAISE EXCEPTION 'Conflicting invoice_id %: belongs to party %, expected %', v_resolved_invoice_id, v_invoice.party_id, p_party_id;
            END IF;
            IF p_picklist_id IS NOT NULL AND v_invoice.picklist_id IS NOT NULL AND p_picklist_id IS DISTINCT FROM v_invoice.picklist_id THEN
                RAISE EXCEPTION 'Conflicting picklist_id %: invoice belongs to picklist %', p_picklist_id, v_invoice.picklist_id;
            END IF;
            v_resolved_picklist_id := COALESCE(v_invoice.picklist_id, p_picklist_id);

            IF v_resolved_picklist_id IS NOT NULL AND v_picklist.id IS NULL THEN
                SELECT * INTO v_picklist FROM public.picklists WHERE id = v_resolved_picklist_id FOR UPDATE;
            END IF;
        ELSE
            v_resolved_picklist_id := p_picklist_id;
        END IF;

        IF v_picklist.id IS NOT NULL THEN
            IF p_route_id IS NOT NULL AND v_picklist.route_id IS NOT NULL AND p_route_id IS DISTINCT FROM v_picklist.route_id THEN
                RAISE EXCEPTION 'Conflicting route_id %: picklist % belongs to route %', p_route_id, v_picklist.id, v_picklist.route_id;
            END IF;
            v_resolved_route_id := COALESCE(v_picklist.route_id, p_route_id);
            IF v_is_worker AND p_invoice_id IS NULL AND v_picklist.status IN ('completed', 'pending_reconciliation') THEN
                RAISE EXCEPTION 'Unauthorized: Workers cannot record standalone collections onto completed picklist %.', v_picklist.picklist_number;
            END IF;
        ELSIF p_route_id IS NOT NULL THEN
            IF NOT EXISTS (SELECT 1 FROM public.routes WHERE id = p_route_id) THEN
                RAISE EXCEPTION 'Route % not found', p_route_id;
            END IF;
            v_resolved_route_id := p_route_id;
        END IF;

        v_assigned_worker_id := COALESCE(v_picklist.worker_id, p_worker_id);

        IF v_resolved_invoice_id IS NOT NULL THEN
            IF EXISTS (SELECT 1 FROM public.deliveries d WHERE d.invoice_id = v_resolved_invoice_id) THEN
                SELECT COALESCE(SUM(
                    CASE
                        WHEN d.status IN ('delivered', 'partial') THEN COALESCE(d.delivered_amount, 0)
                        WHEN d.status IN ('pending', 'out_for_delivery') THEN COALESCE(d.total_amount, 0)
                        ELSE 0
                    END
                ), 0)
                INTO v_inv_cap
                FROM public.deliveries d
                WHERE d.invoice_id = v_resolved_invoice_id;
            ELSE
                v_inv_cap := COALESCE(v_invoice.net_amount, v_invoice.total_amount, 0);
            END IF;

            IF v_inv_cap <= 0 THEN
                RAISE EXCEPTION 'Invoice % has zero payable balance', v_resolved_invoice_id;
            END IF;

            WITH inv_active AS (
                SELECT ipa.allocated_amount AS amt
                FROM public.invoice_payment_allocations ipa
                WHERE ipa.invoice_id = v_resolved_invoice_id
                  AND ipa.allocation_status IN ('active', 'pending')
                UNION ALL
                SELECT pay.amount AS amt
                FROM public.payments pay
                WHERE (pay.invoice_id = v_resolved_invoice_id OR pay.delivery_id IN (SELECT d.id FROM public.deliveries d WHERE d.invoice_id = v_resolved_invoice_id))
                  AND (public._is_payment_realized(pay.payment_mode, pay.status, pay.verification_status)
                       OR public._is_payment_pending_settlement(pay.payment_mode, pay.status, pay.verification_status))
                  AND NOT EXISTS (
                      SELECT 1 FROM public.invoice_payment_allocations ipa2 WHERE ipa2.payment_id = pay.id
                  )
            )
            SELECT COALESCE(SUM(amt), 0) INTO v_inv_active FROM inv_active;

            IF v_inv_active + p_amount > v_inv_cap + 0.01 THEN
                RAISE EXCEPTION 'Invoice overpayment rejected: active/pending ₹% + ₹% exceeds invoice payable ₹%',
                    v_inv_active, p_amount, v_inv_cap;
            END IF;
            v_resolved_scope := COALESCE(p_collection_scope, 'prior_outstanding');
        ELSE
            v_party_outstanding := CASE
                WHEN public._party_has_incomplete_ledger(p_party_id) THEN COALESCE(v_party.outstanding_amount, 0)
                ELSE public._compute_party_outstanding_internal(p_party_id)
            END;

            SELECT COALESCE(SUM(amount), 0)
            INTO v_party_pending_settlement
            FROM public.payments
            WHERE party_id = p_party_id
              AND public._is_payment_pending_settlement(payment_mode, status, verification_status);

            v_effective_due := GREATEST(0, v_party_outstanding - v_party_pending_settlement);

            IF p_collection_scope = 'advance' THEN
                v_resolved_scope := 'advance';
            ELSE
                IF p_amount > v_effective_due + 0.01 THEN
                    RAISE EXCEPTION 'Overpayment rejected: payment ₹% exceeds collectable party balance ₹% (outstanding ₹%, pending settlements ₹%)',
                        p_amount, v_effective_due, v_party_outstanding, v_party_pending_settlement;
                END IF;
                v_resolved_scope := COALESCE(p_collection_scope, 'prior_outstanding');
            END IF;
        END IF;
    END IF;

    v_received_by_worker_id := CASE
        WHEN v_is_worker THEN v_current_worker
        ELSE p_worker_id
    END;

    IF v_resolved_scope = 'prior_outstanding' AND (v_picklist.id IS NULL OR v_picklist.status IN ('completed', 'pending_reconciliation')) THEN
        v_collected_picklist_id := NULL;
        v_collected_route_id := v_resolved_route_id;
    ELSE
        v_collected_picklist_id := v_resolved_picklist_id;
        v_collected_route_id := v_resolved_route_id;
    END IF;

    -- 7. Payment state assignment: Admin cash clears immediately; Worker cash, UPI & Cheque await Admin approval/clearing
    IF p_payment_mode = 'cash' THEN
        IF v_is_admin THEN
            v_status := 'collected';
            v_verification_status := 'not_required';
            v_alloc_status := 'active';
        ELSE
            v_status := 'pending';
            v_verification_status := 'pending_verification';
            v_alloc_status := 'pending';
        END IF;
    ELSIF p_payment_mode = 'upi' THEN
        v_status := 'pending';
        v_verification_status := 'pending_verification';
        v_alloc_status := 'pending';
    ELSE -- cheque
        v_status := 'pending';
        v_verification_status := 'not_required';
        v_alloc_status := 'pending';
    END IF;

    INSERT INTO public.payments (
        party_id, invoice_id, delivery_id, picklist_id, route_id,
        collected_picklist_id, collected_route_id,
        worker_id, received_by_worker_id, recorded_by_user_id, recorded_by_role,
        amount, payment_mode, reference_number, cheque_number, cheque_date, cheque_bank,
        notes, payment_date, status, verification_status, collection_scope, idempotency_key, payload_hash
    ) VALUES (
        p_party_id, v_resolved_invoice_id, p_delivery_id, v_resolved_picklist_id, v_resolved_route_id,
        v_collected_picklist_id, v_collected_route_id,
        v_assigned_worker_id, v_received_by_worker_id, v_actor_uid, v_actor_role,
        ROUND(p_amount, 2), p_payment_mode, v_trimmed_ref, v_trimmed_chq, p_cheque_date, NULLIF(trim(COALESCE(p_cheque_bank, '')), ''),
        p_notes, v_effective_payment_date, v_status, v_verification_status, v_resolved_scope,
        v_trimmed_idemp, v_payload_hash
    )
    RETURNING id INTO v_payment_id;

    PERFORM public._allocate_payment_to_invoice(
        v_payment_id,
        v_resolved_invoice_id,
        p_delivery_id,
        ROUND(p_amount, 2),
        v_alloc_status
    );

    -- 10. Post ledger credit ONLY for immediate Admin-realized cash (Worker cash, UPI & cheque await approval/verify/clear)
    IF p_payment_mode = 'cash' AND v_status = 'collected' THEN
        INSERT INTO public.party_financial_ledger (
            party_id, invoice_id, delivery_id, payment_id, picklist_id, route_id,
            entry_type, amount, direction, status, reference_id, notes, created_by, idempotency_key
        ) VALUES (
            p_party_id, v_resolved_invoice_id, p_delivery_id, v_payment_id, v_resolved_picklist_id, v_resolved_route_id,
            'payment', ROUND(p_amount, 2), 'credit', 'valid',
            'DIR_PMT:' || v_payment_id::text,
            'Cash payment recorded (' || v_resolved_scope || ')' || COALESCE(' — ' || p_notes, ''),
            COALESCE(v_actor_uid::text, v_received_by_worker_id::text, v_assigned_worker_id::text, 'admin'),
            'pfl_pay:' || v_payment_id::text
        ) ON CONFLICT (idempotency_key) DO NOTHING;

        v_ledger_delta := -ROUND(p_amount, 2);
    END IF;

    PERFORM public._recompute_financial_aggregates(p_delivery_id, v_resolved_invoice_id, v_resolved_picklist_id);
    v_new_outstanding := public._apply_party_balance_update(p_party_id, v_ledger_delta);

    PERFORM public.log_system_event(
        COALESCE(v_actor_uid::text, v_received_by_worker_id::text, 'admin'),
        CASE WHEN v_is_admin THEN 'Admin/Master' ELSE 'Worker' END,
        CASE WHEN v_is_admin THEN COALESCE(v_actor_role, 'master') ELSE 'worker' END,
        'financial',
        'payment_recorded',
        'success',
        'Payment ₹' || ROUND(p_amount, 2) || ' (' || p_payment_mode || ', status=' || v_status || ', verif=' || v_verification_status || ', scope=' || v_resolved_scope || ') for party ' || p_party_id || '. Outstanding: ₹' || v_new_outstanding,
        'payment',
        v_payment_id::text
    );

    RETURN jsonb_build_object(
        'success', true,
        'payment_id', v_payment_id,
        'party_id', p_party_id,
        'delivery_id', p_delivery_id,
        'invoice_id', v_resolved_invoice_id,
        'picklist_id', v_resolved_picklist_id,
        'route_id', v_resolved_route_id,
        'worker_id', v_assigned_worker_id,
        'received_by_worker_id', v_received_by_worker_id,
        'recorded_by_user_id', v_actor_uid,
        'recorded_by_role', v_actor_role,
        'amount', ROUND(p_amount, 2),
        'payment_mode', p_payment_mode,
        'status', v_status,
        'verification_status', v_verification_status,
        'collection_scope', v_resolved_scope,
        'party_outstanding', v_new_outstanding
    );
END;
$function$;

-- Explicit CREATE OR REPLACE for complete_delivery_with_ledger (based on deployed baseline)
CREATE OR REPLACE FUNCTION public.complete_delivery_with_ledger(
    p_delivery_id uuid,
    p_worker_id uuid,
    p_items jsonb,
    p_payment_mode text DEFAULT 'cash'::text,
    p_payment_amount numeric DEFAULT 0,
    p_reference_number text DEFAULT NULL::text,
    p_cheque_number text DEFAULT NULL::text,
    p_cheque_date date DEFAULT NULL::date,
    p_cheque_bank text DEFAULT NULL::text,
    p_notes text DEFAULT NULL::text,
    p_payments jsonb DEFAULT NULL::jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
    v_actor_uid uuid;
    v_actor_role text;
    v_current_worker uuid;
    v_is_admin boolean := false;
    v_is_worker boolean := false;

    v_pre_del record;
    v_delivery record;
    v_picklist record;
    v_invoice record;
    v_item record;
    v_item_input jsonb;
    v_item_id uuid;
    v_seen_item_ids uuid[] := '{}';
    v_del_qty numeric;
    v_del_free numeric;
    v_ret_qty numeric;
    v_ret_free numeric;
    v_dam_qty numeric;
    v_dam_free numeric;
    v_phys_del numeric;
    v_phys_dam numeric;
    v_item_rate numeric;
    v_inv_item_amt numeric;
    v_item_ordered_net numeric;
    v_line_del_net numeric;
    v_veh_stock numeric;
    v_item_count integer;
    v_input_count integer;
    v_ordered_items_sum numeric := 0;
    v_delivered_items_sum numeric := 0;
    v_authoritative_total numeric := 0;
    v_final_delivered_amount numeric := 0;
    v_all_delivered boolean := true;
    v_all_commercial_delivered boolean := true;
    v_all_zero boolean := true;
    v_final_status text;

    v_existing_del_covered numeric(12, 2) := 0;
    v_existing_inv_covered numeric(12, 2) := 0;
    v_inv_total_billable numeric(12, 2) := 0;
    v_pay_item jsonb;
    v_pay_mode text;
    v_pay_amt numeric;
    v_pay_ref text;
    v_pay_chk_num text;
    v_pay_chk_date date;
    v_pay_chk_bank text;
    v_pay_notes text;
    v_pay_status text;
    v_pay_verif_status text;
    v_pay_alloc_status text;
    v_real_payment_count integer := 0;
    v_last_real_mode text := NULL;
    v_new_real_total numeric := 0;
    v_split_credit_total numeric := 0;
    v_credit_line_count integer := 0;
    v_is_explicit_credit boolean := false;
    v_remaining_after_real numeric := 0;
    v_payment_id uuid;
    v_idx integer := 0;
    v_assigned_worker_id uuid;
    v_received_by_worker_id uuid;
    v_effective_delivery_date date;
    v_settled_collected numeric := 0;
    v_ledger_delta numeric(12, 2) := 0;
    v_new_outstanding numeric(12, 2) := 0;
    v_sale_inserted boolean := false;
    v_unresolved_sku_deferred boolean := false;
BEGIN
    IF auth.role() = 'service_role' THEN
        v_is_admin := true;
        v_actor_role := 'service_role';
    ELSIF auth.uid() IS NULL THEN
        RAISE EXCEPTION 'Unauthorized: Authentication required' USING ERRCODE = '42501';
    ELSE
        v_actor_uid := auth.uid();
        v_is_admin := public.is_current_user_admin_or_master();
        v_is_worker := public.is_current_user_worker();
        IF NOT v_is_admin AND NOT v_is_worker THEN
            RAISE EXCEPTION 'Unauthorized' USING ERRCODE = '42501';
        END IF;
        v_actor_role := public.get_current_app_role();
        v_current_worker := public.get_current_worker_id();
    END IF;

    SELECT id, party_id, picklist_id, invoice_id, worker_id
    INTO v_pre_del
    FROM public.deliveries
    WHERE id = p_delivery_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Delivery % not found', p_delivery_id;
    END IF;

    PERFORM 1 FROM public.parties WHERE id = v_pre_del.party_id FOR UPDATE;

    IF v_pre_del.picklist_id IS NOT NULL THEN
        SELECT * INTO v_picklist FROM public.picklists WHERE id = v_pre_del.picklist_id FOR UPDATE;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'Picklist % for delivery % not found', v_pre_del.picklist_id, p_delivery_id;
        END IF;
    ELSE
        RAISE EXCEPTION 'Picklist linkage is required to complete delivery %', p_delivery_id;
    END IF;

    IF v_pre_del.invoice_id IS NOT NULL THEN
        SELECT * INTO v_invoice FROM public.invoices WHERE id = v_pre_del.invoice_id FOR UPDATE;
    END IF;

    SELECT * INTO v_delivery FROM public.deliveries WHERE id = p_delivery_id FOR UPDATE;

    IF v_is_worker THEN
        IF v_delivery.worker_id IS DISTINCT FROM v_current_worker
           AND v_picklist.worker_id IS DISTINCT FROM v_current_worker THEN
            RAISE EXCEPTION 'Unauthorized: Authenticated worker % is not assigned to delivery %', v_current_worker, p_delivery_id USING ERRCODE = '42501';
        END IF;
        IF v_picklist.status = 'completed' OR v_picklist.financial_reconciliation_status IN ('reconciled', 'discrepancy') THEN
            RAISE EXCEPTION 'Unauthorized: Route picklist % is already closed (%).', v_picklist.picklist_number, v_picklist.status USING ERRCODE = '42501';
        END IF;
    END IF;

    IF v_delivery.status IN ('delivered', 'partial', 'refused', 'failed', 'cancelled') THEN
        RETURN jsonb_build_object(
            'success', true,
            'already_completed', true,
            'delivery_id', p_delivery_id,
            'status', v_delivery.status,
            'delivered_amount', v_delivery.delivered_amount,
            'collected_amount', v_delivery.collected_amount,
            'message', 'Delivery was already finalized'
        );
    END IF;

    v_assigned_worker_id := COALESCE(v_delivery.worker_id, v_picklist.worker_id, p_worker_id);
    v_received_by_worker_id := CASE
        WHEN v_is_worker THEN v_current_worker
        ELSE p_worker_id
    END;
    v_effective_delivery_date := COALESCE(v_delivery.delivery_date, v_picklist.date, CURRENT_DATE);

    v_authoritative_total := COALESCE(
        NULLIF(v_invoice.net_amount, 0),
        NULLIF(v_delivery.total_amount, 0),
        0
    );

    IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array' THEN
        RAISE EXCEPTION 'Delivery items array is required';
    END IF;

    SELECT count(*) INTO v_item_count FROM public.delivery_items WHERE delivery_id = p_delivery_id;
    v_input_count := jsonb_array_length(p_items);

    IF v_item_count <> v_input_count THEN
        RAISE EXCEPTION 'Item count mismatch: expected %, received %', v_item_count, v_input_count;
    END IF;

    IF v_item_count = 0 THEN
        IF v_authoritative_total > 0 THEN
            RAISE EXCEPTION 'Delivery % has total_amount ₹% but zero delivery_items; cannot complete without items.',
                p_delivery_id, v_authoritative_total;
        END IF;
        v_all_delivered := false;
        v_all_commercial_delivered := false;
        v_all_zero := true;
        v_final_status := 'refused';
        v_final_delivered_amount := 0;
    ELSE
        PERFORM 1 FROM public.delivery_items WHERE delivery_id = p_delivery_id ORDER BY id FOR UPDATE;

        FOR v_item_input IN SELECT * FROM jsonb_array_elements(p_items) LOOP
            v_item_id := (v_item_input->>'delivery_item_id')::uuid;
            IF v_item_id IS NULL THEN
                RAISE EXCEPTION 'delivery_item_id cannot be null';
            END IF;
            IF v_item_id = ANY(v_seen_item_ids) THEN
                RAISE EXCEPTION 'Duplicate delivery_item_id % submitted in p_items payload', v_item_id;
            END IF;
            v_seen_item_ids := array_append(v_seen_item_ids, v_item_id);

            v_del_qty := COALESCE((v_item_input->>'delivered_qty')::numeric, 0);
            v_del_free := COALESCE((v_item_input->>'delivered_free_qty')::numeric, 0);
            v_ret_qty := COALESCE((v_item_input->>'returned_qty')::numeric, 0);
            v_ret_free := COALESCE((v_item_input->>'returned_free_qty')::numeric, 0);
            v_dam_qty := COALESCE((v_item_input->>'damaged_qty')::numeric, 0);
            v_dam_free := COALESCE((v_item_input->>'damaged_free_qty')::numeric, 0);

            SELECT * INTO v_item
            FROM public.delivery_items
            WHERE id = v_item_id AND delivery_id = p_delivery_id;

            IF NOT FOUND THEN
                RAISE EXCEPTION 'Delivery item % not found for delivery %', v_item_id, p_delivery_id;
            END IF;

            IF v_del_qty < 0 OR v_del_free < 0 OR v_ret_qty < 0 OR v_ret_free < 0 OR v_dam_qty < 0 OR v_dam_free < 0 THEN
                RAISE EXCEPTION 'Negative quantity submitted for SKU %', v_item.sku;
            END IF;

            IF (v_del_qty + v_ret_qty + v_dam_qty) <> v_item.ordered_qty THEN
                RAISE EXCEPTION 'Commercial quantity mismatch for SKU %: delivered (%) + returned (%) + damaged (%) must equal ordered (%)',
                    v_item.sku, v_del_qty, v_ret_qty, v_dam_qty, v_item.ordered_qty;
            END IF;

            IF (v_del_free + v_ret_free + v_dam_free) <> v_item.free_quantity THEN
                RAISE EXCEPTION 'Free quantity mismatch for SKU %: delivered free (%) + returned free (%) + damaged free (%) must equal ordered free (%)',
                    v_item.sku, v_del_free, v_ret_free, v_dam_free, v_item.free_quantity;
            END IF;

            v_phys_del := v_del_qty + v_del_free;
            v_phys_dam := v_dam_qty + v_dam_free;
            v_item_rate := COALESCE(v_item.rate, 0);

            v_inv_item_amt := NULL;
            IF v_delivery.invoice_id IS NOT NULL THEN
                SELECT ii.amount INTO v_inv_item_amt
                FROM public.invoice_items ii
                WHERE ii.invoice_id = v_delivery.invoice_id
                  AND upper(trim(ii.sku)) = upper(trim(v_item.sku))
                  AND ii.quantity = v_item.ordered_qty
                ORDER BY ABS(COALESCE(ii.free_quantity, 0) - COALESCE(v_item.free_quantity, 0)) ASC
                LIMIT 1;
            END IF;

            v_item_ordered_net := CASE
                WHEN COALESCE(v_item.ordered_qty, 0) <= 0 THEN 0
                ELSE COALESCE(
                    NULLIF(v_item.ordered_amount, 0),
                    NULLIF(v_inv_item_amt, 0),
                    NULLIF(v_item.amount, 0),
                    ROUND(v_item.ordered_qty * v_item_rate, 2)
                )
            END;

            IF COALESCE(v_item.ordered_qty, 0) <= 0 OR v_del_qty <= 0 THEN
                v_line_del_net := 0;
            ELSIF v_del_qty = v_item.ordered_qty THEN
                v_line_del_net := ROUND(v_item_ordered_net, 2);
            ELSE
                v_line_del_net := ROUND(v_item_ordered_net * (v_del_qty / v_item.ordered_qty), 2);
            END IF;

            v_ordered_items_sum := v_ordered_items_sum + v_item_ordered_net;
            v_delivered_items_sum := v_delivered_items_sum + v_line_del_net;

            IF (v_phys_del > 0 OR v_phys_dam > 0) THEN
                IF v_item.product_id IS NULL THEN
                    IF v_delivery.invoice_id IS NULL AND (v_item.sku IS NULL OR trim(v_item.sku) = '') THEN
                        RAISE EXCEPTION 'Product identity unresolved: item % (%) lacks invoice & SKU identity.',
                            COALESCE(v_item.product_name, 'Unknown'), v_item_id;
                    END IF;
                    v_unresolved_sku_deferred := true;
                    IF NULLIF(trim(COALESCE(v_item.sku, '')), '') IS NOT NULL THEN
                        INSERT INTO public.unmapped_sku_exceptions (
                            sku, imported_product_name, source_type, source_reference, status, notes
                        ) VALUES (
                            trim(v_item.sku),
                            NULLIF(trim(COALESCE(v_item.product_name, '')), ''),
                            CASE WHEN v_delivery.invoice_id IS NOT NULL THEN 'bill' ELSE 'picklist' END,
                            COALESCE(v_picklist.picklist_number, p_delivery_id::text),
                            'unresolved',
                            'Encountered during delivery completion; financial settlement proceeded without fake stock movement.'
                        )
                        ON CONFLICT (sku) DO UPDATE
                            SET last_seen_at = now(),
                                imported_product_name = COALESCE(unmapped_sku_exceptions.imported_product_name, EXCLUDED.imported_product_name),
                                status = CASE WHEN unmapped_sku_exceptions.status = 'ignored' THEN 'unresolved' ELSE unmapped_sku_exceptions.status END;
                    END IF;
                ELSE
                    v_veh_stock := public.get_vehicle_stock(v_delivery.picklist_id, v_item.product_id);
                    IF v_veh_stock < (v_phys_del + v_phys_dam) THEN
                        INSERT INTO public.route_stock_exceptions (
                            picklist_id, route_id, worker_id, product_id, sku, product_name,
                            required_quantity, recorded_warehouse_stock, shortage_quantity, status, notes
                        ) VALUES (
                            v_delivery.picklist_id, v_picklist.route_id, v_assigned_worker_id,
                            v_item.product_id, v_item.sku, v_item.product_name,
                            (v_phys_del + v_phys_dam), v_veh_stock, (v_phys_del + v_phys_dam) - v_veh_stock,
                            'open', 'Stock shortage detected during delivery completion. Non-blocking operational exception recorded.'
                        );
                    END IF;
                END IF;
            END IF;

            IF v_item.product_id IS NOT NULL AND v_phys_del > 0 THEN
                INSERT INTO public.inventory_movements (
                    product_id, sku, movement_type, quantity, direction,
                    from_location, to_location, picklist_id, route_id, delivery_id,
                    party_id, worker_id, reference_number, notes, idempotency_key
                ) VALUES (
                    v_item.product_id, v_item.sku, 'delivery_fulfilled', v_phys_del, 'out',
                    'vehicle', 'customer', v_delivery.picklist_id, v_picklist.route_id, p_delivery_id,
                    v_delivery.party_id, v_assigned_worker_id, 'DEL:' || p_delivery_id::text,
                    'Delivered to customer: ' || v_item.sku,
                    'del-mov:' || p_delivery_id::text || ':' || v_item_id::text || ':del'
                ) ON CONFLICT (idempotency_key) DO NOTHING;
            END IF;

            IF v_item.product_id IS NOT NULL AND v_phys_dam > 0 THEN
                INSERT INTO public.inventory_movements (
                    product_id, sku, movement_type, quantity, direction,
                    from_location, to_location, picklist_id, route_id, delivery_id,
                    party_id, worker_id, reference_number, notes, idempotency_key
                ) VALUES (
                    v_item.product_id, v_item.sku, 'damaged_transit', v_phys_dam, 'out',
                    'vehicle', 'damaged_quarantine', v_delivery.picklist_id, v_picklist.route_id, p_delivery_id,
                    v_delivery.party_id, v_assigned_worker_id, 'DEL:' || p_delivery_id::text,
                    'Damaged in transit: ' || v_item.sku,
                    'del-mov:' || p_delivery_id::text || ':' || v_item_id::text || ':dam'
                ) ON CONFLICT (idempotency_key) DO NOTHING;
            END IF;

            UPDATE public.delivery_items
            SET delivered_qty = v_del_qty,
                delivered_free_qty = v_del_free,
                returned_qty = v_ret_qty,
                returned_free_qty = v_ret_free,
                damaged_qty = v_dam_qty,
                damaged_free_qty = v_dam_free,
                ordered_amount = COALESCE(NULLIF(ordered_amount, 0), ROUND(v_item_ordered_net, 2)),
                amount = ROUND(v_line_del_net, 2)
            WHERE id = v_item_id;

            IF v_del_qty <> v_item.ordered_qty THEN
                v_all_commercial_delivered := false;
                v_all_delivered := false;
            ELSIF v_del_free <> v_item.free_quantity THEN
                v_all_delivered := false;
            END IF;
            IF v_phys_del > 0 THEN
                v_all_zero := false;
            END IF;
        END LOOP;

        IF EXISTS (
            SELECT 1 FROM public.delivery_items
            WHERE delivery_id = p_delivery_id AND NOT (id = ANY(v_seen_item_ids))
        ) THEN
            RAISE EXCEPTION 'Missing delivery_items in submission for delivery %', p_delivery_id;
        END IF;

        IF v_authoritative_total <= 0 THEN
            v_authoritative_total := ROUND(v_ordered_items_sum, 2);
        END IF;

        IF v_all_delivered THEN
            v_final_status := 'delivered';
            v_final_delivered_amount := ROUND(COALESCE(NULLIF(v_authoritative_total, 0), v_delivered_items_sum), 2);
        ELSIF v_all_zero THEN
            v_final_status := 'refused';
            v_final_delivered_amount := 0;
        ELSE
            v_final_status := 'partial';
            IF v_all_commercial_delivered AND v_authoritative_total > 0 THEN
                v_final_delivered_amount := ROUND(v_authoritative_total, 2);
            ELSIF v_authoritative_total > 0 AND v_ordered_items_sum > 0 THEN
                v_final_delivered_amount := ROUND(v_authoritative_total * (v_delivered_items_sum / v_ordered_items_sum), 2);
            ELSE
                v_final_delivered_amount := ROUND(v_delivered_items_sum, 2);
            END IF;
        END IF;
    END IF;

    WITH pre_del_cov AS (
        SELECT ipa.allocated_amount AS amt
        FROM public.invoice_payment_allocations ipa
        WHERE ipa.delivery_id = p_delivery_id
          AND ipa.allocation_status IN ('active', 'pending')
        UNION ALL
        SELECT pay.amount AS amt
        FROM public.payments pay
        WHERE pay.delivery_id = p_delivery_id
          AND (public._is_payment_realized(pay.payment_mode, pay.status, pay.verification_status)
               OR public._is_payment_pending_settlement(pay.payment_mode, pay.status, pay.verification_status))
          AND NOT EXISTS (
              SELECT 1 FROM public.invoice_payment_allocations ipa2 WHERE ipa2.payment_id = pay.id
          )
    )
    SELECT COALESCE(SUM(amt), 0) INTO v_existing_del_covered FROM pre_del_cov;

    IF v_delivery.invoice_id IS NOT NULL THEN
        WITH pre_inv_cov AS (
            SELECT ipa.allocated_amount AS amt
            FROM public.invoice_payment_allocations ipa
            WHERE ipa.invoice_id = v_delivery.invoice_id
              AND ipa.allocation_status IN ('active', 'pending')
            UNION ALL
            SELECT pay.amount AS amt
            FROM public.payments pay
            WHERE (pay.invoice_id = v_delivery.invoice_id OR pay.delivery_id IN (SELECT d.id FROM public.deliveries d WHERE d.invoice_id = v_delivery.invoice_id))
              AND (public._is_payment_realized(pay.payment_mode, pay.status, pay.verification_status)
                   OR public._is_payment_pending_settlement(pay.payment_mode, pay.status, pay.verification_status))
              AND NOT EXISTS (
                  SELECT 1 FROM public.invoice_payment_allocations ipa2 WHERE ipa2.payment_id = pay.id
              )
        )
        SELECT COALESCE(SUM(amt), 0) INTO v_existing_inv_covered FROM pre_inv_cov;

        SELECT COALESCE(SUM(
            CASE
                WHEN d.id = p_delivery_id THEN v_final_delivered_amount
                WHEN d.status IN ('delivered', 'partial') THEN COALESCE(d.delivered_amount, 0)
                WHEN d.status IN ('pending', 'out_for_delivery') THEN COALESCE(d.total_amount, 0)
                ELSE 0
            END
        ), 0)
        INTO v_inv_total_billable
        FROM public.deliveries d
        WHERE d.invoice_id = v_delivery.invoice_id;
    END IF;

    IF v_existing_del_covered > v_final_delivered_amount + 0.01 THEN
        RAISE EXCEPTION 'Existing pre-recorded payments ₹% exceed final delivered value ₹%. Reverse/adjust prior payment before finalizing as %.',
            v_existing_del_covered, v_final_delivered_amount, v_final_status;
    END IF;

    IF v_final_delivered_amount > 0 AND v_final_status IN ('delivered', 'partial') THEN
        IF COALESCE((
            SELECT SUM(
                CASE
                    WHEN entry_type = 'sale' AND direction = 'debit' THEN amount
                    WHEN entry_type = 'credit_adjustment' AND direction = 'credit' AND reference_id LIKE 'RESET_SALE:' || p_delivery_id::text || '%' THEN -amount
                    ELSE 0
                END
            )
            FROM public.party_financial_ledger
            WHERE delivery_id = p_delivery_id AND status = 'valid'
        ), 0) <= 0 THEN
            INSERT INTO public.party_financial_ledger (
                party_id, invoice_id, delivery_id, payment_id, picklist_id, route_id,
                entry_type, amount, direction, status, reference_id, notes, created_by, idempotency_key
            ) VALUES (
                v_delivery.party_id, v_delivery.invoice_id, p_delivery_id, NULL,
                v_delivery.picklist_id, v_picklist.route_id,
                'sale', ROUND(v_final_delivered_amount, 2), 'debit', 'valid',
                COALESCE(v_delivery.invoice_id::text, 'DEL:' || p_delivery_id::text),
                'Commercial sale delivered (' || v_final_status || ')',
                COALESCE(v_actor_uid::text, v_received_by_worker_id::text, v_assigned_worker_id::text, 'system'),
                'sale:' || p_delivery_id::text || CASE WHEN EXISTS (SELECT 1 FROM public.party_financial_ledger WHERE delivery_id = p_delivery_id AND entry_type = 'sale') THEN ':' || to_char(clock_timestamp(), 'YYYYMMDDHH24MISSUS') ELSE '' END
            ) ON CONFLICT (idempotency_key) DO NOTHING;

            GET DIAGNOSTICS v_idx = ROW_COUNT;
            IF v_idx > 0 THEN
                v_sale_inserted := true;
                v_ledger_delta := v_ledger_delta + ROUND(v_final_delivered_amount, 2);
            END IF;
            v_idx := 0;
        END IF;
    END IF;

    IF p_payments IS NOT NULL AND jsonb_typeof(p_payments) = 'array' AND jsonb_array_length(p_payments) > 0 THEN
        FOR v_pay_item IN SELECT * FROM jsonb_array_elements(p_payments) LOOP
            v_pay_mode := COALESCE(v_pay_item->>'mode', v_pay_item->>'payment_mode', 'cash');
            v_pay_amt := COALESCE((v_pay_item->>'amount')::numeric, 0);

            IF v_pay_amt < 0 THEN
                RAISE EXCEPTION 'Negative payment amount in split payment is not allowed';
            END IF;
            IF v_pay_mode NOT IN ('cash', 'upi', 'cheque', 'credit') THEN
                RAISE EXCEPTION 'Invalid payment mode in split payment: %', v_pay_mode;
            END IF;

            IF v_pay_mode = 'credit' THEN
                v_credit_line_count := v_credit_line_count + 1;
                IF v_credit_line_count > 1 THEN
                    RAISE EXCEPTION 'Multiple credit entries inside one split payment payload are not allowed';
                END IF;
                IF v_pay_amt <= 0 THEN
                    RAISE EXCEPTION 'Credit amount in split payment must be greater than zero';
                END IF;
                v_is_explicit_credit := true;
                v_split_credit_total := v_split_credit_total + v_pay_amt;
            ELSIF v_pay_amt > 0 THEN
                v_new_real_total := v_new_real_total + v_pay_amt;
            END IF;
        END LOOP;

        IF v_new_real_total > 0 AND (v_final_status = 'refused' OR v_final_delivered_amount <= 0) THEN
            RAISE EXCEPTION 'Cannot record payment for a refused or zero-amount delivery';
        END IF;

        IF (v_existing_del_covered + v_new_real_total) > v_final_delivered_amount + 0.01 THEN
            RAISE EXCEPTION 'Overpayment rejected: existing delivery payments ₹% + new split ₹% exceeds delivered amount ₹%',
                v_existing_del_covered, v_new_real_total, v_final_delivered_amount;
        END IF;

        IF v_delivery.invoice_id IS NOT NULL AND (v_existing_inv_covered + v_new_real_total) > v_inv_total_billable + 0.01 THEN
            RAISE EXCEPTION 'Invoice overpayment rejected: invoice payments ₹% + new split ₹% exceeds invoice payable ₹%',
                v_existing_inv_covered, v_new_real_total, v_inv_total_billable;
        END IF;

        v_remaining_after_real := GREATEST(0, ROUND(v_final_delivered_amount - v_existing_del_covered - v_new_real_total, 2));
        IF v_is_explicit_credit THEN
            IF v_remaining_after_real <= 0.01 THEN
                RAISE EXCEPTION 'Cannot mark ₹% as credit when zero balance remains after payments.', v_split_credit_total;
            END IF;
            IF ABS(v_split_credit_total - v_remaining_after_real) > 0.01 THEN
                RAISE EXCEPTION 'Inconsistent split credit amount ₹%: remaining unpaid balance is ₹%',
                    v_split_credit_total, v_remaining_after_real;
            END IF;
        END IF;

        FOR v_pay_item IN SELECT * FROM jsonb_array_elements(p_payments) LOOP
            v_pay_mode := COALESCE(v_pay_item->>'mode', v_pay_item->>'payment_mode', 'cash');
            v_pay_amt := COALESCE((v_pay_item->>'amount')::numeric, 0);
            v_pay_ref := NULLIF(trim(COALESCE(v_pay_item->>'reference_number', '')), '');
            v_pay_chk_num := NULLIF(trim(COALESCE(v_pay_item->>'cheque_number', '')), '');
            v_pay_chk_date := NULLIF(trim(COALESCE(v_pay_item->>'cheque_date', '')), '')::date;
            v_pay_chk_bank := NULLIF(trim(COALESCE(v_pay_item->>'cheque_bank', '')), '');
            v_pay_notes := v_pay_item->>'notes';

            IF v_pay_mode = 'credit' OR v_pay_amt <= 0 THEN
                CONTINUE;
            END IF;

            IF v_pay_mode = 'upi' THEN
                IF v_pay_ref IS NULL THEN
                    RAISE EXCEPTION 'UPI reference number / UTR is required for online/UPI payment';
                END IF;
                PERFORM pg_advisory_xact_lock(hashtext('upi:' || upper(v_pay_ref)));
                IF EXISTS (
                    SELECT 1 FROM public.payments
                    WHERE payment_mode = 'upi'
                      AND upper(trim(reference_number)) = upper(v_pay_ref)
                      AND status NOT IN ('reversed', 'bounced', 'cancelled', 'rejected')
                ) THEN
                    RAISE EXCEPTION 'Duplicate UPI reference number %: already recorded in system', v_pay_ref;
                END IF;
                v_pay_status := 'pending';
                v_pay_verif_status := 'pending_verification';
                v_pay_alloc_status := 'pending';
            ELSIF v_pay_mode = 'cheque' THEN
                IF v_pay_chk_num IS NULL THEN
                    RAISE EXCEPTION 'Cheque number is required for cheque payment';
                END IF;
                PERFORM pg_advisory_xact_lock(hashtext('chq:' || v_delivery.party_id::text || ':' || upper(v_pay_chk_num)));
                IF EXISTS (
                    SELECT 1 FROM public.payments
                    WHERE payment_mode = 'cheque'
                      AND party_id = v_delivery.party_id
                      AND upper(trim(cheque_number)) = upper(v_pay_chk_num)
                      AND status IN ('pending', 'cleared')
                ) THEN
                    RAISE EXCEPTION 'Duplicate cheque number % for this party: active cheque already exists', v_pay_chk_num;
                END IF;
                v_pay_status := 'pending';
                v_pay_verif_status := 'not_required';
                v_pay_alloc_status := 'pending';
            ELSE
                -- Admin cash clears immediately; Worker cash requires Admin approval
                IF v_is_admin THEN
                    v_pay_status := 'collected';
                    v_pay_verif_status := 'not_required';
                    v_pay_alloc_status := 'active';
                ELSE
                    v_pay_status := 'pending';
                    v_pay_verif_status := 'pending_verification';
                    v_pay_alloc_status := 'pending';
                END IF;
            END IF;

            v_idx := v_idx + 1;
            v_real_payment_count := v_real_payment_count + 1;
            v_last_real_mode := v_pay_mode;

            INSERT INTO public.payments (
                delivery_id, party_id, invoice_id, worker_id, received_by_worker_id,
                recorded_by_user_id, recorded_by_role, picklist_id, route_id,
                collected_picklist_id, collected_route_id,
                amount, payment_mode, reference_number, cheque_number, cheque_date, cheque_bank,
                notes, payment_date, status, verification_status, collection_scope, idempotency_key
            ) VALUES (
                p_delivery_id, v_delivery.party_id, v_delivery.invoice_id,
                v_assigned_worker_id, v_received_by_worker_id,
                v_actor_uid, v_actor_role, v_delivery.picklist_id, v_picklist.route_id,
                v_delivery.picklist_id, v_picklist.route_id,
                ROUND(v_pay_amt, 2), v_pay_mode, v_pay_ref, v_pay_chk_num, v_pay_chk_date, v_pay_chk_bank,
                v_pay_notes, v_effective_delivery_date, v_pay_status, v_pay_verif_status, 'current_delivery',
                'split:' || p_delivery_id::text || ':' || v_idx::text
            )
            ON CONFLICT (idempotency_key) DO NOTHING
            RETURNING id INTO v_payment_id;

            IF v_payment_id IS NOT NULL THEN
                PERFORM public._allocate_payment_to_invoice(
                    v_payment_id, v_delivery.invoice_id, p_delivery_id, ROUND(v_pay_amt, 2), v_pay_alloc_status
                );

                IF v_pay_mode = 'cash' AND v_pay_status = 'collected' THEN
                    INSERT INTO public.party_financial_ledger (
                        party_id, invoice_id, delivery_id, payment_id, picklist_id, route_id,
                        entry_type, amount, direction, status, reference_id, notes, created_by, idempotency_key
                    ) VALUES (
                        v_delivery.party_id, v_delivery.invoice_id, p_delivery_id, v_payment_id,
                        v_delivery.picklist_id, v_picklist.route_id,
                        'payment', ROUND(v_pay_amt, 2), 'credit', 'valid',
                        'COLL:' || p_delivery_id::text,
                        'Cash payment collected during delivery',
                        COALESCE(v_actor_uid::text, v_received_by_worker_id::text, v_assigned_worker_id::text, 'system'),
                        'ledg:' || v_payment_id::text
                    ) ON CONFLICT (idempotency_key) DO NOTHING;

                    v_ledger_delta := v_ledger_delta - ROUND(v_pay_amt, 2);
                END IF;
            END IF;
        END LOOP;
    ELSE
        v_pay_mode := COALESCE(p_payment_mode, 'cash');
        IF v_pay_mode NOT IN ('cash', 'upi', 'cheque', 'credit') THEN
            RAISE EXCEPTION 'Invalid payment mode: %', v_pay_mode;
        END IF;
        IF COALESCE(p_payment_amount, 0) < 0 THEN
            RAISE EXCEPTION 'Payment amount cannot be negative';
        END IF;

        IF v_pay_mode = 'credit' THEN
            IF v_final_delivered_amount > 0 THEN
                v_is_explicit_credit := true;
            END IF;
        ELSIF COALESCE(p_payment_amount, 0) > 0 THEN
            IF v_final_status = 'refused' OR v_final_delivered_amount <= 0 THEN
                RAISE EXCEPTION 'Cannot record payment for a refused or zero-amount delivery';
            END IF;
            IF (v_existing_del_covered + p_payment_amount) > v_final_delivered_amount + 0.01 THEN
                RAISE EXCEPTION 'Overpayment rejected: existing delivery payments ₹% + new payment ₹% exceeds delivered commercial value ₹%',
                    v_existing_del_covered, p_payment_amount, v_final_delivered_amount;
            END IF;
            IF v_delivery.invoice_id IS NOT NULL AND (v_existing_inv_covered + p_payment_amount) > v_inv_total_billable + 0.01 THEN
                RAISE EXCEPTION 'Invoice overpayment rejected: invoice payments ₹% + ₹% exceeds invoice payable ₹%',
                    v_existing_inv_covered, p_payment_amount, v_inv_total_billable;
            END IF;

            v_pay_ref := NULLIF(trim(COALESCE(p_reference_number, '')), '');
            v_pay_chk_num := NULLIF(trim(COALESCE(p_cheque_number, '')), '');

            IF v_pay_mode = 'upi' THEN
                IF v_pay_ref IS NULL THEN
                    RAISE EXCEPTION 'UPI reference number / UTR is required for online/UPI payment';
                END IF;
                PERFORM pg_advisory_xact_lock(hashtext('upi:' || upper(v_pay_ref)));
                IF EXISTS (
                    SELECT 1 FROM public.payments
                    WHERE payment_mode = 'upi'
                      AND upper(trim(reference_number)) = upper(v_pay_ref)
                      AND status NOT IN ('reversed', 'bounced', 'cancelled', 'rejected')
                ) THEN
                    RAISE EXCEPTION 'Duplicate UPI reference number %: already recorded in system', v_pay_ref;
                END IF;
                v_pay_status := 'pending';
                v_pay_verif_status := 'pending_verification';
                v_pay_alloc_status := 'pending';
            ELSIF v_pay_mode = 'cheque' THEN
                IF v_pay_chk_num IS NULL THEN
                    RAISE EXCEPTION 'Cheque number is required for cheque payment';
                END IF;
                PERFORM pg_advisory_xact_lock(hashtext('chq:' || v_delivery.party_id::text || ':' || upper(v_pay_chk_num)));
                IF EXISTS (
                    SELECT 1 FROM public.payments
                    WHERE payment_mode = 'cheque'
                      AND party_id = v_delivery.party_id
                      AND upper(trim(cheque_number)) = upper(v_pay_chk_num)
                      AND status IN ('pending', 'cleared')
                ) THEN
                    RAISE EXCEPTION 'Duplicate cheque number % for this party: active cheque already exists', v_pay_chk_num;
                END IF;
                v_pay_status := 'pending';
                v_pay_verif_status := 'not_required';
                v_pay_alloc_status := 'pending';
            ELSE
                -- Admin cash clears immediately; Worker cash (incl. Bulk Cash) requires Admin approval
                IF v_is_admin THEN
                    v_pay_status := 'collected';
                    v_pay_verif_status := 'not_required';
                    v_pay_alloc_status := 'active';
                ELSE
                    v_pay_status := 'pending';
                    v_pay_verif_status := 'pending_verification';
                    v_pay_alloc_status := 'pending';
                END IF;
            END IF;

            v_real_payment_count := 1;
            v_last_real_mode := v_pay_mode;

            INSERT INTO public.payments (
                delivery_id, party_id, invoice_id, worker_id, received_by_worker_id,
                recorded_by_user_id, recorded_by_role, picklist_id, route_id,
                collected_picklist_id, collected_route_id,
                amount, payment_mode, reference_number, cheque_number, cheque_date, cheque_bank,
                notes, payment_date, status, verification_status, collection_scope, idempotency_key
            ) VALUES (
                p_delivery_id, v_delivery.party_id, v_delivery.invoice_id,
                v_assigned_worker_id, v_received_by_worker_id,
                v_actor_uid, v_actor_role, v_delivery.picklist_id, v_picklist.route_id,
                v_delivery.picklist_id, v_picklist.route_id,
                ROUND(p_payment_amount, 2), v_pay_mode, v_pay_ref, v_pay_chk_num, p_cheque_date, NULLIF(trim(COALESCE(p_cheque_bank, '')), ''),
                p_notes, v_effective_delivery_date, v_pay_status, v_pay_verif_status, 'current_delivery',
                'pmt:' || p_delivery_id::text
            )
            ON CONFLICT (idempotency_key) DO NOTHING
            RETURNING id INTO v_payment_id;

            IF v_payment_id IS NOT NULL THEN
                PERFORM public._allocate_payment_to_invoice(
                    v_payment_id, v_delivery.invoice_id, p_delivery_id, ROUND(p_payment_amount, 2), v_pay_alloc_status
                );

                IF v_pay_mode = 'cash' AND v_pay_status = 'collected' THEN
                    INSERT INTO public.party_financial_ledger (
                        party_id, invoice_id, delivery_id, payment_id, picklist_id, route_id,
                        entry_type, amount, direction, status, reference_id, notes, created_by, idempotency_key
                    ) VALUES (
                        v_delivery.party_id, v_delivery.invoice_id, p_delivery_id, v_payment_id,
                        v_delivery.picklist_id, v_picklist.route_id,
                        'payment', ROUND(p_payment_amount, 2), 'credit', 'valid',
                        'COLL:' || p_delivery_id::text,
                        'Cash payment collected during delivery',
                        COALESCE(v_actor_uid::text, v_received_by_worker_id::text, v_assigned_worker_id::text, 'system'),
                        'ledg:' || v_payment_id::text
                    ) ON CONFLICT (idempotency_key) DO NOTHING;

                    v_ledger_delta := v_ledger_delta - ROUND(p_payment_amount, 2);
                END IF;
            END IF;
        END IF;
    END IF;

    UPDATE public.deliveries
    SET status = v_final_status,
        delivery_date = COALESCE(delivery_date, v_effective_delivery_date),
        delivered_at = now(),
        delivered_amount = ROUND(v_final_delivered_amount, 2),
        returned_amount = GREATEST(0, COALESCE(NULLIF(v_authoritative_total, 0), total_amount) - ROUND(v_final_delivered_amount, 2)),
        is_explicit_credit = v_is_explicit_credit,
        credit_marked_at = CASE WHEN v_is_explicit_credit THEN now() ELSE credit_marked_at END,
        credit_marked_by = CASE WHEN v_is_explicit_credit THEN v_actor_uid ELSE credit_marked_by END,
        payment_mode = CASE
            WHEN v_real_payment_count > 1 OR (v_real_payment_count >= 1 AND v_is_explicit_credit) THEN 'split'
            WHEN v_real_payment_count = 1 THEN v_last_real_mode
            WHEN v_is_explicit_credit THEN 'credit'
            ELSE NULL
        END,
        notes = COALESCE(p_notes, notes),
        updated_at = now()
    WHERE id = p_delivery_id;

    PERFORM public._recompute_financial_aggregates(p_delivery_id, v_delivery.invoice_id, v_delivery.picklist_id);
    v_new_outstanding := public._apply_party_balance_update(v_delivery.party_id, v_ledger_delta);

    SELECT collected_amount INTO v_settled_collected FROM public.deliveries WHERE id = p_delivery_id;

    PERFORM public.log_system_event(
        COALESCE(v_actor_uid::text, v_assigned_worker_id::text, 'unknown'),
        CASE WHEN v_is_admin THEN 'Admin/Master' ELSE 'Worker' END,
        CASE WHEN v_is_admin THEN COALESCE(v_actor_role, 'master') ELSE 'worker' END,
        'delivery',
        'delivery_completed',
        'success',
        'Delivery ' || p_delivery_id || ' completed (' || v_final_status || '), delivered ₹' || v_final_delivered_amount || ', collected ₹' || COALESCE(v_settled_collected, 0) || CASE WHEN v_is_explicit_credit THEN ' [Credit/Udhari]' ELSE '' END,
        'delivery',
        p_delivery_id::text
    );

    RETURN jsonb_build_object(
        'success', true,
        'delivery_id', p_delivery_id,
        'status', v_final_status,
        'delivered_amount', ROUND(v_final_delivered_amount, 2),
        'collected_amount', COALESCE(v_settled_collected, 0),
        'returned_amount', GREATEST(0, COALESCE(NULLIF(v_authoritative_total, 0), v_delivery.total_amount) - ROUND(v_final_delivered_amount, 2)),
        'is_explicit_credit', v_is_explicit_credit,
        'unresolved_sku_deferred', v_unresolved_sku_deferred,
        'party_outstanding', v_new_outstanding
    );
END;
$function$;

-- Explicit CREATE OR REPLACE for worker_collect_remaining_cash_with_ledger (based on deployed baseline)
CREATE OR REPLACE FUNCTION public.worker_collect_remaining_cash_with_ledger(
    p_picklist_id uuid,
    p_delivery_ids uuid[] DEFAULT NULL::uuid[],
    p_confirm_cash_received boolean DEFAULT false,
    p_idempotency_key text DEFAULT NULL::text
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
          AND pay.status IN ('collected', 'pending')
          AND COALESCE(pay.verification_status, 'not_required') <> 'rejected'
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

-- Explicit CREATE OR REPLACE for submit_route_checkin_and_reconciliation (based on deployed baseline)
CREATE OR REPLACE FUNCTION public.submit_route_checkin_and_reconciliation(
    p_picklist_id uuid,
    p_worker_id uuid,
    p_return_items jsonb,
    p_actual_cash numeric DEFAULT 0,
    p_expenses jsonb DEFAULT '[]'::jsonb,
    p_stock_reason text DEFAULT NULL::text,
    p_cash_reason text DEFAULT NULL::text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
    v_picklist record;
    v_current_worker uuid;
    v_is_admin boolean := false;
    v_is_worker boolean := false;
    v_unresolved_count integer := 0;
    v_item jsonb;
    v_prod_id uuid;
    v_seen_prods uuid[] := '{}';
    v_sku text;
    v_prod_name text;
    v_ret numeric;
    v_dam_wh numeric;
    v_item_reason text;
    v_expected_physical numeric;
    v_discrepancy numeric;
    v_has_stock_discrepancy boolean := false;
    v_has_cash_discrepancy boolean := false;
    v_total_stock_discrepancy numeric := 0;
    v_expected_cash numeric(12, 2) := 0;
    v_expected_upi numeric(12, 2) := 0;
    v_expected_cheque numeric(12, 2) := 0;
    v_expected_credit numeric(12, 2) := 0;
    v_total_expenses numeric(12, 2) := 0;
    v_cash_expenses numeric(12, 2) := 0;
    v_net_cash_deposit numeric(12, 2) := 0;
    v_cash_diff numeric(12, 2) := 0;
    v_exp_item jsonb;
    v_exp_amt numeric;
    v_exp_cat text;
    v_exp_desc text;
    v_exp_method text;
    v_idx integer := 0;
    v_final_status text;
    v_final_fin_status text;
    v_loaded numeric;
    v_delivered_phys numeric;
    v_dam_transit numeric;
    v_missing_prod record;
BEGIN
    IF auth.role() = 'service_role' THEN
        v_is_admin := true;
    ELSIF auth.uid() IS NULL THEN
        RAISE EXCEPTION 'Unauthorized: Authentication required' USING ERRCODE = '42501';
    ELSE
        v_is_admin := public.is_current_user_admin_or_master();
        v_is_worker := public.is_current_user_worker();
        IF NOT v_is_admin AND NOT v_is_worker THEN
            RAISE EXCEPTION 'Unauthorized' USING ERRCODE = '42501';
        END IF;
        v_current_worker := public.get_current_worker_id();
    END IF;

    IF COALESCE(p_actual_cash, 0) < 0 THEN
        RAISE EXCEPTION 'Actual cash returned cannot be negative';
    END IF;

    SELECT * INTO v_picklist FROM public.picklists WHERE id = p_picklist_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Picklist % not found', p_picklist_id;
    END IF;

    IF v_is_worker AND v_picklist.worker_id IS DISTINCT FROM v_current_worker THEN
        RAISE EXCEPTION 'Unauthorized: Authenticated worker % is not assigned to picklist %', v_current_worker, p_picklist_id USING ERRCODE = '42501';
    END IF;

    IF v_picklist.status = 'completed' OR v_picklist.financial_reconciliation_status IN ('reconciled', 'discrepancy') THEN
        RETURN jsonb_build_object(
            'success', true,
            'already_completed', true,
            'status', v_picklist.status,
            'financial_status', v_picklist.financial_reconciliation_status,
            'message', 'Picklist is already closed or submitted for reconciliation'
        );
    END IF;

    PERFORM 1 FROM public.deliveries WHERE picklist_id = p_picklist_id ORDER BY id FOR UPDATE;

    SELECT count(*) INTO v_unresolved_count
    FROM public.deliveries
    WHERE picklist_id = p_picklist_id
      AND status IN ('pending', 'out_for_delivery');

    IF v_unresolved_count > 0 THEN
        RAISE EXCEPTION 'Cannot close route: % delivery(ies) are still unresolved', v_unresolved_count;
    END IF;

    IF p_return_items IS NOT NULL AND jsonb_typeof(p_return_items) = 'array' THEN
        FOR v_item IN SELECT * FROM jsonb_array_elements(p_return_items) LOOP
            v_prod_id := (v_item->>'product_id')::uuid;
            IF v_prod_id IS NULL THEN
                RAISE EXCEPTION 'product_id is required in return items';
            END IF;
            IF v_prod_id = ANY(v_seen_prods) THEN
                RAISE EXCEPTION 'Duplicate product_id % in return items payload', v_prod_id;
            END IF;
            v_seen_prods := array_append(v_seen_prods, v_prod_id);

            v_ret := COALESCE((v_item->>'returned_qty')::numeric, 0);
            v_dam_wh := COALESCE((v_item->>'damaged_warehouse_qty')::numeric, 0);
            IF v_ret < 0 OR v_dam_wh < 0 THEN
                RAISE EXCEPTION 'Negative return or damaged quantity is not allowed for product %', v_prod_id;
            END IF;

            SELECT sku, name INTO v_sku, v_prod_name FROM public.products WHERE id = v_prod_id;
            IF NOT FOUND THEN
                RAISE EXCEPTION 'Product % not found in canonical catalog; cannot fabricate inventory movement', v_prod_id;
            END IF;

            v_item_reason := trim(COALESCE(v_item->>'reason', p_stock_reason, ''));

            SELECT COALESCE(SUM(loaded_quantity), 0) INTO v_loaded
            FROM public.picklist_load_items
            WHERE picklist_id = p_picklist_id AND product_id = v_prod_id;

            SELECT
                COALESCE(SUM(di.delivered_qty + COALESCE(di.delivered_free_qty, 0)), 0),
                COALESCE(SUM(di.damaged_qty + COALESCE(di.damaged_free_qty, 0)), 0)
            INTO v_delivered_phys, v_dam_transit
            FROM public.delivery_items di
            JOIN public.deliveries d ON d.id = di.delivery_id
            WHERE d.picklist_id = p_picklist_id
              AND di.product_id = v_prod_id
              AND d.status IN ('delivered', 'partial');

            v_expected_physical := GREATEST(0, v_loaded - v_delivered_phys - v_dam_transit);
            v_discrepancy := v_expected_physical - (v_ret + v_dam_wh);

            IF v_ret > 0 THEN
                INSERT INTO public.inventory_movements (
                    product_id, sku, movement_type, quantity, direction,
                    from_location, to_location, picklist_id, route_id,
                    reference_number, idempotency_key, notes
                ) VALUES (
                    v_prod_id, v_sku, 'route_return', v_ret, 'in',
                    'vehicle', 'warehouse', p_picklist_id, v_picklist.route_id,
                    'RET:' || p_picklist_id::text,
                    'ret:' || p_picklist_id::text || ':' || v_prod_id::text,
                    'Physical return to warehouse: ' || v_sku
                ) ON CONFLICT (idempotency_key) DO NOTHING;
            END IF;

            IF v_dam_wh > 0 THEN
                INSERT INTO public.inventory_movements (
                    product_id, sku, movement_type, quantity, direction,
                    from_location, to_location, picklist_id, route_id,
                    reference_number, idempotency_key, notes
                ) VALUES (
                    v_prod_id, v_sku, 'damaged_warehouse', v_dam_wh, 'in',
                    'vehicle', 'damaged_quarantine', p_picklist_id, v_picklist.route_id,
                    'DAM_WH:' || p_picklist_id::text,
                    'dam_wh:' || p_picklist_id::text || ':' || v_prod_id::text,
                    'Damaged on warehouse return: ' || v_sku
                ) ON CONFLICT (idempotency_key) DO NOTHING;
            END IF;

            IF v_discrepancy <> 0 THEN
                v_has_stock_discrepancy := true;
                v_total_stock_discrepancy := v_total_stock_discrepancy + v_discrepancy;

                INSERT INTO public.route_stock_exceptions (
                    picklist_id, route_id, worker_id, product_id,
                    sku, product_name, required_quantity,
                    recorded_warehouse_stock, shortage_quantity,
                    exception_type, status, notes
                ) VALUES (
                    p_picklist_id, v_picklist.route_id, v_picklist.worker_id, v_prod_id,
                    v_sku, COALESCE(v_prod_name, v_sku), v_expected_physical,
                    (v_ret + v_dam_wh), v_discrepancy,
                    'checkin_discrepancy', 'open',
                    COALESCE(NULLIF(v_item_reason, ''), 'Check-in stock discrepancy reported by field worker')
                );
            END IF;
        END LOOP;
    END IF;

    FOR v_missing_prod IN
        WITH loaded AS (
            SELECT pli.product_id, pli.sku, SUM(pli.loaded_quantity) AS loaded_qty
            FROM public.picklist_load_items pli
            WHERE pli.picklist_id = p_picklist_id
            GROUP BY pli.product_id, pli.sku
        ),
        del_phys AS (
            SELECT
                di.product_id,
                COALESCE(SUM(di.delivered_qty + COALESCE(di.delivered_free_qty, 0) + di.damaged_qty + COALESCE(di.damaged_free_qty, 0)), 0) AS used_qty
            FROM public.delivery_items di
            JOIN public.deliveries d ON d.id = di.delivery_id
            WHERE d.picklist_id = p_picklist_id AND d.status IN ('delivered', 'partial')
            GROUP BY di.product_id
        )
        SELECT l.product_id, l.sku, GREATEST(0, l.loaded_qty - COALESCE(dp.used_qty, 0)) AS expected_rem
        FROM loaded l
        LEFT JOIN del_phys dp ON dp.product_id = l.product_id
        WHERE GREATEST(0, l.loaded_qty - COALESCE(dp.used_qty, 0)) > 0
          AND NOT (l.product_id = ANY(v_seen_prods))
    LOOP
        RAISE EXCEPTION 'Missing stock check-in entry for SKU % (expected % units back on truck). Submit 0 explicitly if missing.',
            v_missing_prod.sku, v_missing_prod.expected_rem;
    END LOOP;

    IF p_expenses IS NOT NULL AND jsonb_typeof(p_expenses) = 'array' AND jsonb_array_length(p_expenses) > 0 THEN
        FOR v_exp_item IN SELECT * FROM jsonb_array_elements(p_expenses) LOOP
            v_idx := v_idx + 1;
            v_exp_amt := COALESCE((v_exp_item->>'amount')::numeric, 0);
            IF v_exp_amt < 0 THEN
                RAISE EXCEPTION 'Negative expense amount is not allowed';
            END IF;
            v_exp_cat := COALESCE(v_exp_item->>'category', 'Route Expense');
            v_exp_desc := v_exp_item->>'description';
            v_exp_method := COALESCE(v_exp_item->>'payment_method', 'cash');
            IF v_exp_method NOT IN ('cash', 'upi', 'bank', 'other') THEN
                v_exp_method := 'cash';
            END IF;

            IF v_exp_amt > 0 THEN
                INSERT INTO public.expenses (
                    category, amount, date, payment_method, description, worker_id, route_id,
                    picklist_id, status, visible_to_worker, idempotency_key,
                    approved_at, approved_by
                ) VALUES (
                    v_exp_cat, v_exp_amt, CURRENT_DATE, v_exp_method, v_exp_desc, v_picklist.worker_id, v_picklist.route_id,
                    p_picklist_id,
                    CASE WHEN v_is_admin THEN 'approved' ELSE 'pending' END,
                    true,
                    'exp:' || p_picklist_id::text || ':' || v_idx::text,
                    CASE WHEN v_is_admin THEN now() ELSE NULL END,
                    CASE WHEN v_is_admin THEN COALESCE(auth.uid()::text, 'admin') ELSE NULL END
                ) ON CONFLICT (idempotency_key) DO NOTHING;
            END IF;
        END LOOP;
    END IF;

    -- 3. Authoritative route cash & collection expectation (includes worker-collected cash awaiting Admin approval)
    SELECT COALESCE(SUM(amount), 0) INTO v_expected_cash
    FROM public.payments
    WHERE COALESCE(collected_picklist_id, picklist_id) = p_picklist_id
      AND COALESCE(collection_scope, 'unspecified') <> 'prior_outstanding'
      AND payment_mode = 'cash'
      AND status IN ('collected', 'cleared', 'pending')
      AND COALESCE(verification_status, 'not_required') <> 'rejected'
      AND (
          received_by_worker_id = v_picklist.worker_id
          OR (received_by_worker_id IS NULL AND recorded_by_user_id IS NULL)
      );

    SELECT COALESCE(SUM(amount), 0) INTO v_expected_upi
    FROM public.payments
    WHERE COALESCE(collected_picklist_id, picklist_id) = p_picklist_id
      AND COALESCE(collection_scope, 'unspecified') <> 'prior_outstanding'
      AND payment_mode = 'upi'
      AND status NOT IN ('reversed', 'bounced', 'cancelled', 'rejected');

    SELECT COALESCE(SUM(amount), 0) INTO v_expected_cheque
    FROM public.payments
    WHERE COALESCE(collected_picklist_id, picklist_id) = p_picklist_id
      AND COALESCE(collection_scope, 'unspecified') <> 'prior_outstanding'
      AND payment_mode = 'cheque'
      AND status IN ('pending', 'cleared');

    WITH per_del_cov AS (
        SELECT
            ipa.delivery_id,
            COALESCE(SUM(CASE WHEN ipa.allocation_status IN ('active', 'pending') THEN ipa.allocated_amount ELSE 0 END), 0) AS cov
        FROM public.invoice_payment_allocations ipa
        WHERE ipa.delivery_id IS NOT NULL
        GROUP BY ipa.delivery_id
    )
    SELECT COALESCE(SUM(GREATEST(0, COALESCE(d.delivered_amount, 0) - COALESCE(pdc.cov, d.collected_amount, 0))), 0)
    INTO v_expected_credit
    FROM public.deliveries d
    LEFT JOIN per_del_cov pdc ON pdc.delivery_id = d.id
    WHERE d.picklist_id = p_picklist_id AND d.status IN ('delivered', 'partial');

    SELECT COALESCE(SUM(amount), 0) INTO v_total_expenses
    FROM public.expenses WHERE picklist_id = p_picklist_id AND status = 'approved';

    SELECT COALESCE(SUM(amount), 0) INTO v_cash_expenses
    FROM public.expenses WHERE picklist_id = p_picklist_id AND status = 'approved' AND payment_method = 'cash';

    v_net_cash_deposit := v_expected_cash - v_cash_expenses;
    v_cash_diff := COALESCE(p_actual_cash, 0) - v_net_cash_deposit;

    IF ABS(v_cash_diff) > 0.01 THEN
        v_has_cash_discrepancy := true;
    END IF;

    PERFORM public._recompute_financial_aggregates(NULL, NULL, p_picklist_id);

    IF v_has_stock_discrepancy OR v_has_cash_discrepancy THEN
        v_final_status := 'pending_reconciliation';
        v_final_fin_status := 'discrepancy';
    ELSE
        v_final_status := 'completed';
        v_final_fin_status := 'reconciled';
    END IF;

    UPDATE public.picklists
    SET status = v_final_status,
        completed_at = CASE WHEN v_final_status = 'completed' THEN COALESCE(completed_at, now()) ELSE completed_at END,
        expected_cash = v_expected_cash,
        actual_cash_returned = p_actual_cash,
        cash_discrepancy = v_cash_diff,
        total_expenses = v_total_expenses,
        net_cash_deposit = v_net_cash_deposit,
        expected_upi = v_expected_upi,
        expected_cheque = v_expected_cheque,
        expected_credit = v_expected_credit,
        financial_reconciled_at = CASE WHEN v_final_fin_status = 'reconciled' THEN now() ELSE financial_reconciled_at END,
        reconciled_by_worker_id = v_picklist.worker_id,
        financial_reconciliation_status = v_final_fin_status,
        notes = COALESCE(p_stock_reason, p_cash_reason, notes),
        updated_at = now()
    WHERE id = p_picklist_id;

    PERFORM public.log_system_event(
        COALESCE(auth.uid()::text, v_picklist.worker_id::text),
        CASE WHEN v_is_admin THEN 'Admin/Master' ELSE 'Worker' END,
        CASE WHEN v_is_admin THEN 'master' ELSE 'worker' END,
        'route_reconciliation',
        CASE WHEN v_has_stock_discrepancy OR v_has_cash_discrepancy THEN 'checkin_discrepancy_reported' ELSE 'route_closed' END,
        CASE WHEN v_has_stock_discrepancy OR v_has_cash_discrepancy THEN 'warning' ELSE 'success' END,
        'Route check-in submitted for picklist ' || p_picklist_id::text || '. Status: ' || v_final_status || '. Stock diff: ' || v_total_stock_discrepancy || ', Cash diff: ₹' || v_cash_diff,
        'picklist',
        p_picklist_id::text
    );

    RETURN jsonb_build_object(
        'success', true,
        'status', v_final_status,
        'financial_status', v_final_fin_status,
        'has_stock_discrepancy', v_has_stock_discrepancy,
        'has_cash_discrepancy', v_has_cash_discrepancy,
        'stock_discrepancy', v_total_stock_discrepancy,
        'cash_discrepancy', v_cash_diff,
        'requires_admin_review', (v_has_stock_discrepancy OR v_has_cash_discrepancy)
    );
END;
$function$;

-- Admin Approve & Reject Worker Payment RPCs (supports Cash and UPI)
CREATE OR REPLACE FUNCTION public.approve_worker_payment_with_ledger(
    p_payment_id UUID,
    p_actor_id TEXT DEFAULT NULL,
    p_notes TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_actor_uid uuid;
    v_actor text;
    v_pre_pay record;
    v_pre_del_picklist_id uuid := NULL;
    v_payment record;
    v_ledger_amt numeric(12, 2) := 0;
    v_new_outstanding numeric(12, 2);
BEGIN
    IF auth.role() = 'service_role' THEN
        v_actor_uid := NULL;
        v_actor := COALESCE(p_actor_id, 'service_role');
    ELSIF auth.uid() IS NULL OR NOT public.is_current_user_admin_or_master() THEN
        RAISE EXCEPTION 'Unauthorized: Only Owner or Master may approve worker-recorded payments.' USING ERRCODE = '42501';
    ELSE
        v_actor_uid := auth.uid();
        v_actor := COALESCE(v_actor_uid::text, p_actor_id, 'admin');
    END IF;

    IF p_payment_id IS NULL THEN
        RAISE EXCEPTION 'Payment ID is required.';
    END IF;

    SELECT id, party_id, delivery_id, invoice_id, picklist_id, payment_mode INTO v_pre_pay
    FROM public.payments WHERE id = p_payment_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Payment % not found', p_payment_id;
    END IF;

    IF v_pre_pay.delivery_id IS NOT NULL AND v_pre_pay.picklist_id IS NULL THEN
        SELECT picklist_id INTO v_pre_del_picklist_id FROM public.deliveries WHERE id = v_pre_pay.delivery_id;
    END IF;

    -- Canonical lock order: party -> picklist -> invoice -> delivery -> payment
    PERFORM 1 FROM public.parties WHERE id = v_pre_pay.party_id FOR UPDATE;
    IF COALESCE(v_pre_pay.picklist_id, v_pre_del_picklist_id) IS NOT NULL THEN
        PERFORM 1 FROM public.picklists WHERE id = COALESCE(v_pre_pay.picklist_id, v_pre_del_picklist_id) FOR UPDATE;
    END IF;
    IF v_pre_pay.invoice_id IS NOT NULL THEN
        PERFORM 1 FROM public.invoices WHERE id = v_pre_pay.invoice_id FOR UPDATE;
    END IF;
    IF v_pre_pay.delivery_id IS NOT NULL THEN
        PERFORM 1 FROM public.deliveries WHERE id = v_pre_pay.delivery_id FOR UPDATE;
    END IF;

    SELECT * INTO v_payment FROM public.payments WHERE id = p_payment_id FOR UPDATE;

    IF v_payment.payment_mode = 'upi' THEN
        RETURN public.verify_upi_payment_with_ledger(p_payment_id, p_actor_id, p_notes);
    END IF;

    IF v_payment.payment_mode <> 'cash' THEN
        RAISE EXCEPTION 'Payment % has mode "%" which cannot be approved via cash/UPI approval.', p_payment_id, v_payment.payment_mode;
    END IF;

    IF v_payment.status IN ('collected', 'cleared') AND COALESCE(v_payment.verification_status, 'not_required') <> 'pending_verification' THEN
        RETURN jsonb_build_object(
            'success', true,
            'already_approved', true,
            'payment_id', p_payment_id,
            'status', v_payment.status,
            'verification_status', v_payment.verification_status,
            'party_outstanding', public._compute_party_outstanding_internal(v_payment.party_id)
        );
    END IF;

    IF v_payment.status IN ('reversed', 'bounced', 'cancelled', 'rejected') OR v_payment.verification_status = 'rejected' THEN
        RAISE EXCEPTION 'Cannot approve payment % in status "%" / "%".', p_payment_id, v_payment.status, v_payment.verification_status;
    END IF;

    UPDATE public.payments
    SET status = 'collected',
        verification_status = 'verified',
        verified_at = now(),
        verified_by = v_actor_uid,
        cleared_at = COALESCE(cleared_at, now()),
        notes = CASE WHEN NULLIF(trim(COALESCE(p_notes, '')), '') IS NOT NULL THEN COALESCE(notes || ' | Approved: ', 'Approved: ') || trim(p_notes) ELSE notes END,
        updated_at = now()
    WHERE id = p_payment_id;

    UPDATE public.invoice_payment_allocations
    SET allocation_status = 'active',
        updated_at = now()
    WHERE payment_id = p_payment_id
      AND allocation_status = 'pending';

    IF NOT EXISTS (
        SELECT 1 FROM public.party_financial_ledger
        WHERE payment_id = p_payment_id
          AND entry_type = 'payment'
          AND direction = 'credit'
          AND status = 'valid'
    ) THEN
        INSERT INTO public.party_financial_ledger (
            party_id, invoice_id, delivery_id, payment_id, picklist_id, route_id,
            entry_type, amount, direction, status, reference_id, notes, created_by, idempotency_key
        ) VALUES (
            v_payment.party_id, v_payment.invoice_id, v_payment.delivery_id, p_payment_id,
            v_payment.picklist_id, v_payment.route_id,
            'payment', v_payment.amount, 'credit', 'valid',
            'CASH_APR:' || p_payment_id::text,
            'Worker cash payment approved by Admin',
            v_actor,
            'cash_apr:' || p_payment_id::text
        ) ON CONFLICT (idempotency_key) DO NOTHING;

        v_ledger_amt := -v_payment.amount;
    END IF;

    PERFORM public._recompute_financial_aggregates(v_payment.delivery_id, v_payment.invoice_id, v_payment.picklist_id);
    v_new_outstanding := public._apply_party_balance_update(v_payment.party_id, v_ledger_amt);

    PERFORM public.log_system_event(
        v_actor, 'Admin/Master', 'master', 'financial', 'worker_cash_approved', 'success',
        'Worker cash payment ' || p_payment_id || ' (₹' || v_payment.amount || ') approved by Admin.',
        'payment', p_payment_id::text
    );

    RETURN jsonb_build_object(
        'success', true,
        'payment_id', p_payment_id,
        'status', 'collected',
        'verification_status', 'verified',
        'amount', v_payment.amount,
        'party_id', v_payment.party_id,
        'party_outstanding', v_new_outstanding
    );
END;
$$;

REVOKE ALL ON FUNCTION public.approve_worker_payment_with_ledger(UUID, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.approve_worker_payment_with_ledger(UUID, TEXT, TEXT) TO authenticated, service_role;

-- Admin Bulk Approval for pending worker cash/UPI payments
CREATE OR REPLACE FUNCTION public.approve_worker_payments_bulk(
    p_payment_ids UUID[],
    p_notes TEXT DEFAULT 'Bulk approved by Admin',
    p_actor_id TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_pid uuid;
    v_res jsonb;
    v_approved_count integer := 0;
    v_skipped_count integer := 0;
    v_total_amount numeric(12, 2) := 0;
BEGIN
    IF auth.role() <> 'service_role' THEN
        IF auth.uid() IS NULL OR NOT public.is_current_user_admin_or_master() THEN
            RAISE EXCEPTION 'Unauthorized: Only Owner or Master may bulk-approve payments.' USING ERRCODE = '42501';
        END IF;
    END IF;

    IF p_payment_ids IS NULL OR COALESCE(array_length(p_payment_ids, 1), 0) = 0 THEN
        RAISE EXCEPTION 'At least one payment ID is required for bulk approval.';
    END IF;

    FOR v_pid IN
        SELECT DISTINCT unnest(p_payment_ids) AS pid
        ORDER BY pid
    LOOP
        v_res := public.approve_worker_payment_with_ledger(v_pid, p_actor_id, p_notes);
        IF COALESCE((v_res->>'already_approved')::boolean, false) OR COALESCE((v_res->>'already_verified')::boolean, false) THEN
            v_skipped_count := v_skipped_count + 1;
        ELSE
            v_approved_count := v_approved_count + 1;
            v_total_amount := v_total_amount + COALESCE((v_res->>'amount')::numeric, 0);
        END IF;
    END LOOP;

    RETURN jsonb_build_object(
        'success', true,
        'approved_count', v_approved_count,
        'already_approved_count', v_skipped_count,
        'total_approved_amount', v_total_amount
    );
END;
$$;

REVOKE ALL ON FUNCTION public.approve_worker_payments_bulk(UUID[], TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.approve_worker_payments_bulk(UUID[], TEXT, TEXT) TO authenticated, service_role;

-- Restricted to eligible pending Worker payments only (protects settled/approved/reconciled records)
CREATE OR REPLACE FUNCTION public.reject_worker_payment_with_ledger(
    p_payment_id UUID,
    p_reason TEXT,
    p_actor_id TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_actor_uid uuid;
    v_actor text;
    v_pre_pay record;
    v_pre_del_picklist_id uuid := NULL;
    v_payment record;
    v_pl_rec record;
    v_new_outstanding numeric(12, 2);
BEGIN
    IF auth.role() = 'service_role' THEN
        v_actor_uid := NULL;
        v_actor := COALESCE(p_actor_id, 'service_role');
    ELSIF auth.uid() IS NULL OR NOT public.is_current_user_admin_or_master() THEN
        RAISE EXCEPTION 'Unauthorized: Only Owner or Master may reject worker-recorded payments.' USING ERRCODE = '42501';
    ELSE
        v_actor_uid := auth.uid();
        v_actor := COALESCE(v_actor_uid::text, p_actor_id, 'admin');
    END IF;

    IF p_payment_id IS NULL THEN
        RAISE EXCEPTION 'Payment ID is required.';
    END IF;
    IF p_reason IS NULL OR trim(p_reason) = '' THEN
        RAISE EXCEPTION 'Rejection reason is required.';
    END IF;

    SELECT id, party_id, delivery_id, invoice_id, picklist_id, payment_mode INTO v_pre_pay
    FROM public.payments WHERE id = p_payment_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Payment % not found', p_payment_id;
    END IF;
    IF v_pre_pay.delivery_id IS NOT NULL AND v_pre_pay.picklist_id IS NULL THEN
        SELECT picklist_id INTO v_pre_del_picklist_id FROM public.deliveries WHERE id = v_pre_pay.delivery_id;
    END IF;

    PERFORM 1 FROM public.parties WHERE id = v_pre_pay.party_id FOR UPDATE;
    IF COALESCE(v_pre_pay.picklist_id, v_pre_del_picklist_id) IS NOT NULL THEN
        SELECT * INTO v_pl_rec FROM public.picklists WHERE id = COALESCE(v_pre_pay.picklist_id, v_pre_del_picklist_id) FOR UPDATE;
    END IF;
    IF v_pre_pay.invoice_id IS NOT NULL THEN
        PERFORM 1 FROM public.invoices WHERE id = v_pre_pay.invoice_id FOR UPDATE;
    END IF;
    IF v_pre_pay.delivery_id IS NOT NULL THEN
        PERFORM 1 FROM public.deliveries WHERE id = v_pre_pay.delivery_id FOR UPDATE;
    END IF;

    SELECT * INTO v_payment FROM public.payments WHERE id = p_payment_id FOR UPDATE;

    IF v_payment.payment_mode = 'upi' THEN
        RETURN public.reject_upi_payment_with_ledger(p_payment_id, p_reason, p_actor_id);
    END IF;

    IF v_payment.payment_mode <> 'cash' THEN
        RAISE EXCEPTION 'Payment % has mode "%" which cannot be rejected via cash/UPI rejection.', p_payment_id, v_payment.payment_mode;
    END IF;

    IF v_payment.status = 'rejected' OR v_payment.verification_status = 'rejected' THEN
        RETURN jsonb_build_object(
            'success', true,
            'already_rejected', true,
            'payment_id', p_payment_id,
            'status', 'rejected',
            'verification_status', 'rejected'
        );
    END IF;

    IF v_payment.status IN ('reversed', 'bounced', 'cancelled') THEN
        RAISE EXCEPTION 'Payment % is already in status "%".', p_payment_id, v_payment.status;
    END IF;

    IF NOT (v_payment.status = 'pending' OR COALESCE(v_payment.verification_status, 'not_required') = 'pending_verification') THEN
        RAISE EXCEPTION 'Only pending-approval worker cash payments can be rejected. Use audited Reverse Payment for settled/historical transactions.';
    END IF;

    IF v_pl_rec.id IS NOT NULL AND (
        v_pl_rec.status = 'completed'
        OR COALESCE(v_pl_rec.financial_reconciliation_status, 'pending') IN ('reconciled', 'closed')
    ) THEN
        RAISE EXCEPTION 'Picklist % is already completed/reconciled (%). Use controlled Reverse Payment instead.',
            COALESCE(v_pl_rec.picklist_number, v_pl_rec.id::text), v_pl_rec.status;
    END IF;

    UPDATE public.payments
    SET status = 'rejected',
        verification_status = 'rejected',
        verified_by = v_actor_uid,
        verified_at = now(),
        reversed_at = now(),
        reversed_by = v_actor,
        reversal_reason = trim(p_reason),
        updated_at = now()
    WHERE id = p_payment_id;

    UPDATE public.invoice_payment_allocations
    SET allocation_status = 'released',
        updated_at = now()
    WHERE payment_id = p_payment_id
      AND allocation_status <> 'released';

    PERFORM public._recompute_financial_aggregates(v_payment.delivery_id, v_payment.invoice_id, v_payment.picklist_id);
    v_new_outstanding := public._apply_party_balance_update(v_payment.party_id, 0);

    PERFORM public.log_system_event(
        v_actor, 'Admin/Master', 'master', 'financial', 'worker_cash_rejected', 'warning',
        'Pending worker cash payment ' || p_payment_id || ' (₹' || v_payment.amount || ') rejected. Reason: ' || trim(p_reason),
        'payment', p_payment_id::text
    );

    RETURN jsonb_build_object(
        'success', true,
        'payment_id', p_payment_id,
        'status', 'rejected',
        'verification_status', 'rejected',
        'party_id', v_payment.party_id,
        'party_outstanding', v_new_outstanding
    );
END;
$$;

REVOKE ALL ON FUNCTION public.reject_worker_payment_with_ledger(UUID, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.reject_worker_payment_with_ledger(UUID, TEXT, TEXT) TO authenticated, service_role;

COMMIT;
