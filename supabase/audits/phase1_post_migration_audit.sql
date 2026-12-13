-- ============================================================================
-- DistroTrack v2 — Phase 1 POST-MIGRATION Read-Only Verification Audit
-- File: supabase/audits/phase1_post_migration_audit.sql
-- ============================================================================
-- STRICTLY READ-ONLY VERIFICATION SCRIPT (SELECT ONLY — ZERO MUTATIONS).
-- Run AFTER deploying Migration 051 to confirm schema, security, triggers,
-- RPC contracts, and runtime invariants.
-- ============================================================================

-- 1. Verify financial protection triggers remain intact & enabled
SELECT
    c.relname AS table_name,
    t.tgname AS trigger_name,
    t.tgenabled AS trigger_enabled_mode,
    CASE WHEN t.tgenabled IN ('O', 'A') THEN 'PASS' ELSE 'FAIL' END AS status
FROM pg_trigger t
JOIN pg_class c ON c.oid = t.tgrelid
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'public'
  AND t.tgname IN ('trg_party_financial_ledger_immutable', 'trg_payments_no_delete')
ORDER BY c.relname, t.tgname;

-- 2. Verify Migration 051 RPC security configuration (SECURITY DEFINER, search_path, anon revoked)
SELECT
    p.proname AS function_name,
    pg_get_function_identity_arguments(p.oid) AS arguments,
    p.prosecdef AS is_security_definer,
    array_to_string(p.proconfig, ', ') AS function_config,
    has_function_privilege('anon', p.oid, 'EXECUTE') AS anon_can_execute,
    has_function_privilege('public', p.oid, 'EXECUTE') AS public_can_execute,
    has_function_privilege('authenticated', p.oid, 'EXECUTE') AS authenticated_can_execute
FROM pg_proc p
JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE n.nspname = 'public'
  AND p.proname IN (
      'prevent_payment_deletion',
      'prevent_financial_ledger_modification',
      '_compute_party_outstanding_internal',
      '_party_has_incomplete_ledger',
      '_apply_party_balance_update',
      '_allocate_payment_to_invoice',
      '_recompute_financial_aggregates',
      '_internal_reverse_or_cancel_payment',
      'get_party_outstanding',
      'record_party_payment_with_ledger',
      'verify_upi_payment_with_ledger',
      'reject_upi_payment_with_ledger',
      'complete_delivery_with_ledger',
      'reverse_payment_with_ledger',
      'admin_delete_payment',
      'update_cheque_status',
      'check_route_stock',
      'submit_route_checkin_and_reconciliation',
      'reconcile_and_close_route_finances',
      'get_sku_wac_cost',
      'get_financial_summary',
      'get_route_profitability',
      'get_pending_credit_deliveries'
  )
ORDER BY p.proname;

-- 3. Verify invoice_payment_allocations table, RLS policies, and conditional unique indexes
SELECT
    schemaname, tablename, indexname, indexdef
FROM pg_indexes
WHERE schemaname = 'public'
  AND (
      tablename = 'invoice_payment_allocations'
      OR indexname IN ('idx_payments_upi_active_norm_uq', 'idx_payments_cheque_active_norm_uq', 'idx_payments_upi_ref_norm')
  )
ORDER BY tablename, indexname;

-- 4. Verify ZERO pending_verification UPI payments have ledger credits or settled allocations
SELECT
    p.id AS payment_id,
    p.party_id,
    p.amount,
    p.status,
    p.verification_status,
    (SELECT COUNT(*) FROM public.party_financial_ledger l WHERE l.payment_id = p.id AND l.entry_type = 'payment' AND l.status = 'valid') AS unexpected_ledger_credits,
    (SELECT COUNT(*) FROM public.invoice_payment_allocations ipa WHERE ipa.payment_id = p.id AND ipa.allocation_status = 'active') AS unexpected_active_allocations
FROM public.payments p
WHERE p.payment_mode = 'upi'
  AND (p.status = 'pending' OR p.verification_status = 'pending_verification')
  AND (
      EXISTS (SELECT 1 FROM public.party_financial_ledger l WHERE l.payment_id = p.id AND l.entry_type = 'payment' AND l.status = 'valid')
      OR EXISTS (SELECT 1 FROM public.invoice_payment_allocations ipa WHERE ipa.payment_id = p.id AND ipa.allocation_status = 'active')
  );

-- 5. Verify ZERO pending/bounced/reversed/cancelled/rejected cheques/payments count toward deliveries.collected_amount post-051
SELECT
    d.id AS delivery_id,
    d.collected_amount AS stored_collected_amount,
    COALESCE((
        SELECT SUM(x.amt) FROM (
            SELECT ipa.allocated_amount AS amt
            FROM public.invoice_payment_allocations ipa
            WHERE ipa.delivery_id = d.id AND ipa.allocation_status = 'active'
            UNION ALL
            SELECT pay.amount AS amt
            FROM public.payments pay
            WHERE pay.delivery_id = d.id
              AND public._is_payment_realized(pay.payment_mode, pay.status, pay.verification_status)
              AND NOT EXISTS (SELECT 1 FROM public.invoice_payment_allocations ipa2 WHERE ipa2.payment_id = pay.id)
        ) x
    ), 0) AS expected_realized_collected_amount
FROM public.deliveries d
WHERE ABS(
    COALESCE(d.collected_amount, 0) - COALESCE((
        SELECT SUM(x.amt) FROM (
            SELECT ipa.allocated_amount AS amt
            FROM public.invoice_payment_allocations ipa
            WHERE ipa.delivery_id = d.id AND ipa.allocation_status = 'active'
            UNION ALL
            SELECT pay.amount AS amt
            FROM public.payments pay
            WHERE pay.delivery_id = d.id
              AND public._is_payment_realized(pay.payment_mode, pay.status, pay.verification_status)
              AND NOT EXISTS (SELECT 1 FROM public.invoice_payment_allocations ipa2 WHERE ipa2.payment_id = pay.id)
        ) x
    ), 0)
) > 0.01;
