-- ============================================================================
-- Migration 067: Exclude pending-approval Worker Cash from unpaid credit queue
--                and expose cash_pending_approval in get_financial_summary
-- ============================================================================

BEGIN;

-- 1. Update get_pending_credit_deliveries so pending-approval Worker Cash
--    allocations reduce remaining unpaid credit just like pending UPI/cheques.
CREATE OR REPLACE FUNCTION public.get_pending_credit_deliveries(
    p_limit INTEGER DEFAULT 100,
    p_offset INTEGER DEFAULT 0,
    p_route_id UUID DEFAULT NULL,
    p_worker_id UUID DEFAULT NULL,
    p_start_date DATE DEFAULT NULL,
    p_end_date DATE DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
    v_result jsonb;
    v_auth_worker uuid;
BEGIN
    IF auth.role() <> 'service_role' THEN
        IF auth.uid() IS NULL THEN
            RAISE EXCEPTION 'Unauthorized: Authentication required' USING ERRCODE = '42501';
        ELSIF NOT public.is_current_user_admin_or_master() THEN
            IF public.is_current_user_worker() THEN
                v_auth_worker := public.get_current_worker_id();
                IF p_worker_id IS NOT NULL AND p_worker_id <> v_auth_worker THEN
                    RAISE EXCEPTION 'Unauthorized: Workers may only access their own pending credit receivables.' USING ERRCODE = '42501';
                END IF;
                p_worker_id := v_auth_worker;
            ELSE
                RAISE EXCEPTION 'Unauthorized' USING ERRCODE = '42501';
            END IF;
        END IF;
    END IF;

    WITH per_del_pay AS (
        SELECT
            x.delivery_id,
            COALESCE(SUM(CASE WHEN x.alloc_status = 'active' THEN x.amt ELSE 0 END), 0) AS settled_collected,
            COALESCE(SUM(CASE WHEN x.alloc_status = 'pending' AND x.mode = 'cash' THEN x.amt ELSE 0 END), 0) AS pending_cash_amount,
            COALESCE(SUM(CASE WHEN x.alloc_status = 'pending' AND x.mode = 'cheque' THEN x.amt ELSE 0 END), 0) AS pending_cheque_amount,
            COALESCE(SUM(CASE WHEN x.alloc_status = 'pending' AND x.mode = 'upi' THEN x.amt ELSE 0 END), 0) AS pending_upi_amount
        FROM (
            SELECT ipa.delivery_id, ipa.allocated_amount AS amt, ipa.allocation_status AS alloc_status, pay.payment_mode AS mode
            FROM public.invoice_payment_allocations ipa
            JOIN public.payments pay ON pay.id = ipa.payment_id
            WHERE ipa.delivery_id IS NOT NULL
              AND ipa.allocation_status IN ('active', 'pending')
            UNION ALL
            SELECT pay.delivery_id, pay.amount AS amt,
                   CASE WHEN public._is_payment_realized(pay.payment_mode, pay.status, pay.verification_status) THEN 'active' ELSE 'pending' END AS alloc_status,
                   pay.payment_mode AS mode
            FROM public.payments pay
            WHERE pay.delivery_id IS NOT NULL
              AND (public._is_payment_realized(pay.payment_mode, pay.status, pay.verification_status)
                   OR public._is_payment_pending_settlement(pay.payment_mode, pay.status, pay.verification_status))
              AND NOT EXISTS (SELECT 1 FROM public.invoice_payment_allocations ipa2 WHERE ipa2.payment_id = pay.id)
        ) x
        GROUP BY x.delivery_id
    )
    SELECT jsonb_agg(row_to_json(t)) INTO v_result
    FROM (
        SELECT
            d.id AS delivery_id,
            COALESCE(d.delivery_date, d.delivered_at::date, pl.date, CURRENT_DATE) AS delivery_date,
            d.status AS delivery_status,
            COALESCE(d.delivered_amount, 0) AS sale_amount,
            COALESCE(pdp.settled_collected, 0) AS collected_amount,
            COALESCE(pdp.pending_cash_amount, 0) AS pending_cash_amount,
            COALESCE(pdp.pending_cheque_amount, 0) AS pending_cheque_amount,
            COALESCE(pdp.pending_upi_amount, 0) AS pending_upi_amount,
            GREATEST(
                0,
                COALESCE(d.delivered_amount, 0)
                - COALESCE(pdp.settled_collected, 0)
                - COALESCE(pdp.pending_cash_amount, 0)
                - COALESCE(pdp.pending_cheque_amount, 0)
                - COALESCE(pdp.pending_upi_amount, 0)
            ) AS pending_amount,
            d.payment_mode,
            (COALESCE(d.is_explicit_credit, false) OR COALESCE(d.payment_mode, '') = 'credit') AS is_explicit_credit,
            d.picklist_id,
            d.worker_id,
            d.invoice_id,
            pt.id AS party_id,
            pt.name AS party_name,
            pt.code AS party_code,
            pt.phone AS party_phone,
            pt.address AS party_address,
            inv.invoice_number,
            inv.net_amount AS invoice_amount,
            r.id AS route_id,
            r.name AS route_name,
            r.code AS route_code,
            w.name AS worker_name,
            pl.picklist_number,
            pl.date AS route_date,
            GREATEST(0, (CURRENT_DATE - COALESCE(d.delivery_date, d.delivered_at::date, pl.date, CURRENT_DATE)))::integer AS days_outstanding
        FROM public.deliveries d
        LEFT JOIN per_del_pay pdp ON pdp.delivery_id = d.id
        LEFT JOIN public.parties pt ON pt.id = d.party_id
        LEFT JOIN public.invoices inv ON inv.id = d.invoice_id
        LEFT JOIN public.picklists pl ON pl.id = d.picklist_id
        LEFT JOIN public.routes r ON r.id = pl.route_id
        LEFT JOIN public.workers w ON w.id = d.worker_id
        WHERE d.status IN ('delivered', 'partial')
          AND GREATEST(
                0,
                COALESCE(d.delivered_amount, 0)
                - COALESCE(pdp.settled_collected, 0)
                - COALESCE(pdp.pending_cash_amount, 0)
                - COALESCE(pdp.pending_cheque_amount, 0)
                - COALESCE(pdp.pending_upi_amount, 0)
              ) > 0.01
          AND (p_start_date IS NULL OR COALESCE(d.delivery_date, pl.date) >= p_start_date)
          AND (p_end_date IS NULL OR COALESCE(d.delivery_date, pl.date) <= p_end_date)
          AND (p_route_id IS NULL OR pl.route_id = p_route_id)
          AND (p_worker_id IS NULL OR d.worker_id = p_worker_id)
        ORDER BY d.delivery_date ASC NULLS LAST, pt.name ASC
        LIMIT p_limit OFFSET p_offset
    ) t;

    RETURN COALESCE(v_result, '[]'::jsonb);
END;
$function$;

REVOKE EXECUTE ON FUNCTION public.get_pending_credit_deliveries(integer, integer, uuid, uuid, date, date) FROM anon, PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_pending_credit_deliveries(integer, integer, uuid, uuid, date, date) TO authenticated, service_role;

-- 2. Update get_financial_summary to expose cash_pending_approval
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
    WHERE (p_start_date IS NULL OR COALESCE(d.delivery_date, p.date) >= p_start_date)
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
    WHERE (p_start_date IS NULL OR pay.payment_date >= p_start_date)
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
            WHEN pay.delivery_id IS NULL OR (p_start_date IS NOT NULL AND d.delivery_date < p_start_date) THEN pay.amount
            ELSE 0
        END), 0)
    INTO v_current_period_collected, v_prior_outstanding_recoveries
    FROM public.payments pay
    LEFT JOIN public.deliveries d ON d.id = pay.delivery_id
    WHERE public._is_payment_realized(pay.payment_mode, pay.status, pay.verification_status)
      AND (p_start_date IS NULL OR pay.payment_date >= p_start_date)
      AND (p_end_date IS NULL OR pay.payment_date <= p_end_date)
      AND (p_picklist_id IS NULL OR COALESCE(pay.collected_picklist_id, pay.picklist_id) = p_picklist_id)
      AND (p_route_id IS NULL OR COALESCE(pay.collected_route_id, pay.route_id) = p_route_id)
      AND (p_worker_id IS NULL OR pay.worker_id = p_worker_id);

    WITH del_alloc AS (
        SELECT
            d.id AS delivery_id,
            COALESCE(d.is_explicit_credit, false) AS is_exp_credit,
            COALESCE(d.payment_mode, '') AS pay_mode,
            COALESCE(d.delivered_amount, 0) AS del_amt,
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
          AND COALESCE(d.delivered_amount, 0) > 0
          AND (p_start_date IS NULL OR d.delivery_date >= p_start_date)
          AND (p_end_date IS NULL OR d.delivery_date <= p_end_date)
          AND (p_picklist_id IS NULL OR d.picklist_id = p_picklist_id)
          AND (p_route_id IS NULL OR p.route_id = p_route_id)
          AND (p_worker_id IS NULL OR d.worker_id = p_worker_id)
    ),
    del_uncovered AS (
        SELECT
            is_exp_credit,
            pay_mode,
            GREATEST(0, del_amt - covered_amt) AS uncovered
        FROM del_alloc
    )
    SELECT
        COALESCE(SUM(CASE WHEN (is_exp_credit OR pay_mode = 'credit') THEN uncovered ELSE 0 END), 0),
        COALESCE(SUM(CASE WHEN NOT (is_exp_credit OR pay_mode = 'credit') THEN uncovered ELSE 0 END), 0),
        COALESCE(SUM(uncovered), 0)
    INTO v_explicit_credit, v_unclassified_pending, v_credit_sales_created
    FROM del_uncovered;

    SELECT
        COALESCE(SUM(e.amount), 0),
        COALESCE(SUM(CASE WHEN e.payment_method = 'cash' THEN e.amount ELSE 0 END), 0),
        COALESCE(SUM(CASE WHEN e.payment_method <> 'cash' THEN e.amount ELSE 0 END), 0)
    INTO v_total_expenses, v_cash_expenses, v_bank_expenses
    FROM public.expenses e
    WHERE e.status = 'approved'
      AND (p_start_date IS NULL OR e.date >= p_start_date)
      AND (p_end_date IS NULL OR e.date <= p_end_date)
      AND (p_picklist_id IS NULL OR e.picklist_id = p_picklist_id)
      AND (p_route_id IS NULL OR e.route_id = p_route_id)
      AND (p_worker_id IS NULL OR e.worker_id = p_worker_id);

    SELECT
        COALESCE(SUM(p.cash_discrepancy), 0),
        COALESCE(SUM(p.net_cash_deposit), 0)
    INTO v_cash_discrepancy, v_net_cash_deposit
    FROM public.picklists p
    WHERE p.financial_reconciliation_status IN ('reconciled', 'discrepancy')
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
        'net_cash',                     v_cash_collected - v_cash_expenses,
        'contribution_before_cogs',     v_total_revenue - v_total_expenses
    );
END;
$function$;

REVOKE EXECUTE ON FUNCTION public.get_financial_summary(date, date, uuid, uuid, uuid) FROM anon, PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_financial_summary(date, date, uuid, uuid, uuid) TO authenticated, service_role;

COMMIT;
