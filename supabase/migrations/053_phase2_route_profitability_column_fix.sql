-- ============================================================================
-- DistroTrack v2 — Migration 053: Fix picklists.financial_reconciled_at column
-- reference inside public.get_route_profitability
-- ============================================================================
-- Migration 051 referenced p.reconciled_at which does not exist on public.picklists;
-- the authoritative column name in schema/migrations is p.financial_reconciled_at.
-- ============================================================================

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
SET search_path = public, auth, pg_temp
AS $function$
DECLARE
    v_result jsonb := '[]'::jsonb;
    v_totals record;
    v_row record;
BEGIN
    IF auth.role() <> 'service_role' THEN
        IF auth.uid() IS NULL OR NOT public.is_current_user_admin_or_master() THEN
            RAISE EXCEPTION 'Unauthorized: Only Owner or Master may access route profitability metrics.' USING ERRCODE = '42501';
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
                COALESCE(p.cash_discrepancy, 0) AS cash_discrepancy,
                COALESCE(p.net_cash_deposit, 0) AS actual_cash_returned,
                p.financial_reconciled_at AS reconciled_at
            FROM public.picklists p
            JOIN public.routes r ON r.id = p.route_id
            LEFT JOIN public.workers w ON w.id = p.worker_id
            LEFT JOIN public.deliveries d ON d.picklist_id = p.id
            LEFT JOIN del_covered dc ON dc.delivery_id = d.id
            WHERE (p_route_id IS NULL OR p.route_id = p_route_id)
              AND (p_picklist_id IS NULL OR p.id = p_picklist_id)
              AND (p_start_date IS NULL OR p.date >= p_start_date)
              AND (p_end_date IS NULL OR p.date <= p_end_date)
              AND (p_worker_id IS NULL OR p.worker_id = p_worker_id)
            GROUP BY p.id, p.picklist_number, p.date, p.route_id, r.name, r.code, p.worker_id, w.name, p.total_amount, p.financial_reconciliation_status, p.cash_discrepancy, p.net_cash_deposit, p.financial_reconciled_at
        ),
        picklist_pay AS (
            SELECT
                COALESCE(pay.collected_picklist_id, pay.picklist_id) AS pl_id,
                COALESCE(SUM(CASE WHEN pay.payment_mode = 'cash' AND pay.status IN ('collected', 'cleared') THEN pay.amount ELSE 0 END), 0) AS cash_collected,
                COALESCE(SUM(CASE WHEN pay.payment_mode = 'cash' AND pay.status IN ('collected', 'cleared')
                                  AND (pay.received_by_worker_id IS NOT NULL OR (pay.received_by_worker_id IS NULL AND pay.recorded_by_user_id IS NULL)) THEN pay.amount ELSE 0 END), 0) AS worker_held_cash,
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
            COALESCE(pp.total_collected, 0) AS total_collected,
            COALESCE(pp.cash_collected, 0) AS cash_collected,
            COALESCE(pp.worker_held_cash, 0) AS worker_held_cash,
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
            COALESCE(pe.cash_expenses, 0) AS cash_expenses,
            COALESCE(pe.non_cash_expenses, 0) AS non_cash_expenses,
            COALESCE(pe.pending_expenses, 0) AS pending_expenses,
            (COALESCE(pp.worker_held_cash, 0) - COALESCE(pe.cash_expenses, 0)) AS expected_cash,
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
        LEFT JOIN picklist_items_cogs pic ON pic.picklist_id = pr.picklist_id
        LEFT JOIN picklist_pay pp ON pp.pl_id = pr.picklist_id
        LEFT JOIN picklist_exp pe ON pe.picklist_id = pr.picklist_id
        ORDER BY pr.date DESC, pr.route_name ASC
    LOOP
        v_result := v_result || jsonb_build_object(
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
            'worker_held_cash',              v_row.worker_held_cash,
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
            'cash_expenses',                 v_row.cash_expenses,
            'non_cash_expenses',             v_row.non_cash_expenses,
            'pending_expenses',              v_row.pending_expenses,
            'expected_cash',                 v_row.expected_cash,
            'actual_cash_returned',          v_row.actual_cash_returned,
            'cash_discrepancy',              v_row.cash_discrepancy,
            'financial_status',              v_row.financial_status,
            'reconciled_at',                 v_row.reconciled_at,
            'contribution_before_cogs',      v_row.contribution_before_cogs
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
        COALESCE(SUM((elem->>'cash_expenses')::numeric), 0) AS total_cash_expenses,
        COALESCE(SUM((elem->>'non_cash_expenses')::numeric), 0) AS total_non_cash_expenses,
        COALESCE(SUM((elem->>'expected_cash')::numeric), 0) AS total_expected_cash,
        COALESCE(SUM((elem->>'actual_cash_returned')::numeric), 0) AS total_actual_cash,
        COALESCE(SUM((elem->>'cash_discrepancy')::numeric), 0) AS total_cash_discrepancy,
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
