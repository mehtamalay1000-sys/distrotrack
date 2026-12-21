-- ============================================================================
-- DistroTrack — Phase 1 Read-Only Production Cash & Expense Reconciliation Audit
-- Target: Production (towyscllpnwofgweyrqi) — READ-ONLY SELECT STATEMENTS ONLY
--
-- EXPORT INSTRUCTIONS:
--   * In Supabase SQL Editor: running multiple SELECTs at once only shows the
--     final grid. To export each result set independently without losing earlier
--     results, keep the BEGIN/SET LOCAL wrapper and ROLLBACK, and highlight +
--     execute one [RESULT SET N] query at a time (then click Export CSV).
--   * In psql: run the whole file with `\o audit_output.txt` or wrap each
--     numbered query in `\copy (...) TO 'result_N.csv' CSV HEADER`.
-- ============================================================================

BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL statement_timeout = '60s';

-- ============================================================================
-- [RESULT SET 1] PICKLIST-WISE CASH, PAYMENT, EXPENSE & SCENARIO AUDIT
-- Covers: all 9 target picklists + all other discrepant, pending, missing
--         declaration, and archived (__ARCH_[0-9]{14}$) picklists.
-- ============================================================================
WITH pay_agg AS (
    SELECT
        COALESCE(pay.collected_picklist_id, pay.picklist_id) AS pl_id,
        COALESCE(SUM(CASE WHEN pay.payment_mode = 'cash' THEN pay.amount ELSE 0 END), 0) AS total_cash_rows_amount,
        -- Mutually exclusive cash partition:
        -- 1. Confirmed worker cash (eligible for route handover)
        COALESCE(SUM(CASE
            WHEN pay.payment_mode = 'cash'
             AND pay.status IN ('collected', 'cleared')
             AND COALESCE(pay.verification_status, 'not_required') <> 'rejected'
             AND COALESCE(pay.collection_scope, 'unspecified') <> 'prior_outstanding'
             AND (pay.received_by_worker_id IS NOT NULL OR (pay.received_by_worker_id IS NULL AND pay.recorded_by_user_id IS NULL))
            THEN pay.amount ELSE 0
        END), 0) AS confirmed_worker_cash,
        -- 2. Pending worker cash (awaiting approval, not rejected/reversed)
        COALESCE(SUM(CASE
            WHEN pay.payment_mode = 'cash'
             AND (pay.status = 'pending' OR pay.verification_status = 'pending_verification')
             AND pay.status NOT IN ('reversed', 'cancelled', 'rejected', 'bounced')
             AND COALESCE(pay.verification_status, 'not_required') <> 'rejected'
             AND COALESCE(pay.collection_scope, 'unspecified') <> 'prior_outstanding'
             AND (pay.received_by_worker_id IS NOT NULL OR (pay.received_by_worker_id IS NULL AND pay.recorded_by_user_id IS NULL))
            THEN pay.amount ELSE 0
        END), 0) AS pending_worker_cash,
        -- 3. Prior outstanding physically collected by worker on this route (separate for handover analysis)
        COALESCE(SUM(CASE
            WHEN pay.payment_mode = 'cash'
             AND pay.status IN ('collected', 'cleared')
             AND COALESCE(pay.verification_status, 'not_required') <> 'rejected'
             AND pay.collection_scope = 'prior_outstanding'
             AND (pay.received_by_worker_id IS NOT NULL OR (pay.received_by_worker_id IS NULL AND pay.recorded_by_user_id IS NULL))
            THEN pay.amount ELSE 0
        END), 0) AS prior_outstanding_worker_cash,
        -- 4. Admin office cash (recorded by owner/master without worker receipt)
        COALESCE(SUM(CASE
            WHEN pay.payment_mode = 'cash'
             AND pay.status NOT IN ('reversed', 'cancelled', 'rejected', 'bounced')
             AND COALESCE(pay.verification_status, 'not_required') <> 'rejected'
             AND pay.received_by_worker_id IS NULL
             AND pay.recorded_by_user_id IS NOT NULL
             AND pay.recorded_by_role IN ('owner', 'master')
            THEN pay.amount ELSE 0
        END), 0) AS admin_office_cash,
        -- 5. Reversed / cancelled / bounced / rejected cash
        COALESCE(SUM(CASE
            WHEN pay.payment_mode = 'cash'
             AND (pay.status IN ('reversed', 'cancelled', 'rejected', 'bounced') OR pay.verification_status = 'rejected')
            THEN pay.amount ELSE 0
        END), 0) AS reversed_cash,
        -- 6. Unknown collector cash (catch-all so categories are strictly mutually exclusive & exhaustive)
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
        END), 0) AS unknown_collector_cash,
        COALESCE(SUM(CASE
            WHEN pay.payment_mode = 'upi'
             AND pay.status NOT IN ('reversed', 'cancelled', 'rejected', 'bounced')
             AND COALESCE(pay.verification_status, 'not_required') <> 'rejected'
            THEN pay.amount ELSE 0
        END), 0) AS active_upi,
        COALESCE(SUM(CASE
            WHEN pay.payment_mode = 'cheque'
             AND pay.status IN ('pending', 'cleared')
            THEN pay.amount ELSE 0
        END), 0) AS active_cheque,
        ARRAY_AGG(pay.id ORDER BY pay.created_at) FILTER (WHERE pay.payment_mode = 'cash') AS cash_payment_ids
    FROM public.payments pay
    WHERE COALESCE(pay.collected_picklist_id, pay.picklist_id) IS NOT NULL
    GROUP BY COALESCE(pay.collected_picklist_id, pay.picklist_id)
),
exp_agg AS (
    SELECT
        e.picklist_id,
        -- Separated by expense_type & payment_method without assuming confirmed funding
        COALESCE(SUM(CASE WHEN e.status = 'approved' AND e.payment_method = 'cash' AND e.expense_type = 'route_operating' THEN e.amount ELSE 0 END), 0) AS approved_cash_route_operating,
        COALESCE(SUM(CASE WHEN e.status = 'approved' AND e.payment_method = 'cash' AND e.expense_type = 'worker_personal' THEN e.amount ELSE 0 END), 0) AS approved_cash_worker_personal,
        COALESCE(SUM(CASE WHEN e.status = 'approved' AND e.payment_method <> 'cash' THEN e.amount ELSE 0 END), 0) AS approved_non_cash_company_or_upi,
        COALESCE(SUM(CASE WHEN e.status = 'pending' AND e.payment_method = 'cash' AND e.expense_type = 'route_operating' THEN e.amount ELSE 0 END), 0) AS pending_cash_route_operating,
        COALESCE(SUM(CASE WHEN e.status = 'pending' AND e.payment_method = 'cash' AND e.expense_type = 'worker_personal' THEN e.amount ELSE 0 END), 0) AS pending_cash_worker_personal,
        COALESCE(SUM(CASE WHEN e.status = 'pending' AND e.payment_method <> 'cash' THEN e.amount ELSE 0 END), 0) AS pending_non_cash_expenses,
        -- Unknown funding: current schema has no explicit funding_source column, so cash expenses have unconfirmed funding
        COALESCE(SUM(CASE WHEN e.status IN ('approved', 'pending') AND e.payment_method = 'cash' THEN e.amount ELSE 0 END), 0) AS unknown_funding_cash_expenses,
        COALESCE(SUM(CASE WHEN e.status = 'approved' AND e.reimbursement_status = 'unpaid' THEN e.amount ELSE 0 END), 0) AS unpaid_reimbursement_liability,
        ARRAY_AGG(e.id ORDER BY e.created_at) AS expense_ids
    FROM public.expenses e
    WHERE e.picklist_id IS NOT NULL
    GROUP BY e.picklist_id
),
stock_agg AS (
    SELECT
        rse.picklist_id,
        COUNT(*) FILTER (WHERE rse.status = 'open') AS open_stock_exceptions,
        COUNT(*) FILTER (WHERE rse.exception_type = 'checkin_discrepancy') AS checkin_stock_exceptions
    FROM public.route_stock_exceptions rse
    GROUP BY rse.picklist_id
),
audit_rows AS (
    SELECT
        p.id AS picklist_id,
        p.picklist_number,
        (p.picklist_number ~ '__ARCH_[0-9]{14}$') AS is_archived,
        p.date,
        r.name AS route_name,
        w.name AS worker_name,
        p.status AS picklist_status,
        p.financial_reconciliation_status,
        p.completed_at,
        p.financial_reconciled_at,
        CASE WHEN p.actual_cash_returned IS NULL THEN 'NOT_DECLARED' ELSE 'DECLARED' END AS declaration_status,
        -- Cash breakdown (mutually exclusive)
        COALESCE(pa.confirmed_worker_cash, 0) AS confirmed_worker_cash,
        COALESCE(pa.pending_worker_cash, 0) AS pending_worker_cash,
        COALESCE(pa.prior_outstanding_worker_cash, 0) AS prior_outstanding_worker_cash,
        COALESCE(pa.admin_office_cash, 0) AS admin_office_cash,
        COALESCE(pa.reversed_cash, 0) AS reversed_cash,
        COALESCE(pa.unknown_collector_cash, 0) AS unknown_collector_cash,
        (COALESCE(pa.total_cash_rows_amount, 0) - (
            COALESCE(pa.confirmed_worker_cash, 0) + COALESCE(pa.pending_worker_cash, 0)
            + COALESCE(pa.prior_outstanding_worker_cash, 0) + COALESCE(pa.admin_office_cash, 0)
            + COALESCE(pa.reversed_cash, 0) + COALESCE(pa.unknown_collector_cash, 0)
        )) AS cash_partition_check_diff,
        -- Expenses breakdown
        COALESCE(ea.approved_cash_route_operating, 0) AS approved_cash_route_operating,
        COALESCE(ea.approved_cash_worker_personal, 0) AS approved_cash_worker_personal,
        COALESCE(ea.approved_non_cash_company_or_upi, 0) AS approved_non_cash_company_or_upi,
        COALESCE(ea.pending_cash_route_operating, 0) AS pending_cash_route_operating,
        COALESCE(ea.pending_cash_worker_personal, 0) AS pending_cash_worker_personal,
        COALESCE(ea.unknown_funding_cash_expenses, 0) AS unknown_funding_cash_expenses,
        COALESCE(ea.unpaid_reimbursement_liability, 0) AS reimbursement_liability,
        -- Stored values (NULLs preserved)
        p.expected_cash AS stored_expected_cash,
        p.net_cash_deposit AS stored_net_cash_deposit,
        p.actual_cash_returned AS actual_declared_cash,
        p.cash_discrepancy AS stored_variance,
        -- Scenario-based expected handover (without assuming unconfirmed funding)
        COALESCE(pa.confirmed_worker_cash, 0) AS scenario_expected_no_exp_deduction,
        (COALESCE(pa.confirmed_worker_cash, 0) - COALESCE(ea.approved_cash_route_operating, 0)) AS scenario_expected_route_op_approved,
        (COALESCE(pa.confirmed_worker_cash, 0) - COALESCE(ea.approved_cash_route_operating, 0) - COALESCE(ea.approved_cash_worker_personal, 0)) AS scenario_expected_all_approved_cash,
        (COALESCE(pa.confirmed_worker_cash, 0) - COALESCE(ea.approved_cash_route_operating, 0) - COALESCE(ea.pending_cash_route_operating, 0)) AS scenario_expected_route_op_incl_pending,
        (COALESCE(pa.confirmed_worker_cash, 0) + COALESCE(pa.prior_outstanding_worker_cash, 0) - COALESCE(ea.approved_cash_route_operating, 0)) AS scenario_expected_incl_prior_recovery,
        -- Scenario-based variances (NULL whenever actual_cash_returned IS NULL)
        (p.actual_cash_returned - (COALESCE(pa.confirmed_worker_cash, 0) - COALESCE(ea.approved_cash_route_operating, 0))) AS calc_variance_route_op_approved,
        (p.actual_cash_returned - (COALESCE(pa.confirmed_worker_cash, 0) - COALESCE(ea.approved_cash_route_operating, 0) - COALESCE(ea.pending_cash_route_operating, 0))) AS calc_variance_route_op_incl_pending,
        (p.actual_cash_returned - (COALESCE(pa.confirmed_worker_cash, 0) + COALESCE(pa.prior_outstanding_worker_cash, 0) - COALESCE(ea.approved_cash_route_operating, 0))) AS calc_variance_incl_prior_recovery,
        COALESCE(sa.open_stock_exceptions, 0) AS open_stock_exceptions,
        COALESCE(sa.checkin_stock_exceptions, 0) AS checkin_stock_exceptions,
        CASE
            WHEN p.picklist_number ~ '__ARCH_[0-9]{14}$' THEN 'ARCHIVED_PICKLIST'
            WHEN p.actual_cash_returned IS NULL THEN 'NOT_DECLARED'
            WHEN COALESCE(ea.pending_cash_route_operating, 0) > 0
             AND p.cash_discrepancy IS NOT NULL
             AND ABS(p.cash_discrepancy + COALESCE(ea.pending_cash_route_operating, 0)) <= 0.01
                THEN 'PENDING_ROUTE_OP_EXPENSE_NOT_DEDUCTED'
            WHEN p.financial_reconciliation_status = 'discrepancy'
             AND COALESCE(p.cash_discrepancy, 0) = 0
             AND ABS(p.actual_cash_returned - (COALESCE(pa.confirmed_worker_cash, 0) - COALESCE(ea.approved_cash_route_operating, 0))) <= 0.01
             AND (COALESCE(sa.open_stock_exceptions, 0) > 0 OR COALESCE(sa.checkin_stock_exceptions, 0) > 0)
                THEN 'STOCK_ONLY_DISCREPANCY'
            WHEN p.financial_reconciliation_status = 'discrepancy'
             AND COALESCE(p.cash_discrepancy, 0) = 0
                THEN 'NEEDS_REVIEW'
            WHEN p.net_cash_deposit IS NOT NULL
             AND ABS(p.net_cash_deposit - (COALESCE(pa.confirmed_worker_cash, 0) - COALESCE(ea.approved_cash_route_operating, 0))) > 0.01
                THEN 'POST_RECONCILIATION_DRIFT_OR_FUNDING_MISMATCH'
            WHEN ABS(COALESCE(p.cash_discrepancy, 0)) > 0.01
                THEN 'UNRESOLVED_CASH_VARIANCE'
            ELSE 'RECONCILED_OK'
        END AS suspected_root_cause,
        pa.cash_payment_ids,
        ea.expense_ids
    FROM public.picklists p
    LEFT JOIN public.routes r ON r.id = p.route_id
    LEFT JOIN public.workers w ON w.id = p.worker_id
    LEFT JOIN pay_agg pa ON pa.pl_id = p.id
    LEFT JOIN exp_agg ea ON ea.picklist_id = p.id
    LEFT JOIN stock_agg sa ON sa.picklist_id = p.id
)
SELECT *
FROM audit_rows
WHERE picklist_number IN (
    'W037P5019', 'W037P5015', 'W037P5017', 'W037P5013', 'W037P5011',
    'W037P5008', 'W037P5003', 'W037P5005', 'W037P4999'
)
   OR is_archived
   OR picklist_status = 'pending_reconciliation'
   OR financial_reconciliation_status = 'discrepancy'
   OR ABS(COALESCE(stored_variance, 0)) > 0.01
   OR ABS(COALESCE(calc_variance_route_op_approved, 0)) > 0.01
   OR pending_cash_route_operating > 0
   OR pending_worker_cash > 0
   OR (declaration_status = 'NOT_DECLARED' AND (confirmed_worker_cash > 0 OR picklist_status = 'completed'))
ORDER BY is_archived ASC, date DESC, picklist_number DESC;

-- ============================================================================
-- [RESULT SET 2] HISTORICAL EXPENSE APPROVAL DRIFT & TIMING AUDIT
-- Detects expenses approved after check-in/completion where stored variance
-- equals -expense.amount and recalculated variance becomes 0 under route_op.
-- ============================================================================
WITH pay_cash AS (
    SELECT
        COALESCE(pay.collected_picklist_id, pay.picklist_id) AS pl_id,
        COALESCE(SUM(CASE
            WHEN pay.payment_mode = 'cash'
             AND pay.status IN ('collected', 'cleared')
             AND COALESCE(pay.verification_status, 'not_required') <> 'rejected'
             AND COALESCE(pay.collection_scope, 'unspecified') <> 'prior_outstanding'
             AND (pay.received_by_worker_id IS NOT NULL OR (pay.received_by_worker_id IS NULL AND pay.recorded_by_user_id IS NULL))
            THEN pay.amount ELSE 0
        END), 0) AS confirmed_worker_cash
    FROM public.payments pay
    WHERE COALESCE(pay.collected_picklist_id, pay.picklist_id) IS NOT NULL
    GROUP BY COALESCE(pay.collected_picklist_id, pay.picklist_id)
),
exp_approved AS (
    SELECT
        e.picklist_id,
        COALESCE(SUM(CASE WHEN e.status = 'approved' AND e.payment_method = 'cash' AND e.expense_type = 'route_operating' THEN e.amount ELSE 0 END), 0) AS approved_cash_route_operating
    FROM public.expenses e
    WHERE e.picklist_id IS NOT NULL
    GROUP BY e.picklist_id
)
SELECT
    p.id AS picklist_id,
    p.picklist_number,
    (p.picklist_number ~ '__ARCH_[0-9]{14}$') AS is_archived,
    p.status AS picklist_status,
    p.financial_reconciliation_status,
    p.completed_at AS checkin_or_completed_at,
    p.financial_reconciled_at,
    e.id AS expense_id,
    e.category,
    e.amount AS expense_amount,
    e.payment_method,
    e.expense_type,
    e.status AS expense_status,
    e.reimbursement_status,
    e.approved_by,
    e.created_at AS expense_created_at,
    e.approved_at AS expense_approved_at,
    CASE
        WHEN p.financial_reconciled_at IS NULL AND p.completed_at IS NULL THEN 'UNCERTAIN_NO_CHECKIN_TIMESTAMP'
        WHEN e.status = 'approved' AND e.approved_at IS NULL THEN 'UNCERTAIN_NO_APPROVAL_TIMESTAMP'
        ELSE 'EXACT_TIMESTAMPS'
    END AS timing_certainty,
    CASE
        WHEN p.financial_reconciled_at IS NOT NULL AND e.approved_at IS NOT NULL AND e.approved_at > p.financial_reconciled_at THEN 'APPROVED_AFTER_RECONCILIATION'
        WHEN p.completed_at IS NOT NULL AND e.approved_at IS NOT NULL AND e.approved_at > p.completed_at THEN 'APPROVED_AFTER_COMPLETION'
        WHEN p.completed_at IS NOT NULL AND e.created_at > p.completed_at THEN 'CREATED_AFTER_COMPLETION'
        WHEN e.idempotency_key LIKE 'exp:%' THEN 'SUBMITTED_DURING_ROUTE_CHECKIN'
        ELSE 'BEFORE_OR_STANDALONE'
    END AS submission_and_approval_timing,
    p.cash_discrepancy AS stored_variance,
    (p.actual_cash_returned - (COALESCE(pc.confirmed_worker_cash, 0) - COALESCE(ea.approved_cash_route_operating, 0))) AS recalc_variance_route_op,
    (
        e.status = 'approved'
        AND e.payment_method = 'cash'
        AND e.expense_type = 'route_operating'
        AND p.cash_discrepancy IS NOT NULL
        AND p.actual_cash_returned IS NOT NULL
        AND ABS(p.cash_discrepancy + e.amount) <= 0.01
        AND ABS(p.actual_cash_returned - (COALESCE(pc.confirmed_worker_cash, 0) - COALESCE(ea.approved_cash_route_operating, 0))) <= 0.01
    ) AS is_post_checkin_approval_drift
FROM public.expenses e
JOIN public.picklists p ON p.id = e.picklist_id
LEFT JOIN pay_cash pc ON pc.pl_id = p.id
LEFT JOIN exp_approved ea ON ea.picklist_id = p.id
ORDER BY e.created_at DESC;

-- ============================================================================
-- [RESULT SET 3] DUPLICATE EXPENSE DEDUCTION & DUPLICATE CLAIM DETECTION
-- ============================================================================
WITH dup_claims AS (
    SELECT
        e.picklist_id,
        e.category,
        e.payment_method,
        ROUND(e.amount, 2) AS rounded_amount,
        COUNT(*) AS matching_claim_count,
        ARRAY_AGG(e.id ORDER BY e.created_at) AS duplicate_expense_ids
    FROM public.expenses e
    WHERE e.picklist_id IS NOT NULL
      AND e.status IN ('pending', 'approved')
    GROUP BY e.picklist_id, e.category, e.payment_method, ROUND(e.amount, 2)
    HAVING COUNT(*) > 1
),
exp_totals AS (
    SELECT
        e.picklist_id,
        COALESCE(SUM(CASE WHEN e.status = 'approved' THEN e.amount ELSE 0 END), 0) AS sum_approved_all,
        COALESCE(SUM(CASE WHEN e.status = 'approved' AND e.payment_method = 'cash' THEN e.amount ELSE 0 END), 0) AS sum_approved_cash,
        ARRAY_AGG(e.id ORDER BY e.created_at) FILTER (WHERE e.status = 'approved') AS approved_expense_ids
    FROM public.expenses e
    WHERE e.picklist_id IS NOT NULL
    GROUP BY e.picklist_id
)
SELECT
    p.id AS picklist_id,
    p.picklist_number,
    (p.picklist_number ~ '__ARCH_[0-9]{14}$') AS is_archived,
    p.expected_cash AS stored_expected_cash,
    p.net_cash_deposit AS stored_net_cash_deposit,
    (p.expected_cash - p.net_cash_deposit) AS stored_deducted_from_expected,
    p.total_expenses AS stored_total_expenses,
    COALESCE(et.sum_approved_all, 0) AS actual_approved_expenses_sum,
    COALESCE(et.sum_approved_cash, 0) AS actual_approved_cash_sum,
    dc.category AS dup_category,
    dc.rounded_amount AS dup_amount,
    dc.matching_claim_count,
    dc.duplicate_expense_ids,
    et.approved_expense_ids,
    CASE
        WHEN dc.matching_claim_count > 1 THEN 'POSSIBLE_DUPLICATE_EXPENSE_CLAIMS'
        WHEN p.expected_cash IS NOT NULL AND p.net_cash_deposit IS NOT NULL
         AND (p.expected_cash - p.net_cash_deposit) > COALESCE(et.sum_approved_cash, 0) + 0.01
            THEN 'STORED_DEDUCTION_EXCEEDS_APPROVED_CASH_EXPENSES'
        WHEN p.total_expenses IS NOT NULL
         AND ABS(p.total_expenses - COALESCE(et.sum_approved_all, 0)) > 0.01
            THEN 'STORED_TOTAL_EXPENSES_MISMATCH'
        ELSE 'OK'
    END AS duplicate_check_status
FROM public.picklists p
LEFT JOIN exp_totals et ON et.picklist_id = p.id
LEFT JOIN dup_claims dc ON dc.picklist_id = p.id
WHERE dc.matching_claim_count > 1
   OR (p.expected_cash IS NOT NULL AND p.net_cash_deposit IS NOT NULL AND ABS((p.expected_cash - p.net_cash_deposit) - COALESCE(et.sum_approved_cash, 0)) > 0.01)
   OR (p.total_expenses IS NOT NULL AND ABS(p.total_expenses - COALESCE(et.sum_approved_all, 0)) > 0.01);

-- ============================================================================
-- [RESULT SET 4] CONSOLIDATED SUMMARY
-- ============================================================================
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
        END), 0) AS confirmed_worker_cash
    FROM public.payments pay
    WHERE COALESCE(pay.collected_picklist_id, pay.picklist_id) IS NOT NULL
    GROUP BY COALESCE(pay.collected_picklist_id, pay.picklist_id)
),
exp_agg AS (
    SELECT
        e.picklist_id,
        COALESCE(SUM(CASE WHEN e.status = 'approved' AND e.payment_method = 'cash' AND e.expense_type = 'route_operating' THEN e.amount ELSE 0 END), 0) AS approved_cash_route_operating,
        COALESCE(SUM(CASE WHEN e.status = 'pending' AND e.payment_method = 'cash' AND e.expense_type = 'route_operating' THEN e.amount ELSE 0 END), 0) AS pending_cash_route_operating,
        COALESCE(SUM(CASE WHEN e.status IN ('approved', 'pending') AND e.payment_method = 'cash' THEN e.amount ELSE 0 END), 0) AS unknown_funding_cash_expenses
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
),
base AS (
    SELECT
        p.id,
        (p.picklist_number ~ '__ARCH_[0-9]{14}$') AS is_archived,
        p.status,
        p.financial_reconciliation_status,
        p.actual_cash_returned,
        p.net_cash_deposit,
        p.cash_discrepancy,
        p.total_expenses,
        COALESCE(pa.confirmed_worker_cash, 0) AS confirmed_worker_cash,
        COALESCE(ea.approved_cash_route_operating, 0) AS approved_cash_route_operating,
        COALESCE(ea.pending_cash_route_operating, 0) AS pending_cash_route_operating,
        COALESCE(ea.unknown_funding_cash_expenses, 0) AS unknown_funding_cash_expenses,
        (p.actual_cash_returned - (COALESCE(pa.confirmed_worker_cash, 0) - COALESCE(ea.approved_cash_route_operating, 0))) AS calc_variance_route_op_approved,
        COALESCE(sa.stock_evidence_count, 0) AS stock_evidence_count
    FROM public.picklists p
    LEFT JOIN pay_agg pa ON pa.pl_id = p.id
    LEFT JOIN exp_agg ea ON ea.picklist_id = p.id
    LEFT JOIN stock_agg sa ON sa.picklist_id = p.id
)
SELECT
    -- Non-archived metrics
    COALESCE(SUM(cash_discrepancy) FILTER (WHERE NOT is_archived), 0) AS total_stored_cash_variance_non_arch,
    COALESCE(SUM(cash_discrepancy) FILTER (
        WHERE NOT is_archived
          AND (
              (pending_cash_route_operating > 0 AND cash_discrepancy IS NOT NULL AND ABS(cash_discrepancy + pending_cash_route_operating) <= 0.01)
              OR (approved_cash_route_operating > 0 AND cash_discrepancy IS NOT NULL AND ABS(cash_discrepancy + approved_cash_route_operating) <= 0.01 AND ABS(COALESCE(calc_variance_route_op_approved, 999999)) <= 0.01)
          )
    ), 0) AS potential_expense_related_variance,
    COALESCE(SUM(calc_variance_route_op_approved) FILTER (WHERE NOT is_archived AND actual_cash_returned IS NOT NULL), 0) AS independently_calculated_variance_route_op,
    COALESCE(SUM(calc_variance_route_op_approved) FILTER (
        WHERE NOT is_archived
          AND actual_cash_returned IS NOT NULL
          AND ABS(calc_variance_route_op_approved) > 0.01
          AND NOT (pending_cash_route_operating > 0 AND ABS(calc_variance_route_op_approved + pending_cash_route_operating) <= 0.01)
    ), 0) AS genuine_unresolved_differences,
    COALESCE(SUM(unknown_funding_cash_expenses) FILTER (WHERE NOT is_archived), 0) AS unknown_funding_cash_expense_amounts,
    COUNT(*) FILTER (
        WHERE NOT is_archived
          AND actual_cash_returned IS NULL
          AND (status IN ('completed', 'pending_reconciliation') OR confirmed_worker_cash > 0)
    ) AS missing_cash_declarations_count,
    COUNT(*) FILTER (
        WHERE NOT is_archived
          AND financial_reconciliation_status = 'discrepancy'
          AND actual_cash_returned IS NOT NULL
          AND COALESCE(cash_discrepancy, 0) = 0
          AND ABS(calc_variance_route_op_approved) <= 0.01
          AND stock_evidence_count > 0
    ) AS stock_only_discrepancies_count,
    -- Archived metrics
    COUNT(*) FILTER (WHERE is_archived) AS archived_picklists_count,
    COALESCE(SUM(net_cash_deposit) FILTER (WHERE is_archived), 0) AS archived_net_cash_deposit_sum,
    COALESCE(SUM(cash_discrepancy) FILTER (WHERE is_archived), 0) AS archived_cash_discrepancy_sum,
    COALESCE(SUM(total_expenses) FILTER (WHERE is_archived), 0) AS archived_total_expenses_sum
FROM base;

ROLLBACK;
