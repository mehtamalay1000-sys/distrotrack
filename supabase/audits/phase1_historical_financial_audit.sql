-- ============================================================================
-- DistroTrack v2 — Phase 1 PRE-MIGRATION Read-Only Historical Financial Audit
-- File: supabase/audits/phase1_historical_financial_audit.sql
-- ============================================================================
-- STRICTLY READ-ONLY DIAGNOSTIC SCRIPT (SELECT ONLY — ZERO MUTATIONS).
-- Run BEFORE deploying/remediating with Migration 051 to inspect:
--   0. Executive summary counts & financial exposure
--   1. Credit payments incorrectly recorded/marked collected
--   2. Delivered records with missing or suspicious delivered amounts
--   3. Payments missing or conflicting picklist/invoice/route/worker links
--   4. Missing, duplicate, or mismatched sale ledger debits
--   5. Inconsistent party outstanding balances & unledgered opening balances
--   6. Incorrect invoice payment statuses
--   7. Picklist total_parties & picklist_parties vs deliveries discrepancies
--   8. UPI missing references, unverified legacy UPI, & duplicate UTR/cheques
--   9. Differences between stored route/picklist totals & authoritative payments
--  10. Multi-delivery invoices & direct invoice payments (delivery_id IS NULL)
--  11. Purchase UOMs outside DOZ impacting hardcoded /12 COGS normalization
-- ============================================================================

-- ── SECTION 0: Executive Summary Counts & Exposure ─────────────────────────────
SELECT '0.1 Active credit-mode payments in payments table' AS audit_check,
       COUNT(*) AS affected_records,
       COALESCE(SUM(amount), 0)::numeric(12,2) AS financial_exposure
FROM public.payments
WHERE payment_mode = 'credit' AND status NOT IN ('reversed', 'bounced', 'cancelled')
UNION ALL
SELECT '0.2 Delivered/partial records with delivered_amount = 0 and total_amount > 0',
       COUNT(*),
       COALESCE(SUM(total_amount), 0)::numeric(12,2)
FROM public.deliveries
WHERE status IN ('delivered', 'partial') AND COALESCE(delivered_amount, 0) = 0 AND COALESCE(total_amount, 0) > 0
UNION ALL
SELECT '0.3 Failed/cancelled/refused deliveries with delivered_amount > 0',
       COUNT(*),
       COALESCE(SUM(delivered_amount), 0)::numeric(12,2)
FROM public.deliveries
WHERE status IN ('failed', 'cancelled', 'refused') AND COALESCE(delivered_amount, 0) > 0
UNION ALL
SELECT '0.4 Delivery-linked payments missing/conflicting picklist/invoice/route/worker',
       COUNT(*),
       COALESCE(SUM(p.amount), 0)::numeric(12,2)
FROM public.payments p
JOIN public.deliveries d ON d.id = p.delivery_id
LEFT JOIN public.picklists pl ON pl.id = d.picklist_id
WHERE (d.picklist_id IS NOT NULL AND p.picklist_id IS DISTINCT FROM d.picklist_id)
   OR (d.invoice_id IS NOT NULL AND p.invoice_id IS DISTINCT FROM d.invoice_id)
   OR (pl.route_id IS NOT NULL AND p.route_id IS DISTINCT FROM pl.route_id)
   OR (COALESCE(d.worker_id, pl.worker_id) IS NOT NULL AND p.worker_id IS DISTINCT FROM COALESCE(d.worker_id, pl.worker_id))
UNION ALL
SELECT '0.5 Delivered/partial bills missing valid sale debit in ledger',
       COUNT(*),
       COALESCE(SUM(d.delivered_amount), 0)::numeric(12,2)
FROM public.deliveries d
WHERE d.status IN ('delivered', 'partial')
  AND COALESCE(d.delivered_amount, 0) > 0
  AND NOT EXISTS (
      SELECT 1 FROM public.party_financial_ledger l
      WHERE l.delivery_id = d.id AND l.entry_type = 'sale' AND l.status = 'valid'
  )
UNION ALL
SELECT '0.6 Active UPI payments missing reference_number (UTR)',
       COUNT(*),
       COALESCE(SUM(amount), 0)::numeric(12,2)
FROM public.payments
WHERE payment_mode = 'upi'
  AND status NOT IN ('reversed', 'bounced', 'cancelled')
  AND (reference_number IS NULL OR trim(reference_number) = '')
UNION ALL
SELECT '0.7 Normalized duplicate active UPI UTR groups (must review before unique index)',
       COUNT(*),
       COALESCE(SUM(group_amt), 0)::numeric(12,2)
FROM (
    SELECT upper(trim(reference_number)) AS norm_ref, SUM(amount) AS group_amt
    FROM public.payments
    WHERE payment_mode = 'upi' AND reference_number IS NOT NULL AND trim(reference_number) <> ''
      AND status NOT IN ('reversed', 'bounced', 'cancelled')
    GROUP BY upper(trim(reference_number))
    HAVING COUNT(*) > 1
) dup_utr
UNION ALL
SELECT '0.8 Normalized duplicate active cheque groups per party',
       COUNT(*),
       COALESCE(SUM(group_amt), 0)::numeric(12,2)
FROM (
    SELECT party_id, upper(trim(cheque_number)) AS norm_chq, SUM(amount) AS group_amt
    FROM public.payments
    WHERE payment_mode = 'cheque' AND cheque_number IS NOT NULL AND trim(cheque_number) <> ''
      AND status IN ('pending', 'cleared')
    GROUP BY party_id, upper(trim(cheque_number))
    HAVING COUNT(*) > 1
) dup_chq
UNION ALL
SELECT '0.9 Picklists with picklist_parties vs deliveries mismatch or wrong total_parties',
       COUNT(*),
       0::numeric(12,2)
FROM public.picklists pl
WHERE COALESCE(pl.total_parties, 0) <> (
    SELECT COUNT(DISTINCT u.party_id) FROM (
        SELECT pp.party_id FROM public.picklist_parties pp WHERE pp.picklist_id = pl.id
        UNION
        SELECT d.party_id FROM public.deliveries d WHERE d.picklist_id = pl.id
    ) u
);

-- ── SECTION 1: Credit Payments Incorrectly Marked Collected ──────────────────
SELECT
    'SEC_1_CREDIT_MARKED_COLLECTED' AS issue_code,
    p.id AS payment_id,
    p.delivery_id,
    p.invoice_id,
    p.picklist_id,
    p.route_id,
    p.party_id,
    pt.name AS party_name,
    p.payment_date,
    p.payment_mode AS existing_payment_mode,
    p.status AS existing_status,
    p.amount AS existing_recorded_amount,
    0.00::numeric(12,2) AS expected_collected_amount,
    p.amount AS financial_difference,
    (SELECT COUNT(*) FROM public.party_financial_ledger l WHERE l.payment_id = p.id AND l.status = 'valid' AND l.direction = 'credit') AS existing_ledger_credits_count,
    (SELECT COALESCE(SUM(l.amount), 0) FROM public.party_financial_ledger l WHERE l.payment_id = p.id AND l.status = 'valid' AND l.direction = 'credit') AS existing_ledger_credit_amount,
    true AS determinable,
    'DETERMINABLE' AS review_status,
    'Reverse/cancel non-destructively via _internal_reverse_or_cancel_payment (posts debit ONLY if existing_ledger_credit_amount > 0; marks cancelled otherwise), mark delivery.is_explicit_credit = true, recompute aggregates.' AS proposed_correction_method
FROM public.payments p
LEFT JOIN public.parties pt ON pt.id = p.party_id
WHERE p.payment_mode = 'credit'
  AND p.status NOT IN ('reversed', 'bounced', 'cancelled')
ORDER BY p.payment_date DESC, p.created_at DESC;

-- ── SECTION 2: Delivered Records with Missing or Suspicious Delivered Amounts ─
WITH item_totals AS (
    SELECT
        di.delivery_id,
        COUNT(*) AS line_count,
        COALESCE(SUM(di.ordered_qty * di.rate), 0) AS ordered_item_sum,
        COALESCE(SUM(di.delivered_qty * di.rate), 0) AS delivered_item_sum,
        BOOL_AND(COALESCE(di.delivered_qty, 0) = 0 AND COALESCE(di.returned_qty, 0) = 0 AND COALESCE(di.damaged_qty, 0) = 0) AS no_item_disposition_recorded
    FROM public.delivery_items di
    GROUP BY di.delivery_id
)
SELECT
    'SEC_2_SUSPICIOUS_DELIVERED_AMOUNT' AS issue_code,
    d.id AS delivery_id,
    d.picklist_id,
    pl.picklist_number,
    r.code AS route_code,
    d.invoice_id,
    inv.invoice_number,
    d.party_id,
    pt.name AS party_name,
    d.status AS delivery_status,
    d.total_amount AS planned_invoice_amount,
    d.delivered_amount AS existing_delivered_amount,
    d.collected_amount AS existing_collected_amount,
    COALESCE(it.delivered_item_sum, 0) AS item_delivered_value,
    CASE
        WHEN d.status IN ('failed', 'cancelled', 'refused') AND COALESCE(d.delivered_amount, 0) > 0 THEN 0.00::numeric(12,2)
        WHEN d.status = 'delivered' AND COALESCE(it.delivered_item_sum, 0) > 0 AND COALESCE(d.delivered_amount, 0) = 0 AND COALESCE(d.total_amount, 0) > 0
             THEN d.total_amount
        ELSE NULL::numeric(12,2)
    END AS expected_delivered_amount,
    CASE
        WHEN d.status IN ('failed', 'cancelled', 'refused') AND COALESCE(d.delivered_amount, 0) > 0 THEN d.delivered_amount
        WHEN d.status = 'delivered' AND COALESCE(it.delivered_item_sum, 0) > 0 AND COALESCE(d.delivered_amount, 0) = 0 AND COALESCE(d.total_amount, 0) > 0
             THEN d.total_amount
        WHEN COALESCE(d.delivered_amount, 0) > COALESCE(d.total_amount, 0) + 1 AND COALESCE(d.total_amount, 0) > 0
             THEN d.delivered_amount - d.total_amount
        ELSE NULL::numeric(12,2)
    END AS financial_difference,
    CASE
        WHEN d.status = 'delivered' AND COALESCE(d.delivered_amount, 0) = 0 AND COALESCE(it.no_item_disposition_recorded, true) THEN false
        WHEN d.status = 'partial' AND COALESCE(d.delivered_amount, 0) = 0 AND COALESCE(it.delivered_item_sum, 0) = 0 THEN false
        WHEN d.status IN ('failed', 'cancelled', 'refused') AND COALESCE(d.delivered_amount, 0) > 0 THEN false
        ELSE true
    END AS determinable,
    CASE
        WHEN d.status = 'delivered' AND COALESCE(d.delivered_amount, 0) = 0 AND COALESCE(it.no_item_disposition_recorded, true)
             THEN 'MANUAL_ADMIN_REVIEW_REQUIRED (Marked delivered without item quantities; cannot fabricate delivered_amount)'
        WHEN d.status = 'partial' AND COALESCE(d.delivered_amount, 0) = 0 AND COALESCE(it.delivered_item_sum, 0) = 0
             THEN 'MANUAL_ADMIN_REVIEW_REQUIRED (Partial delivery has zero item delivered qty and zero delivered_amount)'
        WHEN d.status IN ('failed', 'cancelled', 'refused') AND COALESCE(d.delivered_amount, 0) > 0
             THEN 'MANUAL_ADMIN_REVIEW_REQUIRED (Non-zero delivered_amount on failed/cancelled/refused delivery)'
        ELSE 'DETERMINABLE'
    END AS review_status,
    'Verify physical POD / signed invoice; confirm delivered quantities rather than fabricating amounts.' AS proposed_correction_method
FROM public.deliveries d
LEFT JOIN item_totals it ON it.delivery_id = d.id
LEFT JOIN public.picklists pl ON pl.id = d.picklist_id
LEFT JOIN public.routes r ON r.id = pl.route_id
LEFT JOIN public.invoices inv ON inv.id = d.invoice_id
LEFT JOIN public.parties pt ON pt.id = d.party_id
WHERE (d.status IN ('delivered', 'partial') AND COALESCE(d.delivered_amount, 0) = 0 AND COALESCE(d.total_amount, 0) > 0)
   OR (d.status IN ('failed', 'cancelled', 'refused') AND COALESCE(d.delivered_amount, 0) > 0)
   OR (d.status = 'delivered' AND COALESCE(d.total_amount, 0) > 0 AND COALESCE(d.delivered_amount, 0) > d.total_amount + 1)
ORDER BY d.delivery_date DESC NULLS LAST;

-- ── SECTION 3: Payments Missing or Conflicting Picklist/Invoice/Route/Worker Links ─
SELECT
    'SEC_3_PAYMENT_RELATIONSHIP_GAP' AS issue_code,
    p.id AS payment_id,
    p.party_id,
    pt.name AS party_name,
    p.delivery_id,
    p.picklist_id AS existing_picklist_id,
    d.picklist_id AS expected_picklist_id,
    p.invoice_id AS existing_invoice_id,
    d.invoice_id AS expected_invoice_id,
    p.route_id AS existing_route_id,
    pl.route_id AS expected_route_id,
    p.worker_id AS existing_worker_id,
    COALESCE(d.worker_id, pl.worker_id) AS expected_worker_id,
    p.amount AS existing_amount,
    p.amount AS financial_difference,
    CASE
        WHEN p.delivery_id IS NOT NULL AND p.party_id IS DISTINCT FROM d.party_id THEN false
        WHEN p.delivery_id IS NULL AND p.invoice_id IS NULL AND p.picklist_id IS NULL THEN false
        ELSE true
    END AS determinable,
    CASE
        WHEN p.delivery_id IS NOT NULL AND p.party_id IS DISTINCT FROM d.party_id
             THEN 'MANUAL_ADMIN_REVIEW_REQUIRED (Payment party_id conflicts with delivery party_id)'
        WHEN p.delivery_id IS NULL AND p.invoice_id IS NULL AND p.picklist_id IS NULL
             THEN 'MANUAL_ADMIN_REVIEW_REQUIRED (Standalone payment without invoice/picklist linkage)'
        ELSE 'DETERMINABLE'
    END AS review_status,
    'Populate missing picklist_id, invoice_id, route_id, worker_id from parent delivery/picklist and create invoice_payment_allocations row.' AS proposed_correction_method
FROM public.payments p
LEFT JOIN public.deliveries d ON d.id = p.delivery_id
LEFT JOIN public.picklists pl ON pl.id = COALESCE(d.picklist_id, p.picklist_id)
LEFT JOIN public.parties pt ON pt.id = p.party_id
WHERE (
        p.delivery_id IS NOT NULL AND (
            (d.picklist_id IS NOT NULL AND p.picklist_id IS DISTINCT FROM d.picklist_id)
            OR (d.invoice_id IS NOT NULL AND p.invoice_id IS DISTINCT FROM d.invoice_id)
            OR (pl.route_id IS NOT NULL AND p.route_id IS DISTINCT FROM pl.route_id)
            OR (COALESCE(d.worker_id, pl.worker_id) IS NOT NULL AND p.worker_id IS DISTINCT FROM COALESCE(d.worker_id, pl.worker_id))
            OR (p.party_id IS DISTINCT FROM d.party_id)
        )
    )
   OR (p.delivery_id IS NULL AND (p.picklist_id IS NULL OR p.invoice_id IS NULL))
ORDER BY p.payment_date DESC, p.created_at DESC;

-- ── SECTION 4: Missing, Duplicate, or Mismatched Sale Ledger Debits ──────────
WITH sale_ledger_agg AS (
    SELECT
        l.delivery_id,
        COUNT(*) AS sale_entry_count,
        COALESCE(SUM(CASE WHEN l.direction = 'debit' THEN l.amount ELSE -l.amount END), 0) AS ledger_sale_total
    FROM public.party_financial_ledger l
    WHERE l.entry_type = 'sale' AND l.status = 'valid' AND l.delivery_id IS NOT NULL
    GROUP BY l.delivery_id
)
SELECT
    'SEC_4_SALE_LEDGER_DEBIT_ANOMALY' AS issue_code,
    d.id AS delivery_id,
    d.party_id,
    pt.name AS party_name,
    d.invoice_id,
    d.picklist_id,
    d.status AS delivery_status,
    COALESCE(d.delivered_amount, 0) AS existing_delivered_amount,
    COALESCE(sla.sale_entry_count, 0) AS sale_ledger_entry_count,
    COALESCE(sla.ledger_sale_total, 0) AS existing_ledger_sale_total,
    CASE WHEN COALESCE(d.delivered_amount, 0) > 0 THEN d.delivered_amount ELSE 0.00::numeric(12,2) END AS expected_ledger_sale_total,
    COALESCE(d.delivered_amount, 0) - COALESCE(sla.ledger_sale_total, 0) AS financial_difference,
    (COALESCE(d.delivered_amount, 0) > 0) AS determinable,
    CASE
        WHEN COALESCE(sla.sale_entry_count, 0) > 1 THEN 'DETERMINABLE (Duplicate sale debits detected)'
        WHEN COALESCE(d.delivered_amount, 0) = 0 AND COALESCE(sla.sale_entry_count, 0) > 0 THEN 'MANUAL_ADMIN_REVIEW_REQUIRED (Sale debit posted for 0-delivered delivery)'
        ELSE 'DETERMINABLE (Missing sale debit from pre-051 RPC)'
    END AS review_status,
    'After confirming delivered_amount and party opening_balance non-overlap, post single idempotent entry_type=''sale'' debit or compensating credit_adjustment for duplicates.' AS proposed_correction_method
FROM public.deliveries d
LEFT JOIN sale_ledger_agg sla ON sla.delivery_id = d.id
LEFT JOIN public.parties pt ON pt.id = d.party_id
WHERE (d.status IN ('delivered', 'partial') AND COALESCE(d.delivered_amount, 0) > 0 AND COALESCE(sla.sale_entry_count, 0) <> 1)
   OR (d.status IN ('delivered', 'partial') AND ABS(COALESCE(d.delivered_amount, 0) - COALESCE(sla.ledger_sale_total, 0)) > 0.01)
   OR (d.status NOT IN ('delivered', 'partial') AND COALESCE(sla.sale_entry_count, 0) > 0)
ORDER BY d.delivery_date DESC NULLS LAST;

-- ── SECTION 5: Inconsistent Party Outstanding Balances & Opening Balance Risk ─
WITH ledger_by_party AS (
    SELECT
        l.party_id,
        COALESCE(SUM(CASE WHEN l.direction = 'debit' THEN l.amount ELSE -l.amount END), 0) AS ledger_balance,
        COALESCE(SUM(CASE WHEN l.entry_type = 'sale' AND l.status = 'valid' THEN l.amount ELSE 0 END), 0) AS ledger_sales_total,
        COUNT(*) AS ledger_row_count
    FROM public.party_financial_ledger l
    WHERE l.status = 'valid'
    GROUP BY l.party_id
),
operational_by_party AS (
    SELECT
        d.party_id,
        COALESCE(SUM(CASE WHEN d.status IN ('delivered', 'partial') THEN COALESCE(d.delivered_amount, 0) ELSE 0 END), 0) AS operational_sales_total,
        COUNT(CASE WHEN d.status IN ('delivered', 'partial') AND COALESCE(d.delivered_amount, 0) > 0
                    AND NOT EXISTS (SELECT 1 FROM public.party_financial_ledger l2 WHERE l2.delivery_id = d.id AND l2.entry_type = 'sale' AND l2.status = 'valid')
                   THEN 1 END) AS missing_sale_debit_count
    FROM public.deliveries d
    GROUP BY d.party_id
),
realized_pay_by_party AS (
    SELECT
        pay.party_id,
        COALESCE(SUM(CASE
            WHEN pay.payment_mode IN ('cash', 'upi') AND pay.status IN ('collected', 'cleared') THEN pay.amount
            WHEN pay.payment_mode = 'cheque' AND pay.status = 'cleared' THEN pay.amount
            ELSE 0
        END), 0) AS operational_realized_payments
    FROM public.payments pay
    GROUP BY pay.party_id
)
SELECT
    'SEC_5_PARTY_OUTSTANDING_MISMATCH' AS issue_code,
    pt.id AS party_id,
    pt.code AS party_code,
    pt.name AS party_name,
    pt.outstanding_amount AS stored_party_outstanding,
    COALESCE(lbp.ledger_balance, 0) AS authoritative_ledger_balance,
    (COALESCE(obp.operational_sales_total, 0) - COALESCE(rpp.operational_realized_payments, 0))::numeric(12,2) AS delivery_minus_realized_pay_balance,
    COALESCE(obp.missing_sale_debit_count, 0) AS missing_sale_debit_count,
    (pt.outstanding_amount - COALESCE(lbp.ledger_balance, 0))::numeric(12,2) AS stored_vs_ledger_diff,
    CASE
        WHEN COALESCE(lbp.ledger_row_count, 0) = 0 AND pt.outstanding_amount <> 0 THEN false
        WHEN COALESCE(obp.missing_sale_debit_count, 0) > 0 THEN false
        ELSE true
    END AS determinable,
    CASE
        WHEN COALESCE(lbp.ledger_row_count, 0) = 0 AND pt.outstanding_amount <> 0
             THEN 'MANUAL_ADMIN_REVIEW_REQUIRED (Unledgered historical opening balance on parties.outstanding_amount; preserve before ledger backfill)'
        WHEN COALESCE(obp.missing_sale_debit_count, 0) > 0
             THEN 'MANUAL_ADMIN_REVIEW_REQUIRED (Missing historical sale debits in ledger; restore missing debits before resetting outstanding_amount)'
        ELSE 'DETERMINABLE'
    END AS review_status,
    'Verify true customer opening_balance, resolve missing Section 4 sale debits & Section 1 credit payments, then recalibrate.' AS proposed_correction_method
FROM public.parties pt
LEFT JOIN ledger_by_party lbp ON lbp.party_id = pt.id
LEFT JOIN operational_by_party obp ON obp.party_id = pt.id
LEFT JOIN realized_pay_by_party rpp ON rpp.party_id = pt.id
WHERE ABS(pt.outstanding_amount - COALESCE(lbp.ledger_balance, 0)) > 0.01
   OR ABS(pt.outstanding_amount - GREATEST(0, COALESCE(obp.operational_sales_total, 0) - COALESCE(rpp.operational_realized_payments, 0))) > 0.01
   OR COALESCE(obp.missing_sale_debit_count, 0) > 0
ORDER BY ABS(pt.outstanding_amount - COALESCE(lbp.ledger_balance, 0)) DESC;

-- ── SECTION 6: Incorrect Invoice Payment Statuses ────────────────────────────
WITH pay_by_inv AS (
    SELECT
        COALESCE(pay.invoice_id, d.invoice_id) AS invoice_id,
        COALESCE(SUM(CASE
            WHEN pay.payment_mode IN ('cash', 'upi') AND pay.status IN ('collected', 'cleared') THEN pay.amount
            WHEN pay.payment_mode = 'cheque' AND pay.status = 'cleared' THEN pay.amount
            ELSE 0
        END), 0) AS settled_amt
    FROM public.payments pay
    LEFT JOIN public.deliveries d ON d.id = pay.delivery_id
    WHERE COALESCE(pay.invoice_id, d.invoice_id) IS NOT NULL
    GROUP BY COALESCE(pay.invoice_id, d.invoice_id)
),
del_by_inv AS (
    SELECT
        d.invoice_id,
        COUNT(*) AS del_count,
        COALESCE(SUM(CASE WHEN d.status IN ('delivered', 'partial') THEN COALESCE(d.delivered_amount, 0) ELSE 0 END), 0) AS inv_delivered_amt,
        BOOL_OR(d.status IN ('delivered', 'partial')) AS has_completed_del,
        BOOL_AND(d.status IN ('refused', 'failed', 'cancelled')) AS all_non_delivered
    FROM public.deliveries d
    WHERE d.invoice_id IS NOT NULL
    GROUP BY d.invoice_id
)
SELECT
    'SEC_6_INVOICE_STATUS_MISMATCH' AS issue_code,
    inv.id AS invoice_id,
    inv.invoice_number,
    inv.party_id,
    pt.name AS party_name,
    inv.status AS existing_invoice_status,
    COALESCE(dbi.del_count, 0) AS linked_delivery_count,
    COALESCE(dbi.inv_delivered_amt, 0) AS delivered_amount,
    COALESCE(pbi.settled_amt, 0) AS authoritative_settled_amount,
    CASE
        WHEN dbi.all_non_delivered THEN 'pending'
        WHEN dbi.has_completed_del AND dbi.inv_delivered_amt > 0 THEN
            CASE
                WHEN COALESCE(pbi.settled_amt, 0) >= dbi.inv_delivered_amt - 0.01 THEN 'paid'
                WHEN COALESCE(pbi.settled_amt, 0) > 0 THEN 'partial'
                ELSE 'delivered'
            END
        ELSE inv.status
    END AS expected_invoice_status,
    COALESCE(dbi.inv_delivered_amt, 0) - COALESCE(pbi.settled_amt, 0) AS unpaid_balance,
    (COALESCE(dbi.inv_delivered_amt, 0) > 0 OR dbi.all_non_delivered) AS determinable,
    CASE
        WHEN dbi.has_completed_del AND COALESCE(dbi.inv_delivered_amt, 0) = 0
             THEN 'MANUAL_ADMIN_REVIEW_REQUIRED (Confirm delivered_amount before updating invoice status)'
        ELSE 'DETERMINABLE'
    END AS review_status,
    'Recompute invoices.status from canonical invoice allocations after resolving Section 1 & Section 2.' AS proposed_correction_method
FROM public.invoices inv
JOIN del_by_inv dbi ON dbi.invoice_id = inv.id
LEFT JOIN pay_by_inv pbi ON pbi.invoice_id = inv.id
LEFT JOIN public.parties pt ON pt.id = inv.party_id
WHERE inv.status IS DISTINCT FROM (
    CASE
        WHEN dbi.all_non_delivered THEN 'pending'
        WHEN dbi.has_completed_del AND dbi.inv_delivered_amt > 0 THEN
            CASE
                WHEN COALESCE(pbi.settled_amt, 0) >= dbi.inv_delivered_amt - 0.01 THEN 'paid'
                WHEN COALESCE(pbi.settled_amt, 0) > 0 THEN 'partial'
                ELSE 'delivered'
            END
        ELSE inv.status
    END
)
ORDER BY inv.date DESC, inv.invoice_number;

-- ── SECTION 7: Picklist total_parties & Membership Union Discrepancies ───────
SELECT
    'SEC_7_PICKLIST_PARTY_MISMATCH' AS issue_code,
    pl.id AS picklist_id,
    pl.picklist_number,
    pl.date AS picklist_date,
    r.code AS route_code,
    pl.status AS picklist_status,
    pl.total_parties AS existing_total_parties,
    (SELECT COUNT(DISTINCT pp.party_id) FROM public.picklist_parties pp WHERE pp.picklist_id = pl.id) AS picklist_parties_count,
    (SELECT COUNT(DISTINCT d.party_id) FROM public.deliveries d WHERE d.picklist_id = pl.id) AS delivery_parties_count,
    (SELECT COUNT(DISTINCT u.party_id) FROM (
        SELECT pp.party_id FROM public.picklist_parties pp WHERE pp.picklist_id = pl.id
        UNION
        SELECT d.party_id FROM public.deliveries d WHERE d.picklist_id = pl.id
    ) u) AS expected_union_total_parties,
    (SELECT COUNT(*) FROM (
        SELECT d.party_id FROM public.deliveries d WHERE d.picklist_id = pl.id
        GROUP BY d.party_id HAVING BOOL_AND(d.status IN ('delivered', 'partial', 'refused', 'failed', 'cancelled'))
    ) cp) AS expected_completed_unique_parties,
    pl.completed_parties AS existing_completed_parties,
    true AS determinable,
    'DETERMINABLE' AS review_status,
    'Backfill picklist_parties gaps where deliveries exist without manifest rows, and recompute total_parties/completed_parties via union + BOOL_AND.' AS proposed_correction_method
FROM public.picklists pl
LEFT JOIN public.routes r ON r.id = pl.route_id
WHERE COALESCE(pl.total_parties, 0) <> (
    SELECT COUNT(DISTINCT u.party_id) FROM (
        SELECT pp.party_id FROM public.picklist_parties pp WHERE pp.picklist_id = pl.id
        UNION
        SELECT d.party_id FROM public.deliveries d WHERE d.picklist_id = pl.id
    ) u
)
OR COALESCE(pl.completed_parties, 0) <> (
    SELECT COUNT(*) FROM (
        SELECT d.party_id FROM public.deliveries d WHERE d.picklist_id = pl.id
        GROUP BY d.party_id HAVING BOOL_AND(d.status IN ('delivered', 'partial', 'refused', 'failed', 'cancelled'))
    ) cp
)
OR EXISTS (
    SELECT 1 FROM public.deliveries d WHERE d.picklist_id = pl.id
    AND NOT EXISTS (SELECT 1 FROM public.picklist_parties pp WHERE pp.picklist_id = pl.id AND pp.party_id = d.party_id)
)
ORDER BY pl.date DESC, pl.picklist_number;

-- ── SECTION 8: UPI Missing UTR, Duplicate UTR/Cheques, Legacy Unverified UPI ─
SELECT
    'SEC_8_UPI_OR_CHEQUE_REFERENCE_ANOMALY' AS issue_code,
    p.id AS payment_id,
    p.party_id,
    pt.name AS party_name,
    p.delivery_id,
    p.picklist_id,
    p.payment_date,
    p.payment_mode,
    p.status AS existing_status,
    p.amount AS existing_amount,
    p.reference_number AS existing_reference_number,
    p.cheque_number AS existing_cheque_number,
    p.notes AS existing_notes,
    CASE
        WHEN p.payment_mode = 'upi' AND p.notes ~* 'UPI Ref:\s*([A-Za-z0-9\-_/]+)'
             THEN substring(p.notes FROM 'UPI Ref:\s*([A-Za-z0-9\-_/]+)')
        ELSE NULL
    END AS candidate_utr_from_notes,
    p.amount AS financial_difference,
    false AS determinable,
    CASE
        WHEN p.payment_mode = 'upi' AND (p.reference_number IS NULL OR trim(p.reference_number) = '')
             THEN 'MANUAL_ADMIN_REVIEW_REQUIRED (Missing UTR; verify bank/notes UTR manually)'
        WHEN p.payment_mode = 'upi' AND EXISTS (
            SELECT 1 FROM public.payments p2 WHERE p2.id <> p.id AND p2.payment_mode = 'upi'
              AND p2.status NOT IN ('reversed', 'bounced', 'cancelled')
              AND upper(trim(p2.reference_number)) = upper(trim(p.reference_number))
        )
             THEN 'MANUAL_ADMIN_REVIEW_REQUIRED (Duplicate active UPI UTR blocks unique index; inspect & reverse duplicate)'
        WHEN p.payment_mode = 'cheque' AND EXISTS (
            SELECT 1 FROM public.payments p2 WHERE p2.id <> p.id AND p2.payment_mode = 'cheque'
              AND p2.party_id = p.party_id AND p2.status IN ('pending', 'cleared')
              AND upper(trim(p2.cheque_number)) = upper(trim(p.cheque_number))
        )
             THEN 'MANUAL_ADMIN_REVIEW_REQUIRED (Duplicate active cheque number per party; inspect & cancel duplicate)'
        ELSE 'MANUAL_ADMIN_REVIEW_REQUIRED (Legacy collected UPI payment without bank verification timestamp)'
    END AS review_status,
    'Reconcile against bank statement; resolve duplicate/missing UTR before creating unique indexes.' AS proposed_correction_method
FROM public.payments p
LEFT JOIN public.parties pt ON pt.id = p.party_id
WHERE (
    p.payment_mode = 'upi'
    AND p.status NOT IN ('reversed', 'bounced', 'cancelled')
    AND (
        p.reference_number IS NULL
        OR trim(p.reference_number) = ''
        OR p.status = 'collected'
        OR EXISTS (
            SELECT 1 FROM public.payments p2
            WHERE p2.id <> p.id AND p2.payment_mode = 'upi'
              AND p2.status NOT IN ('reversed', 'bounced', 'cancelled')
              AND upper(trim(p2.reference_number)) = upper(trim(p.reference_number))
        )
    )
) OR (
    p.payment_mode = 'cheque'
    AND p.status IN ('pending', 'cleared')
    AND EXISTS (
        SELECT 1 FROM public.payments p2
        WHERE p2.id <> p.id AND p2.payment_mode = 'cheque'
          AND p2.party_id = p.party_id AND p2.status IN ('pending', 'cleared')
          AND upper(trim(p2.cheque_number)) = upper(trim(p.cheque_number))
    )
)
ORDER BY p.payment_date DESC, p.created_at DESC;

-- ── SECTION 9: Differences Between Stored Route/Picklist Totals & Payments ───
WITH auth_pay AS (
    SELECT
        pay.picklist_id,
        COALESCE(SUM(CASE WHEN pay.payment_mode = 'cash' AND pay.status IN ('collected', 'cleared') THEN pay.amount ELSE 0 END), 0) AS auth_cash,
        COALESCE(SUM(CASE WHEN pay.payment_mode = 'upi' AND pay.status IN ('collected', 'cleared') THEN pay.amount ELSE 0 END), 0) AS auth_upi_collected,
        COALESCE(SUM(CASE WHEN pay.payment_mode = 'cheque' AND pay.status = 'cleared' THEN pay.amount ELSE 0 END), 0) AS auth_cheque_cleared,
        COALESCE(SUM(CASE WHEN pay.payment_mode = 'cheque' AND pay.status = 'pending' THEN pay.amount ELSE 0 END), 0) AS auth_cheque_pending,
        COALESCE(SUM(CASE
            WHEN pay.payment_mode IN ('cash', 'upi') AND pay.status IN ('collected', 'cleared') THEN pay.amount
            WHEN pay.payment_mode = 'cheque' AND pay.status = 'cleared' THEN pay.amount
            ELSE 0
        END), 0) AS auth_total_collected
    FROM public.payments pay
    WHERE pay.picklist_id IS NOT NULL
    GROUP BY pay.picklist_id
),
auth_del AS (
    SELECT
        d.picklist_id,
        COALESCE(SUM(CASE WHEN d.status IN ('delivered', 'partial') THEN COALESCE(d.delivered_amount, 0) ELSE 0 END), 0) AS auth_delivered_sales,
        COALESCE(SUM(COALESCE(d.collected_amount, 0)), 0) AS cached_delivery_collected_sum
    FROM public.deliveries d
    WHERE d.picklist_id IS NOT NULL
    GROUP BY d.picklist_id
)
SELECT
    'SEC_9_ROUTE_TOTAL_VARIANCE' AS issue_code,
    pl.id AS picklist_id,
    pl.picklist_number,
    pl.date AS picklist_date,
    r.code AS route_code,
    r.name AS route_name,
    pl.status AS picklist_status,
    pl.total_amount AS planned_total_amount,
    COALESCE(ad.auth_delivered_sales, 0) AS delivery_delivered_sales_sum,
    pl.total_collected AS stored_picklist_collected,
    COALESCE(ap.auth_total_collected, 0) AS authoritative_realized_payments,
    pl.total_cash AS stored_picklist_cash,
    COALESCE(ap.auth_cash, 0) AS authoritative_cash,
    pl.total_upi AS stored_picklist_upi,
    COALESCE(ap.auth_upi_collected, 0) AS authoritative_upi,
    pl.total_cheque AS stored_picklist_cheque,
    COALESCE(ap.auth_cheque_cleared, 0) AS authoritative_cheque_cleared,
    COALESCE(ap.auth_cheque_pending, 0) AS authoritative_cheque_pending,
    pl.total_credit AS stored_picklist_credit,
    (pl.total_collected - COALESCE(ap.auth_total_collected, 0))::numeric(12,2) AS collected_financial_difference,
    'DETERMINABLE_AFTER_SECTIONS_1_TO_3' AS review_status,
    'After resolving Section 1, 2, 3, recompute picklist totals while documenting reconciled snapshot deltas.' AS proposed_correction_method
FROM public.picklists pl
LEFT JOIN public.routes r ON r.id = pl.route_id
LEFT JOIN auth_pay ap ON ap.picklist_id = pl.id
LEFT JOIN auth_del ad ON ad.picklist_id = pl.id
WHERE ABS(COALESCE(pl.total_collected, 0) - COALESCE(ap.auth_total_collected, 0)) > 0.01
   OR ABS(COALESCE(pl.total_cash, 0) - COALESCE(ap.auth_cash, 0)) > 0.01
   OR ABS(COALESCE(pl.total_upi, 0) - COALESCE(ap.auth_upi_collected, 0)) > 0.01
   OR ABS(COALESCE(pl.total_cheque, 0) - COALESCE(ap.auth_cheque_cleared, 0)) > 0.01
   OR ABS(COALESCE(ad.cached_delivery_collected_sum, 0) - COALESCE(ap.auth_total_collected, 0)) > 0.01
ORDER BY pl.date DESC, pl.picklist_number;

-- ── SECTION 10: Multi-Delivery Invoices & Unlinked Invoice Payments ──────────
SELECT
    'SEC_10_DIRECT_OR_MULTI_DELIVERY_INVOICE_PAYMENTS' AS issue_code,
    pay.id AS payment_id,
    pay.invoice_id,
    inv.invoice_number,
    pay.delivery_id,
    pay.amount,
    pay.payment_mode,
    pay.status,
    (SELECT COUNT(*) FROM public.deliveries d WHERE d.invoice_id = pay.invoice_id) AS deliveries_on_invoice,
    true AS determinable,
    'DETERMINABLE' AS review_status,
    'Backfill invoice_payment_allocations row via _allocate_payment_to_invoice so direct invoice payments reflect on invoice & deliveries.' AS proposed_correction_method
FROM public.payments pay
JOIN public.invoices inv ON inv.id = pay.invoice_id
WHERE pay.invoice_id IS NOT NULL
  AND (
      pay.delivery_id IS NULL
      OR (SELECT COUNT(*) FROM public.deliveries d WHERE d.invoice_id = pay.invoice_id) > 1
  )
ORDER BY pay.payment_date DESC;

-- ── SECTION 11: Purchase Cost UOM Audit (COGS /12 Assumption Check) ──────────
SELECT
    'SEC_11_COGS_UOM_CHECK' AS issue_code,
    spi.id AS purchase_item_id,
    spi.sku,
    spi.uom AS purchase_uom,
    prod.uom AS product_uom,
    spi.quantity,
    spi.total_purchase_cost,
    false AS determinable,
    'MANUAL_ADMIN_REVIEW_REQUIRED (Purchase UOM is not DOZ/EA or missing cost; /12 division would misstate COGS)' AS review_status,
    'Verify pack conversion factor for non-DOZ/non-EA purchases before computing COGS.' AS proposed_correction_method
FROM public.sap_purchase_import_items spi
LEFT JOIN public.products prod ON prod.id = spi.product_id
WHERE upper(trim(COALESCE(spi.uom, prod.uom, 'DOZ'))) NOT IN ('DOZ', 'DZ', 'DOZEN', 'EA', 'PCS', 'PC', 'UNIT', 'NOS')
   OR (spi.status = 'created' AND (spi.total_purchase_cost IS NULL OR spi.total_purchase_cost <= 0));
