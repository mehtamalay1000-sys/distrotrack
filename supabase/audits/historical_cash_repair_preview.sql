-- ============================================================================
-- READ-ONLY Historical Cash Reconciliation Repair Preview
-- Target: Production (towyscllpnwofgweyrqi) — NO WRITES, NO REPAIRS EXECUTED
-- Purpose: Uses immutable picklist UUIDs and strict evidence criteria.
--          Excludes archived, draft, and in-progress sessions.
-- ============================================================================

BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL statement_timeout = '60s';

WITH pay_agg AS (
    SELECT
        COALESCE(pay.collected_picklist_id, pay.picklist_id) AS pl_id,
        COALESCE(SUM(CASE
            WHEN pay.payment_mode = 'cash'
             AND pay.status IN ('collected', 'cleared')
             AND COALESCE(pay.verification_status, 'not_required') <> 'rejected'
             AND COALESCE(pay.collection_scope, 'unspecified') <> 'prior_outstanding'
             AND (pay.received_by_worker_id IS NOT NULL OR (pay.received_by_worker_id IS NULL AND pay.recorded_by_user_id IS NULL))
            THEN pay.amount ELSE 0
        END), 0) AS confirmed_worker_cash,
        COALESCE(SUM(CASE
            WHEN pay.payment_mode = 'cash'
             AND (pay.status = 'pending' OR pay.verification_status = 'pending_verification')
             AND pay.status NOT IN ('reversed', 'cancelled', 'rejected', 'bounced')
             AND COALESCE(pay.verification_status, 'not_required') <> 'rejected'
            THEN pay.amount ELSE 0
        END), 0) AS pending_cash,
        COALESCE(SUM(CASE
            WHEN pay.payment_mode = 'cash'
             AND pay.status IN ('collected', 'cleared')
             AND COALESCE(pay.verification_status, 'not_required') <> 'rejected'
             AND pay.collection_scope = 'prior_outstanding'
            THEN pay.amount ELSE 0
        END), 0) AS prior_outstanding_cash,
        COALESCE(SUM(CASE
            WHEN pay.payment_mode = 'cash'
             AND NOT (pay.status IN ('reversed', 'cancelled', 'rejected', 'bounced') OR pay.verification_status = 'rejected')
             AND NOT (pay.received_by_worker_id IS NULL AND pay.recorded_by_user_id IS NOT NULL AND pay.recorded_by_role IN ('owner', 'master'))
             AND NOT (
                 (pay.received_by_worker_id IS NOT NULL OR (pay.received_by_worker_id IS NULL AND pay.recorded_by_user_id IS NULL))
                 AND (
                     (pay.status IN ('collected', 'cleared') AND COALESCE(pay.collection_scope, 'unspecified') <> 'prior_outstanding')
                     OR ((pay.status = 'pending' OR pay.verification_status = 'pending_verification') AND COALESCE(pay.collection_scope, 'unspecified') <> 'prior_outstanding')
                     OR (pay.status IN ('collected', 'cleared') AND pay.collection_scope = 'prior_outstanding')
                 )
             )
            THEN pay.amount ELSE 0
        END), 0) AS unknown_collector_cash
    FROM public.payments pay
    WHERE COALESCE(pay.collected_picklist_id, pay.picklist_id) IS NOT NULL
    GROUP BY COALESCE(pay.collected_picklist_id, pay.picklist_id)
),
exp_agg AS (
    SELECT
        e.picklist_id,
        COALESCE(SUM(CASE WHEN e.status = 'approved' AND e.payment_method = 'cash' AND e.expense_type = 'route_operating' THEN e.amount ELSE 0 END), 0) AS approved_route_op_cash,
        COALESCE(SUM(CASE WHEN e.status = 'pending' THEN e.amount ELSE 0 END), 0) AS pending_expenses,
        COALESCE(SUM(CASE WHEN e.status = 'approved' AND e.payment_method = 'cash' AND e.expense_type = 'worker_personal' THEN e.amount ELSE 0 END), 0) AS approved_personal_cash
    FROM public.expenses e
    WHERE e.picklist_id IS NOT NULL
    GROUP BY e.picklist_id
),
stock_agg AS (
    SELECT
        rse.picklist_id,
        COUNT(*) FILTER (WHERE rse.status = 'open' OR rse.exception_type = 'checkin_discrepancy') AS stock_evidence_count
    FROM public.route_stock_exceptions rse
    GROUP BY rse.picklist_id
)
SELECT
    p.id AS picklist_id,
    p.picklist_number,
    p.date,
    p.status AS current_status,
    p.financial_reconciliation_status AS current_fin_status,
    p.expected_cash AS current_expected_cash,
    p.net_cash_deposit AS current_net_cash_deposit,
    p.actual_cash_returned AS preserved_actual_cash_returned,
    p.cash_discrepancy AS current_cash_discrepancy,
    COALESCE(pa.confirmed_worker_cash, 0) AS calc_confirmed_worker_cash,
    COALESCE(ea.approved_route_op_cash, 0) AS calc_route_op_cash_expenses,
    (COALESCE(pa.confirmed_worker_cash, 0) - COALESCE(ea.approved_route_op_cash, 0)) AS proposed_net_cash_deposit,
    (p.actual_cash_returned - (COALESCE(pa.confirmed_worker_cash, 0) - COALESCE(ea.approved_route_op_cash, 0))) AS proposed_cash_discrepancy,
    COALESCE(pa.pending_cash, 0) AS separate_pending_cash,
    COALESCE(pa.prior_outstanding_cash, 0) AS separate_prior_outstanding_cash,
    COALESCE(ea.pending_expenses, 0) AS pending_expenses,
    COALESCE(sa.stock_evidence_count, 0) AS stock_evidence_count,
    CASE
        WHEN p.status IN ('completed', 'pending_reconciliation')
         AND p.financial_reconciliation_status IN ('reconciled', 'discrepancy')
         AND COALESCE(ea.approved_route_op_cash, 0) > 0
         AND p.cash_discrepancy IS NOT NULL
         AND ABS(p.cash_discrepancy) > 0.01
         AND ABS(p.cash_discrepancy + ea.approved_route_op_cash) <= 0.01
         AND p.actual_cash_returned IS NOT NULL
         AND ABS(p.actual_cash_returned - (COALESCE(pa.confirmed_worker_cash, 0) - ea.approved_route_op_cash)) <= 0.01
         AND COALESCE(pa.pending_cash, 0) = 0
         AND COALESCE(pa.unknown_collector_cash, 0) = 0
         AND COALESCE(ea.pending_expenses, 0) = 0
         AND COALESCE(ea.approved_personal_cash, 0) = 0
            THEN 'REPAIR_CANDIDATE_EVIDENCE_VERIFIED'
        WHEN p.financial_reconciliation_status = 'discrepancy'
         AND COALESCE(p.cash_discrepancy, 0) = 0
         AND p.actual_cash_returned IS NOT NULL
         AND ABS(p.actual_cash_returned - (COALESCE(pa.confirmed_worker_cash, 0) - COALESCE(ea.approved_route_op_cash, 0))) <= 0.01
         AND COALESCE(sa.stock_evidence_count, 0) > 0
            THEN 'STOCK_ONLY_PRESERVE_ZERO_CASH_DIFF'
        ELSE 'AMBIGUOUS_OR_NO_REPAIR_MANUAL_REVIEW'
    END AS proposed_action
FROM public.picklists p
LEFT JOIN pay_agg pa ON pa.pl_id = p.id
LEFT JOIN exp_agg ea ON ea.picklist_id = p.id
LEFT JOIN stock_agg sa ON sa.picklist_id = p.id
WHERE p.picklist_number !~ '__ARCH_[0-9]{14}$'
  AND p.status IN ('completed', 'pending_reconciliation')
  AND (
      ABS(COALESCE(p.cash_discrepancy, 0)) > 0.01
      OR p.financial_reconciliation_status = 'discrepancy'
      OR p.actual_cash_returned IS NULL
  )
ORDER BY p.date DESC, p.picklist_number DESC;

ROLLBACK;
