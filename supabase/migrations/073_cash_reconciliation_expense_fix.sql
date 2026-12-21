-- ============================================================================
-- Migration 073: Cash Reconciliation & Expense Workflow Fix
-- Compatible with BOTH Production (through 069) and Staging (through 072)
--
-- Fixes:
--   1. Adds trusted server-side expenses.submission_source and funding_source
--      (historical rows default to 'unknown' without automatic reclassification).
--   2. Worker End Route check-in expenses auto-approve atomically as
--      submission_source = 'route_checkin', funding_source = 'route_cash',
--      reimbursement_status = 'not_applicable' and deduct once from handover.
--   3. Worker standalone Expenses tab submissions ALWAYS stay 'pending' until
--      Admin approval (removes Migration 069 completed-route auto-approval).
--   4. Admin-created expenses immediately approve; office/company expenses
--      never reduce worker route cash handover.
--   5. Shared _recompute_picklist_cash_reconciliation helper preserves
--      actual_cash_returned (including NULL -> Not Declared) and protects
--      finalized settlements from silent rewrites.
--   6. Fixes get_route_profitability & get_worker_route_history returning
--      net_cash_deposit as actual_cash_returned, separates pending/prior/
--      admin/UPI/cheque cash, separates stock-only discrepancies, and excludes
--      archived (__ARCH_[0-9]{14}$) picklists from active operational totals.
-- ============================================================================

BEGIN;

-- ── 1. Expenses: submission_source & funding_source ─────────────────────────
ALTER TABLE public.expenses
    ADD COLUMN IF NOT EXISTS submission_source TEXT NOT NULL DEFAULT 'unknown',
    ADD COLUMN IF NOT EXISTS funding_source TEXT NOT NULL DEFAULT 'unknown',
    ADD COLUMN IF NOT EXISTS reimbursement_status TEXT NOT NULL DEFAULT 'unpaid',
    ADD COLUMN IF NOT EXISTS reimbursed_at TIMESTAMPTZ,
    ADD COLUMN IF NOT EXISTS reimbursed_by TEXT;

ALTER TABLE public.expenses DROP CONSTRAINT IF EXISTS chk_expenses_submission_source;
ALTER TABLE public.expenses ADD CONSTRAINT chk_expenses_submission_source
    CHECK (submission_source IN ('route_checkin', 'worker_expenses_tab', 'admin_panel', 'unknown'));

ALTER TABLE public.expenses DROP CONSTRAINT IF EXISTS chk_expenses_funding_source;
ALTER TABLE public.expenses ADD CONSTRAINT chk_expenses_funding_source
    CHECK (funding_source IN ('route_cash', 'worker_personal', 'company_direct', 'unknown'));

ALTER TABLE public.expenses DROP CONSTRAINT IF EXISTS chk_expenses_reimbursement_status;
ALTER TABLE public.expenses ADD CONSTRAINT chk_expenses_reimbursement_status
    CHECK (reimbursement_status IN ('unpaid', 'paid', 'not_applicable'));

-- Allow NULL actual_cash_returned & cash_discrepancy for undeclared cash
-- (Preserves all existing historical 0 values untouched)
ALTER TABLE public.picklists
    ALTER COLUMN actual_cash_returned DROP NOT NULL,
    ALTER COLUMN actual_cash_returned SET DEFAULT NULL,
    ALTER COLUMN cash_discrepancy DROP NOT NULL,
    ALTER COLUMN cash_discrepancy SET DEFAULT NULL;

-- ── 2. Shared Authoritative Picklist Cash Reconciliation Helper ───────────────
CREATE OR REPLACE FUNCTION public._recompute_picklist_cash_reconciliation(
    p_picklist_id UUID,
    p_allow_finalized BOOLEAN DEFAULT false
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
    v_pl public.picklists%ROWTYPE;
    v_confirmed_worker_cash NUMERIC(12, 2) := 0;
    v_pending_worker_cash NUMERIC(12, 2) := 0;
    v_prior_recovery_worker_cash NUMERIC(12, 2) := 0;
    v_admin_office_cash NUMERIC(12, 2) := 0;
    v_route_cash_expenses NUMERIC(12, 2) := 0;
    v_total_approved_expenses NUMERIC(12, 2) := 0;
    v_net_cash_deposit NUMERIC(12, 2) := 0;
    v_cash_diff NUMERIC(12, 2) := NULL;
BEGIN
    IF p_picklist_id IS NULL THEN
        RETURN jsonb_build_object('success', false, 'reason', 'picklist_id_null');
    END IF;

    SELECT * INTO v_pl
    FROM public.picklists
    WHERE id = p_picklist_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RETURN jsonb_build_object('success', false, 'reason', 'picklist_not_found');
    END IF;

    SELECT
        COALESCE(SUM(CASE
            WHEN pay.payment_mode = 'cash'
             AND pay.status IN ('collected', 'cleared')
             AND COALESCE(pay.verification_status, 'not_required') <> 'rejected'
             AND COALESCE(pay.collection_scope, 'unspecified') <> 'prior_outstanding'
             AND (pay.received_by_worker_id IS NOT NULL OR (pay.received_by_worker_id IS NULL AND pay.recorded_by_user_id IS NULL))
            THEN pay.amount ELSE 0
        END), 0),
        COALESCE(SUM(CASE
            WHEN pay.payment_mode = 'cash'
             AND (pay.status = 'pending' OR pay.verification_status = 'pending_verification')
             AND pay.status NOT IN ('reversed', 'cancelled', 'rejected', 'bounced')
             AND COALESCE(pay.verification_status, 'not_required') <> 'rejected'
             AND COALESCE(pay.collection_scope, 'unspecified') <> 'prior_outstanding'
             AND (pay.received_by_worker_id IS NOT NULL OR (pay.received_by_worker_id IS NULL AND pay.recorded_by_user_id IS NULL))
            THEN pay.amount ELSE 0
        END), 0),
        COALESCE(SUM(CASE
            WHEN pay.payment_mode = 'cash'
             AND pay.status IN ('collected', 'cleared')
             AND COALESCE(pay.verification_status, 'not_required') <> 'rejected'
             AND pay.collection_scope = 'prior_outstanding'
             AND (pay.received_by_worker_id IS NOT NULL OR (pay.received_by_worker_id IS NULL AND pay.recorded_by_user_id IS NULL))
            THEN pay.amount ELSE 0
        END), 0),
        COALESCE(SUM(CASE
            WHEN pay.payment_mode = 'cash'
             AND pay.status NOT IN ('reversed', 'cancelled', 'rejected', 'bounced')
             AND COALESCE(pay.verification_status, 'not_required') <> 'rejected'
             AND pay.received_by_worker_id IS NULL
             AND pay.recorded_by_user_id IS NOT NULL
             AND pay.recorded_by_role IN ('owner', 'master')
            THEN pay.amount ELSE 0
        END), 0)
    INTO
        v_confirmed_worker_cash,
        v_pending_worker_cash,
        v_prior_recovery_worker_cash,
        v_admin_office_cash
    FROM public.payments pay
    WHERE COALESCE(pay.collected_picklist_id, pay.picklist_id) = p_picklist_id;

    SELECT
        COALESCE(SUM(CASE
            WHEN e.status = 'approved'
             AND e.payment_method = 'cash'
             AND (e.funding_source = 'route_cash' OR (e.funding_source = 'unknown' AND e.expense_type = 'route_operating'))
            THEN e.amount ELSE 0
        END), 0),
        COALESCE(SUM(CASE WHEN e.status = 'approved' THEN e.amount ELSE 0 END), 0)
    INTO v_route_cash_expenses, v_total_approved_expenses
    FROM public.expenses e
    WHERE e.picklist_id = p_picklist_id;

    v_net_cash_deposit := ROUND(v_confirmed_worker_cash - v_route_cash_expenses, 2);
    IF v_pl.actual_cash_returned IS NOT NULL THEN
        v_cash_diff := ROUND(v_pl.actual_cash_returned - v_net_cash_deposit, 2);
    ELSE
        v_cash_diff := NULL;
    END IF;

    -- Finalized settlements must NEVER be silently rewritten by subsequent changes
    IF v_pl.status = 'completed'
       AND COALESCE(v_pl.financial_reconciliation_status, 'pending') = 'reconciled'
       AND NOT p_allow_finalized THEN
        RETURN jsonb_build_object(
            'success', true,
            'frozen_finalized', true,
            'picklist_id', p_picklist_id,
            'confirmed_worker_cash', v_confirmed_worker_cash,
            'pending_worker_cash', v_pending_worker_cash,
            'prior_outstanding_worker_cash', v_prior_recovery_worker_cash,
            'admin_office_cash', v_admin_office_cash,
            'route_cash_expenses', v_route_cash_expenses,
            'expected_cash', v_pl.expected_cash,
            'net_cash_deposit', v_pl.net_cash_deposit,
            'actual_cash_returned', v_pl.actual_cash_returned,
            'cash_discrepancy', v_pl.cash_discrepancy
        );
    END IF;

    UPDATE public.picklists
    SET expected_cash = ROUND(v_confirmed_worker_cash, 2),
        total_expenses = ROUND(v_total_approved_expenses, 2),
        net_cash_deposit = v_net_cash_deposit,
        cash_discrepancy = v_cash_diff,
        updated_at = now()
    WHERE id = p_picklist_id;

    RETURN jsonb_build_object(
        'success', true,
        'frozen_finalized', false,
        'picklist_id', p_picklist_id,
        'confirmed_worker_cash', ROUND(v_confirmed_worker_cash, 2),
        'pending_worker_cash', ROUND(v_pending_worker_cash, 2),
        'prior_outstanding_worker_cash', ROUND(v_prior_recovery_worker_cash, 2),
        'admin_office_cash', ROUND(v_admin_office_cash, 2),
        'route_cash_expenses', ROUND(v_route_cash_expenses, 2),
        'approved_expenses', ROUND(v_total_approved_expenses, 2),
        'net_cash_deposit', v_net_cash_deposit,
        'actual_cash_returned', v_pl.actual_cash_returned,
        'cash_discrepancy', v_cash_diff
    );
END;
$function$;

REVOKE ALL ON FUNCTION public._recompute_picklist_cash_reconciliation(UUID, BOOLEAN) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._recompute_picklist_cash_reconciliation(UUID, BOOLEAN) TO service_role;

-- ── 3. submit_route_checkin_and_reconciliation ──────────────────────────────
CREATE OR REPLACE FUNCTION public.submit_route_checkin_and_reconciliation(
    p_picklist_id uuid,
    p_worker_id uuid,
    p_return_items jsonb,
    p_actual_cash numeric DEFAULT NULL,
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
    v_pending_cash numeric(12, 2) := 0;
    v_expected_upi numeric(12, 2) := 0;
    v_expected_cheque numeric(12, 2) := 0;
    v_expected_credit numeric(12, 2) := 0;
    v_total_expenses numeric(12, 2) := 0;
    v_cash_expenses numeric(12, 2) := 0;
    v_net_cash_deposit numeric(12, 2) := 0;
    v_cash_diff numeric(12, 2) := NULL;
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
    v_actor text;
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

    IF p_actual_cash IS NOT NULL AND p_actual_cash < 0 THEN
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

    v_actor := COALESCE(auth.uid()::text, v_current_worker::text, v_picklist.worker_id::text, 'route_checkin');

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

    -- 2. Mandatory route check-in expenses: auto-approved, funded from route cash, non-reimbursable
    IF p_expenses IS NOT NULL AND jsonb_typeof(p_expenses) = 'array' AND jsonb_array_length(p_expenses) > 0 THEN
        FOR v_exp_item IN SELECT * FROM jsonb_array_elements(p_expenses) LOOP
            v_idx := v_idx + 1;
            v_exp_amt := ROUND(COALESCE((v_exp_item->>'amount')::numeric, 0), 2);
            IF v_exp_amt < 0 THEN
                RAISE EXCEPTION 'Negative expense amount is not allowed';
            END IF;
            v_exp_cat := COALESCE(NULLIF(trim(v_exp_item->>'category'), ''), 'Route Expense');
            v_exp_desc := v_exp_item->>'description';
            v_exp_method := COALESCE(NULLIF(trim(v_exp_item->>'payment_method'), ''), 'cash');
            IF v_exp_method <> 'cash' THEN
                v_exp_method := 'cash';
            END IF;

            IF v_exp_amt > 0 THEN
                INSERT INTO public.expenses (
                    category, amount, date, payment_method, description, worker_id, route_id,
                    picklist_id, expense_type, submission_source, funding_source,
                    status, reimbursement_status, visible_to_worker, idempotency_key,
                    approved_at, approved_by
                ) VALUES (
                    v_exp_cat, v_exp_amt, CURRENT_DATE, 'cash', v_exp_desc, v_picklist.worker_id, v_picklist.route_id,
                    p_picklist_id, 'route_operating', 'route_checkin', 'route_cash',
                    'approved', 'not_applicable', true,
                    'exp:' || p_picklist_id::text || ':' || v_idx::text,
                    now(), 'route_checkin:' || v_actor
                ) ON CONFLICT (idempotency_key) DO NOTHING;
            END IF;
        END LOOP;
    END IF;

    -- 3. Authoritative route cash & collection expectation
    -- Confirmed worker cash (excludes pending, reversed, rejected, admin office, and prior_outstanding)
    SELECT
        COALESCE(SUM(CASE
            WHEN pay.status IN ('collected', 'cleared')
            THEN pay.amount ELSE 0
        END), 0),
        COALESCE(SUM(CASE
            WHEN (pay.status = 'pending' OR pay.verification_status = 'pending_verification')
             AND pay.status NOT IN ('reversed', 'cancelled', 'rejected', 'bounced')
            THEN pay.amount ELSE 0
        END), 0)
    INTO v_expected_cash, v_pending_cash
    FROM public.payments pay
    WHERE COALESCE(pay.collected_picklist_id, pay.picklist_id) = p_picklist_id
      AND COALESCE(pay.collection_scope, 'unspecified') <> 'prior_outstanding'
      AND pay.payment_mode = 'cash'
      AND COALESCE(pay.verification_status, 'not_required') <> 'rejected'
      AND (
          pay.received_by_worker_id = v_picklist.worker_id
          OR (pay.received_by_worker_id IS NULL AND pay.recorded_by_user_id IS NULL)
      );

    SELECT COALESCE(SUM(amount), 0) INTO v_expected_upi
    FROM public.payments
    WHERE COALESCE(collected_picklist_id, picklist_id) = p_picklist_id
      AND COALESCE(collection_scope, 'unspecified') <> 'prior_outstanding'
      AND payment_mode = 'upi'
      AND status NOT IN ('reversed', 'bounced', 'cancelled', 'rejected')
      AND COALESCE(verification_status, 'not_required') <> 'rejected';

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
    FROM public.expenses
    WHERE picklist_id = p_picklist_id
      AND status = 'approved'
      AND payment_method = 'cash'
      AND funding_source = 'route_cash';

    v_net_cash_deposit := ROUND(v_expected_cash - v_cash_expenses, 2);
    IF p_actual_cash IS NOT NULL THEN
        v_cash_diff := ROUND(p_actual_cash - v_net_cash_deposit, 2);
        IF ABS(v_cash_diff) > 0.01 THEN
            v_has_cash_discrepancy := true;
        END IF;
    ELSE
        v_cash_diff := NULL;
    END IF;

    PERFORM public._recompute_financial_aggregates(NULL, NULL, p_picklist_id);

    IF p_actual_cash IS NULL THEN
        -- Missing cash declaration must NEVER be marked financially reconciled
        v_final_status := 'pending_reconciliation';
        v_final_fin_status := 'pending';
    ELSIF v_has_stock_discrepancy OR v_has_cash_discrepancy THEN
        v_final_status := 'pending_reconciliation';
        v_final_fin_status := 'discrepancy';
    ELSE
        v_final_status := 'completed';
        v_final_fin_status := 'reconciled';
    END IF;

    UPDATE public.picklists
    SET status = v_final_status,
        completed_at = CASE WHEN v_final_status = 'completed' THEN COALESCE(completed_at, now()) ELSE completed_at END,
        expected_cash = ROUND(v_expected_cash, 2),
        actual_cash_returned = CASE WHEN p_actual_cash IS NOT NULL THEN ROUND(p_actual_cash, 2) ELSE NULL END,
        cash_discrepancy = v_cash_diff,
        total_expenses = ROUND(v_total_expenses, 2),
        net_cash_deposit = v_net_cash_deposit,
        expected_upi = ROUND(v_expected_upi, 2),
        expected_cheque = ROUND(v_expected_cheque, 2),
        expected_credit = ROUND(v_expected_credit, 2),
        financial_reconciled_at = CASE WHEN v_final_fin_status = 'reconciled' THEN now() ELSE financial_reconciled_at END,
        reconciled_by_worker_id = v_picklist.worker_id,
        financial_reconciliation_status = v_final_fin_status,
        notes = COALESCE(p_stock_reason, p_cash_reason, notes),
        updated_at = now()
    WHERE id = p_picklist_id;

    PERFORM public.log_system_event(
        v_actor,
        CASE WHEN v_is_admin THEN 'Admin/Master' ELSE 'Worker' END,
        CASE WHEN v_is_admin THEN 'master' ELSE 'worker' END,
        'route_reconciliation',
        CASE WHEN v_has_stock_discrepancy OR v_has_cash_discrepancy THEN 'checkin_discrepancy_reported' ELSE 'route_closed' END,
        CASE WHEN v_has_stock_discrepancy OR v_has_cash_discrepancy THEN 'warning' ELSE 'success' END,
        'Route check-in submitted for picklist ' || p_picklist_id::text || '. Status: ' || v_final_status || '. Stock diff: ' || v_total_stock_discrepancy || ', Cash diff: ₹' || COALESCE(v_cash_diff::text, 'NOT_DECLARED'),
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
        'net_cash_deposit', v_net_cash_deposit,
        'pending_cash', ROUND(v_pending_cash, 2),
        'route_cash_expenses', ROUND(v_cash_expenses, 2),
        'requires_admin_review', (v_has_stock_discrepancy OR v_has_cash_discrepancy)
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.submit_route_checkin_and_reconciliation(uuid, uuid, jsonb, numeric, jsonb, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.submit_route_checkin_and_reconciliation(uuid, uuid, jsonb, numeric, jsonb, text, text) TO authenticated, service_role;

-- ── 4. create_expense_with_idempotency ──────────────────────────────────────
DROP FUNCTION IF EXISTS public.create_expense_with_idempotency(TEXT, NUMERIC, DATE, TEXT, TEXT, UUID, UUID, UUID, TEXT, TEXT, TEXT, BOOLEAN, TEXT, TEXT);

CREATE OR REPLACE FUNCTION public.create_expense_with_idempotency(
    p_category TEXT,
    p_amount NUMERIC,
    p_date DATE DEFAULT CURRENT_DATE,
    p_payment_method TEXT DEFAULT 'cash',
    p_description TEXT DEFAULT NULL,
    p_worker_id UUID DEFAULT NULL,
    p_route_id UUID DEFAULT NULL,
    p_picklist_id UUID DEFAULT NULL,
    p_expense_type TEXT DEFAULT 'route_operating',
    p_status TEXT DEFAULT 'pending',
    p_receipt_url TEXT DEFAULT NULL,
    p_visible_to_worker BOOLEAN DEFAULT true,
    p_idempotency_key TEXT DEFAULT NULL,
    p_actor_id TEXT DEFAULT NULL,
    p_funding_source TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
    v_existing record;
    v_resolved_route_id uuid := p_route_id;
    v_id uuid;
    v_status text;
    v_submission_source text;
    v_funding_source text;
    v_reimbursement_status text := 'unpaid';
    v_approved_at timestamptz := NULL;
    v_approved_by text := NULL;
    v_effective_worker uuid := p_worker_id;
    v_is_admin boolean := false;
    v_is_worker boolean := false;
    v_pl public.picklists%ROWTYPE;
BEGIN
    IF auth.role() = 'service_role' THEN
        v_is_admin := true;
    ELSE
        IF auth.uid() IS NULL THEN
            RAISE EXCEPTION 'Unauthorized: Authentication required.' USING ERRCODE = '42501';
        END IF;
        v_is_admin := public.is_current_user_admin_or_master();
        v_is_worker := public.is_current_user_worker();
        IF NOT v_is_admin AND NOT v_is_worker THEN
            RAISE EXCEPTION 'Unauthorized' USING ERRCODE = '42501';
        END IF;
    END IF;

    IF p_idempotency_key IS NOT NULL THEN
        SELECT * INTO v_existing
        FROM public.expenses
        WHERE idempotency_key = p_idempotency_key;

        IF FOUND THEN
            RETURN jsonb_build_object(
                'success', true,
                'already_recorded', true,
                'expense_id', v_existing.id,
                'status', v_existing.status,
                'submission_source', v_existing.submission_source,
                'funding_source', v_existing.funding_source,
                'reimbursement_status', v_existing.reimbursement_status,
                'amount', v_existing.amount,
                'category', v_existing.category
            );
        END IF;
    END IF;

    IF p_amount IS NULL OR p_amount <= 0 THEN
        RAISE EXCEPTION 'Expense amount must be greater than zero';
    END IF;

    IF p_payment_method NOT IN ('cash', 'upi', 'bank', 'other') THEN
        RAISE EXCEPTION 'Invalid expense payment method: %', p_payment_method;
    END IF;

    IF p_expense_type NOT IN ('route_operating', 'worker_personal') THEN
        RAISE EXCEPTION 'Invalid expense type: %', p_expense_type;
    END IF;

    IF v_is_admin THEN
        -- Server-enforced source: Admin Panel
        v_submission_source := 'admin_panel';
        v_status := 'approved';
        v_approved_at := now();
        v_approved_by := COALESCE(auth.uid()::text, p_actor_id, 'admin');

        v_funding_source := COALESCE(
            NULLIF(trim(p_funding_source), ''),
            CASE
                WHEN p_expense_type = 'worker_personal' THEN 'worker_personal'
                WHEN p_payment_method <> 'cash' THEN 'company_direct'
                WHEN p_picklist_id IS NULL THEN 'company_direct'
                ELSE 'company_direct'
            END
        );

        IF v_funding_source NOT IN ('route_cash', 'worker_personal', 'company_direct') THEN
            RAISE EXCEPTION 'Invalid funding_source: %', v_funding_source;
        END IF;

        IF v_funding_source = 'route_cash' AND (p_picklist_id IS NULL OR p_payment_method <> 'cash') THEN
            RAISE EXCEPTION 'route_cash funding requires a cash expense linked to a picklist.';
        END IF;

        v_reimbursement_status := CASE
            WHEN v_funding_source = 'worker_personal' AND v_effective_worker IS NOT NULL THEN 'unpaid'
            ELSE 'not_applicable'
        END;

        IF p_picklist_id IS NOT NULL AND v_resolved_route_id IS NULL THEN
            SELECT route_id INTO v_resolved_route_id FROM public.picklists WHERE id = p_picklist_id;
        END IF;
    ELSE
        -- Server-enforced source: Worker standalone Expenses Tab (ALWAYS pending Admin approval)
        v_submission_source := 'worker_expenses_tab';
        v_effective_worker := public.get_current_worker_id();
        IF v_effective_worker IS NULL THEN
            RAISE EXCEPTION 'Unauthorized: Worker profile not linked.' USING ERRCODE = '42501';
        END IF;

        v_status := 'pending';
        v_approved_at := NULL;
        v_approved_by := NULL;

        v_funding_source := CASE
            WHEN p_expense_type = 'worker_personal' THEN 'worker_personal'
            WHEN NULLIF(trim(p_funding_source), '') IN ('route_cash', 'worker_personal') THEN trim(p_funding_source)
            ELSE 'worker_personal'
        END;

        -- No reimbursement entitlement until Admin approves
        v_reimbursement_status := CASE
            WHEN v_funding_source = 'worker_personal' THEN 'unpaid'
            ELSE 'not_applicable'
        END;

        IF p_picklist_id IS NOT NULL THEN
            SELECT * INTO v_pl
            FROM public.picklists
            WHERE id = p_picklist_id
            FOR UPDATE;

            IF NOT FOUND THEN
                RAISE EXCEPTION 'Picklist % not found.', p_picklist_id;
            END IF;

            IF v_pl.worker_id IS DISTINCT FROM v_effective_worker THEN
                RAISE EXCEPTION 'Unauthorized: You can only submit expenses for your own assigned routes.'
                    USING ERRCODE = '42501';
            END IF;

            v_resolved_route_id := COALESCE(v_pl.route_id, p_route_id);

            IF EXISTS (
                SELECT 1 FROM public.expenses e
                WHERE e.picklist_id = p_picklist_id
                  AND e.worker_id = v_effective_worker
                  AND e.category = p_category
                  AND ROUND(e.amount, 2) = ROUND(p_amount, 2)
                  AND e.date = COALESCE(p_date, CURRENT_DATE)
                  AND COALESCE(trim(e.description), '') = COALESCE(trim(p_description), '')
                  AND e.status IN ('pending', 'approved')
            ) THEN
                RAISE EXCEPTION 'Duplicate expense submission detected for this route.';
            END IF;
        ELSE
            IF p_route_id IS NOT NULL AND NOT EXISTS (
                SELECT 1 FROM public.routes WHERE id = p_route_id AND assigned_worker_id = v_effective_worker
            ) THEN
                RAISE EXCEPTION 'Unauthorized: Route % is not assigned to you.', p_route_id USING ERRCODE = '42501';
            END IF;
        END IF;
    END IF;

    INSERT INTO public.expenses (
        category, amount, date, payment_method, description, worker_id, route_id,
        picklist_id, expense_type, submission_source, funding_source,
        status, reimbursement_status, receipt_url, visible_to_worker,
        idempotency_key, approved_at, approved_by
    ) VALUES (
        p_category, ROUND(p_amount, 2), COALESCE(p_date, CURRENT_DATE), p_payment_method, p_description,
        v_effective_worker, v_resolved_route_id, p_picklist_id, p_expense_type,
        v_submission_source, v_funding_source,
        v_status, v_reimbursement_status, p_receipt_url, COALESCE(p_visible_to_worker, true),
        p_idempotency_key, v_approved_at, v_approved_by
    )
    RETURNING id INTO v_id;

    -- Recompute picklist totals only if approved and picklist is not finalized
    IF v_status = 'approved' AND p_picklist_id IS NOT NULL THEN
        PERFORM public._recompute_picklist_cash_reconciliation(p_picklist_id, false);
    END IF;

    PERFORM public.log_system_event(
        COALESCE(auth.uid()::text, p_actor_id, v_effective_worker::text, 'system'),
        CASE WHEN v_is_admin THEN 'Admin/Master' ELSE 'Worker' END,
        'expense',
        'expense_created',
        'success',
        'Expense ' || v_id || ' of ₹' || ROUND(p_amount, 2) || ' (' || p_category || ') created [' || v_submission_source || '/' || v_funding_source || '] with status: ' || v_status,
        'expense',
        v_id::text
    );

    RETURN jsonb_build_object(
        'success', true,
        'expense_id', v_id,
        'status', v_status,
        'submission_source', v_submission_source,
        'funding_source', v_funding_source,
        'reimbursement_status', v_reimbursement_status,
        'amount', ROUND(p_amount, 2),
        'category', p_category,
        'is_approved', (v_status = 'approved')
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.create_expense_with_idempotency(TEXT, NUMERIC, DATE, TEXT, TEXT, UUID, UUID, UUID, TEXT, TEXT, TEXT, BOOLEAN, TEXT, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_expense_with_idempotency(TEXT, NUMERIC, DATE, TEXT, TEXT, UUID, UUID, UUID, TEXT, TEXT, TEXT, BOOLEAN, TEXT, TEXT, TEXT) TO authenticated, service_role;

-- ── 5. approve_expense / reject_expense / reverse_expense ───────────────────
DROP FUNCTION IF EXISTS public.approve_expense(UUID, TEXT);

CREATE OR REPLACE FUNCTION public.approve_expense(
    p_expense_id UUID,
    p_actor_id TEXT DEFAULT NULL,
    p_funding_source TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
    v_expense record;
    v_actor text;
    v_funding text;
    v_reimb text;
BEGIN
    IF auth.role() <> 'service_role' AND NOT public.is_current_user_admin_or_master() THEN
        RAISE EXCEPTION 'Unauthorized: Only Owner or Master may approve expenses.' USING ERRCODE = '42501';
    END IF;

    v_actor := COALESCE(auth.uid()::text, p_actor_id, 'admin');

    SELECT * INTO v_expense
    FROM public.expenses
    WHERE id = p_expense_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Expense % not found', p_expense_id;
    END IF;

    IF v_expense.status = 'approved' THEN
        RETURN jsonb_build_object(
            'success', true,
            'already_approved', true,
            'expense_id', p_expense_id,
            'status', 'approved',
            'funding_source', v_expense.funding_source,
            'reimbursement_status', v_expense.reimbursement_status
        );
    END IF;

    IF v_expense.status = 'reversed' THEN
        RAISE EXCEPTION 'Cannot approve a reversed expense %', p_expense_id;
    END IF;

    IF v_expense.status = 'rejected' THEN
        RAISE EXCEPTION 'Cannot approve a rejected expense % directly. Create a new expense request.', p_expense_id;
    END IF;

    v_funding := COALESCE(
        NULLIF(trim(p_funding_source), ''),
        NULLIF(v_expense.funding_source, 'unknown'),
        CASE
            WHEN v_expense.expense_type = 'worker_personal' THEN 'worker_personal'
            WHEN v_expense.payment_method <> 'cash' THEN 'company_direct'
            ELSE 'route_cash'
        END
    );

    IF v_funding NOT IN ('route_cash', 'worker_personal', 'company_direct') THEN
        RAISE EXCEPTION 'Invalid funding_source: %', v_funding;
    END IF;

    IF v_funding = 'route_cash' AND (v_expense.picklist_id IS NULL OR v_expense.payment_method <> 'cash') THEN
        RAISE EXCEPTION 'route_cash funding requires a cash expense linked to a picklist.';
    END IF;

    v_reimb := CASE
        WHEN v_funding = 'worker_personal' AND v_expense.worker_id IS NOT NULL THEN 'unpaid'
        ELSE 'not_applicable'
    END;

    UPDATE public.expenses
    SET status = 'approved',
        funding_source = v_funding,
        reimbursement_status = v_reimb,
        approved_at = now(),
        approved_by = v_actor,
        updated_at = now()
    WHERE id = p_expense_id;

    IF v_expense.picklist_id IS NOT NULL THEN
        PERFORM public._recompute_picklist_cash_reconciliation(v_expense.picklist_id, false);
    END IF;

    PERFORM public.log_system_event(
        v_actor,
        'Admin/Master',
        'expense',
        'expense_approved',
        'success',
        'Expense ' || p_expense_id || ' of ₹' || v_expense.amount || ' (' || v_expense.category || ') approved [' || v_funding || '] by ' || v_actor,
        'expense',
        p_expense_id::text
    );

    RETURN jsonb_build_object(
        'success', true,
        'expense_id', p_expense_id,
        'status', 'approved',
        'funding_source', v_funding,
        'reimbursement_status', v_reimb,
        'amount', v_expense.amount
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.approve_expense(UUID, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.approve_expense(UUID, TEXT, TEXT) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.reject_expense(
    p_expense_id UUID,
    p_actor_id TEXT DEFAULT NULL,
    p_reason TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
    v_expense record;
    v_actor text;
BEGIN
    IF auth.role() <> 'service_role' AND NOT public.is_current_user_admin_or_master() THEN
        RAISE EXCEPTION 'Unauthorized: Only Owner or Master may reject expenses.' USING ERRCODE = '42501';
    END IF;

    v_actor := COALESCE(auth.uid()::text, p_actor_id, 'admin');

    SELECT * INTO v_expense
    FROM public.expenses
    WHERE id = p_expense_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Expense % not found', p_expense_id;
    END IF;

    IF v_expense.status = 'rejected' THEN
        RETURN jsonb_build_object(
            'success', true,
            'already_rejected', true,
            'expense_id', p_expense_id,
            'status', 'rejected'
        );
    END IF;

    IF v_expense.status = 'approved' THEN
        RAISE EXCEPTION 'Cannot reject an already approved expense %. Use reverse_expense instead.', p_expense_id;
    END IF;

    IF v_expense.status = 'reversed' THEN
        RAISE EXCEPTION 'Expense % is already reversed', p_expense_id;
    END IF;

    UPDATE public.expenses
    SET status = 'rejected',
        reimbursement_status = 'not_applicable',
        rejected_at = now(),
        rejected_by = v_actor,
        rejection_reason = p_reason,
        updated_at = now()
    WHERE id = p_expense_id;

    PERFORM public.log_system_event(
        v_actor,
        'Admin/Master',
        'expense',
        'expense_rejected',
        'success',
        'Expense ' || p_expense_id || ' of ₹' || v_expense.amount || ' rejected. Reason: ' || COALESCE(p_reason, 'Unspecified'),
        'expense',
        p_expense_id::text
    );

    RETURN jsonb_build_object(
        'success', true,
        'expense_id', p_expense_id,
        'status', 'rejected',
        'amount', v_expense.amount
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.reject_expense(UUID, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.reject_expense(UUID, TEXT, TEXT) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.reverse_expense(
    p_expense_id UUID,
    p_actor_id TEXT DEFAULT NULL,
    p_reason TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
    v_expense record;
    v_actor text;
BEGIN
    IF auth.role() <> 'service_role' AND NOT public.is_current_user_admin_or_master() THEN
        RAISE EXCEPTION 'Unauthorized: Only Owner or Master may reverse expenses.' USING ERRCODE = '42501';
    END IF;

    v_actor := COALESCE(auth.uid()::text, p_actor_id, 'admin');

    SELECT * INTO v_expense
    FROM public.expenses
    WHERE id = p_expense_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Expense % not found', p_expense_id;
    END IF;

    IF v_expense.status = 'reversed' THEN
        RETURN jsonb_build_object(
            'success', true,
            'already_reversed', true,
            'expense_id', p_expense_id,
            'status', 'reversed'
        );
    END IF;

    IF v_expense.status <> 'approved' THEN
        RAISE EXCEPTION 'Only approved expenses can be reversed. Expense % is in status %', p_expense_id, v_expense.status;
    END IF;

    IF p_reason IS NULL OR trim(p_reason) = '' THEN
        RAISE EXCEPTION 'Reversal reason is required when reversing an expense.';
    END IF;

    UPDATE public.expenses
    SET status = 'reversed',
        reimbursement_status = 'not_applicable',
        reversed_at = now(),
        reversed_by = v_actor,
        reversal_reason = p_reason,
        updated_at = now()
    WHERE id = p_expense_id;

    IF v_expense.picklist_id IS NOT NULL THEN
        PERFORM public._recompute_picklist_cash_reconciliation(v_expense.picklist_id, false);
    END IF;

    PERFORM public.log_system_event(
        v_actor,
        'Admin/Master',
        'expense',
        'expense_reversed',
        'warning',
        'Expense ' || p_expense_id || ' of ₹' || v_expense.amount || ' reversed. Reason: ' || p_reason,
        'expense',
        p_expense_id::text
    );

    RETURN jsonb_build_object(
        'success', true,
        'expense_id', p_expense_id,
        'status', 'reversed',
        'amount', v_expense.amount
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.reverse_expense(UUID, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.reverse_expense(UUID, TEXT, TEXT) TO authenticated, service_role;

-- ── 6. approve_worker_payment_with_ledger & reject_worker_payment_with_ledger ──
CREATE OR REPLACE FUNCTION public.approve_worker_payment_with_ledger(
    p_payment_id UUID,
    p_actor_id TEXT DEFAULT NULL,
    p_notes TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
    v_actor_uid uuid;
    v_actor text;
    v_pre_pay record;
    v_pre_del_picklist_id uuid := NULL;
    v_target_pl_id uuid := NULL;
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

    SELECT id, party_id, delivery_id, invoice_id, picklist_id, collected_picklist_id, payment_mode
    INTO v_pre_pay
    FROM public.payments WHERE id = p_payment_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Payment % not found', p_payment_id;
    END IF;

    IF v_pre_pay.delivery_id IS NOT NULL AND v_pre_pay.picklist_id IS NULL THEN
        SELECT picklist_id INTO v_pre_del_picklist_id FROM public.deliveries WHERE id = v_pre_pay.delivery_id;
    END IF;

    v_target_pl_id := COALESCE(v_pre_pay.collected_picklist_id, v_pre_pay.picklist_id, v_pre_del_picklist_id);

    PERFORM 1 FROM public.parties WHERE id = v_pre_pay.party_id FOR UPDATE;
    IF v_target_pl_id IS NOT NULL THEN
        PERFORM 1 FROM public.picklists WHERE id = v_target_pl_id FOR UPDATE;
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

    PERFORM public._recompute_financial_aggregates(v_payment.delivery_id, v_payment.invoice_id, v_target_pl_id);
    IF v_target_pl_id IS NOT NULL THEN
        PERFORM public._recompute_picklist_cash_reconciliation(v_target_pl_id, false);
    END IF;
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
$function$;

REVOKE ALL ON FUNCTION public.approve_worker_payment_with_ledger(UUID, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.approve_worker_payment_with_ledger(UUID, TEXT, TEXT) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.reject_worker_payment_with_ledger(
    p_payment_id UUID,
    p_reason TEXT,
    p_actor_id TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
    v_actor_uid uuid;
    v_actor text;
    v_pre_pay record;
    v_pre_del_picklist_id uuid := NULL;
    v_target_pl_id uuid := NULL;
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

    SELECT id, party_id, delivery_id, invoice_id, picklist_id, collected_picklist_id, payment_mode
    INTO v_pre_pay
    FROM public.payments WHERE id = p_payment_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Payment % not found', p_payment_id;
    END IF;
    IF v_pre_pay.delivery_id IS NOT NULL AND v_pre_pay.picklist_id IS NULL THEN
        SELECT picklist_id INTO v_pre_del_picklist_id FROM public.deliveries WHERE id = v_pre_pay.delivery_id;
    END IF;

    v_target_pl_id := COALESCE(v_pre_pay.collected_picklist_id, v_pre_pay.picklist_id, v_pre_del_picklist_id);

    PERFORM 1 FROM public.parties WHERE id = v_pre_pay.party_id FOR UPDATE;
    IF v_target_pl_id IS NOT NULL THEN
        SELECT * INTO v_pl_rec FROM public.picklists WHERE id = v_target_pl_id FOR UPDATE;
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

    PERFORM public._recompute_financial_aggregates(v_payment.delivery_id, v_payment.invoice_id, v_target_pl_id);
    IF v_target_pl_id IS NOT NULL THEN
        PERFORM public._recompute_picklist_cash_reconciliation(v_target_pl_id, false);
    END IF;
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
$function$;

REVOKE ALL ON FUNCTION public.reject_worker_payment_with_ledger(UUID, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.reject_worker_payment_with_ledger(UUID, TEXT, TEXT) TO authenticated, service_role;

-- ── 7. admin_authorize_route_reconciliation ─────────────────────────────────
CREATE OR REPLACE FUNCTION public.admin_authorize_route_reconciliation(
  p_picklist_id uuid,
  p_action text, -- 'approve' or 'reject'
  p_notes text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_picklist record;
  v_ex record;
  v_adj_count integer := 0;
  v_recon_res jsonb;
BEGIN
  IF auth.role() <> 'service_role' AND NOT public.is_current_user_admin_or_master() THEN
    RAISE EXCEPTION 'Unauthorized: Only Admin or Master can authorize route reconciliations' USING ERRCODE = '42501';
  END IF;

  SELECT * INTO v_picklist
  FROM public.picklists
  WHERE id = p_picklist_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Picklist % not found', p_picklist_id;
  END IF;

  IF v_picklist.status = 'completed' AND v_picklist.financial_reconciliation_status = 'reconciled' THEN
    RETURN jsonb_build_object(
      'success', true,
      'already_reconciled', true,
      'status', 'completed',
      'message', 'Picklist is already reconciled and completed'
    );
  END IF;

  IF p_action = 'approve' THEN
    FOR v_ex IN
      SELECT * FROM public.route_stock_exceptions
      WHERE picklist_id = p_picklist_id
        AND exception_type = 'checkin_discrepancy'
        AND status = 'open'
    LOOP
      IF v_ex.shortage_quantity <> 0 THEN
        INSERT INTO public.inventory_movements (
          product_id, sku, movement_type, quantity, direction,
          from_location, to_location, picklist_id, route_id,
          reference_number, idempotency_key, notes
        ) VALUES (
          v_ex.product_id, v_ex.sku, 'inventory_adjustment',
          ABS(v_ex.shortage_quantity),
          CASE WHEN v_ex.shortage_quantity > 0 THEN 'out' ELSE 'in' END,
          CASE WHEN v_ex.shortage_quantity > 0 THEN 'vehicle' ELSE 'adjustment' END,
          CASE WHEN v_ex.shortage_quantity > 0 THEN 'adjustment' ELSE 'vehicle' END,
          p_picklist_id, v_picklist.route_id,
          'ADJ:' || p_picklist_id::text,
          'adj:' || p_picklist_id::text || ':' || v_ex.id::text,
          'Authorized by supervisor: ' || COALESCE(p_notes, v_ex.notes, 'Reconciliation approved')
        ) ON CONFLICT (idempotency_key) DO NOTHING;

        v_adj_count := v_adj_count + 1;
      END IF;

      UPDATE public.route_stock_exceptions
      SET status = 'approved',
          notes = COALESCE(notes, '') || ' [Approved by Admin/Master: ' || COALESCE(p_notes, 'OK') || ']'
      WHERE id = v_ex.id;
    END LOOP;

    -- Recompute cash figures from authoritative payments & route_cash expenses (preserves actual_cash_returned)
    v_recon_res := public._recompute_picklist_cash_reconciliation(p_picklist_id, true);

    UPDATE public.picklists
    SET status = 'completed',
        financial_reconciliation_status = 'reconciled',
        completed_at = COALESCE(completed_at, now()),
        financial_reconciled_at = now(),
        notes = CASE WHEN p_notes IS NOT NULL THEN COALESCE(notes, '') || ' [Admin: ' || p_notes || ']' ELSE notes END,
        updated_at = now()
    WHERE id = p_picklist_id;

    PERFORM public.log_system_event(
      COALESCE(auth.uid()::text, 'admin'),
      'Admin/Master',
      'route_reconciliation',
      'reconciliation_authorized',
      'success',
      'Route reconciliation authorized by Admin/Master for picklist ' || p_picklist_id::text || '. Adjustments created: ' || v_adj_count,
      'picklist',
      p_picklist_id::text
    );

    RETURN jsonb_build_object(
      'success', true,
      'status', 'completed',
      'adjustments_created', v_adj_count,
      'reconciliation', v_recon_res,
      'message', 'Route reconciliation authorized and closed successfully'
    );

  ELSIF p_action = 'reject' THEN
    UPDATE public.route_stock_exceptions
    SET status = 'rejected',
        notes = COALESCE(notes, '') || ' [Rejected: ' || COALESCE(p_notes, 'Discrepancy rejected by supervisor') || ']'
    WHERE picklist_id = p_picklist_id AND status = 'open';

    UPDATE public.picklists
    SET notes = COALESCE(notes, '') || ' [Reconciliation Rejected: ' || COALESCE(p_notes, '') || ']',
        updated_at = now()
    WHERE id = p_picklist_id;

    PERFORM public.log_system_event(
      COALESCE(auth.uid()::text, 'admin'),
      'Admin/Master',
      'route_reconciliation',
      'reconciliation_rejected',
      'warning',
      'Route reconciliation rejected by Admin/Master for picklist ' || p_picklist_id::text || '. Reason: ' || COALESCE(p_notes, 'Unspecified'),
      'picklist',
      p_picklist_id::text
    );

    RETURN jsonb_build_object(
      'success', true,
      'status', v_picklist.status,
      'message', 'Route reconciliation discrepancy flagged as rejected'
    );
  ELSE
    RAISE EXCEPTION 'Invalid action: %', p_action;
  END IF;
END;
$function$;

REVOKE ALL ON FUNCTION public.admin_authorize_route_reconciliation(uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_authorize_route_reconciliation(uuid, text, text) TO authenticated, service_role;

-- ── 8. get_route_profitability (fix actual_cash_returned, __ARCH_, funding) ─
CREATE OR REPLACE FUNCTION public.get_route_profitability(
    p_route_id UUID DEFAULT NULL,
    p_picklist_id UUID DEFAULT NULL,
    p_start_date DATE DEFAULT NULL,
    p_end_date DATE DEFAULT NULL,
    p_worker_id UUID DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
    v_result jsonb := '[]'::jsonb;
    v_row record;
    v_totals record;
BEGIN
    IF auth.role() <> 'service_role' THEN
        IF auth.uid() IS NULL OR NOT public.is_current_user_admin_or_master() THEN
            RAISE EXCEPTION 'Unauthorized: Only Owner or Master may access route profitability reports.' USING ERRCODE = '42501';
        END IF;
    END IF;

    FOR v_row IN
        WITH sku_wac AS (
            SELECT
                upper(im.sku) AS sku,
                CASE
                    WHEN NOT BOOL_OR(upper(trim(COALESCE(spi.uom, prod.uom, 'DOZ'))) NOT IN ('DOZ', 'DZ', 'DOZEN', 'EA', 'PCS', 'PC', 'UNIT', 'NOS'))
                         AND SUM(CASE WHEN upper(trim(COALESCE(spi.uom, prod.uom, 'DOZ'))) IN ('DOZ', 'DZ', 'DOZEN') THEN im.quantity * 12.0
                                      WHEN upper(trim(COALESCE(spi.uom, prod.uom, 'DOZ'))) IN ('EA', 'PCS', 'PC', 'UNIT', 'NOS') THEN im.quantity ELSE 0 END) > 0
                         AND SUM(im.total_cost) > 0
                    THEN ROUND((
                        SUM(im.total_cost) /
                        SUM(CASE WHEN upper(trim(COALESCE(spi.uom, prod.uom, 'DOZ'))) IN ('DOZ', 'DZ', 'DOZEN') THEN im.quantity * 12.0
                                 WHEN upper(trim(COALESCE(spi.uom, prod.uom, 'DOZ'))) IN ('EA', 'PCS', 'PC', 'UNIT', 'NOS') THEN im.quantity ELSE 0 END)
                    )::numeric, 4)
                    ELSE NULL
                END AS cost_per_ea
            FROM public.inventory_movements im
            LEFT JOIN public.sap_purchase_import_items spi ON spi.movement_id = im.id
            LEFT JOIN public.products prod ON prod.id = im.product_id
            WHERE im.movement_type = 'purchase_inward'
              AND im.total_cost > 0
              AND im.quantity > 0
            GROUP BY upper(im.sku)
        ),
        picklist_items_cogs AS (
            SELECT
                d.picklist_id,
                COALESCE(SUM(di.delivered_qty * di.rate), 0) AS items_sales_val,
                COALESCE(SUM(CASE WHEN sw.cost_per_ea IS NOT NULL THEN di.delivered_qty * sw.cost_per_ea ELSE 0 END), 0) AS total_cogs,
                COALESCE(SUM(CASE WHEN sw.cost_per_ea IS NOT NULL THEN di.delivered_qty * di.rate ELSE 0 END), 0) AS covered_sales_val,
                COUNT(CASE WHEN sw.cost_per_ea IS NULL AND di.delivered_qty > 0 THEN 1 END) AS missing_cost_items_count
            FROM public.delivery_items di
            JOIN public.deliveries d ON d.id = di.delivery_id
            LEFT JOIN sku_wac sw ON sw.sku = upper(di.sku)
            WHERE d.status IN ('delivered', 'partial')
            GROUP BY d.picklist_id
        ),
        del_covered AS (
            SELECT
                d.id AS delivery_id,
                COALESCE((
                    SELECT SUM(x.amt) FROM (
                        SELECT ipa.allocated_amount AS amt
                        FROM public.invoice_payment_allocations ipa
                        WHERE ipa.delivery_id = d.id AND ipa.allocation_status IN ('active', 'pending')
                        UNION ALL
                        SELECT pay.amount AS amt
                        FROM public.payments pay
                        WHERE pay.delivery_id = d.id
                          AND (public._is_payment_realized(pay.payment_mode, pay.status, pay.verification_status)
                               OR public._is_payment_pending_settlement(pay.payment_mode, pay.status, pay.verification_status))
                          AND NOT EXISTS (SELECT 1 FROM public.invoice_payment_allocations ipa2 WHERE ipa2.payment_id = pay.id)
                    ) x
                ), 0) AS covered_amt
            FROM public.deliveries d
            WHERE d.status IN ('delivered', 'partial')
        ),
        picklist_parties_agg AS (
            SELECT
                pl.id AS picklist_id,
                (SELECT COUNT(DISTINCT u.party_id) FROM (
                    SELECT pp.party_id FROM public.picklist_parties pp WHERE pp.picklist_id = pl.id
                    UNION
                    SELECT d.party_id FROM public.deliveries d WHERE d.picklist_id = pl.id
                ) u) AS authoritative_parties_count,
                (SELECT COUNT(*) FROM (
                    SELECT d.party_id FROM public.deliveries d WHERE d.picklist_id = pl.id
                    GROUP BY d.party_id HAVING BOOL_AND(d.status IN ('delivered', 'partial', 'refused', 'failed', 'cancelled'))
                ) cp) AS authoritative_completed_parties
            FROM public.picklists pl
            WHERE pl.picklist_number !~ '__ARCH_[0-9]{14}$'
        ),
        picklist_stock_agg AS (
            SELECT
                rse.picklist_id,
                COUNT(*) FILTER (WHERE rse.status = 'open' OR rse.exception_type = 'checkin_discrepancy') AS stock_exceptions_count
            FROM public.route_stock_exceptions rse
            GROUP BY rse.picklist_id
        ),
        picklist_rev AS (
            SELECT
                p.id AS picklist_id,
                p.picklist_number,
                p.date,
                p.route_id,
                r.name AS route_name,
                r.code AS route_code,
                p.worker_id,
                w.name AS worker_name,
                COALESCE(p.total_amount, 0) AS ordered_revenue,
                COALESCE(SUM(CASE WHEN d.status IN ('delivered', 'partial') THEN COALESCE(d.delivered_amount, 0) ELSE 0 END), 0) AS delivered_revenue,
                COALESCE(SUM(CASE
                    WHEN d.status IN ('delivered', 'partial') AND (COALESCE(d.is_explicit_credit, false) OR COALESCE(d.payment_mode, '') = 'credit')
                    THEN GREATEST(0, COALESCE(d.delivered_amount, 0) - COALESCE(dc.covered_amt, 0))
                    ELSE 0
                END), 0) AS explicit_credit,
                COALESCE(SUM(CASE
                    WHEN d.status IN ('delivered', 'partial') AND NOT (COALESCE(d.is_explicit_credit, false) OR COALESCE(d.payment_mode, '') = 'credit')
                    THEN GREATEST(0, COALESCE(d.delivered_amount, 0) - COALESCE(dc.covered_amt, 0))
                    ELSE 0
                END), 0) AS unclassified_pending,
                COALESCE(SUM(CASE
                    WHEN d.status IN ('delivered', 'partial')
                    THEN GREATEST(0, COALESCE(d.delivered_amount, 0) - COALESCE(dc.covered_amt, 0))
                    ELSE 0
                END), 0) AS credit_sales,
                p.financial_reconciliation_status AS financial_status,
                p.cash_discrepancy,
                p.actual_cash_returned,
                p.net_cash_deposit AS stored_net_cash_deposit,
                p.financial_reconciled_at AS reconciled_at
            FROM public.picklists p
            JOIN public.routes r ON r.id = p.route_id
            LEFT JOIN public.workers w ON w.id = p.worker_id
            LEFT JOIN public.deliveries d ON d.picklist_id = p.id
            LEFT JOIN del_covered dc ON dc.delivery_id = d.id
            WHERE p.picklist_number !~ '__ARCH_[0-9]{14}$'
              AND (p_route_id IS NULL OR p.route_id = p_route_id)
              AND (p_picklist_id IS NULL OR p.id = p_picklist_id)
              AND (p_start_date IS NULL OR p.date >= p_start_date)
              AND (p_end_date IS NULL OR p.date <= p_end_date)
              AND (p_worker_id IS NULL OR p.worker_id = p_worker_id)
            GROUP BY p.id, p.picklist_number, p.date, p.route_id, r.name, r.code, p.worker_id, w.name, p.total_amount, p.financial_reconciliation_status, p.cash_discrepancy, p.actual_cash_returned, p.net_cash_deposit, p.financial_reconciled_at
        ),
        picklist_pay AS (
            SELECT
                COALESCE(pay.collected_picklist_id, pay.picklist_id) AS pl_id,
                COALESCE(SUM(CASE WHEN pay.payment_mode = 'cash' AND pay.status IN ('collected', 'cleared') AND COALESCE(pay.verification_status, 'not_required') <> 'rejected' THEN pay.amount ELSE 0 END), 0) AS cash_collected,
                COALESCE(SUM(CASE WHEN pay.payment_mode = 'cash' AND pay.status IN ('collected', 'cleared')
                                  AND COALESCE(pay.verification_status, 'not_required') <> 'rejected'
                                  AND COALESCE(pay.collection_scope, 'unspecified') <> 'prior_outstanding'
                                  AND (pay.received_by_worker_id IS NOT NULL OR (pay.received_by_worker_id IS NULL AND pay.recorded_by_user_id IS NULL)) THEN pay.amount ELSE 0 END), 0) AS worker_held_cash,
                COALESCE(SUM(CASE WHEN pay.payment_mode = 'cash'
                                  AND (pay.status = 'pending' OR pay.verification_status = 'pending_verification')
                                  AND pay.status NOT IN ('reversed', 'bounced', 'cancelled', 'rejected')
                                  AND COALESCE(pay.verification_status, 'not_required') <> 'rejected' THEN pay.amount ELSE 0 END), 0) AS pending_cash,
                COALESCE(SUM(CASE WHEN public._is_payment_realized(pay.payment_mode, pay.status, pay.verification_status)
                                  AND pay.recorded_by_role IN ('owner', 'master') AND pay.received_by_worker_id IS NULL THEN pay.amount ELSE 0 END), 0) AS admin_office_collections,
                COALESCE(SUM(CASE WHEN pay.payment_mode = 'upi' AND pay.status NOT IN ('reversed', 'bounced', 'cancelled', 'rejected')
                                  AND COALESCE(pay.verification_status, 'not_required') <> 'rejected' THEN pay.amount ELSE 0 END), 0) AS online_payments_recorded,
                COALESCE(SUM(CASE WHEN pay.payment_mode = 'upi' AND (pay.status = 'pending' OR pay.verification_status = 'pending_verification')
                                  AND pay.status NOT IN ('reversed', 'bounced', 'cancelled', 'rejected') THEN pay.amount ELSE 0 END), 0) AS upi_pending_verification,
                COALESCE(SUM(CASE WHEN pay.payment_mode = 'upi' AND pay.status IN ('cleared', 'collected') AND pay.verification_status = 'verified' THEN pay.amount ELSE 0 END), 0) AS verified_online_payments,
                COALESCE(SUM(CASE WHEN pay.payment_mode = 'cheque' AND pay.status NOT IN ('reversed', 'bounced', 'cancelled', 'rejected') THEN pay.amount ELSE 0 END), 0) AS cheques_received,
                COALESCE(SUM(CASE WHEN pay.payment_mode = 'cheque' AND pay.status = 'cleared' THEN pay.amount ELSE 0 END), 0) AS cheque_cleared,
                COALESCE(SUM(CASE WHEN pay.payment_mode = 'cheque' AND pay.status = 'pending' THEN pay.amount ELSE 0 END), 0) AS cheque_pending,
                COALESCE(SUM(CASE WHEN pay.payment_mode = 'cheque' AND pay.status = 'bounced' THEN pay.amount ELSE 0 END), 0) AS cheque_bounced,
                COALESCE(SUM(CASE WHEN public._is_payment_realized(pay.payment_mode, pay.status, pay.verification_status) THEN pay.amount ELSE 0 END), 0) AS total_collected,
                COALESCE(SUM(CASE WHEN pay.collection_scope = 'prior_outstanding' AND public._is_payment_realized(pay.payment_mode, pay.status, pay.verification_status) THEN pay.amount ELSE 0 END), 0) AS prior_outstanding_recoveries
            FROM public.payments pay
            WHERE COALESCE(pay.collected_picklist_id, pay.picklist_id) IS NOT NULL
            GROUP BY COALESCE(pay.collected_picklist_id, pay.picklist_id)
        ),
        picklist_exp AS (
            SELECT
                e.picklist_id,
                COALESCE(SUM(CASE WHEN e.status = 'approved' THEN e.amount ELSE 0 END), 0) AS approved_expenses,
                COALESCE(SUM(CASE WHEN e.status = 'approved' AND e.payment_method = 'cash' AND (e.funding_source = 'route_cash' OR (e.funding_source = 'unknown' AND e.expense_type = 'route_operating')) THEN e.amount ELSE 0 END), 0) AS route_cash_expenses,
                COALESCE(SUM(CASE WHEN e.status = 'approved' AND e.payment_method = 'cash' THEN e.amount ELSE 0 END), 0) AS cash_expenses,
                COALESCE(SUM(CASE WHEN e.status = 'approved' AND e.payment_method <> 'cash' THEN e.amount ELSE 0 END), 0) AS non_cash_expenses,
                COALESCE(SUM(CASE WHEN e.status = 'pending' THEN e.amount ELSE 0 END), 0) AS pending_expenses
            FROM public.expenses e
            WHERE e.picklist_id IS NOT NULL
            GROUP BY e.picklist_id
        )
        SELECT
            pr.*,
            ppa.authoritative_parties_count,
            ppa.authoritative_completed_parties,
            COALESCE(psa.stock_exceptions_count, 0) AS stock_exceptions_count,
            COALESCE(pp.total_collected, 0) AS total_collected,
            COALESCE(pp.cash_collected, 0) AS cash_collected,
            COALESCE(pp.worker_held_cash, 0) AS worker_held_cash,
            COALESCE(pp.pending_cash, 0) AS pending_cash,
            COALESCE(pp.admin_office_collections, 0) AS admin_office_collections,
            COALESCE(pp.online_payments_recorded, 0) AS online_payments_recorded,
            COALESCE(pp.upi_pending_verification, 0) AS upi_pending_verification,
            COALESCE(pp.verified_online_payments, 0) AS verified_online_payments,
            COALESCE(pp.cheques_received, 0) AS cheques_received,
            COALESCE(pp.cheque_cleared, 0) AS cheque_cleared,
            COALESCE(pp.cheque_pending, 0) AS cheque_pending,
            COALESCE(pp.cheque_bounced, 0) AS cheque_bounced,
            COALESCE(pp.prior_outstanding_recoveries, 0) AS prior_outstanding_recoveries,
            COALESCE(pe.approved_expenses, 0) AS approved_expenses,
            COALESCE(pe.route_cash_expenses, 0) AS route_cash_expenses,
            COALESCE(pe.cash_expenses, 0) AS cash_expenses,
            COALESCE(pe.non_cash_expenses, 0) AS non_cash_expenses,
            COALESCE(pe.pending_expenses, 0) AS pending_expenses,
            ROUND(COALESCE(pp.worker_held_cash, 0) - COALESCE(pe.route_cash_expenses, 0), 2) AS expected_cash,
            COALESCE(pic.total_cogs, 0) AS cogs,
            (pr.delivered_revenue - COALESCE(pic.total_cogs, 0)) AS gross_profit,
            (pr.delivered_revenue - COALESCE(pic.total_cogs, 0) - COALESCE(pe.approved_expenses, 0)) AS net_profit,
            CASE WHEN pr.delivered_revenue > 0 THEN ROUND(((pr.delivered_revenue - COALESCE(pic.total_cogs, 0)) / pr.delivered_revenue * 100)::numeric, 2) ELSE 0 END AS gross_margin_pct,
            CASE WHEN pr.delivered_revenue > 0 THEN ROUND(((pr.delivered_revenue - COALESCE(pic.total_cogs, 0) - COALESCE(pe.approved_expenses, 0)) / pr.delivered_revenue * 100)::numeric, 2) ELSE 0 END AS net_margin_pct,
            CASE WHEN COALESCE(pic.items_sales_val, 0) > 0 THEN ROUND((COALESCE(pic.covered_sales_val, 0) / pic.items_sales_val * 100)::numeric, 1) ELSE 0 END AS cogs_coverage_pct,
            CASE WHEN COALESCE(pic.missing_cost_items_count, 0) > 0 THEN 'incomplete' ELSE 'complete' END AS cogs_status,
            COALESCE(pic.missing_cost_items_count, 0) AS missing_cost_items_count,
            (pr.delivered_revenue - COALESCE(pe.approved_expenses, 0)) AS contribution_before_cogs
        FROM picklist_rev pr
        LEFT JOIN picklist_parties_agg ppa ON ppa.picklist_id = pr.picklist_id
        LEFT JOIN picklist_stock_agg psa ON psa.picklist_id = pr.picklist_id
        LEFT JOIN picklist_items_cogs pic ON pic.picklist_id = pr.picklist_id
        LEFT JOIN picklist_pay pp ON pp.pl_id = pr.picklist_id
        LEFT JOIN picklist_exp pe ON pe.picklist_id = pr.picklist_id
        ORDER BY pr.date DESC, pr.route_name ASC
    LOOP
        v_result := v_result || jsonb_build_array(
            jsonb_build_object(
                'picklist_id',                   v_row.picklist_id,
                'picklist_number',               v_row.picklist_number,
                'date',                          v_row.date,
                'route_id',                      v_row.route_id,
                'route_name',                    v_row.route_name,
                'route_code',                    v_row.route_code,
                'worker_id',                     v_row.worker_id,
                'worker_name',                   v_row.worker_name,
                'total_parties',                 v_row.authoritative_parties_count,
                'completed_parties',             v_row.authoritative_completed_parties,
                'planned_invoice_value',         v_row.ordered_revenue,
                'ordered_revenue',               v_row.ordered_revenue,
                'sales',                         v_row.delivered_revenue,
                'delivered_revenue',             v_row.delivered_revenue,
                'cogs',                          v_row.cogs,
                'gross_profit',                  v_row.gross_profit,
                'approved_expenses',             v_row.approved_expenses,
                'net_profit',                    v_row.net_profit,
                'gross_margin_pct',              v_row.gross_margin_pct,
                'net_margin_pct',                v_row.net_margin_pct,
                'cogs_coverage_pct',             v_row.cogs_coverage_pct,
                'cogs_status',                   v_row.cogs_status,
                'missing_cost_items_count',      v_row.missing_cost_items_count,
                'total_collected',               v_row.total_collected,
                'cash_collected',                v_row.cash_collected,
                'worker_held_cash',              v_row.worker_held_cash
            ) || jsonb_build_object(
                'pending_cash',                  v_row.pending_cash,
                'admin_office_collections',      v_row.admin_office_collections,
                'online_payments_recorded',      v_row.online_payments_recorded,
                'upi_pending_verification',      v_row.upi_pending_verification,
                'verified_online_payments',      v_row.verified_online_payments,
                'upi_collected',                 v_row.verified_online_payments,
                'cheques_received',              v_row.cheques_received,
                'cheque_cleared',                v_row.cheque_cleared,
                'cheque_pending',                v_row.cheque_pending,
                'cheque_bounced',                v_row.cheque_bounced,
                'explicit_credit',               v_row.explicit_credit,
                'unclassified_pending_payments', v_row.unclassified_pending,
                'credit_sales',                  v_row.credit_sales,
                'prior_outstanding_recoveries',  v_row.prior_outstanding_recoveries,
                'route_cash_expenses',           v_row.route_cash_expenses,
                'cash_expenses',                 v_row.cash_expenses,
                'non_cash_expenses',             v_row.non_cash_expenses,
                'pending_expenses',              v_row.pending_expenses,
                'expected_cash',                 v_row.expected_cash,
                'actual_cash_returned',          v_row.actual_cash_returned,
                'cash_discrepancy',              v_row.cash_discrepancy,
                'financial_status',              v_row.financial_status,
                'has_stock_discrepancy',         (v_row.stock_exceptions_count > 0),
                'has_cash_discrepancy',          (v_row.cash_discrepancy IS NOT NULL AND ABS(v_row.cash_discrepancy) > 0.01),
                'reconciled_at',                 v_row.reconciled_at,
                'contribution_before_cogs',      v_row.contribution_before_cogs
            )
        );
    END LOOP;

    SELECT
        COALESCE(SUM((elem->>'ordered_revenue')::numeric), 0) AS total_planned,
        COALESCE(SUM((elem->>'sales')::numeric), 0) AS total_sales,
        COALESCE(SUM((elem->>'cogs')::numeric), 0) AS total_cogs,
        COALESCE(SUM((elem->>'gross_profit')::numeric), 0) AS total_gross_profit,
        COALESCE(SUM((elem->>'approved_expenses')::numeric), 0) AS total_approved_expenses,
        COALESCE(SUM((elem->>'net_profit')::numeric), 0) AS total_net_profit,
        COALESCE(SUM((elem->>'cash_collected')::numeric), 0) AS total_cash,
        COALESCE(SUM((elem->>'worker_held_cash')::numeric), 0) AS total_worker_cash,
        COALESCE(SUM((elem->>'pending_cash')::numeric), 0) AS total_pending_cash,
        COALESCE(SUM((elem->>'admin_office_collections')::numeric), 0) AS total_admin_office,
        COALESCE(SUM((elem->>'online_payments_recorded')::numeric), 0) AS total_online_rec,
        COALESCE(SUM((elem->>'upi_pending_verification')::numeric), 0) AS total_upi_pend,
        COALESCE(SUM((elem->>'verified_online_payments')::numeric), 0) AS total_verified_upi,
        COALESCE(SUM((elem->>'cheques_received')::numeric), 0) AS total_cheques_received,
        COALESCE(SUM((elem->>'cheque_cleared')::numeric), 0) AS total_cheque_cleared,
        COALESCE(SUM((elem->>'cheque_pending')::numeric), 0) AS total_cheque_pending,
        COALESCE(SUM((elem->>'explicit_credit')::numeric), 0) AS total_explicit_credit,
        COALESCE(SUM((elem->>'unclassified_pending_payments')::numeric), 0) AS total_unclassified_pending,
        COALESCE(SUM((elem->>'credit_sales')::numeric), 0) AS total_credit,
        COALESCE(SUM((elem->>'prior_outstanding_recoveries')::numeric), 0) AS total_prior_recoveries,
        COALESCE(SUM((elem->>'total_collected')::numeric), 0) AS total_collected,
        COALESCE(SUM((elem->>'route_cash_expenses')::numeric), 0) AS total_route_cash_expenses,
        COALESCE(SUM((elem->>'cash_expenses')::numeric), 0) AS total_cash_expenses,
        COALESCE(SUM((elem->>'non_cash_expenses')::numeric), 0) AS total_non_cash_expenses,
        COALESCE(SUM((elem->>'expected_cash')::numeric), 0) AS total_expected_cash,
        COALESCE(SUM(CASE WHEN elem->>'actual_cash_returned' IS NOT NULL THEN (elem->>'actual_cash_returned')::numeric ELSE 0 END), 0) AS total_actual_cash,
        COALESCE(SUM(CASE WHEN elem->>'cash_discrepancy' IS NOT NULL THEN (elem->>'cash_discrepancy')::numeric ELSE 0 END), 0) AS total_cash_discrepancy,
        COALESCE(SUM((elem->>'contribution_before_cogs')::numeric), 0) AS total_contrib
    INTO v_totals
    FROM jsonb_array_elements(v_result) AS elem;

    RETURN jsonb_build_object(
        'success', true,
        'routes', v_result,
        'totals', jsonb_build_object(
            'planned_invoice_value',         COALESCE(v_totals.total_planned, 0),
            'sales',                         COALESCE(v_totals.total_sales, 0),
            'cogs',                          COALESCE(v_totals.total_cogs, 0),
            'gross_profit',                  COALESCE(v_totals.total_gross_profit, 0),
            'approved_expenses',             COALESCE(v_totals.total_approved_expenses, 0),
            'net_profit',                    COALESCE(v_totals.total_net_profit, 0),
            'gross_margin_pct',              CASE WHEN COALESCE(v_totals.total_sales, 0) > 0 THEN ROUND((COALESCE(v_totals.total_gross_profit, 0) / v_totals.total_sales * 100)::numeric, 2) ELSE 0 END,
            'net_margin_pct',                CASE WHEN COALESCE(v_totals.total_sales, 0) > 0 THEN ROUND((COALESCE(v_totals.total_net_profit, 0) / v_totals.total_sales * 100)::numeric, 2) ELSE 0 END,
            'cash_collected',                COALESCE(v_totals.total_cash, 0),
            'worker_held_cash',              COALESCE(v_totals.total_worker_cash, 0),
            'pending_cash',                  COALESCE(v_totals.total_pending_cash, 0),
            'admin_office_collections',      COALESCE(v_totals.total_admin_office, 0),
            'online_payments_recorded',      COALESCE(v_totals.total_online_rec, 0),
            'upi_pending_verification',      COALESCE(v_totals.total_upi_pend, 0),
            'verified_online_payments',      COALESCE(v_totals.total_verified_upi, 0),
            'upi_collected',                 COALESCE(v_totals.total_verified_upi, 0),
            'cheques_received',              COALESCE(v_totals.total_cheques_received, 0),
            'cheque_cleared',                COALESCE(v_totals.total_cheque_cleared, 0),
            'cheque_pending',                COALESCE(v_totals.total_cheque_pending, 0),
            'explicit_credit',               COALESCE(v_totals.total_explicit_credit, 0),
            'unclassified_pending_payments', COALESCE(v_totals.total_unclassified_pending, 0),
            'credit_sales',                  COALESCE(v_totals.total_credit, 0),
            'prior_outstanding_recoveries',  COALESCE(v_totals.total_prior_recoveries, 0),
            'total_collected',               COALESCE(v_totals.total_collected, 0),
            'route_cash_expenses',           COALESCE(v_totals.total_route_cash_expenses, 0),
            'cash_expenses',                 COALESCE(v_totals.total_cash_expenses, 0),
            'non_cash_expenses',             COALESCE(v_totals.total_non_cash_expenses, 0),
            'expected_cash',                 COALESCE(v_totals.total_expected_cash, 0),
            'actual_cash_returned',          COALESCE(v_totals.total_actual_cash, 0),
            'cash_discrepancy',              COALESCE(v_totals.total_cash_discrepancy, 0),
            'contribution_before_cogs',      COALESCE(v_totals.total_contrib, 0)
        )
    );
END;
$function$;

REVOKE EXECUTE ON FUNCTION public.get_route_profitability(uuid, uuid, date, date, uuid) FROM anon, PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_route_profitability(uuid, uuid, date, date, uuid) TO authenticated, service_role;

-- ── 9. get_worker_route_history (fix actual_cash_returned, __ARCH_, funding) ─
CREATE OR REPLACE FUNCTION public.get_worker_route_history(
    p_worker_id UUID DEFAULT NULL,
    p_limit INTEGER DEFAULT 50
)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
    v_target_worker_id uuid;
    v_current_worker uuid;
    v_rows jsonb := '[]'::jsonb;
BEGIN
    IF auth.role() = 'service_role' OR public.is_current_user_admin_or_master() THEN
        v_target_worker_id := p_worker_id;
    ELSIF public.is_current_user_worker() THEN
        v_current_worker := public.get_current_worker_id();
        IF p_worker_id IS NOT NULL AND p_worker_id IS DISTINCT FROM v_current_worker THEN
            RAISE EXCEPTION 'Unauthorized: Workers may only view their own route history.' USING ERRCODE = '42501';
        END IF;
        v_target_worker_id := v_current_worker;
    ELSE
        RAISE EXCEPTION 'Unauthorized' USING ERRCODE = '42501';
    END IF;

    WITH target_pl AS (
        SELECT p.*
        FROM public.picklists p
        WHERE p.picklist_number !~ '__ARCH_[0-9]{14}$'
          AND (v_target_worker_id IS NULL OR p.worker_id = v_target_worker_id)
          AND (p.status IN ('completed', 'pending_reconciliation', 'in_progress') OR p.financial_reconciliation_status IN ('reconciled', 'discrepancy', 'closed'))
        ORDER BY p.date DESC, p.created_at DESC
        LIMIT GREATEST(1, LEAST(COALESCE(p_limit, 50), 200))
    ),
    del_cov AS (
        SELECT
            d.id AS delivery_id,
            COALESCE((
                SELECT SUM(x.amt) FROM (
                    SELECT ipa.allocated_amount AS amt
                    FROM public.invoice_payment_allocations ipa
                    WHERE ipa.delivery_id = d.id AND ipa.allocation_status IN ('active', 'pending')
                    UNION ALL
                    SELECT pay.amount AS amt
                    FROM public.payments pay
                    WHERE pay.delivery_id = d.id
                      AND (public._is_payment_realized(pay.payment_mode, pay.status, pay.verification_status)
                           OR public._is_payment_pending_settlement(pay.payment_mode, pay.status, pay.verification_status))
                      AND NOT EXISTS (SELECT 1 FROM public.invoice_payment_allocations ipa2 WHERE ipa2.payment_id = pay.id)
                ) x
            ), 0) AS covered_amt
        FROM public.deliveries d
        WHERE d.picklist_id IN (SELECT id FROM target_pl)
    ),
    del_agg AS (
        SELECT
            d.picklist_id,
            COALESCE(SUM(CASE WHEN d.status IN ('delivered', 'partial') THEN COALESCE(d.delivered_amount, 0) ELSE 0 END), 0) AS delivered_sales,
            COALESCE(SUM(CASE
                WHEN d.status IN ('delivered', 'partial') AND (COALESCE(d.is_explicit_credit, false) OR COALESCE(d.payment_mode, '') = 'credit')
                THEN GREATEST(0, COALESCE(d.delivered_amount, 0) - COALESCE(dc.covered_amt, 0))
                ELSE 0
            END), 0) AS explicit_credit,
            COALESCE(SUM(CASE
                WHEN d.status IN ('delivered', 'partial') AND NOT (COALESCE(d.is_explicit_credit, false) OR COALESCE(d.payment_mode, '') = 'credit')
                THEN GREATEST(0, COALESCE(d.delivered_amount, 0) - COALESCE(dc.covered_amt, 0))
                ELSE 0
            END), 0) AS unclassified_pending,
            COALESCE(SUM(CASE
                WHEN d.status IN ('delivered', 'partial')
                THEN GREATEST(0, COALESCE(d.delivered_amount, 0) - COALESCE(dc.covered_amt, 0))
                ELSE 0
            END), 0) AS total_unpaid
        FROM public.deliveries d
        LEFT JOIN del_cov dc ON dc.delivery_id = d.id
        WHERE d.picklist_id IN (SELECT id FROM target_pl)
        GROUP BY d.picklist_id
    ),
    party_agg AS (
        SELECT
            pl.id AS picklist_id,
            (SELECT COUNT(DISTINCT u.party_id) FROM (
                SELECT pp.party_id FROM public.picklist_parties pp WHERE pp.picklist_id = pl.id
                UNION
                SELECT d.party_id FROM public.deliveries d WHERE d.picklist_id = pl.id
            ) u) AS total_parties,
            (SELECT COUNT(*) FROM (
                SELECT d.party_id FROM public.deliveries d WHERE d.picklist_id = pl.id
                GROUP BY d.party_id HAVING BOOL_AND(d.status IN ('delivered', 'partial', 'refused', 'failed', 'cancelled'))
            ) cp) AS completed_parties
        FROM target_pl pl
    ),
    pay_agg AS (
        SELECT
            COALESCE(pay.collected_picklist_id, pay.picklist_id) AS pl_id,
            COALESCE(SUM(CASE WHEN pay.payment_mode = 'cash' AND pay.status IN ('collected', 'cleared') AND COALESCE(pay.verification_status, 'not_required') <> 'rejected' THEN pay.amount ELSE 0 END), 0) AS cash_collected,
            COALESCE(SUM(CASE WHEN pay.payment_mode = 'cash' AND pay.status IN ('collected', 'cleared')
                              AND COALESCE(pay.verification_status, 'not_required') <> 'rejected'
                              AND COALESCE(pay.collection_scope, 'unspecified') <> 'prior_outstanding'
                              AND (pay.received_by_worker_id IS NOT NULL OR (pay.received_by_worker_id IS NULL AND pay.recorded_by_user_id IS NULL)) THEN pay.amount ELSE 0 END), 0) AS worker_held_cash,
            COALESCE(SUM(CASE WHEN pay.payment_mode = 'cash'
                              AND (pay.status = 'pending' OR pay.verification_status = 'pending_verification')
                              AND pay.status NOT IN ('reversed', 'bounced', 'cancelled', 'rejected')
                              AND COALESCE(pay.verification_status, 'not_required') <> 'rejected' THEN pay.amount ELSE 0 END), 0) AS pending_cash,
            COALESCE(SUM(CASE WHEN pay.payment_mode = 'upi' AND pay.status NOT IN ('reversed', 'bounced', 'cancelled', 'rejected')
                              AND COALESCE(pay.verification_status, 'not_required') <> 'rejected' THEN pay.amount ELSE 0 END), 0) AS online_payments_recorded,
            COALESCE(SUM(CASE WHEN pay.payment_mode = 'upi' AND (pay.status = 'pending' OR pay.verification_status = 'pending_verification')
                              AND pay.status NOT IN ('reversed', 'bounced', 'cancelled', 'rejected') THEN pay.amount ELSE 0 END), 0) AS upi_pending_verification,
            COALESCE(SUM(CASE WHEN pay.payment_mode = 'upi' AND pay.status IN ('cleared', 'collected') AND pay.verification_status = 'verified' THEN pay.amount ELSE 0 END), 0) AS verified_online_payments,
            COALESCE(SUM(CASE WHEN pay.payment_mode = 'cheque' AND pay.status NOT IN ('reversed', 'bounced', 'cancelled', 'rejected') THEN pay.amount ELSE 0 END), 0) AS cheques_received,
            COALESCE(SUM(CASE WHEN pay.payment_mode = 'cheque' AND pay.status = 'cleared' THEN pay.amount ELSE 0 END), 0) AS cheque_cleared,
            COALESCE(SUM(CASE WHEN pay.payment_mode = 'cheque' AND pay.status = 'pending' THEN pay.amount ELSE 0 END), 0) AS cheque_pending,
            COALESCE(SUM(CASE WHEN public._is_payment_realized(pay.payment_mode, pay.status, pay.verification_status) THEN pay.amount ELSE 0 END), 0) AS total_collected,
            COALESCE(SUM(CASE WHEN pay.collection_scope = 'prior_outstanding' AND public._is_payment_realized(pay.payment_mode, pay.status, pay.verification_status) THEN pay.amount ELSE 0 END), 0) AS prior_outstanding_recoveries
        FROM public.payments pay
        WHERE COALESCE(pay.collected_picklist_id, pay.picklist_id) IN (SELECT id FROM target_pl)
        GROUP BY COALESCE(pay.collected_picklist_id, pay.picklist_id)
    ),
    exp_agg AS (
        SELECT
            e.picklist_id,
            COALESCE(SUM(CASE WHEN e.status = 'approved' THEN e.amount ELSE 0 END), 0) AS approved_expenses,
            COALESCE(SUM(CASE WHEN e.status = 'approved' AND e.payment_method = 'cash' AND (e.funding_source = 'route_cash' OR (e.funding_source = 'unknown' AND e.expense_type = 'route_operating')) THEN e.amount ELSE 0 END), 0) AS route_cash_expenses,
            COALESCE(SUM(CASE WHEN e.status = 'approved' AND e.payment_method = 'cash' THEN e.amount ELSE 0 END), 0) AS cash_expenses
        FROM public.expenses e
        WHERE e.picklist_id IN (SELECT id FROM target_pl)
        GROUP BY e.picklist_id
    )
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'picklist_id', pl.id,
        'picklist_number', pl.picklist_number,
        'date', pl.date,
        'route_id', pl.route_id,
        'route_name', r.name,
        'route_code', r.code,
        'status', pl.status,
        'financial_reconciliation_status', pl.financial_reconciliation_status,
        'total_parties', COALESCE(pta.total_parties, 0),
        'completed_parties', COALESCE(pta.completed_parties, 0),
        'planned_invoice_value', COALESCE(pl.total_amount, 0),
        'sales', COALESCE(da.delivered_sales, 0),
        'delivered_revenue', COALESCE(da.delivered_sales, 0),
        'total_collected', COALESCE(pa.total_collected, 0),
        'cash_collected', COALESCE(pa.cash_collected, 0),
        'worker_held_cash', COALESCE(pa.worker_held_cash, 0),
        'pending_cash', COALESCE(pa.pending_cash, 0),
        'online_payments_recorded', COALESCE(pa.online_payments_recorded, 0),
        'upi_pending_verification', COALESCE(pa.upi_pending_verification, 0),
        'verified_online_payments', COALESCE(pa.verified_online_payments, 0),
        'cheques_received', COALESCE(pa.cheques_received, 0),
        'cheque_cleared', COALESCE(pa.cheque_cleared, 0),
        'cheque_pending', COALESCE(pa.cheque_pending, 0),
        'explicit_credit', COALESCE(da.explicit_credit, 0),
        'unclassified_pending_payments', COALESCE(da.unclassified_pending, 0),
        'credit_sales', COALESCE(da.total_unpaid, 0),
        'prior_outstanding_recoveries', COALESCE(pa.prior_outstanding_recoveries, 0),
        'approved_expenses', COALESCE(ea.approved_expenses, 0),
        'route_cash_expenses', COALESCE(ea.route_cash_expenses, 0),
        'cash_expenses', COALESCE(ea.cash_expenses, 0),
        'expected_cash', ROUND(COALESCE(pa.worker_held_cash, 0) - COALESCE(ea.route_cash_expenses, 0), 2),
        'actual_cash_returned', pl.actual_cash_returned,
        'cash_discrepancy', pl.cash_discrepancy,
        'started_at', pl.started_at,
        'completed_at', pl.completed_at
    ) ORDER BY pl.date DESC, pl.created_at DESC), '[]'::jsonb)
    INTO v_rows
    FROM target_pl pl
    LEFT JOIN public.routes r ON r.id = pl.route_id
    LEFT JOIN del_agg da ON da.picklist_id = pl.id
    LEFT JOIN party_agg pta ON pta.picklist_id = pl.id
    LEFT JOIN pay_agg pa ON pa.pl_id = pl.id
    LEFT JOIN exp_agg ea ON ea.picklist_id = pl.id;

    RETURN jsonb_build_object('success', true, 'routes', v_rows);
END;
$function$;

REVOKE EXECUTE ON FUNCTION public.get_worker_route_history(UUID, INTEGER) FROM anon, PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_worker_route_history(UUID, INTEGER) TO authenticated, service_role;

-- ── 10. get_financial_summary (exclude __ARCH_[0-9]{14}$ & use route_cash) ───
CREATE OR REPLACE FUNCTION public.get_financial_summary(
    p_start_date DATE DEFAULT NULL,
    p_end_date DATE DEFAULT NULL,
    p_picklist_id UUID DEFAULT NULL,
    p_route_id UUID DEFAULT NULL,
    p_worker_id UUID DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
    v_planned_invoice_value numeric(12, 2) := 0;
    v_total_revenue numeric(12, 2) := 0;
    v_total_cogs numeric(12, 2) := 0;
    v_covered_sales numeric(12, 2) := 0;
    v_missing_cost_count integer := 0;
    v_missing_cost_sales numeric(12, 2) := 0;

    v_cash_collected numeric(12, 2) := 0;
    v_cash_pending_approval numeric(12, 2) := 0;
    v_worker_held_cash numeric(12, 2) := 0;
    v_admin_office_collections numeric(12, 2) := 0;
    v_online_recorded numeric(12, 2) := 0;
    v_upi_pending_verif numeric(12, 2) := 0;
    v_verified_online numeric(12, 2) := 0;
    v_rejected_online numeric(12, 2) := 0;
    v_cheques_received numeric(12, 2) := 0;
    v_cheques_cleared numeric(12, 2) := 0;
    v_pending_cheques numeric(12, 2) := 0;
    v_bounced_cheques numeric(12, 2) := 0;
    v_total_collected numeric(12, 2) := 0;
    v_current_period_collected numeric(12, 2) := 0;
    v_prior_outstanding_recoveries numeric(12, 2) := 0;

    v_explicit_credit numeric(12, 2) := 0;
    v_unclassified_pending numeric(12, 2) := 0;
    v_credit_sales_created numeric(12, 2) := 0;

    v_total_expenses numeric(12, 2) := 0;
    v_route_cash_expenses numeric(12, 2) := 0;
    v_cash_expenses numeric(12, 2) := 0;
    v_bank_expenses numeric(12, 2) := 0;
    v_net_cash_deposit numeric(12, 2) := 0;
    v_cash_discrepancy numeric(12, 2) := 0;
    v_total_outstanding numeric(12, 2) := 0;
    v_customer_advance numeric(12, 2) := 0;
    v_incomplete_ledger_parties integer := 0;

    v_gross_profit numeric(12, 2) := 0;
    v_net_profit numeric(12, 2) := 0;
    v_gross_margin_pct numeric(5, 2) := 0;
    v_net_margin_pct numeric(5, 2) := 0;
    v_cogs_coverage_pct numeric(5, 2) := 0;
    v_cogs_status text := 'complete';
BEGIN
    IF auth.role() <> 'service_role' THEN
        IF auth.uid() IS NULL OR NOT public.is_current_user_admin_or_master() THEN
            RAISE EXCEPTION 'Unauthorized: Only Owner or Master may access organizational financial summaries.' USING ERRCODE = '42501';
        END IF;
    END IF;

    SELECT
        COALESCE(SUM(COALESCE(d.total_amount, 0)), 0),
        COALESCE(SUM(CASE WHEN d.status IN ('delivered', 'partial') THEN COALESCE(d.delivered_amount, 0) ELSE 0 END), 0)
    INTO v_planned_invoice_value, v_total_revenue
    FROM public.deliveries d
    LEFT JOIN public.picklists p ON d.picklist_id = p.id
    WHERE (p.id IS NULL OR p.picklist_number !~ '__ARCH_[0-9]{14}$')
      AND (p_start_date IS NULL OR COALESCE(d.delivery_date, p.date) >= p_start_date)
      AND (p_end_date IS NULL OR COALESCE(d.delivery_date, p.date) <= p_end_date)
      AND (p_picklist_id IS NULL OR d.picklist_id = p_picklist_id)
      AND (p_route_id IS NULL OR p.route_id = p_route_id)
      AND (p_worker_id IS NULL OR d.worker_id = p_worker_id);

    WITH sku_wac AS (
        SELECT
            upper(im.sku) AS sku,
            CASE
                WHEN NOT BOOL_OR(upper(trim(COALESCE(spi.uom, prod.uom, 'DOZ'))) NOT IN ('DOZ', 'DZ', 'DOZEN', 'EA', 'PCS', 'PC', 'UNIT', 'NOS'))
                     AND SUM(CASE WHEN upper(trim(COALESCE(spi.uom, prod.uom, 'DOZ'))) IN ('DOZ', 'DZ', 'DOZEN') THEN im.quantity * 12.0
                                  WHEN upper(trim(COALESCE(spi.uom, prod.uom, 'DOZ'))) IN ('EA', 'PCS', 'PC', 'UNIT', 'NOS') THEN im.quantity ELSE 0 END) > 0
                     AND SUM(im.total_cost) > 0
                THEN ROUND((
                    SUM(im.total_cost) /
                    SUM(CASE WHEN upper(trim(COALESCE(spi.uom, prod.uom, 'DOZ'))) IN ('DOZ', 'DZ', 'DOZEN') THEN im.quantity * 12.0
                             WHEN upper(trim(COALESCE(spi.uom, prod.uom, 'DOZ'))) IN ('EA', 'PCS', 'PC', 'UNIT', 'NOS') THEN im.quantity ELSE 0 END)
                )::numeric, 4)
                ELSE NULL
            END AS cost_per_ea
        FROM public.inventory_movements im
        LEFT JOIN public.sap_purchase_import_items spi ON spi.movement_id = im.id
        LEFT JOIN public.products prod ON prod.id = im.product_id
        WHERE im.movement_type = 'purchase_inward'
          AND im.total_cost > 0
          AND im.quantity > 0
        GROUP BY upper(im.sku)
    ),
    del_cogs AS (
        SELECT
            di.sku,
            SUM(di.delivered_qty) AS delivered_qty,
            SUM(di.delivered_qty * di.rate) AS sales_val,
            sw.cost_per_ea
        FROM public.delivery_items di
        JOIN public.deliveries d ON d.id = di.delivery_id
        LEFT JOIN public.picklists p ON p.id = d.picklist_id
        LEFT JOIN sku_wac sw ON sw.sku = upper(di.sku)
        WHERE d.status IN ('delivered', 'partial')
          AND di.delivered_qty > 0
          AND (p.id IS NULL OR p.picklist_number !~ '__ARCH_[0-9]{14}$')
          AND (p_start_date IS NULL OR d.delivery_date >= p_start_date)
          AND (p_end_date IS NULL OR d.delivery_date <= p_end_date)
          AND (p_picklist_id IS NULL OR d.picklist_id = p_picklist_id)
          AND (p_route_id IS NULL OR p.route_id = p_route_id)
          AND (p_worker_id IS NULL OR d.worker_id = p_worker_id)
        GROUP BY di.sku, sw.cost_per_ea
    )
    SELECT
        COALESCE(SUM(CASE WHEN cost_per_ea IS NOT NULL THEN delivered_qty * cost_per_ea ELSE 0 END), 0),
        COALESCE(SUM(CASE WHEN cost_per_ea IS NOT NULL THEN sales_val ELSE 0 END), 0),
        COUNT(CASE WHEN cost_per_ea IS NULL THEN 1 END),
        COALESCE(SUM(CASE WHEN cost_per_ea IS NULL THEN sales_val ELSE 0 END), 0)
    INTO v_total_cogs, v_covered_sales, v_missing_cost_count, v_missing_cost_sales
    FROM del_cogs;

    SELECT
        COALESCE(SUM(CASE WHEN pay.payment_mode = 'cash' AND public._is_payment_realized(pay.payment_mode, pay.status, pay.verification_status) THEN pay.amount ELSE 0 END), 0),
        COALESCE(SUM(CASE WHEN pay.payment_mode = 'cash' AND public._is_payment_pending_settlement(pay.payment_mode, pay.status, pay.verification_status) THEN pay.amount ELSE 0 END), 0),
        COALESCE(SUM(CASE WHEN pay.payment_mode = 'cash' AND public._is_payment_realized(pay.payment_mode, pay.status, pay.verification_status)
                          AND (pay.received_by_worker_id IS NOT NULL OR (pay.received_by_worker_id IS NULL AND pay.recorded_by_user_id IS NULL)) THEN pay.amount ELSE 0 END), 0),
        COALESCE(SUM(CASE WHEN public._is_payment_realized(pay.payment_mode, pay.status, pay.verification_status)
                          AND pay.recorded_by_role IN ('owner', 'master') AND pay.received_by_worker_id IS NULL THEN pay.amount ELSE 0 END), 0),
        COALESCE(SUM(CASE WHEN pay.payment_mode = 'upi' AND pay.status NOT IN ('reversed', 'bounced', 'cancelled', 'rejected')
                          AND COALESCE(pay.verification_status, 'not_required') <> 'rejected' THEN pay.amount ELSE 0 END), 0),
        COALESCE(SUM(CASE WHEN pay.payment_mode = 'upi' AND (pay.status = 'pending' OR pay.verification_status = 'pending_verification')
                          AND pay.status NOT IN ('reversed', 'bounced', 'cancelled', 'rejected') THEN pay.amount ELSE 0 END), 0),
        COALESCE(SUM(CASE WHEN pay.payment_mode = 'upi' AND pay.status IN ('cleared', 'collected')
                          AND pay.verification_status = 'verified' THEN pay.amount ELSE 0 END), 0),
        COALESCE(SUM(CASE WHEN pay.payment_mode = 'upi' AND (pay.status = 'rejected' OR pay.verification_status = 'rejected') THEN pay.amount ELSE 0 END), 0),
        COALESCE(SUM(CASE WHEN pay.payment_mode = 'cheque' AND pay.status NOT IN ('reversed', 'bounced', 'cancelled', 'rejected') THEN pay.amount ELSE 0 END), 0),
        COALESCE(SUM(CASE WHEN pay.payment_mode = 'cheque' AND pay.status = 'cleared' THEN pay.amount ELSE 0 END), 0),
        COALESCE(SUM(CASE WHEN pay.payment_mode = 'cheque' AND pay.status = 'pending' THEN pay.amount ELSE 0 END), 0),
        COALESCE(SUM(CASE WHEN pay.payment_mode = 'cheque' AND pay.status = 'bounced' THEN pay.amount ELSE 0 END), 0),
        COALESCE(SUM(CASE WHEN public._is_payment_realized(pay.payment_mode, pay.status, pay.verification_status) THEN pay.amount ELSE 0 END), 0)
    INTO
        v_cash_collected,
        v_cash_pending_approval,
        v_worker_held_cash,
        v_admin_office_collections,
        v_online_recorded,
        v_upi_pending_verif,
        v_verified_online,
        v_rejected_online,
        v_cheques_received,
        v_cheques_cleared,
        v_pending_cheques,
        v_bounced_cheques,
        v_total_collected
    FROM public.payments pay
    LEFT JOIN public.picklists pl ON pl.id = COALESCE(pay.collected_picklist_id, pay.picklist_id)
    WHERE (pl.id IS NULL OR pl.picklist_number !~ '__ARCH_[0-9]{14}$')
      AND (p_start_date IS NULL OR pay.payment_date >= p_start_date)
      AND (p_end_date IS NULL OR pay.payment_date <= p_end_date)
      AND (p_picklist_id IS NULL OR COALESCE(pay.collected_picklist_id, pay.picklist_id) = p_picklist_id)
      AND (p_route_id IS NULL OR COALESCE(pay.collected_route_id, pay.route_id) = p_route_id)
      AND (p_worker_id IS NULL OR pay.worker_id = p_worker_id);

    SELECT
        COALESCE(SUM(CASE
            WHEN pay.collection_scope = 'current_delivery' THEN pay.amount
            WHEN pay.collection_scope IN ('prior_outstanding', 'advance') THEN 0
            WHEN pay.delivery_id IS NOT NULL AND d.status IN ('delivered', 'partial')
                 AND (p_start_date IS NULL OR d.delivery_date >= p_start_date)
                 AND (p_end_date IS NULL OR d.delivery_date <= p_end_date) THEN pay.amount
            ELSE 0
        END), 0),
        COALESCE(SUM(CASE
            WHEN pay.collection_scope = 'prior_outstanding' THEN pay.amount
            WHEN pay.collection_scope IN ('current_delivery', 'advance') THEN 0
            WHEN pay.delivery_id IS NULL OR (p_start_date IS NOT NULL AND (d.delivery_date IS NULL OR d.delivery_date < p_start_date)) THEN pay.amount
            ELSE 0
        END), 0)
    INTO v_current_period_collected, v_prior_outstanding_recoveries
    FROM public.payments pay
    LEFT JOIN public.deliveries d ON d.id = pay.delivery_id
    LEFT JOIN public.picklists pl ON pl.id = COALESCE(pay.collected_picklist_id, pay.picklist_id)
    WHERE (pl.id IS NULL OR pl.picklist_number !~ '__ARCH_[0-9]{14}$')
      AND public._is_payment_realized(pay.payment_mode, pay.status, pay.verification_status)
      AND (p_start_date IS NULL OR pay.payment_date >= p_start_date)
      AND (p_end_date IS NULL OR pay.payment_date <= p_end_date)
      AND (p_picklist_id IS NULL OR COALESCE(pay.collected_picklist_id, pay.picklist_id) = p_picklist_id)
      AND (p_route_id IS NULL OR COALESCE(pay.collected_route_id, pay.route_id) = p_route_id)
      AND (p_worker_id IS NULL OR pay.worker_id = p_worker_id);

    WITH del_cov AS (
        SELECT
            d.id AS delivery_id,
            COALESCE((
                SELECT SUM(x.amt) FROM (
                    SELECT ipa.allocated_amount AS amt
                    FROM public.invoice_payment_allocations ipa
                    WHERE ipa.delivery_id = d.id AND ipa.allocation_status IN ('active', 'pending')
                    UNION ALL
                    SELECT pay.amount AS amt
                    FROM public.payments pay
                    WHERE pay.delivery_id = d.id
                      AND (public._is_payment_realized(pay.payment_mode, pay.status, pay.verification_status)
                           OR public._is_payment_pending_settlement(pay.payment_mode, pay.status, pay.verification_status))
                      AND NOT EXISTS (SELECT 1 FROM public.invoice_payment_allocations ipa2 WHERE ipa2.payment_id = pay.id)
                ) x
            ), 0) AS covered_amt
        FROM public.deliveries d
        LEFT JOIN public.picklists p ON d.picklist_id = p.id
        WHERE d.status IN ('delivered', 'partial')
          AND (p.id IS NULL OR p.picklist_number !~ '__ARCH_[0-9]{14}$')
          AND (p_start_date IS NULL OR COALESCE(d.delivery_date, p.date) >= p_start_date)
          AND (p_end_date IS NULL OR COALESCE(d.delivery_date, p.date) <= p_end_date)
          AND (p_picklist_id IS NULL OR d.picklist_id = p_picklist_id)
          AND (p_route_id IS NULL OR p.route_id = p_route_id)
          AND (p_worker_id IS NULL OR d.worker_id = p_worker_id)
    )
    SELECT
        COALESCE(SUM(CASE
            WHEN COALESCE(d.is_explicit_credit, false) OR COALESCE(d.payment_mode, '') = 'credit'
            THEN GREATEST(0, COALESCE(d.delivered_amount, 0) - COALESCE(dc.covered_amt, 0))
            ELSE 0
        END), 0),
        COALESCE(SUM(CASE
            WHEN NOT (COALESCE(d.is_explicit_credit, false) OR COALESCE(d.payment_mode, '') = 'credit')
            THEN GREATEST(0, COALESCE(d.delivered_amount, 0) - COALESCE(dc.covered_amt, 0))
            ELSE 0
        END), 0),
        COALESCE(SUM(GREATEST(0, COALESCE(d.delivered_amount, 0) - COALESCE(dc.covered_amt, 0))), 0)
    INTO v_explicit_credit, v_unclassified_pending, v_credit_sales_created
    FROM public.deliveries d
    JOIN del_cov dc ON dc.delivery_id = d.id;

    SELECT
        COALESCE(SUM(e.amount), 0),
        COALESCE(SUM(CASE WHEN e.payment_method = 'cash' AND (e.funding_source = 'route_cash' OR (e.funding_source = 'unknown' AND e.expense_type = 'route_operating')) THEN e.amount ELSE 0 END), 0),
        COALESCE(SUM(CASE WHEN e.payment_method = 'cash' THEN e.amount ELSE 0 END), 0),
        COALESCE(SUM(CASE WHEN e.payment_method <> 'cash' THEN e.amount ELSE 0 END), 0)
    INTO v_total_expenses, v_route_cash_expenses, v_cash_expenses, v_bank_expenses
    FROM public.expenses e
    LEFT JOIN public.picklists pl ON pl.id = e.picklist_id
    WHERE e.status = 'approved'
      AND (pl.id IS NULL OR pl.picklist_number !~ '__ARCH_[0-9]{14}$')
      AND (p_start_date IS NULL OR e.date >= p_start_date)
      AND (p_end_date IS NULL OR e.date <= p_end_date)
      AND (p_picklist_id IS NULL OR e.picklist_id = p_picklist_id)
      AND (p_route_id IS NULL OR e.route_id = p_route_id)
      AND (p_worker_id IS NULL OR e.worker_id = p_worker_id);

    SELECT
        COALESCE(SUM(COALESCE(p.cash_discrepancy, 0)), 0),
        COALESCE(SUM(COALESCE(p.net_cash_deposit, 0)), 0)
    INTO v_cash_discrepancy, v_net_cash_deposit
    FROM public.picklists p
    WHERE p.picklist_number !~ '__ARCH_[0-9]{14}$'
      AND p.financial_reconciliation_status IN ('reconciled', 'discrepancy')
      AND (p_start_date IS NULL OR p.date >= p_start_date)
      AND (p_end_date IS NULL OR p.date <= p_end_date)
      AND (p_picklist_id IS NULL OR p.id = p_picklist_id)
      AND (p_route_id IS NULL OR p.route_id = p_route_id)
      AND (p_worker_id IS NULL OR p.worker_id = p_worker_id);

    WITH party_eff AS (
        SELECT
            pt.id,
            CASE
                WHEN public._party_has_incomplete_ledger(pt.id) THEN pt.outstanding_amount
                ELSE public._compute_party_outstanding_internal(pt.id)
            END AS bal,
            public._party_has_incomplete_ledger(pt.id) AS is_incomplete
        FROM public.parties pt
    )
    SELECT
        COALESCE(SUM(GREATEST(0, bal)), 0),
        COALESCE(SUM(GREATEST(0, -bal)), 0),
        COUNT(CASE WHEN is_incomplete THEN 1 END)
    INTO v_total_outstanding, v_customer_advance, v_incomplete_ledger_parties
    FROM party_eff;

    v_gross_profit := v_total_revenue - v_total_cogs;
    v_net_profit := v_gross_profit - v_total_expenses;
    IF v_total_revenue > 0 THEN
        v_gross_margin_pct := ROUND((v_gross_profit / v_total_revenue * 100)::numeric, 2);
        v_net_margin_pct := ROUND((v_net_profit / v_total_revenue * 100)::numeric, 2);
    END IF;
    IF (v_covered_sales + v_missing_cost_sales) > 0 THEN
        v_cogs_coverage_pct := ROUND((v_covered_sales / (v_covered_sales + v_missing_cost_sales) * 100)::numeric, 1);
    END IF;
    v_cogs_status := CASE WHEN v_missing_cost_count > 0 THEN 'incomplete' ELSE 'complete' END;

    RETURN jsonb_build_object(
        'planned_invoice_value',        v_planned_invoice_value,
        'delivered_sales',              v_total_revenue,
        'total_revenue',                v_total_revenue,
        'cogs',                         v_total_cogs,
        'gross_profit',                 v_gross_profit,
        'total_expenses',               v_total_expenses,
        'net_profit',                   v_net_profit,
        'gross_margin_pct',             v_gross_margin_pct,
        'net_margin_pct',               v_net_margin_pct,
        'cogs_coverage_pct',            v_cogs_coverage_pct,
        'cogs_status',                  v_cogs_status,
        'missing_cost_skus_count',      v_missing_cost_count,
        'missing_cost_sales_value',     v_missing_cost_sales,
        'total_collected',              v_total_collected,
        'current_period_collected',     v_current_period_collected,
        'prior_outstanding_recoveries', v_prior_outstanding_recoveries,
        'prior_period_collected',       v_prior_outstanding_recoveries,
        'cash_collected',               v_cash_collected,
        'cash_pending_approval',        v_cash_pending_approval,
        'worker_held_cash',             v_worker_held_cash,
        'admin_office_collections',     v_admin_office_collections,
        'online_payments_recorded',     v_online_recorded,
        'verified_online_payments',     v_verified_online,
        'upi_pending_verification',     v_upi_pending_verif,
        'rejected_online_payments',     v_rejected_online,
        'upi_collected',                v_verified_online
    ) || jsonb_build_object(
        'cheques_received',             v_cheques_received,
        'cheques_cleared',              v_cheques_cleared,
        'cheque_collected',             v_cheques_cleared,
        'pending_cheques',              v_pending_cheques,
        'bounced_cheques',              v_bounced_cheques,
        'explicit_credit',              v_explicit_credit,
        'unclassified_pending_payments', v_unclassified_pending,
        'credit_sales_created',         v_credit_sales_created,
        'total_credit',                 v_credit_sales_created,
        'pending_credit',               v_credit_sales_created,
        'total_outstanding',            v_total_outstanding,
        'customer_advance',             v_customer_advance,
        'incomplete_ledger_parties_count', v_incomplete_ledger_parties,
        'route_cash_expenses',          v_route_cash_expenses,
        'cash_expenses',                v_cash_expenses,
        'bank_expenses',                v_bank_expenses,
        'net_cash_deposit',             v_net_cash_deposit,
        'cash_discrepancy',             v_cash_discrepancy,
        'sales',                        v_total_revenue,
        'cash',                         v_cash_collected,
        'upi',                          v_verified_online,
        'cheque_cleared',               v_cheques_cleared,
        'cheque_pending',               v_pending_cheques,
        'credit_extended',              v_explicit_credit,
        'expenses',                     v_total_expenses,
        'net_cash',                     v_worker_held_cash - v_route_cash_expenses,
        'contribution_before_cogs',     v_total_revenue - v_total_expenses
    );
END;
$function$;

REVOKE EXECUTE ON FUNCTION public.get_financial_summary(DATE, DATE, UUID, UUID, UUID) FROM anon, PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_financial_summary(DATE, DATE, UUID, UUID, UUID) TO authenticated, service_role;

-- ── 11. admin_declare_missing_route_cash (complete NULL cash declarations) ──
CREATE OR REPLACE FUNCTION public.admin_declare_missing_route_cash(
    p_picklist_id UUID,
    p_actual_cash NUMERIC,
    p_reason TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
    v_pl public.picklists%ROWTYPE;
    v_recon jsonb;
    v_diff numeric(12, 2);
    v_open_stock int := 0;
    v_final_status text;
    v_final_fin text;
    v_actor text;
BEGIN
    IF auth.role() <> 'service_role' THEN
        IF auth.uid() IS NULL OR NOT public.is_current_user_admin_or_master() THEN
            RAISE EXCEPTION 'Unauthorized: Only Owner or Master may declare missing route cash.' USING ERRCODE = '42501';
        END IF;
    END IF;

    IF p_picklist_id IS NULL THEN
        RAISE EXCEPTION 'Picklist ID is required.';
    END IF;
    IF p_actual_cash IS NULL OR p_actual_cash < 0 THEN
        RAISE EXCEPTION 'Declared cash must be a non-negative amount.';
    END IF;

    SELECT * INTO v_pl
    FROM public.picklists
    WHERE id = p_picklist_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Picklist % not found.', p_picklist_id;
    END IF;

    IF v_pl.actual_cash_returned IS NOT NULL THEN
        RAISE EXCEPTION 'Picklist % already has declared cash (₹%). Existing cash declarations cannot be overwritten here.',
            v_pl.picklist_number, v_pl.actual_cash_returned;
    END IF;

    v_actor := COALESCE(auth.uid()::text, 'admin');

    UPDATE public.picklists
    SET actual_cash_returned = ROUND(p_actual_cash, 2),
        notes = CASE
            WHEN NULLIF(trim(COALESCE(p_reason, '')), '') IS NOT NULL
            THEN COALESCE(notes || ' | ', '') || '[Cash Declared: ' || trim(p_reason) || ']'
            ELSE notes
        END,
        updated_at = now()
    WHERE id = p_picklist_id;

    v_recon := public._recompute_picklist_cash_reconciliation(p_picklist_id, true);
    v_diff := (v_recon->>'cash_discrepancy')::numeric;

    SELECT COUNT(*) INTO v_open_stock
    FROM public.route_stock_exceptions
    WHERE picklist_id = p_picklist_id AND status = 'open';

    IF ABS(COALESCE(v_diff, 0)) <= 0.01 AND v_open_stock = 0 THEN
        v_final_status := 'completed';
        v_final_fin := 'reconciled';
    ELSE
        v_final_status := 'pending_reconciliation';
        v_final_fin := 'discrepancy';
    END IF;

    UPDATE public.picklists
    SET status = v_final_status,
        financial_reconciliation_status = v_final_fin,
        completed_at = CASE WHEN v_final_status = 'completed' THEN COALESCE(completed_at, now()) ELSE completed_at END,
        financial_reconciled_at = CASE WHEN v_final_fin = 'reconciled' THEN now() ELSE financial_reconciled_at END,
        updated_at = now()
    WHERE id = p_picklist_id;

    PERFORM public.log_system_event(
        v_actor, 'Admin/Master', 'route_reconciliation', 'missing_cash_declared', 'success',
        'Missing route cash ₹' || ROUND(p_actual_cash, 2) || ' declared for picklist ' || v_pl.picklist_number || '. Cash diff: ₹' || COALESCE(v_diff::text, '0'),
        'picklist', p_picklist_id::text
    );

    RETURN jsonb_build_object(
        'success', true,
        'picklist_id', p_picklist_id,
        'actual_cash_returned', ROUND(p_actual_cash, 2),
        'net_cash_deposit', (v_recon->>'net_cash_deposit')::numeric,
        'cash_discrepancy', v_diff,
        'status', v_final_status,
        'financial_reconciliation_status', v_final_fin
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.admin_declare_missing_route_cash(UUID, NUMERIC, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_declare_missing_route_cash(UUID, NUMERIC, TEXT) TO authenticated, service_role;

COMMIT;
